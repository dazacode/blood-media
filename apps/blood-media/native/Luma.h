// Direct 8-, 10- and 16-bit Y and UV operations on IOSurface planes. The integer
// expressions match media.filter's scalar definitions, including edge clamp,
// signed division, flip direction and Q4.12 rounding. No RGB intermediary.
#import <Metal/Metal.h>
#import <CoreVideo/CoreVideo.h>

// FourCC defines the code range and word packing. Plane geometry and
// padding come from Core Video, including the full-width UV plane in 4:4:4.
typedef struct { int bits; BOOL full; } BMPlaneCodes;
static BMPlaneCodes planeCodes(OSType format) {
    switch (format) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange:
            return (BMPlaneCodes){8, NO};
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
        case kCVPixelFormatType_422YpCbCr8BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
            return (BMPlaneCodes){8, YES};
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
            return (BMPlaneCodes){10, NO};
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
            return (BMPlaneCodes){10, YES};
        case kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange:
            return (BMPlaneCodes){16, NO};
        default:
            return (BMPlaneCodes){0};
    }
}

#define BM_SOURCE(...) @#__VA_ARGS__
static NSString *const lumaSource = @"#include <metal_stdlib>\n" BM_SOURCE(
    using namespace metal;

    int luma(texture2d<float, access::read> y, int2 p, float codes) {
        uint2 at = uint2(clamp(p, int2(0), int2(y.get_width()-1, y.get_height()-1)));
        return int(round(y.read(at).r * codes));
    }

    // AV1 §7.18.3. The Blood host supplies the uncorrelated luma
    // template and a raster of block offsets. Recreate the two-sample
    // horizontal overlap before combining adjacent stripes vertically.
    int mix_grain(int a, int b, int position) {
        int w = position == 0 ? 27 : 17;
        return clamp((w * a + (44 - w) * b + 16) >> 5, -128, 127);
    }

    int stripe_sample(device const short *pattern, int block, int col, int row, int x) {
        int k = 82 * 73 + block;
        int tap = col + 82 * row;
        int g = pattern[int(pattern[k]) + tap];
        if (x > 0 && col < 2)
            g = mix_grain(int(pattern[int(pattern[k-1]) + tap + 32]), g, col);
        return g;
    }

    int film_luma(device const short *pattern, uint width, uint2 xy) {
        int columns = (width + 31) / 32;
        int x = xy.x / 32, y = xy.y / 32, i = xy.x % 32, j = xy.y % 32;
        int index = y * columns + x;
        int g = stripe_sample(pattern, index, i, j, x);
        if (y > 0 && j < 2) {
            int above = stripe_sample(pattern, index - columns, i, j + 32, x);
            g = mix_grain(above, g, j);
        }
        return g;
    }

    kernel void live_luma(texture2d<float, access::read> y [[texture(0)]],
                          texture2d<float, access::read> uv [[texture(1)]],
                          texture2d<float, access::write> dstY [[texture(2)]],
                          texture2d<float, access::write> dstUV [[texture(3)]],
                          constant int *config [[buffer(0)]],
                          constant short *taps [[buffer(1)]],
                          device const short *pattern [[buffer(2)]],
                          uint2 xy [[thread_position_in_grid]]) {
        uint width = y.get_width(), height = y.get_height();
        if (xy.x >= width || xy.y >= height) return;
        int2 p = int2(xy);
        // Ten-bit samples are high-aligned in a 16-bit word. The 8-
        // and 16-bit formats use every bit of their respective textures.
        int unit = 1 << config[4];
        float codes = config[4] == 2 ? 65535.0f / 64 : float(256 * unit - 1);
        int lo = config[5] ? 0 : 16 * unit;
        int hi = config[5] ? 256 * unit - 1 : 235 * unit;
        int v = luma(y, p, codes);
        if (config[0] == 2) {
            int grain = film_luma(pattern, width, xy);
            int noise = (config[1] * grain + 128) >> 8;
            v = clamp(v + noise, config[2] ? 16 : 0, config[2] ? 235 : 255);
        } else if (config[0]) {
            int sum = 0;
            for (int j = 0; j < 9; ++j) {
                for (int i = 0; i < 15; ++i) {
                    int tap = taps[15 * j + i];
                    if (tap) sum += tap * luma(y, p + int2(i-7, j-4), codes);
                }
            }
            v = clamp((sum + 2048) / 4096, 0, 255);
        } else if (config[1] || config[2]) {
            int edge = 4*v - luma(y,p+int2(-1,0),codes) - luma(y,p+int2(1,0),codes)
                           - luma(y,p+int2(0,-1),codes) - luma(y,p+int2(0,1),codes);
            if (config[2] > 0 && abs(edge) >= config[2] * unit) v = (v > (lo + hi) / 2) ? lo : hi;
            else v = clamp(v + (edge * config[1] + 2048) / 4096, lo, hi);
        }
        uint2 d = config[3] ? uint2(width - 1 - xy.x, xy.y) : xy;
        dstY.write(float4(float(v)/codes), d);
        if (xy.x < uv.get_width() && xy.y < uv.get_height()) {
            uint2 dc = config[3] ? uint2(uv.get_width() - 1 - xy.x, xy.y) : xy;
            dstUV.write(uv.read(xy), dc);
        }
    }
);
#import "ScaleAndHDR.h"
#import "Defocus.h"
#undef BM_SOURCE

@interface BMLuma : NSObject
- (instancetype)initScale;
- (instancetype)initDefocus:(uint32_t)radius;
- (BOOL)setMask:(const uint8_t *)data width:(size_t)w height:(size_t)h stride:(size_t)stride;
- (instancetype)initHDR:(uint32_t)config;
- (instancetype)initWithKernel:(BOOL)kernel settings:(uint32_t)value;
- (BOOL)setTaps:(const int16_t *)coefficients count:(size_t)n;
- (BOOL)setGrain:(const int16_t *)table count:(size_t)n strength:(uint32_t)strength limited:(BOOL)limited;
- (BOOL)apply:(CVPixelBufferRef)src to:(CVPixelBufferRef)dst;
@end

@implementation BMLuma {
    id<MTLCommandQueue> _queue;
    id<MTLComputePipelineState> _pipeline;
    int _config[6];
    int16_t _taps[135];
    BOOL _ready;
    BOOL _chromaGrid;
    id<MTLBuffer> _pattern;
    id<MTLTexture> _matte;
}
- (instancetype)initWithSource:(NSString *)source kernel:(NSString *)entry {
    self = [super init];
    if (!self) return nil;
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device) return nil;
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:NULL];
    id<MTLFunction> function = [library newFunctionWithName:entry];
    if (!function) return nil;
    _queue = [device newCommandQueue];
    _pipeline = [device newComputePipelineStateWithFunction:function error:NULL];
    if (!_queue || !_pipeline) return nil;
    _ready = YES;
    return self;
}
- (instancetype)initDefocus:(uint32_t)radius {
    self = [self initWithSource:defocusSource kernel:@"live_defocus"];
    if (!self || !radius || radius > 128) return nil;
    _chromaGrid = YES;
    _config[0] = radius;
    _ready = NO;
    return self;
}

- (BOOL)setMask:(const uint8_t *)data width:(size_t)w height:(size_t)h stride:(size_t)stride {
    if (!data || !w || !h || w > 8192 || h > 8192 || stride < w) return NO;
    if (!_matte || _matte.width != w || _matte.height != h) {
        MTLTextureDescriptor *desc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:w height:h mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead;
        desc.storageMode = MTLStorageModeShared;
        _matte = [_queue.device newTextureWithDescriptor:desc];
        if (!_matte) return NO;
    }
    [_matte replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:data bytesPerRow:stride];
    _ready = YES;
    return YES;
}

- (instancetype)initScale {
    return [self initWithSource:edgeSource kernel:@"live_scale"];
}
- (instancetype)initHDR:(uint32_t)config {
    self = [self initWithSource:hdrSource kernel:@"live_hdr"];
    if (!self) return nil;
    _chromaGrid = YES;
    _config[0] = config & 16383;
    _config[1] = (config >> 14) & 16383;
    _config[2] = (config >> 28) & 1;
    if ((config >> 29) || _config[1] < 1 || _config[0] < _config[1] || _config[0] > 10000) return nil;
    return self;
}
- (instancetype)initWithKernel:(BOOL)kernel settings:(uint32_t)value {
    self = [self initWithSource:lumaSource kernel:@"live_luma"];
    if (!self || (value & 0x3fff) > 5120 || value >> 23) return nil;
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

- (BOOL)setGrain:(const int16_t *)table count:(size_t)n strength:(uint32_t)strength limited:(BOOL)limited {
    if (!table || strength == 0 || strength > 255 || n <= 82 * 73 || n > 82 * 73 + 256 * 256) return NO;
    // Bound every 34x34 window, including partial blocks at the bottom right.
    for (size_t i = 82 * 73; i < n; ++i)
        if (table[i] < 0 || table[i] % 82 > 39 || table[i] / 82 > 39) return NO;
    if (!_pattern || _pattern.length != sizeof *table * n)
        _pattern = [_queue.device newBufferWithLength:sizeof *table * n options:MTLResourceStorageModeShared];
    if (!_pattern || !_pattern.contents) return NO;
    memcpy(_pattern.contents, table, n * sizeof *table);
    _config[0] = 2;
    _config[1] = strength;
    _config[2] = !!limited;
    _config[3] = 0;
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
        OSType format = CVPixelBufferGetPixelFormatType(pb);
        BMPlaneCodes signal = planeCodes(format);
        if (!signal.bits || !surface || CVPixelBufferGetPlaneCount(pb) != 2) return NO;
        if (!index && !_config[0]) {
            _config[4] = signal.bits - 8;
            _config[5] = signal.full;
        }
        MTLTextureDescriptor *desc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:signal.bits > 8 ? (p ? MTLPixelFormatRG16Unorm : MTLPixelFormatR16Unorm)
                                               : (p ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm)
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
    if (_matte) {
        [run setTexture:_matte atIndex:4];
        _ready = NO;
    }
    [run setBytes:_config length:sizeof _config atIndex:0];
    [run setBytes:_taps length:sizeof _taps atIndex:1];
    if (_pattern) [run setBuffer:_pattern offset:0 atIndex:2];
    else [run setBytes:_taps length:sizeof _taps atIndex:2];
    // The HDR kernel owns a 2×2 cell. Direct camera detail writes one luma
    // sample per invocation, even though both processors use 16-bit textures.
    int plane = _chromaGrid ? 3 : 2;
    MTLSize groups = MTLSizeMake((textures[plane].width + 15) / 16, (textures[plane].height + 15) / 16, 1);
    [run dispatchThreadgroups:groups threadsPerThreadgroup:MTLSizeMake(16,16,1)];
    [run endEncoding];
    [command commit];
    [command waitUntilCompleted];
    return command.status == MTLCommandBufferStatusCompleted;
}
@end
