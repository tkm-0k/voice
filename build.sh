#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
arch=arm64
if [[ ${VOICE_INTEL_TEST:-} == 1 && $(uname -m) == x86_64 ]]; then arch=x86_64; fi
if [[ $# -gt 1 || ($# -eq 1 && $1 != --install) ]]; then
    printf 'Usage: %s [--install]\n' "$0" >&2
    exit 2
fi
if [[ -z ${DEVELOPER_DIR:-} && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
if [ -f ../app-install/swift-cache.sh ]; then
    . ../app-install/swift-cache.sh
else
    cache="$PWD/build.noindex/module-cache"
    mkdir -p "$cache"
    export CLANG_MODULE_CACHE_PATH="$cache"
fi
if [[ ! -f runtime.tar.gz || rebuild-runtime.sh -nt runtime.tar.gz || runtime/app-info.plist -nt runtime.tar.gz || runtime/voice.icns -nt runtime.tar.gz || runtime/module.modulemap -nt runtime.tar.gz || license -nt runtime.tar.gz ]]; then
    ./rebuild-runtime.sh
fi
identity=${VOICE_SIGN_IDENTITY:--}
app=voice.app
mkdir -p build.noindex
destination="$PWD/build.noindex/$app"
work=$(mktemp -d "$PWD/build.noindex/.voice-build-XXXXXXXX")
cleanup() {
    if [[ -d "$work/previous.app" && ! -e "$destination" ]]; then
        mv "$work/previous.app" "$destination" || return
    fi
    rm -rf "$work"
}
trap cleanup EXIT
target="$work/$app/Contents"
mkdir -p "$target/MacOS"
tar -xzf runtime.tar.gz -C "$target"
# A private development build may opt in to an existing data root.
if [[ -f local.json && -z "${VOICE_DISTRIBUTION:-}" ]]; then
    root=$(plutil -extract dataRoot raw local.json)
    [[ "$root" == /* && -d "$root" ]] || { echo 'Invalid dataRoot' >&2; exit 1; }
    plutil -insert VoiceProjectPath -string "$root" "$target/Info.plist"
    if notes=$(plutil -extract notesFolder raw local.json 2>/dev/null); then
        plutil -insert VoiceNotesFolder -string "$notes" "$target/Info.plist"
    fi
    identity=${VOICE_SIGN_IDENTITY:-Apple Development}
fi
plutil -insert VoiceBatchImport -bool YES "$target/Info.plist"
xcrun swiftc -module-cache-path "$cache" -target "$arch-apple-macos15.0" -file-prefix-map "$PWD"=. -whole-module-optimization -parse-as-library -swift-version 5 -O -I "$target/Resources/module" \
    -L "$target/Frameworks" -ltranscribe -lsqlite3 \
    -Xlinker -rpath -Xlinker '@executable_path/../Frameworks' \
    ./*.swift -o "$target/MacOS/voice"
codesign --force --sign "$identity" --timestamp=none "$work/$app"
codesign --verify --deep --strict "$work/$app"
if [[ -d "$destination" ]]; then mv "$destination" "$work/previous.app"; fi
mv "$work/$app" "$destination"

name=Voice.app
# A checkout can also use the workspace installer when available.
if [[ $# -eq 1 ]]; then
    if [[ -f ../app-install/install-app.sh ]]; then
        ../app-install/install-app.sh "$destination" "$name"
    else
        target="/Applications/$name"
        if [[ -e "$target" || -L "$target" ]]; then
            echo "Move the existing $target aside before installing." >&2
            exit 1
        fi
        ditto "$destination" "$target"
        codesign --verify --deep --strict "$target"
    fi
fi
