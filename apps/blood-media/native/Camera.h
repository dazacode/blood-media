// Mac camera callback adapter. Compile studio.m with ARC and the same
// frameworks as the blood-media host. No device is opened by this class.
#pragma once
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    uint32_t width, height;
    OSType pixelFormat; // 420v (zero defaults to 420v), 420f, x420, or xf20
    // Temporal filtering requires macOS 26 and a supported VideoToolbox configuration.
    BOOL denoise;
    uint8_t strength;    // 0 ... 100
    int16_t clarityQ10;  // -1024 ... 4096, or zero for no sharpening
    uint8_t peak;        // Laplacian threshold, zero disables focus peaking
    BOOL flip;
} BMediaCameraOptions;

/// The result is borrowed for the duration of the callback. Retain it to
/// keep it longer. NULL signals that an accepted frame could not be rendered.
typedef void (^BMediaCameraCompletion)(CVPixelBufferRef _Nullable result, CMTime pts);

/// A serial, bounded stream of IOSurface-backed NV12 or P010 buffers.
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
