#!/bin/sh
# Build dist/CZmd.xcframework: static libzmd for macOS (arm64+x86_64),
# iOS (arm64) and the iOS simulator (arm64+x86_64), with zmd.h and a module map.
#
# Assembled by hand (Info.plist + lipo) so it works with only the Command Line
# Tools; `xcodebuild -create-xcframework` produces the same layout.
#
#   scripts/make-xcframework.sh            # builds the slices first
set -eu
cd "$(dirname "$0")/.."

zig build apple

OUT=dist/CZmd.xcframework
rm -rf "$OUT"
mkdir -p "$OUT"

slice() { # id, then input libs
  id=$1; shift
  mkdir -p "$OUT/$id/Headers"
  lipo -create "$@" -output "$OUT/$id/libzmd.a"
  cp include/zmd.h include/zmd_template.h "$OUT/$id/Headers/"
  cat > "$OUT/$id/Headers/module.modulemap" <<'EOF'
module CZmd {
    header "zmd.h"
    header "zmd_template.h"
    export *
}
EOF
}

A=zig-out/apple
slice macos-arm64_x86_64            $A/macos-arm64/libzmd.a   $A/macos-x86_64/libzmd.a
slice ios-arm64                     $A/ios-arm64/libzmd.a
slice ios-arm64_x86_64-simulator    $A/ios-sim-arm64/libzmd.a $A/ios-sim-x86_64/libzmd.a

entry() { # id, platform, variant ('' for none), archs...
  id=$1; plat=$2; variant=$3; shift 3
  printf '\t\t<dict>\n'
  printf '\t\t\t<key>BinaryPath</key>\n\t\t\t<string>libzmd.a</string>\n'
  printf '\t\t\t<key>HeadersPath</key>\n\t\t\t<string>Headers</string>\n'
  printf '\t\t\t<key>LibraryIdentifier</key>\n\t\t\t<string>%s</string>\n' "$id"
  printf '\t\t\t<key>LibraryPath</key>\n\t\t\t<string>libzmd.a</string>\n'
  printf '\t\t\t<key>SupportedArchitectures</key>\n\t\t\t<array>\n'
  for a in "$@"; do printf '\t\t\t\t<string>%s</string>\n' "$a"; done
  printf '\t\t\t</array>\n'
  printf '\t\t\t<key>SupportedPlatform</key>\n\t\t\t<string>%s</string>\n' "$plat"
  if [ -n "$variant" ]; then
    printf '\t\t\t<key>SupportedPlatformVariant</key>\n\t\t\t<string>%s</string>\n' "$variant"
  fi
  printf '\t\t</dict>\n'
}

{
  printf '<?xml version="1.0" encoding="UTF-8"?>\n'
  printf '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
  printf '<plist version="1.0">\n<dict>\n\t<key>AvailableLibraries</key>\n\t<array>\n'
  entry macos-arm64_x86_64         macos ''        arm64 x86_64
  entry ios-arm64                  ios   ''        arm64
  entry ios-arm64_x86_64-simulator ios   simulator arm64 x86_64
  printf '\t</array>\n\t<key>CFBundlePackageType</key>\n\t<string>XFWK</string>\n'
  printf '\t<key>XCFrameworkFormatVersion</key>\n\t<string>1.0</string>\n</dict>\n</plist>\n'
} > "$OUT/Info.plist"

plutil -lint "$OUT/Info.plist" >/dev/null
echo "built $OUT"
du -sh "$OUT"/*/libzmd.a
