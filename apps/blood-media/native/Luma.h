// Direct video-range Y and UV operations on IOSurface planes. The integer
// expressions match media.filter's scalar definitions, including edge clamp,
// signed division, flip direction and Q4.12 rounding. No RGB intermediary.
#import <Metal/Metal.h>
#import <CoreVideo/CoreVideo.h>

#define BM_SOURCE(...) @#__VA_ARGS__
static NSString *const lumaSource = @"#include <metal_stdlib>\n" BM_SOURCE(
    using namespace metal;

    int luma(texture2d<float, access::read> y, int2 p) {
        uint2 at = uint2(clamp(p, int2(0), int2(y.get_width()-1, y.get_height()-1)));
        return int(round(y.read(at).r * 255.0f));
    }

    kernel void live_luma(texture2d<float, access::read> y [[texture(0)]],
                          texture2d<float, access::read> uv [[texture(1)]],
                          texture2d<float, access::write> dstY [[texture(2)]],
                          texture2d<float, access::write> dstUV [[texture(3)]],
                          constant int *config [[buffer(0)]],
                          constant short *taps [[buffer(1)]],
                          uint2 xy [[thread_position_in_grid]]) {
        uint width = y.get_width(), height = y.get_height();
        if (xy.x >= width || xy.y >= height) return;
        int2 p = int2(xy);
        int v = luma(y, p);
        if (config[0]) {
            int sum = 0;
            for (int j = 0; j < 9; ++j) {
                for (int i = 0; i < 15; ++i) {
                    int tap = taps[15 * j + i];
                    if (tap) sum += tap * luma(y, p + int2(i-7, j-4));
                }
            }
            v = clamp((sum + 2048) / 4096, 0, 255);
        } else {
            int edge = 4*v - luma(y,p+int2(-1,0)) - luma(y,p+int2(1,0))
                           - luma(y,p+int2(0,-1)) - luma(y,p+int2(0,1));
            if (config[2] > 0 && abs(edge) >= config[2]) v = (v > 125) ? 16 : 235;
            else v = clamp(v + (edge * config[1] + 2048) / 4096, 16, 235);
        }
        uint2 d = config[3] ? uint2(width - 1 - xy.x, xy.y) : xy;
        dstY.write(float4(float(v)/255.0f), d);
        if (xy.x < width / 2 && xy.y < height / 2) {
            uint2 dc = config[3] ? uint2(width / 2 - 1 - xy.x, xy.y) : xy;
            dstUV.write(uv.read(xy), dc);
        }
    }
);
#undef BM_SOURCE

@interface BMLuma : NSObject
- (instancetype)initWithKernel:(BOOL)kernel settings:(uint32_t)value;
- (BOOL)setTaps:(const int16_t *)coefficients count:(size_t)n;
- (BOOL)apply:(CVPixelBufferRef)src to:(CVPixelBufferRef)dst;
@end

@implementation BMLuma {
    id<MTLCommandQueue> _queue;
    id<MTLComputePipelineState> _pipeline;
    int _config[4];
    int16_t _taps[135];
    BOOL _ready;
}
- (instancetype)initWithKernel:(BOOL)kernel settings:(uint32_t)value {
    self = [super init];
    if (!self) return nil;
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device || (value & 0x3fff) > 5120 || value >> 23) return nil;
    id<MTLLibrary> library = [device newLibraryWithSource:lumaSource options:nil error:NULL];
    id<MTLFunction> function = [library newFunctionWithName:@"live_luma"];
    if (!function) return nil;
    _queue = [device newCommandQueue];
    _pipeline = [device newComputePipelineStateWithFunction:function error:NULL];
    if (!_queue || !_pipeline) return nil;
    _config[0] = kernel;
    _config[1] = (int)(value & 0x3fff) - 1024;
    _config[2] = (value >> 14) & 255;
    _config[3] = (value >> 22) & 1;
    _ready = !kernel;
    return self;
}

- (BOOL)setTaps:(const int16_t *)coefficients count:(size_t)n {
    if (!_config[0] || !coefficients || n != 135) return NO;
    memcpy(_taps, coefficients, sizeof _taps);
    _ready = YES;
    return YES;
}

- (BOOL)apply:(CVPixelBufferRef)src to:(CVPixelBufferRef)dst {
    if (!_ready) return NO;
    id<MTLCommandBuffer> command = [_queue commandBuffer];
    if (!command) return NO;
    id<MTLTexture> textures[4];
    for (int index = 0; index < 4; ++index) {
        CVPixelBufferRef pb = index < 2 ? src : dst;
        IOSurfaceRef surface = CVPixelBufferGetIOSurface(pb);
        NSUInteger p = index & 1;
        if (!surface || CVPixelBufferGetPlaneCount(pb) != 2) return NO;
        MTLTextureDescriptor *desc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:p ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm
            width:CVPixelBufferGetWidthOfPlane(pb, p) height:CVPixelBufferGetHeightOfPlane(pb, p) mipmapped:NO];
        desc.usage = index < 2 ? MTLTextureUsageShaderRead : MTLTextureUsageShaderWrite;
        desc.storageMode = MTLStorageModeShared;
        textures[index] = [_queue.device newTextureWithDescriptor:desc iosurface:surface plane:p];
        if (!textures[index]) return NO;
    }
    id<MTLComputeCommandEncoder> run = [command computeCommandEncoder];
    if (!run) return NO;
    [run setComputePipelineState:_pipeline];
    for (int i = 0; i < 4; ++i) [run setTexture:textures[i] atIndex:i];
    [run setBytes:_config length:sizeof _config atIndex:0];
    [run setBytes:_taps length:sizeof _taps atIndex:1];
    MTLSize groups = MTLSizeMake((textures[0].width + 15) / 16, (textures[0].height + 15) / 16, 1);
    [run dispatchThreadgroups:groups threadsPerThreadgroup:MTLSizeMake(16,16,1)];
    [run endEncoding];
    [command commit];
    [command waitUntilCompleted];
    return command.status == MTLCommandBufferStatusCompleted;
}
@end
