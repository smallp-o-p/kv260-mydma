"""
PyTorch / transformers integration for the KV260 FP8 accelerator.

transformers keeps running the whole Qwen3 model on the A53 cores (embeddings,
RMSNorm, q_norm/k_norm, RoPE, attention + KV cache, SiLU, residuals, sampling).
Only the FP8 Linear layers are swapped for AccelLinear, which quantizes the
activations on the PS and hands codes + scales to a backend:

  backend="golden"  bit-exact software model of the PL (fp8_golden.py). Runs on a PC.
  backend="bf16"    what transformers does on a CPU (dequantize W to BF16, no act quant).
                    Use as the accuracy reference.
  backend=BoardBackend(...)  the real hardware through /dev/mydma (skeleton below).

Usage:
    model = load_qwen3_fp8("/path/to/Qwen3-0.6B-FP8", backend="golden")
    out = model.generate(**tok("Hello", return_tensors="pt"), max_new_tokens=20, do_sample=False)
"""
from __future__ import annotations
import time
import threading
from typing import Tuple, Final
import struct
import array

import glob
import json
import os
import mmap
import fcntl

import numpy as np
import torch
from torch import nn

import fp8_golden as g
import ctypes

ATTN = ("q_proj", "k_proj", "v_proj", "o_proj")
MLP = ("gate_proj", "up_proj", "down_proj")


_IOC_NRBITS: Final[int] = 8
_IOC_TYPEBITS: Final[int] = 8
_IOC_SIZEBITS: Final[int] = 14
_IOC_DIRBITS: Final[int] = 2

_IOC_NRMASK: Final[int] = (1 << _IOC_NRBITS) - 1
_IOC_TYPEMASK: Final[int] = (1 << _IOC_TYPEBITS) - 1
_IOC_SIZEMASK: Final[int] = (1 << _IOC_SIZEBITS) - 1
_IOC_DIRMASK: Final[int] = (1 << _IOC_DIRBITS) - 1

_IOC_NRSHIFT: Final[int] = 0
_IOC_TYPESHIFT: Final[int] = _IOC_NRSHIFT + _IOC_NRBITS
_IOC_SIZESHIFT: Final[int] = _IOC_TYPESHIFT + _IOC_TYPEBITS
_IOC_DIRSHIFT: Final[int] = _IOC_SIZESHIFT + _IOC_SIZEBITS

IOC_NONE: Final[int] = 0
IOC_WRITE: Final[int] = 1
IOC_READ: Final[int] = 2

IOC_IN: Final[int] = IOC_WRITE << _IOC_DIRSHIFT
IOC_OUT: Final[int] = IOC_READ << _IOC_DIRSHIFT
IOC_INOUT: Final[int] = (IOC_WRITE | IOC_READ) << _IOC_DIRSHIFT
IOCSIZE_MASK: Final[int] = _IOC_SIZEMASK << _IOC_SIZESHIFT
IOCSIZE_SHIFT: Final[int] = _IOC_SIZESHIFT

def IOC(dir: int, type: int, nr: int, size) -> int:
    """Produce IOCTL command number from raw components.

    Consider using IO, IOR, IOW or IORW.

    dir
        One of IOC_NONE, IOC_WRITE, IOC_READ, or IOC_READ|IOC_WRITE.
        Direction is from the application's point of view, not kernel's.
    size (14-bits unsigned integer)
        Size of the buffer passed to ioctl's "arg" argument.
    """
    assert dir <= _IOC_DIRMASK, dir
    assert type <= _IOC_TYPEMASK, type
    assert nr <= _IOC_NRMASK, nr
    assert size <= _IOC_SIZEMASK, size
    return (dir << _IOC_DIRSHIFT) | (type << _IOC_TYPESHIFT) | (nr << _IOC_NRSHIFT) | (size << _IOC_SIZESHIFT)

def IOC_TYPECHECK(t) -> int:
    """Returns the size of given type, and check its suitability for use in an ioctl command number."""
    if isinstance(t, (memoryview, bytearray)):
        size = len(t)
    elif isinstance(t, struct.Struct):
        size = t.size
    elif isinstance(t, array.array):
        size = t.itemsize * len(t)
    else:
        size = ctypes.sizeof(t)
    assert size <= _IOC_SIZEMASK, size
    return size

def IO(type: int, nr: int) -> int:
    """An ioctl with no parameters."""
    return IOC(IOC_NONE, type, nr, 0)

def IOR(type: int, nr: int, size) -> int:
    """An ioctl with read parameters.

    size (ctype type or instance, memoryview, bytearray, struct.Struct, or array.array)
        Type/structure of the argument passed to ioctl's "arg" argument.
    """
    return IOC(IOC_READ, type, nr, IOC_TYPECHECK(size))

def IOW(type: int, nr: int, size) -> int:
    """An ioctl with write parameters.

    size (ctype type or instance, memoryview, bytearray, struct.Struct, or array.array)
        Type/structure of the argument passed to ioctl's "arg" argument.
    """
    return IOC(IOC_WRITE, type, nr, IOC_TYPECHECK(size))

def IOWR(type: int, nr: int, size) -> int:
    """An ioctl with both read an writes parameters.

    size (ctype type or instance, memoryview, bytearray, struct.Struct, or array.array)
        Type/structure of the argument passed to ioctl's "arg" argument.
    """
    return IOC(IOC_READ | IOC_WRITE, type, nr, IOC_TYPECHECK(size))

def IOC_DIR(nr: int) -> int:
    """Extract direction from an ioctl command number."""
    return (nr >> _IOC_DIRSHIFT) & _IOC_DIRMASK

def IOC_TYPE(nr: int) -> int:
    """Extract type from an ioctl command number."""
    return (nr >> _IOC_TYPESHIFT) & _IOC_TYPEMASK

def IOC_NR(nr: int) -> int:
    """Extract nr from an ioctl command number."""
    return (nr >> _IOC_NRSHIFT) & _IOC_NRMASK

def IOC_SIZE(nr: int) -> int:
    """Extract size from an ioctl command number."""
    return (nr >> _IOC_SIZESHIFT) & _IOC_SIZEMASK

# ^^^ from python-ioctl-opt

# --------------------------------------------------------------------------- #
# Backends
# --------------------------------------------------------------------------- #

class GoldenBackend:
    """Bit-exact emulation of the PL. `run` returns exactly the bits the board must return."""
    def __init__(self):
        self.w = []
    def upload(self, codes: np.ndarray, scale_inv: np.ndarray) -> int:
        self.w.append((np.ascontiguousarray(codes), scale_inv.astype(np.float32)))
        return len(self.w) - 1
    def run(self, handle, a_codes, a_scale):
        codes, s = self.w[handle]
        return g.golden_linear_q(a_codes, a_scale, codes, s)
    quantize_on_ps = True


class Bf16Backend:
    """Reference: transformers' CPU path (dequantized BF16 weights, BF16 activations)."""
    quantize_on_ps = False
    def __init__(self):
        self.w = []
    def upload(self, codes, scale_inv):
        W = torch.from_numpy(g.dequant_weight(codes, scale_inv).astype(np.float32)).to(torch.bfloat16)
        self.w.append(W)
        return len(self.w) - 1
    def run_float(self, handle, x: torch.Tensor):
        return torch.nn.functional.linear(x.to(torch.bfloat16), self.w[handle]).float()

MYDMA_BUF_SIZE : Final[int] = 1 << 20
MYDMA_TX_OFFSET : Final[int] = 0
MYDMA_RX_OFFSET = MYDMA_BUF_SIZE

MYDMA_ROW_SIZE : Final[int] = 16
MYDMA_NUM_WEIGHT_LANES : Final[int] = 4
MYDMA_GROUP_SIZE : Final[int] = 128

MYDMA_XFER_CMD_NUM : Final[int] = 0x29
MYDMA_INFO_CMD_NUM : Final[int] = 0x2a
MYDMA_STREAM_CMD_NUM : Final[int] = 0x2b

MYDMA_STREAM_RESULTS : Final[int] = 0x1

def mydma_weight_offset(num : int):
  return (num + 1) << 30

class MYDMA_info_args(ctypes.Structure):
  _fields_ = [
      ("w_mask", ctypes.c_uint32),
      ("w_buf_bytes", ctypes.c_uint32 * MYDMA_NUM_WEIGHT_LANES),
  ]

class MYDMA_stream_args(ctypes.Structure):
  _fields_ = [
    ("mask", ctypes.c_uint32),
    ("bytes", ctypes.c_uint32 * MYDMA_NUM_WEIGHT_LANES),
    ("flags", ctypes.c_uint32),
    ("elapsed_ns", ctypes.c_uint64),
    ("done_ns", ctypes.c_uint64 * MYDMA_NUM_WEIGHT_LANES),
  ]

class MYDMA_xfer_args(ctypes.Structure):
    _fields_ = [
      ("tx_bytes", ctypes.c_uint32),
      ("rx_bytes", ctypes.c_uint32),
    ]

class BoardBackend:
    """
    upload(): packs the weight into P per-port streams (g.pack_weight_streams) and copies
              them into the reserved DDR region, once, at model load.
    run():    writes activation codes + scales into the act buffer, issues one LINEAR
              command {handle, M, K, N}, waits, and returns the FP32 output buffer.
    """

    quantize_on_ps = True
    def __init__(self, dev : str ="/dev/mydma", T: int = 16, ports : int = 4):
        # TODO: mmap the reserved weight region, the act-in buffer and the out buffer.
        self.T, self.ports = T, ports
        self.fd = os.open(dev, os.O_RDWR)

        self.tx : mmap.mmap = mmap.mmap(fileno=self.fd, length=MYDMA_BUF_SIZE, offset=MYDMA_TX_OFFSET)
        self.rx : mmap.mmap = mmap.mmap(fileno=self.fd, length=MYDMA_BUF_SIZE, offset=MYDMA_RX_OFFSET)
        self.weight_lanes : list[Tuple[int, mmap.mmap]] = []

        self.info = MYDMA_info_args()
        request = IOR(type=ord('(', ), nr=MYDMA_INFO_CMD_NUM, size=MYDMA_info_args)
        fcntl.ioctl(self.fd, request, self.info)

        if(self.info.w_mask != 0xF):
          raise Exception("less weight lanes than expected!")

        for i in range(0, self.ports):
          mm = mmap.mmap(fileno=self.fd, length=self.info.w_buf_bytes[i], offset=mydma_weight_offset(i))
          self.weight_lanes.append((i, mm))
        self.w = []

    def upload(self, codes, scale_inv):
        streams = g.pack_weight_streams(codes, scale_inv, self.T, self.ports)
        N, K = codes.shape

        if len(streams[0]) > len(self.weight_lanes[0][1]):
            raise ValueError("bad")

        self.w.append(((N, K), len(streams[0]), streams))
        
        return len(self.w) - 1
        

    def _make_resident(self, handle):
            if getattr(self, "resident", None) != handle:
                _, l, streams = self.w[handle]
                for p, (_, mm) in enumerate(self.weight_lanes):
                    mm[0:l] = streams[p]
                self.resident = handle

    def run(self, handle, a_codes, a_scale):
        self._make_resident(handle)

        stream_cmd_args = MYDMA_stream_args()
        stream_cmd_args.mask = 0xF
        stream_cmd_args.flags = 0
        (N, K), l, _ = self.w[handle]
        G = K // 128
        M = a_codes.shape[0]
        out = np.empty((M, N), dtype=np.float32)

        for p in range(self.ports):
            stream_cmd_args.bytes[p] = l

        for m in range(M):
          buf = np.zeros(K + 16 * G, dtype=np.uint8)

          buf[:K] = a_codes[m]
          buf[K:].view(np.float32).reshape(G, 4)[:, 0] = a_scale[m]
          self.tx[0:len(buf)] = buf.tobytes()

          xfer_req = MYDMA_xfer_args(tx_bytes=len(buf), rx_bytes = 4 * N)
          err = []

          def activation():
            cmd = IOWR(type=ord('('), nr=MYDMA_XFER_CMD_NUM, size=MYDMA_xfer_args)
            try:
              fcntl.ioctl(self.fd, cmd, xfer_req)
            except OSError as e:
              err.append(e)

          t = threading.Thread(target=activation)
          t.start()
          time.sleep(0.005)
          stream_cmd = IOWR(type=ord('('), nr=MYDMA_STREAM_CMD_NUM, size=MYDMA_stream_args)

          fcntl.ioctl(self.fd, stream_cmd, stream_cmd_args)
          t.join()

          if err:
            raise err[0]
          if xfer_req.rx_bytes != 4 * N:
            raise RuntimeError(f"Got less bytes than expected: got: {xfer_req.rx_bytes} expect: {4 * N}\n")

          out[m] = np.frombuffer(self.rx, np.float32, N)

        return out


def make_backend(backend):
    if backend == "golden":
        return GoldenBackend()
    if backend == "bf16":
        return Bf16Backend()
    if backend == "accel":
        return BoardBackend()
    raise NotImplementedError("Invalid backend!")


# --------------------------------------------------------------------------- #
# Modules
# --------------------------------------------------------------------------- #

def _run(backend, handle, x2: torch.Tensor) -> torch.Tensor:
    """x2: [M, K] -> float32 [M, N]. Activation quantization happens here, on the PS."""
    if not backend.quantize_on_ps:
        return backend.run_float(handle, x2)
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


def load_qwen3_fp8(path, backend="golden", fuse=True, lm_head_fp8=True, dtype=torch.bfloat16):
    """Builds Qwen3 from config (no transformers FP8 quantizer involved), loads the
    BF16 tensors normally and routes every FP8 Linear to the backend."""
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
    head = sd.get("lm_head.weight", sd[emb_key])        # tied in Qwen3-0.6B
    sd.pop("lm_head.weight", None)

    if lm_head_fp8:
        # Not FP8 in the checkpoint. Quantizing it the same way halves the
        # biggest single read per token (155 MB instead of 311 MB of BF16).
        N, K = head.shape
        codes = np.empty((N, K), np.uint8)
        s = np.empty((N // 128, K // 128), np.float32)
        for r in range(0, N, 4096):                       # 4096 rows: about 200 MB peak per chunk
            c, sc = g.quantize_weight_blockwise(head[r:r + 4096].float().numpy())
            codes[r:r + len(c)] = c
            s[r // 128:r // 128 + len(sc)] = sc

    model.lm_head = AccelLinear(backend, codes, s)
    model.load_state_dict(sd, strict=False, assign=True)

    if not lm_head_fp8:
        model.lm_head.weight = model.model.embed_tokens.weight
    # rotary inv_freq is a non-persistent buffer: rebuild it on CPU
    model.model.rotary_emb = type(model.model.rotary_emb)(config=cfg)
    for n, t in list(model.named_parameters()) + list(model.named_buffers()):
        assert t.device.type != "meta", f"{n} was not loaded"
    model.config.tie_word_embeddings = False
    return model.eval()


def accel_calls_per_token(model):
    """How many accelerator round trips one decode step costs."""
    mods = [m for m in model.modules() if isinstance(m, AccelLinear)]
    groups = {id(m.group) for m in model.modules() if isinstance(m, FusedSlice)}
    return len(mods) + len(groups)
