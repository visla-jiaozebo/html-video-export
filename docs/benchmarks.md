# Benchmarks and performance decisions

**Keep one production path:** Chromium's normal compositor scheduling, a pixel stamp to verify the delivered frame, Metal RGB→NV12, and VideoToolbox H.264 through `AVAssetWriter`. MP4 writing did not limit throughput in the measured workload. x264 `ultrafast` is a candidate for faster CPU encoding, not a production mode. No custom Viz build is needed for the current path.

## HTML-to-MP4 baseline

Apple M1 Pro, CEF 156.0.34, HyperFrames 0.10.25, H.264 at 30 fps. The 60-second fixture repeats the same 12-second GSAP animation five times (1,800 frames). Times are three-run medians, from CLI launch through MP4 publication, including startup, shutdown, and segment concatenation. Export fps is frames divided by wall-clock time, not the output frame rate.

| Exporter | Workers | Wall time | Export fps | vs. HF 1 worker | vs. HF auto |
| --- | ---: | ---: | ---: | ---: | ---: |
| HyperFrames | 1 | 63.56 s | 28.3 | 1.00× | 0.51× |
| HyperFrames | 5 (auto) | 32.55 s | 55.3 | 1.95× | 1.00× |
| CEF + VideoToolbox | 4 | 11.05 s | 162.9 | **5.75×** | **2.95×** |

The supplementary CEF single-worker run took **33.62 s / 53.5 fps**, or **1.89×** HyperFrames with one worker. Single-worker data was collected in a separate batch on the same fixture. CEF and HyperFrames produced about 5.7 and 7.6 Mbps respectively in the multi-worker test; this is not an equal-bitrate quality comparison. Verification checked exact PTS and sampled motion in the final loop, not just the declared frame count.

One instrumented four-worker CEF run took 11.08 s: 1.465 s to first append, 9.250 s from first append to final segment publication (about 195 fps over that interval), and 0.365 s afterward, including 0.111 s for concatenation. About 16.5% of wall time was outside that active interval. Do not attribute the difference between sustained throughput and end-to-end fps to Viz.

### Short 4K benchmark

The 12-second, 360-frame fixture was rendered at native 3840×2160 via device scale factor 2. Median wall times: CEF **7.84 / 7.47 / 8.05 s** at **1 / 2 / 4 workers**, versus **18.68 s** for HyperFrames auto (5 workers). Two workers were best on this machine, about **2.50×** HyperFrames auto. Standalone VideoToolbox sustained about **55 fps** at 4K; adding sessions did not raise aggregate throughput. These runs do not establish an optimal worker count on other machines or scenes.

## Encoding and writing: A/B/C

1080p, the same 180 predecoded NV12 buffers cycled to encode 1,800 frames. Hardware H.264 with an 8 Mbps target, High profile, no B-frames, and a 60-frame keyframe interval. The timer excludes decoding and initialization; it includes all encoding callbacks (where visible) and MP4 finalization. For four workers, A and B write four independent MP4s without concatenating them. Three-run medians:

| Path | 1 worker | 4 workers |
| --- | ---: | ---: |
| A: NV12 → `AVAssetWriter` encodes and writes MP4 | 9.338 s / 192.8 fps | 9.184 s / 196.0 fps |
| B: `VTCompressionSession` encodes → `AVAssetWriter` muxes compressed `CMSampleBuffer`s | 9.280 s / 194.0 fps | 9.362 s / 192.3 fps |
| C: Same encoder as B → discard compressed `CMSampleBuffer`s after callback | 9.231 s / 195.0 fps | 9.348 s / 192.6 fps |

A/B outputs had exact PTS; B/C received all 1,800 callbacks. B was only **49 ms** slower than C with one worker and **14 ms** slower with four workers (under **0.6%**). B's compressed append averaged about **0.08 ms/frame**; it sometimes took several milliseconds, but the writer was ready on every initial check. In four-worker A, the initial check returned false for a median of **1,021 of 1,800 frames (57%)**, yet A was not slower than B. `readyForMoreMediaData` reports backpressure, not its cause. The A/B/C result does not show a disk or mux bottleneck at this workload and output location; it is not a test of slow or networked storage.

Use **roughly 190–196 fps** as the measured 1080p capacity of this machine for the tested VideoToolbox H.264 settings, not as a theoretical maximum. Multiple hardware encoder instances did not materially improve aggregate fps.

## CPU encoders

### Encode-only screening

Same 1080p NV12 inputs and frame count as the A/B/C test, no Chromium or muxing. Three-run medians, all with a nominal 8 Mbps target. Actual rates differ, so this is a speed screen, not a quality ranking.

| Encoder | Setup | Encode fps | Actual Mbps |
| --- | --- | ---: | ---: |
| VideoToolbox | 1 session, path C | 195 | 6.89 |
| x264 `veryfast` | 4 encoder threads | 228 | 8.00 |
| x264 `veryfast` | 8 encoder threads | 258 | 8.00 |
| x264 `ultrafast` | 8 encoder threads | 707 | 8.05 |
| OpenH264 2.3.1 | 8 threads, Baseline, medium complexity | 480 | 4.04 |

OpenH264 includes the CPU cost of splitting NV12's interleaved UV plane into I420. Its lower actual bitrate makes the speed result insufficient to choose it over x264. OpenH264 was not tested end to end with CEF.

### End-to-end x264 trial

The same 60-second 1080p animation ran on four CEF workers. Each x264 segment used two encoder threads (plus lookahead when applicable) and `AVAssetWriter` passthrough. Metal wrote into shared NV12 surfaces, and x264 read the existing planes on the CPU. No separate full-frame copy was added before x264; x264's own pixel access and internal copies still cost time and memory bandwidth.

| Encoder | Three wall times (s) | Median (s) | Export fps | Actual Mbps | SSIM vs. lossless NV12 reference |
| --- | --- | ---: | ---: | ---: | ---: |
| VideoToolbox | 16.54, 11.07, 10.85 | 11.07 | 162.6 | 5.70 | 0.998123 |
| x264 `veryfast` | 10.87, 10.82, 10.50 | 10.82 | 166.4 | 5.73 | 0.998474 |
| x264 `ultrafast` | 9.54, 9.60, 9.69 | **9.60** | **187.5** | 5.92 | 0.997679 |

All outputs had 1,800 exact PTS. SSIM compares all decoded frames of one representative run per mode with the x264 QP 0 reference, lossless relative to the Metal NV12 output. The x264 experiment's `CVPixelBuffer` lock, plane mapping, and unlock cost about **0.01 ms/frame**; this does not include x264's reads or encoding. Average time from Metal completion to submission was **2.24 ms/frame** for VideoToolbox and **0.07 ms/frame** for `ultrafast` in this trial. That interval includes scheduling, not just time spent with an unready writer.

`veryfast` used about twice the CPU time for a 2% wall-time improvement in this batch. `ultrafast` reduced wall time by **13%** (about **1.15×** the throughput), with about **30%** more CPU time, **4%** higher actual bitrate, and slightly lower SSIM. Compared with the earlier HyperFrames auto result, 9.60 s implies **3.39×**, but the runs were separate batches at different bitrates. Neither that number nor the production **2.95×** generalizes to other workloads.

## Capture and Viz

- **Active BeginFrame:** Experiment `d4e0ee0` cut median request-to-matching-paint latency from **14.52 to 11.64 ms**, but four-worker wall time only moved from **11.36 to 11.14 s**. Mean time waiting to submit grew from **3.41 to 5.55 ms/frame**. This path was removed in `fb4fdf7`; it did not justify a second scheduling mode and could stall hooks awaiting `requestAnimationFrame`.
- **Frame identity:** A JS acknowledgment and CEF capture metadata do not identify the pixels in an `IOSurface`. The forced-refresh test selected stale frames without the pixel gate. The current gate reads 16 samples in the existing Metal conversion pass and returns only a four-byte match result. Removing the stamp alone does not remove the full-frame NV12 conversion or the GPU wait for CEF's borrowed surface. IOSurface ID/seed filtering was removed; a matching stamp is still required.
- **Where to profile next:** Single-worker HTML export leaves substantial encoder headroom. With `ultrafast`, writer waiting almost disappears and request-to-paint dominates the current measurements. Neither proves that Viz itself is the bottleneck. Use a trace to separate page update and compositor submission from capture and callback delivery before deciding whether to fork Viz. A stamp-free prototype would need to return the logical ID of the actual captured compositor frame with its exact surface; keep the pixel stamp as ground truth while testing.
- **Next encoder test:** Before replacing VideoToolbox, try `ultrafast` on small text, thin lines, high motion, and concurrent workloads at comparable bitrate. Do not add a hybrid VideoToolbox/x264 path yet. Hybrid H.264 also needs closed GOPs at encoder switches and non-conflicting SPS/PPS in the MP4, as in [Strobe's Turbo encoder](https://github.com/hridaya423/strobe/blob/b5540106b7c2f1846caf1da0aaacc4baa73240ae/crates/vrf-encode/src/turbo.rs). That complexity is not needed for the CPU-only trial. Strobe was not benchmarked head-to-head on this machine and fixture.

## Reproduction and artifacts

From the repo root, run the [README setup](../README.md#benchmarks) and `./benchmark-complex.sh 1080p 60` or `./benchmark-complex.sh 4k`. For the 60-second single-worker comparison, prepare the same fixture and run each command three times with fresh output names:

```sh
project=$(mktemp -d "$PWD/build/bench-input.XXXXXX")
sed 's/data-duration="12"/data-duration="60"/' complex-demo/index.html > "$project/index.html"
cp complex-demo/gsap.min.js "$project/"
/usr/bin/time -p ./export-video.py "$project/index.html" "$project/cef-1.mp4" --frames 1800 --workers 1
HYPERFRAMES_NO_TELEMETRY=1 HYPERFRAMES_NO_UPDATE_CHECK=1 /usr/bin/time -p \
  .deps/hyperframes/node_modules/.bin/hyperframes render "$project" --no-best-effort \
  --fps 30 --gpu --video-bitrate 8M --resolution 1080p --workers 1 --output "$project/hf-1.mp4"
```

Historical local artifacts (under ignored `build/`, not in a fresh clone):

| Experiment | Local logs and outputs |
| --- | --- |
| 60 s baseline and profile | `build/long-run/benchmark-final.log`, `build/complex-bench.lovFmo/` |
| 60 s single-worker follow-up | `build/60s-single.CfV6Hi/` |
| Short 4K comparison | `build/bench-4k/` |
| A/B/C and software encode-only | `build/writer-abc/results.log`, `x264-only.csv`, `openh264-only.csv` in the same directory |
| End-to-end x264 | `build/x264-render/results.log`, `build/x264-render/run.EVPrH2/` |
| Capture experiments | `build/begin-frame-ab.JRnMp1/`, `build/frame-metadata-probe/` |
