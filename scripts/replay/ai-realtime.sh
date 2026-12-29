#!/bin/bash
set -euo pipefail
if [[ $# -ne 3 ]]; then
  echo 'usage: ai-realtime.sh caller-one.wav caller-two.wav new-output-directory' >&2
  exit 2
fi
repo_dir="$(cd "$(dirname "$0")/../.." && pwd)"
replay_tmp="$(mktemp -d "${TMPDIR:-/tmp}/verelay-ai-realtime.XXXXXX")"
trap 'rm -rf "$replay_tmp"' EXIT
"$repo_dir/scripts/replay/convert-pcm.sh" "$1" "$replay_tmp/one.pcm"
"$repo_dir/scripts/replay/convert-pcm.sh" "$2" "$replay_tmp/two.pcm"
"$repo_dir/scripts/replay/build.sh" ai-realtime "$replay_tmp/replay"
"$replay_tmp/replay" "$replay_tmp/one.pcm" "$replay_tmp/two.pcm" "$3"
