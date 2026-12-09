#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
video="$tmp/demo.mp4"
resolution=${1:-1080p}
begin_frame=${2:-auto}
./export-video.py demo.html "$video" --frames 150 --resolution "$resolution" --begin-frame "$begin_frame"
ffprobe -v error -select_streams v:0 -show_streams -of json "$video" > "$tmp/probe.json"
ffmpeg -v error -i "$video" -map 0:v:0 -f framemd5 "$tmp/frames.txt"
./export-video.py demo.html "$tmp/multi.mp4" --frames 150 --workers 4 --resolution "$resolution" --begin-frame "$begin_frame"
ffprobe -v error -select_streams v:0 -show_frames -show_streams \
  -show_entries stream=time_base,width,height:frame=pts -of json "$tmp/multi.mp4" > "$tmp/multi.json"
ffmpeg -hide_banner -i "$video" -i "$tmp/multi.mp4" -lavfi ssim -f null - 2> "$tmp/ssim.log"
python3 - "$tmp/probe.json" "$tmp/frames.txt" "$tmp/multi.json" "$tmp/ssim.log" "$resolution" <<'PY'
from fractions import Fraction
import json
import re
import sys

with open(sys.argv[1]) as f:
    [stream] = json.load(f)['streams']
width, height = (3840, 2160) if sys.argv[5] == '4k' else (1920, 1080)
assert (stream['codec_name'], stream['width'], stream['height']) == ('h264', width, height), stream
assert (stream['avg_frame_rate'], float(stream['duration'])) == ('30/1', 5.0), stream
with open(sys.argv[2]) as f:
    frames = [line.strip().split(',')[-1].strip() for line in f if not line.startswith('#')]
assert len(frames) == len(set(frames)) == 150, 'Expected 150 distinct decoded frames'
with open(sys.argv[3]) as f:
    joined = json.load(f)
[joined_stream] = joined['streams']
assert (joined_stream['width'], joined_stream['height']) == (width, height), joined_stream
base = Fraction(joined_stream['time_base'])
assert [frame['pts'] * base for frame in joined['frames']] == [Fraction(i, 30) for i in range(150)]
with open(sys.argv[4]) as f:
    ssim = float(re.search(r'All:([\d.]+)', f.read())[1])
assert ssim > 0.98, f'Unexpected multi-worker output: SSIM {ssim}'
print(f'PASS: 150 distinct H.264 frames; 4-worker timestamps exact, SSIM {ssim:.5f}')
PY
