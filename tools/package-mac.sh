#!/bin/bash
# Assemble and ad-hoc sign the standalone Apple Silicon app.
set -euo pipefail
cd "$(dirname "$0")/.."
build_id=$(python3 tools/build-id.py)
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
cat >"$contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>alice</string>
<key>CFBundleIdentifier</key><string>org.alice1.native</string>
<key>CFBundleName</key><string>Alice</string>
<key>CFBundleDisplayName</key><string>Alice</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>$build_id</string>
<key>CFBundleShortVersionString</key><string>${build_id:0:4}.${build_id:4:2}.${build_id:6:2}</string>
<key>NSHighResolutionCapable</key><true/>
<key>ApplePressAndHoldEnabled</key><false/>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
plutil -lint "$contents/Info.plist"
# Seal the modules before signing the bundle containing them. This is not a
# Developer ID signature or notarization; it requires no private credentials.
codesign --force --sign - "$bin/fgame.so" "$bin/cgame.so"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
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
echo "Built $PWD/build/Alice.app ($build_id)"
