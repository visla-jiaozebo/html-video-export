#import <AVFoundation/AVFoundation.h>
#import <Cocoa/Cocoa.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#import <VideoToolbox/VideoToolbox.h>

#include <charconv>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <string_view>

#include "include/base/cef_bind.h"
#include "include/base/cef_callback.h"
#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_client.h"
#include "include/cef_task.h"
#include "include/wrapper/cef_closure_task.h"
#include "include/wrapper/cef_library_loader.h"

@interface ExportApplication : NSApplication <CefAppProtocol>
@property(nonatomic) BOOL handlingSendEvent;
@end
@implementation ExportApplication
- (BOOL)isHandlingSendEvent { return self.handlingSendEvent; }
- (void)sendEvent:(NSEvent*)event {
  CefScopedSendingEvent scope;
  [super sendEvent:event];
}
@end

namespace {
constexpr int view_width = 1920, view_height = 1080, stamp_height = 2, fps = 30;
using Clock = std::chrono::steady_clock;

class Export : public CefApp,
               public CefBrowserProcessHandler,
               public CefClient,
               public CefLifeSpanHandler,
               public CefLoadHandler,
               public CefDisplayHandler,
               public CefRenderHandler {
 public:
  Export(NSURL* page, NSURL* output, int frames, int first_frame, int scale)
      : page_(page), output_(output), frames_(frames), first_frame_(first_frame),
        scale_(scale), width_(view_width * scale), height_(view_height * scale), frame_(first_frame) {}

  ~Export() override {
    if (pending_) CFRelease(pending_);
    if (cache_) CFRelease(cache_);
    if (temporary_) [[NSFileManager defaultManager] removeItemAtURL:temporary_ error:nil];
  }

  bool Prepare() {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device) return Error("Metal device unavailable");
    NSURL* shader = [[NSBundle mainBundle] URLForResource:@"rgb_to_nv12" withExtension:@"metal"];
    NSError* error = nil;
    NSString* source = shader ? [NSString stringWithContentsOfURL:shader encoding:NSUTF8StringEncoding error:&error] : nil;
    if (!source) return Error("cannot load Metal shader", error);
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
    if (!library) return Error("cannot compile Metal shader", error);
    pipeline_ = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"rgb_to_nv12"] error:&error];
    if (!pipeline_) return Error("cannot create Metal pipeline", error);
    queue_ = [device newCommandQueue];
    if (!queue_ || CVMetalTextureCacheCreate(nullptr, nullptr, device, nullptr, &cache_) != kCVReturnSuccess)
      return Error("cannot initialize Metal queue/cache");

    NSString* name = [NSString stringWithFormat:@".html-video-%@.mp4", [NSUUID UUID].UUIDString];
    temporary_ = [[output_ URLByDeletingLastPathComponent] URLByAppendingPathComponent:name];
    writer_ = [[AVAssetWriter alloc] initWithURL:temporary_ fileType:AVFileTypeMPEG4 error:&error];
    if (!writer_) return Error("cannot create MP4 writer", error);
    NSString* transfer;
    if (@available(macOS 15.0, *)) transfer = AVVideoTransferFunction_IEC_sRGB;
    else return Error("macOS 15 or later required");
    input_ = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:@{
      AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @(width_), AVVideoHeightKey: @(height_),
      AVVideoEncoderSpecificationKey: @{(__bridge NSString*)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: @YES},
      AVVideoCompressionPropertiesKey: @{ AVVideoExpectedSourceFrameRateKey: @(fps),
                                          AVVideoAverageBitRateKey: @(8'000'000 * scale_ * scale_),
                                          AVVideoAllowFrameReorderingKey: @NO },
      AVVideoColorPropertiesKey: @{ AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                    AVVideoTransferFunctionKey: transfer,
                                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2 }
    }];
    adaptor_ = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input_
      sourcePixelBufferAttributes:@{
        (__bridge NSString*)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        (__bridge NSString*)kCVPixelBufferWidthKey: @(width_), (__bridge NSString*)kCVPixelBufferHeightKey: @(height_),
        (__bridge NSString*)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString*)kCVPixelBufferMetalCompatibilityKey: @YES
      }];
    if (![writer_ canAddInput:input_]) return Error("hardware H.264 input unavailable", writer_.error);
    [writer_ addInput:input_];
    if (![writer_ startWriting]) return Error("cannot start hardware H.264 writer", writer_.error);
    [writer_ startSessionAtSourceTime:kCMTimeZero];
    return true;
  }

  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return profile_ ? this : nullptr; }
  CefRefPtr<CefRenderHandler> GetRenderHandler() override { return this; }

  bool OnConsoleMessage(CefRefPtr<CefBrowser> browser, cef_log_severity_t, const CefString& message,
                        const CefString&, int) override {
    int frame;
    double elapsed;
    const auto text = message.ToString();
    if (std::sscanf(text.c_str(), "__export_profile %d %lf", &frame, &elapsed) != 2) return false;
    if (frame == frame_) {
      js_ack_ = Clock::now();
      js_ms_ = elapsed;
      if (refresh_on_ack_ && !closing_ && !pending_) browser->GetHost()->Invalidate(PET_VIEW);
    }
    return true;
  }

  void OnBeforeCommandLineProcessing(const CefString& process, CefRefPtr<CefCommandLine> command) override {
    command->AppendSwitchWithValue("force-color-profile", "srgb");
    // Keep Chromium frame pacing: disabling it delays BeginMainFrame in macOS OSR.
    if (trace_ && process.empty()) {
      command->AppendSwitchWithValue("trace-startup", "cc,viz,gpu,gpu.capture,benchmark,devtools.timeline");
      command->AppendSwitchWithValue("trace-startup-duration", "4");
      command->AppendSwitchWithValue("trace-startup-format", "json");
      command->AppendSwitchWithValue("trace-startup-file", trace_);
    }
    command->AppendSwitch("use-mock-keychain");
  }

  void OnContextInitialized() override {
    CefWindowInfo window;
    window.SetAsWindowless(nullptr);
    window.shared_texture_enabled = true;
    CefBrowserSettings settings;
    settings.windowless_frame_rate = 1000;  // Viz capture ceiling, not the MP4 frame rate.
    settings.background_color = CefColorSetARGB(255, 0, 0, 0);
    if (!CefBrowserHost::CreateBrowser(window, this, page_.absoluteString.UTF8String, settings, nullptr, nullptr))
      Fail("cannot create Chromium browser");
  }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    browser_ = browser;
    deadline_ = Clock::now() + std::chrono::seconds(20);
    timer_ = [NSTimer scheduledTimerWithTimeInterval:0.005 repeats:YES block:^(NSTimer*) { Tick(); }];
  }

  void OnBeforeClose(CefRefPtr<CefBrowser>) override {
    [timer_ invalidate];
    browser_ = nullptr;
    CefPostTask(TID_UI, base::BindOnce(&CefQuitMessageLoop));
  }

  void OnLoadEnd(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, int) override {
    if (!frame->IsMain() || loaded_ || closing_) return;
    loaded_ = true;
    start_ = Clock::now();
    RequestFrame();
  }

  void OnLoadError(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame,
                   ErrorCode, const CefString& text, const CefString&) override {
    if (frame->IsMain()) Fail(text.ToString().c_str());
  }

  void GetViewRect(CefRefPtr<CefBrowser>, CefRect& rect) override { rect = CefRect(0, 0, view_width, view_height + stamp_height); }
  bool GetScreenInfo(CefRefPtr<CefBrowser>, CefScreenInfo& info) override {
    info.device_scale_factor = scale_;
    info.rect = info.available_rect = CefRect(0, 0, view_width, view_height + stamp_height);
    return true;
  }

  void OnPaint(CefRefPtr<CefBrowser>, PaintElementType type, const RectList&, const void*, int, int) override {
    if (type == PET_VIEW) Fail("CEF fell back to CPU paint; accelerated paint required");
  }

  void OnAcceleratedPaint(CefRefPtr<CefBrowser>, PaintElementType type, const RectList&,
                          const CefAcceleratedPaintInfo& info) override {
    if (type != PET_VIEW || !loaded_ || pending_ || finishing_ || closing_) return;
    auto surface = static_cast<IOSurfaceRef>(info.shared_texture_io_surface);
    if (!surface || IOSurfaceGetWidth(surface) != width_ || IOSurfaceGetHeight(surface) != height_ + stamp_height * scale_)
      return;
    const auto id = IOSurfaceGetID(surface);
    const auto seed = IOSurfaceGetSeed(surface);
    if (seed_skip_ && !rechecking_seed_ && id != 0 && id == last_surface_id_ && seed == last_seed_) {
      ++seed_skips_;
      if (seed_retry_at_ == Clock::time_point{}) seed_retry_at_ = Clock::now() + std::chrono::milliseconds(100);
      return;
    }
    MTLPixelFormat format;
    if (info.format == CEF_COLOR_TYPE_BGRA_8888) format = MTLPixelFormatBGRA8Unorm;
    else if (info.format == CEF_COLOR_TYPE_RGBA_8888) format = MTLPixelFormatRGBA8Unorm;
    else return Fail("unexpected CEF IOSurface pixel format");
    auto begin = Clock::now();
    CVPixelBufferPoolRef pool = adaptor_.pixelBufferPool;
    CVPixelBufferRef buffer = nullptr;
    if (!pool || CVPixelBufferPoolCreatePixelBuffer(nullptr, pool, &buffer) != kCVReturnSuccess)
      return Fail("cannot allocate NV12 encoder input");
    int match = Convert(surface, format, buffer);
    gpu_seconds_ += std::chrono::duration<double>(Clock::now() - begin).count();
    ++paints_;
    if (match == 1) {
      last_surface_id_ = id;
      last_seed_ = seed;
      seed_retry_at_ = {};
      if (profile_) {
        paint_ = begin;
        converted_ = Clock::now();
      }
      pending_ = buffer;
      CefPostTask(TID_UI, base::BindOnce(&Export::Tick, CefRefPtr<Export>(this)));
      return;
    }
    CFRelease(buffer);
    if (match < 0) Fail("Metal IOSurface conversion failed");
  }

  int result = 1;

 private:
  int Convert(IOSurfaceRef surface, MTLPixelFormat format, CVPixelBufferRef buffer) {
    MTLTextureDescriptor* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
      width:width_ height:height_ + stamp_height * scale_ mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> rgb = [queue_.device newTextureWithDescriptor:desc iosurface:surface plane:0];
    id<MTLBuffer> seen = marker_;
    if (!seen) seen = marker_ = [queue_.device newBufferWithLength:sizeof(uint32_t) options:MTLResourceStorageModeShared];
    if (!rgb || !seen) return -1;

    NSDictionary* attrs = @{ (__bridge NSString*)kCVMetalTextureUsage: @(MTLTextureUsageShaderWrite) };
    CVMetalTextureRef y = nullptr, uv = nullptr;
    auto plane = [&](size_t index, MTLPixelFormat pixelFormat, CVMetalTextureRef* texture) {
      return CVMetalTextureCacheCreateTextureFromImage(nullptr, cache_, buffer, (__bridge CFDictionaryRef)attrs,
        pixelFormat, CVPixelBufferGetWidthOfPlane(buffer, index), CVPixelBufferGetHeightOfPlane(buffer, index), index,
        texture) == kCVReturnSuccess;
    };
    int match = -1;
    if (plane(0, MTLPixelFormatR8Unorm, &y) && plane(1, MTLPixelFormatRG8Unorm, &uv)) {
      id<MTLCommandBuffer> command = [queue_ commandBuffer];
      id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
      uint32_t expected = frame_ + 1;
      [encoder setComputePipelineState:pipeline_];
      [encoder setTexture:rgb atIndex:0];
      [encoder setTexture:CVMetalTextureGetTexture(y) atIndex:1];
      [encoder setTexture:CVMetalTextureGetTexture(uv) atIndex:2];
      [encoder setBytes:&expected length:sizeof(expected) atIndex:0];
      [encoder setBuffer:seen offset:0 atIndex:1];
      [encoder dispatchThreads:MTLSizeMake(width_ / 2, height_ / 2, 1) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
      [encoder endEncoding];
      [command commit];
      // CEF can reuse the source surface as soon as this callback returns.
      [command waitUntilCompleted];
      if (command.status == MTLCommandBufferStatusCompleted) match = *static_cast<uint32_t*>(seen.contents);
    }
    if (y) CFRelease(y);
    if (uv) CFRelease(uv);
    return match;
  }

  void RequestFrame() {
    // Stamp the two CSS rows cropped from the MP4 to reject stale compositor output.
    rechecking_seed_ = false;
    seed_retry_at_ = {};
    deadline_ = Clock::now() + std::chrono::seconds(20);
    std::string js = "(async (n) => {";
    if (profile_) {
      requested_ = Clock::now();
      js_ack_ = {};
      js_ms_ = -1;
      js += "const started = performance.now();";
    }
    js += "let stripe = document.getElementById('__export_stamp');"
      "if (!stripe) {"
        "await document.fonts.ready;"
        "stripe = document.createElement('canvas'); stripe.id = '__export_stamp';"
        "stripe.width = 64; stripe.height = 2;"
        "stripe.style.cssText = 'position:fixed;bottom:0;left:0;width:64px;height:2px;z-index:2147483647';"
        "document.documentElement.append(stripe);"
      "}"
      "if (window.renderFrame) await window.renderFrame(n / " + std::to_string(fps) + ", n);"
      "const ctx = stripe.getContext('2d');"
      "for (let i = 0; i < 16; i++) { ctx.fillStyle = ((n + 1) >> i) & 1 ? '#fff' : '#000';"
        "ctx.fillRect(i * 4, 0, 4, 2); }";
    if (profile_) js += "console.info('__export_profile ' + n + ' ' + (performance.now() - started));";
    js += "})(" + std::to_string(frame_) + ");";
    browser_->GetMainFrame()->ExecuteJavaScript(js, page_.absoluteString.UTF8String, 0);
  }

  void Tick() {
    if (closing_) return;
    if (Clock::now() > deadline_) {
      std::fprintf(stderr, "timeout at frame %d (%d accelerated paints)\n", frame_, paints_);
      return Fail("no matching compositor frame, encoder backpressure, or writer timeout");
    }
    if (writer_.status == AVAssetWriterStatusFailed) return Fail("writer failed", writer_.error);
    if (!pending_ && seed_retry_at_ != Clock::time_point{} && Clock::now() >= seed_retry_at_) {
      // A producer may not update the seed; retry with the stamp as the only gate.
      seed_retry_at_ = {};
      rechecking_seed_ = true;
      browser_->GetHost()->Invalidate(PET_VIEW);
    }
    if (finishing_ || !pending_ || !input_.readyForMoreMediaData) return;
    auto appending = Clock::now();
    bool appended = [adaptor_ appendPixelBuffer:pending_ withPresentationTime:CMTimeMake(frame_ - first_frame_, fps)];
    if (profile_) {
      const auto ms = [](Clock::duration d) { return std::chrono::duration<double, std::milli>(d).count(); };
      const bool ack = js_ack_ != Clock::time_point{} && js_ack_ <= paint_;
      std::fprintf(stderr, "profile,%d,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f\n", frame_,
        ms(paint_ - requested_), js_ms_, ack ? ms(js_ack_ - requested_) : -1,
        ack ? ms(paint_ - js_ack_) : -1, ms(converted_ - paint_), ms(appending - converted_),
        ms(Clock::now() - appending));
    }
    CFRelease(pending_);
    pending_ = nullptr;
    if (!appended) return Fail("cannot append NV12 frame", writer_.error);
    if (++frame_ < first_frame_ + frames_) {
      RequestFrame();
      return;
    }
    finishing_ = true;
    deadline_ = Clock::now() + std::chrono::seconds(20);
    [writer_ endSessionAtSourceTime:CMTimeMake(frames_, fps)];
    [input_ markAsFinished];
    CefRefPtr<Export> self(this);
    [writer_ finishWritingWithCompletionHandler:^{ CefPostTask(TID_UI, base::BindOnce(&Export::Finish, self)); }];
  }

  void Finish() {
    if (closing_) return;
    if (writer_.status != AVAssetWriterStatusCompleted) return Fail("cannot finish MP4", writer_.error);
    NSError* error = nil;
    if (![[NSFileManager defaultManager] moveItemAtURL:temporary_ toURL:output_ error:&error])
      return Fail("cannot publish MP4", error);
    temporary_ = nil;
    double seconds = std::chrono::duration<double>(Clock::now() - start_).count();
    std::printf("%d frames, %.2f s, %.1f fps; %d IOSurface conversions (%.2f ms mean incl. GPU wait); %d seed skips\n",
                frames_, seconds, frames_ / seconds, paints_, 1000 * gpu_seconds_ / paints_, seed_skips_);
    if (std::getenv("HTMLVIDEO_WORKER_STATS")) std::printf("capture_stats,%d,%d\n", paints_, seed_skips_);
    std::printf("%s\n", output_.path.fileSystemRepresentation);
    std::fflush(stdout);
    result = 0;
    Close();
  }

  static bool Error(const char* message, NSError* error = nil) {
    std::fprintf(stderr, "%s%s%s\n", message, error ? ": " : "", error ? error.localizedDescription.UTF8String : "");
    return false;
  }
  void Fail(const char* message, NSError* error = nil) {
    if (closing_) return;
    Error(message, error);
    if (writer_.status == AVAssetWriterStatusWriting && !finishing_) [writer_ cancelWriting];
    Close();
  }
  void Close() {
    closing_ = true;
    [timer_ invalidate];
    if (browser_) browser_->GetHost()->CloseBrowser(true);
    else CefQuitMessageLoop();
  }

  NSURL *page_, *output_, *temporary_;
  const int frames_, first_frame_, scale_, width_, height_;
  int frame_, paints_ = 0, seed_skips_ = 0;
  bool loaded_ = false, finishing_ = false, closing_ = false, rechecking_seed_ = false;
  IOSurfaceID last_surface_id_ = 0;
  uint32_t last_seed_ = 0;
  Clock::time_point seed_retry_at_{};
  double gpu_seconds_ = 0;
  const char* trace_ = std::getenv("HTMLVIDEO_TRACE");
  const bool seed_skip_ = !std::getenv("HTMLVIDEO_DISABLE_SEED_SKIP");
  const bool refresh_on_ack_ = std::getenv("HTMLVIDEO_REFRESH_ON_JS_ACK") != nullptr;
  const bool profile_ = trace_ || refresh_on_ack_ || std::getenv("HTMLVIDEO_PROFILE");
  double js_ms_ = -1;
  Clock::time_point start_, deadline_, requested_, js_ack_, paint_, converted_;
  CefRefPtr<CefBrowser> browser_;
  NSTimer* timer_;
  AVAssetWriter* writer_;
  AVAssetWriterInput* input_;
  AVAssetWriterInputPixelBufferAdaptor* adaptor_;
  id<MTLCommandQueue> queue_;
  id<MTLComputePipelineState> pipeline_;
  id<MTLBuffer> marker_;
  CVMetalTextureCacheRef cache_ = nullptr;
  CVPixelBufferRef pending_ = nullptr;

  IMPLEMENT_REFCOUNTING(Export);
};
}  // namespace

int main(int argc, char** argv) {
  auto parse = [](std::string_view number) {
    int value;
    auto [end, error] = std::from_chars(number.begin(), number.end(), value);
    return error == std::errc{} && end == number.end() ? value : -1;
  };
  int frames = argc >= 4 ? parse(argv[3]) : 150;
  int first_frame = argc >= 5 ? parse(argv[4]) : 0;
  std::string_view resolution = argc >= 6 ? argv[5] : "1080p";
  if (argc < 3 || argc > 6 || frames < 1 || frames > 60000 || first_frame < 0 || first_frame > 60000 - frames ||
      (resolution != "1080p" && resolution != "4k")) {
    std::fprintf(stderr, "Usage: HTMLVideo input.html output.mp4 [frames [first-frame [1080p|4k]]]\n");
    return 2;
  }
  CefScopedLibraryLoader loader;
  if (!loader.LoadInMain()) return 1;
  @autoreleasepool {
    NSURL* page = [NSURL fileURLWithPath:@(argv[1])];
    NSURL* output = [NSURL fileURLWithPath:@(argv[2])];
    auto files = [NSFileManager defaultManager];
    BOOL isDirectory = NO;
    if (![files fileExistsAtPath:page.path isDirectory:&isDirectory] || isDirectory ||
        [files fileExistsAtPath:output.path] || [output.pathExtension.lowercaseString isEqualToString:@"mp4"] == NO) {
      std::fprintf(stderr, "Input must exist; output must be a new .mp4 file.\n");
      return 2;
    }
    [ExportApplication sharedApplication];
    CefRefPtr<Export> app(new Export(page, output, frames, first_frame, resolution == "4k" ? 2 : 1));
    if (!app->Prepare()) return 1;
    CefSettings settings;
    settings.windowless_rendering_enabled = true;
    settings.command_line_args_disabled = true;
    settings.log_severity = LOGSEVERITY_WARNING;
    NSURL* cache = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
        URLByAppendingPathComponent:[@"html-video-" stringByAppendingString:[NSUUID UUID].UUIDString] isDirectory:YES];
    CefString(&settings.root_cache_path) = cache.path.UTF8String;
    bool initialized = CefInitialize(CefMainArgs(argc, argv), settings, app, nullptr);
    if (initialized) {
      CefRunMessageLoop();
      CefShutdown();
    }
    [files removeItemAtURL:cache error:nil];
    return initialized ? app->result : 1;
  }
}
