#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export HYPERFRAMES_NO_TELEMETRY=1 HYPERFRAMES_NO_UPDATE_CHECK=1
cli=.deps/hyperframes/node_modules/.bin/hyperframes
native=build/HTMLVideo.app/Contents/MacOS/HTMLVideo
resolution=${1:-1080p}
case "$resolution" in
  1080p) width=1920; height=1080; bitrate=8M; comparison=(hf-1) ;;
  4k) width=3840; height=2160; bitrate=32M; comparison=(cef2 cef4) ;;
  *) echo 'Usage: ./benchmark-complex.sh [1080p|4k]' >&2; exit 2 ;;
esac
if [[ ! -x "$cli" || ! -x "$native" ]]; then
  echo 'Run ./build.sh and npm install --prefix .deps/hyperframes --save-exact hyperframes@0.10.25 first.' >&2
  exit 1
fi
out=$(mktemp -d "$PWD/build/complex-bench.XXXXXX")
echo "$out"

run() {
  local mode=$1 trial=$2 name workers
  name="$mode-$trial"
  if [[ "$mode" == cef* ]]; then
    workers=${mode#cef}
    /usr/bin/time -p ./export-video.py complex-demo/index.html "$out/$name.mp4" --frames 360 \
      --resolution "$resolution" --workers "${workers:-1}" > "$out/$name.log" 2>&1
  else
    /usr/bin/time -p "$cli" render complex-demo --no-best-effort --fps 30 --gpu --video-bitrate "$bitrate" \
      --resolution "$resolution" --workers "${mode#hf-}" --output "$out/$name.mp4" > "$out/$name.log" 2>&1
  fi
  test "$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=codec_name,width,height,avg_frame_rate,duration,nb_frames \
    -of csv=p=0 "$out/$name.mp4")" = "h264,$width,$height,30/1,12.000000,360"
  printf '%s: %ss\n' "$name" "$(awk '/^real / {print $2}' "$out/$name.log")"
}

for mode in cef "${comparison[@]}" hf-auto; do run "$mode" 1; done
for mode in hf-auto cef "${comparison[@]}"; do run "$mode" 2; done
for mode in "${comparison[@]}" hf-auto cef; do run "$mode" 3; done
