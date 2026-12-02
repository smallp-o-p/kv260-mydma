#!/usr/bin/env python3
"""
matmul_demo.py - one 16 x 16 FP8 matmul on the systolic array (hw/demos/matmul).

    C = A @ B      A: 16 x K, B: K x 16, both quantized to E4M3 (FP8)

On the board (matmul_demo bitstream loaded, mydma.ko inserted):

    sudo python3 matmul_demo.py            # K = 16, random A and B
    sudo python3 matmul_demo.py --k 256    # longer K
    sudo python3 matmul_demo.py --runs 100 # 100 random matmuls, all checked

On a PC, to make the vectors the simulation reads:

    python3 app/matmul_demo.py --dump hw/demos/matmul

What it does:
  1. Make A and B as float32, quantize every element to an E4M3 code
     (fp8_golden.e4m3_encode, the same rounding as PyTorch).
  2. Pack the stream: for each k, one 16-byte beat with column k of A, then
     one with row k of B. That is the whole input; there is no header.
  3. One MYDMA_XFER_CMD: MM2S sends the stream, the PL runs the matmul,
     S2MM brings back 256 int64 sums = C * 2^18, row by row.
  4. Check every sum against numpy on the same FP8 values (must be exact),
     and show how far FP8 moved the result from the float32 matmul.

Needs only numpy and fp8_golden.py (in qwen/ next to this file, or app/qwen/).
"""
from __future__ import annotations

import argparse
import ctypes
import fcntl
import mmap
import os
import sys
import time

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "qwen"))
from fp8_golden import E4M3_TO_INT9, e4m3_decode, e4m3_encode  # noqa: E402

N = 16                    # the array is 16 x 16
FRAC = 2 ** 18            # sums come back as C * 2^18
K_MAX = 2048              # no 48-bit sum can overflow up to here
BUF_SIZE = 1 << 20        # MYDMA_BUF_SIZE: the tx and rx buffers

# --------------------------------------------------------------------------- #
# The stream format (must match hw/demos/matmul/matmul_demo.v)
# --------------------------------------------------------------------------- #

def pack_stream(a_codes: np.ndarray, b_codes: np.ndarray) -> bytes:
    """A codes [16, K], B codes [K, 16] -> the input packet, 32 * K bytes.
    Beat 2k = column k of A (byte r = A[r, k]), beat 2k+1 = row k of B."""
    K = a_codes.shape[1]
    beats = np.empty((K, 2, N), dtype=np.uint8)
    beats[:, 0, :] = a_codes.T          # A column k
    beats[:, 1, :] = b_codes            # B row k
    return beats.tobytes()


def expected_sums(a_codes: np.ndarray, b_codes: np.ndarray) -> np.ndarray:
    """What the PL must return: int64 [16, 16] = (A @ B) * 2^18, exact.
    Every E4M3 value times 2^9 is an integer, so this is integer math."""
    ai = E4M3_TO_INT9[a_codes]          # NaN codes count as 0, like the PL
    bi = E4M3_TO_INT9[b_codes]
    return ai @ bi


def make_example(K: int, rng: np.random.Generator):
    """Random A, B (float32) and their E4M3 codes. Values around +-4 so the
    printout is readable; FP8 keeps 3 mantissa bits, so expect ~3% error."""
    a = rng.normal(0.0, 2.0, size=(N, K)).astype(np.float32)
    b = rng.normal(0.0, 2.0, size=(K, N)).astype(np.float32)
    return a, b, e4m3_encode(a), e4m3_encode(b)

# --------------------------------------------------------------------------- #
# /dev/mydma: only MYDMA_XFER_CMD (driver/mydma_uapi.h)
# --------------------------------------------------------------------------- #

class XferArgs(ctypes.Structure):
    _fields_ = [("tx_bytes", ctypes.c_uint32), ("rx_bytes", ctypes.c_uint32)]

# _IOWR('(', 0x29, mydma_xfer_args): dir 3 | size 8 | type '(' | nr 0x29
XFER_CMD = (3 << 30) | (ctypes.sizeof(XferArgs) << 16) | (ord("(") << 8) | 0x29


class Board:
    def __init__(self, dev="/dev/mydma"):
        self.fd = os.open(dev, os.O_RDWR)
        self.tx = mmap.mmap(self.fd, BUF_SIZE, offset=0)
        self.rx = mmap.mmap(self.fd, BUF_SIZE, offset=BUF_SIZE)

    def matmul(self, a_codes, b_codes) -> np.ndarray:
        """One matmul on the PL. Returns int64 [16, 16] = C * 2^18."""
        stream = pack_stream(a_codes, b_codes)
        out_bytes = N * N * 8
        self.tx[:len(stream)] = stream
        self.rx[:out_bytes] = bytes(out_bytes)       # so stale results can't pass
        args = XferArgs(len(stream), out_bytes)
        fcntl.ioctl(self.fd, XFER_CMD, args)         # MM2S out, S2MM back, wait
        if args.rx_bytes != out_bytes:
            raise RuntimeError(f"got {args.rx_bytes} result bytes, want {out_bytes}")
        return np.frombuffer(self.rx[:out_bytes], dtype="<i8").reshape(N, N).copy()

# --------------------------------------------------------------------------- #

def show(name, m, rows=4, cols=6):
    print(f"{name}  ({m.shape[0]} x {m.shape[1]}, top-left corner)")
    for r in range(min(rows, m.shape[0])):
        print("   " + " ".join(f"{v:9.4f}" for v in m[r, :cols]) + "  ...")


def dump_vectors(outdir: str, K: int, seed: int):
    """Write the files tb_matmul_demo.v reads: demo_in.hex (first line = beat
    count, then one 128-bit beat per line) and demo_out.hex (256 int64 sums)."""
    a, b, ac, bc = make_example(K, np.random.default_rng(seed))
    stream = pack_stream(ac, bc)
    with open(os.path.join(outdir, "demo_in.hex"), "w") as f:
        f.write(f"{len(stream) // 16:032x}\n")
        for i in range(0, len(stream), 16):
            f.write(stream[i:i + 16][::-1].hex() + "\n")   # byte 0 = bits 7:0
    with open(os.path.join(outdir, "demo_out.hex"), "w") as f:
        for v in expected_sums(ac, bc).ravel():
            f.write(f"{int(v) & (2**64 - 1):016x}\n")
    show("C = A @ B on the FP8 values (what the sim must print)",
         expected_sums(ac, bc) / FRAC)
    print(f">> wrote demo_in.hex ({len(stream) // 16} beats, K = {K}) and demo_out.hex to {outdir}")


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n")[1])
    p.add_argument("--k", type=int, default=16, help=f"inner dimension, 1..{K_MAX} (default 16)")
    p.add_argument("--runs", type=int, default=1, help="random matmuls to run and check (default 1)")
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--dump", metavar="DIR", help="write simulation vectors to DIR instead of running")
    args = p.parse_args()
    if not 1 <= args.k <= K_MAX:
        p.error(f"--k must be 1..{K_MAX}")

    if args.dump:
        dump_vectors(args.dump, args.k, args.seed)
        return 0

    rng = np.random.default_rng(args.seed)
    board = Board()
    bad = 0
    t_hw = 0.0
    for run in range(args.runs):
        a, b, ac, bc = make_example(args.k, rng)
        t0 = time.perf_counter()
        got = board.matmul(ac, bc)
        t_hw += time.perf_counter() - t0
        want = expected_sums(ac, bc)
        wrong = int(np.count_nonzero(got != want))
        bad += wrong
        if run == 0:
            show("A (float32)", a)
            show("A after FP8", e4m3_decode(ac))
            show("B after FP8", e4m3_decode(bc))
            show("C from the PL", got / FRAC)
            exact = a.astype(np.float64) @ b.astype(np.float64)
            err = np.abs(got / FRAC - exact).max() / np.abs(exact).max()
            print(f"PL vs numpy on the same FP8 values: {wrong} of {N * N} sums differ")
            print(f"PL vs float32 A @ B (the cost of FP8): max error {100 * err:.2f}% of max |C|")
        elif wrong:
            print(f"run {run}: {wrong} of {N * N} sums wrong")

    macs = args.runs * N * N * args.k
    print(f"{args.runs} matmul(s) of 16 x {args.k} by {args.k} x 16, "
          f"{1e3 * t_hw / args.runs:.3f} ms each including the ioctl ({macs / t_hw / 1e6:.1f} M MAC/s)")
    print("PASS" if bad == 0 else f"FAIL: {bad} sums wrong")
    return 0 if bad == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
