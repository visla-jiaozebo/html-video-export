#!/usr/bin/env python3
"""Decode frame index color blocks; H.264 range conversion permits tolerance."""
import subprocess,sys
path=sys.argv[1] if len(sys.argv)>1 else 'demo-raf.mp4'
expected=int(sys.argv[2]) if len(sys.argv)>2 else 150
pixels=subprocess.check_output(['ffmpeg','-v','error','-i',path,'-vf','crop=8:8:40:40,scale=1:1','-pix_fmt','rgb24','-f','rawvideo','-'])
if len(pixels)!=expected*3: raise SystemExit(f'Frame count mismatch: {len(pixels)//3} vs {expected}')
bad=[];max_error=0
for frame in range(expected):
 actual=tuple(pixels[frame*3:frame*3+3]);v=(frame*37)%256; target=(v,255-v,(frame*71)%256);error=max(abs(a-b) for a,b in zip(actual,target));max_error=max(max_error,error)
 if error>18: bad.append((frame,actual,target,error))
print(f'frames={expected} mismatches={len(bad)} max_channel_error={max_error} tolerance=18')
for v in bad[:10]:print(v)
if bad:raise SystemExit(1)
