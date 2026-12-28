// Public Apple frame processors for the macOS host. The filter graph, image
// compositing, tracking policy, file I/O and memory limits stay in Blood.
#import <VideoToolbox/VideoToolbox.h>
#import <Vision/Vision.h>
#import <CoreImage/CoreImage.h>
#import <CoreImage/CIFilterBuiltins.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#include <pthread.h>
#include <math.h>
#import "Camera.h"
#import "Luma.h"
#import "CameraInput.h"
#import "Depth.h"

enum { Temporal = 1, Upscale, Rotate, People, Subject, Histogram, Flow, Curves, HdrToSdr, Detail, Convolve, Grain, Edge, SdrToHdr, DepthBlur, PersonBlur, MetalTemporal, RelativeDepth };
enum { MAX_EFFECTS = 32 };
static bool analyzes(uint32_t kind) { return (kind >= People && kind <= Flow) || kind == RelativeDepth; }
static const OSType p010 = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
static const OSType nv12 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;

// The host validates CICP before dispatch. The grade operates on BT.709
// code values and keeps the input matrix explicit even on linked surfaces.
static void set709(CVPixelBufferRef buffer) {
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
}

// All CoreVideo storage is session-owned. No Blood slice may escape a call.
// This bridge accepts planar 8-bit or little-endian 10-bit 4:2:0 with independent row strides.
static bool planes(CVPixelBufferRef pb, uint8_t *y, size_t ny, uint8_t *u, size_t nu,
                   uint8_t *v, size_t nv, const uint64_t *strides, size_t n, bool upload) {
    if (!pb) return false;
    OSType fmt = CVPixelBufferGetPixelFormatType(pb);
    bool ten = fmt == p010;
    if ((fmt != nv12 && !ten) || CVPixelBufferGetPlaneCount(pb) != 2 ||
        !y || !u || !v || !strides || n != 3) return false;
    size_t w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb);
    if (!w || !h || ((w | h) & 1) || strides[0] < w * (1 + ten) ||
        strides[1] < w / 2 * (1 + ten) || strides[2] < w / 2 * (1 + ten) ||
        ny / h < strides[0] || nu / (h / 2) < strides[1] || nv / (h / 2) < strides[2]) return false;
    CVPixelBufferLockFlags flags = upload ? 0 : kCVPixelBufferLock_ReadOnly;
    if (CVPixelBufferLockBaseAddress(pb, flags)) return false;
    uint8_t *luma = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    uint8_t *uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    size_t dy = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    size_t dc = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    bool ok = luma && uv && dy >= w * (1 + ten) && dc >= w * (1 + ten) && CVPixelBufferGetHeightOfPlane(pb, 1) >= h / 2;
    if (ok && ten) {
        // Y4M stores the ten useful bits on the right. VideoToolbox expects
        // them on the left. Reject values outside the declared sample depth.
        for (int p = 0; p < 3 && ok; ++p) {
            size_t rows = p ? h / 2 : h, cols = p ? w / 2 : w;
            uint8_t *base = p ? (p == 1 ? u : v) : y;
            for (size_t r = 0; r < rows && ok; ++r) {
                uint8_t *a = base + r * strides[p];
                uint8_t *b = p ? uv + r * dc + 2 * (p - 1) : luma + r * dy;
                for (size_t x = 0; x < cols; ++x) {
                    uint16_t value;
                    uint8_t *slot = b + (p ? 4 : 2) * x;
                    memcpy(&value, upload ? a + x * 2 : slot, 2);
                    if (upload && value > 1023) { ok = false; break; }
                    value = upload ? value << 6 : value >> 6;
                    memcpy(upload ? slot : a + x * 2, &value, 2);
                }
            }
        }
    } else if (ok) {
        for (size_t row = 0; row < h; row++) {
            if (upload) memcpy(luma + row * dy, y + row * strides[0], w);
            else memcpy(y + row * strides[0], luma + row * dy, w);
        }
        for (size_t row = 0; row < h / 2; row++) {
            uint8_t *a = u + row * strides[1], *b = v + row * strides[2], *c = uv + row * dc;
            for (size_t x = 0; x < w / 2; x++) {
                if (upload) { c[2*x] = a[x]; c[2*x+1] = b[x]; }
                else { a[x] = c[2*x]; b[x] = c[2*x+1]; }
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, flags);
    return ok;
}

static CVPixelBufferRef image(size_t w, size_t h, OSType fmt, NSDictionary *attributes) CF_RETURNS_RETAINED {
    CVPixelBufferRef pb = NULL;
    NSMutableDictionary *attrs = [attributes mutableCopy] ?: [NSMutableDictionary dictionary];
    [attrs removeObjectForKey:(id)kCVPixelBufferPixelFormatTypeKey];
    if (!attrs[(id)kCVPixelBufferIOSurfacePropertiesKey])
        attrs[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    if (CVPixelBufferCreate(NULL, w, h, fmt, (__bridge CFDictionaryRef)attrs, &pb)) return NULL;
    return pb;
}

@interface BMediaEffect : NSObject {
@public
    uint64_t token;
    uint32_t kind, width, height, amount;
    int64_t tick;
    OSType cameraFormat;
    CVPixelBufferRef input, output, lastInput;
    VNRequest *request;
    CIContext *context;
    BMLuma *detail;
    BMDepth *estimate;
    NSMutableData *focus;
    CIFilter<CIColorCurves> *grade API_AVAILABLE(macos(10.15));
    id<MTLCommandQueue> commands;
    id<MTLTexture> scopeImage;
    id<MTLBuffer> histogram;
    MPSImageHistogram *scope;
    uint64_t scopePixels;
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 130000
    VTPixelRotationSessionRef rotation API_AVAILABLE(macos(13.0));
#endif
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
    VTFrameProcessor *processor API_AVAILABLE(macos(26.0));
    VTFrameProcessorFrame *previous API_AVAILABLE(macos(26.0));
    CVPixelBufferRef source, destination, reference;
    VTPixelTransferSessionRef transfer;
#endif
}
- (BOOL)prepare;
- (BOOL)process;
- (BOOL)analyze:(uint8_t *)bytes count:(size_t)count;
@end

@implementation BMediaEffect
- (void)dealloc {
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
    if (@available(macOS 26.0, *)) [processor endSession];
    if (transfer) { VTPixelTransferSessionInvalidate(transfer); CFRelease(transfer); }
    if (source) CVPixelBufferRelease(source);
    if (reference) CVPixelBufferRelease(reference);
    if (destination) CVPixelBufferRelease(destination);
#endif
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 130000
    if (@available(macOS 13.0, *)) {
        if (rotation) { VTPixelRotationSessionInvalidate(rotation); CFRelease(rotation); }
    }
#endif
    if (lastInput) CVPixelBufferRelease(lastInput);
    if (input) CVPixelBufferRelease(input);
    if (output) CVPixelBufferRelease(output);
}

#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
- (BOOL)configureProcessor API_AVAILABLE(macos(26.0)) {
    processor = [VTFrameProcessor new];
    if (kind == Temporal) {
        if (!VTTemporalNoiseFilterConfiguration.isSupported || amount > 100) return NO;
        // Some machines accept only compressed surfaces. Always select a
        // lossless format and use a transfer session, never lock those planes.
        NSArray *formats = VTTemporalNoiseFilterConfiguration.supportedSourcePixelFormats;
        OSType raw = cameraFormat ?: nv12;
        OSType fmt = raw;
        if (![formats containsObject:@(fmt)]) {
            if (raw == nv12) fmt = kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange;
            if (raw == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                fmt = kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarFullRange;
            if (raw == p010) fmt = kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange;
            if (raw == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
                fmt = kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarFullRange;
        }
        if (![formats containsObject:@(fmt)]) return NO;
        VTTemporalNoiseFilterConfiguration *cfg = [[VTTemporalNoiseFilterConfiguration alloc]
            initWithFrameWidth:width frameHeight:height sourcePixelFormat:fmt];
        if (!cfg || cfg.previousFrameCount < 1 || VTPixelTransferSessionCreate(NULL, &transfer)) return NO;
        source = image(width, height, fmt, cfg.sourcePixelBufferAttributes);
        reference = image(width, height, fmt, cfg.sourcePixelBufferAttributes);
        destination = image(width, height, fmt, cfg.destinationPixelBufferAttributes);
        output = image(width, height, raw, nil);
        return source && reference && destination && output && [processor startSessionWithConfiguration:cfg error:nil];
    }
    if (!VTLowLatencySuperResolutionScalerConfiguration.isSupported || amount <= 100 || amount > 400) return NO;
    NSArray *factors = [VTLowLatencySuperResolutionScalerConfiguration
        supportedScaleFactorsForFrameWidth:width frameHeight:height];
    float factor = amount / 100.0f;
    if (![factors containsObject:@(factor)]) return NO;
    VTLowLatencySuperResolutionScalerConfiguration *cfg = [[VTLowLatencySuperResolutionScalerConfiguration alloc]
        initWithFrameWidth:width frameHeight:height scaleFactor:factor];
    if (!cfg || ![cfg.frameSupportedPixelFormats containsObject:@(nv12)]) return NO;
    uint32_t w = [cfg.destinationPixelBufferAttributes[(id)kCVPixelBufferWidthKey] unsignedIntValue];
    uint32_t h = [cfg.destinationPixelBufferAttributes[(id)kCVPixelBufferHeightKey] unsignedIntValue];
    if (w * 100 != width * amount || h * 100 != height * amount || ((w | h) & 1)) return NO;
    output = image(w, h, nv12, cfg.destinationPixelBufferAttributes);
    return output && [processor startSessionWithConfiguration:cfg error:nil];
}

- (BOOL)denoise:(CVPixelBufferRef)frame to:(CVPixelBufferRef)result time:(CMTime)pts API_AVAILABLE(macos(26.0)) {
    if (VTPixelTransferSessionTransferImage(transfer, frame, source)) return NO;
    VTFrameProcessorFrame *src = [[VTFrameProcessorFrame alloc] initWithBuffer:source presentationTimeStamp:pts];
    if (!src) return NO;
    if (previous) {
        VTFrameProcessorFrame *out = [[VTFrameProcessorFrame alloc] initWithBuffer:destination presentationTimeStamp:pts];
        if (!out) return NO;
        VTTemporalNoiseFilterParameters *params = [[VTTemporalNoiseFilterParameters alloc]
            initWithSourceFrame:src nextFrames:@[] previousFrames:@[previous] destinationFrame:out
            filterStrength:amount / 100.0f hasDiscontinuity:(tick == 1)];
        if (!params || ![processor processWithParameters:params error:NULL] ||
            VTPixelTransferSessionTransferImage(transfer, destination, result)) return NO;
    } else if (VTPixelTransferSessionTransferImage(transfer, frame, result)) return NO;
    // The first tick primes history. Retain exactly one unfiltered
    // reference, avoiding both a future-frame wait and feedback.
    previous = src;
    CVPixelBufferRef saved = reference;
    reference = source;
    source = saved;
    tick++;
    return YES;
}
#endif

- (BOOL)prepare {
    input = image(width, height, kind == HdrToSdr ? p010 : nv12, nil);
    if (!input) return NO;
    switch (kind) {
        case Temporal:
        case Upscale:
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
            if (@available(macOS 26.0, *)) return [self configureProcessor];
#endif
            return NO;
        case Rotate:
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 130000
            if (@available(macOS 13.0, *)) {
                if (amount > 7 || VTPixelRotationSessionCreate(NULL, &rotation)) return NO;
                CFStringRef angle[] = {kVTRotation_0, kVTRotation_0, kVTRotation_0, kVTRotation_180,
                    kVTRotation_CW90, kVTRotation_CCW90, kVTRotation_CW90, kVTRotation_CW90};
                if (VTSessionSetProperty(rotation, kVTPixelRotationPropertyKey_Rotation, angle[amount])) return NO;
                if ((amount == 1 || amount == 6) && VTSessionSetProperty(rotation,
                    kVTPixelRotationPropertyKey_FlipHorizontalOrientation, kCFBooleanTrue)) return NO;
                if ((amount == 2 || amount == 7) && VTSessionSetProperty(rotation,
                    kVTPixelRotationPropertyKey_FlipVerticalOrientation, kCFBooleanTrue)) return NO;
                output = image(amount >= 4 ? height : width, amount >= 4 ? width : height, nv12, nil);
                return output != NULL;
            }
#endif
            return NO;
        case RelativeDepth: return YES; // The host supplies the model after opening the session.
        case DepthBlur:
        case PersonBlur:
            detail = [[BMLuma alloc] initDefocus:amount];
            if (!detail) return NO;
            output = image(width, height, nv12, nil);
            if (!output || kind == DepthBlur) return output != NULL;
            __attribute__((fallthrough));
        case People:
            if (@available(macOS 12.0, *)) {
                VNGeneratePersonSegmentationRequest *matte = [VNGeneratePersonSegmentationRequest new];
                matte.qualityLevel = VNGeneratePersonSegmentationRequestQualityLevelBalanced;
                matte.outputPixelFormat = kCVPixelFormatType_OneComponent8;
                request = matte;
                return YES;
            }
            return NO;
        case Subject:
            if (@available(macOS 10.15, *)) {
                request = [VNGenerateAttentionBasedSaliencyImageRequest new];
                return YES;
            }
            return NO;
        case Edge: {
            uint64_t w = (uint64_t)width * amount, h = (uint64_t)height * amount;
            if (amount <= 100 || amount > 400 || w % 200 || h % 200 || w > 819200 || h > 819200 ||
                (w / 100) * (h / 100) > 33554432) return NO;
            detail = [[BMLuma alloc] initScale];
            output = image(w / 100, h / 100, nv12, nil);
            return detail && output;
        }
        case SdrToHdr:
            detail = [[BMLuma alloc] initHDR:amount];
            output = image(width, height, p010, nil);
            if (!detail || !output) return NO;
            CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020,
                                  kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey, amount >> 28 ?
                kCVImageBufferTransferFunction_ITU_R_2100_HLG : kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020,
                                  kCVAttachmentMode_ShouldPropagate);
            return YES;
        case MetalTemporal:
            detail = [[BMLuma alloc] initTemporal:amount];
            output = image(width, height, nv12, nil);
            return detail && output;
        case Detail:
        case Convolve:
        case Grain:
            detail = [[BMLuma alloc] initWithKernel:kind != Detail settings:kind == Grain ? 0 : amount];
            output = image(width, height, nv12, nil);
            return detail && output;
        case HdrToSdr: {
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 150000
            if (@available(macOS 15.0, *)) {
                if ((amount & 65535) < 100 || (amount & 65535) > 10000 || amount >> 17) return NO;
                id<MTLDevice> gpu = MTLCreateSystemDefaultDevice();
                if (!gpu) return NO;
                context = [CIContext contextWithMTLDevice:gpu options:@{
                    kCIContextWorkingFormat: @(kCIFormatRGBAh), kCIContextCacheIntermediates:@NO
                }];
                output = image(width, height, nv12, nil);
                return context && output;
            }
#endif
            return NO;
        }
        case Curves:
            if (@available(macOS 10.15, *)) {
                context = [CIContext contextWithOptions:@{kCIContextWorkingColorSpace:NSNull.null,
                                                          kCIContextCacheIntermediates:@NO}];
                output = image(width, height, nv12, nil);
                return context && output;
            }
            return NO;
        case Flow:
            if (@available(macOS 11.0, *)) {
                lastInput = image(width, height, nv12, nil);
                return lastInput != NULL;
            }
            return NO;
        case Histogram: {
            id<MTLDevice> device = MTLCreateSystemDefaultDevice();
            if (!device || !MPSSupportsMTLDevice(device)) return NO;
            scopePixels = (uint64_t)width * height;
            MPSImageHistogramInfo settings = {
                .numberOfHistogramEntries = 128, .histogramForAlpha = NO,
                .minPixelValue = {0, 0, 0, 0}, .maxPixelValue = {1, 1, 1, 1}
            };
            scope = [[MPSImageHistogram alloc] initWithDevice:device histogramInfo:&settings];
            commands = [device newCommandQueue];
            context = [CIContext contextWithMTLDevice:device options:@{
                kCIContextWorkingColorSpace:NSNull.null, kCIContextCacheIntermediates:@NO
            }];
            MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                width:width height:height mipmapped:NO];
            desc.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            desc.storageMode = MTLStorageModePrivate;
            scopeImage = [device newTextureWithDescriptor:desc];
            size_t size = [scope histogramSizeForSourceFormat:desc.pixelFormat];
            if (size < 384 * sizeof(uint32_t)) return NO;
            histogram = [device newBufferWithLength:size options:MTLResourceStorageModeShared];
            return scope && commands && context && scopeImage && histogram;
        }
    }
    return NO;
}
- (BOOL)process {
    if (kind == DepthBlur && estimate) {
        set709(input);
        if (![estimate predict:input into:focus.mutableBytes] ||
            ![detail setMask:focus.bytes width:width height:height stride:width]) return NO;
    }
    if (kind == PersonBlur && ![self analyze:NULL count:0]) return NO;
    if (kind == DepthBlur || kind == PersonBlur) return [detail apply:input to:output];
    if (kind == MetalTemporal || kind == Detail || kind == Convolve || kind == Grain || kind == Edge || kind == SdrToHdr) return [detail apply:input to:output];
    if (kind == HdrToSdr) {
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 150000
        if (@available(macOS 15.0, *)) {
            bool hlg = (amount >> 16) != 0;
            CVBufferSetAttachment(input, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020,
                                  kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(input, kCVImageBufferTransferFunctionKey,
                hlg ? kCVImageBufferTransferFunction_ITU_R_2100_HLG : kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(input, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020,
                                  kCVAttachmentMode_ShouldPropagate);
            CIImage *src = [CIImage imageWithCVPixelBuffer:input];
            CIFilter<CIToneMapHeadroom> *map = [CIFilter toneMapHeadroomFilter];
            map.inputImage = src;
            map.sourceHeadroom = (amount & 65535) / 100.0f;
            map.targetHeadroom = 1.0f;
            CIImage *sdr = map.outputImage;
            if (!sdr) return NO;
            CGColorSpaceRef color = CGColorSpaceCreateWithName(kCGColorSpaceITUR_709);
            if (!color) return NO;
            set709(output);
            [context render:sdr toCVPixelBuffer:output bounds:src.extent colorSpace:color];
            CGColorSpaceRelease(color);
            return YES;
        }
#endif
        return NO;
    }
    if (kind == Curves) {
        if (@available(macOS 10.15, *)) {
            if (!grade) return NO;
            set709(input);
            set709(output);
            CIImage *src = [CIImage imageWithCVPixelBuffer:input];
            grade.inputImage = src;
            CIImage *result = grade.outputImage;
            if (!result) return NO;
            CGColorSpaceRef color = CGColorSpaceCreateWithName(kCGColorSpaceITUR_709);
            if (!color) return NO;
            [context render:result toCVPixelBuffer:output bounds:src.extent colorSpace:color];
            CGColorSpaceRelease(color);
            return YES;
        }
        return NO;
    }
    if (kind == Rotate) {
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 130000
        if (@available(macOS 13.0, *)) return VTPixelRotationSessionRotateImage(rotation, input, output) == noErr;
#endif
        return NO;
    }
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
    if (@available(macOS 26.0, *)) {
        CMTime pts = CMTimeMake(tick, 30);
        if (kind == Temporal) return [self denoise:input to:output time:pts];
        if (kind == Upscale) {
            VTFrameProcessorFrame *src = [[VTFrameProcessorFrame alloc] initWithBuffer:input presentationTimeStamp:pts];
            VTFrameProcessorFrame *dst = [[VTFrameProcessorFrame alloc] initWithBuffer:output presentationTimeStamp:pts];
            if (!src || !dst) return NO;
            VTLowLatencySuperResolutionScalerParameters *p = [[VTLowLatencySuperResolutionScalerParameters alloc]
                initWithSourceFrame:src destinationFrame:dst];
            if (!p || ![processor processWithParameters:p error:NULL]) return NO;
            tick++;
            return YES;
        }
    }
#endif
    return NO;
}

- (BOOL)analyze:(uint8_t *)bytes count:(size_t)count {
    if (!input || (!bytes && kind != PersonBlur)) return NO;
    if (kind == RelativeDepth) {
        set709(input);
        return count == (size_t)width * height && [estimate predict:input into:bytes];
    }
    if (kind == Flow && count == ((width + 15) / 16) * ((height + 15) / 16) * 4) {
        if (@available(macOS 11.0, *)) {
            if (tick == 0) {
                memset(bytes, 0, count);
            } else {
                // A MotionVector points from this tick to the previous
                // image. Vision takes the destination in the request.
                VNGenerateOpticalFlowRequest *flow = [[VNGenerateOpticalFlowRequest alloc]
                    initWithTargetedCVPixelBuffer:lastInput options:@{}];
                // Revision 1 reports displacements in source pixels. The
                // low-accuracy revision 2 field can be in pyramid units
                // even when the output buffer has full image dimensions.
                flow.revision = VNGenerateOpticalFlowRequestRevision1;
                flow.computationAccuracy = VNGenerateOpticalFlowRequestComputationAccuracyLow;
                flow.outputPixelFormat = kCVPixelFormatType_TwoComponent32Float;
                VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCVPixelBuffer:input options:@{}];
                if (![handler performRequests:@[flow] error:NULL]) return NO;
                CVPixelBufferRef field = [(VNPixelBufferObservation *)flow.results.firstObject pixelBuffer];
                if (!field || CVPixelBufferGetPixelFormatType(field) != kCVPixelFormatType_TwoComponent32Float ||
                    CVPixelBufferGetWidth(field) != width || CVPixelBufferGetHeight(field) != height ||
                    CVPixelBufferGetBytesPerRow(field) < 8 * width ||
                    CVPixelBufferLockBaseAddress(field, kCVPixelBufferLock_ReadOnly)) return NO;
                const uint8_t *src = CVPixelBufferGetBaseAddress(field);
                if (src) {
                    for (size_t y = 0; y < height; y += 16) {
                        size_t row = MIN(y + 8, height - 1);
                        const float *p = (const float *)(src + row * CVPixelBufferGetBytesPerRow(field));
                        for (size_t x = 0; x < width; x += 16) {
                            size_t offset = MIN(x + 8, width - 1) * 2;
                            int16_t vector[2];
                            for (int i = 0; i < 2; ++i) {
                                float q = p[offset + i];
                                vector[i] = isfinite(q) && fabsf(q) <= 8192 ? (int16_t)lroundf(q) : 0;
                            }
                            memcpy(bytes, vector, sizeof vector);
                            bytes += sizeof vector;
                        }
                    }
                }
                CVPixelBufferUnlockBaseAddress(field, kCVPixelBufferLock_ReadOnly);
                if (!src) return NO;
            }
            CVPixelBufferRef swap = lastInput;
            lastInput = input;
            input = swap;
            tick++;
            return YES;
        }
        return NO;
    }
    if (kind == Histogram && count == 384 * sizeof(uint32_t)) {
        // Integer bins avoid the loss of count precision in a normalized
        // half-float CIAreaHistogram. Read back only the small counter array.
        id<MTLCommandBuffer> cmd = [commands commandBuffer];
        if (!cmd) return NO;
        set709(input);
        CIImage *src = [CIImage imageWithCVPixelBuffer:input];
        CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!rgb) return NO;
        [context render:src toMTLTexture:scopeImage commandBuffer:cmd bounds:src.extent colorSpace:rgb];
        CGColorSpaceRelease(rgb);
        [scope encodeToCommandBuffer:cmd sourceTexture:scopeImage histogram:histogram histogramOffset:0];
        [cmd commit];
        [cmd waitUntilCompleted];
        if (cmd.status != MTLCommandBufferStatusCompleted) return NO;
        const uint32_t *bins = histogram.contents;
        for (size_t c = 0; c < 3; ++c) {
            uint64_t sum = 0;
            for (size_t k = 0; k < 128; ++k) sum += bins[c * 128 + k];
            if (sum != scopePixels) return NO;
        }
        memcpy(bytes, bins, count);
        return YES;
    }
    if (!request) return NO;
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCVPixelBuffer:input options:@{}];
    if (![handler performRequests:@[request] error:NULL]) return NO;
    if (kind == PersonBlur || (kind == People && count == (size_t)width * height)) {
        if (@available(macOS 12.0, *)) {
            VNPixelBufferObservation *obs = (VNPixelBufferObservation *)request.results.firstObject;
            CVPixelBufferRef mask = obs.pixelBuffer;
            if (!mask || CVPixelBufferGetPixelFormatType(mask) != kCVPixelFormatType_OneComponent8 ||
                CVPixelBufferLockBaseAddress(mask, kCVPixelBufferLock_ReadOnly)) return NO;
            size_t w = CVPixelBufferGetWidth(mask), h = CVPixelBufferGetHeight(mask);
            const uint8_t *base = CVPixelBufferGetBaseAddress(mask);
            size_t stride = CVPixelBufferGetBytesPerRow(mask);
            bool valid = w && h && base && stride >= w;
            if (valid && kind == PersonBlur) {
                valid = [detail setMask:base width:w height:h stride:stride];
            } else if (valid) {
                for (size_t y = 0; y < height; ++y) {
                    const uint8_t *row = base + (y * h / height) * stride;
                    for (size_t x = 0; x < width; ++x) bytes[y * width + x] = row[x * w / width];
                }
            }
            CVPixelBufferUnlockBaseAddress(mask, kCVPixelBufferLock_ReadOnly);
            return valid;
        }
    }
    if (kind == Subject && count == 8) {
        if (@available(macOS 10.15, *)) {
            VNSaliencyImageObservation *obs = (VNSaliencyImageObservation *)request.results.firstObject;
            if (!obs) return NO;
            VNRectangleObservation *best = obs.salientObjects.firstObject;
            if (!best) { memset(bytes, 0, 8); return YES; }
            CGRect rect = CGRectIntersection(best.boundingBox, CGRectMake(0, 0, 1, 1));
            if (CGRectIsEmpty(rect)) return NO;
            // Endpoints instead of extents keep values within bounds after quantization.
            uint16_t edges[] = {lround(65535 * CGRectGetMinX(rect)), lround(65535 * (1-CGRectGetMaxY(rect))),
                                lround(65535 * CGRectGetMaxX(rect)), lround(65535 * (1-CGRectGetMinY(rect)))};
            memcpy(bytes, edges, sizeof edges);
            return YES;
        }
    }
    return NO;
}
@end

// Keep the producer and image processing on different queues, with a
// hard cap on both pending ticks and retained output.
@implementation BMediaCamera {
    BMediaEffect *_temporal;
    BMLuma *_detail;
    dispatch_queue_t _queue;
    dispatch_semaphore_t _capacity;
    CVPixelBufferPoolRef _pool;
    NSDictionary *_limit;
    uint32_t _width, _height;
    OSType _sourceFormat, _format;
    CVPixelBufferRef _staging;
    CMTime _last;
    BOOL _interrupted;
}

- (instancetype)initWithOptions:(BMediaCameraOptions)o {
    self = [super init];
    if (!self || !o.width || !o.height || ((o.width | o.height) & 1) ||
        o.width > 8192 || o.height > 8192 || o.strength > 100 ||
        o.clarityQ10 < -1024 || o.clarityQ10 > 4096) return nil;
    _sourceFormat = o.pixelFormat ?: nv12;
    _format = cameraSurface(_sourceFormat);
    if (!_format || o.denoise > BMediaDenoiseMetal ||
        (o.strength && o.denoise == BMediaDenoiseOff) ||
        (o.threshold && o.denoise != BMediaDenoiseMetal)) return nil;
    _width = o.width;
    _height = o.height;
    if (o.clarityQ10 || o.peak || o.flip) {
        uint32_t value = (o.clarityQ10 + 1024) | (o.peak << 14) | (o.flip ? 1u << 22 : 0);
        _detail = [[BMLuma alloc] initWithKernel:NO settings:value];
        if (!_detail) return nil;
    }
    if (o.denoise == BMediaDenoiseMetal) {
        _temporal = [BMediaEffect new];
        _temporal->kind = MetalTemporal;
        uint32_t weight = (o.strength * 256 + 50) / 100;
        uint32_t settings = weight | ((uint32_t)(o.threshold ?: 24) << 9);
        _temporal->detail = [[BMLuma alloc] initTemporal:settings];
        if (!_temporal->detail) return nil;
        if (_detail) {
            _temporal->output = image(_width, _height, _format, nil);
            if (!_temporal->output) return nil;
        }
    } else if (o.denoise == BMediaDenoiseVideoToolbox) {
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
        if (@available(macOS 26.0, *)) {
            _temporal = [BMediaEffect new];
            _temporal->kind = Temporal;
            _temporal->cameraFormat = _format;
            _temporal->width = _width;
            _temporal->height = _height;
            _temporal->amount = o.strength;
            if (![_temporal configureProcessor]) return nil;
        } else return nil;
#else
        return nil;
#endif
    }
    if (!_detail && !_temporal) return nil;
    // Both denoisers own their history. The worker may overwrite the
    // staging surface after each completed render.
    if (_sourceFormat != _format) {
        _staging = image(_width, _height, _format, nil);
        if (!_staging) return nil;
    }
    _queue = dispatch_queue_create("media.blood.camera", DISPATCH_QUEUE_SERIAL);
    _capacity = dispatch_semaphore_create(3);
    _limit = @{(id)kCVPixelBufferPoolAllocationThresholdKey:@6};
    NSDictionary *attr = @{
        (id)kCVPixelBufferWidthKey:@(_width), (id)kCVPixelBufferHeightKey:@(_height),
        (id)kCVPixelBufferPixelFormatTypeKey:@(_format),
        (id)kCVPixelBufferMetalCompatibilityKey:@YES, (id)kCVPixelBufferIOSurfacePropertiesKey:@{}
    };
    if (!_queue || !_capacity ||
        CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attr, &_pool) != kCVReturnSuccess)
        return nil;
    _last = kCMTimeInvalid;
    return self;
}

- (OSType)outputPixelFormat { return _format; }

- (void)dealloc {
    if (_staging) CVPixelBufferRelease(_staging);
    if (_pool) CVPixelBufferPoolRelease(_pool);
}

- (BOOL)render:(CVPixelBufferRef)src into:(CVPixelBufferRef)dst time:(CMTime)pts cut:(BOOL)cut {
    if (_staging) {
        if (!importCamera(src, _staging)) return NO;
        CVBufferRemoveAllAttachments(_staging);
        CVBufferPropagateAttachments(src, _staging);
        src = _staging;
    }
    CVBufferRemoveAllAttachments(dst);
    CVBufferPropagateAttachments(src, dst);
    if (_temporal) {
        BOOL reset = cut || _interrupted || (CMTIME_IS_NUMERIC(_last) && CMTimeCompare(pts, _last) <= 0);
        CVPixelBufferRef filtered = _detail ? _temporal->output : dst;
        if (_temporal->kind == MetalTemporal) {
            if (reset) [_temporal->detail clearTemporal];
            if (![_temporal->detail apply:src to:filtered]) return NO;
        } else {
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
            if (@available(macOS 26.0, *)) {
                if (reset) {
                    _temporal->previous = nil;
                    _temporal->tick = 0;
                }
                if (![_temporal denoise:src to:filtered time:pts]) return NO;
            } else return NO;
#else
            return NO;
#endif
        }
        if (!_detail) return YES;
        src = filtered;
    }
    return [_detail apply:src to:dst];
}

- (BOOL)submit:(CVPixelBufferRef)image time:(CMTime)pts cut:(BOOL)cut completion:(BMediaCameraCompletion)completion {
    if (!image || !completion || !CMTIME_IS_NUMERIC(pts) ||
        CVPixelBufferGetPixelFormatType(image) != _sourceFormat || (!_staging && !CVPixelBufferGetIOSurface(image)) ||
        CVPixelBufferGetWidth(image) != _width || CVPixelBufferGetHeight(image) != _height ||
        CVPixelBufferGetPlaneCount(image) != (_staging ? (cameraPlanar(_sourceFormat) ? 3 : 0) : 2) ||
        dispatch_semaphore_wait(_capacity, DISPATCH_TIME_NOW)) return NO;

    CVPixelBufferRetain(image);
    dispatch_async(_queue, ^{
        @autoreleasepool {
            CVPixelBufferRef dst = NULL;
            BOOL ok = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(NULL, self->_pool,
                (__bridge CFDictionaryRef)self->_limit, &dst) == kCVReturnSuccess &&
                [self render:image into:dst time:pts cut:cut];
            self->_interrupted = !ok;
            self->_last = pts;
            completion(ok ? dst : NULL, pts);
            if (dst) CVPixelBufferRelease(dst);
            CVPixelBufferRelease(image);
            dispatch_semaphore_signal(self->_capacity);
        }
    });
    return YES;
}
@end

// Each slot owns a single serial effect chain. Copy a strong reference under
// lock, then release the registry lock before doing any model or device work.
static BMediaEffect *effects[MAX_EFFECTS];
static uint64_t sequence;
static pthread_mutex_t registry = PTHREAD_MUTEX_INITIALIZER;

static BMediaEffect *lookupEffect(uint64_t id) {
    pthread_mutex_lock(&registry);
    BMediaEffect *s = effects[id % MAX_EFFECTS];
    if (!s || s->token != id) s = nil;
    pthread_mutex_unlock(&registry);
    return s;
}

uint64_t bmedia_studio_open(uint32_t kind, uint32_t width, uint32_t height, uint32_t amount) {
    @autoreleasepool {
        if (kind < Temporal || kind > RelativeDepth || !width || !height || ((width | height) & 1) || width > 8192 || height > 8192 ||
            (uint64_t)width * height > 33554432) return 0;
        BMediaEffect *s = [BMediaEffect new];
        s->width = width;
        s->height = height;
        s->kind = kind;
        s->amount = amount;
        if (![s prepare]) return 0;
        pthread_mutex_lock(&registry);
        for (int i = 0; i < MAX_EFFECTS; ++i) {
            if (effects[i]) continue;
            sequence += MAX_EFFECTS;
            if (!sequence) sequence = MAX_EFFECTS;
            s->token = sequence + i;
            effects[i] = s;
            break;
        }
        pthread_mutex_unlock(&registry);
        return s->token;
    }
}

void bmedia_studio_close(uint64_t id) {
    @autoreleasepool {
        pthread_mutex_lock(&registry);
        BMediaEffect *s = effects[id % MAX_EFFECTS];
        if (s && s->token == id) effects[id % MAX_EFFECTS] = nil;
        pthread_mutex_unlock(&registry);
    }
}

// The model is a local CLI option. Never reinterpret an embedded URI in a
// frame or container as a path. Each instance loads its model just once.
uint32_t bmedia_studio_model(uint64_t id, const uint8_t *path, size_t n, uint32_t far, uint32_t near) {
    @autoreleasepool {
        BMediaEffect *s = lookupEffect(id);
        if (!s || (s->kind != RelativeDepth && s->kind != DepthBlur) ||
            !path || !n || n > 4096 || memchr(path, 0, n)) return 0;
        NSString *file = [[NSString alloc] initWithBytes:path length:n encoding:NSUTF8StringEncoding];
        @synchronized(s) {
            if (!file || s->estimate) return 0;
            s->estimate = [[BMDepth alloc] initWithPath:file width:s->width height:s->height far:far near:near];
            if (!s->estimate) return 0;
            if (s->kind == DepthBlur) s->focus = [NSMutableData dataWithLength:(size_t)s->width * s->height];
            return s->kind == RelativeDepth || s->focus != nil;
        }
    }
}

// Consume one synchronized foreground map. The Metal texture holds a copy
// and is invalidated on dispatch so an unmatched tick cannot reuse a matte.
uint32_t bmedia_studio_mask(uint64_t id, const uint8_t *bytes, size_t n) {
    @autoreleasepool {
        BMediaEffect *s = lookupEffect(id);
        if (!s || s->kind != DepthBlur || !bytes || n != (size_t)s->width * s->height) return 0;
        @synchronized(s) {
            return !s->estimate && [s->detail setMask:bytes width:s->width height:s->height stride:s->width];
        }
    }
}

uint32_t bmedia_studio_submit(uint64_t id, const uint8_t *y, size_t ny, const uint8_t *u, size_t nu,
                              const uint8_t *v, size_t nv, const uint64_t *strides, size_t n) {
    @autoreleasepool {
        BMediaEffect *s = lookupEffect(id);
        if (!s) return 0;
        @synchronized(s) {
            return planes(s->input, (uint8_t *)y, ny, (uint8_t *)u, nu, (uint8_t *)v, nv, strides, n, true)
                && (analyzes(s->kind) || [s process]);
        }
    }
}

// An adjacent processor consumes the previous IOSurface synchronously.
// Do not hold either session lock across a reverse-ordered lookup.
uint32_t bmedia_studio_chain(uint64_t from, uint64_t to) {
    @autoreleasepool {
        BMediaEffect *a = lookupEffect(from), *b = lookupEffect(to);
        if (!a || !b || a == b || !a->output || !b->input || analyzes(b->kind)) return 0;
        @synchronized(from < to ? a : b) {
            @synchronized(from < to ? b : a) {
                if (CVPixelBufferGetWidth(a->output) != b->width || CVPixelBufferGetHeight(a->output) != b->height ||
                    CVPixelBufferGetPixelFormatType(a->output) != CVPixelBufferGetPixelFormatType(b->input)) return 0;
                CVPixelBufferRef saved = b->input;
                b->input = a->output;
                BOOL ok = [b process];
                b->input = saved;
                return ok;
            }
        }
    }
}

uint32_t bmedia_studio_copy(uint64_t id, uint8_t *y, size_t ny, uint8_t *u, size_t nu, uint8_t *v, size_t nv) {
    @autoreleasepool {
        BMediaEffect *s = lookupEffect(id);
        if (!s) return 0;
        @synchronized(s) {
            if (analyzes(s->kind)) return [s analyze:y count:ny];
            if (!s->output) return 0;
            uint64_t w = CVPixelBufferGetWidth(s->output);
            uint64_t row = w * (CVPixelBufferGetPixelFormatType(s->output) == p010 ? 2 : 1);
            uint64_t strides[] = {row, row / 2, row / 2};
            return planes(s->output, y, ny, u, nu, v, nv, strides, 3, false);
        }
    }
}

// Supply any 1-D RGB table within the host bound, including 705 entries per
// channel. CI takes its own immutable copy. A failed edit keeps the prior LUT.
uint32_t bmedia_studio_curve(uint64_t id, const double *table, size_t count) {
    @autoreleasepool {
        BMediaEffect *s = lookupEffect(id);
        if (!s || s->kind != Curves || !table || count < 6 || count > 3 * 65536 || count % 3) return 0;
        if (@available(macOS 10.15, *)) {
            NSMutableData *data = [NSMutableData dataWithLength:count * sizeof(float)];
            float *dst = data.mutableBytes;
            if (!dst) return 0;
            for (size_t k = 0; k < count; ++k) {
                if (!(table[k] >= -65504.0 && table[k] <= 65504.0)) return 0;
                dst[k] = (float)table[k];
            }
            CIFilter<CIColorCurves> *edit = [CIFilter colorCurvesFilter];
            if (!edit) return 0;
            edit.curvesData = data;
            edit.curvesDomain = [CIVector vectorWithX:0 Y:1];
            edit.colorSpace = NULL;
            @synchronized(s) { s->grade = edit; }
            return 1;
        }
        return 0;
    }
}

uint32_t bmedia_studio_taps(uint64_t id, const int16_t *values, size_t count) {
    @autoreleasepool {
        BMediaEffect *s = lookupEffect(id);
        if (!s || s->kind != Convolve) return 0;
        @synchronized(s) { return [s->detail setTaps:values count:count]; }
    }
}

uint32_t bmedia_studio_grain(uint64_t id, const int16_t *table, size_t count, uint32_t limited) {
    @autoreleasepool {
        BMediaEffect *s = lookupEffect(id);
        if (!s || s->kind != Grain || limited > 1 ||
            count != 82 * 73 + ((s->width + 31) / 32) * ((s->height + 31) / 32)) return 0;
        @synchronized(s) {
            return [s->detail setGrain:table count:count strength:s->amount limited:limited != 0];
        }
    }
}

uint32_t bmedia_studio_region(uint64_t id, uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    @autoreleasepool {
        BMediaEffect *s = lookupEffect(id);
        if (!s || s->kind != Histogram || x >= s->width || y >= s->height ||
            !w || !h || w > s->width - x || h > s->height - y) return 0;
        @synchronized(s) {
            s->scope.clipRectSource = MTLRegionMake2D(x, y, w, h);
            s->scopePixels = (uint64_t)w * h;
            return 1;
        }
    }
}
