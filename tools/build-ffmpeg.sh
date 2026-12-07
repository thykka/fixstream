#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Cross-compiles the streaming mod's trimmed ffmpeg for the unit (32-bit ARM hard-float, glibc 2.39) with zig. It
# encodes AAC and is the Icecast source client. FFmpeg is LGPL 2.1 or later: see the mod's NOTICE. macOS only (BSD
# sed, /usr/bin/clang and /usr/bin/nm).
#
# Usage: build-ffmpeg.sh <standalone|reuse> <stock image>
#   standalone   FFmpeg 9.0.2, all FFmpeg code in the binary: the build the mod ships. It copies the result to the mod's
#                bin/ffmpeg, which apply.sh pins (it refuses any other build)
#   reuse        FFmpeg 4.4.8 (the unit's libav* ABI): only libavformat, libavfilter and the ffmpeg tool in the binary,
#                using the unit's libavcodec, libavutil and libswresample. Not shipped: 4.4.8 can't check a server's
#                certificate through Icecast, so its https protocol is left out
#   stock image  the stock EngineOS 5.0.4 Mixstream Pro update image (checked as patch.sh checks it), read only for the
#                unit's libraries to link against
# Both link the unit's glibc, libssl and libcrypto dynamically, so TLS adds no library to the unit.
#
# Needs zig (brew install zig), openssl@3 (brew install openssl@3; headers only, changed to the unit's 32-bit word
# size; OPENSSL_INCLUDE overrides their directory), curl, and what patch.sh needs. The shipped build used zig 0.17.1
# and OpenSSL 3.5.9's headers. The source comes from https://ffmpeg.org/releases/ into out/streaming-build/dl/, and
# is refused unless it matches the SHA-256 below.
# Work and output in out/streaming-build/: dl/ (the source), zig-cache/, and <option>/ with ffmpeg (stripped),
# configure.log and make.log.
# configure gets the zig wrappers by name (on PATH), system tools by their /usr/bin path, and other paths relative to
# the source tree, never a path in this checkout: ffmpeg prints its configure line (-buildconf, and in its banner), so
# such a path would put this machine's build path in the binary. A binary holding one is refused.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
if [ -f "$HERE/patch.sh" ]; then source "$HERE/patch.sh"; else source "$HERE/../patch.sh"; fi  # ROOT, E2, AZ01, sha256, die, ...
usage="usage: $0 <standalone|reuse> <stock image>"
[ $# = 2 ] || die "$usage"
OPT=$1 STOCK=$2
case "$OPT" in
	standalone) VER=9.0.2 SHA=8c3850283eb25fa026482078a04051e0be17347b09ef81a0849bec15a96e002e ;;
	reuse) VER=4.4.8 SHA=c73848c4ae283d9eaee7be3b276affbc3543380483555500d0dd2c9b7e1c39c3 ;;
	*) die "$usage" ;;
esac
OPENSSL=${OPENSSL_INCLUDE:-}
for d in "$OPENSSL" /opt/homebrew/opt/openssl@3/include/openssl /usr/local/opt/openssl@3/include/openssl; do
	[ -n "$d" ] && [ -f "$d/configuration.h" ] && { OPENSSL=$d; break; }
done
[ -f "$OPENSSL/configuration.h" ] || die "OpenSSL 3 headers not found (macOS: brew install openssl@3)"
command -v zig > /dev/null || die "zig not found (macOS: brew install zig)"
command -v curl > /dev/null || die "curl not found"
[ -n "$E2" ] || die "e2fsprogs (debugfs) not found (macOS: brew install e2fsprogs)"
[ -f "$STOCK" ] || die "no such file: $STOCK"
[ "$(sha256 "$STOCK")" = "$STOCK_SHA256" ] || die "stock image hash mismatch: $STOCK is not the stock EngineOS 5.0.4 Mixstream Pro image"

BUILD_DIR=$ROOT/out/streaming-build
OUT=$BUILD_DIR/$OPT
TAR=$BUILD_DIR/dl/ffmpeg-$VER.tar.xz
MOD_BIN=$(public_mod_dir 05-streaming)/bin
if [ ! -f "$TAR" ]; then
	mkdir -p "$BUILD_DIR/dl"
	curl -fL --proto =https -o "$TAR.part" "https://ffmpeg.org/releases/ffmpeg-$VER.tar.xz" \
		|| { rm -f "$TAR.part"; die "download of FFmpeg $VER failed"; }
	mv "$TAR.part" "$TAR"
fi
[ "$(sha256 "$TAR")" = "$SHA" ] || die "$TAR does not match its SHA-256 (delete it to download it again)"
rm -rf "$OUT"
mkdir -p "$OUT/bin" "$OUT/lib" "$OUT/include" "$OUT/stock"
export ZIG_GLOBAL_CACHE_DIR=$BUILD_DIR/zig-cache ZIG_LOCAL_CACHE_DIR=$BUILD_DIR/zig-cache

# The unit's libraries to link against, by the names the linker and their DT_NEEDED entries look for
"${AZ01[@]}" extract "$STOCK" "$OUT/stock" > /dev/null
RAW=$OUT/stock/rootfs.raw
for f in libavcodec.so.58.134.100 libavutil.so.56.70.100 libswresample.so.3.9.100 libssl.so.3 libcrypto.so.3 \
	libtheoradec.so.1.1.4 libtheoraenc.so.1.1.2 liblzma.so.5.4.7 libz.so.1.3.1 libogg.so.0.8.5; do
	"$E2/debugfs" -R "dump /usr/lib/$f $OUT/lib/$f" "$RAW" 2>/dev/null
	[ -s "$OUT/lib/$f" ] || die "missing $f in the stock rootfs"
	soname=$(echo "$f" | sed -E 's/(\.so\.[0-9]+).*/\1/')
	[ "$soname" = "$f" ] || ln -sf "$f" "$OUT/lib/$soname"
	ln -sf "$f" "$OUT/lib/${f%%.so*}.so"
done
rm -rf "$OUT/stock"

cp -R "$OPENSSL" "$OUT/include/openssl"
chmod -R u+w "$OUT/include"
sed -i '' -e 's/define SIXTY_FOUR_BIT_LONG/define THIRTY_TWO_BIT/' -e 's/undef THIRTY_TWO_BIT/undef SIXTY_FOUR_BIT_LONG/' "$OUT/include/openssl/configuration.h"

TARGET='-target arm-linux-gnueabihf.2.39 -mcpu=cortex_a17'
for t in cc:'cc' ld:'cc' cxx:'c++'; do
	# zig refuses FFmpeg's -mcpu and -march spellings; $TARGET already says the CPU
	printf '#!/bin/sh\nn=$#\nwhile [ $n -gt 0 ]; do\n\tcase "$1" in -mcpu=*|-march=*|-mtune=*) ;; *) set -- "$@" "$1" ;; esac\n\tshift; n=$((n-1))\ndone\nexec zig %s %s "$@"\n' "${t##*:}" "$TARGET" > "$OUT/bin/zig-${t%%:*}"
done
printf '#!/bin/sh\nexec zig ar "$@"\n' > "$OUT/bin/zig-ar"
printf '#!/bin/sh\nexec zig ranlib "$@"\n' > "$OUT/bin/zig-ranlib"
chmod +x "$OUT"/bin/*

tar -xf "$TAR" -C "$OUT"
cd "$OUT/ffmpeg-$VER"
OLD_FLAGS=; [ "$OPT" = reuse ] && OLD_FLAGS=--disable-postproc  # gone from newer FFmpeg
HTTPS=,https; [ "$OPT" = reuse ] && HTTPS=  # Without it, an https server fails instead of connecting with no certificate check, which is all 4.4.8 can do
export PATH="$OUT/bin:$PATH"
LINK_FLAGS="-L../lib -Wl,-rpath-link,../lib -Wl,--allow-shlib-undefined -Wl,-s"  # Relative to the source tree, where make runs
./configure --enable-cross-compile --arch=arm --cpu=cortex-a17 --target-os=linux \
	--cc=zig-cc --cxx=zig-cxx --ld=zig-ld --ar=zig-ar \
	--ranlib=zig-ranlib --nm=/usr/bin/nm --host-cc=/usr/bin/clang --pkg-config=false \
	--extra-cflags="-I../include -Wno-error" --extra-ldflags="$LINK_FLAGS" \
	--disable-autodetect --disable-doc --disable-debug --disable-stripping --disable-ffplay --disable-ffprobe \
	--disable-avdevice --disable-swscale $OLD_FLAGS --disable-everything \
	--enable-openssl \
	--enable-encoder=aac --enable-decoder=pcm_s16le,pcm_s32le --enable-muxer=adts,data --enable-demuxer=pcm_s16le,pcm_s32le,data \
	--enable-protocol=pipe,icecast,http$HTTPS,tcp,tls \
	--enable-filter=aresample,abuffer,abuffersink,aformat,anull,atrim > "$OUT/configure.log" 2>&1 \
	|| { tail -30 "$OUT/configure.log"; tail -30 ffbuild/config.log; exit 1; }

# configure finds sysctl in zig's glibc stubs, but glibc 2.39 has no such function or header
sed -i '' 's/^#define HAVE_SYSCTL 1$/#define HAVE_SYSCTL 0/' config.h
sed -i '' 's/^HAVE_SYSCTL=yes$/!HAVE_SYSCTL=yes/' ffbuild/config.mak
JOBS=$(getconf _NPROCESSORS_ONLN)
if [ "$OPT" = standalone ]; then
	make -j"$JOBS" ffmpeg > "$OUT/make.log" 2>&1 || { tail -30 "$OUT/make.log"; exit 1; }
else
	# Our libavformat and libavfilter, the unit's other libraries
	make -j"$JOBS" libavformat/libavformat.a libavfilter/libavfilter.a fftools/cmdutils.o fftools/ffmpeg.o \
		fftools/ffmpeg_opt.o fftools/ffmpeg_filter.o fftools/ffmpeg_hw.o > "$OUT/make.log" 2>&1 \
		|| { tail -30 "$OUT/make.log"; exit 1; }
	zig-cc $LINK_FLAGS -o ffmpeg fftools/cmdutils.o fftools/ffmpeg.o fftools/ffmpeg_opt.o fftools/ffmpeg_filter.o \
		fftools/ffmpeg_hw.o libavfilter/libavfilter.a libavformat/libavformat.a \
		-lavcodec -lswresample -lavutil -lssl -lcrypto -lm -lpthread >> "$OUT/make.log" 2>&1 \
		|| { tail -30 "$OUT/make.log"; exit 1; }
fi
cp ffmpeg "$OUT/ffmpeg"
! grep -aqF -e "$ROOT" -e "$HOME" "$OUT/ffmpeg" || die "$OUT/ffmpeg holds a build path"
[ "$OPT" != standalone ] || { mkdir -p "$MOD_BIN"; cp "$OUT/ffmpeg" "$MOD_BIN/ffmpeg"; }
file "$OUT/ffmpeg"
echo "$OPT (FFmpeg $VER): $(size "$OUT/ffmpeg") bytes"
