#!/usr/bin/env bash
# Package the PL design as a Kria app folder, ready to copy to the board.
#
# Usage:  [APP=name] [DTS=overlay.dts] bash hw/package.sh [design.bit] [outdir]
#   APP         default: memory_thing (uses hw/$APP.dts); multi_hp for the
#               four-weight-engine shell
#   DTS         default: hw/$APP.dts. Its firmware-name is rewritten to
#               $APP.bit.bin, so designs with the same DMAs can share one
#               overlay (the memory demo uses hw/multi_hp.dts)
#   design.bit  default: hw/memthing_wrapper.bit
#   outdir      default: out/
# Result: <outdir>/$APP/{$APP.bit.bin, $APP.dtbo, shell.json}
# On the board: sudo cp -r memory_thing /lib/firmware/xilinx/ && sudo xmutil loadapp memory_thing
#
# Needs python3 and dtc (`sudo apt install device-tree-compiler`).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(dirname "$HERE")
BIT=${1:-$HERE/memthing_wrapper.bit}
OUT=${2:-$ROOT/out}
APP=${APP:-memory_thing}    # folder name, .bit.bin name and .dtbo name must match
DTS=${DTS:-$HERE/$APP.dts}

mkdir -p "$OUT/$APP"
python3 "$ROOT/tools/bit2bin.py" "$BIT" "$OUT/$APP/$APP.bit.bin"
# -q hides two harmless warnings about AMD's generated dma-channel@ node names
sed "s/firmware-name = \"[^\"]*\"/firmware-name = \"$APP.bit.bin\"/" "$DTS" |
    dtc -@ -q -I dts -O dtb -o "$OUT/$APP/$APP.dtbo" -
cp "$HERE/shell.json" "$OUT/$APP/"

echo ">> packaged $OUT/$APP/"
ls -l "$OUT/$APP"
