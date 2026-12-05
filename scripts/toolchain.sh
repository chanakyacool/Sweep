#!/bin/bash
# Sourced by build.sh and the Makefile. Makes SwiftPM work with only the Command Line Tools installed.
#
# The macOS 27 SDK implements SwiftUI's @State as a macro whose compiler plugin ships only with full Xcode,
# so with the Command Line Tools alone we build against the newest macOS 26 SDK, which still uses the
# property wrapper. Overriding the SDK also hides swift-testing's macro plugin, so its path is exported
# for `swift test` as SWEEP_TEST_FLAGS.
SWEEP_TEST_FLAGS=""
if [ -z "${SDKROOT:-}" ] && [ ! -d /Applications/Xcode.app ]; then
  for sdk in /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk; do [ -d "$sdk" ] && export SDKROOT="$sdk"; done
  plugins=/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
  [ -n "${SDKROOT:-}" ] && [ -d "$plugins" ] && SWEEP_TEST_FLAGS="-Xswiftc -plugin-path -Xswiftc $plugins"
fi
export SWEEP_TEST_FLAGS
