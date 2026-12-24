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
"$repo_dir/scripts/build-replay.sh" replay-gemini "$replay_tmp/replay"
"$replay_tmp/replay" "$replay_tmp/input.pcm" "$2" "${3:-audio}" "${4:-zh}" "${5:-en}" "${6:-clone}"
