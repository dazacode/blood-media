// A few capture devices expose a single plane of packed codes or separate
// U and V planes. Repack those once on the camera worker. The Metal path
// continues to see a two-plane IOSurface. No RGB round trip or resampling.
#pragma once
#import <CoreVideo/CoreVideo.h>
#include <string.h>

// Direct formats take the IOSurface path without locking either plane.
static OSType cameraSurface(OSType format) {
    switch (format) {
        case kCVPixelFormatType_420YpCbCr8Planar:          return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        case kCVPixelFormatType_420YpCbCr8PlanarFullRange:
        case kCVPixelFormatType_OneComponent8:             return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
        case kCVPixelFormatType_OneComponent10:            return kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
        case kCVPixelFormatType_422YpCbCr8:
        case kCVPixelFormatType_422YpCbCr8_yuvs:           return kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange;
        case kCVPixelFormatType_422YpCbCr8FullRange:       return kCVPixelFormatType_422YpCbCr8BiPlanarFullRange;
        case kCVPixelFormatType_422YpCbCr10:               return kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange;
        case kCVPixelFormatType_422YpCbCr16:               return kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange;
        case kCVPixelFormatType_444YpCbCr8:                return kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange;
        case kCVPixelFormatType_444YpCbCr10:               return kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange;
        default: return planeCodes(format).bits ? format : 0;
    }
}

static bool cameraPlanar(OSType format) {
    return format == kCVPixelFormatType_420YpCbCr8Planar || format == kCVPixelFormatType_420YpCbCr8PlanarFullRange;
}

// Core Video source rows can include padding and need not be word-aligned.
// See Apple TN2162 for the component order of the packed QuickTime layouts.
static bool importCameraRows(CVPixelBufferRef src, CVPixelBufferRef dst) {
    size_t w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src);
    OSType kind = CVPixelBufferGetPixelFormatType(src);
    size_t word = planeCodes(CVPixelBufferGetPixelFormatType(dst)).bits > 8 ? 2 : 1;
    uint8_t *luma = CVPixelBufferGetBaseAddressOfPlane(dst, 0), *chroma = CVPixelBufferGetBaseAddressOfPlane(dst, 1);
    size_t dy = CVPixelBufferGetBytesPerRowOfPlane(dst, 0), dc = CVPixelBufferGetBytesPerRowOfPlane(dst, 1);
    size_t cw = CVPixelBufferGetWidthOfPlane(dst, 1), ch = CVPixelBufferGetHeightOfPlane(dst, 1);
    if (!luma || !chroma || dy < word * w || dc < 2 * word * cw) return false;
    if (cameraPlanar(kind)) {
        const uint8_t *a = CVPixelBufferGetBaseAddressOfPlane(src, 0);
        const uint8_t *b = CVPixelBufferGetBaseAddressOfPlane(src, 1);
        const uint8_t *c = CVPixelBufferGetBaseAddressOfPlane(src, 2);
        size_t sa = CVPixelBufferGetBytesPerRowOfPlane(src, 0);
        size_t sb = CVPixelBufferGetBytesPerRowOfPlane(src, 1);
        size_t sc = CVPixelBufferGetBytesPerRowOfPlane(src, 2);
        if (!a || !b || !c || sa < w || sb < cw || sc < cw ||
            CVPixelBufferGetHeightOfPlane(src, 0) < h || CVPixelBufferGetHeightOfPlane(src, 1) < ch ||
            CVPixelBufferGetHeightOfPlane(src, 2) < ch) return false;
        for (size_t j = 0; j < h; j++) memcpy(luma + j * dy, a + j * sa, w);
        for (size_t j = 0; j < ch; j++)
            for (size_t x = 0; x < cw; x++) {
                chroma[j * dc + 2*x] = b[j * sb + x];
                chroma[j * dc + 2*x + 1] = c[j * sc + x];
            }
        return true;
    }
    const uint8_t *packed = CVPixelBufferGetBaseAddress(src);
    size_t stride = CVPixelBufferGetBytesPerRow(src);
    if (!packed) return false;
    if (kind == kCVPixelFormatType_OneComponent8 || kind == kCVPixelFormatType_OneComponent10) {
        if (stride < w * word) return false;
        for (size_t j = 0; j < h; j++) memcpy(luma + j * dy, packed + j * stride, w * word);
        for (size_t j = 0; j < ch; j++) {
            uint8_t *uv = chroma + j * dc;
            if (word == 1) memset(uv, 128, w);
            else for (size_t x = 0; x < w; x++) ((uint16_t *)uv)[x] = 512 << 6;
        }
        return true;
    }
    size_t bytes = 2 * w;
    if (kind == kCVPixelFormatType_444YpCbCr8) bytes = 3 * w;
    if (kind == kCVPixelFormatType_444YpCbCr10 || kind == kCVPixelFormatType_422YpCbCr16) bytes = 4 * w;
    if (kind == kCVPixelFormatType_422YpCbCr10) bytes = 4 * ((2 * w + 2) / 3);
    if (stride < bytes || ch != h) return false;
    for (size_t j = 0; j < h; j++) {
        const uint8_t *p = packed + j * stride;
        uint8_t *y = luma + j * dy, *uv = chroma + j * dc;
        if (kind == kCVPixelFormatType_444YpCbCr8) {
            for (size_t x = 0; x < w; x++) {
                y[x] = p[3*x+1]; uv[2*x] = p[3*x+2]; uv[2*x+1] = p[3*x];
            }
        } else if (kind == kCVPixelFormatType_444YpCbCr10) {
            for (size_t x = 0; x < w; x++) {
                uint32_t v;
                memcpy(&v, p + 4*x, 4);
                ((uint16_t *)y)[x] = ((v >> 12) & 1023) << 6;
                ((uint16_t *)uv)[2*x] = ((v >> 2) & 1023) << 6;
                ((uint16_t *)uv)[2*x+1] = (v >> 22) << 6;
            }
        } else if (kind == kCVPixelFormatType_422YpCbCr10) {
            // v210 repeats Cb Y Cr Y across 32-bit word boundaries. The
            // final partial group contains padding, not additional pixels.
            uint32_t v = 0;
            for (size_t i = 0; i < w*2; ++i) {
                if (i % 3 == 0) memcpy(&v, p + 4*(i/3), 4);
                ((uint16_t *)(i & 1 ? y : uv))[i/2] = (v & 1023) << 6;
                v >>= 10;
            }
        } else if (kind == kCVPixelFormatType_422YpCbCr16) {
            for (size_t x = 0; x < w; x++) {
                memcpy(uv + 2*x, p + 4*x, 2);
                memcpy(y + 2*x, p + 4*x + 2, 2);
            }
        } else {
            size_t offset = kind == kCVPixelFormatType_422YpCbCr8 ? 1 : 0;
            for (size_t x = 0; x < w; x++) {
                y[x] = p[2*x + offset];
                uv[x] = p[2*x + 1 - offset];
            }
        }
    }
    return true;
}

static bool importCamera(CVPixelBufferRef src, CVPixelBufferRef dst) {
    if (CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly)) return false;
    bool ok = false;
    if (!CVPixelBufferLockBaseAddress(dst, 0)) {
        ok = importCameraRows(src, dst);
        if (CVPixelBufferUnlockBaseAddress(dst, 0)) ok = false;
    }
    return !CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly) && ok;
}
