// Exercise the plugin's real render queue at wall clock speed. The layer
// stays offscreen and no audio device, AirPlay route or OBS profile is used.
#import "Samples.h"
#include <assert.h>
#include <stdio.h>

static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC); }

static void waitForTick(uint64_t target) {
    uint64_t t;
    while ((t = now()) < target)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:(target - t) * 1e-9]];
}

static void clockedVideo(bool pq) {
    enum { w = 3840, h = 2160, hz = 60, count = hz * 10 };
    size_t stride = w * (pq ? 2 : 1);
    uint8_t *y = malloc(stride * h), *uv = malloc(stride * h / 2);
    assert(y && uv);
    if (pq) {
        for (int i = 0; i < w*h; i++) ((uint16_t *)y)[i] = 100 << 6;
        for (int i = 0; i < w*h/2; i++) ((uint16_t *)uv)[i] = 512 << 6;
    } else {
        memset(y, 50, stride * h);
        memset(uv, 128, stride * h/2);
    }
    BMSamples samples = {0};
    assert(BMPrepare(&samples, w, h, hz, 1, pq));
    AVSampleBufferRenderSynchronizer *sync = [AVSampleBufferRenderSynchronizer new];
    AVSampleBufferDisplayLayer *layer = [AVSampleBufferDisplayLayer layer];
    layer.frame = CGRectMake(0, 0, w, h);
    AVSampleBufferVideoRenderer *video = layer.sampleBufferRenderer;
    [sync addRenderer:video];
    int queued = 0, blocked = 0, exhausted = 0;
    uint64_t start = now();
    for (int i = 0; i < count; ++i) @autoreleasepool {
        uint64_t pts = start + (uint64_t)i * NSEC_PER_SEC / hz;
        waitForTick(pts);
        if (!video.readyForMoreMediaData) { ++blocked; continue; }
        if (pq) ((uint16_t *)y)[0] = (64 + i) << 6;
        else y[0] = (uint8_t)(16 + i % 220);
        CMSampleBufferRef v = BMVideo(&samples, y, stride, uv, stride, pts);
        if (!v) { ++exhausted; continue; }
        if (queued == 0) BMPrime(sync, v);
        [video enqueueSampleBuffer:v];
        CFRelease(v);
        ++queued;
        assert(video.status != AVQueuedSampleBufferRenderingStatusFailed);
    }
    waitForTick(now() + NSEC_PER_SEC / 4);
    double elapsed = CMTimeGetSeconds(sync.currentTime) - start * 1e-9;
    printf("3840x2160 %s 60 Hz: %d/%d enqueued, %d renderer stalls, %d pool stalls, %.3f s media clock\n",
           pq ? "P010 PQ" : "NV12 SDR", queued, count, blocked, exhausted, elapsed);
    fflush(stdout);
    assert(video.status == AVQueuedSampleBufferRenderingStatusRendering);
    if (@available(macOS 14.4, *)) assert(layer.readyForDisplay);
    assert(elapsed >= (double)count / hz);
    // Allow occasional scheduling hiccups on shared machines. A long
    // initial lead keeps the queue full for most ticks at this frame rate.
    assert(queued >= count * 99 / 100);
    [sync setRate:0 time:kCMTimeInvalid];
    [video flush];
    BMRelease(&samples);
    free(y);
    free(uv);
}

int main(void) {
    @autoreleasepool { clockedVideo(false); }
    @autoreleasepool { clockedVideo(true); }
    return 0;
}
