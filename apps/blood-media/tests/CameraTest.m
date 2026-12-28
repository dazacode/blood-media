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

// Include code values without an 8-bit representation and the very ends of
// the full-range signal. Compare both components of every mirrored UV pair.
static uint16_t pattern(BOOL ten, BOOL full, int p, int x, int y) {
    int bottom = full ? 0 : (ten ? 64 : 16);
    int top = full ? (ten ? 1023 : 255) : (ten ? 940 : 235);
    int num = x + y * 34;
    int value = p ? 91 + (num * 7) % 139 : num == 0 ? bottom : num == 1 ? top : bottom + num % (top - bottom + 1);
    return ten ? (uint16_t)(value << 6) : (uint16_t)value;
}

static void testFormat(OSType format, BOOL ten, BOOL full) {
    BMediaCameraOptions options = {.width=34, .height=18, .flip=YES, .pixelFormat=format};
    BMediaCamera *stream = [[BMediaCamera alloc] initWithOptions:options];
    assert(stream);
    CVPixelBufferRef frame = NULL;
    NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES};
    assert(!CVPixelBufferCreate(NULL, 34, 18, format, (__bridge CFDictionaryRef)attrs, &frame));
    assert(!CVPixelBufferLockBaseAddress(frame, 0));
    for (int plane = 0; plane < 2; ++plane) {
        uint8_t *ptr = CVPixelBufferGetBaseAddressOfPlane(frame, plane);
        for (int y = 0; y < (plane ? 9 : 18); ++y) {
            for (int x = 0; x < 34; ++x) {
                uint16_t v = pattern(ten, full, plane, x, y);
                if (ten) ((uint16_t *)ptr)[x] = v;
                else ptr[x] = (uint8_t)v;
            }
            ptr += CVPixelBufferGetBytesPerRowOfPlane(frame, plane);
        }
    }
    assert(!CVPixelBufferUnlockBaseAddress(frame, 0));
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    BOOL ok = [stream submit:frame time:CMTimeMake(0,60) cut:NO completion:^(CVPixelBufferRef out, CMTime time) {
        assert(out && CVPixelBufferGetPixelFormatType(out) == format);
        assert(!CVPixelBufferLockBaseAddress(out, kCVPixelBufferLock_ReadOnly));
        for (int plane = 0; plane < 2; ++plane) {
            const uint8_t *ptr = CVPixelBufferGetBaseAddressOfPlane(out, plane);
            for (int y = 0; y < (plane ? 9 : 18); ++y) {
                for (int x = 0; x < 34; ++x) {
                    int ix = plane ? ((16 - x/2) * 2 + x % 2) : 33 - x;
                    uint16_t v = ten ? ((const uint16_t *)ptr)[x] : ptr[x];
                    if (v != pattern(ten, full, plane, ix, y))
                        fprintf(stderr, "format=%x plane=%d (%d,%d) got %u, expected %u\n", format, plane, x, y,
                                v, pattern(ten, full, plane, ix, y));
                    assert(v == pattern(ten, full, plane, ix, y));
                }
                ptr += CVPixelBufferGetBytesPerRowOfPlane(out, plane);
            }
        }
        assert(!CVPixelBufferUnlockBaseAddress(out, kCVPixelBufferLock_ReadOnly));
        dispatch_semaphore_signal(done);
    }];
    assert(ok);
    CVPixelBufferRelease(frame);
    waitFor(done);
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
        testFormat(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, NO, NO);
        testFormat(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, NO, YES);
        testFormat(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, YES, NO);
        testFormat(kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, YES, YES);
        puts("PASS pixel-exact native video and full range Y + UV for NV12 and P010");
        testTemporal();
    }
    return 0;
}
