#!/bin/bash
set -euo pipefail
if [[ $# -lt 2 || $# -gt 4 ]]; then
  echo 'usage: translation.sh input.mp3 output.jsonl [text|audio] [preset|once|always]' >&2
  exit 2
fi
repo_dir="$(cd "$(dirname "$0")/../.." && pwd)"
replay_tmp="$(mktemp -d "${TMPDIR:-/tmp}/verelay-replay.XXXXXX")"
trap 'rm -rf "$replay_tmp"' EXIT
"$repo_dir/scripts/replay/convert-pcm.sh" "$1" "$replay_tmp/input.pcm"
"$repo_dir/scripts/replay/build.sh" translation "$replay_tmp/replay"
"$replay_tmp/replay" "$replay_tmp/input.pcm" "$2" "${3:-audio}" "${4:-preset}"
