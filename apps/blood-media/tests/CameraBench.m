// Offline 2160p burst test with two ticks in flight. It measures only
// the callback adapter between submission and completion, excluding I/O.
#import "../native/Camera.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

enum { width = 3840, height = 2160, frames = 120 };

static CVPixelBufferRef pattern(OSType format, int phase) CF_RETURNS_RETAINED {
    NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES};
    CVPixelBufferRef src = NULL;
    assert(!CVPixelBufferCreate(NULL, width, height, format, (__bridge CFDictionaryRef)attrs, &src));
    assert(!CVPixelBufferLockBaseAddress(src, 0));
    for (int p = 0; p < 2; ++p) {
        uint8_t *ptr = CVPixelBufferGetBaseAddressOfPlane(src,p);
        for (int y = 0; y < (p ? height/2 : height); ++y) {
            for (int x = 0; x < width; ++x) {
                int base = p ? ((x & 1) ? 130 : 126) : (x < width/2 ? 45 : 196);
                int code = p ? base : base + (x/32 + y/32*5 + phase) % 17 - 8;
                if (format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) ptr[x] = (uint8_t)code;
                else ((uint16_t *)ptr)[x] = (uint16_t)((code << 8) | ((x % 4) << 6));
            }
            ptr += CVPixelBufferGetBytesPerRowOfPlane(src,p);
        }
    }
    assert(!CVPixelBufferUnlockBaseAddress(src, 0));
    return src;
}

static int compare(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static void measure(OSType format, BMediaDenoise mode) {
    BMediaCameraOptions options = {.width=width, .height=height, .pixelFormat=format, .denoise=mode,
        .strength=70, .threshold=mode == BMediaDenoiseMetal ? 48 : 0, .clarityQ10=128, .flip=YES};
    BMediaCamera *stream = [[BMediaCamera alloc] initWithOptions:options];
    const char *engine = mode == BMediaDenoiseMetal ? "Metal" : "VideoToolbox";
    const char *layout = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? "420v" : "x420";
    if (!stream) {
        printf("SKIP %s %s unavailable\n",layout,engine);
        return;
    }
    CVPixelBufferRef input[] = {pattern(format,0), pattern(format,9), pattern(format,3)};
    double samples[frames];
    double *ms = samples;
    dispatch_semaphore_t capacity = dispatch_semaphore_create(2);
    dispatch_semaphore_t drained = dispatch_semaphore_create(0);
    __block int delivered = 0;
    uint64_t start = now();
    for (int i = 0; i < frames; ++i) {
        assert(!dispatch_semaphore_wait(capacity, dispatch_time(DISPATCH_TIME_NOW, 10*NSEC_PER_SEC)));
        uint64_t sent = now();
        CMTime tick = CMTimeMake(i,60);
        BOOL ok = [stream submit:input[i%3] time:tick cut:i == 61 completion:^(CVPixelBufferRef out, CMTime pts) {
            assert(out && CVPixelBufferGetIOSurface(out) && CVPixelBufferGetPixelFormatType(out) == format);
            assert(delivered == i && CMTimeCompare(pts,tick) == 0);
            if (i == 0 || i == 61 || i == frames - 1) {
                assert(!CVPixelBufferLockBaseAddress(out,kCVPixelBufferLock_ReadOnly));
                const uint8_t *row = CVPixelBufferGetBaseAddressOfPlane(out,0);
                int unit = CVPixelBufferGetPixelFormatType(out) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 1 : 2;
                assert(row[65*unit-1] > 160 && row[(width-63)*unit-1] < 80);
                assert(!CVPixelBufferUnlockBaseAddress(out,kCVPixelBufferLock_ReadOnly));
            }
            ms[i] = (now() - sent) / 1e6;
            ++delivered;
            dispatch_semaphore_signal(capacity);
            if (delivered == frames) dispatch_semaphore_signal(drained);
        }];
        assert(ok);
    }
    assert(!dispatch_semaphore_wait(drained, dispatch_time(DISPATCH_TIME_NOW, 10*NSEC_PER_SEC)));
    double seconds = (now() - start) / 1e9;
    assert(delivered == frames);
    qsort(samples, frames, sizeof(double), compare);
    printf("%s %s + detail and flip, %d ordered, %.1f frames/s, median %.2f ms, p95 %.2f ms\n",
           layout, engine, frames, frames/seconds, samples[frames/2-1], samples[frames*95/100-1]);
    for (int i = 0; i < 3; ++i) CVPixelBufferRelease(input[i]);
}

int main(void) {
    OSType layouts[] = {kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange};
    for (unsigned i = 0; i < 2; ++i) {
        @autoreleasepool { measure(layouts[i], BMediaDenoiseMetal); }
        @autoreleasepool { measure(layouts[i], BMediaDenoiseVideoToolbox); }
    }
    return 0;
}
