"""
Bit-accurate golden model for the KV260 FP8 Linear datapath (Qwen3-0.6B-FP8).

This file is the *specification* of what the PL computes. The RTL is correct when
it produces exactly the same bits as `pl_linear_from_streams` for the same inputs.

Numerics (all agreed in the project chat):
  * Weights: E4M3 (fn) codes, one FP32 scale per 128x128 block (checkpoint's
    `weight_scale_inv`; despite the name you MULTIPLY by it).
  * Activations: dynamic, per token per 128-channel group.
        amax  = max|x|                     (fp32, exact)
        s_a   = fp32(amax / 448)           (fp32 divide, RNE); s_a = 1.0 if amax == 0
        y     = fp32(x / s_a)              (fp32 divide, RNE)
        code  = E4M3_RNE_saturate(y)
  * Level 1 (every tile pass): exact fixed-point sum of FP8xFP8 products over one
    128-wide K-group. Every E4M3 value v satisfies v * 2^9 = integer in
    [-245760, 245760] (18 bits + sign), so every product is an integer multiple of
    2^-18 below 2^36, and a 128-term sum fits a signed 44-bit accumulator.
  * Level 2 (once per K-group, per output):
        p    = fp32(iacc) * 2^-18          (one RNE rounding; the 2^-18 is exact)
        s    = fp32(s_a[m,g] * s_w[nb,g])  (fp32 multiply, RNE)
        t    = fp32(p * s)                 (fp32 multiply, RNE, NOT fused)
        acc  = fp32(acc + t)               (fp32 add, RNE), acc starts at +0.0,
                                           K-groups added in ascending g order
  * Output: the FP32 acc, written back to DDR as little-endian float32.

Layout of the weight streams (what the offline packer writes to DDR and the DMA
engines stream into the PL), for tile size T (8 or 16) and P weight ports:
  * W is [N, K] (PyTorch layout, out x in). The PL works on W^T tiles: rows = k,
    columns = n.
  * n-tile j covers output columns [j*T, (j+1)*T). n-tile j belongs to port j % P.
  * Each port's stream is, for every n-tile it owns (ascending j), for every
    K-group g (ascending):
        one 16-byte "scale beat": float32 s_w[(j*T)//128, g] in bytes 0..3, zeros after
        128/T weight tiles (k0 ascending), each T rows x T bytes,
        row r = k (k0 + r), byte c = E4M3 code of W[j*T + c, k]
  * The PL consumes the ports round-robin in "quads" of P n-tiles:
        for quad: for g: for p in 0..P-1: consume (scale beat + 128/T tiles) of
        n-tile quad*P + p from port p
    so each port only needs a FIFO of about 2 granules (2 * (16 + 128*T) bytes).
"""
from __future__ import annotations

import numpy as np

E4M3_MAX = 448.0
GROUP = 128           # K-group / weight block size
FRAC_BITS = 18        # level-1 accumulator LSB = 2^-18
ACC_BITS = 44         # signed level-1 accumulator width that is always enough

# --------------------------------------------------------------------------- #
# E4M3 (fn) codec
# --------------------------------------------------------------------------- #

def _build_tables():
    vals = np.empty(256, dtype=np.float64)
    ints = np.zeros(256, dtype=np.int64)   # value * 2^9, exact integer
    for b in range(256):
        s, e, m = b >> 7, (b >> 3) & 0xF, b & 7
        if e == 0xF and m == 7:
            vals[b] = np.nan
            continue
        mint = m if e == 0 else 8 + m          # 0..15
        E = max(e, 1)                          # 1..15
        v_int = mint << (E - 1)                # value * 2^9
        vals[b] = (-1.0 if s else 1.0) * v_int / 512.0
        ints[b] = -v_int if s else v_int
    return vals, ints

E4M3_TO_F64, E4M3_TO_INT9 = _build_tables()
_POS = E4M3_TO_F64[:127]                       # codes 0x00..0x7E, monotonic

def e4m3_decode(codes: np.ndarray) -> np.ndarray:
    """uint8 codes -> float32 values (exact)."""
    return E4M3_TO_F64[codes].astype(np.float32)

def e4m3_encode(x: np.ndarray) -> np.ndarray:
    """float32 -> E4M3 codes, round-to-nearest-even, saturating to +-448.
    Matches torch `x.clamp(-448, 448).to(torch.float8_e4m3fn)` bit for bit."""
    x = np.asarray(x, dtype=np.float32)
    if np.isnan(x).any():
        raise ValueError("NaN reached the FP8 encoder")
    a = np.minimum(np.abs(x).astype(np.float64), E4M3_MAX)
    hi = np.clip(np.searchsorted(_POS, a, side="left"), 0, 126)
    lo = np.maximum(hi - 1, 0)
    d_lo = a - _POS[lo]
    d_hi = _POS[hi] - a
    pick_hi = (d_hi < d_lo) | ((d_hi == d_lo) & (hi % 2 == 0))
    code = np.where(pick_hi, hi, lo).astype(np.uint8)
    code |= np.where(np.signbit(x), 0x80, 0).astype(np.uint8)
    return code

# --------------------------------------------------------------------------- #
# Quantizers
# --------------------------------------------------------------------------- #

def quantize_act(x: np.ndarray):
    """x: float32 [M, K] -> (codes uint8 [M, K], scales float32 [M, K//128])."""
    x = np.asarray(x, dtype=np.float32)
    M, K = x.shape
    assert K % GROUP == 0
    xg = x.reshape(M, K // GROUP, GROUP)
    amax = np.abs(xg).max(axis=-1)
    s = np.where(amax > 0, amax / np.float32(E4M3_MAX), np.float32(1.0)).astype(np.float32)
    y = (xg / s[..., None]).astype(np.float32)
    return e4m3_encode(y).reshape(M, K), s

def quantize_weight_blockwise(w: np.ndarray):
    """Offline block quantizer (same scheme as the checkpoint). Used for lm_head
    and for synthetic tests. w: float [N, K] -> (codes [N, K], scale_inv [N/128, K/128])."""
    w = np.asarray(w, dtype=np.float32)
    N, K = w.shape
    assert N % GROUP == 0 and K % GROUP == 0
    wb = w.reshape(N // GROUP, GROUP, K // GROUP, GROUP)
    amax = np.abs(wb).max(axis=(1, 3))
    s = np.where(amax > 0, amax / np.float32(E4M3_MAX), np.float32(1.0)).astype(np.float32)
    y = (wb / s[:, None, :, None]).astype(np.float32)
    return e4m3_encode(y).reshape(N, K), s

# --------------------------------------------------------------------------- #
# Fast golden Linear (whole matrix at once). Bit-identical to the streamed model.
# --------------------------------------------------------------------------- #

def level1_group_sums(a_codes, w_codes):
    """Exact level-1 sums. a [M,K], w [N,K] codes -> int64 [M, G, N] in units of 2^-18.
    float64 BLAS is exact here: every partial sum is an integer below 2^44 < 2^53."""
    M, K = a_codes.shape
    N = w_codes.shape[0]
    G = K // GROUP
    A = E4M3_TO_INT9[a_codes].astype(np.float64).reshape(M, G, GROUP)
    W = E4M3_TO_INT9[w_codes].astype(np.float64).reshape(N, G, GROUP)
    out = np.einsum("mgk,ngk->mgn", A, W, optimize=True)
    return out.astype(np.int64)

def level2(iacc, a_scale, w_scale_inv, N):
    """iacc int64 [M, G, N]; a_scale [M, G]; w_scale_inv [N/128, G] -> float32 [M, N]."""
    M, G, _ = iacc.shape
    col_blk = np.arange(N) // GROUP
    acc = np.zeros((M, N), dtype=np.float32)
    two_m18 = np.float32(2.0 ** -FRAC_BITS)
    for g in range(G):
        p = iacc[:, g, :].astype(np.float32) * two_m18
        s = (a_scale[:, g][:, None] * w_scale_inv[col_blk, g][None, :]).astype(np.float32)
        t = (p * s).astype(np.float32)
        acc = (acc + t).astype(np.float32)
    return acc

def golden_linear_q(a_codes, a_scale, w_codes, w_scale_inv, max_elems=1 << 24):
    """Pre-quantized activations in, FP32 out: exactly what the PL returns.
    Columns are independent, so N is processed in 128-aligned chunks to bound memory
    (the [M, G, N] level-1 array for lm_head at M=512 would otherwise be ~5 GB)."""
    M, K = a_codes.shape
    N = w_codes.shape[0]
    G = K // GROUP
    step = max(GROUP, (max_elems // max(M * G, 1)) // GROUP * GROUP)
    if step >= N:
        return level2(level1_group_sums(a_codes, w_codes), a_scale, w_scale_inv, N)
    out = np.empty((M, N), dtype=np.float32)
    for n0 in range(0, N, step):
        n1 = min(N, n0 + step)
        out[:, n0:n1] = level2(level1_group_sums(a_codes, w_codes[n0:n1]), a_scale,
                               w_scale_inv[n0 // GROUP:(n1 + GROUP - 1) // GROUP], n1 - n0)
    return out

def golden_linear(x, w_codes, w_scale_inv):
    """float32 activations [M, K] in (quantized on the PS), FP32 [M, N] out."""
    a, sa = quantize_act(x)
    return golden_linear_q(a, sa, w_codes, w_scale_inv)

# --------------------------------------------------------------------------- #
# Offline packer + stream-consuming PL model (checks the DDR/DMA layout)
# --------------------------------------------------------------------------- #

def pack_weight_streams(w_codes, w_scale_inv, T=16, ports=4) -> list[bytes]:
    """Returns a list of `ports` bytes objects, one per HP-port DMA buffer."""
    N, K = w_codes.shape
    assert GROUP % T == 0 and N % (T * ports) == 0 and K % GROUP == 0
    G = K // GROUP
    wt = np.ascontiguousarray(w_codes.T)                 # [K, N]
    bufs = [bytearray() for _ in range(ports)]
    for j in range(N // T):
        p = j % ports
        n0 = j * T
        for g in range(G):
            beat = np.zeros(16, dtype=np.uint8)
            beat[:4] = np.frombuffer(np.float32(w_scale_inv[n0 // GROUP, g]).tobytes(), np.uint8)
            bufs[p] += beat.tobytes()
            for k0 in range(g * GROUP, (g + 1) * GROUP, T):
                bufs[p] += wt[k0:k0 + T, n0:n0 + T].tobytes()   # row = k, col = n
    return [bytes(b) for b in bufs]

def stream_bytes_per_port(N, K, T=16, ports=4):
    G = K // GROUP
    return (N // T // ports) * G * (16 + GROUP * T)

class _Port:
    def __init__(self, buf):
        self.buf, self.pos = memoryview(buf), 0
    def take(self, n):
        out = self.buf[self.pos:self.pos + n]
        assert len(out) == n, "stream underrun"
        self.pos += n
        return np.frombuffer(out, dtype=np.uint8)

def pl_linear_from_streams(port_bufs, a_codes, a_scale, N, K, T=16, check_acc_width=True):
    """Model of the PL: consumes the port streams in hardware order, tile by tile.
    a_codes [M, K] uint8, a_scale [M, K/128] float32 -> float32 [M, N].
    M may be anything; the PL processes it in row tiles of T (decode: M = 1)."""
    P = len(port_bufs)
    ports = [_Port(b) for b in port_bufs]
    M = a_codes.shape[0]
    G = K // GROUP
    A = E4M3_TO_INT9[a_codes]                            # int64 [M, K]
    out = np.zeros((M, N), dtype=np.float32)
    two_m18 = np.float32(2.0 ** -FRAC_BITS)
    lim = 1 << (ACC_BITS - 1)
    for quad in range(N // T // P):
        facc = [np.zeros((M, T), dtype=np.float32) for _ in range(P)]   # level-2 banks
        for g in range(G):
            for p in range(P):
                j = quad * P + p
                s_w = np.frombuffer(ports[p].take(16)[:4].tobytes(), np.float32)[0]
                iacc = np.zeros((M, T), dtype=np.int64)                # level-1 bank
                for k0 in range(g * GROUP, (g + 1) * GROUP, T):
                    tile = ports[p].take(T * T).reshape(T, T)           # [k, n]
                    iacc += A[:, k0:k0 + T] @ E4M3_TO_INT9[tile]         # one tile pass
                    if check_acc_width:
                        assert np.all((iacc >= -lim) & (iacc < lim)), "44-bit overflow"
                pv = iacc.astype(np.float32) * two_m18
                s = (a_scale[:, g] * s_w).astype(np.float32)[:, None]
                facc[p] = (facc[p] + (pv * s).astype(np.float32)).astype(np.float32)
        for p in range(P):
            j = quad * P + p
            out[:, j * T:(j + 1) * T] = facc[p]
    for pt in ports:
        assert pt.pos == len(pt.buf), "stream not fully consumed"
    return out

# --------------------------------------------------------------------------- #
# References for tolerance checks
# --------------------------------------------------------------------------- #

def dequant_weight(w_codes, w_scale_inv):
    N, K = w_codes.shape
    s = np.repeat(np.repeat(w_scale_inv, GROUP, 0), GROUP, 1)
    return e4m3_decode(w_codes).astype(np.float64) * s

def ideal_linear(x, w_codes, w_scale_inv):
    """Same quantization, float64 everywhere: isolates the PL's rounding error."""
    a, sa = quantize_act(x)
    xa = e4m3_decode(a).astype(np.float64) * np.repeat(sa, GROUP, 1)
    return xa @ dequant_weight(w_codes, w_scale_inv).T

def transformers_cpu_linear(x, w_codes, w_scale_inv):
    """What transformers does on a CPU: dequantize W to BF16, no activation quant."""
    import ml_dtypes
    bf16 = ml_dtypes.bfloat16
    W = dequant_weight(w_codes, w_scale_inv).astype(np.float32).astype(bf16).astype(np.float64)
    X = np.asarray(x, np.float32).astype(bf16).astype(np.float64)
    return (X @ W.T).astype(np.float32).astype(bf16).astype(np.float32)

# --------------------------------------------------------------------------- #
# RTL test vectors
# --------------------------------------------------------------------------- #

def dump_vectors(path, M=16, N=128, K=256, T=16, ports=4, seed=0):
    """Writes hex files an RTL testbench can $readmemh:
       port<p>.hex  - weight stream per port, one 128-bit beat per line
       act.hex      - activation codes, one row of K bytes per line
       act_scale.hex- float32 scales [M, K/128], one per line
       out.hex      - expected float32 outputs [M, N], row-major, one per line"""
    import os
    rng = np.random.default_rng(seed)
    w = rng.standard_normal((N, K)).astype(np.float32) * 0.05
    w_codes, w_s = quantize_weight_blockwise(w)
    x = (rng.standard_normal((M, K)) * rng.lognormal(0, 1, (1, K))).astype(np.float32)
    a, sa = quantize_act(x)
    bufs = pack_weight_streams(w_codes, w_s, T, ports)
    y = pl_linear_from_streams(bufs, a, sa, N, K, T)
    os.makedirs(path, exist_ok=True)
    for p, b in enumerate(bufs):
        with open(f"{path}/port{p}.hex", "w") as f:
            for i in range(0, len(b), 16):
                f.write(b[i:i + 16][::-1].hex() + "\n")   # byte 0 = LSB of the beat
    with open(f"{path}/act.hex", "w") as f:
        for row in a:
            f.write(row[::-1].tobytes().hex() + "\n")
    np.savetxt(f"{path}/act_scale.hex", sa.view(np.uint32).reshape(-1), fmt="%08x")
    np.savetxt(f"{path}/out.hex", y.view(np.uint32).reshape(-1), fmt="%08x")
    return y
