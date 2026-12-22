#!/bin/bash
# Builds "Phone Copy.app" into native/build. With --install, also puts it in /Applications.
# With --cli, builds only the command-line program that tests/test_native.py uses.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
flags=(-O -swift-version 5 -target "$(uname -m)-apple-macosx14.0")

# Some updates of Apple's command-line tools leave an old module.modulemap behind that breaks
# every Swift build. Hide it from the compiler here instead of changing system files.
swift_include=/Library/Developer/CommandLineTools/usr/include/swift
if [ -f $swift_include/module.modulemap ] && [ -f $swift_include/bridging.modulemap ]; then
    : > build/empty.modulemap
    cat > build/overlay.yaml <<EOF
{"version": 0, "case-sensitive": "false", "roots": [{"type": "file",
 "name": "$swift_include/module.modulemap", "external-contents": "$PWD/build/empty.modulemap"}]}
EOF
    flags+=(-vfsoverlay build/overlay.yaml -Xcc -ivfsoverlay -Xcc build/overlay.yaml)
fi

if [ "${1:-}" = --cli ]; then
    swiftc "${flags[@]}" Sources/Adb.swift Sources/CopyJob.swift cli/main.swift -o build/phonecopy-cli
    exit
fi

app="build/Phone Copy.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
swiftc "${flags[@]}" -parse-as-library Sources/*.swift -o "$app/Contents/MacOS/PhoneCopy"
if [ ! -f build/icon.icns ] || [ icon.swift -nt build/icon.icns ]; then
    swiftc "${flags[@]}" icon.swift -o build/icon
    build/icon build/icon.iconset
    iconutil -c icns build/icon.iconset -o build/icon.icns
fi
cp build/icon.icns "$app/Contents/Resources/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleName</key><string>Phone Copy</string>
    <key>CFBundleIdentifier</key><string>local.phonecopy</string>
    <key>CFBundleExecutable</key><string>PhoneCopy</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>NSHighResolutionCapable</key><true/>
</dict></plist>
EOF
codesign --force --sign - "$app"
echo "Built native/$app"

if [ "${1:-}" = --install ]; then
    rm -rf "/Applications/Phone Copy.app"
    cp -R "$app" /Applications/
    echo "Installed in /Applications"
fi
