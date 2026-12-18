#!/bin/bash
# The section 5.2 router budgets on the bundled timetable parts, in an already booted iPhone simulator.
# Builds the timetable reader and router alone, optimized, so they can't depend on the rest of the app.
set -euo pipefail
cd "$(dirname "$0")/../.."
device="${1:?Pass the UDID of a booted iPhone simulator}"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun --sdk iphonesimulator swiftc -O -swift-version 6 -sdk "$sdk" -target "$(uname -m)-apple-ios17.0-simulator" \
    -module-cache-path "$scratch/modules" -module-name CoastBench -o "$scratch/bench" \
    Coast/{Timetable,TimetableAPI,TimetableStore,TransitRouter,PlanTransit,PlanStreets}.swift Tools/TransitBench/*.swift
xcrun simctl spawn "$device" "$scratch/bench" "$PWD" "$scratch"
