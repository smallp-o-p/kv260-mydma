#!/usr/bin/env python3
"""
Run Qwen3-0.6B-FP8 on the KV260 and time it.

On the board:
    sudo xmutil loadapp multi_hp
    sudo insmod mydma.ko max_xfer=1048576 wbuf_mb=192     # the model needs ~150 MB per lane
    export PYTHONUSERBASE=/var/lib/docker/work/pyuser/.local HF_HUB_OFFLINE=1
    sudo -E python3 run_qwen.py --selftest                 # quick hardware check, no model
    sudo -E python3 run_qwen.py --model /var/lib/docker/work/models/qwen3-fp8 \\
        --prompt "The capital of France is" -n 16

The first run quantizes lm_head and packs every weight matrix (about 2 minutes)
and saves the result in kv260-cache/ next to the model; later runs load that.
--backend golden runs the bit-exact software model instead of the board (any machine).
"""
from __future__ import annotations

import argparse
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import numpy as np

import fp8_golden as g


def selftest(dev):
    """Two random matrices through the board, every output bit checked against the
    golden model. The second one sits at a non-zero offset in the lane buffers."""
    from accel_qwen import BoardBackend
    rng = np.random.default_rng(0)
    be = BoardBackend(dev)
    ok = True
    for N, K in ((1024, 1024), (1024, 3072)):
        w = rng.standard_normal((N, K)).astype(np.float32) * 0.05
        codes, s = g.quantize_weight_blockwise(w)
        h = be.upload(codes, s)
        a, sa = g.quantize_act(rng.standard_normal((2, K)).astype(np.float32))
        got = be.run(h, a, sa)
        exp = g.golden_linear_q(a, sa, codes, s)
        bad = int(np.count_nonzero(got.view(np.uint32) != exp.view(np.uint32)))
        off = be.w[h][2]
        print(f"{N}x{K} at offset {off}: {bad} of {got.size} outputs wrong")
        ok &= bad == 0
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


def generate(args):
    import torch
    from transformers import AutoTokenizer, TextStreamer
    from accel_qwen import BoardBackend, accel_calls_per_token, load_qwen3_fp8

    torch.set_num_threads(os.cpu_count() or 4)
    backend = BoardBackend(args.dev) if args.backend == "accel" else args.backend

    t = time.perf_counter()
    tok = AutoTokenizer.from_pretrained(args.model)
    cache = args.cache
    if cache is None:
        cache = os.path.join(os.path.dirname(os.path.abspath(args.model)), "kv260-cache")
    model = load_qwen3_fp8(args.model, backend=backend, lm_head_fp8=not args.cpu_lm_head, cache=cache or None)
    load_s = time.perf_counter() - t
    print(f"loaded in {load_s:.1f} s, {accel_calls_per_token(model)} accelerator calls per token")
    if isinstance(backend, BoardBackend):
        print(f"weights use {backend.cursor / 2**20:.1f} of {backend.dma.lane_bytes >> 20} MB per lane")

    stamps = []

    class Timed(TextStreamer):
        def put(self, value):
            stamps.append(time.perf_counter())
            super().put(value)

    enc = tok(args.prompt, return_tensors="pt")
    ids = {k: enc[k] for k in ("input_ids", "attention_mask") if k in enc}
    n_prompt = ids["input_ids"].shape[1]
    b = model.backend
    calls0 = getattr(b, "calls", 0)
    t0 = time.perf_counter()
    with torch.no_grad():
        out = model.generate(**ids, max_new_tokens=args.n, do_sample=False,
                             streamer=Timed(tok, skip_prompt=True))
    total = time.perf_counter() - t0
    n_new = out.shape[1] - n_prompt

    # stamps[0] = prompt echoed, stamps[1] = first new token (prefill), then one per decode step
    print()
    if len(stamps) >= 2:
        print(f"prefill ({n_prompt} tokens): {stamps[1] - t0:.2f} s")
    if len(stamps) >= 3:
        steps = np.diff(stamps[1:])
        print(f"decode: {steps.mean():.3f} s/token ({1 / steps.mean():.2f} tok/s) over {len(steps)} tokens")
    print(f"total: {total:.1f} s for {n_new} new tokens")
    if isinstance(b, BoardBackend) and n_new:
        calls = b.calls - calls0
        print(f"accelerator: {calls} calls, {b.ioctl_s:.2f} s inside STREAM "
              f"({b.weights_ns / 1e9:.2f} s streaming weights), "
              f"{total - b.ioctl_s:.2f} s on the CPU")
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--model", default="/var/lib/docker/work/models/qwen3-fp8")
    ap.add_argument("--prompt", default="The capital of France is")
    ap.add_argument("-n", type=int, default=16, help="new tokens to generate")
    ap.add_argument("--backend", choices=("accel", "golden"), default="accel")
    ap.add_argument("--cpu-lm-head", action="store_true", help="keep lm_head on the CPU in BF16")
    ap.add_argument("--dev", default="/dev/mydma")
    ap.add_argument("--selftest", action="store_true", help="check the board on two random matrices and exit")
    ap.add_argument("--cache", default=None, metavar="DIR",
                    help="where to keep the quantized lm_head and packed weights (about 730 MB) so later "
                         "loads skip quantizing; default: kv260-cache next to the model dir; '' disables")
    args = ap.parse_args()
    return selftest(args.dev) if args.selftest else generate(args)


if __name__ == "__main__":
    sys.exit(main())
