// memtest.cpp - memory bandwidth with 1, 2, 3 and 4 weight lanes.
//
// Needs the memory demo bitstream (hw/demos/memory/lane_checker.v), which
// throws the weight data away and loops the activation lane back. Each run
// is one MYDMA_STREAM_CMD; the driver times it from the first DMA start to
// the last completion. Every run also sends fresh data round the activation
// loop (DDR -> PL -> DDR), as much as the lane size up to 1 MiB, and compares
// what came back byte for byte.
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

int main(int argc, char **argv) {
    const uint32_t kib  = argc > 1 ? uint32_t(std::atoi(argv[1])) : 16384;
    const int      runs = argc > 2 ? std::atoi(argv[2]) : 10;
    if (kib == 0 || kib > 4095 * 1024 || runs < 1) {
        std::fprintf(stderr, "usage: %s [KiB per lane] [runs]\n", argv[0]);
        return 2;
    }
    const uint32_t LANE_BYTES = kib << 10;
    const uint32_t ACT_BYTES  = std::min<uint32_t>(LANE_BYTES, MYDMA_BUF_SIZE);

    int fd = open("/dev/mydma", O_RDWR);
    if (fd < 0) die("open /dev/mydma");

    auto *tx = static_cast<uint8_t *>(
        mmap(nullptr, MYDMA_BUF_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, MYDMA_TX_OFFSET));
    auto *rx = static_cast<uint8_t *>(
        mmap(nullptr, MYDMA_BUF_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, MYDMA_RX_OFFSET));
    if (tx == MAP_FAILED || rx == MAP_FAILED) die("mmap");
    long bad_runs = 0;

    std::printf("%u KiB per lane, median of %d runs\n", kib, runs);
    for (unsigned lanes = 1; lanes <= 4; ++lanes) {
        std::vector<uint64_t> ns(runs);
        for (int r = 0; r < runs; ++r) {
            // new pattern every run, and a cleared rx, so old data can't pass
            const uint32_t seed = lanes * 1000 + r;
            for (uint32_t k = 0; k < ACT_BYTES / 4; ++k)
                reinterpret_cast<uint32_t *>(tx)[k] = (k + seed) * 2654435761u;
            std::memset(rx, 0, ACT_BYTES);

            mydma_stream_args a{};
            a.mask = (1u << lanes) - 1;          // w0 .. w<lanes-1>
            for (unsigned i = 0; i < lanes; ++i) a.bytes[i] = LANE_BYTES;
            a.act_bytes = ACT_BYTES;
            a.rx_bytes = ACT_BYTES;
            if (ioctl(fd, MYDMA_STREAM_CMD, &a) < 0) die("MYDMA_STREAM_CMD (see dmesg)");
            ns[r] = a.elapsed_ns;
            if (a.rx_bytes != ACT_BYTES || std::memcmp(tx, rx, ACT_BYTES) != 0)
                ++bad_runs;
        }
        std::sort(ns.begin(), ns.end());
        const uint64_t t = ns[runs / 2];
        std::printf("%u lane%s: %8.1f us  %5.2f GB/s\n", lanes, lanes > 1 ? "s" : " ",
                    t / 1e3, double(lanes) * LANE_BYTES / t);
    }

    if (bad_runs)
        std::printf("FAIL: looped-back data differed in %ld of %d runs\n", bad_runs, 4 * runs);
    else
        std::printf("PASS: looped-back data matched in all %d runs\n", 4 * runs);
    return bad_runs ? 1 : 0;
}
