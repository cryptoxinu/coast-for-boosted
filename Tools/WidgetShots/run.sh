#!/bin/bash
# Draws every widget size and the Live Activity layouts to PNG files in an already booted simulator.
# Shows layout and color only. Tinting, vibrancy and StandBy need the real system.
set -euo pipefail
cd "$(dirname "$0")/../.."
device="${1:?Pass the UDID of a booted iPhone simulator}"
out="$(mkdir -p "${2:-docs}" && cd "${2:-docs}" && pwd)"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun actool Widgets/Assets.xcassets --compile "$scratch" --platform iphonesimulator \
    --minimum-deployment-target 17.0 >/dev/null
xcrun --sdk iphonesimulator swiftc -swift-version 6 -sdk "$sdk" -target "$(uname -m)-apple-ios17.0-simulator" \
    -module-cache-path "$scratch/modules" -module-name WidgetShots -o "$scratch/shots" \
    Widgets/{BoardWidget,BoardWidgetViews,RideActivityWidget}.swift Coast/{WidgetSnapshot,RideAttributes}.swift \
    Tools/WidgetShots/main.swift
xcrun simctl spawn "$device" "$scratch/shots" "$out"
