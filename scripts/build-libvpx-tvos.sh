#!/usr/bin/env bash
# Device-only static libvpx with exactly the options measured by VP9Benchmark.
# Xcode's command-line tools suffice: no Homebrew, FFmpeg or system install.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/.build/vp9/appletvos"
PREFIX="$BUILD/install"
VPX_SHA=6df3ec34557879fff673706f4a1d9fbd0f3a6f0e
VENDOR="$ROOT/third_party/libvpx"
SDK="$(xcrun --sdk appletvos --show-sdk-path)"
[[ -f "$VENDOR/configure" && -f "$VENDOR/LICENSE" && -f "$VENDOR/PATENTS" ]] ||
    { echo "Missing vendored libvpx sources; restore third_party/libvpx from the checkout." >&2; exit 1; }
# Include the actual source contents, including local patches and file modes,
# without depending on Git metadata or contacting a remote.
SOURCE_HASH="$(python3 - "$VENDOR" <<'PYTHON'
import hashlib
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
digest = hashlib.sha256()
for path in sorted(p for p in root.rglob("*") if p.is_file()):
    digest.update(path.relative_to(root).as_posix().encode() + b"\0")
    digest.update(b"x" if path.stat().st_mode & 0o111 else b"-")
    digest.update(hashlib.sha256(path.read_bytes()).digest())
print(digest.hexdigest())
PYTHON
)"
STAMP="$( { shasum -a 256 "$ROOT/scripts/build-libvpx-tvos.sh"; echo "$SOURCE_HASH"; xcodebuild -version; echo "$SDK"; } | shasum -a 256 | cut -d' ' -f1 )"
# Confirm architecture before writing the success marker and bundled notices.
finish_install() {
    xcrun lipo "$PREFIX/lib/libvpx.a" -verify_arch arm64
    { printf 'libvpx 1.17.0 (%s)\n\n' "$VPX_SHA"; cat "$BUILD/vpx-src/LICENSE"; printf '\n'; cat "$BUILD/vpx-src/PATENTS"; } > "$BUILD/libvpx-notices.txt"
    printf '%s\n' "$STAMP" > "$BUILD/stamp"
    echo "Prepared $PREFIX/lib/libvpx.a"
}
if [[ -f "$BUILD/stamp" && "$(cat "$BUILD/stamp")" == "$STAMP" &&
      -f "$PREFIX/lib/libvpx.a" && -f "$PREFIX/include/vpx/vp8dx.h" &&
      -f "$BUILD/libvpx-notices.txt" ]] &&
    xcrun lipo "$PREFIX/lib/libvpx.a" -verify_arch arm64; then
    echo "Reusing verified tvOS arm64 libvpx"
    exit 0
fi
# Explicitly resume a completed installation interrupted only during
# final verification. Never adopt an unrelated or incomplete archive.
if [[ "${VP9_RESUME_VERIFY:-0}" == 1 ]]; then
    if [[ -f "$PREFIX/lib/libvpx.a" && -f "$PREFIX/include/vpx/vp8dx.h" &&
          -f "$BUILD/vpx-obj/libvpx.a" && -f "$BUILD/vpx-obj/vpx_config.h" &&
          -f "$BUILD/vpx-src/LICENSE" && -f "$BUILD/vpx-src/PATENTS" ]] &&
        [[ -f "$BUILD/source-stamp" && "$(cat "$BUILD/source-stamp")" == "$STAMP" ]] &&
        grep -Eq '^#define HAVE_NEON 1' "$BUILD/vpx-obj/vpx_config.h" &&
        grep -Eq '^#define CONFIG_VP9_DECODER 1' "$BUILD/vpx-obj/vpx_config.h" &&
        cmp -s "$BUILD/vpx-obj/libvpx.a" "$PREFIX/lib/libvpx.a"; then
        echo "Resuming final verification of previously compiled libvpx"
        finish_install
        exit 0
    fi
    echo "Cannot verify the previous installation; rerun without VP9_RESUME_VERIFY to rebuild." >&2
    exit 1
fi
JOBS="$(sysctl -n hw.logicalcpu)"
rm -rf "$BUILD"
mkdir -p "$BUILD" "$PREFIX"
echo "Building pinned libvpx 1.17.0, tvOS arm64 (NEON)"
cp -R "$VENDOR" "$BUILD/vpx-src"
printf '%s\n' "$STAMP" > "$BUILD/source-stamp"
# The exact build-only platform patch used by the on-device benchmark.
python3 - "$BUILD/vpx-src/build/make/configure.sh" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
s = p.read_text()
for old, new in [
    ('IOS_VERSION_MIN="7.0"', 'IOS_VERSION_MIN="26.0"'),
    ('-miphoneos-version-min', '-mtvos-version-min'),
    ('-ios_version_min', '-tvos_version_min'),
    ('iphoneos', 'appletvos'),
]:
    if old not in s:
        raise SystemExit(f"Unexpected upstream configure: {old}")
    s = s.replace(old, new)
p.write_text(s)
PY
mkdir "$BUILD/vpx-obj"
(
    cd "$BUILD/vpx-obj"
    "$BUILD/vpx-src/configure" --target=arm64-darwin-gcc --prefix="$PREFIX" \
        --disable-vp8 --disable-vp9-encoder --enable-vp9-decoder \
        --enable-vp9-highbitdepth --enable-multithread --enable-neon \
        --disable-neon-dotprod --disable-neon-i8mm --disable-sve --disable-sve2 \
        --disable-examples --disable-tools --disable-unit-tests --disable-docs \
        --disable-webm-io --disable-libyuv --disable-shared --enable-static
    grep -Eq '^#define HAVE_NEON 1' vpx_config.h
    make -j"$JOBS"
    make install
)
finish_install
