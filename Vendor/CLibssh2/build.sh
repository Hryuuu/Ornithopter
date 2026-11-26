#!/bin/zsh
# Builds CLibssh2.xcframework: libssh2 with the OpenSSL backend, linked
# statically into one universal (arm64 + x86_64) library for macOS.
# Sources come from the projects' release downloads and are checked against
# the SHA-256 values below before anything is built.
set -euo pipefail

LIBSSH2_VERSION=1.11.1
LIBSSH2_SHA256=d9ec76cbe34db98eec3539fe2c899d26b0c837cb3eb466a56b0f109cabf658f7
LIBSSH2_URL="https://libssh2.org/download/libssh2-$LIBSSH2_VERSION.tar.gz"
OPENSSL_VERSION=3.5.9
OPENSSL_SHA256=603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz"
MACOS_MIN=14.6
ARCHS=(arm64 x86_64)

here="${0:A:h}"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
work="${TMPDIR:-/tmp}/ornithopter-clibssh2-build"
jobs=$(sysctl -n hw.ncpu)
rm -rf "$work"
mkdir -p "$work/downloads"

fetch() {
    local url=$1 sha=$2 file="$work/downloads/${1:t}"
    /usr/bin/curl -fsSL -o "$file" "$url"
    echo "$sha  $file" | /usr/bin/shasum -a 256 -c - >/dev/null
    echo "$file"
}

openssl_tar=$(fetch "$OPENSSL_URL" "$OPENSSL_SHA256")
libssh2_tar=$(fetch "$LIBSSH2_URL" "$LIBSSH2_SHA256")

for arch in $ARCHS; do
    echo "== OpenSSL $OPENSSL_VERSION ($arch)"
    src="$work/openssl-$arch"
    prefix="$work/prefix-$arch"
    mkdir -p "$src"
    tar -xzf "$openssl_tar" -C "$src" --strip-components 1
    (cd "$src" &&
        ./Configure "darwin64-$arch-cc" no-shared no-tests no-docs no-apps no-engine no-module \
            --prefix="$prefix" --libdir=lib "-mmacosx-version-min=$MACOS_MIN" >/dev/null &&
        make -j"$jobs" build_libs >/dev/null &&
        make install_dev >/dev/null)

    echo "== libssh2 $LIBSSH2_VERSION ($arch)"
    src="$work/libssh2-$arch"
    mkdir -p "$src"
    tar -xzf "$libssh2_tar" -C "$src" --strip-components 1
    cmake -S "$src" -B "$src/build" -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_OSX_ARCHITECTURES="$arch" -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_MIN" \
        -DCMAKE_INSTALL_PREFIX="$prefix" -DCRYPTO_BACKEND=OpenSSL -DOPENSSL_ROOT_DIR="$prefix" \
        -DOPENSSL_USE_STATIC_LIBS=ON -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON \
        -DBUILD_EXAMPLES=OFF -DBUILD_TESTING=OFF -DENABLE_ZLIB_COMPRESSION=OFF >/dev/null
    cmake --build "$src/build" -j "$jobs" >/dev/null
    cmake --install "$src/build" >/dev/null

    libtool -static -o "$work/CLibssh2-$arch.a" "$prefix/lib/libssh2.a" "$prefix/lib/libcrypto.a" 2>/dev/null
done

headers="$work/headers"
mkdir -p "$headers"
cp "$work/prefix-arm64/include/"libssh2*.h "$headers/"
cat > "$headers/module.modulemap" <<'EOF'
module CLibssh2 {
    header "libssh2.h"
    export *
}
EOF

lipo -create "$work"/CLibssh2-*.a -output "$work/libCLibssh2.a"
strip -S "$work/libCLibssh2.a" 2>/dev/null
rm -rf "$here/CLibssh2.xcframework"
xcodebuild -create-xcframework -library "$work/libCLibssh2.a" -headers "$headers" \
    -output "$here/CLibssh2.xcframework" >/dev/null

mkdir -p "$here/licenses"
cp "$work/libssh2-arm64/COPYING" "$here/licenses/libssh2-COPYING.txt"
cp "$work/openssl-arm64/LICENSE.txt" "$here/licenses/OpenSSL-LICENSE.txt"
echo "libssh2 $LIBSSH2_VERSION, OpenSSL $OPENSSL_VERSION" > "$here/VERSIONS.txt"
echo "Built $here/CLibssh2.xcframework"
