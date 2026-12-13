#!/usr/bin/env bash
set -euo pipefail

archive="$1"
version="$2"
work="$3"
framework="$work/OpenSSL.framework"
slice="$framework/Versions/A"
sdk=$(xcrun --sdk macosx --show-sdk-path)
clang=$(xcrun --sdk macosx --find clang)
jobs=$(sysctl -n hw.logicalcpu)
if (( jobs > 4 )); then
  jobs=4
fi

mkdir -p "$slice/Headers" "$slice/Modules" "$slice/Resources" "$work/tmp"
export TMPDIR="$work/tmp"
tar -xzf "$archive" -C "$work"
source="$work/openssl-$version"

build_architecture() {
  local arch="$1" minimum="$2"
  local build="$work/build-$arch" stage="$work/install-$arch"
  mkdir "$build"
  (
    cd "$build"
    export SDKROOT="$sdk" MACOSX_DEPLOYMENT_TARGET="$minimum" CC="$clang"
    export CFLAGS="-O2 -fdebug-prefix-map=$work=/openssl-build -ffile-prefix-map=$work=/openssl-build"
    perl "$source/Configure" "darwin64-$arch-cc" no-asm no-shared no-tests no-apps \
      --prefix=/usr/local --openssldir=/etc/ssl
    make -j "$jobs" build_sw
    make DESTDIR="$stage" install_dev
  )

  "$clang" -arch "$arch" -isysroot "$sdk" -mmacosx-version-min="$minimum" -dynamiclib \
    -Wl,-all_load "$build/libssl.a" "$build/libcrypto.a" \
    -install_name @rpath/OpenSSL.framework/Versions/A/OpenSSL \
    -compatibility_version 1.0.0 -current_version 1.0.0 -o "$work/OpenSSL-$arch"
}

build_architecture x86_64 10.15
build_architecture arm64 11.0

xcrun lipo -create "$work/OpenSSL-x86_64" "$work/OpenSSL-arm64" -output "$slice/OpenSSL"
cp -R "$work/install-arm64/usr/local/include/openssl/." "$slice/Headers/"
for arch in arm64 x86_64; do
  cp "$work/install-$arch/usr/local/include/openssl/configuration.h" \
    "$slice/Headers/configuration-$arch.h"
done

cat > "$slice/Headers/configuration.h" <<'EOF'
#if defined(__arm64__)
# include "configuration-arm64.h"
#elif defined(__x86_64__)
# include "configuration-x86_64.h"
#else
# error Unsupported OpenSSL framework architecture
#endif
EOF

cat > "$slice/Headers/OpenSSL.h" <<'EOF'
#include <OpenSSL/crypto.h>
#include <OpenSSL/evp.h>
#include <OpenSSL/pem.h>
#include <OpenSSL/pkcs12.h>
#include <OpenSSL/rand.h>
#include <OpenSSL/rsa.h>
#include <OpenSSL/sha.h>
#include <OpenSSL/ssl.h>
#include <OpenSSL/x509.h>
#include <OpenSSL/x509v3.h>
EOF

cat > "$slice/Modules/module.modulemap" <<'EOF'
framework module OpenSSL [system] {
  umbrella header "OpenSSL.h"
  export *
  module * { export * }
}
EOF

cat > "$slice/Resources/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>OpenSSL</string>
  <key>CFBundleIdentifier</key><string>org.moonlightstream.OpenSSL</string>
  <key>CFBundleName</key><string>OpenSSL</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
</dict></plist>
EOF
cp "$source/LICENSE.txt" "$slice/Resources/LICENSE.txt"

ln -s A "$framework/Versions/Current"
for entry in OpenSSL Headers Modules Resources; do
  ln -s "Versions/Current/$entry" "$framework/$entry"
done

xcodebuild -create-xcframework -framework "$framework" -output "$work/OpenSSL.xcframework"
