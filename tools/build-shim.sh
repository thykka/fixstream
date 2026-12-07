#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Cross-compiles the streaming mod's capture shim and hold helper for the unit with zig (32-bit ARM hard-float,
# glibc 2.39), from the mod's shim.c and hold.c. Needs zig (macOS: brew install zig); the shipped builds used
# zig 0.17.1.
# Usage: build-shim.sh
# Output: the mod's bin/shim.so and bin/emod-hold, the builds its apply.sh pins (it refuses any others). zig's cache
# goes to out/streaming-build/zig-cache.
# Works in both layouts patch.sh does (it is sourced from beside this script or from the directory above).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
if [ -f "$HERE/patch.sh" ]; then source "$HERE/patch.sh"; else source "$HERE/../patch.sh"; fi  # ROOT, public_mod_dir, die
command -v zig > /dev/null || die "zig not found (macOS: brew install zig)"
MOD=$(public_mod_dir 05-streaming)
mkdir -p "$MOD/bin"
export ZIG_GLOBAL_CACHE_DIR=$ROOT/out/streaming-build/zig-cache ZIG_LOCAL_CACHE_DIR=$ROOT/out/streaming-build/zig-cache
CC=(zig cc -target arm-linux-gnueabihf.2.39 -mcpu=cortex_a17 -O2 -Wall -Wextra -Werror)

"${CC[@]}" -shared -fPIC -s "$MOD/shim.c" -o "$MOD/bin/shim.so"
"${CC[@]}" -s "$MOD/hold.c" -o "$MOD/bin/emod-hold"
echo "zig $(zig version)"
ls -l "$MOD/bin/shim.so" "$MOD/bin/emod-hold"
