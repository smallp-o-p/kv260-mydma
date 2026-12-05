#!/usr/bin/env bash
# Simulate the matmul demo: bash hw/demos/matmul/run_sim.sh [verilator|iverilog]
#   Regenerates the golden vectors if numpy is there, then runs tb_matmul_demo.v.
#   Verilator (5.x) is the default; Icarus works too but takes about a minute.
set -euo pipefail
cd "$(dirname "$0")/../../.."          # repo root: the tb reads hw/demos/matmul/demo_*.hex
SIM=${1:-verilator}
S=hw/memory_thing/memory_thing.srcs/sources_1/new
SRCS="hw/demos/matmul/tb_matmul_demo.v hw/demos/matmul/matmul_demo.v $S/systolic_tile.v $S/pe_mac.v"

if python3 -c "import numpy" 2>/dev/null; then
    python3 app/matmul_demo.py --dump hw/demos/matmul
fi

case $SIM in
    verilator)
        mkdir -p build/matmul_demo
        verilator --binary --timing -Wno-fatal -Wno-lint -Wno-style -Wno-SIDEEFFECT \
            --top-module tb_matmul_demo --Mdir build/matmul_demo -o tbm $SRCS >/dev/null
        build/matmul_demo/tbm ;;
    iverilog)
        mkdir -p build/matmul_demo
        iverilog -g2005 -o build/matmul_demo/tbm.vvp $SRCS
        vvp -n build/matmul_demo/tbm.vvp ;;
    *) echo "usage: $0 [verilator|iverilog]"; exit 2 ;;
esac
