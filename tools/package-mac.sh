#!/bin/bash
# Assemble a local app from source-built targets. No post-link modifications.
set -euo pipefail
cd "$(dirname "$0")/.."
config=build/standalone
cmake -S . -B "$config" -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DALICE_STANDALONE=ON "$@"
cmake --build "$config" --parallel 8
staging=$(mktemp -d build/bundle.XXXXXX)
trap 'rm -rf "$staging"' EXIT
app=$staging/Alice.app
contents=$app/Contents
bin=$contents/MacOS
res=$contents/Resources
mkdir -p "$bin" "$res"
cp "$config"/{alice,fgame.so,cgame.so} "$bin/"
cp "$config"/SDL3-LICENSE.txt COPYING.txt "$res/"
python3 tools/pack-overlays.py "$res"
cat >"$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>alice</string>
<key>CFBundleIdentifier</key><string>org.alice1.native</string>
<key>CFBundleName</key><string>Alice</string>
<key>CFBundleDisplayName</key><string>Alice</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>NSHighResolutionCapable</key><true/>
<key>ApplePressAndHoldEnabled</key><false/>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
plutil -lint "$contents/Info.plist"
# Replace only an earlier build of this same application. Restore it on failure.
if [[ -e build/Alice.app ]]; then
    [[ $(plutil -extract CFBundleIdentifier raw build/Alice.app/Contents/Info.plist) = org.alice1.native ]]
    mv build/Alice.app "$staging/old.app"
fi
if ! mv "$app" build/Alice.app; then
    if [[ -d $staging/old.app ]]; then
        trap - EXIT
        mv "$staging/old.app" build/Alice.app
    fi
    exit 1
fi
echo "Built $PWD/build/Alice.app"
