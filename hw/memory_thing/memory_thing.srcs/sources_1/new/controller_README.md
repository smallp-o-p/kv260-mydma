# Matmul controller: first LINEAR call on the board

```
axi_dma_4 MM2S --s_act--> activation_buffer --rd_*/loaded/rel--> axi_controller --t_valid/t_clear/t_a/t_b--> compute block
fifo_w0..3     --s_w0..3-------------------------------------> axi_controller <--t_done------------------ compute block
                                                              axi_controller --m_gr descriptor--> output stage <--t_c-- compute block
axi_dma_4 S2MM <--m_res------------------------------------------------------------------------- output stage
```

One LINEAR call, decode shape (one token): `y = W x`, returned as fp32.
Design: "Matmul controller sketch" doc.

Three roles, two fixed interfaces between them, so each part can be swapped
on its own:

- **`axi_controller`** only sequences: it reads the activations and weight
  lanes, drives the compute block, waits for `t_done`, then sends a *granule
  descriptor* on `m_gr` and waits for TREADY. It never touches results.
- **Compute block** (`tile_ref`, `systolic_tile`, ...): the tile contract
  below. Its `t_c` goes straight to the output stage.
- **Output stage**: takes `t_c` when it accepts a descriptor and owns the
  S2MM stream. Pick the one that matches the block:
  - `dequant_accumulator.v` for the FP8 path: fp8_golden's level 2,
    `p = fp32(sum) * 2^-18`, `t = p * fp32(s_a[g] * s_w)`, `acc += t` over the
    groups, then y on `m_res`: one fp32 per output n, ascending n, 4 per beat,
    TLAST on the call's last beat. Bit-exact with `fp8_golden.golden_linear_q`
    (denormals flush to zero, which never happens at these magnitudes).
  - `raw_sums_out.v` for blocks that need no decode: every granule's 16 sums
    as-is, sign-extended to int64, 2 per beat (8 beats per granule), in the
    controller's order (quad, group, lane), TLAST on the call's last beat.
    Nothing is added across groups.

The activation buffer holds the 8G code words (16 codes each, G = K/128),
then `s_a[g]` (fp32, bytes 0-3) at word 8G+g. So `beat_count` = 9G, and the
controller gets G from it (no header). K <= 3072, so G <= 24. For every
granule (one lane's scale beat + 128 rows) the block does 128 steps.

### The granule descriptor (controller `m_gr` -> output stage `s_gr`)

One AXI4-Stream beat per granule, so it is a single interface connection in
the block design. TVALID = this granule's `t_c` is final (the controller is
in HAND); TREADY = the output stage took the granule and copied `t_c` this
clock (hold it low while there's no room for the results). The 72-bit TDATA
layout is defined once, in `granule_desc.vh`, which all three modules
`include`:

| Bits | Field | Meaning |
| --- | --- | --- |
| `[31:0]` | `s_a` | activation scale `s_a[g]` (fp32) |
| `[63:32]` | `s_w` | weight scale of this granule (fp32, from its scale beat) |
| `[65:64]` | `bank` | lane p = output tile 4q+p of the current quad |
| `[66]` | `first` | g = 0 |
| `[67]` | `last_g` | g = G-1: this granule completes its 16 outputs |
| `[68]` | `last_call` | last granule of the call: put TLAST on its last beat |
| `[71:69]` | | 0 |

`t_c` is stable from TVALID until the accept, and until the next `t_clear`,
which the controller only sends after the accept. So an output stage can copy
`t_c` on the accept edge without any timing rules of its own. An output stage
may ignore fields it doesn't need (`raw_sums_out` uses only `last_call`).

| File | What it is |
| --- | --- |
| `axi_controller.v` | The sequencer: IDLE, LOADA, SCALE, RUN, WAIT, HAND, NEXT, REL |
| `dequant_accumulator.v` | FP8 output stage: fp32 convert, scale, accumulate over g; output FIFO; drives `m_res` |
| `raw_sums_out.v` | Output stage for blocks without the decode: raw sums as int64; drives `m_res` |
| `granule_desc.vh` | The descriptor's TDATA field positions (`include`d by the controller and both output stages) |
| `fp32_funcs.vh` | The fp32 convert/multiply/add as functions (`include`d by `dequant_accumulator.v`) |
| `tile_ref.v` | Reference tile with the same ports: row 0 only (decode), 16 DSPs. Use it to bring the chain up, then swap in the systolic tile |
| `systolic_tile.v`, `pe_mac.v` | Systolic array of `pe_mac` PEs, ROWS x 16 (ROWS = 1 for decode) |
| `../../sim_1/new/tb_axi_controller.v` | Self-checking bench of the whole chain: buffer model, 4 lanes with random gaps, `tile_ref` with `t_c` delayed 30 clocks (`-DSYSTOLIC`: `systolic_tile`), the controller waiting on `t_done` (`-DDONE_EARLY=2` = done two clocks early, must FAIL), `dequant_accumulator` (`-DRAW`: `raw_sums_out`, beat count and TLAST checked), random S2MM back-pressure, 2 calls back to back |
| `../../sim_1/new/tb_raw_sums_out.v` | `raw_sums_out` on its own: random sums, gaps and back-pressure, checks every beat and TLAST |
| `../../sim_1/new/gen_vectors.py` | Test vectors from `fp8_golden.py` (real quantized data) |
| `../../sim_1/new/tb_fp32.v`, `../../sim_1/new/gen_fp_vectors.py` | Checks the fp32 functions alone against numpy |
| `app/lineartest.cpp` (repo root) | Board test: random FP8 W and x, packs the lanes, runs the call, checks every output. Can also dump its data for the bench |

## The tile contract

Your tile can replace `tile_ref` if it does this (all in `tile_ref.v`'s header too):

- A step happens on a clock with `t_valid = 1`. Lanes stall, so `t_valid`
  can drop at any time: carry valid along with the data.
- `t_a` byte i = row i's A value (decode: only byte 0 is real, the rest are 0).
  `t_b` byte c = column c's B value. Both are E4M3 codes.
- `t_clear` (one clock) zeroes every sum. It comes before each group's first
  step, only while the tile is idle (no steps in flight, `t_c` already read),
  so apply it straight to the accumulators (DSP48E2: `RSTP`). No start/end
  markers.
- Products are exact integers: decode each code to value x 2^9
  (`(8+m) << (e-1)`, or `m` when e = 0, NaN codes give 0), multiply, add into
  44-bit signed sums.
- `t_done` = 1 when no step is in flight, i.e. `t_c` includes every step
  taken so far. It must be 0 from the clock right after the edge that takes
  a step until that step is in `t_c` (it is also 1 while idle and after
  `t_clear`). The controller waits for it after a group's last step, then
  reads `t_c`, so the tile's latency can be anything, even variable. Easiest
  way: carry a valid bit down every pipeline stage next to the data and
  NOR them all (`tile_ref` does that). Then **hold** `t_c` until `t_clear`.
  `t_c[44c +: 44]` = row 0, column c. In an output-stationary array that is
  just row 0's accumulators wired out, and the valid chain runs along the
  skew to PE (0,15) plus the PE pipeline (`pe_mac`: 4).

## Simulate

```bash
cd hw/memory_thing/memory_thing.srcs/sim_1/new
python3 gen_vectors.py <path to fp8-flow> vec 128 1024      # N K
iverilog -g2005 -I vec -I ../../sources_1/new -o tb tb_axi_controller.v ../../sources_1/new/axi_controller.v ../../sources_1/new/tile_ref.v ../../sources_1/new/dequant_accumulator.v && vvp tb
# PASS (tile_ref, latency 34, t_done): 2 calls x 128 fp32 outputs (G = 8), bit-exact with golden_linear_q

# the raw output stage on its own
iverilog -g2005 -o tbr tb_raw_sums_out.v ../../sources_1/new/raw_sums_out.v && vvp tbr

# the fp32 functions alone: ~700k numpy vectors
python3 gen_fp_vectors.py fpvec && iverilog -g2005 -I ../../sources_1/new -o tbfp tb_fp32.v && vvp tbfp +dir=fpvec
```

Or simulate exactly what the board test sends: build `lineartest` natively
(`g++ -O2 -std=c++17 -ffp-contract=off -I../../../../../driver ../../../../../app/lineartest.cpp -o lt -pthread`),
run `./lt 256 1024 1 vec`, then the same `iverilog` line. To test your own
tile, replace `../../sources_1/new/tile_ref.v` with it and change the instance in the bench.
For `-DSYSTOLIC` add `../../sources_1/new/systolic_tile.v ../../sources_1/new/pe_mac.v`,
for `-DRAW` add `../../sources_1/new/raw_sums_out.v`.

Also checked in Verilator 5.032 on `lineartest`'s data (128x1024 and
256x3072): `tile_ref` (latency 34 and 4) and `systolic_tile`, bit-exact;
`-DRAW` beat count and TLAST; `-DDONE_EARLY=2` fails as it should.

Passes in Icarus for (N, K) = (128, 256), (256, 128), (128, 1024), (128, 3072),
(512, 256), and on `lineartest`'s own data (256x1024, 128x3072). With K = 3200
(G = 25) the controller raises `err` and sends nothing, as it should.

## Block design (multi_hp project, replacing lane_checker)

Save a copy of the project first: bwtest needs lane_checker.

1. The RTL is already in this project's `memory_thing.srcs/sources_1/new`
   (benches in `sim_1/new`). If Sources doesn't list `dequant_accumulator.v`,
   `raw_sums_out.v`, `fp32_funcs.vh`, `granule_desc.vh` and the tile yet, Add
   Sources > Add Files (leave "Copy sources into project" off) and mark both
   `.vh` files as Verilog Headers (Vivado finds the include next to the file,
   or mark them Global Include). `axi_controller.v` and `activation_buffer.v` are listed
   already. Right-click the canvas > Add Module for the controller, the
   compute block, the output stage (`dequant_accumulator`) and the buffer.
2. Delete `lane_checker_1`.
3. `fifo_w0..3/M_AXIS` -> `axi_controller_0/s_w0..3` (one drag each).
4. `axi_dma_4/M_AXIS_MM2S` -> `activation_buffer_0/s_act`.
5. Output stage to S2MM: `dequant_accumulator_0/m_res` -> `axi_dma_4/S_AXIS_S2MM`.
6. Buffer to controller, pin to pin: `loaded`, `beat_count`, `rel`, `rd_en`,
   `rd_addr`, `rd_data`, `rd_valid`. (`beat_count` must be the number of
   words received, 9G; for K = 3072 that is 216.)
7. Controller to compute block, pin to pin: `t_valid`, `t_clear`, `t_a`, `t_b`
   (controller -> block) and `t_done` (block -> controller).
8. Compute block to output stage: `t_c` (block -> output stage).
9. Controller to output stage, one drag: `axi_controller_0/m_gr` ->
   `dequant_accumulator_0/s_gr`.
10. Every `aclk` to `pl_clk0`, every `aresetn` to `proc_sys_reset_0/peripheral_aresetn`.
   Leave `err` open, or put it on a System ILA.

Coming from the earlier design (output stage inside the controller): refresh
`axi_controller_0` (it loses `t_c` and `m_res`, gains `m_gr`), delete the old
`axi_controller_0/m_res` -> S2MM and `t_c` -> controller nets, add
`dequant_accumulator`, then do steps 5, 8 and 9.
11. Validate, generate the bitstream, package it as before
   (`APP=multi_hp bash hw/package.sh <bit>`): the DMAs and addresses are
   unchanged, so the overlay is the same.

Timing: the build with the output stage inside the controller met 250 MHz
(WNS +0.279 ns, worst paths in axi_dma_4's S2MM skid buffer). The split only
moves `dequant_accumulator` into its own block with the same pipeline, so it
should still meet, but re-check the routed timing summary. If a path in it
fails, cut the fp32 step further and add a stage to its pipeline (the tags
ride along).

## Run on the board

```bash
make -C app lineartest
# on the board, after loading the app
sudo insmod ~/mydma.ko max_xfer=1048576
sudo ./lineartest                 # N = 1024, K = 1024
sudo ./lineartest 4096 1024 5     # qkv shape, 5 calls back to back
# call 0: 4096 of 4096 outputs received, 0 wrong, weights streamed in ... us -> OK
# PASS
```

If it hangs for 3 s and the DMA times out, check `err` on an ILA. It latches
on a `beat_count` that isn't 9G with 1 <= G <= 24 (the call is then skipped),
or on a TLAST in the wrong place (wrong lane length).
