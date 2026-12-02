// lineartest.cpp - driver demo: compute one matrix-vector product y = W x on
// the board through /dev/mydma and check every output against the CPU.
//
//   tx (activations) --axi_dma_4 MM2S--> activation_buffer --+
//   w0..w3 (weights) --axi_dma_0..3 MM2S--> FIFOs -----------+--> axi_controller <--> tile
//   rx (results)     <--axi_dma_4 S2MM-- y[n] as fp32 <------+
//
// The program follows the driver's usage, top to bottom:
//   1. open /dev/mydma and mmap its buffers (tx, rx, one per weight lane)
//   2. write random FP8 weights into the lane buffers, activations into tx
//   3. one MYDMA_STREAM_CMD ioctl: the driver arms rx, sends the
//      activations, streams the four weight lanes, and waits for all of it
//   4. compare rx with the answer computed on the CPU
//
// Build:  make -C app lineartest
// Run:    sudo insmod mydma.ko max_xfer=1048576
//         sudo ./lineartest

#include <fcntl.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <vector>

#include "mydma_uapi.h"

// y[N] = W[N][K] x[K]. N and K must be multiples of 128, K <= 3072.
constexpr unsigned N = 1024, K = 1024;
constexpr unsigned GROUP = 128, G = K / GROUP;   // K is split into G groups of 128
constexpr unsigned T = 16;                       // the tile is 16 outputs wide
constexpr unsigned LANES = MYDMA_W_NUM_CHANNELS; // 4 weight DMAs
// Per lane: N/(T*LANES) tiles x G groups x (one scale beat + 128 rows of 16 bytes)
constexpr uint32_t LANE_BYTES = (N / (T * LANES)) * G * (16 + GROUP * T);
constexpr uint32_t ACT_BYTES = K + 16 * G;       // codes, then one 16-byte word per scale
constexpr uint32_t RES_BYTES = N * 4;            // y[n] as fp32

static void check(bool ok, const char *what) {
    if (!ok) {
        std::perror(what);
        std::exit(1);
    }
}

static uint8_t *map(int fd, off_t offset, size_t bytes) {
    void *p = ::mmap(nullptr, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, offset);
    check(p != MAP_FAILED, "mmap");
    return static_cast<uint8_t *>(p);
}

// E4M3 code -> value * 2^9 as an exact integer (as in fp8_golden.E4M3_TO_INT9).
static int32_t dec(uint8_t c) {
    const unsigned e = (c >> 3) & 15, m = c & 7;
    const int32_t mag = e == 0 ? int32_t(m) : int32_t((8 + m) << (e - 1));
    return (c & 0x80) ? -mag : mag;
}

// What the hardware computes for one output (fp8_golden.golden_linear_q):
// an exact integer dot product per group, then fp32 scaling and summing in
// this exact order. volatile stops the compiler from fusing multiply-adds,
// so the result is bit-exact with the board.
static float reference(const uint8_t *w_row, const uint8_t *x, const float *sw, const float *sa) {
    volatile float acc = 0.0f;
    for (unsigned g = 0; g < G; ++g) {
        int64_t dot = 0;
        for (unsigned k = g * GROUP; k < (g + 1) * GROUP; ++k)
            dot += int64_t(dec(x[k])) * dec(w_row[k]);
        volatile float p = float(dot) * 0x1p-18f;
        volatile float s = sa[g] * sw[g];
        volatile float t = p * s;
        acc = acc + t;
    }
    return acc;
}

int main() {
    // ---- 1. open the driver and map its buffers ----
    const int fd = ::open("/dev/mydma", O_RDWR);
    check(fd >= 0, "open /dev/mydma (is mydma.ko loaded?)");

    mydma_info_args info{};
    check(::ioctl(fd, MYDMA_INFO_CMD, &info) == 0, "MYDMA_INFO_CMD");
    for (unsigned p = 0; p < LANES; ++p)
        if (!(info.w_mask & (1u << p)) || info.w_buf_bytes[p] < LANE_BYTES) {
            std::fprintf(stderr, "weight lane %u missing or too small\n", p);
            return 1;
        }

    uint8_t *tx = map(fd, MYDMA_TX_OFFSET, MYDMA_BUF_SIZE);
    uint8_t *rx = map(fd, MYDMA_RX_OFFSET, MYDMA_BUF_SIZE);
    uint8_t *lane[LANES];
    for (unsigned p = 0; p < LANES; ++p) lane[p] = map(fd, MYDMA_W_OFFSET(p), LANE_BYTES);

    // ---- 2. random inputs: FP8 codes for W and x, positive fp32 scales
    //         (s_w per 128x128 block of W, s_a per group of x) ----
    std::mt19937 rng(1);
    auto code = [&] {
        uint8_t c;
        do c = uint8_t(rng()); while ((c & 0x7f) == 0x7f);   // skip the NaN codes
        return c;
    };
    std::uniform_real_distribution<float> scale(1e-4f, 1e-2f);
    std::vector<uint8_t> W(N * K), x(K);
    std::vector<float> sw((N / GROUP) * G), sa(G);
    for (auto &c : W) c = code();
    for (auto &c : x) c = code();
    for (auto &s : sw) s = scale(rng);
    for (auto &s : sa) s = scale(rng);

    // Activations into tx: the K codes, then s_a[g] in 16-byte word 8G + g.
    std::memset(tx, 0, ACT_BYTES);
    std::memcpy(tx, x.data(), K);
    for (unsigned g = 0; g < G; ++g) std::memcpy(tx + K + 16 * g, &sa[g], 4);

    // Weights into the lanes (fp8_golden.pack_weight_streams): output tile j
    // (outputs 16j .. 16j+15) goes to lane j % 4. Per tile, per group: one
    // 16-byte beat with s_w in bytes 0-3, then 128 beats, one per k, holding
    // W[16j + c][k] in byte c.
    uint32_t pos[LANES] = {};
    for (unsigned j = 0; j < N / T; ++j) {
        uint8_t *l = lane[j % LANES];
        uint32_t &at = pos[j % LANES];
        for (unsigned g = 0; g < G; ++g) {
            std::memset(l + at, 0, 16);
            std::memcpy(l + at, &sw[(j * T / GROUP) * G + g], 4);
            at += 16;
            for (unsigned k = g * GROUP; k < (g + 1) * GROUP; ++k)
                for (unsigned c = 0; c < T; ++c) l[at++] = W[(j * T + c) * K + k];
        }
    }

    // ---- 3. one call: everything is already in the buffers ----
    std::memset(rx, 0, RES_BYTES);   // so a stale result can't pass
    mydma_stream_args st{};
    st.mask = MYDMA_W_MASK;          // all four weight lanes
    for (unsigned p = 0; p < LANES; ++p) {
        st.bytes[p] = LANE_BYTES;
        st.offset[p] = 0;            // start of each lane buffer (lets many layers stay resident)
    }
    st.act_bytes = ACT_BYTES;
    st.rx_bytes = RES_BYTES;
    check(::ioctl(fd, MYDMA_STREAM_CMD, &st) == 0, "MYDMA_STREAM_CMD (see dmesg)");
    std::printf("received %u result bytes, weights streamed in %.1f us\n", st.rx_bytes,
                st.elapsed_ns / 1e3);

    // ---- 4. check every output ----
    unsigned bad = 0;
    for (unsigned n = 0; n < N; ++n) {
        const float want = reference(&W[n * K], x.data(), &sw[(n / GROUP) * G], sa.data());
        float got;
        std::memcpy(&got, rx + 4 * n, 4);
        if (std::memcmp(&got, &want, 4) == 0) continue;
        if (bad++ < 5) std::printf("  y[%u]: got %.9g, expected %.9g\n", n, got, want);
    }
    const bool ok = st.rx_bytes == RES_BYTES && bad == 0;
    std::printf("%u of %u outputs wrong -> %s\n", bad, N, ok ? "PASS" : "FAIL");
    return ok ? 0 : 1;
}
