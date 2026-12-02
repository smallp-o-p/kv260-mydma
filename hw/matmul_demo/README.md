# matmul_demo: the FP8 systolic array on its own

One 16 x 16 matrix multiply per DMA transfer, on the same `systolic_tile.v`
and `pe_mac.v` the accelerator uses, with nothing else around it: no
controller, no activation buffer, no weight lanes, no scales.

```
C = A @ B        A: 16 x K, B: K x 16, every element an E4M3 (FP8) code
                 C: 16 x 16, exact (int64 = C * 2^18)

DDR --MM2S--> s_axis [ matmul_demo.v: 16 x 16 systolic_tile, 256 PEs ] m_axis --S2MM--> DDR
```

The accelerator itself builds the tile with one row (decode is a
matrix-vector product). Here all 16 rows are built, so every PE does work
and you get a real matmul out of one call.

| File | What it is |
| --- | --- |
| `matmul_demo.v` | The block: AXIS in, the array, AXIS out. A 6-state FSM, mostly comments |
| `tb_matmul_demo.v` | Testbench: drives it like the DMA, checks all 256 sums of every case |
| `run_sim.sh` | Runs the testbench in Verilator (default) or Icarus |
| `demo_in.hex`, `demo_out.hex` | The golden-model case the testbench starts with (from `app/matmul_demo.py --dump`) |
| `build_bd.tcl` | Builds the whole Vivado design: PS + one AXI DMA + this block |
| `../matmul_demo.dts` | Overlay: the DMA, and `mydma` bound to its `tx`/`rx` channels |
| `../../app/matmul_demo.py` | Board demo: quantizes A and B, one `MYDMA_XFER_CMD`, prints and checks C |

## The stream

**In**, one packet of 128-bit beats, two per k:

| Beat | Bytes 0..15 |
| --- | --- |
| `2k` | column k of A: byte r = `A[r][k]` |
| `2k + 1` | row k of B: byte c = `B[k][c]` |

TLAST on the last beat. K is just the packet length / 32 bytes; anything
from 1 to 2048 works (at 2048 even all-448 inputs fit the 48-bit sums).

Each pair of beats is one step of the array: PE(r, c) adds `A[r][k] * B[k][c]`
to its sum. That is why A goes in by columns and B by rows.

**Out**, 128 beats (2 KiB): beat `8r + j` holds `C[r][2j]` in bits 63:0
and `C[r][2j + 1]` in bits 127:64, as signed int64 = C * 2^18. Every E4M3
value is a multiple of 2^-9, so every product is a multiple of 2^-18 and the
sums are exact integers; divide by 262144 for the real value. In memory this
is just a row-major `int64[16][16]`.

## Inside matmul_demo.v

```
CLEAR --> LOAD --(TLAST)--> WAIT --(t_done)--> ROW --> SEND x8 --+--> DRAIN --> CLEAR
                                                ^                |
                                                +---- next row --+
```

* **CLEAR** pulses `t_clear` so every PE's sum starts at 0.
* **LOAD** holds `TREADY` high. An A beat is parked in a register; the B beat
  after it fires one `t_valid` step with both. The array never stalls: data
  moves one PE per clock and a valid bit travels with it.
* **WAIT** lets the last step ripple to the far corner (`t_done`, about
  35 clocks for 16 x 16).
* **ROW / SEND** copy one row of 16 sums out of the array, then send it as
  8 beats. **DRAIN** waits for the last beat (with TLAST) to leave.

## Simulate

From the repo root, with Verilator 5 (or Icarus: add `iverilog`):

```bash
bash hw/matmul_demo/run_sim.sh
#  K =   16  ok     demo (fp8_golden)
#   C from the array (top-left corner; matmul_demo.py --dump prints the same):
#      -11.4385   -1.6914  -20.1270   -2.4404  -13.4071    6.7383 ...
#  ...
#  K = 2048  ok     all +448 (largest sum)
#  ...
#  PASS: 12 matmuls, all 256 sums of each exact
```

If numpy is installed, the script first regenerates `demo_*.hex` from
`app/matmul_demo.py` (random floats quantized with `fp8_golden.e4m3_encode`,
expected sums from the golden model's integer table). The other cases are
random codes (all 256, NaN included) and the two overflow corners. Every case
has random gaps on the input and random backpressure on the output.

## Build (Vivado 2026.1)

New RTL project for `xck26-sfvc784-2LV-c` (or the KV260 board), separate
from `memory_thing`. In the Tcl console:

```tcl
source <repo>/hw/matmul_demo/build_bd.tcl
```

It adds `matmul_demo.v`, `systolic_tile.v` and `pe_mac.v`, builds and
validates the block design, and makes the wrapper the top. Generate
Bitstream, then copy `<proj>.runs/impl_1/matmul_demo_bd_wrapper.bit` to
`hw/matmul_demo/matmul_demo.bit` (CI packages it from there once it is
committed).

Expect about 256 DSPs (of 1248), a few thousand LUTs and roughly 15K FFs,
mostly the skew and pipeline registers (an estimate: not built yet). The
clock is 250 MHz like the accelerator. If timing fails, set `pl_clk0` to 200 MHz and load the driver with
`pl_clk_hz=200000000`.

## Run on the board

```bash
APP=matmul_demo bash hw/package.sh hw/matmul_demo/matmul_demo.bit
scp -r out/matmul_demo driver/mydma.ko app/matmul_demo.py app/qwen student@<board>:~/

# on the board
sudo cp -r ~/matmul_demo /lib/firmware/xilinx/
sudo xmutil unloadapp && sudo xmutil loadapp matmul_demo
sudo insmod ~/mydma.ko
sudo python3 ~/matmul_demo.py              # one 16 x 16 x 16 matmul, printed
sudo python3 ~/matmul_demo.py --k 512 --runs 100
```

`mydma.ko` must be a build that treats the weight engines as optional (this
design has only `tx` and `rx`); `dmesg` then shows `weight engines 0x0`.
The script prints the corners of A, A after FP8, B after FP8 and C from the
PL, how many of the 256 sums differ from numpy on the same FP8 values (must
be 0), and how far FP8 moved C from the float32 product (a few percent).
