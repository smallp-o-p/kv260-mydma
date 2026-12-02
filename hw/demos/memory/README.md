# Memory-system demo

Shows the accelerator's memory side on its own: four weight lanes and the
activation lane stream from DDR into the PL at full speed, and a small
checker proves every byte arrived and measures how fast. No matmul.

```
                 HP0   axi_dma_0 -> FIFO --s_w0--+
                 HP1   axi_dma_1 -> FIFO --s_w1--+
DDR  <-- PS -->  HPC1  axi_dma_2 -> FIFO --s_w2--+--> lane_checker
                 HP3   axi_dma_3 -> FIFO --s_w3--+        |
                 HPC0  axi_dma_4 MM2S ----s_act--+        |
                 HPC0  axi_dma_4 S2MM <---m_res-----------+  (one 96-byte result per call)
```

Everything left of `lane_checker` is the same block design as `memory_thing`
(250 MHz, same addresses and interrupts), so it uses the same driver and the
same overlay (`hw/multi_hp.dts`).

## Files

| File | What it is |
| --- | --- |
| `lane_checker.v` | The checker. The header comment describes the result packet word by word |
| `tb_lane_checker.v` | Self-checking test bench: 40 random calls, every result word checked |
| `make_project.tcl` | Makes the Vivado project from `memory_thing` and builds `memdemo.bit` |
| `../../../app/memtest.cpp` | The board test |

## How the checker works

One `MYDMA_STREAM_CMD` is one call. The activation packet's first beat is a
header whose low 4 bits say which weight lanes the call uses. For each lane
the checker XORs every beat into a 64-bit value, counts beats, and records
the PL clock cycle when the lane's last beat (TLAST) arrived, counted from
the first beat of the call. When the activation packet and every lane in the
mask are done, it sends one result packet:

| Beat | Words (32-bit, little-endian) |
| --- | --- |
| 0, header | call number, total cycles, 0, `0xC0FFEE00 \| mask` |
| 1..4, lanes w0..w3 | XOR low, XOR high, beats, cycles (all 0 for an unused lane) |
| 5, activation | XOR low, XOR high, beats, cycles |

`memtest` computes the same XOR and beat count over its own buffers, so a
match means the data really went DDR -> DMA -> FIFO -> PL intact. Bandwidth is
`bytes / (cycles / 250 MHz)`, a pure hardware number with no interrupt or
driver time in it.

## Simulate

```bash
cd hw/demos/memory
iverilog -g2012 -o tb lane_checker.v tb_lane_checker.v && vvp tb    # PASS: 40 calls ...
verilator --lint-only -Wall -Wno-UNUSEDSIGNAL lane_checker.v       # TKEEP is unused on purpose
```

## Build the bitstream

In Vivado 2026.1 with `hw/memory_thing/memory_thing.xpr` open, in the Tcl console:

```tcl
source C:/Users/Will/Documents/kv260-mydma/hw/demos/memory/make_project.tcl
```

It saves a copy of the project as `hw/demos/memory/vivado/memdemo.xpr`
(ignored by git), removes `activation_buffer_0`, `axi_controller_0` and
`systolic_tile_0` from the copy's block design, adds `lane_checker_0`, wires
FIFO *i* to `s_w`*i*, `axi_dma_4` MM2S to `s_act` and `m_res` to `axi_dma_4`
S2MM, builds, and copies the bitstream to `hw/demos/memory/memdemo.bit`.
`memory_thing` itself is not changed. Commit `memdemo.bit` and CI packages it
as the `memdemo` app in `kv260-board-files`.

By hand instead: File > Project > Save As, delete those three cells, Add
Sources > `lane_checker.v`, Add Module > `lane_checker`, make the connections
above (clock `pl_clk0`, reset `peripheral_aresetn`), Generate Bitstream.

## Run on the board

```bash
sudo cp -r memdemo /lib/firmware/xilinx/
sudo xmutil unloadapp && sudo xmutil loadapp memdemo
sudo insmod mydma.ko                    # default wbuf_mb=16 is enough
sudo ./memtest                          # 16 MiB per lane, 10 runs per lane set
```

On the board with the 1500 MHz IOPLL, run
`sudo devmem 0xFF5E00C0 32 0x01010600` after `loadapp`, as for the main design.

It runs each lane alone, then all four together, and prints the median
bandwidth from the PL cycle counts and from the driver's timer, per lane and
in total, then `PASS` or `FAIL`. Expect about 3.9 GB/s for one lane (the
ceiling is 16 B x 250 MHz = 4.0 GB/s) and about 14-15 GB/s for all four,
where DDR becomes the limit.
