#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
SDK="$(xcrun --show-sdk-path)"
xcrun clang++ -std=c++20 -O1 -g -fobjc-arc -isysroot "$SDK" -isystem "$SDK/usr/include/c++/v1"  -Wno-unused-parameter tests/session_tests.mm src/Output.mm src/ProcessTap.mm src/ClockDiagnostics.mm src/MeterView.mm src/RackControls.mm src/SpatialView.mm src/Theme.mm src/plugins/AURack.mm src/plugins/AURackUI.mm src/plugins/RackSlotView.mm -framework Cocoa -framework CoreAudioKit -framework AudioToolbox -framework CoreAudio -framework ScreenCaptureKit -framework CoreMedia -o build/session_tests
./build/session_tests
