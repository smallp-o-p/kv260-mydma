// memtest.cpp - memory bandwidth with 1, 2, 3 and 4 weight lanes, and a check
// that nothing got corrupted on the way.
//
// Needs the memory demo bitstream (hw/demos/memory/lane_checker.v). Each run
// is one MYDMA_STREAM_CMD, timed by the driver from the first DMA start to
// the last completion. lane_checker loops the activation data straight back
// and then sends a checksum of each weight lane, so every run checks:
//   - the activation data came back byte for byte (DDR -> PL -> DDR), and
//   - each weight lane's checksum matches the one computed here (DDR -> PL).
//
// Build:  make -C app memtest
// Run:    sudo insmod mydma.ko
//         sudo ./memtest              # 16 MiB per lane, 10 runs
//         sudo ./memtest 64 50        # 64 KiB per lane, 50 runs
// Sizes are in KiB, at most the driver's wbuf_mb per lane (16 MiB by default).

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

static void die(const char *what) {
    std::perror(what);
    std::exit(1);
}

// lane_checker's checksum: per 16-byte beat, sum = rotl(sum, 1) ^ hi ^ lo.
static uint64_t checksum(const uint64_t *w, uint32_t bytes) {
    uint64_t sum = 0;
    for (uint32_t k = 0; k < bytes / 8; k += 2)
        sum = ((sum << 1) | (sum >> 63)) ^ w[k] ^ w[k + 1];
    return sum;
}

int main(int argc, char **argv) {
    const uint32_t kib  = argc > 1 ? uint32_t(std::atoi(argv[1])) : 16384;
    const int      runs = argc > 2 ? std::atoi(argv[2]) : 10;
    if (kib == 0 || kib > 4095 * 1024 || runs < 1) {
        std::fprintf(stderr, "usage: %s [KiB per lane] [runs]\n", argv[0]);
        return 2;
    }
    const uint32_t LANE_BYTES = kib << 10;
    // activation data looped back each run; the rx buffer also needs room
    // for the 32 checksum bytes after it
    const uint32_t ACT_BYTES = std::min<uint32_t>(LANE_BYTES, MYDMA_BUF_SIZE - 4096);

    int fd = open("/dev/mydma", O_RDWR);
    if (fd < 0) die("open /dev/mydma");

    auto *tx = static_cast<uint32_t *>(
        mmap(nullptr, MYDMA_BUF_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, MYDMA_TX_OFFSET));
    auto *rx = static_cast<uint8_t *>(
        mmap(nullptr, MYDMA_BUF_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, MYDMA_RX_OFFSET));
    if (tx == MAP_FAILED || rx == MAP_FAILED) die("mmap");

    // Fill each weight lane once with its own pattern; remember its checksum.
    uint64_t want[4];
    for (unsigned i = 0; i < 4; ++i) {
        auto *w = static_cast<uint64_t *>(mmap(nullptr, LANE_BYTES, PROT_READ | PROT_WRITE,
                                               MAP_SHARED, fd, off_t(MYDMA_W_OFFSET(i))));
        if (w == MAP_FAILED) die("mmap weight lane (is wbuf_mb big enough?)");
        for (uint32_t k = 0; k < LANE_BYTES / 8; ++k)
            w[k] = (k + 1) * 0x9E3779B97F4A7C15ull + i;
        want[i] = checksum(w, LANE_BYTES);
        munmap(w, LANE_BYTES);
    }

    std::printf("%u KiB per lane, median of %d runs\n", kib, runs);
    long bad_runs = 0;
    for (unsigned lanes = 1; lanes <= 4; ++lanes) {
        const uint32_t mask = (1u << lanes) - 1;     // w0 .. w<lanes-1>
        std::vector<uint64_t> ns(runs);
        for (int r = 0; r < runs; ++r) {
            // fresh activation data every run, and a cleared rx, so old data can't pass
            for (uint32_t k = 0; k < ACT_BYTES / 4; ++k)
                tx[k] = (k + lanes * 1000 + r) * 2654435761u;
            tx[0] = (tx[0] & ~0xFu) | mask;          // tells lane_checker which lanes to wait for
            std::memset(rx, 0, ACT_BYTES + 32);

            mydma_stream_args a{};
            a.mask = mask;
            for (unsigned i = 0; i < lanes; ++i) a.bytes[i] = LANE_BYTES;
            a.act_bytes = ACT_BYTES;
            a.rx_bytes = ACT_BYTES + 32;
            if (ioctl(fd, MYDMA_STREAM_CMD, &a) < 0) die("MYDMA_STREAM_CMD (see dmesg)");
            ns[r] = a.elapsed_ns;

            uint64_t got[4];
            std::memcpy(got, rx + ACT_BYTES, 32);
            const bool act_ok = std::memcmp(tx, rx, ACT_BYTES) == 0;
            bool ok = a.rx_bytes == ACT_BYTES + 32 && act_ok;
            for (unsigned i = 0; i < 4; ++i)
                ok = ok && got[i] == (i < lanes ? want[i] : 0);
            if (!ok && ++bad_runs <= 5)
                std::printf("  run %d with %u lanes: got %u bytes, activation data %s, checksums "
                            "%016llx %016llx %016llx %016llx\n", r, lanes, a.rx_bytes,
                            act_ok ? "ok" : "WRONG",
                            (unsigned long long)got[0], (unsigned long long)got[1],
                            (unsigned long long)got[2], (unsigned long long)got[3]);
        }
        std::sort(ns.begin(), ns.end());
        const uint64_t t = ns[runs / 2];
        std::printf("%u lane%s: %8.1f us  %5.2f GB/s\n", lanes, lanes > 1 ? "s" : " ",
                    t / 1e3, double(lanes) * LANE_BYTES / t);
    }

    if (bad_runs)
        std::printf("FAIL: %ld of %d runs had corrupted data\n", bad_runs, 4 * runs);
    else
        std::printf("PASS: data and checksums matched in all %d runs\n", 4 * runs);
    return bad_runs ? 1 : 0;
}
