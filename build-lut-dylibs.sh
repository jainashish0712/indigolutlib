#!/usr/bin/env bash
# Builds the three dylibs into <repo>/lut-dist/ with release notes. Needs macOS + Xcode; GitHub runs it through build.yml.
# One dylib failing does not hold back the others. Works wherever the folder sits in the repo.
set -uo pipefail
OUT="${GITHUB_WORKSPACE:-$PWD}/lut-dist"
cd "$(dirname "$0")" || exit 1
mkdir -p "$OUT"

# Stops here on a LUT the dylibs could not use.
cc -O1 -Wall -Wextra test_lut.c -o test_lut && ./test_lut LUT.cube || {
  echo "::error::LUT.cube is not usable, nothing was built"
  exit 1
}

build() { # name, LUT file, extra linker flags
  local name="$1" cube="$2" commands
  shift 2
  xcrun -sdk iphoneos clang -arch arm64 -dynamiclib -O2 -fobjc-arc -Wall -Wextra -miphoneos-version-min=15.0 \
    -framework Foundation -framework CoreFoundation -framework UIKit -framework QuartzCore -framework CoreGraphics "$@" \
    -Wl,-sectcreate,__TEXT,__lut,"$cube" \
    -install_name "@rpath/$name.dylib" "$name.m" -o "$name.dylib" || return 1
  codesign -f -s - "$name.dylib" || return 1
  commands="$(otool -l "$name.dylib")" # captured first: with pipefail, grep -q could stop otool early and hide a match
  grep -q __lut <<<"$commands" || return 1
  mv "$name.dylib" "$OUT/"
}

# IndigoLUTLog is built only if its maths matches values worked out separately (test_log.c).
build_log() {
  cc -O1 -Wall -Wextra test_log.c -lm -o test_log && ./test_log LUT-log.cube &&
    build IndigoLUTLog LUT-log.cube -framework Photos -framework ImageIO
}

# Runs the dylibs' own code on this Mac. Only reported: this Mac is not an iPhone, so a failure does not hold back files.
check() { # source, LUT file, extra linker flags
  local name="$1" cube="$2"
  shift 2
  clang -fobjc-arc -Wall -framework Foundation "$@" "$name.m" -o "$name" && "./$name" "$cube"
}

result() { if "$@"; then echo passed; else echo FAILED; fi; }

photos="$(result build IndigoLUT LUT.cube -framework Photos -framework ImageIO 2>&1 | tee /dev/stderr | tail -n 1)"
preview="$(result build IndigoLUTPreview LUT.cube -framework Metal 2>&1 | tee /dev/stderr | tail -n 1)"
log="$(result build_log 2>&1 | tee /dev/stderr | tail -n 1)"
check_photo="$(result check test_photo LUT.cube -framework CoreGraphics -framework ImageIO 2>&1 | tee /dev/stderr | tail -n 1)"
check_preview="$(result check test_gpu LUT.cube -framework Metal 2>&1 | tee /dev/stderr | tail -n 1)"
check_log="$(result check test_log_photo LUT-log.cube -framework CoreGraphics -framework ImageIO 2>&1 |
  tee log_photo.txt /dev/stderr | tail -n 1)"

cat >"$OUT/notes.md" <<EOF
- **IndigoLUT.dylib** (build: $photos): saves photos without HDR and with the LUT baked in while the "LUT" button is on.
- **IndigoLUTPreview.dylib** (build: $preview): shows the LUT in the viewfinder. Button "VIEW".
- **IndigoLUTLog.dylib** (build: $log): saves photos with the original Apple Log LUT, fed the way Blackmagic Camera
  feeds it. Button "LOG"; long-press it to change exposure. Does nothing while "LUT" is on.

Checks on the build Mac: photo conversion $check_photo, preview colours $check_preview, LOG photo conversion $check_log.
$(grep -E '^(NOTE|FAIL): ' log_photo.txt | sed -E 's/^(NOTE|FAIL): /- LOG check \1: /')
EOF
cat "$OUT/notes.md"
[ "$photos" = passed ] || echo "::error::IndigoLUT.dylib did not build"
[ "$preview" = passed ] || echo "::error::IndigoLUTPreview.dylib did not build"
[ "$log" = passed ] || echo "::error::IndigoLUTLog.dylib did not build"
[ "$photos" = passed ] || [ "$preview" = passed ] || [ "$log" = passed ]
