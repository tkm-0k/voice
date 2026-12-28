#!/bin/bash
# Build the pinned recognition engine and package only redistributable runtime files.
set -euo pipefail
cd "$(dirname "$0")"
arch=arm64
if [[ ${VOICE_INTEL_TEST:-} == 1 && $(uname -m) == x86_64 ]]; then arch=x86_64; fi
rev=fcdf11ce393741db1bf7a84c9d3b6d74c6684866
mkdir -p build.noindex
work=$(mktemp -d "$PWD/build.noindex/runtime.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
src="$work/transcribe.cpp-$rev"
curl -fLSs --retry 2 "https://codeload.github.com/handy-computer/transcribe.cpp/tar.gz/$rev" -o "$work/src.tgz"
echo "2549f11a50447b95db742844b0c1f7c9eb4a9fa9408aa23ff800e34aa7a1a8a2  $work/src.tgz" | shasum -a 256 -c -
tar xzf "$work/src.tgz" -C "$work"
res="$work/Contents/Resources"
mkdir -p "$work/Contents/Frameworks" "$res/module"
cp runtime/app-info.plist "$work/Contents/Info.plist"
cp runtime/voice.icns "$res/"
cp runtime/module.modulemap "$src/include/transcribe.h" "$res/module/"
cp "$src/LICENSE" "$res/transcribe-LICENSE"
cp "$src/THIRD-PARTY-LICENSES.md" "$res/transcribe-THIRD-PARTY-LICENSES.md"
cp license "$res/voice-license.txt"
metal=ON
if [[ $arch == x86_64 ]]; then metal=OFF; fi
cmake -S "$src" -B "$work/build" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_FLAGS="-ffile-prefix-map=\"$work\"=." -DCMAKE_CXX_FLAGS="-ffile-prefix-map=\"$work\"=." \
    -DCMAKE_OSX_ARCHITECTURES="$arch" -DCMAKE_OSX_DEPLOYMENT_TARGET=12.0 \
    -DTRANSCRIBE_BUILD_SHARED=ON -DTRANSCRIBE_INSTALL=ON \
    -DTRANSCRIBE_BUILD_TESTS=OFF -DTRANSCRIBE_BUILD_EXAMPLES=OFF \
    -DTRANSCRIBE_METAL="$metal" -DGGML_METAL_EMBED_LIBRARY=ON
cmake --build "$work/build" --parallel 4
cmake --install "$work/build" --prefix "$work/install"
cp -P "$work/install/lib/"*.dylib "$work/Contents/Frameworks/"
for lib in "$work/Contents/Frameworks/"*.dylib; do
    if [[ ! -L "$lib" ]]; then codesign --force --sign - "$lib"; fi
done
COPYFILE_DISABLE=1 tar czf "$work/runtime.tar.gz" -C "$work/Contents" Info.plist Frameworks Resources
mv "$work/runtime.tar.gz" runtime.tar.gz
