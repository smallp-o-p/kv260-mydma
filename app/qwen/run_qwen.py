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

Decoding uses the lean decoder in lean_qwen.py (FP32 on the CPU, preallocated KV
cache, no generate()). --hf runs transformers' generate() instead, for comparison.
--profile [N] adds a cProfile of the generation (top N functions by own time).
--breakdown prints decode time per token split by op (norms, RoPE, attention, ...),
which is what moving those ops into the PL would save. --ctx N times decode as if
N tokens of context were already cached (the output text is then meaningless).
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


def check_quantizer(rng):
    """accel_qwen.quantize_act_t (torch) must match fp8_golden.quantize_act (numpy)
    bit for bit, on this machine's torch build. Includes ties and subnormals."""
    import torch
    from accel_qwen import quantize_act_t
    K = 1024
    rows = [rng.standard_normal(K) * 10.0 ** rng.uniform(-6, 4) for _ in range(60)]
    rows.append(np.zeros(K))
    rows.append(np.r_[rng.standard_normal(K - 1) * 1e-3, -1e3])
    vals = g.E4M3_TO_F64[np.r_[0:127, 128:255]]              # every finite code ...
    mids = (vals[:-1] + vals[1:]) / 2                         # ... and every tie between them
    t = np.r_[vals, mids, -mids, [448.0]]
    rows.append(np.resize(t, 4 * K)[:K])
    rows.append(np.resize(t, 4 * K)[K:2 * K])
    rows.append(np.resize(t, 4 * K)[2 * K:3 * K])
    x = np.array(rows, np.float32)
    a, sa = g.quantize_act(x)
    codes, beats = quantize_act_t(torch.from_numpy(x))
    bad = int(np.count_nonzero(codes.numpy() != a)) + \
        int(np.count_nonzero(beats[:, :, 0].numpy().view(np.uint32) != sa.view(np.uint32))) + \
        int(np.count_nonzero(beats[:, :, 1:].numpy()))
    print(f"torch activation quantizer: {bad} of {a.size + sa.size} values differ from the golden model")
    return bad == 0


def selftest(dev):
    """Two random matrices through the board, every output bit checked against the
    golden model. The second one sits at a non-zero offset in the lane buffers.
    Both paths into the board are checked: run() (numpy) and run_t() (torch)."""
    import torch
    from accel_qwen import BoardBackend
    rng = np.random.default_rng(0)
    ok = check_quantizer(rng)
    be = BoardBackend(dev)
    for N, K in ((1024, 1024), (1024, 3072)):
        w = rng.standard_normal((N, K)).astype(np.float32) * 0.05
        codes, s = g.quantize_weight_blockwise(w)
        h = be.upload(codes, s)
        x = rng.standard_normal((2, K)).astype(np.float32)
        a, sa = g.quantize_act(x)
        exp = g.golden_linear_q(a, sa, codes, s)
        off = be.w[h][2]
        for name, got in (("run", be.run(h, a, sa)), ("run_t", be.run_t(h, torch.from_numpy(x)).numpy())):
            bad = int(np.count_nonzero(got.view(np.uint32) != exp.view(np.uint32)))
            print(f"{N}x{K} at offset {off}, {name}: {bad} of {got.size} outputs wrong")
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
    model = load_qwen3_fp8(args.model, backend=backend, lm_head_fp8=not args.cpu_lm_head,
                           dtype=torch.float32 if args.fp32 else torch.bfloat16,
                           lm_head_cache=args.lm_head_cache or os.path.join(args.model, "lm_head_fp8.npz"))
    lean = None
    if not args.hf:
        from lean_qwen import LeanQwen3
        lean = LeanQwen3(model)
    load_s = time.perf_counter() - t
    print(f"loaded in {load_s:.1f} s, {accel_calls_per_token(model)} accelerator calls per token, "
          f"{'transformers generate()' if lean is None else 'lean decoder'}")
    b = model.backend
    if isinstance(b, BoardBackend):
        print(f"weights use {b.cursor / 2**20:.1f} of {b.dma.lane_bytes >> 20} MB per lane")

    enc = tok(args.prompt, return_tensors="pt")
    n_prompt = enc["input_ids"].shape[1]
    stamps = []                       # one per new token: stamps[0] = end of prefill
    keys = ("calls", "ioctl_s", "weights_ns", "quant_s", "copy_s")
    t_stats = {k: getattr(b, k, 0) for k in keys}
    dec_stats = {}                    # backend stats at the end of prefill (--breakdown)
    if args.breakdown:
        if lean is None:
            raise SystemExit("--breakdown needs the lean decoder (drop --hf)")
        lean.prof = {}

    if lean is None:
        class Timed(TextStreamer):
            def put(self, value):
                if self.next_tokens_are_prompt is False:     # skip the prompt echo
                    stamps.append(time.perf_counter())
                super().put(value)

        def run():
            ids = {k: enc[k] for k in ("input_ids", "attention_mask") if k in enc}
            with torch.inference_mode():
                out = model.generate(**ids, max_new_tokens=args.n, do_sample=False,
                                     streamer=Timed(tok, skip_prompt=True))
            return out.shape[1] - n_prompt
    else:
        eos = model.generation_config.eos_token_id
        new = []

        def run():
            printed = 0

            def show(t):
                nonlocal printed
                stamps.append(time.perf_counter())
                if len(stamps) == 1:
                    dec_stats.update({k: getattr(b, k, 0) for k in keys})
                new.append(t)
                text = tok.decode(new, skip_special_tokens=True)
                if not text.endswith("\ufffd"):            # wait for the rest of a multi-byte char
                    print(text[printed:], end="", flush=True)
                    printed = len(text)
            lean.generate(enc["input_ids"][0], args.n, eos=eos, on_token=show, start_pos=args.ctx)
            return len(new)

    prof = None
    if args.profile:
        import cProfile
        prof = cProfile.Profile()
    t0 = time.perf_counter()
    if prof:
        prof.enable()
    n_new = run()
    if prof:
        prof.disable()
    total = time.perf_counter() - t0

    print()
    if stamps:
        print(f"prefill ({n_prompt} tokens): {stamps[0] - t0:.2f} s")
    if len(stamps) >= 2:
        steps = np.diff(stamps)
        print(f"decode: {steps.mean():.3f} s/token ({1 / steps.mean():.2f} tok/s) over {len(steps)} tokens")
    print(f"total: {total:.1f} s for {n_new} new tokens")
    if isinstance(b, BoardBackend) and n_new:
        d = {k: getattr(b, k) - v for k, v in t_stats.items()}
        acc = d["ioctl_s"] + d["quant_s"] + d["copy_s"]
        print(f"accelerator: {d['calls']} calls, {d['ioctl_s']:.2f} s inside STREAM "
              f"({d['weights_ns'] / 1e9:.2f} s streaming weights), "
              f"{d['quant_s']:.2f} s quantizing into tx, {d['copy_s']:.2f} s reading rx; "
              f"{total - acc:.2f} s everything else on the CPU")
    if args.breakdown and len(stamps) >= 2:
        print_breakdown(lean.prof, b, dec_stats, len(stamps) - 1, stamps[-1] - stamps[0],
                        args.ctx + n_prompt)
    if prof:
        import pstats
        print()
        pstats.Stats(prof).sort_stats("tottime").print_stats(args.profile)
    return 0


def print_breakdown(prof, b, before, n, wall, ctx):
    """Decode time per token by op, and which stage of the on-chip plan removes it."""
    from accel_qwen import BoardBackend
    ms = lambda s: 1e3 * s / n
    rows = []
    mm = prof.get("matmul", 0.0) + prof.get("lm_head", 0.0)
    if isinstance(b, BoardBackend):
        d = {k: getattr(b, k) - v for k, v in before.items()}
        w = d["weights_ns"] / 1e9
        rows += [("weights streaming (inside STREAM)", w, "PL: PR #8 / DDR"),
                 (f"STREAM call overhead ({d['calls'] // n} calls/token)", d["ioctl_s"] - w, "stage 1: fewer calls"),
                 ("activation quantize + write tx", d["quant_s"], "stage 1"),
                 ("result readback from rx", d["copy_s"], "stage 1")]
        mm -= d["ioctl_s"] + d["quant_s"] + d["copy_s"]
    rows += [("matmul glue in Python" if rows else "matmuls (golden model, CPU)", mm, ""),
             ("rmsnorm (input, post-attn, final)", prof.get("rmsnorm", 0.0), "stage 1"),
             ("residual adds", prof.get("residual", 0.0), "stage 1"),
             ("silu(gate) * up", prof.get("silu_mul", 0.0), "stage 1"),
             ("argmax", prof.get("argmax", 0.0), "stage 1"),
             ("qk-norm", prof.get("qk_norm", 0.0), "stage 2"),
             ("rope", prof.get("rope", 0.0), "stage 2"),
             ("kv cache write", prof.get("kv_write", 0.0), "stage 2"),
             ("attention: scores, softmax, p.V", prof.get("attention", 0.0), "stage 2"),
             ("embedding lookup", prof.get("embedding", 0.0), "stays on the PS")]
    rows.append(("everything else (detokenize, print, loop)", wall - sum(r[1] for r in rows), ""))
    print(f"\ndecode breakdown: {n} tokens, context {ctx}..{ctx + n}, {ms(wall):.1f} ms/token")
    for name, s, note in rows:
        print(f"  {name:44s} {ms(s):8.2f} ms  {100 * s / wall:5.1f}%  {note}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--model", default="/var/lib/docker/work/models/qwen3-fp8")
    ap.add_argument("--prompt", default="The capital of France is")
    ap.add_argument("-n", type=int, default=16, help="new tokens to generate")
    ap.add_argument("--backend", choices=("accel", "golden"), default="accel")
    ap.add_argument("--cpu-lm-head", action="store_true", help="keep lm_head on the CPU in BF16")
    ap.add_argument("--lm-head-cache", metavar="NPZ",
                    help="quantized lm_head file, written on the first run (default: <model>/lm_head_fp8.npz)")
    ap.add_argument("--dev", default="/dev/mydma")
    ap.add_argument("--selftest", action="store_true", help="check the board on two random matrices and exit")
    ap.add_argument("--hf", action="store_true",
                    help="decode with transformers generate() instead of the lean decoder (slower; for comparison)")
    ap.add_argument("--fp32", action="store_true", help="with --hf: run the CPU side in FP32 instead of BF16")
    ap.add_argument("--profile", type=int, nargs="?", const=30, default=0, metavar="N",
                    help="cProfile the generation and print the top N functions by own time (default 30)")
    ap.add_argument("--breakdown", action="store_true",
                    help="print decode time per token split by op (lean decoder only)")
    ap.add_argument("--ctx", type=int, default=0, metavar="N",
                    help="decode as if N tokens of (zero) context were already cached; for timing only")
    args = ap.parse_args()
    return selftest(args.dev) if args.selftest else generate(args)


if __name__ == "__main__":
    sys.exit(main())
