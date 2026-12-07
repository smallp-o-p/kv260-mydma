"""
A lean Qwen3 decoder for the board: the same model as accel_qwen.load_qwen3_fp8()
builds, without transformers' generate() and module machinery on the hot path.

Why: on the A53s, transformers spends most of a decode step in Python and in
BF16 CPU kernels, not in the accelerator. Here every CPU op runs in FP32 (the
A53 has no BF16 arithmetic), the KV cache is preallocated, and a decoder layer
is about 30 torch calls plus 4 accelerator calls.

The accelerator calls are the same ones transformers makes (fused q/k/v, o,
fused gate/up, down, lm_head), with the same handles, so the bits that go
through the PL are produced exactly as before. Only the CPU-side math changes
from BF16 to FP32, which is closer to the reference, not further.

Usage:
    model = accel_qwen.load_qwen3_fp8(path, backend=...)
    lean = LeanQwen3(model)
    ids = lean.generate(prompt_ids, max_new_tokens=32, eos=..., on_token=print)
"""
from __future__ import annotations

import time

import torch
import torch.nn.functional as F

import accel_qwen as aq


class _Layer:
    __slots__ = ("in_norm", "post_norm", "q_norm", "k_norm", "qkv", "o", "gu", "down", "k", "v")


def _f32(t):
    return t.detach().to(torch.float32).contiguous()


class LeanQwen3:
    prof = None          # set to {} to time decode steps by op (run_qwen.py --breakdown)

    def __init__(self, model, max_len: int = 256):
        cfg = model.config
        self.backend = model.backend
        self.H = cfg.num_attention_heads
        self.Hkv = cfg.num_key_value_heads
        self.D = getattr(cfg, "head_dim", None) or cfg.hidden_size // self.H
        self.rep = self.H // self.Hkv
        self.eps = cfg.rms_norm_eps
        self.scale = self.D ** -0.5
        self.max_len = 0                                     # KV cache / RoPE capacity, grows on demand
        self.q_n, self.kv_n = self.H * self.D, self.Hkv * self.D

        m = model.model
        self.embed = m.embed_tokens.weight.detach()          # stays BF16: 311 MB, one row per token
        self.norm = _f32(m.norm.weight)
        self.layers = []
        for L in m.layers:
            at, ml = L.self_attn, L.mlp
            if not (isinstance(at.q_proj, aq.FusedSlice) and isinstance(ml.gate_proj, aq.FusedSlice)):
                raise ValueError("LeanQwen3 needs the fused model (load_qwen3_fp8(fuse=True))")
            ly = _Layer()
            ly.in_norm = _f32(L.input_layernorm.weight)
            ly.post_norm = _f32(L.post_attention_layernorm.weight)
            ly.q_norm = _f32(at.q_norm.weight)
            ly.k_norm = _f32(at.k_norm.weight)
            ly.qkv = at.q_proj.group.handle
            ly.o = at.o_proj.handle
            ly.gu = ml.gate_proj.group.handle
            ly.down = ml.down_proj.handle
            ly.k = ly.v = torch.zeros(self.Hkv, 0, self.D)   # KV cache, FP32, see _reserve()
            self.layers.append(ly)
        self.inter = int(m.layers[0].mlp.gate_proj.group.bounds[1])

        head = model.lm_head
        if isinstance(head, aq.AccelLinear):
            self.head_handle, self.head_w = head.handle, None
        else:
            self.head_handle, self.head_w = None, head.weight.detach()

        self.inv_freq = m.rotary_emb.inv_freq.float()
        self.att_scale = float(getattr(m.rotary_emb, "attention_scaling", 1.0))
        self._reserve(max_len)

    def _reserve(self, n: int):
        """Make room for n positions: KV cache (28 layers x 8 KB per position for
        Qwen3-0.6B) and the RoPE tables, built like transformers builds them (FP32)."""
        if n <= self.max_len:
            return
        n = max(n, 2 * self.max_len)
        for ly in self.layers:
            for name in ("k", "v"):
                old = getattr(ly, name)
                new = torch.zeros(self.Hkv, n, self.D)
                new[:, :old.shape[1]] = old
                setattr(ly, name, new)
        freqs = torch.outer(torch.arange(n, dtype=torch.float32), self.inv_freq)
        emb = torch.cat((freqs, freqs), -1)
        self.cos = (emb.cos() * self.att_scale).contiguous()   # [n, D]
        self.sin = (emb.sin() * self.att_scale).contiguous()
        self.max_len = n

    # ----------------------------------------------------------------------- #

    def _lap(self, name):
        """Profiling: charge the time since the previous lap to `name`. No-op unless
        self.prof is a dict (only decode steps are timed, see generate())."""
        p = self.prof
        if p is not None:
            t = time.perf_counter()
            p[name] = p.get(name, 0.0) + t - self._t
            self._t = t

    def _rms(self, x, w):
        return x * torch.rsqrt(x.pow(2).mean(-1, keepdim=True) + self.eps) * w

    def _rope(self, x, cos, sin):
        # x [M, heads, D]; cos/sin [M, 1, D]
        h = self.D // 2
        rot = torch.cat((-x[..., h:], x[..., :h]), -1)
        return x * cos + rot * sin

    def _lin(self, handle, x):
        return aq.linear_t(self.backend, handle, x)

    def forward(self, ids, pos: int):
        """ids: list/1-D tensor of M token ids at positions pos..pos+M-1.
        Fills the KV cache and returns FP32 logits of the last position [V]."""
        self._t = time.perf_counter()
        lap = self._lap
        ids = torch.as_tensor(ids, dtype=torch.long).reshape(-1)
        M = ids.numel()
        T = pos + M
        self._reserve(T)
        x = self.embed[ids].float()                               # [M, hidden]
        cos = self.cos[pos:T].unsqueeze(1)
        sin = self.sin[pos:T].unsqueeze(1)
        mask = None
        if M > 1:                                                  # causal, aligned to the end
            mask = torch.ones(M, T, dtype=torch.bool).tril(pos).logical_not_()
        H, Hkv, D, rep = self.H, self.Hkv, self.D, self.rep
        qn, kvn = self.q_n, self.kv_n
        lap("embedding")

        for ly in self.layers:
            h = self._rms(x, ly.in_norm)
            lap("rmsnorm")
            qkv = self._lin(ly.qkv, h)                             # [M, qn + 2 kvn]
            lap("matmul")
            q = self._rms(qkv[:, :qn].reshape(M, H, D), ly.q_norm)
            k = self._rms(qkv[:, qn:qn + kvn].reshape(M, Hkv, D), ly.k_norm)
            v = qkv[:, qn + kvn:].reshape(M, Hkv, D)
            lap("qk_norm")
            q = self._rope(q, cos, sin)
            k = self._rope(k, cos, sin)
            lap("rope")
            ly.k[:, pos:T] = k.transpose(0, 1)
            ly.v[:, pos:T] = v.transpose(0, 1)
            lap("kv_write")

            # GQA: query head i uses kv head i // rep (transformers' repeat_kv order)
            qg = q.reshape(M, Hkv, rep, D).permute(1, 2, 0, 3).reshape(Hkv, rep * M, D)
            s = torch.matmul(qg, ly.k[:, :T].transpose(1, 2)).mul_(self.scale)   # [Hkv, rep*M, T]
            if mask is not None:
                s = s.view(Hkv, rep, M, T).masked_fill_(mask, float("-inf")).view(Hkv, rep * M, T)
            p = torch.softmax(s, -1)
            o = torch.matmul(p, ly.v[:, :T])                        # [Hkv, rep*M, D]
            o = o.view(Hkv, rep, M, D).permute(2, 0, 1, 3).reshape(M, H * D)
            lap("attention")
            y = self._lin(ly.o, o)
            lap("matmul")
            x = x + y
            lap("residual")

            h = self._rms(x, ly.post_norm)
            lap("rmsnorm")
            gu = self._lin(ly.gu, h)
            lap("matmul")
            a = F.silu(gu[:, :self.inter]) * gu[:, self.inter:]
            lap("silu_mul")
            y = self._lin(ly.down, a)
            lap("matmul")
            x = x + y
            lap("residual")

        x = self._rms(x[-1:], self.norm)
        lap("rmsnorm")
        if self.head_handle is not None:
            out = self._lin(self.head_handle, x)[0]
        else:
            out = F.linear(x.to(self.head_w.dtype), self.head_w)[0].float()
        lap("lm_head")
        return out

    @torch.inference_mode()
    def generate(self, prompt_ids, max_new_tokens: int, eos=(), on_token=None, start_pos: int = 0):
        """Greedy decoding. Returns the new token ids. on_token(id) is called as
        each token is produced (the first one right after prefill).
        start_pos > 0 places the prompt after start_pos positions of zeros in the
        KV cache: the output is meaningless, but every decode step pays for
        attention over that much context (for timing long contexts quickly).
        With self.prof set, only the decode steps are timed, not the prefill."""
        eos = {int(e) for e in (eos if isinstance(eos, (list, tuple, set)) else [eos]) if e is not None}
        prompt = torch.as_tensor(prompt_ids, dtype=torch.long).reshape(-1)
        self._reserve(start_pos + prompt.numel() + max_new_tokens)
        for ly in self.layers:
            ly.k[:, :start_pos] = 0
            ly.v[:, :start_pos] = 0
        out = []
        prof, self.prof = self.prof, None                   # don't time the prefill
        logits = self.forward(prompt, start_pos)
        self.prof = prof
        pos = start_pos + prompt.numel()
        while True:
            t0 = time.perf_counter()
            t = int(torch.argmax(logits))
            if self.prof is not None:
                self.prof["argmax"] = self.prof.get("argmax", 0.0) + time.perf_counter() - t0
            out.append(t)
            if on_token is not None:
                on_token(t)
            if t in eos or len(out) >= max_new_tokens:
                return out
            logits = self.forward([t], pos)
            pos += 1
