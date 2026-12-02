// memtest.cpp - board test for the memory-system demo (hw/demos/memory/).
//
// Streams a known pattern from DDR through every weight lane and the
// activation lane into lane_checker.v, which sends back one result packet
// per call: for each lane, the XOR of everything it received, the number of
// 16-byte beats, and how many PL clock cycles the lane took. memtest checks
// the XOR and the beat count against its own buffers (so a pass means every
// byte really arrived) and turns the cycle counts into bandwidth.
//
//   DDR --w0..w3 (HP0, HP1, HPC1, HP3)--> FIFOs --+
//   DDR --activation DMA MM2S (HPC0)------------+--> lane_checker
//   DDR <-activation DMA S2MM (HPC0)---------------- one 96-byte result per call
//
// Build:  make -C app memtest
// Run:    sudo xmutil loadapp memdemo && sudo insmod mydma.ko
//         sudo ./memtest              # 16 MiB per lane, 10 runs per lane set
//         sudo ./memtest 8 50         # 8 MiB per lane, 50 runs
//
// It runs each lane alone, then all four together.

#include <fcntl.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "mydma_uapi.h"

constexpr unsigned NW = MYDMA_W_NUM_CHANNELS;   // 4 weight lanes
constexpr unsigned ACT_BYTES = 4096;            // activation packet per call
constexpr unsigned RES_BYTES = 6 * 16;          // header + 4 weight lanes + act

static void die(const char *what) {
    std::perror(what);
    std::exit(1);
}

// lane_checker folds each 16-byte beat to 64 bits (high half ^ low half) and
// XORs the beats together, which is the same as XORing every 64-bit word.
static uint64_t xor_fold(const void *p, size_t bytes) {
    const volatile uint64_t *w = static_cast<const volatile uint64_t *>(p);
    uint64_t x = 0;
    for (size_t k = 0; k < bytes / 8; ++k)
        x ^= w[k];
    return x;
}

// PL clock in MHz, from the clock framework if debugfs is mounted.
static double pl_clock_mhz() {
    FILE *f = std::fopen("/sys/kernel/debug/clk/pl0_ref/clk_rate", "r");
    unsigned long hz = 0;
    if (f) {
        if (std::fscanf(f, "%lu", &hz) != 1)
            hz = 0;
        std::fclose(f);
    }
    return hz ? hz / 1e6 : 250.0;   // mydma.ko sets 250 MHz
}

int main(int argc, char **argv) {
    const unsigned mib  = argc > 1 ? unsigned(std::atoi(argv[1])) : 16;
    const int      runs = argc > 2 ? std::atoi(argv[2]) : 10;
    if (mib == 0 || runs < 1) {
        std::fprintf(stderr, "usage: %s [MiB per lane] [runs]\n", argv[0]);
        return 2;
    }
    const uint32_t bytes = mib << 20;
    const double mhz = pl_clock_mhz();

    int fd = open("/dev/mydma", O_RDWR);
    if (fd < 0)
        die("open /dev/mydma (is mydma.ko loaded?)");

    mydma_info_args info{};
    if (ioctl(fd, MYDMA_INFO_CMD, &info) < 0)
        die("MYDMA_INFO_CMD");

    // Result and activation buffers.
    auto *rx = static_cast<volatile uint32_t *>(
        mmap(nullptr, MYDMA_BUF_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, MYDMA_RX_OFFSET));
    auto *tx = static_cast<uint32_t *>(
        mmap(nullptr, MYDMA_BUF_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, MYDMA_TX_OFFSET));
    if (rx == MAP_FAILED || tx == MAP_FAILED)
        die("mmap rx/tx");

    // Fill every weight lane with its own pattern and remember its XOR.
    uint64_t want_xor[NW];
    for (unsigned i = 0; i < NW; ++i) {
        if (bytes > info.w_buf_bytes[i]) {
            std::fprintf(stderr, "lane w%u has %u MiB; load mydma.ko with a bigger wbuf_mb\n",
                         i, info.w_buf_bytes[i] >> 20);
            return 2;
        }
        auto *w = static_cast<uint32_t *>(mmap(nullptr, bytes, PROT_READ | PROT_WRITE,
                                               MAP_SHARED, fd, off_t(MYDMA_W_OFFSET(i))));
        if (w == MAP_FAILED)
            die("mmap weight lane");
        for (size_t k = 0; k < bytes / 4; ++k)
            w[k] = uint32_t(k * 2654435761u) ^ (i << 28);
        want_xor[i] = xor_fold(w, bytes);
        munmap(w, bytes);
    }
    for (unsigned k = 0; k < ACT_BYTES / 4; ++k)
        tx[k] = k * 0x9E3779B9u + 1;

    std::printf("%u MiB per lane, %d runs per lane set, PL clock %.1f MHz\n\n", mib, runs, mhz);
    std::printf("%-12s %9s %9s   per lane GB/s (PL)\n", "lanes", "PL GB/s", "driver");

    const unsigned masks[] = {0x1, 0x2, 0x4, 0x8, 0xF};
    long errors = 0, calls = 0;
    bool have_prev = false;
    uint32_t prev_call = 0;

    for (unsigned mask : masks) {
        tx[0] = (tx[0] & ~0xFu) | mask;     // header: which lanes this call uses
        const uint64_t act_xor = xor_fold(tx, ACT_BYTES);

        std::vector<double> pl_gbs, drv_gbs, lane_gbs[NW];
        for (int r = 0; r < runs; ++r) {
            for (unsigned k = 0; k < RES_BYTES / 4; ++k)
                rx[k] = 0;                   // so an old result can't pass

            mydma_stream_args a{};
            a.mask = mask;
            for (unsigned i = 0; i < NW; ++i)
                if (mask & (1u << i))
                    a.bytes[i] = bytes;
            a.act_bytes = ACT_BYTES;
            a.rx_bytes = RES_BYTES;
            if (ioctl(fd, MYDMA_STREAM_CMD, &a) < 0)
                die("MYDMA_STREAM_CMD (see dmesg)");
            ++calls;

            // Header beat: call number, total cycles, magic | mask.
            bool ok = a.rx_bytes == RES_BYTES && rx[3] == (0xC0FFEE00u | mask) &&
                      (!have_prev || rx[0] == prev_call + 1);
            prev_call = rx[0];
            have_prev = true;
            const uint32_t total_cyc = rx[1];

            // Lane beats 1..5: xor (2 words), beats, cycles.
            for (unsigned i = 0; i <= NW; ++i) {
                const volatile uint32_t *b = rx + 4 * (1 + i);
                const uint64_t x = uint64_t(b[0]) | (uint64_t(b[1]) << 32);
                const bool used = i == NW || (mask & (1u << i));
                const uint64_t wx = i == NW ? act_xor : want_xor[i];
                const uint32_t wn = (i == NW ? ACT_BYTES : bytes) / 16;
                if (used ? (x != wx || b[2] != wn || b[3] == 0)
                         : (x != 0 || b[2] != 0 || b[3] != 0))
                    ok = false;
                if (used && i < NW && b[3])
                    lane_gbs[i].push_back(bytes * mhz / 1e3 / b[3]);
            }
            if (!ok) {
                if (++errors <= 5) {
                    std::printf("  wrong result (mask %x, %u bytes):", mask, a.rx_bytes);
                    for (unsigned k = 0; k < RES_BYTES / 4; ++k)
                        std::printf("%s%08x", k % 4 ? " " : "\n    ", rx[k]);
                    std::printf("\n");
                }
                continue;
            }

            const double total = double(bytes) * __builtin_popcount(mask);
            pl_gbs.push_back(total * mhz / 1e3 / total_cyc);
            drv_gbs.push_back(total / a.elapsed_ns);
        }

        auto median = [](std::vector<double> v) {
            if (v.empty()) return 0.0;
            std::sort(v.begin(), v.end());
            return v[v.size() / 2];
        };
        char name[32] = "";
        for (unsigned i = 0; i < NW; ++i)
            if (mask & (1u << i))
                std::snprintf(name + std::strlen(name), sizeof name - std::strlen(name),
                              "%sw%u", name[0] ? "+" : "", i);
        std::printf("%-12s %9.2f %9.2f  ", name, median(pl_gbs), median(drv_gbs));
        for (unsigned i = 0; i < NW; ++i)
            if (mask & (1u << i))
                std::printf(" w%u=%.2f", i, median(lane_gbs[i]));
        std::printf("\n");
    }

    std::printf("\nPL GB/s: bytes / PL cycles (pure hardware). driver: bytes / time the ioctl\n"
                "measured, including interrupt latency. One lane tops out at 16 B x %.0f MHz =\n"
                "%.2f GB/s; DDR4-2400 x64 peaks at 19.2 GB/s.\n", mhz, 16 * mhz / 1e3);
    if (errors)
        std::printf("FAIL: %ld of %ld calls returned a wrong result\n", errors, calls);
    else
        std::printf("PASS: %ld calls, XOR and beat count right on every lane\n", calls);
    close(fd);
    return errors ? 1 : 0;
}
