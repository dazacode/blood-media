// Optional monocular inverse depth. One explicitly named, local Core ML
// model per effect. The host never downloads weights or opens a camera.
#import <CoreML/CoreML.h>
#import <Accelerate/Accelerate.h>

@interface BMDepth : NSObject
- (instancetype)initWithPath:(NSString *)path width:(size_t)w height:(size_t)h
                         far:(unsigned)far near:(unsigned)near;
- (BOOL)predict:(CVPixelBufferRef)source into:(uint8_t *)mask;
@end

@implementation BMDepth {
    NSURL *_temporary;
    MLModel *_model;
    CIContext *_rgb;
    CVPixelBufferRef _input;
    size_t _width, _height;
    unsigned _far, _near;
    NSMutableData *_values;
}

- (void)dealloc {
    if (_input) CVPixelBufferRelease(_input);
    _model = nil;
    // Only the scratch directory returned by Core ML is ours to remove.
    if (_temporary) [NSFileManager.defaultManager removeItemAtURL:_temporary error:NULL];
}

- (instancetype)initWithPath:(NSString *)path width:(size_t)w height:(size_t)h
                         far:(unsigned)far near:(unsigned)near {
    self = [super init];
    if (!self || !path.length || !w || !h || w > 8192 || h > 8192 || w*h > 33554432 ||
        far >= near || near > 100) return nil;
    NSURL *url = [NSURL fileURLWithPath:path isDirectory:YES];
    if ([url.pathExtension isEqualToString:@"mlpackage"]) {
        _temporary = [MLModel compileModelAtURL:url error:NULL];
        if (!_temporary) return nil;
        url = _temporary;
    } else if (![url.pathExtension isEqualToString:@"mlmodelc"]) return nil;
    _model = [MLModel modelWithContentsOfURL:url error:NULL];
    MLModelDescription *io = _model.modelDescription;
    MLFeatureDescription *imageFeature = io.inputDescriptionsByName[@"image"];
    MLFeatureDescription *depthFeature = io.outputDescriptionsByName[@"depth"];
    if (io.inputDescriptionsByName.count != 1 || io.outputDescriptionsByName.count != 1 ||
        imageFeature.type != MLFeatureTypeImage || depthFeature.type != MLFeatureTypeImage) return nil;
    MLImageConstraint *input = imageFeature.imageConstraint;
    MLImageConstraint *out = depthFeature.imageConstraint;
    if (!input || !out || input.pixelFormatType != kCVPixelFormatType_32BGRA ||
        (out.pixelFormatType != kCVPixelFormatType_OneComponent16Half &&
         out.pixelFormatType != kCVPixelFormatType_OneComponent32Float)) return nil;
    for (MLImageConstraint *image in @[input, out]) {
        if (image.pixelsWide < 1 || image.pixelsHigh < 1 ||
            image.pixelsWide > 2048 || image.pixelsHigh > 2048) return nil;
    }
    if (CVPixelBufferCreate(NULL, input.pixelsWide, input.pixelsHigh, kCVPixelFormatType_32BGRA,
            (__bridge CFDictionaryRef)@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}}, &_input)) return nil;
    _width = w;
    _height = h;
    _far = far;
    _near = near;
    _rgb = [CIContext contextWithOptions:@{kCIContextWorkingColorSpace:NSNull.null, kCIContextCacheIntermediates:@NO}];
    return _rgb ? self : nil;
}

// Native image output may have padded half-float rows. Check the actual
// surface independently of its feature description. Larger values are nearer.
- (BOOL)normalize:(CVPixelBufferRef)depth into:(uint8_t *)mask {
    if (!depth || !mask || CVPixelBufferIsPlanar(depth)) return NO;
    size_t w = CVPixelBufferGetWidth(depth), h = CVPixelBufferGetHeight(depth);
    size_t pitch = CVPixelBufferGetBytesPerRow(depth);
    OSType type = CVPixelBufferGetPixelFormatType(depth);
    bool half = type == kCVPixelFormatType_OneComponent16Half;
    if ((!half && type != kCVPixelFormatType_OneComponent32Float) ||
        !w || !h || w > 2048 || h > 2048 || pitch < w * (half ? 2 : 4) ||
        pitch > CVPixelBufferGetDataSize(depth) / h) return NO;
    if (!_values || _values.length != w * h * sizeof(float))
        _values = [NSMutableData dataWithLength:w*h*sizeof(float)];
    float *p = _values.mutableBytes;
    if (!p || CVPixelBufferLockBaseAddress(depth, kCVPixelBufferLock_ReadOnly)) return NO;
    vImage_Buffer raw = {CVPixelBufferGetBaseAddress(depth), h, w, pitch};
    vImage_Buffer expanded = {p, h, w, w * sizeof(float)};
    bool ok = raw.data && (half ? vImageConvert_Planar16FtoPlanarF(&raw, &expanded, 0) == 0
                               : vImageCopyBuffer(&raw, &expanded, sizeof(float), 0) == 0);
    CVPixelBufferUnlockBaseAddress(depth, kCVPixelBufferLock_ReadOnly);
    if (!ok) return NO;

    float lo = p[0], hi = p[0];
    for (size_t i = 0; i < w*h; ++i) {
        if (!isfinite(p[i])) return NO;
        lo = fminf(lo, p[i]);
        hi = fmaxf(hi, p[i]);
    }
    if (!(hi > lo)) return NO;
    // Normalize the relative prediction per frame. The two focus points
    // bound a linear ramp from background to sharp foreground.
    double step = ((double)hi - lo) / 100.0;
    double base = lo + _far * step;
    double scale = 255.0 / ((_near - _far) * step);
    // Compact in place after the float scan. Every write precedes the next read.
    uint8_t *codes = (uint8_t *)p;
    for (size_t i = 0; i < w*h; ++i)
        codes[i] = (uint8_t)lrint(fmin(255, fmax(0, (p[i] - base) * scale)));
    vImage_Buffer small = {codes, h, w, w};
    vImage_Buffer full = {mask, _height, _width, _width};
    return vImageScale_Planar8(&small, &full, NULL, kvImageNoFlags) == kvImageNoError;
}

- (BOOL)predict:(CVPixelBufferRef)source into:(uint8_t *)mask {
    if (!source || CVPixelBufferGetWidth(source) != _width || CVPixelBufferGetHeight(source) != _height ||
        CVPixelBufferGetPixelFormatType(source) != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) return NO;
    size_t w = CVPixelBufferGetWidth(_input), h = CVPixelBufferGetHeight(_input);
    CIImage *rgb = [CIImage imageWithCVPixelBuffer:source];
    if (!rgb) return NO;
    CIImage *scaled = [rgb imageByApplyingTransform:CGAffineTransformMakeScale((double)w/_width, (double)h/_height)];
    [_rgb render:scaled toCVPixelBuffer:_input];
    MLFeatureValue *image = [MLFeatureValue featureValueWithPixelBuffer:_input];
    if (!image) return NO;
    MLDictionaryFeatureProvider *input = [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{@"image":image} error:NULL];
    if (!input) return NO;
    id<MLFeatureProvider> prediction = [_model predictionFromFeatures:input error:NULL];
    return prediction && [self normalize:[prediction featureValueForName:@"depth"].imageBufferValue into:mask];
}
@end
