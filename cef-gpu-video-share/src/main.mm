#import <Cocoa/Cocoa.h>
#include "include/cef_app.h"
#include "include/cef_client.h"
#include "include/cef_application_mac.h"
#include "include/wrapper/cef_helpers.h"
#include "include/wrapper/cef_library_loader.h"
#include "encoder.h"
#include <chrono>
#include <cstdio>
#include <memory>
#include <string>

static std::string g_url,g_output; static int g_frames=150; static constexpr int W=1920,H=1080,FPS=30;
@interface RenderApplication : NSApplication<CefAppProtocol> { BOOL handling_; }
@end
@implementation RenderApplication
-(BOOL)isHandlingSendEvent{return handling_;}
-(void)setHandlingSendEvent:(BOOL)value{handling_=value;}
-(void)sendEvent:(NSEvent*)event{CefScopedSendingEvent scoped;[super sendEvent:event];}
@end

class Handler : public CefClient,public CefLifeSpanHandler,public CefLoadHandler,public CefRenderHandler,public CefDisplayHandler {
 public:
 Handler():encoder_(new Encoder(g_output.c_str(),W,H,FPS)){}
 CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override{return this;}
 CefRefPtr<CefLoadHandler> GetLoadHandler() override{return this;}
 CefRefPtr<CefRenderHandler> GetRenderHandler() override{return this;}
 CefRefPtr<CefDisplayHandler> GetDisplayHandler() override{return this;}
 void GetViewRect(CefRefPtr<CefBrowser>,CefRect& r) override {r=CefRect(0,0,W,H);}
 bool GetScreenInfo(CefRefPtr<CefBrowser>,CefScreenInfo& info) override {info.device_scale_factor=1.0;info.rect=CefRect(0,0,W,H);info.available_rect=info.rect;return true;}
 void OnLoadEnd(CefRefPtr<CefBrowser> browser,CefRefPtr<CefFrame> frame,int status) override {if(frame->IsMain()){if(!encoder_->ok()){fprintf(stderr,"encoder init failed\n");browser->GetHost()->CloseBrowser(true);return;}start_=std::chrono::steady_clock::now();advance(browser);}}
 void OnTitleChange(CefRefPtr<CefBrowser> browser,const CefString& title) override {if(title.ToString()=="capture-"+std::to_string(index_)&&!waiting_){waiting_=true;browser->GetHost()->Invalidate(PET_VIEW);}}
 void OnAcceleratedPaint(CefRefPtr<CefBrowser> browser,PaintElementType type,const RectList&,const CefAcceleratedPaintInfo& info) override {
  if(type!=PET_VIEW||!waiting_)return;waiting_=false;auto surface=(IOSurfaceRef)info.shared_texture_io_surface;
  if(!encoder_->append(surface,index_)){fprintf(stderr,"encoding failed at %d\n",index_);failed_=true;browser->GetHost()->CloseBrowser(true);return;}
  index_++; if(index_==g_frames){double seconds=std::chrono::duration<double>(std::chrono::steady_clock::now()-start_).count();bool ok=encoder_->finish();fprintf(stderr,"rendered %d frames in %.3f seconds, %.2f fps, finish=%d\n",index_,seconds,index_/seconds,ok);if(!ok)failed_=true;browser->GetHost()->CloseBrowser(true);return;}advance(browser);
 }
 void OnPaint(CefRefPtr<CefBrowser> browser,PaintElementType,const RectList&,const void*,int,int) override {fprintf(stderr,"ERROR: software paint fallback\n");failed_=true;browser->GetHost()->CloseBrowser(true);}
 void OnBeforeClose(CefRefPtr<CefBrowser>) override {CefQuitMessageLoop();}
 bool failed()const{return failed_;} int count()const{return index_;}
 private:
 void advance(CefRefPtr<CefBrowser> browser){std::string js="window.renderFrame("+std::to_string((double)index_/FPS)+","+std::to_string(index_)+"); requestAnimationFrame(()=>requestAnimationFrame(()=>{document.title='capture-"+std::to_string(index_)+"';}));";browser->GetMainFrame()->ExecuteJavaScript(js,browser->GetMainFrame()->GetURL(),0);}
 std::unique_ptr<Encoder> encoder_;int index_=0;bool waiting_=false,failed_=false;std::chrono::steady_clock::time_point start_;IMPLEMENT_REFCOUNTING(Handler);
};
class App:public CefApp,public CefBrowserProcessHandler {
 public:CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override{return this;}
 void OnContextInitialized() override {CefWindowInfo wi;wi.SetAsWindowless(nullptr);wi.shared_texture_enabled=true;CefBrowserSettings bs;bs.windowless_frame_rate=60;handler_=new Handler;CefBrowserHost::CreateBrowser(wi,handler_,g_url,bs,nullptr,nullptr);}
 CefRefPtr<Handler> handler_;IMPLEMENT_REFCOUNTING(App);
};
int main(int argc,char**argv){if(argc<3){fprintf(stderr,"usage: %s /path/demo.html /path/output.mp4 [frames]\n",argv[0]);return 2;}g_url=std::string("file://")+argv[1];g_output=argv[2];if(argc>3)g_frames=atoi(argv[3]);if(g_frames<1)return 2;CefScopedLibraryLoader loader;if(!loader.LoadInMain()){fprintf(stderr,"CEF loader failed\n");return 1;}@autoreleasepool{[RenderApplication sharedApplication];CefMainArgs args(argc,argv);CefSettings settings;settings.no_sandbox=true;settings.windowless_rendering_enabled=true;settings.log_severity=LOGSEVERITY_WARNING;CefRefPtr<App> app=new App;if(!CefInitialize(args,settings,app,nullptr))return CefGetExitCode();CefRunMessageLoop();bool failed=!app->handler_||app->handler_->failed()||app->handler_->count()!=g_frames;app=nullptr;CefShutdown();return failed?1:0;}}
