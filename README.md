# kv260-mydma

A small AI inference accelerator on an AMD Kria KV260 (PetaLinux 2022.2): a
Linux driver, `/dev/mydma`, that feeds AXI DMAs in the programmable logic,
and a matmul controller in the PL that runs one LINEAR call (`y = W x`, FP8
in, fp32 out) on the data they stream.

```
DDR --> weight DMAs w0..w3 --> FIFOs ------------------------> axi_controller <--> tile
DDR --> axi_dma_4 MM2S    --> activation_buffer ------------> axi_controller
DDR <-- axi_dma_4 S2MM    <-- level2 (fp32 results) <-------- axi_controller
```

`mydma.ko` does not touch the DMA registers. AMD's in-kernel `xilinx_dma`
driver owns the hardware; `mydma` borrows its channels through the device
tree and exposes them as `mmap` buffers plus `ioctl`s.

The controller, its tile contract and its simulation are described in
[`controller_README.md`](hw/memory_thing/memory_thing.srcs/sources_1/new/controller_README.md);
the board test for it is `app/lineartest.cpp`.

## Layout

| Path | What it is |
| --- | --- |
| `driver/mydma.c` | The kernel module, heavily commented |
| `driver/mydma_uapi.h` | The `ioctl`/`mmap` interface, shared by the driver and user programs |
| `driver/Makefile`, `driver/build.sh` | Kbuild file; script that fetches the matching kernel source and builds `mydma.ko` |
| `driver/kconfig.txt` | The board kernel's config (`zcat /proc/config.gz`) |
| `app/lineartest.cpp` | Driver demo: one LINEAR call through the controller with one `MYDMA_STREAM_CMD`, every output checked |
| `app/qwen/` | Qwen3 on the board: `run_qwen.py` (run + timing, `--selftest`), `accel_qwen.py` (model loader, backends), `mydma.py` (driver interface), `fp8_golden.py` (bit-exact spec of the PL) |
| `hw/demos/memory/lane_checker.v`, `app/memtest.cpp` | Memory demo: `lane_checker` (where the matmul goes) loops the activation lane back and appends a checksum of each weight lane; `memtest [KiB] [runs]` times 1 to 4 lanes and checks both |
| `hw/demos/matmul/`, `app/matmul_demo.py` | Matmul demo: the systolic array alone, one 16 x 16 FP8 matmul per DMA call, with its own Vivado design, overlay and testbench ([README](hw/demos/matmul/README.md)) |
| `hw/memory_thing/` | The Vivado 2026.1 project (`memory_thing.xpr`, block design `memthing`) |
| `hw/memory_thing/memory_thing.srcs/sources_1/new/` | The RTL: `axi_controller.v`, `level2.v`, `tile_ref.v`, `fp32_funcs.vh`, `activation_buffer.v`, `lane_checker.v` |
| `hw/memory_thing/memory_thing.srcs/sim_1/new/` | Test benches and vector generators |
| `hw/memthing_wrapper.bit`, `hw/memory_thing/multi_hp.bit` | Committed bitstreams that CI packages (see below) |
| `hw/memory_thing.dts`, `hw/multi_hp.dts` | Device tree overlays: program the PL, describe the DMAs, bind `mydma` |
| `hw/memory_thing.dtsi`, `hw/memory_thing/dts_output/` | XSCT-generated device tree (reference for the overlays) |
| `hw/shell.json`, `hw/package.sh` | Kria app descriptor; builds the app folder from a `.bit` and an overlay |
| `tools/bit2bin.py` | `.bit` to `.bit.bin` without bootgen (prints the build date) |
| `tools/extract_bitbin.py` | Recovers a bitstream from a bootgen boot image |

## Target

| | |
| --- | --- |
| Board | Kria KV260, `xck26-sfvc784-2LV-c` |
| OS image | PetaLinux 2022.2_update-5 |
| Kernel | `5.15.36-xilinx-v2022.2` |
| Kernel source | `Xilinx/linux-xlnx`, tag `xlnx_rebase_v5.15_LTS_2022.2` |
| Vivado | 2026.1 |

The module only loads on the exact kernel it was built for. After reflashing
the board, refresh `driver/kconfig.txt` and update `KTAG` and `WANT_RELEASE`
at the top of `driver/build.sh`. Note that AMD's `xilinx-v2022.2` tag is
kernel 5.15.0 despite its name; this board runs 5.15.36.

## Build

On Ubuntu or WSL Ubuntu (the board itself needs no internet or tools):

```bash
bash driver/build.sh                                    # -> driver/mydma.ko (first run clones ~1 GB into ~/kv260-kernel)
APP=multi_hp bash hw/package.sh hw/memory_thing/multi_hp.bit   # -> out/multi_hp/{multi_hp.bit.bin, .dtbo, shell.json}
make -C app                                             # -> app/lineartest, memtest (static ARM64)
```

GitHub Actions runs these on every push (plus the `memory_thing` app from
`hw/memthing_wrapper.bit`). The board files are in the run's
`kv260-board-files` artifact.

**Bitstreams.** CI packages whatever is committed. After rebuilding in
Vivado, copy `hw/memory_thing/memory_thing.runs/impl_1/memthing_wrapper.bit`
to `hw/memory_thing/multi_hp.bit` and commit it. `python3 tools/bit2bin.py
<bit> /dev/null` prints which build a `.bit` is.

### Editor setup (clangd)

`driver/build.sh` writes `driver/compile_commands.json` after each build
(it points into `~/kv260-kernel`, so keep that tree), and
`make -C app compile_commands` writes one for `app/`. The repo's `.clangd`
strips the kernel's GCC-only flags that would otherwise make clang give up.
Run clangd inside WSL (VS Code: "WSL: Connect to WSL"), and point it at the
cross compiler so C++ files use the ARM64 headers:

```json
"clangd.arguments": ["--query-driver=/usr/bin/aarch64-linux-gnu-*"]
```

## Deploy and test on the board

```bash
scp -r out/multi_hp driver/mydma.ko app/lineartest petalinux@<board-ip>:~/

# on the board
sudo cp -r ~/multi_hp /lib/firmware/xilinx/
sudo xmutil unloadapp
sudo xmutil loadapp multi_hp
sudo insmod ~/mydma.ko max_xfer=1048576
dmesg | grep mydma          # "ready" plus one "w<i>=..." line per weight engine
sudo ./lineartest           # one LINEAR call, N = K = 1024, every output checked
```

### Python packages for Qwen3 on the board

The board has no internet, so the `wheels` workflow downloads every wheel
`app/qwen/` needs (torch, transformers, numpy, ...; pinned in
`app/requirements-board.txt` for CPython 3.9 / aarch64) into the
`kv260-board-wheels` artifact. It runs when the requirements change, or by
hand from the Actions tab.

```bash
scp -r kv260-board-wheels petalinux@<board-ip>:/var/lib/docker/work/
# on the board (installs under /var/lib/docker/work, since / is a RAM tmpfs)
sh /var/lib/docker/work/kv260-board-wheels/install_wheels.sh
export PYTHONUSERBASE=/var/lib/docker/work/pyuser/.local
```

### Running Qwen3

The `kv260-board-files` artifact carries the scripts in `qwen/`. Load the
driver with room for the whole model (~150 MB per lane, which needs
`cma=1024M` on the kernel command line):

```bash
sudo insmod ~/mydma.ko max_xfer=1048576 wbuf_mb=192
export PYTHONUSERBASE=/var/lib/docker/work/pyuser/.local HF_HUB_OFFLINE=1
sudo -E python3 qwen/run_qwen.py --selftest       # two random matrices vs the golden model
sudo -E python3 qwen/run_qwen.py --model /var/lib/docker/work/models/qwen3-fp8 \
    --prompt "The capital of France is" -n 16
```

It prints the text as it is generated, then prefill time, decode s/token,
and how much of the run was spent inside STREAM versus on the CPU.

## The DMA side

- Four MM2S-only weight DMAs (`w0`..`w3` in the overlay), each feeding an
  AXI4-Stream FIFO in front of the controller's `s_w0..3` lanes.
- `axi_dma_4`: the activation engine. MM2S brings activations in; S2MM is
  the single writer for results.

Driver: the weight engines are the optional channels `w0`..`w3` in
`dma-names` (missing ones are skipped). Each gets a `wbuf_mb` MiB buffer
(module parameter, default 16) mapped at `MYDMA_W_OFFSET(i)`.
`MYDMA_STREAM_CMD` runs one whole call: it arms the activation S2MM for
`rx_bytes` of results, sends `act_bytes` of activations from the tx buffer,
starts the chosen weight engines together, and waits for all of it. It
reports when each engine finished and how many result bytes arrived.
`MYDMA_INFO_CMD` says which engines exist.

The old `bwtest` (weight-lane bandwidth against `lane_checker.v`) was removed
with the RESULTS flag; it is in git history before the STREAM rework.

## Using `/dev/mydma`

**`mmap` + `ioctl` (zero-copy, no race).** Defined in `driver/mydma_uapi.h`:

```c
tx = mmap(NULL, MYDMA_BUF_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, MYDMA_TX_OFFSET);
rx = mmap(NULL, MYDMA_BUF_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, MYDMA_RX_OFFSET);
/* fill tx */
mydma_xfer_args a = { .tx_bytes = n_in, .rx_bytes = n_out_max };
ioctl(fd, MYDMA_XFER_CMD, &a);   /* arms S2MM, runs MM2S, waits for both */
/* a.rx_bytes bytes of result are now in rx */
```

The buffers belong to the DMA while the `ioctl` runs. They are uncached on
this board: fine to fill and check, slow for heavy CPU processing.

`XFER` and `STREAM` fail with `ETIMEDOUT` after 3 s, and move at most
`max_xfer` bytes per activation transfer (module parameter, default 16383;
load with `max_xfer=1048576` for real layers).

## Known issues

- **S2MM must be armed before MM2S starts.** If stream data reaches an unarmed
  S2MM, the received data is silently corrupted while the full length is
  reported. `MYDMA_XFER_CMD` and `MYDMA_STREAM_CMD` guarantee the order.
