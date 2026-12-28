// Mac camera callback adapter. Compile studio.m with ARC and the same
// frameworks as the blood-media host. No device is opened by this class.
#pragma once
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(uint8_t, BMediaDenoise) {
    BMediaDenoiseOff,
    BMediaDenoiseVideoToolbox, // macOS 26 with a supported processor configuration
    BMediaDenoiseMetal,        // co-sited YUV history in a private Metal buffer
};

typedef struct {
    uint32_t width, height;
    // Bi-planar 420/422/444 at 8 or 10 bits, either range, or 422/444 at
    // 16 bits in video range. Zero defaults to 8-bit video-range 420v.
    OSType pixelFormat;
    BMediaDenoise denoise;
    uint8_t strength;    // 0 ... 100
    uint8_t threshold;   // Metal only, in 8-bit code values. Zero defaults to 24.
    int16_t clarityQ10;  // -1024 ... 4096, or zero for no sharpening
    uint8_t peak;        // Laplacian threshold, zero disables focus peaking
    BOOL flip;
} BMediaCameraOptions;

/// The result is borrowed for the duration of the callback. Retain it to
/// keep it longer. NULL signals that an accepted frame could not be rendered.
typedef void (^BMediaCameraCompletion)(CVPixelBufferRef _Nullable result, CMTime pts);

/// A serial, bounded stream of IOSurface-backed bi-planar YUV buffers.
/// Use a separate instance for each source. All accepted completions run in
/// submission order on a private queue. No BGRA conversion or camera I/O.
@interface BMediaCamera : NSObject
- (instancetype)init NS_UNAVAILABLE;
- (nullable instancetype)initWithOptions:(BMediaCameraOptions)options NS_DESIGNATED_INITIALIZER;

/// Never waits for another frame or slot. NO means no callback will run.
/// Holds the input until the callback returns. A cut resets temporal history.
- (BOOL)submit:(CVPixelBufferRef)image
          time:(CMTime)time
           cut:(BOOL)cut
    completion:(BMediaCameraCompletion)completion;
@end
NS_ASSUME_NONNULL_END
