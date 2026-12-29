#!/bin/bash
# All replay clients consume headerless 16 kHz mono signed Int16 samples.
set -euo pipefail
if [[ $# -ne 2 ]]; then
  echo 'usage: convert-pcm.sh input-audio output.pcm' >&2
  exit 2
fi

if command -v ffmpeg >/dev/null 2>&1; then
  exec ffmpeg -nostdin -v error -n -i "$1" -f s16le -ar 16000 -ac 1 "$2"
fi
if ! command -v afconvert >/dev/null || ! command -v python3 >/dev/null; then
  echo 'Install ffmpeg or use macOS afconvert with Python 3 to convert replay audio.' >&2
  exit 1
fi

# afconvert supports WAVE output. Parse its chunks instead of assuming a
# fixed header length, since metadata and padding can precede the PCM.
work="$(mktemp -d "${TMPDIR:-/tmp}/verelay-pcm.XXXXXX")"
trap 'rm -r "$work"' EXIT
afconvert -f WAVE -d LEI16@16000 -c 1 "$1" "$work/audio.wav"
python3 -IB - "$work/audio.wav" "$2" <<'PY'
import sys
import wave

with wave.open(sys.argv[1], "rb") as audio:
    if (audio.getframerate(), audio.getnchannels(), audio.getsampwidth()) != (16000, 1, 2):
        raise SystemExit("Unexpected audio format from afconvert")
    with open(sys.argv[2], "xb") as output:
        while True:
            chunk = audio.readframes(16384)
            if not chunk:
                break
            output.write(chunk)
PY
