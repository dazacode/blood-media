// Headless offline vectors. No window, capture device, audio route or network.
#import "Samples.h"
#include <assert.h>

static void video(bool pq, uint32_t width, uint32_t height) {
    BMSamples s = {0};
    assert(BMPrepare(&s, width, height, 60000, 1001, pq));
    size_t row = width * (pq ? 2 : 1), sy = row + 23, sc = row + 51;
    uint8_t *y = malloc(sy * height), *uv = malloc(sc * height / 2);
    memset(y, 0x53, height * sy);
    memset(uv, 0x84, height / 2 * sc);
    y[sy * (height - 1) + row - 1] = 0xda;
    uv[sc * (height / 2 - 1) + row - 1] = 0xa6;
    assert(!BMVideo(&s, y, row - 1, uv, sc, 0));
    assert(!BMVideo(&s, y, sy, uv, row - 1, 0));
    assert(!BMVideo(&s, y, sy, uv, sc, UINT64_MAX));
    const uint64_t ns = 4455000123456;
    CMSampleBufferRef sample = BMVideo(&s, y, sy, uv, sc, ns);
    free(y);
    free(uv);
    assert(sample && CMSampleBufferDataIsReady(sample));
    assert(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), CMTimeMake(ns, NSEC_PER_SEC)) == 0);
    assert(CMTimeCompare(CMSampleBufferGetDuration(sample), CMTimeMake(1001, 60000)) == 0);
    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sample);
    assert(CVPixelBufferGetWidth(pb) == width && CVPixelBufferGetHeight(pb) == height);
    assert(CVPixelBufferGetPixelFormatType(pb) == (pq ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                                                      : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange));
    assert(CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) == 0);
    for (int i = 0; i < 2; ++i) {
        size_t n = height >> i;
        size_t line = CVPixelBufferGetBytesPerRowOfPlane(pb, i);
        uint8_t *ptr = CVPixelBufferGetBaseAddressOfPlane(pb, i);
        assert(ptr && ptr[0] == (i ? 0x84 : 0x53));
        assert(ptr[(n - 1) * line + row - 1] == (i ? 0xa6 : 0xda));
    }
    assert(!CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly));
    CFTypeRef tf = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, NULL);
    assert(tf && CFEqual(tf, pq ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ :
                                  kCVImageBufferTransferFunction_ITU_R_709_2));
    CFRelease(tf);
    CFTypeRef primaries = CVBufferCopyAttachment(pb, kCVImageBufferColorPrimariesKey, NULL);
    CFTypeRef matrix = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, NULL);
    assert(primaries && CFEqual(primaries, pq ? kCVImageBufferColorPrimaries_ITU_R_2020 :
                                                kCVImageBufferColorPrimaries_ITU_R_709_2));
    assert(matrix && CFEqual(matrix, pq ? kCVImageBufferYCbCrMatrix_ITU_R_2020 :
                                         kCVImageBufferYCbCrMatrix_ITU_R_709_2));
    CFRelease(primaries);
    CFRelease(matrix);
    BMRelease(&s);
    assert(CMSampleBufferIsValid(sample));
    CFRelease(sample);
}

// Simulate a stalled receiver without invoking a display or network API.
// Hold the entire pool, return a single lease, then resume at the new PTS.
static void stall(void) {
    BMSamples s = {0};
    assert(BMPrepare(&s, 32, 18, 60, 1, false));
    uint8_t y[32 * 18] = {0}, uv[32 * 9] = {0};
    CMSampleBufferRef held[8];
    for (size_t i = 0; i < 8; i++) {
        held[i] = BMVideo(&s, y, 32, uv, 32, i * 16666667);
        assert(held[i] && CMSampleBufferIsValid(held[i]));
    }
    assert(!BMVideo(&s, y, 32, uv, 32, 8 * 16666667));
    CFRelease(held[0]);
    uint64_t resume = 9 * 16666667;
    held[0] = BMVideo(&s, y, 32, uv, 32, resume);
    assert(held[0] && CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(held[0]),
                                      CMTimeMake(resume, NSEC_PER_SEC)) == 0);
    BMRelease(&s);
    for (size_t i = 0; i < 8; i++) CFRelease(held[i]);
}

int main(void) {
    @autoreleasepool {
        BMSamples s = {0};
        assert(!BMPrepare(&s, 0, 0, 60, 1, false));
        assert(!BMPrepare(&s, 3840, 2160, 61, 1, true));
        assert(!BMPrepare(&s, 4095, 2160, 60, 1, false));
        assert(!BMPrepare(&s, 3840, 2160, 60, 0, true));
        stall();
        video(false, 320, 180);
        video(true, 3840, 2160);
        assert(BMPrepare(&s, 160, 90, 30, 1, false));
        float input[64] = {1, -1, .25, -.25};
        assert(!BMAudio(&s, input, 0, 0));
        assert(!BMAudio(&s, input, 48001, 0));
        CMSampleBufferRef a = BMAudio(&s, input, 32, 1000000000);
        assert(a && CMSampleBufferGetNumSamples(a) == 32);
        assert(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(a), CMTimeMake(1, 1)) == 0);
        assert(CMTimeCompare(CMSampleBufferGetDuration(a), CMTimeMake(32, 48000)) == 0);
        input[0] = 0;
        float pair[2] = {0};
        assert(!CMBlockBufferCopyDataBytes(CMSampleBufferGetDataBuffer(a), 0, sizeof pair, pair));
        assert(pair[0] == 1 && pair[1] == -1);
        CFRelease(a);
        BMRelease(&s);
        BMRelease(&s);
        puts("OBS sample tests passed for SDR, 2160p59.94 PQ, bounded stalls, timing, plane copies and stereo PCM");
    }
}
