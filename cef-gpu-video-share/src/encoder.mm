#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#import <VideoToolbox/VideoToolbox.h>
#include "encoder.h"
#include <chrono>
#include <cstdio>

struct Encoder::Impl {
 int width=0,height=0,fps=30; AVAssetWriter* writer=nil; AVAssetWriterInput* input=nil; AVAssetWriterInputPixelBufferAdaptor* adaptor=nil;
 id<MTLDevice> device=nil; id<MTLCommandQueue> queue=nil; id<MTLComputePipelineState> pipeline=nil; CVMetalTextureCacheRef cache=nullptr; bool valid=false; double gpu_ms=0; int frames=0;
};
Encoder::Encoder(const char* output,int w,int h,int fps):p_(new Impl) {
 auto* p=p_;p->width=w;p->height=h;p->fps=fps; p->device=MTLCreateSystemDefaultDevice(); if(!p->device)return; p->queue=[p->device newCommandQueue];
 NSString* source=@"#include <metal_stdlib>\nusing namespace metal;\nkernel void convert(texture2d<float,access::read> s [[texture(0)]],texture2d<float,access::write> y [[texture(1)]],texture2d<float,access::write> uv [[texture(2)]],uint2 p [[thread_position_in_grid]]){if(p.x>=s.get_width()||p.y>=s.get_height())return;float3 c=s.read(p).rgb;float l=dot(c,float3(0.2126,0.7152,0.0722));y.write(float4((16.+219.*l)/255.,0,0,1),p);if(!(p.x%2)&&!(p.y%2)){float3 a=(c+s.read(p+uint2(1,0)).rgb+s.read(p+uint2(0,1)).rgb+s.read(p+uint2(1,1)).rgb)*.25;float u=dot(a,float3(-.114572,-.385428,.5));float v=dot(a,float3(.5,-.454153,-.045847));uv.write(float4((128.+224.*u)/255.,(128.+224.*v)/255.,0,1),p/2);}}";
 NSError* error=nil; id<MTLLibrary> lib=[p->device newLibraryWithSource:source options:nil error:&error]; if(!lib){fprintf(stderr,"Metal library: %s\n",error.localizedDescription.UTF8String);return;} p->pipeline=[p->device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"convert"] error:&error]; if(!p->pipeline)return;
 if(CVMetalTextureCacheCreate(kCFAllocatorDefault,nullptr,p->device,nullptr,&p->cache)!=kCVReturnSuccess)return;
 NSURL* url=[NSURL fileURLWithPath:[NSString stringWithUTF8String:output]]; [[NSFileManager defaultManager] removeItemAtURL:url error:nil]; p->writer=[[AVAssetWriter alloc] initWithURL:url fileType:AVFileTypeMPEG4 error:&error]; if(!p->writer){fprintf(stderr,"writer: %s\n",error.localizedDescription.UTF8String);return;}
 NSDictionary* settings=@{AVVideoCodecKey:AVVideoCodecTypeH264,AVVideoWidthKey:@(w),AVVideoHeightKey:@(h),AVVideoEncoderSpecificationKey:@{(__bridge NSString*)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder:@YES},AVVideoCompressionPropertiesKey:@{AVVideoAverageBitRateKey:@8000000,AVVideoExpectedSourceFrameRateKey:@(fps)},AVVideoColorPropertiesKey:@{AVVideoColorPrimariesKey:AVVideoColorPrimaries_ITU_R_709_2,AVVideoTransferFunctionKey:AVVideoTransferFunction_ITU_R_709_2,AVVideoYCbCrMatrixKey:AVVideoYCbCrMatrix_ITU_R_709_2}};
 p->input=[AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:settings];p->input.expectsMediaDataInRealTime=NO;
 NSDictionary* attrs=@{(id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),(id)kCVPixelBufferWidthKey:@(w),(id)kCVPixelBufferHeightKey:@(h),(id)kCVPixelBufferIOSurfacePropertiesKey:@{},(id)kCVPixelBufferMetalCompatibilityKey:@YES};
 p->adaptor=[AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:p->input sourcePixelBufferAttributes:attrs]; if(![p->writer canAddInput:p->input])return;[p->writer addInput:p->input];if(![p->writer startWriting]){fprintf(stderr,"start: %s\n",p->writer.error.localizedDescription.UTF8String);return;}[p->writer startSessionAtSourceTime:kCMTimeZero]; p->valid=true;
}
bool Encoder::ok()const{return p_->valid;}
bool Encoder::append(IOSurfaceRef surface,int index){@autoreleasepool {
 auto* p=p_;if(!p->valid||!surface)return false;auto started=std::chrono::steady_clock::now();
 if(IOSurfaceGetWidth(surface)!=(size_t)p->width||IOSurfaceGetHeight(surface)!=(size_t)p->height){fprintf(stderr,"surface size mismatch %zu x %zu\n",IOSurfaceGetWidth(surface),IOSurfaceGetHeight(surface));return false;}
 MTLTextureDescriptor* desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:p->width height:p->height mipmapped:NO];desc.usage=MTLTextureUsageShaderRead;id<MTLTexture> src=[p->device newTextureWithDescriptor:desc iosurface:surface plane:0];if(!src){fprintf(stderr,"source texture failed\n");return false;}
 CVPixelBufferRef pixel=nullptr; CVReturn rv=CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault,p->adaptor.pixelBufferPool,&pixel);if(rv!=kCVReturnSuccess||!pixel){fprintf(stderr,"pixel pool failed %d\n",rv);return false;}
 CVMetalTextureRef yt=nullptr,ut=nullptr;rv=CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,p->cache,pixel,nullptr,MTLPixelFormatR8Unorm,p->width,p->height,0,&yt);if(rv==kCVReturnSuccess)rv=CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,p->cache,pixel,nullptr,MTLPixelFormatRG8Unorm,p->width/2,p->height/2,1,&ut);if(rv!=kCVReturnSuccess||!yt||!ut){fprintf(stderr,"metal texture error %d\n",rv);if(yt)CFRelease(yt);if(ut)CFRelease(ut);CVPixelBufferRelease(pixel);return false;}
 id<MTLCommandBuffer> cmd=[p->queue commandBuffer];id<MTLComputeCommandEncoder> e=[cmd computeCommandEncoder];[e setComputePipelineState:p->pipeline];[e setTexture:src atIndex:0];[e setTexture:CVMetalTextureGetTexture(yt) atIndex:1];[e setTexture:CVMetalTextureGetTexture(ut) atIndex:2];[e dispatchThreads:MTLSizeMake(p->width,p->height,1) threadsPerThreadgroup:MTLSizeMake(16,16,1)];[e endEncoding];[cmd commit];[cmd waitUntilCompleted];
 if(cmd.status!=MTLCommandBufferStatusCompleted){fprintf(stderr,"GPU error: %s\n",cmd.error.localizedDescription.UTF8String);CFRelease(yt);CFRelease(ut);CVPixelBufferRelease(pixel);return false;}
 p->gpu_ms+=std::chrono::duration<double,std::milli>(std::chrono::steady_clock::now()-started).count();
 while(!p->input.readyForMoreMediaData && p->writer.status==AVAssetWriterStatusWriting) [NSThread sleepForTimeInterval:0.001];bool result=[p->adaptor appendPixelBuffer:pixel withPresentationTime:CMTimeMake(index,p->fps)];if(!result)fprintf(stderr,"append: %s\n",p->writer.error.localizedDescription.UTF8String);
 CFRelease(yt);CFRelease(ut);CVPixelBufferRelease(pixel);p->frames++;return result;
}}
bool Encoder::finish(){auto* p=p_;[p->input markAsFinished];dispatch_semaphore_t sem=dispatch_semaphore_create(0);[p->writer finishWritingWithCompletionHandler:^{dispatch_semaphore_signal(sem);}];dispatch_semaphore_wait(sem,DISPATCH_TIME_FOREVER);fprintf(stderr,"metal conversion avg %.3f ms (%d frames)\n",p->frames?p->gpu_ms/p->frames:0,p->frames);return p->writer.status==AVAssetWriterStatusCompleted;}
Encoder::~Encoder(){if(p_->cache)CFRelease(p_->cache);delete p_;}
