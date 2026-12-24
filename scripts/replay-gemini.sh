#!/bin/bash
set -euo pipefail
if [[ $# -lt 2 || $# -gt 6 ]]; then
  echo 'usage: replay-gemini.sh input.wav output.jsonl [text|audio|transcript] [source] [target] [preset|clone]' >&2
  exit 2
fi
repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
replay_tmp="$(mktemp -d "${TMPDIR:-/tmp}/verelay-gemini.XXXXXX")"
trap 'rm -rf "$replay_tmp"' EXIT
if command -v ffmpeg >/dev/null 2>&1; then
  ffmpeg -nostdin -v error -i "$1" -f s16le -ar 16000 -ac 1 "$replay_tmp/input.pcm"
else
  afconvert -f data -d LEI16@16000 -c 1 "$1" "$replay_tmp/input.pcm"
fi
cache_dir="${TMPDIR:-/tmp}/verelay-gemini-swift-cache"
mkdir -p "$cache_dir"
swiftc -swift-version 5 -default-isolation MainActor -enable-upcoming-feature MemberImportVisibility \
  -module-cache-path "$cache_dir" -D DEBUG -parse-as-library \
  "$repo_dir/scripts/replay-gemini.swift" \
  "$repo_dir/Verelay/Translation/GoogleADCAuth.swift" \
  "$repo_dir/Verelay/Localization/AppLanguage.swift" \
  "$repo_dir/Verelay/Translation/GeminiLiveProtocol.swift" \
  "$repo_dir/Verelay/Translation/GeminiTranslationClient.swift" \
  "$repo_dir/Verelay/Translation/ContinuousStream.swift" \
  "$repo_dir/Verelay/Translation/TranslationClient.swift" \
  "$repo_dir/Verelay/Translation/LiveTranslationSession.swift" \
  "$repo_dir/Verelay/Translation/DoubaoTranslationClient.swift" \
  "$repo_dir/Verelay/Translation/DoubaoProtocol.swift" \
  "$repo_dir/Verelay/Translation/DoubaoSegmenter.swift" \
  "$repo_dir/Verelay/Translation/SentenceBoundary.swift" \
  "$repo_dir/Verelay/Translation/Glossary.swift" \
  "$repo_dir/Verelay/Translation/ServerItemLinks.swift" \
  "$repo_dir/Verelay/Translation/CredentialStore.swift" \
  "$repo_dir/Verelay/Models/SilenceGate.swift" \
  "$repo_dir/Verelay/CallAudioKit/AudioObjectProperty.swift" \
  "$repo_dir/Verelay/CallAudioKit/Resampler.swift" \
  "$repo_dir/Verelay/CallAudioKit/BridgeLog.swift" \
  -o "$replay_tmp/replay"
"$replay_tmp/replay" "$replay_tmp/input.pcm" "$2" "${3:-audio}" "${4:-zh}" "${5:-en}" "${6:-clone}"
