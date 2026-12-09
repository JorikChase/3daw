#!/bin/sh
# validate.sh <set dir>: prints OK if every embedded line-grid probe shows real glass (sharp).
min=$(./tools/sharpness "$1"/_probe_*.png | awk '{print $1}' | sort -n | head -1)
if [ "$(echo "$min > 0.08" | bc)" = 1 ]; then echo "OK $1 ($min)"; else echo "BAD $1 ($min)"; fi
