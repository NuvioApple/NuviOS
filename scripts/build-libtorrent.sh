#!/bin/bash
# Builds libtorrent-rasterbar as a static library for one Apple platform.
#
#   scripts/build-libtorrent.sh macos | ios | ios-sim | tvos | tvos-sim
#
# Output: third_party/out/<platform>/lib/libtorrent-rasterbar.a (+ headers in
# third_party/out/include). Boost is header-only for this build; encryption is
# off so no OpenSSL is needed on any platform.
set -euo pipefail

PLATFORM=${1:?platform: macos | ios | ios-sim | tvos | tvos-sim}
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TP="$ROOT/third_party"
SRC="$TP/libtorrent"
BOOST="$TP/boost_1_86_0"
BUILD="$TP/build/$PLATFORM"
OUT="$TP/out/$PLATFORM"

COMMON=(-G Ninja -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF
  -Dstatic_runtime=OFF -Dencryption=OFF -Ddeprecated-functions=OFF
  -Dbuild_tests=OFF -Dbuild_examples=OFF -Dbuild_tools=OFF -Dpython-bindings=OFF
  -Dwebtorrent=OFF -Di2p=OFF -Dlogging=OFF
  -DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=ON -DCMAKE_DISABLE_FIND_PACKAGE_GnuTLS=ON
  -DCMAKE_DISABLE_FIND_PACKAGE_LibGcrypt=ON
  -DCMAKE_CXX_STANDARD=17 -DCMAKE_POSITION_INDEPENDENT_CODE=ON
  -DBoost_INCLUDE_DIR="$BOOST" -DBOOST_ROOT="$BOOST"
  -DCMAKE_INSTALL_PREFIX="$OUT")

case "$PLATFORM" in
  macos)    PLAT=(-DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0) ;;
  ios)      PLAT=(-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0) ;;
  ios-sim)  PLAT=(-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphonesimulator -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0) ;;
  tvos)     PLAT=(-DCMAKE_SYSTEM_NAME=tvOS -DCMAKE_OSX_SYSROOT=appletvos -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0) ;;
  tvos-sim) PLAT=(-DCMAKE_SYSTEM_NAME=tvOS -DCMAKE_OSX_SYSROOT=appletvsimulator -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0) ;;
  *) echo "unknown platform $PLATFORM"; exit 2 ;;
esac

echo "Configuring libtorrent for $PLATFORM"
cmake -S "$SRC" -B "$BUILD" "${COMMON[@]}" "${PLAT[@]}"
echo "Building libtorrent for $PLATFORM (this takes a few minutes)"
cmake --build "$BUILD"
cmake --install "$BUILD"
echo "Done: $OUT"
