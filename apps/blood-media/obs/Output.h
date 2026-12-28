// Internal to the optional macOS host. The headless program test supplies
// the same OBS conversion, sample queues and callbacks without opening a window.
#import <AppKit/AppKit.h>
#import <obs.h>
#import "Samples.h"

@interface BMOutput : NSObject {
@public
    obs_output_t *output;
    BMSamples samples;
    AVSampleBufferDisplayLayer *layer;
    AVSampleBufferRenderSynchronizer *clock;
    AVSampleBufferAudioRenderer *audio;
    NSWindow *window;
    uint64_t lastVideo, lastAudio;
    int dropped;
    bool active, primed;
}
- (BOOL)start;
- (BOOL)prepareMix:(const struct video_output_info *)info;
- (void)close;
- (void)routeChanged:(NSNotification *)note;
- (void)sendVideo:(struct video_data *)data;
- (void)sendAudio:(struct audio_data *)data;
@end
