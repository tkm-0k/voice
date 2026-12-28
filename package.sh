#!/bin/bash
# Generate a local ad-hoc test image from a clean source build.
set -euo pipefail
cd "$(dirname "$0")"
export VOICE_DISTRIBUTION=1 VOICE_SIGN_IDENTITY=-
./build.sh
stage=$(mktemp -d "$PWD/build.noindex/package.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
ditto --noextattr build.noindex/voice.app "$stage/Voice.app"
codesign --verify --strict --deep "$stage/Voice.app"
if plutil -extract VoiceProjectPath raw "$stage/Voice.app/Contents/Info.plist" >/dev/null 2>&1; then exit 1; fi
ln -s /Applications "$stage/Applications"
hdiutil create -volname Voice -fs HFS+ -srcfolder "$stage" -format UDZO -ov build.noindex/Voice.dmg
hdiutil verify build.noindex/Voice.dmg
