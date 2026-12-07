# SPDX-License-Identifier: GPL-3.0-or-later
# Live streaming to Icecast. Sourced by patch.sh.
#   1. Engine: the main UI also loads /usr/Engine/emod.qml (engine-patch.py, patch stream-ui)
#   2. /usr/Engine/Scripts/engine: Engine's start line preloads the capture shim, so Engine and what it starts get it, and the firmware updater that script also runs doesn't
#   3. The UI and its title rule, control script, shim, hold helper and encoder in /usr/Engine, and the systemd units
#   4. The control socket starts at boot. The stream's own service has no [Install] section, so it never does
#
# Compiled inputs, in bin/ next to this file, refused unless they are the builds below (STREAMING_BIN overrides the
# directory, for testing):
#   ffmpeg               tools/build-ffmpeg.sh standalone <stock image> (FFmpeg, LGPL 2.1 or later: see NOTICE)
#   shim.so, emod-hold   tools/build-shim.sh, from shim.c and hold.c

ENGINE=/usr/Engine/Engine
ENGINE_SCRIPT=/usr/Engine/Scripts/engine
UNITS=/usr/lib/systemd/system
BIN=${STREAMING_BIN:-$MOD/bin}

while read -r sum path; do
	[ -f "$BIN/$path" ] || die "missing $BIN/$path"
	[ "$(sha256 "$BIN/$path")" = "$sum" ] || die "$BIN/$path is not the expected build"
done <<'SUMS'
e925bd19865ad1ef030e96cf84965a2f6b2183e051da3d0e6cac57536b94cec3 ffmpeg
3575368b90d9e9698c20296b30aa81ae583531cad6167a27c5c505d5e144611c shim.so
09c8db651b1537ffd86ebdc3de8a1bdd2bde21585fd7202073d9319120884b76 emod-hold
SUMS

dbg "dump $ENGINE $FWORK/Engine.in"
python3 -I "$TOOLS/engine-patch.py" apply "$FWORK/Engine.in" "$FWORK/Engine" stream-ui
replace "$FWORK/Engine" "$ENGINE"

dbg "dump $ENGINE_SCRIPT $FWORK/start-script.in"
python3 -I - "$FWORK/start-script.in" "$FWORK/start-script" <<'PY'
import sys
src, dst = sys.argv[1:]
s = open(src, 'rb').read()
line = b'\n\t/usr/Engine/Engine -d0 '
assert s.count(line) == 1, 'unexpected Engine start line'
open(dst, 'wb').write(s.replace(line, b'\n\tLD_PRELOAD=/usr/Engine/emod-shim.so /usr/Engine/Engine -d0 '))
PY
replace "$FWORK/start-script" "$ENGINE_SCRIPT"

add "$MOD/emod.qml" /usr/Engine/emod.qml 0644
add "$MOD/emod-title.js" /usr/Engine/emod-title.js 0644  # Imported by emod.qml, from the same directory
add "$MOD/emod-stream" /usr/Engine/emod-stream 0755
add "$BIN/ffmpeg" /usr/Engine/emod-ffmpeg 0755
add "$BIN/emod-hold" /usr/Engine/emod-hold 0755
add "$BIN/shim.so" /usr/Engine/emod-shim.so 0755

for u in emod-stream-ctl.socket emod-stream-ctl@.service emod-stream.service; do
	add "$MOD/units/$u" "$UNITS/$u" 0644
done
add_symlink /etc/systemd/system/sockets.target.wants/emod-stream-ctl.socket "$UNITS/emod-stream-ctl.socket"
