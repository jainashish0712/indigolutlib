#!/usr/bin/env bash
# Builds the four dylibs into <repo>/lut-dist/ with release notes. Needs macOS + Xcode; GitHub runs it through build.yml.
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
    build IndigoLUTLog LUT-log.cube -framework Photos -framework ImageIO -framework CoreImage -framework UniformTypeIdentifiers
}

# IndigoLUTRaw uses the same maths, so it is built only if that matches too.
build_raw() {
  cc -O1 -Wall -Wextra test_log.c -lm -o test_log && ./test_log LUT-log.cube >/dev/null &&
    build IndigoLUTRaw LUT-log.cube -framework Photos -framework ImageIO -framework CoreImage -framework UniformTypeIdentifiers
}

# Apple's RAW reader on a real Indigo DNG. The sample is a file a user shared on Adobe's Project Indigo forum; it is
# downloaded for this check only.
SAMPLE_DNG='https://www.dropbox.com/scl/fi/b3rovjvl3wi0iaanrgtdt/IMG_8662.dng?rlkey=6jibzqzpu705m5os3pof606i6&dl=1'
check_raw() {
  curl -sfL -m 120 -o sample.dng "$SAMPLE_DNG" || {
    echo "NOTE: the sample DNG could not be downloaded, so the RAW path was not run"
    return 1
  }
  clang -fobjc-arc -Wall -framework Foundation -framework CoreGraphics -framework CoreImage -framework ImageIO \
    test_raw.m -o test_raw && ./test_raw LUT-log.cube sample.dng
}

# Runs the dylibs' own code on this Mac. Only reported: this Mac is not an iPhone, so a failure does not hold back files.
check() { # source, LUT file, extra linker flags
  local name="$1" cube="$2"
  shift 2
  clang -fobjc-arc -Wall -framework Foundation "$@" "$name.m" -o "$name" && "./$name" "$cube"
}

result() { if "$@"; then echo passed; else echo FAILED; fi; }

# Each step's output is kept, so compiler errors can go into the release notes.
photos="$(result build IndigoLUT LUT.cube -framework Photos -framework ImageIO -framework UniformTypeIdentifiers 2>&1 | tee out1.txt /dev/stderr | tail -n 1)"
preview="$(result build IndigoLUTPreview LUT.cube -framework Metal 2>&1 | tee out2.txt /dev/stderr | tail -n 1)"
log="$(result build_log 2>&1 | tee out3.txt /dev/stderr | tail -n 1)"
raw="$(result build_raw 2>&1 | tee out6.txt /dev/stderr | tail -n 1)"
check_raw_dng="$(result check_raw 2>&1 | tee raw_check.txt /dev/stderr | tail -n 1)"
check_photo="$(result check test_photo LUT.cube -framework CoreGraphics -framework ImageIO 2>&1 | tee out4.txt /dev/stderr | tail -n 1)"
check_preview="$(result check test_gpu LUT.cube -framework Metal 2>&1 | tee out5.txt /dev/stderr | tail -n 1)"
check_log="$(result check test_log_photo LUT-log.cube -framework CoreGraphics -framework CoreImage -framework ImageIO 2>&1 |
  tee log_photo.txt /dev/stderr | tail -n 1)"

# FAIL lines of the plain checks too (log_photo.txt's are already listed as "LOG check").
errors="$({ grep -hE -A2 '( error: |^Undefined symbols|^ld: |^clang: error)' out?.txt log_photo.txt raw_check.txt
  grep -h '^FAIL' out?.txt; } | head -n 40)"
[ -z "$errors" ] || errors="$(printf 'Build errors:\n\n```\n%s\n```' "$errors")"

cat >"$OUT/notes.md" <<EOF
- **IndigoLUT.dylib** (build: $photos): saves photos without HDR and with the LUT baked in while the "LUT" button is on.
- **IndigoLUTPreview.dylib** (build: $preview): shows the LUT in the viewfinder. Button "VIEW".
- **IndigoLUTLog.dylib** (build: $log): saves photos with the original Apple Log LUT, fed the way Blackmagic Camera
  feeds it. Button "LOG": flick up for the next look (709, sRGB, 2.4, P3, 2020, HLG), long-press for exposure. Does
  nothing while "LUT" is on.

- **IndigoLUTRaw.dylib** (build: $raw): while the "RAW" button is on, adds a second photo made from Indigo's DNG:
  Apple Log, then the original LUT, at the brightness of Indigo's own JPEG. Indigo's files are not changed.

Check of the RAW path on a sample Indigo DNG: $check_raw_dng.
$(grep -E '^(NOTE|FAIL): ' raw_check.txt | sed -E 's/^(NOTE|FAIL): /- RAW check \1: /')

Checks on the build Mac: photo conversion $check_photo, preview colours $check_preview, LOG photo conversion $check_log.
$(grep -E '^(NOTE|FAIL): ' log_photo.txt | sed -E 's/^(NOTE|FAIL): /- LOG check \1: /')

$errors
EOF
cat "$OUT/notes.md"
[ "$photos" = passed ] || echo "::error::IndigoLUT.dylib did not build"
[ "$preview" = passed ] || echo "::error::IndigoLUTPreview.dylib did not build"
[ "$log" = passed ] || echo "::error::IndigoLUTLog.dylib did not build"
[ "$raw" = passed ] || echo "::error::IndigoLUTRaw.dylib did not build"
[ "$photos" = passed ] || [ "$preview" = passed ] || [ "$log" = passed ] || [ "$raw" = passed ]
