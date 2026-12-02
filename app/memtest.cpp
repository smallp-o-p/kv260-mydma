// memtest.cpp - bandwidth test for the memory demo (hw/demos/memory/lane_checker.v).
//
// Fills the four weight lanes with a known pattern, streams all of them in
// one MYDMA_STREAM_CMD, and checks that what lane_checker received matches
// what was sent. lane_checker returns, per lane, the XOR of every 64-bit
// word it got and the number of 16-byte beats; memtest computes the same
// over its own buffers.
//
// Build:  make -C app memtest
// Run:    sudo insmod mydma.ko && sudo ./memtest      (16 MiB per lane)

#include <fcntl.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>

#include "mydma_uapi.h"

constexpr uint32_t LANE_BYTES = 16 << 20;   // per weight lane
constexpr uint32_t ACT_BYTES  = 4096;
constexpr uint32_t RES_BYTES  = 6 * 16;     // header + w0..w3 + act

static void die(const char *what) {
    std::perror(what);
    std::exit(1);
}

int main() {
    int fd = open("/dev/mydma", O_RDWR);
    if (fd < 0) die("open /dev/mydma");

    auto *tx = static_cast<uint32_t *>(
        mmap(nullptr, MYDMA_BUF_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, MYDMA_TX_OFFSET));
    auto *rx = static_cast<volatile uint32_t *>(
        mmap(nullptr, MYDMA_BUF_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, MYDMA_RX_OFFSET));
    if (tx == MAP_FAILED || rx == MAP_FAILED) die("mmap");

    // Input: a different pattern on every lane. Remember each lane's XOR.
    uint64_t sent_xor[4] = {};
    for (unsigned i = 0; i < 4; ++i) {
        auto *w = static_cast<uint64_t *>(mmap(nullptr, LANE_BYTES, PROT_READ | PROT_WRITE,
                                               MAP_SHARED, fd, off_t(MYDMA_W_OFFSET(i))));
        if (w == MAP_FAILED) die("mmap weight lane");
        for (uint32_t k = 0; k < LANE_BYTES / 8; ++k) {
            w[k] = k * 0x9E3779B97F4A7C15ull + i;
            sent_xor[i] ^= w[k];
        }
        munmap(w, LANE_BYTES);
    }
    tx[0] = 0xF;   // header beat for lane_checker: use all four lanes

    for (unsigned k = 0; k < RES_BYTES / 4; ++k) rx[k] = 0;
    mydma_stream_args a{};
    a.mask = 0xF;
    for (unsigned i = 0; i < 4; ++i) a.bytes[i] = LANE_BYTES;
    a.act_bytes = ACT_BYTES;
    a.rx_bytes = RES_BYTES;
    if (ioctl(fd, MYDMA_STREAM_CMD, &a) < 0) die("MYDMA_STREAM_CMD (see dmesg)");

    // Output: compare each lane's result beat (rx words 4..19) with the input.
    bool ok = a.rx_bytes == RES_BYTES && rx[3] == 0xC0FFEE0Fu;
    for (unsigned i = 0; i < 4; ++i) {
        const volatile uint32_t *b = rx + 4 * (1 + i);
        const uint64_t got_xor = uint64_t(b[0]) | (uint64_t(b[1]) << 32);
        const bool lane_ok = got_xor == sent_xor[i] && b[2] == LANE_BYTES / 16;
        std::printf("w%u: %s  %.2f GB/s\n", i, lane_ok ? "match" : "MISMATCH",
                    double(LANE_BYTES) / a.done_ns[i]);
        ok = ok && lane_ok;
    }
    std::printf("total: %u MiB in %.2f ms = %.2f GB/s\n", 4 * (LANE_BYTES >> 20),
                a.elapsed_ns / 1e6, 4.0 * LANE_BYTES / a.elapsed_ns);
    std::printf("%s\n", ok ? "PASS" : "FAIL");
    return ok ? 0 : 1;
}
