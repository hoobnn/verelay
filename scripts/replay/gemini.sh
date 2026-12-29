#!/bin/bash
set -euo pipefail
if [[ $# -lt 2 || $# -gt 6 ]]; then
  echo 'usage: gemini.sh input.wav output.jsonl [text|audio|transcript] [source] [target] [preset|clone]' >&2
  exit 2
fi
repo_dir="$(cd "$(dirname "$0")/../.." && pwd)"
replay_tmp="$(mktemp -d "${TMPDIR:-/tmp}/verelay-gemini.XXXXXX")"
trap 'rm -rf "$replay_tmp"' EXIT
"$repo_dir/scripts/replay/convert-pcm.sh" "$1" "$replay_tmp/input.pcm"
"$repo_dir/scripts/replay/build.sh" gemini "$replay_tmp/replay"
"$replay_tmp/replay" "$replay_tmp/input.pcm" "$2" "${3:-audio}" "${4:-zh}" "${5:-en}" "${6:-clone}"
