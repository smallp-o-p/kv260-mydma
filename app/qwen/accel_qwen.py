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
import hashlib
import inspect
import json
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
        self.tx_t = torch.frombuffer(self.dma.tx, dtype=torch.uint8)     # same memory, torch views
        self.tx_f = torch.frombuffer(self.dma.tx, dtype=torch.float32)
        self.rx_t = torch.frombuffer(self.dma.rx, dtype=torch.float32)
        self.calls = 0                   # stats for run_qwen.py
        self.ioctl_s = 0.0
        self.weights_ns = 0
        self.quant_s = 0.0               # run_t(): quantizing + writing tx
        self.copy_s = 0.0                # run_t(): reading results out of rx
        self._replay = None              # handle table from a weight cache, see load_image()

    # Weight cache: the packed lane buffers, exactly as upload() leaves them, so a
    # later load skips quantizing and packing. lanes.bin = lane 0..3, each `cursor`
    # bytes; manifest.json = key + handle table (written last, so a half-written
    # cache is never used).

    def cache_key(self):
        return {"T": self.T, "lanes": mydma.NUM_LANES, "align": ALIGN}

    def load_image(self, d, key) -> bool:
        try:
            with open(os.path.join(d, "manifest.json")) as f:
                m = json.load(f)
        except (OSError, ValueError):
            return False
        if m.get("key") != key:
            return False
        cur = m["cursor"]
        if cur > self.dma.lane_bytes:
            print(f"weight cache needs {cur >> 20} MB per lane, driver has {self.dma.lane_bytes >> 20}")
            return False
        path = os.path.join(d, "lanes.bin")
        if not os.path.exists(path) or os.path.getsize(path) != cur * len(self.dma.lanes):
            return False
        chunk = 8 << 20
        with open(path, "rb", buffering=0) as f:
            for lane in self.dma.lanes:
                mv = memoryview(lane)
                for i in range(0, cur, chunk):
                    want = min(chunk, cur - i)
                    if f.readinto(mv[i:i + want]) != want:
                        return False
                mv.release()
        self._replay = [tuple(e) for e in m["w"]]
        self.cursor = cur
        return True

    def end_replay(self):
        if self._replay is not None and len(self.w) != len(self._replay):
            raise RuntimeError(f"weight cache has {len(self._replay)} matrices, model used {len(self.w)}")
        self._replay = None

    def save_image(self, d, key):
        os.makedirs(d, exist_ok=True)
        tmp = os.path.join(d, "lanes.bin.tmp")
        with open(tmp, "wb") as f:
            for lane in self.dma.lanes:
                mv = memoryview(lane)
                f.write(mv[:self.cursor])
                mv.release()
        man = os.path.join(d, "manifest.json")
        if os.path.exists(man):
            os.remove(man)
        os.replace(tmp, os.path.join(d, "lanes.bin"))
        with open(man + ".tmp", "w") as f:
            json.dump({"key": key, "cursor": self.cursor, "w": [list(map(int, e)) for e in self.w]}, f)
        os.replace(man + ".tmp", man)

    def upload(self, codes: np.ndarray, scale_inv: np.ndarray) -> int:
        N, K = codes.shape
        if self._replay is not None:                 # lane buffers came from load_image()
            e = self._replay[len(self.w)]
            if (N, K) != e[:2]:
                raise RuntimeError(f"weight cache out of step: expected {e[:2]}, got {(N, K)}")
            self.w.append(e)
            return len(self.w) - 1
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

    def run_t(self, handle, x: torch.Tensor) -> torch.Tensor:
        """Same as run(), from FP32 activations [M, K] as a torch tensor: quantizes
        with quantize_act_t() and writes codes and scale beats straight into tx."""
        N, K, off, n = self.w[handle]
        t0 = time.perf_counter()
        codes, beats = quantize_act_t(x)                     # [M, K] uint8, [M, G, 4] fp32
        M, G = beats.shape[0], beats.shape[1]
        act_bytes = K + 16 * G
        tx_codes = self.tx_t[:K]
        tx_beats = self.tx_f[K // 4:act_bytes // 4]
        out = torch.empty(M, N)
        rx = self.rx_t[:N]
        dt_q = dt_io = dt_c = 0.0
        for m in range(M):
            tx_codes.copy_(codes[m])
            tx_beats.copy_(beats[m].reshape(-1))
            t1 = time.perf_counter()
            got = self.dma.stream(off, n, act_bytes, 4 * N)
            t2 = time.perf_counter()
            self.weights_ns += self.dma.args.elapsed_ns
            if got != 4 * N:
                raise RuntimeError(f"got {got} result bytes, expected {4 * N}")
            out[m].copy_(rx)
            t3 = time.perf_counter()
            dt_q += t1 - t0
            dt_io += t2 - t1
            dt_c += t3 - t2
            t0 = t3
        self.calls += M
        self.quant_s += dt_q
        self.ioctl_s += dt_io
        self.copy_s += dt_c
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


def quantize_act_t(x: torch.Tensor):
    """fp8_golden.quantize_act() in torch, bit for bit (run_qwen.py --selftest checks
    it on the board): x FP32 [M, K] -> (codes uint8 [M, K], beats FP32 [M, G, 4])
    where beats[m, g] = (s_a[m, g], 0, 0, 0) is the 16-byte scale beat the PL reads."""
    M, K = x.shape
    G = K // g.GROUP
    xg = x.reshape(M, G, g.GROUP)
    amax = xg.abs().amax(-1)
    s = torch.where(amax > 0, amax / _E4M3_MAX, _ONE)
    y = (xg / s.unsqueeze(-1)).clamp_(-g.E4M3_MAX, g.E4M3_MAX)
    codes = y.to(torch.float8_e4m3fn).view(torch.uint8).reshape(M, K)
    beats = torch.zeros(M, G, 4)
    beats[:, :, 0] = s
    return codes, beats


_E4M3_MAX = torch.tensor(g.E4M3_MAX, dtype=torch.float32)    # tensors, so the divide is a true FP32 divide
_ONE = torch.tensor(1.0, dtype=torch.float32)


def linear_t(backend, handle, x: torch.Tensor) -> torch.Tensor:
    """FP32 [M, K] -> FP32 [M, N] through any backend."""
    x = x.detach().to(torch.float32).contiguous()
    run_t = getattr(backend, "run_t", None)
    if run_t is not None:
        return run_t(handle, x)
    a, sa = g.quantize_act(x.numpy())
    return torch.from_numpy(backend.run(handle, a, sa))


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
    return linear_t(backend, handle, x2)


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
        if any(s is None for _, s in parts):         # shapes only (weight cache replay)
            codes = _shape_only(sum(c.shape[0] for c, _ in parts), parts[0][0].shape[1])
            scales = None
        else:
            codes = np.concatenate([c for c, _ in parts], 0)
            scales = np.concatenate([s for _, s in parts], 0)
        self.handle = backend.upload(codes, scales)
        self.in_features = codes.shape[1]
        self.bounds = np.cumsum([0] + [c.shape[0] for c, _ in parts])
        self._key, self._y, self._left = None, None, 0

    def get(self, x, i):
        # inference_mode tensors have no version counter; _left still forces a rerun per input
        key = (x.data_ptr(), None if x.is_inference() else x._version, tuple(x.shape))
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


def _shape_only(N, K):
    """A zero-byte stand-in for a weight matrix: enough for upload() in replay mode."""
    return np.broadcast_to(np.uint8(0), (N, K))


class _Checkpoint:
    """The model's safetensors files, read one tensor at a time."""

    def __init__(self, path):
        from safetensors import safe_open
        self.files = sorted(glob.glob(os.path.join(path, "*.safetensors")))
        self.fh = [safe_open(f, framework="pt") for f in self.files]
        self.where = {k: fh for fh in self.fh for k in fh.keys()}

    def keys(self):
        return list(self.where)

    def get(self, k):
        return self.where[k].get_tensor(k)

    def shape(self, k):
        return tuple(self.where[k].get_slice(k).get_shape())

    def fingerprint(self):
        return [[os.path.basename(f), os.path.getsize(f), int(os.path.getmtime(f))] for f in self.files]


def _fp8(ck, prefix, shape_only=False):
    if shape_only:
        return _shape_only(*ck.shape(prefix + ".weight")), None
    w = ck.get(prefix + ".weight")
    s = ck.get(prefix + ".weight_scale_inv")
    assert w.dtype == torch.float8_e4m3fn, (prefix, w.dtype)
    return w.view(torch.uint8).numpy(), s.float().numpy()


def _src_hash(*fns):
    return hashlib.sha256("".join(inspect.getsource(f) for f in fns).encode()).hexdigest()[:16]


CACHE_VERSION = 1


def _lm_head_fp8(head, cache, key):
    """_quantize_lm_head(head), stored in `cache` the first time (about 155 MB)."""
    if cache:
        cpath, kpath = os.path.join(cache, "lm_head_codes.npy"), os.path.join(cache, "lm_head_key.json")
        try:
            with open(kpath) as f:
                if json.load(f) == key:
                    codes = np.load(cpath)
                    scales = np.load(os.path.join(cache, "lm_head_scales.npy"))
                    if codes.shape == tuple(head.shape):
                        return codes, scales
        except (OSError, ValueError):
            pass
    t = time.perf_counter()
    codes, scales = _quantize_lm_head(head)
    print(f"quantized lm_head in {time.perf_counter() - t:.1f} s")
    if cache:
        try:
            os.makedirs(cache, exist_ok=True)
            if os.path.exists(kpath):
                os.remove(kpath)
            np.save(cpath, codes)
            np.save(os.path.join(cache, "lm_head_scales.npy"), scales)
            with open(kpath, "w") as f:
                json.dump(key, f)
        except OSError as e:
            print(f"could not cache lm_head in {cache}: {e}")
    return codes, scales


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


def load_qwen3_fp8(path, backend="accel", fuse=True, lm_head_fp8=True, dtype=torch.bfloat16, cache=None):
    """Builds Qwen3 from config (no transformers FP8 quantizer involved), loads the
    BF16 tensors normally and routes every FP8 Linear to the backend.
    lm_head_fp8=False keeps lm_head on the CPU in BF16.
    cache: a directory for the quantized lm_head and, on the board, the packed
    lane buffers. The first load fills it; later loads skip quantizing and packing.
    The cache is rebuilt by itself when the checkpoint, the tile size or the
    quantizer/packer code changes. None: no cache."""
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
    ck = _Checkpoint(path)

    head_key = {"v": CACHE_VERSION, "ckpt": ck.fingerprint(),
                "quant": _src_hash(_quantize_lm_head, g.quantize_weight_blockwise, g.e4m3_encode)}
    board = isinstance(backend, BoardBackend)
    img_key, replay = None, False
    if board and cache:
        img_key = dict(head_key, fuse=fuse, lm_head_fp8=lm_head_fp8, board=backend.cache_key(),
                       pack=_src_hash(g.pack_weight_streams, BoardBackend.upload, FusedAccelLinear.__init__))
        t = time.perf_counter()
        replay = backend.load_image(cache, img_key)
        if replay:
            print(f"weights from cache {cache} in {time.perf_counter() - t:.1f} s")

    fp8_keys = set()
    for i, layer in enumerate(model.model.layers):
        at, ml = layer.self_attn, layer.mlp
        p = f"model.layers.{i}"
        names = {n: f"{p}.self_attn.{n}" for n in ATTN}
        names.update({n: f"{p}.mlp.{n}" for n in MLP})
        fp8_keys.update(k + sfx for k in names.values() for sfx in (".weight", ".weight_scale_inv"))
        w = {n: _fp8(ck, k, replay) for n, k in names.items()}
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
    sd = {k: ck.get(k) for k in ck.keys() if k not in fp8_keys}

    emb_key = "model.embed_tokens.weight"
    head = sd.pop("lm_head.weight", None)
    if head is None:
        head = sd[emb_key]               # tied in Qwen3-0.6B
    if lm_head_fp8:
        hc = (_shape_only(*head.shape), None) if replay else _lm_head_fp8(head, cache, head_key)
        model.lm_head = AccelLinear(backend, *hc)
    else:
        sd["lm_head.weight"] = head
    if replay:
        backend.end_replay()
    elif img_key is not None:
        t = time.perf_counter()
        try:
            backend.save_image(cache, img_key)
            print(f"weights cached in {cache} in {time.perf_counter() - t:.1f} s")
        except OSError as e:
            print(f"could not cache the weights in {cache}: {e}")
    model.load_state_dict(sd, strict=False, assign=True)
    model.to(dtype)                      # assign=True kept the checkpoint's BF16; honour dtype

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
