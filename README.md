# HTML to MP4 on Apple Silicon

Requires macOS 15 or later, Xcode, and CMake. Run from a logged-in macOS desktop session; no browser window opens. The first build downloads a pinned CEF arm64 binary (~106 MB) and builds CEF's C++ wrapper. It does not build Chromium.

```sh
./build.sh
build/HTMLVideo.app/Contents/MacOS/HTMLVideo demo.html out.mp4 150
open out.mp4
```

Output is 1920×1080, 30 fps, H.264, no audio. The third argument is the frame count (default 150). The output file must not exist. `./check.sh` uses FFmpeg, ffprobe, and Python 3 to verify frame content and timestamps in both single- and multi-worker exports.

## Parallel and 4K export

```sh
./export-video.py complex-demo/index.html out-4k.mp4 --frames 360 --workers 2 --resolution 4k
./check.sh 4k
```

`--resolution 4k` exports 3840×2160 at 30 fps. CEF renders the same CSS layout at device scale factor 2; the encoder does not upscale a 1080p frame. Images and canvas bitmaps retain their authored resolution. The H.264 bitrate target is 32 Mbps at 4K and 8 Mbps at 1080p, the default.

The wrapper defaults to one worker and accepts up to eight. Each worker runs its own CEF process and encodes a contiguous frame range with VideoToolbox. FFmpeg joins the MP4 segments in order by stream copy, without re-encoding. For multiple workers, install Python 3 and FFmpeg and write to a local filesystem that supports hard links. Use a `renderFrame(seconds, index)` hook that can seek directly to any frame without rendering previous frames. More workers share the same GPU and encoder hardware and are not always faster.

## Frame path

1. CEF renders the page offscreen. The host calls `window.renderFrame(seconds, index)` if defined and awaits its result. Drive animation from `seconds`, not browser wall time. Static pages need no hook.
2. The host draws a frame stamp in the bottom two CSS rows of the 1920×1082 viewport. Metal checks that stamp in `OnAcceleratedPaint` so a late paint cannot be encoded as the next frame. Stamp rows become four physical rows at 4K and are cropped from the output. Viewport-height layouts should account for the two CSS rows.
3. The host opens CEF's borrowed `IOSurface` as a Metal texture. One Metal compute pass reads RGB and writes the Y and UV planes of an IOSurface-backed NV12 pixel buffer from the encoder pool. The GPU must finish reading before the callback returns because CEF can recycle the surface. Only a four-byte stamp result comes back to the CPU, not the image.
4. `AVAssetWriter` requires a hardware VideoToolbox encoder and muxes the result into MP4, with presentation time `index / 30`. The next frame is requested once the current one has been handed to the writer.

This avoids screenshots, PNGs, and CPU pixel readback between Chromium and the host encoder. It is not a claim that Chromium makes no internal copies. The RGB-to-NV12 pass writes a separate surface. CEF runs with a disposable profile and a mock keychain; use local demo pages, not logged-in sessions.

### External BeginFrame

```sh
./export-video.py demo.html out.mp4 --begin-frame external
./check.sh 1080p external
./check.sh 4k external
```

In `external` mode, the host awaits `renderFrame` and draws the stamp via `Runtime.evaluate`, then calls `SendExternalBeginFrame()`. Only a matching stamp advances the export. If no matching paint arrives, the host retries the same frame up to seven times, then fails instead of reusing the previous frame. The hook must not await a `requestAnimationFrame` callback: the host sends the BeginFrame only after the hook finishes. Use `--begin-frame auto` (the default) for hooks that need Chromium's normal frame scheduling.

On an M1 Pro, the 60-second GSAP fixture (`complex-demo/index.html`, `--frames 1800 --workers 4`) took a median of 11.36 s with `auto` and 11.14 s with `external` over three end-to-end runs per mode. Both produced exact frame timestamps. The 2% difference did not justify switching the default.

## Measured on Apple M1 Pro

150 frames rendered and muxed in 3.43 s after page load (43.7 export fps), or 3.95 s including process startup and shutdown. Import and conversion averaged 2.02 ms per paint, including the GPU wait. This is a single-scene measurement, not a comparison with Remotion or a speed guarantee for arbitrary HTML.

The remaining performance target is the browser paint round trip. This demo runs one browser and one logical frame at a time. It does not automatically seek arbitrary CSS animations, `<video>` elements, or framework timelines; implement those in `renderFrame` if needed.

## Complex HyperFrames comparison

`complex-demo/index.html` is a 12-second HyperFrames composition with three GSAP scenes, SVG motion, translucent panels, and 720 Canvas particles. Both exporters seek the same timeline. It has no source video or audio. The project includes the GSAP 3.14.2 file locally so rendering does not fetch animation code from a CDN.

```sh
npm install --prefix .deps/hyperframes --save-exact hyperframes@0.10.25
HYPERFRAMES_NO_TELEMETRY=1 .deps/hyperframes/node_modules/.bin/hyperframes lint complex-demo
./benchmark-complex.sh
./benchmark-complex.sh 4k
./benchmark-complex.sh 1080p 60
```

The 12-second 4K preset compares one-, two-, and four-worker CEF against HyperFrames auto. The 60-second preset repeats the full animation five times and compares four-worker CEF against HyperFrames auto, reducing the share of time spent starting and stopping browsers. The benchmark runs each mode three times in rotated order. Wall-clock time includes CLI/browser startup and muxing, not dependency installation. Each output must have the selected resolution, H.264 at 30 fps, and the expected frame count (360 or 1,800). Start with a cached HyperFrames browser (`hyperframes browser ensure`) to exclude download time.

Set `HTMLVIDEO_PROFILE=1` for optional CEF timings. The `profile` lines on stderr contain frame index, request-to-matching-paint time, page JS time, request-to-JS-ack time, JS-ack-to-matching-paint time, Metal conversion time, writer queue/backpressure time, and writer append time, all in milliseconds. `-1` means the JS acknowledgment was not observed in time for that measurement. The acknowledgment marks JS completion as observed by the host; it does not identify which Chromium compositor stage is waiting.

For compositor diagnostics, set `HTMLVIDEO_TRACE=/absolute/path/trace.json` and run an export that lasts at least four seconds. Chromium records the first four seconds of startup and frame work. Inspect `EvaluateScript`, `ProxyMain::BeginMainFrame`, and `CopyOutputRequest` in Perfetto.

Keep Chromium's default frame pacing. In this CEF build, `--disable-frame-rate-limit` made the complex composition wait about 68 ms from script completion to `BeginMainFrame`; removing the flag reduced that to 2.7 ms in the trace. The Viz capture duration stayed near 10 ms. On Apple M1 Pro, the median end-to-end CEF export dropped from 32.99 s to 7.40 s (three runs of 360 frames). The optimized output scored 0.999999 SSIM against the original CEF export.
