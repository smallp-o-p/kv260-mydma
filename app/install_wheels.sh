#!/bin/sh
# Install the offline wheel set on the KV260 (no internet needed).
# Run from the unpacked kv260-board-wheels folder:
#   sh install_wheels.sh
# The board's / is a RAM tmpfs, so packages go under /var/lib/docker/work
# (persistent) unless PYTHONUSERBASE is already set. Add the same export to
# your shell before running Python:
#   export PYTHONUSERBASE=/var/lib/docker/work/pyuser/.local
set -e
here=$(cd "$(dirname "$0")" && pwd)
export PYTHONUSERBASE="${PYTHONUSERBASE:-/var/lib/docker/work/pyuser/.local}"
mkdir -p "$PYTHONUSERBASE"
# Newer pip first: the board's pip 21.2.4 is old.
python3 -m pip install --user --no-index --find-links "$here/wheels" pip
python3 -m pip install --user --no-index --find-links "$here/wheels" --no-deps \
    -r "$here/requirements-board.txt"
python3 -c "import torch, transformers, numpy; print('torch', torch.__version__, 'transformers', transformers.__version__, 'numpy', numpy.__version__)"
echo "Installed into $PYTHONUSERBASE"
