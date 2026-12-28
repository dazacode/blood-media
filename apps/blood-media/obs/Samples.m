#import "Samples.h"

void BMPrime(AVSampleBufferRenderSynchronizer *clock, CMSampleBufferRef first) {
    // At 60 Hz a 100 ms preroll needs six queued frames before playback
    // even starts. A renderer can stop requesting samples sooner than that.
    // Lead by two 60 Hz video ticks on the shared audio/video timeline.
    CMTime host = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTimeMake(1, 30));
    [clock setRate:1 time:CMSampleBufferGetPresentationTimeStamp(first) atHostTime:host];
}

void BMRelease(BMSamples *s) {
    if (s->pool) CVPixelBufferPoolRelease(s->pool);
    if (s->audio) CFRelease(s->audio);
    *s = (BMSamples){0};
}

bool BMPrepare(BMSamples *s, uint32_t w, uint32_t h, uint32_t num, uint32_t den, bool pq) {
    if (!s || !w || !h || w > 4096 || h > 2160 || ((w | h) & 1) ||
        !den || !num || num > INT32_MAX || num > (uint64_t)den * 60) return false;
    OSType fmt = pq ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                    : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    NSDictionary *attributes = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(fmt),
        (id)kCVPixelBufferWidthKey: @(w), (id)kCVPixelBufferHeightKey: @(h),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };
    *s = (BMSamples){ .width = w, .height = h, .fpsNum = num, .fpsDen = den, .pq = pq };
    if (CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attributes, &s->pool)) return false;
    AudioStreamBasicDescription asbd = {
        .mSampleRate = 48000, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket = 8, .mFramesPerPacket = 1, .mBytesPerFrame = 8,
        .mChannelsPerFrame = 2, .mBitsPerChannel = 32
    };
    if (CMAudioFormatDescriptionCreate(NULL, &asbd, 0, NULL, 0, NULL, NULL, &s->audio)) {
        BMRelease(s);
        return false;
    }
    return true;
}

static void colorTags(CVPixelBufferRef buf, bool pq) {
    CVBufferSetAttachment(buf, kCVImageBufferColorPrimariesKey,
        pq ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2,
        kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buf, kCVImageBufferTransferFunctionKey,
        pq ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_709_2,
        kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buf, kCVImageBufferYCbCrMatrixKey,
        pq ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        kCVAttachmentMode_ShouldPropagate);
}

CMSampleBufferRef BMVideo(BMSamples *s, const uint8_t *y, size_t sy, const uint8_t *uv, size_t sc,
                          uint64_t ns) {
    if (!s || !s->pool || !y || !uv || ns > INT64_MAX) return NULL;
    size_t row = (size_t)s->width * (s->pq ? 2 : 1);
    if (sy < row || sc < row || sy > SIZE_MAX / s->height || sc > SIZE_MAX / s->height) return NULL;
    CVPixelBufferRef buf = NULL;
    // Prevent a stalled receiver from consuming unbounded IOSurface storage.
    NSDictionary *bound = @{(id)kCVPixelBufferPoolAllocationThresholdKey: @8};
    if (CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(NULL, s->pool,
        (__bridge CFDictionaryRef)bound, &buf)) return NULL;
    CMSampleBufferRef sample = NULL;
    if (CVPixelBufferLockBaseAddress(buf, 0) == kCVReturnSuccess) {
        bool ok = CVPixelBufferGetPlaneCount(buf) == 2;
        for (int i = 0; ok && i < 2; ++i) {
            size_t height = i ? s->height / 2 : s->height;
            size_t stride = CVPixelBufferGetBytesPerRowOfPlane(buf, i);
            uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(buf, i);
            ok = base && stride >= row && CVPixelBufferGetHeightOfPlane(buf, i) >= height;
            if (ok) for (size_t r = 0; r < height; ++r)
                memcpy(base + r * stride, i ? uv + r * sc : y + r * sy, row);
        }
        if (CVPixelBufferUnlockBaseAddress(buf, 0)) ok = false;
        if (ok) {
            colorTags(buf, s->pq);
            CMVideoFormatDescriptionRef format = NULL;
            if (!CMVideoFormatDescriptionCreateForImageBuffer(NULL, buf, &format)) {
                CMSampleTimingInfo timing = {
                    CMTimeMake(s->fpsDen, s->fpsNum), CMTimeMake(ns, NSEC_PER_SEC), kCMTimeInvalid
                };
                CMSampleBufferCreateReadyWithImageBuffer(NULL, buf, format, &timing, &sample);
                CFRelease(format);
            }
        }
    }
    CVPixelBufferRelease(buf);
    return sample;
}

CMSampleBufferRef BMAudio(BMSamples *s, const void *pcm, uint32_t frames, uint64_t ns) {
    if (!s || !s->audio || !pcm || !frames || frames > 48000 || ns > INT64_MAX) return NULL;
    size_t bytes = (size_t)frames * 8;
    CMBlockBufferRef block = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(NULL, NULL, bytes, NULL, NULL, 0, bytes,
                                           kCMBlockBufferAssureMemoryNowFlag, &block)) return NULL;
    CMSampleBufferRef sample = NULL;
    if (!CMBlockBufferReplaceDataBytes(pcm, block, 0, bytes))
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(NULL, block, s->audio, frames,
            CMTimeMake(ns, NSEC_PER_SEC), NULL, &sample);
    CFRelease(block);
    return sample;
}
