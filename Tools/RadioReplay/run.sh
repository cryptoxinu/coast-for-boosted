#!/bin/bash
# Run against an already booted iPhone simulator. No physical radio or app installation.
set -euo pipefail
cd "$(dirname "$0")/../.."
device="${1:?Pass the UDID of a booted iPhone simulator}"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun --sdk iphonesimulator swiftc -swift-version 6 -sdk "$sdk" -target "$(uname -m)-apple-ios17.0-simulator" \
    -module-cache-path "$scratch/modules" -module-name CoastReplay -o "$scratch/replay" \
    Coast/{BoardModel,SetupMigration,BoardSession,PassiveCalibration,BoardStatus,LinkPhase,ConnectionDiagnostics,ConnectionPolicy,Protocol,BeamsTransaction,ModeTransaction,Mileage,RideExtras,Rides,RideGPS,RouteRecorder,RouteModel,RideLog,GPSCalibration,DemoRide,RideEnergy,RideEvents,RangeModel,PlanStreets,WatchRide,Telemetry,WatchPacket,HeartRate,RideHeartRateAnalysis,TripCheckStore}.swift \
    Shared/BoardAdvertisement.swift Tools/RadioReplay/*.swift
xcrun simctl spawn "$device" "$scratch/replay" ${2:+"$2"}
