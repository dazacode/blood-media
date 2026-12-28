// Synthetic camera buffers only. No device, OBS process or files required.
#import "../native/Camera.h"
#include <assert.h>

static CVPixelBufferRef makeSurface(int w, int h, OSType format) CF_RETURNS_RETAINED {
    NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferMetalCompatibilityKey:@YES};
    CVPixelBufferRef frame = NULL;
    assert(!CVPixelBufferCreate(NULL, w, h, format, (__bridge CFDictionaryRef)attrs, &frame));
    assert(CVPixelBufferGetPlaneCount(frame) == 2);
    return frame;
}

static CVPixelBufferRef makeFrame(int w, int h, int n) CF_RETURNS_RETAINED {
    CVPixelBufferRef frame = makeSurface(w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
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

// Include headroom, footroom and codes without an 8-bit representation.
// A flip alone must preserve all codes and keep UV pairs in component order.
static uint16_t pattern(int depth, BOOL peak, int p, int x, int y) {
    int index = x + y * 71;
    int max = (1 << depth) - 1;
    int value = !p && peak ? (x & 1) * max : index == 0 ? 0 : index == 1 ? max : (index * 317 + 23) & max;
    return (uint16_t)(depth == 10 ? value << 6 : value);
}

static void testFormat(OSType format, int depth, BOOL full, BOOL peak) {
    BMediaCameraOptions options = {.width=34, .height=18, .flip=YES, .peak=peak, .pixelFormat=format};
    BMediaCamera *stream = [[BMediaCamera alloc] initWithOptions:options];
    assert(stream);
    CVPixelBufferRef frame = makeSurface(34, 18, format);
    assert(!CVPixelBufferLockBaseAddress(frame, 0));
    for (int plane = 0; plane < 2; ++plane) {
        uint8_t *ptr = CVPixelBufferGetBaseAddressOfPlane(frame, plane);
        int columns = (int)CVPixelBufferGetWidthOfPlane(frame, plane) * (plane ? 2 : 1);
        int rows = (int)CVPixelBufferGetHeightOfPlane(frame, plane);
        for (int y = 0; y < rows; ++y) {
            for (int x = 0; x < columns; ++x) {
                uint16_t v = pattern(depth, peak, plane, x, y);
                if (depth > 8) ((uint16_t *)ptr)[x] = v;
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
            int columns = (int)CVPixelBufferGetWidthOfPlane(out, plane) * (plane ? 2 : 1);
            int rows = (int)CVPixelBufferGetHeightOfPlane(out, plane);
            for (int y = 0; y < rows; ++y) {
                for (int x = 0; x < columns; ++x) {
                    int ix = plane ? columns - 2 - (x & ~1) + x % 2 : columns - 1 - x;
                    uint16_t expected = pattern(depth, peak, plane, ix, y);
                    if (!plane && peak) {
                        // Alternating extrema have opposite-sign Laplacians.
                        int low = full ? 0 : 16 << (depth - 8);
                        int high = full ? (1 << depth) - 1 : 235 << (depth - 8);
                        expected = (uint16_t)(((ix & 1) ? low : high) << (depth == 10 ? 6 : 0));
                    }
                    uint16_t v = depth > 8 ? ((const uint16_t *)ptr)[x] : ptr[x];
                    if (v != expected)
                        fprintf(stderr, "format=%x plane=%d (%d,%d) got %u, expected %u\n", format, plane, x, y, v, expected);
                    assert(v == expected);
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

// Use partial 16×16 groups and advance chroma by a small delta even
// across a luma cut. Both UV components must obey the luma scene gate.
static void testHistory(OSType format, int depth) {
    BMediaCameraOptions cfg = {.width=34, .height=18, .pixelFormat=format,
                               .denoise=BMediaDenoiseMetal, .strength=50, .threshold=32};
    BMediaCamera *stream = [[BMediaCamera alloc] initWithOptions:cfg];
    assert(stream);
    CVPixelBufferRef frame = makeSurface(34, 18, format);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    const int levels[] = {100,108,108,180,172,176,184};
    int old[3] = {0};
    int unit = 1 << (depth - 8), shift = depth == 10 ? 6 : 0;
    for (int i = 0; i < 7; ++i) {
        int code[] = {levels[i] * unit, (90 + 4 * i) * unit, (170 - 4 * i) * unit};
        // First frame, hard luma step, explicit cut, then a PTS rewind.
        BOOL reset = i == 0 || i == 3 || i == 5 || i == 6;
        for (int k = 0; k < 3; ++k) {
            int d = abs(code[k] - old[k]);
            int a = reset ? 0 : 128 * (32 * unit - d) / (32 * unit);
            old[k] = (code[k] * (256 - a) + old[k] * a + 128) / 256;
        }
        assert(!CVPixelBufferLockBaseAddress(frame, 0));
        for (int p = 0; p < 2; ++p) {
            uint8_t *ptr = CVPixelBufferGetBaseAddressOfPlane(frame,p);
            int columns = (int)CVPixelBufferGetWidthOfPlane(frame,p) * (p ? 2 : 1);
            int rows = (int)CVPixelBufferGetHeightOfPlane(frame,p);
            for (int y = 0; y < rows; ++y) {
                for (int x = 0; x < columns; ++x) {
                    int value = code[p ? 1 + x%2 : 0] << shift;
                    if (depth > 8) ((uint16_t *)ptr)[x] = (uint16_t)value;
                    else ptr[x] = (uint8_t)value;
                }
                ptr += CVPixelBufferGetBytesPerRowOfPlane(frame,p);
            }
        }
        assert(!CVPixelBufferUnlockBaseAddress(frame, 0));
        int expectedY = old[0] << shift, expectedU = old[1] << shift, expectedV = old[2] << shift;
        CMTime tick = CMTimeMake(i == 6 ? 1 : i,60);
        BOOL ok = [stream submit:frame time:tick cut:i == 5 completion:^(CVPixelBufferRef out, CMTime pts) {
            assert(out && CMTimeCompare(pts,tick) == 0);
            assert(!CVPixelBufferLockBaseAddress(out,kCVPixelBufferLock_ReadOnly));
            for (int p = 0; p < 2; ++p) {
                const uint8_t *ptr = CVPixelBufferGetBaseAddressOfPlane(out,p);
                int columns = (int)CVPixelBufferGetWidthOfPlane(out,p) * (p ? 2 : 1);
                int rows = (int)CVPixelBufferGetHeightOfPlane(out,p);
                for (int y = 0; y < rows; ++y) {
                    for (int x = 0; x < columns; ++x) {
                        int value = depth > 8 ? ((const uint16_t *)ptr)[x] : ptr[x];
                        int expected = p ? (x%2 ? expectedV : expectedU) : expectedY;
                        assert(value == expected);
                    }
                    ptr += CVPixelBufferGetBytesPerRowOfPlane(out,p);
                }
            }
            assert(!CVPixelBufferUnlockBaseAddress(out,kCVPixelBufferLock_ReadOnly));
            dispatch_semaphore_signal(done);
        }];
        assert(ok);
        waitFor(done);
    }
    CVPixelBufferRelease(frame);
}

static void testLayout(OSType format, int depth, BOOL full) {
    testFormat(format, depth, full, NO);
    testFormat(format, depth, full, YES);
    testHistory(format, depth);
}

// Pack a synthetic camera row independently of the importer. Width 34
// exercises both stride padding and a short final v210 group.
static void fillCameraInput(CVPixelBufferRef frame, int depth, int tick) {
    const OSType format = CVPixelBufferGetPixelFormatType(frame);
    int w = (int)CVPixelBufferGetWidth(frame), h = (int)CVPixelBufferGetHeight(frame);
    assert(!CVPixelBufferLockBaseAddress(frame, 0));
    for (int j = 0; j < h; ++j) {
        uint16_t y[w], c[2*w];
        for (int x = 0; x < w; ++x) y[x] = pattern(depth, NO, 0, x, j + tick);
        for (int x = 0; x < 2*w; ++x) c[x] = pattern(depth, NO, 1, x, j + tick + 29);
        if (CVPixelBufferIsPlanar(frame)) {
            for (int p = 0; p < 3; ++p) {
                if (p && j >= h/2) continue;
                uint8_t *row = CVPixelBufferGetBaseAddressOfPlane(frame, p);
                row += j * CVPixelBufferGetBytesPerRowOfPlane(frame, p);
                for (int x = 0; x < (p ? w/2 : w); ++x) row[x] = p ? c[2*x+p-1] : y[x];
            }
            continue;
        }
        uint8_t *row = CVPixelBufferGetBaseAddress(frame) + j * CVPixelBufferGetBytesPerRow(frame);
        if (format == 'v210') {
            uint32_t *words = (uint32_t *)row;
            for (int x = 0; x < w; x += 6) {
                *words++ = (c[x] >> 6) | (y[x] << 4) | ((uint32_t)c[x+1] << 14);
                *words++ = (y[x+1] >> 6) | (x+2 < w ? (c[x+2] << 4) | ((uint32_t)y[x+2] << 14) : 0);
                if (x+2 < w) *words++ = (c[x+3] >> 6) | (y[x+3] << 4) | (x+4 < w ? (uint32_t)c[x+4] << 14 : 0);
                if (x+4 < w) *words++ = (y[x+4] >> 6) | (c[x+5] << 4) | ((uint32_t)y[x+5] << 14);
            }
            continue;
        }
        for (int x = 0; x < w; ++x) {
            switch (format) {
                case 'L008': row[x] = y[x]; break;
                case 'L010': ((uint16_t *)row)[x] = y[x]; break;
                case '2vuy': row[2*x] = c[x]; row[2*x+1] = y[x]; break;
                case 'yuvs':
                case 'yuvf': row[2*x] = y[x]; row[2*x+1] = c[x]; break;
                case 'v216': ((uint16_t *)row)[2*x] = c[x]; ((uint16_t *)row)[2*x+1] = y[x]; break;
                case 'v308': row[3*x] = c[2*x+1]; row[3*x+1] = y[x]; row[3*x+2] = c[2*x]; break;
                case 'v410': ((uint32_t *)row)[x] = (c[2*x] >> 4) | (y[x] << 6) | ((uint32_t)c[2*x+1] << 16); break;
                default: assert(0);
            }
        }
    }
    assert(!CVPixelBufferUnlockBaseAddress(frame, 0));
}

static void testCameraInput(OSType input, OSType output, int depth) {
    BMediaCameraOptions cfg = {.width=34, .height=18, .pixelFormat=input, .flip=YES,
                               .denoise=BMediaDenoiseMetal, .strength=75};
    BMediaCamera *stream = [[BMediaCamera alloc] initWithOptions:cfg];
    assert(stream && stream.outputPixelFormat == output);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    for (int tick = 0; tick < 2; ++tick) {
        CVPixelBufferRef frame = NULL;
        assert(!CVPixelBufferCreate(NULL, 34, 18, input, NULL, &frame));
        fillCameraInput(frame, depth, tick);
        if (tick == 0) CVBufferSetAttachment(frame, kCVImageBufferColorPrimariesKey,
                                            kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        assert([stream submit:frame time:CMTimeMake(tick,60) cut:YES completion:^(CVPixelBufferRef out, CMTime time) {
            assert(out && CVPixelBufferGetPixelFormatType(out) == output && CVPixelBufferGetIOSurface(out));
            assert(CVBufferHasAttachment(out, kCVImageBufferColorPrimariesKey) == (tick == 0));
            assert(!CVPixelBufferLockBaseAddress(out, kCVPixelBufferLock_ReadOnly));
            for (int p = 0; p < 2; ++p) {
                const uint8_t *ptr = CVPixelBufferGetBaseAddressOfPlane(out,p);
                int columns = (int)CVPixelBufferGetWidthOfPlane(out,p) * (p ? 2 : 1);
                int rows = (int)CVPixelBufferGetHeightOfPlane(out,p);
                assert(columns == (p && (input == 'v308' || input == 'v410') ? 68 : 34));
                assert(rows == (p && (output == '420v' || output == '420f' || output == 'xf20') ? 9 : 18));
                for (int y = 0; y < rows; ++y) {
                    for (int x = 0; x < columns; ++x) {
                        int ix = p ? columns - 2 - (x & ~1) + x%2 : columns - 1 - x;
                        int expected = p && (input == 'L008' || input == 'L010') ? (depth == 8 ? 128 : 32768) :
                                       pattern(depth, NO, p, ix, y + tick + 29*p);
                        int value = depth > 8 ? ((const uint16_t *)ptr)[x] : ptr[x];
                        if (value != expected)
                            fprintf(stderr, "input=%x plane=%d (%d,%d) got %d, expected %d\n", input, p, x, y, value, expected);
                        assert(value == expected);
                    }
                    ptr += CVPixelBufferGetBytesPerRowOfPlane(out,p);
                }
            }
            assert(!CVPixelBufferUnlockBaseAddress(out, kCVPixelBufferLock_ReadOnly));
            dispatch_semaphore_signal(done);
        }]);
        CVPixelBufferRelease(frame);
        waitFor(done);
    }
}

static void testTemporal(BOOL planar) {
    BMediaCameraOptions cfg = {.width=1280, .height=720, .pixelFormat=planar ? 'y420' : 0,
                               .denoise=BMediaDenoiseVideoToolbox, .strength=75, .clarityQ10=192, .peak=15, .flip=YES};
    BMediaCamera *stream = [[BMediaCamera alloc] initWithOptions:cfg];
    if (!stream) {
        puts("SKIP VideoToolbox temporal configuration unavailable");
        return;
    }
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    for (int i = 0; i < 6; ++i) {
        CVPixelBufferRef f = NULL;
        if (planar) {
            assert(!CVPixelBufferCreate(NULL, 1280, 720, 'y420', NULL, &f));
            fillCameraInput(f, 8, i);
            CVBufferSetAttachment(f, kCVImageBufferColorPrimariesKey,
                                  kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        } else f = makeFrame(1280, 720, i);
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
    printf("PASS %s temporal + detail, discontinuity and timestamp reset\n", planar ? "y420" : "420v");
}

int main(void) {
    @autoreleasepool {
        testBoundedDetail();
        puts("PASS async NV12, ordered timestamps, flipped Y/UV, attachments, queue and pool limits");
        BMediaCameraOptions unsupported = {.width=32, .height=18, .flip=YES, .pixelFormat=kCVPixelFormatType_32BGRA};
        assert(![[BMediaCamera alloc] initWithOptions:unsupported]);
        unsupported.pixelFormat = 0;
        unsupported.denoise = (BMediaDenoise)3;
        assert(![[BMediaCamera alloc] initWithOptions:unsupported]);
        unsupported.denoise = BMediaDenoiseVideoToolbox;
        unsupported.threshold = 16;
        assert(![[BMediaCamera alloc] initWithOptions:unsupported]);
        unsupported.denoise = BMediaDenoiseOff;
        unsupported.threshold = 0;
        unsupported.strength = 25;
        assert(![[BMediaCamera alloc] initWithOptions:unsupported]);
        testLayout(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 8, NO);
        testLayout(kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, 8, NO);
        testLayout(kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, 8, NO);
        testLayout(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, 8, YES);
        testLayout(kCVPixelFormatType_422YpCbCr8BiPlanarFullRange, 8, YES);
        testLayout(kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, 8, YES);
        testLayout(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, 10, NO);
        testLayout(kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, 10, NO);
        testLayout(kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, 10, NO);
        testLayout(kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, 10, YES);
        testLayout(kCVPixelFormatType_422YpCbCr10BiPlanarFullRange, 10, YES);
        testLayout(kCVPixelFormatType_444YpCbCr10BiPlanarFullRange, 10, YES);
        testLayout(kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange, 16, NO);
        testLayout(kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange, 16, NO);
        puts("PASS direct 420/422/444 at 8/10/16 bits, both ranges, flip, peaking, Y/UV history and resets");
        testCameraInput('y420', '420v', 8);
        testCameraInput('f420', '420f', 8);
        testCameraInput('2vuy', '422v', 8);
        testCameraInput('yuvs', '422v', 8);
        testCameraInput('yuvf', '422f', 8);
        testCameraInput('v216', 'sv22', 16);
        testCameraInput('v210', 'x422', 10);
        testCameraInput('v308', '444v', 8);
        testCameraInput('v410', 'x444', 10);
        testCameraInput('L008', '420f', 8);
        testCameraInput('L010', 'xf20', 10);
        puts("PASS planar, packed and monochrome input, range, word packing, attachments and output codes");
        testTemporal(NO);
        testTemporal(YES);
    }
    return 0;
}
