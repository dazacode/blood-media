// Synthetic 420v camera buffers only. No device, OBS process or files required.
#import "../native/Camera.h"
#include <assert.h>

static CVPixelBufferRef makeFrame(int w, int h, int n) CF_RETURNS_RETAINED {
    NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES};
    CVPixelBufferRef frame = NULL;
    assert(!CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                               (__bridge CFDictionaryRef)attrs, &frame));
    CVBufferSetAttachment(frame, kCVImageBufferColorPrimariesKey,
                          kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    assert(!CVPixelBufferLockBaseAddress(frame, 0));
    for (int plane = 0; plane < 2; ++plane) {
        uint8_t *p = CVPixelBufferGetBaseAddressOfPlane(frame, plane);
        for (int y = 0; y < (plane ? h / 2 : h); ++y) {
            for (int x = 0; x < w; ++x)
                p[x] = plane ? ((x & 1) ? 192 - x / 2 % 33 : 64 + x / 2 % 33) : 24 + (x + y + n) % 200;
            p += CVPixelBufferGetBytesPerRowOfPlane(frame, plane);
        }
    }
    assert(!CVPixelBufferUnlockBaseAddress(frame, 0));
    return frame;
}

static void checkFlip(CVPixelBufferRef out, int n) {
    assert(out && CVPixelBufferGetIOSurface(out));
    assert(CVPixelBufferGetPixelFormatType(out) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    assert(CVBufferHasAttachment(out, kCVImageBufferColorPrimariesKey));
    assert(!CVPixelBufferLockBaseAddress(out, kCVPixelBufferLock_ReadOnly));
    for (int plane = 0; plane < 2; ++plane) {
        const uint8_t *p = CVPixelBufferGetBaseAddressOfPlane(out, plane);
        for (int y = 0; y < (plane ? 9 : 18); ++y) {
            for (int x = 0; x < 34; ++x) {
                int pair = 16 - x / 2;
                assert(p[x] == (plane ? ((x & 1) ? 192 - pair : 64 + pair) : 24 + 33 - x + y + n));
            }
            p += CVPixelBufferGetBytesPerRowOfPlane(out, plane);
        }
    }
    assert(!CVPixelBufferUnlockBaseAddress(out, kCVPixelBufferLock_ReadOnly));
}

static void waitFor(dispatch_semaphore_t sem) {
    assert(!dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)));
}

static void testBoundedDetail(void) {
    BMediaCameraOptions options = {.width=34, .height=18, .flip=YES};
    BMediaCamera *stream = [[BMediaCamera alloc] initWithOptions:options];
    assert(stream);
    dispatch_semaphore_t gate = dispatch_semaphore_create(0);
    dispatch_semaphore_t entered = dispatch_semaphore_create(0);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block int completed = 0;
    BMediaCameraCompletion check = ^(CVPixelBufferRef out, CMTime pts) {
        int n = completed++;
        assert(n < 3 && pts.value == n + 1 && pts.timescale == 60);
        if (!n) { dispatch_semaphore_signal(entered); waitFor(gate); }
        checkFlip(out, n);
        dispatch_semaphore_signal(done);
    };
    CVPixelBufferRef wrong = makeFrame(32, 18, 0);
    assert(![stream submit:wrong time:CMTimeMake(1,60) cut:NO completion:check]);
    CVPixelBufferRelease(wrong);
    for (int i = 0; i < 4; ++i) {
        CVPixelBufferRef f = makeFrame(34, 18, i);
        assert(![stream submit:f time:kCMTimeInvalid cut:NO completion:check]);
        assert([stream submit:f time:CMTimeMake(i + 1,60) cut:NO completion:check] == (i < 3));
        CVPixelBufferRelease(f);
        if (!i) waitFor(entered);
    }
    dispatch_semaphore_signal(gate);
    for (int i = 0; i < 3; ++i) waitFor(done);
    assert(completed == 3);

    // When clients retain too many surfaces, the pool must refuse allocation
    // and a later tick must recover after the leases are returned.
    NSMutableArray *held = [NSMutableArray array];
    for (int i = 0; i < 8; ++i) {
        CVPixelBufferRef f = makeFrame(34, 18, i);
        BOOL accepted = [stream submit:f time:CMTimeMake(4 + i,60) cut:NO completion:^(CVPixelBufferRef out, CMTime pts) {
            if (i == 6) {
                assert(!out);
                [held removeAllObjects];
            } else {
                checkFlip(out, i);
                [held addObject:(__bridge id)out];
            }
            dispatch_semaphore_signal(done);
        }];
        assert(accepted);
        CVPixelBufferRelease(f);
        waitFor(done);
    }
}

static void testTemporal(void) {
    BMediaCameraOptions cfg = {.width=1280, .height=720, .denoise=YES, .strength=75, .clarityQ10=192, .peak=15, .flip=YES};
    BMediaCamera *stream = [[BMediaCamera alloc] initWithOptions:cfg];
    if (!stream) {
        puts("SKIP VideoToolbox temporal configuration unavailable");
        return;
    }
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    for (int i = 0; i < 6; ++i) {
        CVPixelBufferRef f = makeFrame(1280, 720, i);
        BOOL accepted = [stream submit:f time:CMTimeMake(i % 4,60) cut:i == 2 completion:^(CVPixelBufferRef out, CMTime pts) {
            assert(out && CVPixelBufferGetWidth(out) == 1280 && CVPixelBufferGetHeight(out) == 720);
            assert(CVPixelBufferGetIOSurface(out) && CVBufferHasAttachment(out, kCVImageBufferColorPrimariesKey));
            assert(CMTimeCompare(pts, CMTimeMake(i % 4,60)) == 0);
            dispatch_semaphore_signal(done);
        }];
        assert(accepted);
        CVPixelBufferRelease(f);
        waitFor(done);
    }
    puts("PASS temporal + detail, discontinuity and timestamp reset");
}

int main(void) {
    @autoreleasepool {
        testBoundedDetail();
        puts("PASS async NV12, ordered timestamps, flipped Y/UV, attachments, queue and pool limits");
        testTemporal();
    }
    return 0;
}
