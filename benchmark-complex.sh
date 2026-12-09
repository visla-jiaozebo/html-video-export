#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export HYPERFRAMES_NO_TELEMETRY=1 HYPERFRAMES_NO_UPDATE_CHECK=1
cli=.deps/hyperframes/node_modules/.bin/hyperframes
native=build/HTMLVideo.app/Contents/MacOS/HTMLVideo
resolution=${1:-1080p}
duration=${2:-12}
usage() { echo 'Usage: ./benchmark-complex.sh [1080p|4k] [12|60]' >&2; exit 2; }
case "$resolution" in
  1080p) width=1920; height=1080; bitrate=8M; comparison=(hf-1) ;;
  4k) width=3840; height=2160; bitrate=32M; comparison=(cef2 cef4) ;;
  *) usage ;;
esac
case "$duration" in 12|60) ;; *) usage ;; esac
frames=$((duration * 30))
if [[ ! -x "$cli" || ! -x "$native" ]]; then
  echo 'Run ./build.sh and npm install --prefix .deps/hyperframes --save-exact hyperframes@0.10.25 first.' >&2
  exit 1
fi
out=$(mktemp -d "$PWD/build/complex-bench.XXXXXX")
project=complex-demo
if [[ "$duration" == 60 ]]; then
  project="$out/project"
  mkdir "$project"
  sed 's/data-duration="12"/data-duration="60"/' complex-demo/index.html > "$project/index.html"
  cp complex-demo/gsap.min.js "$project/"
fi
echo "$out"

run() {
  local mode=$1 trial=$2 name workers
  name="$mode-$trial"
  if [[ "$mode" == cef* ]]; then
    workers=${mode#cef}
    /usr/bin/time -p ./export-video.py "$project/index.html" "$out/$name.mp4" --frames "$frames" \
      --resolution "$resolution" --workers "${workers:-1}" > "$out/$name.log" 2>&1
  else
    /usr/bin/time -p "$cli" render "$project" --no-best-effort --fps 30 --gpu --video-bitrate "$bitrate" \
      --resolution "$resolution" --workers "${mode#hf-}" --output "$out/$name.mp4" > "$out/$name.log" 2>&1
  fi
  test "$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=codec_name,width,height,avg_frame_rate,duration,nb_frames \
    -of csv=p=0 "$out/$name.mp4")" = "h264,$width,$height,30/1,$duration.000000,$frames"
  printf '%s: %ss\n' "$name" "$(awk '/^real / {print $2}' "$out/$name.log")"
}

if [[ "$duration" == 60 ]]; then
  for trial in 1 2 3; do
    if (( trial % 2 )); then modes=(cef4 hf-auto); else modes=(hf-auto cef4); fi
    for mode in "${modes[@]}"; do run "$mode" "$trial"; done
  done
else
  for mode in cef "${comparison[@]}" hf-auto; do run "$mode" 1; done
  for mode in hf-auto cef "${comparison[@]}"; do run "$mode" 2; done
  for mode in "${comparison[@]}" hf-auto cef; do run "$mode" 3; done
fi
