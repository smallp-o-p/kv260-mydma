"""
Qwen3-0.6B-FP8 on the KV260: transformers runs the model on the A53 cores
(embeddings, RMSNorm, RoPE, attention + KV cache, SiLU, residuals, sampling).
Every FP8 Linear is swapped for AccelLinear, which quantizes the activations on
the PS and hands codes + scales to a backend:

  "accel"   the board, through /dev/mydma (BoardBackend)
  "golden"  bit-exact software model of the PL (fp8_golden.py), for checking

Usage (see run_qwen.py):
    model = load_qwen3_fp8("/path/to/Qwen3-0.6B-FP8", backend="accel")
    out = model.generate(**tok("Hello", return_tensors="pt"), max_new_tokens=20, do_sample=False)
"""
from __future__ import annotations

import glob
import os
import time

import numpy as np
import torch
from torch import nn

import fp8_golden as g
import mydma

ATTN = ("q_proj", "k_proj", "v_proj", "o_proj")
MLP = ("gate_proj", "up_proj", "down_proj")
ALIGN = 4096          # each matrix starts 4 KiB aligned in the lane buffers (driver requires it)

# --------------------------------------------------------------------------- #
# Backends: upload(codes, scale_inv) -> handle, run(handle, a_codes, a_scale) -> fp32 [M, N]
# --------------------------------------------------------------------------- #


class BoardBackend:
    """upload(): packs a weight matrix into 4 per-lane streams and writes them
                 into the lane buffers once, at load, at the next free offset.
       run():    for each row: activation codes + scales into tx, one STREAM
                 call at that matrix's offset, FP32 results out of rx."""

    def __init__(self, dev: str = "/dev/mydma", T: int = 16):
        self.T = T
        self.dma = mydma.MyDma(dev)
        self.w = []                      # per handle: (N, K, offset, bytes per lane)
        self.cursor = 0                  # next free byte in every lane buffer
        self.tx = np.frombuffer(self.dma.tx, np.uint8)
        self.rx = np.frombuffer(self.dma.rx, np.float32)
        self.calls = 0                   # stats for run_qwen.py
        self.ioctl_s = 0.0
        self.weights_ns = 0

    def upload(self, codes: np.ndarray, scale_inv: np.ndarray) -> int:
        N, K = codes.shape
        streams = g.pack_weight_streams(codes, scale_inv, self.T, mydma.NUM_LANES)
        n = len(streams[0])
        off = self.cursor
        if off + n > self.dma.lane_bytes:
            raise MemoryError(
                f"weights don't fit in {self.dma.lane_bytes >> 20} MB per lane: "
                "reload mydma.ko with a bigger wbuf_mb (the full model needs about 150)")
        for lane, stream in zip(self.dma.lanes, streams):
            lane[off:off + n] = stream
        self.cursor = (off + n + ALIGN - 1) // ALIGN * ALIGN
        self.w.append((N, K, off, n))
        return len(self.w) - 1

    def run(self, handle, a_codes, a_scale):
        N, K, off, n = self.w[handle]
        G = K // g.GROUP
        act_bytes = K + 16 * G           # codes, then one 16-byte beat per s_a[g]
        codes = self.tx[:K]
        scales = self.tx[K:act_bytes].view(np.float32).reshape(G, 4)
        out = np.empty((a_codes.shape[0], N), np.float32)
        for m in range(a_codes.shape[0]):
            codes[:] = a_codes[m]
            scales[:] = 0
            scales[:, 0] = a_scale[m]
            t = time.perf_counter()
            got = self.dma.stream(off, n, act_bytes, 4 * N)
            self.ioctl_s += time.perf_counter() - t
            self.weights_ns += self.dma.args.elapsed_ns
            self.calls += 1
            if got != 4 * N:
                raise RuntimeError(f"got {got} result bytes, expected {4 * N}")
            out[m] = self.rx[:N]
        return out


class GoldenBackend:
    """Bit-exact emulation of the PL: returns exactly the bits the board must return."""

    def __init__(self):
        self.w = []

    def upload(self, codes, scale_inv):
        self.w.append((np.ascontiguousarray(codes), scale_inv.astype(np.float32)))
        return len(self.w) - 1

    def run(self, handle, a_codes, a_scale):
        codes, s = self.w[handle]
        return g.golden_linear_q(a_codes, a_scale, codes, s)


def make_backend(backend):
    if backend == "accel":
        return BoardBackend()
    if backend == "golden":
        return GoldenBackend()
    if isinstance(backend, str):
        raise ValueError(f"unknown backend {backend!r} (accel or golden)")
    return backend                       # an already-built backend object

# --------------------------------------------------------------------------- #
# Modules
# --------------------------------------------------------------------------- #


def _run(backend, handle, x2: torch.Tensor) -> torch.Tensor:
    """x2: [M, K] -> float32 [M, N]. Activation quantization happens here, on the PS."""
    a, sa = g.quantize_act(x2.detach().float().cpu().numpy())
    return torch.from_numpy(backend.run(handle, a, sa))


class AccelLinear(nn.Module):
    def __init__(self, backend, codes, scale_inv):
        super().__init__()
        self.backend = backend
        self.out_features, self.in_features = codes.shape
        self.handle = backend.upload(codes, scale_inv)

    def forward(self, x):
        y = _run(self.backend, self.handle, x.reshape(-1, self.in_features))
        return y.to(x.dtype).reshape(*x.shape[:-1], self.out_features)

    def extra_repr(self):
        return f"in={self.in_features}, out={self.out_features}, handle={self.handle}"


class FusedAccelLinear:
    """One accelerator call for several Linears that read the same input
    (q/k/v, gate/up). Weights are concatenated along N offline; every slice is
    a multiple of 128 rows, so the 128x128 scale blocks stay aligned.
    The first member called with a new input runs the fused matmul; the others
    return their slice of the cached result."""

    def __init__(self, backend, parts):
        self.backend = backend
        codes = np.concatenate([c for c, _ in parts], 0)
        scales = np.concatenate([s for _, s in parts], 0)
        self.handle = backend.upload(codes, scales)
        self.in_features = codes.shape[1]
        self.bounds = np.cumsum([0] + [c.shape[0] for c, _ in parts])
        self._key, self._y, self._left = None, None, 0

    def get(self, x, i):
        key = (x.data_ptr(), x._version, tuple(x.shape))
        if key != self._key or self._left == 0:
            self._y = _run(self.backend, self.handle, x.reshape(-1, self.in_features))
            self._key, self._left = key, len(self.bounds) - 1
        self._left -= 1
        y = self._y[:, self.bounds[i]:self.bounds[i + 1]]
        return y.to(x.dtype).reshape(*x.shape[:-1], -1)


class FusedSlice(nn.Module):
    def __init__(self, group, i):
        super().__init__()
        self.group, self.i = group, i

    def forward(self, x):
        return self.group.get(x, self.i)

# --------------------------------------------------------------------------- #
# Loader
# --------------------------------------------------------------------------- #


def _read_checkpoint(path):
    from safetensors import safe_open
    sd = {}
    for f in sorted(glob.glob(os.path.join(path, "*.safetensors"))):
        with safe_open(f, framework="pt") as fh:
            for k in fh.keys():
                sd[k] = fh.get_tensor(k)
    return sd


def _fp8(sd, prefix):
    w = sd.pop(prefix + ".weight")
    s = sd.pop(prefix + ".weight_scale_inv")
    assert w.dtype == torch.float8_e4m3fn, (prefix, w.dtype)
    return w.view(torch.uint8).numpy(), s.float().numpy()


def _quantize_lm_head(head):
    """lm_head is BF16 in the checkpoint. Quantizing it the same way as the other
    weights halves the biggest single read per token (155 MB instead of 311 MB)."""
    N, K = head.shape
    codes = np.empty((N, K), np.uint8)
    s = np.empty((N // g.GROUP, K // g.GROUP), np.float32)
    for r in range(0, N, 4096):          # 4096 rows: about 200 MB peak per chunk
        c, sc = g.quantize_weight_blockwise(head[r:r + 4096].float().numpy())
        codes[r:r + len(c)] = c
        s[r // g.GROUP:r // g.GROUP + len(sc)] = sc
    return codes, s


def load_qwen3_fp8(path, backend="accel", fuse=True, lm_head_fp8=True, dtype=torch.bfloat16,
                   lm_head_cache=None):
    """Builds Qwen3 from config (no transformers FP8 quantizer involved), loads the
    BF16 tensors normally and routes every FP8 Linear to the backend.
    lm_head_fp8=False keeps lm_head on the CPU in BF16.
    lm_head_cache: an .npz path. If it exists, the FP8 lm_head is loaded from it;
    otherwise lm_head is quantized and saved there. Delete it if the model changes."""
    from transformers import AutoConfig, AutoModelForCausalLM
    backend = make_backend(backend)
    cfg = AutoConfig.from_pretrained(path)
    qc = getattr(cfg, "quantization_config", None) or {}
    if qc:
        assert qc.get("weight_block_size", [128, 128]) == [128, 128], qc
        assert qc.get("activation_scheme", "dynamic") == "dynamic", qc
        del cfg.quantization_config
    with torch.device("meta"):
        model = AutoModelForCausalLM.from_config(cfg, dtype=dtype)
    sd = _read_checkpoint(path)

    for i, layer in enumerate(model.model.layers):
        at, ml = layer.self_attn, layer.mlp
        p = f"model.layers.{i}"
        w = {n: _fp8(sd, f"{p}.self_attn.{n}") for n in ATTN}
        w.update({n: _fp8(sd, f"{p}.mlp.{n}") for n in MLP})
        if fuse:
            qkv = FusedAccelLinear(backend, [w["q_proj"], w["k_proj"], w["v_proj"]])
            at.q_proj, at.k_proj, at.v_proj = (FusedSlice(qkv, j) for j in range(3))
            gu = FusedAccelLinear(backend, [w["gate_proj"], w["up_proj"]])
            ml.gate_proj, ml.up_proj = FusedSlice(gu, 0), FusedSlice(gu, 1)
        else:
            for n in ("q_proj", "k_proj", "v_proj"):
                setattr(at, n, AccelLinear(backend, *w[n]))
            ml.gate_proj = AccelLinear(backend, *w["gate_proj"])
            ml.up_proj = AccelLinear(backend, *w["up_proj"])
        at.o_proj = AccelLinear(backend, *w["o_proj"])
        ml.down_proj = AccelLinear(backend, *w["down_proj"])

    emb_key = "model.embed_tokens.weight"
    head = sd.pop("lm_head.weight", None)
    if head is None:
        head = sd[emb_key]               # tied in Qwen3-0.6B
    if lm_head_fp8:
        if lm_head_cache and os.path.exists(lm_head_cache):
            z = np.load(lm_head_cache)
            codes, s = z["codes"], z["scales"]
        else:
            codes, s = _quantize_lm_head(head)
            if lm_head_cache:
                np.savez(lm_head_cache, codes=codes, scales=s)
        model.lm_head = AccelLinear(backend, codes, s)
    else:
        sd["lm_head.weight"] = head
    model.load_state_dict(sd, strict=False, assign=True)

    # rotary inv_freq is a non-persistent buffer: rebuild it on CPU
    model.model.rotary_emb = type(model.model.rotary_emb)(config=cfg)
    for n, t in list(model.named_parameters()) + list(model.named_buffers()):
        assert t.device.type != "meta", f"{n} was not loaded"
    model.config.tie_word_embeddings = False
    model.backend = backend
    return model.eval()


def accel_calls_per_token(model):
    """How many accelerator round trips one decode step costs."""
    mods = [m for m in model.modules() if isinstance(m, AccelLinear)]
    groups = {id(m.group) for m in model.modules() if isinstance(m, FusedSlice)}
    return len(mods) + len(groups)
