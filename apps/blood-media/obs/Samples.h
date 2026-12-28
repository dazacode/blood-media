// OBS raw callbacks own their pointers only until the callback returns.
// Keep the conversion to renderer-owned samples isolated from libobs.
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>

typedef struct {
    uint32_t width, height, fpsNum, fpsDen;
    bool pq;
    CVPixelBufferPoolRef pool;
    CMAudioFormatDescriptionRef audio;
} BMSamples;

bool BMPrepare(BMSamples *s, uint32_t w, uint32_t h, uint32_t num, uint32_t den, bool pq);
void BMRelease(BMSamples *s);

/// Anchor both streams to the first available sample on the shared OBS timeline.
void BMPrime(AVSampleBufferRenderSynchronizer *clock, CMSampleBufferRef first);

/// The renderer's refill hint and the presentation deadline bound live video input.
bool BMReady(AVSampleBufferVideoRenderer *renderer, AVSampleBufferRenderSynchronizer *clock, uint64_t ns);

CMSampleBufferRef BMVideo(BMSamples *s, const uint8_t *y, size_t sy, const uint8_t *uv, size_t sc,
                          uint64_t ns) CF_RETURNS_RETAINED;
CMSampleBufferRef BMAudio(BMSamples *s, const void *pcm, uint32_t frames, uint64_t ns) CF_RETURNS_RETAINED;
