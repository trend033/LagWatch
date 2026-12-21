#!/bin/zsh
set -eu
cd "${0:A:h}"
bundle="$HOME/Applications/LagWatch.app"
mkdir -p "$bundle/Contents/MacOS"
xcrun swiftc -O -target arm64-apple-macos14.0 -import-objc-header System.h \
    Sampler.swift Analysis.swift Panel.swift main.swift -o "$bundle/Contents/MacOS/LagWatch"
cp Info.plist "$bundle/Contents/Info.plist"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
