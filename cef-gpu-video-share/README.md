# HTML → GPU → Video：macOS 实验

这是一个独立的最小复现：CEF 离屏渲染 HTML，通过 IOSurface 接收画面；Metal 把 BGRA 转换为 NV12，交给 VideoToolbox 硬件编码，AVAssetWriter 封装 MP4。源码不在 CPU 上读取或复制视频像素；Metal 会生成一份编码缓冲，因此并不是所有环节都零拷贝。无需编译 Chromium。

直接播放 `demo-raf.mp4` 可以查看样例。左上角色块根据帧号变化，用来验证帧序。

## 环境与运行

- Apple Silicon Mac、macOS、Xcode、CMake、Ninja；帧校验还需要 FFmpeg。
- 测试机：M4 Pro、macOS 26.3、Xcode 26.0.1；其他配置尚未验证。
- `setup.sh` 从 CEF 官方下载约 101 MiB 的 ARM64 开发包并校验 SHA-1，解压后加上构建产物约需 1 GiB。依赖版本是 CEF 156.0.34 / Chromium 156.0.8078.129。

```sh
./setup.sh
./build.sh
build/CEFGPUVideo.app/Contents/MacOS/CEFGPUVideo "$PWD/demo.html" "$PWD/output.mp4" 150
python3 check.py output.mp4 150
```

`check.py` 解码每帧左上角色块，对照预期帧号检测，允许 H.264 色彩误差。若使用 Homebrew，可用 `brew install cmake ninja ffmpeg` 安装命令行依赖。

## 结果与重要限制

样例为 1920×1080、30 fps、150 帧、5 秒、无音频。使用当前代码连续两次导出，150 帧标记均通过，最大颜色通道误差 3。两次从首次驱动到最后帧送入编码器分别耗时 9.93 / 9.62 秒；第二次外部端到端耗时 10.02 秒，包括进程启动、编码收尾和退出。Metal 导入、转换和同步等待的平均墙钟时间分别为 1.95 / 1.89 毫秒每帧，不能当作纯 GPU 耗时。

原始快速版约 3.10 秒，但第 2 帧被检测为旧帧。当前版本在设置帧之后等待两次 requestAnimationFrame，并通过标题变化通知宿主捕帧；它在此样例两次通过，并不是浏览器合成完成的通用保证。检测只覆盖左上角色块，不证明其他区域、动画或视频内容全部正确。

本项目要求页面显式定义 `renderFrame(time, index)`，没有实现通用 CSS 动画、视频素材、音频、HyperFrames 子合成或 HDR 支持。它是方法验证，不是可直接替换 HyperFrames / Remotion 的渲染器，也没有证明 10 倍加速或更低内存。视频与基准测试的画面、机器和设置不同，不能直接比较。

## 文件

- `src/main.mm`：CEF 生命周期、离屏绘制回调和帧驱动。
- `src/encoder.mm`：IOSurface、Metal 转换、VideoToolbox 编码和 MP4 写入。
- `demo.html`：可控的测试画面。
- `check.py`：逐帧色块验证。
- `CEF-LICENSE.txt`：CEF 许可证。CEF 开发包还含有各依赖的许可证信息。

## HyperFrames 版本

`hyperframes-project/` 是同一视觉设计的 HyperFrames 项目，使用 GSAP 的暂停时间线并注册到 `window.__timelines`；`hyperframes-demo.mp4` 是 HyperFrames 0.8.185 本机导出的视频。项目内的 GSAP 3.15.1 许可证声明见 `assets/gsap.min.js` 文件头。150 帧颜色标记通过 `python3 check.py hyperframes-demo.mp4 150`。

CEF demo 当前仍调用 `renderFrame()`，无法直接驱动此 HyperFrames 的 `__timelines`；两者的渲染接入与同素材性能对比尚未实现。HyperFrames 导出视频是用 HyperFrames CLI 渲染的，不是 CEF demo 渲染的。
