#!/bin/bash
# Builds one replay tool with the app's own services: build-replay.sh name output
# Whole folders rather than a file list, so a new source file breaks nothing.
set -euo pipefail
repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
cache_dir="${TMPDIR:-/tmp}/verelay-replay-swift-cache"
apm_dir="$repo_dir/Vendor/WebRTCAPM.xcframework/macos-arm64"
mkdir -p "$cache_dir"
swiftc -swift-version 5 -default-isolation MainActor -enable-upcoming-feature MemberImportVisibility \
  -module-cache-path "$cache_dir" -D DEBUG -parse-as-library \
  -I "$apm_dir/Headers" "$apm_dir/libWebRTCAPM.a" \
  "$repo_dir/scripts/$1.swift" \
  "$repo_dir"/Verelay/{Agent,CallAudioKit,Localization,Translation}/*.swift \
  "$repo_dir/Verelay/Models/SilenceGate.swift" \
  -o "$2"
