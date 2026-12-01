"""
/dev/mydma from Python: the same interface as driver/mydma_uapi.h.

Only what the accelerator uses: INFO (which weight engines exist, buffer size)
and STREAM (one whole Linear call: activations in, four weight lanes, results
out). Keep the structs here in the same order as in mydma_uapi.h.
"""
from __future__ import annotations

import ctypes
import fcntl
import mmap
import os

BUF_SIZE = 1 << 20                # act tx and rx buffers (MYDMA_BUF_SIZE)
TX_OFFSET = 0                     # mmap offsets (MYDMA_TX_OFFSET / MYDMA_RX_OFFSET)
RX_OFFSET = BUF_SIZE
NUM_LANES = 4                     # MYDMA_W_NUM_CHANNELS
LANE_MASK = (1 << NUM_LANES) - 1


def lane_offset(i: int) -> int:
    """mmap offset of weight lane i's buffer (MYDMA_W_OFFSET)."""
    return (i + 1) << 30


class InfoArgs(ctypes.Structure):
    _fields_ = [
        ("w_mask", ctypes.c_uint32),
        ("w_buf_bytes", ctypes.c_uint32 * NUM_LANES),
    ]


class StreamArgs(ctypes.Structure):
    # ctypes pads like the C compiler: 4 bytes before elapsed_ns, 88 in total.
    _fields_ = [
        ("mask", ctypes.c_uint32),
        ("bytes", ctypes.c_uint32 * NUM_LANES),
        ("offset", ctypes.c_uint32 * NUM_LANES),
        ("act_bytes", ctypes.c_uint32),
        ("rx_bytes", ctypes.c_uint32),
        ("elapsed_ns", ctypes.c_uint64),
        ("done_ns", ctypes.c_uint64 * NUM_LANES),
    ]


assert ctypes.sizeof(StreamArgs) == 88, ctypes.sizeof(StreamArgs)

# Linux _IOR/_IOWR: dir(2) | size(14) | type(8) | nr(8). The driver's type is '('.
_IOC_WRITE, _IOC_READ = 1, 2


def _ioc(direction: int, nr: int, struct) -> int:
    return (direction << 30) | (ctypes.sizeof(struct) << 16) | (ord("(") << 8) | nr


INFO_CMD = _ioc(_IOC_READ, 0x2A, InfoArgs)
STREAM_CMD = _ioc(_IOC_READ | _IOC_WRITE, 0x2B, StreamArgs)


class MyDma:
    """Opens /dev/mydma and maps the act tx/rx buffers and the four weight lanes.

    tx, rx      mmap objects, BUF_SIZE each (activations in / results out)
    lanes[i]    mmap of weight lane i, lane_bytes long
    """

    def __init__(self, dev: str = "/dev/mydma"):
        self.fd = os.open(dev, os.O_RDWR)
        info = InfoArgs()
        fcntl.ioctl(self.fd, INFO_CMD, info)
        if info.w_mask & LANE_MASK != LANE_MASK:
            raise RuntimeError(f"need all {NUM_LANES} weight engines, driver reports mask 0x{info.w_mask:x}")
        self.lane_bytes = min(info.w_buf_bytes)
        self.tx = mmap.mmap(self.fd, BUF_SIZE, offset=TX_OFFSET)
        self.rx = mmap.mmap(self.fd, BUF_SIZE, offset=RX_OFFSET)
        self.lanes = [mmap.mmap(self.fd, info.w_buf_bytes[i], offset=lane_offset(i))
                      for i in range(NUM_LANES)]
        self.args = StreamArgs()
        self.args.mask = LANE_MASK

    def stream(self, offset: int, nbytes: int, act_bytes: int, rx_bytes: int) -> int:
        """One call: send act_bytes from tx, stream nbytes from `offset` of every
        lane, wait for the results. Returns the result bytes received in rx.
        After the call, self.args.elapsed_ns is how long the weights took."""
        a = self.args
        for p in range(NUM_LANES):
            a.bytes[p] = nbytes
            a.offset[p] = offset
        a.act_bytes = act_bytes
        a.rx_bytes = rx_bytes
        fcntl.ioctl(self.fd, STREAM_CMD, a)   # raises OSError (ETIMEDOUT, EINVAL, ...)
        return a.rx_bytes
