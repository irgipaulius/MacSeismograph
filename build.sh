#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

APP="MacSeismograph.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

swiftc -O -swift-version 5 \
  -framework Cocoa \
  -framework QuartzCore \
  -framework IOKit \
  -framework Accelerate \
  -framework CoreAudio \
  -framework AVFoundation \
  -framework AudioToolbox \
  Sources/AccelerometerReader.swift \
  Sources/TrackpadSynth.swift \
  Sources/SpeakerTapAndSweep.swift \
  Sources/CancellationEngine.swift \
  Sources/FastScratchDetector.swift \
  Sources/SignalProcessor.swift \
  Sources/Views.swift \
  Sources/main.swift \
  -o "$APP/Contents/MacOS/MacSeismograph"

codesign --force --deep --sign - "$APP"
echo "Built and ad-hoc signed $APP"
