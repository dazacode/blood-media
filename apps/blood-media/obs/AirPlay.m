// Optional macOS host for an OBS raw program output. The user pairs the
// receiver with macOS and explicitly selects its extended screen. There is
// no private AirPlay protocol, default-display fallback or network listener.
#import <AppKit/AppKit.h>
#import <CoreAudio/CoreAudio.h>
#import <obs-module.h>
#import <obs-frontend-api.h>
#import "Samples.h"

OBS_DECLARE_MODULE()
MODULE_EXPORT const char *obs_module_description(void) {
    return "Blood Media program output for an extended AirPlay display";
}

static const char *outputName(void *unused) { return "Blood Media AirPlay"; }

static CGDirectDisplayID screenID(NSScreen *screen) {
    return [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
}

static bool externalScreen(NSScreen *screen) {
    CGDirectDisplayID display = screenID(screen);
    return display && CGDisplayIsOnline(display) && !CGDisplayIsBuiltin(display) &&
           !CGDisplayIsMain(display) && !CGDisplayIsInMirrorSet(display);
}

// A display cannot tell us which audio device its owner intended. Only offer
// audio when the system output is an AirPlay transport, and bind to that UID.
static NSString *airPlayAudio(void) {
    AudioObjectPropertyAddress prop = {
        kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof device;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &prop, 0, NULL, &size, &device)) return nil;
    prop.mSelector = kAudioDevicePropertyTransportType;
    UInt32 transport = 0;
    size = sizeof transport;
    if (AudioObjectGetPropertyData(device, &prop, 0, NULL, &size, &transport) ||
        transport != kAudioDeviceTransportTypeAirPlay) return nil;
    prop.mSelector = kAudioDevicePropertyDeviceUID;
    CFStringRef uid = NULL;
    size = sizeof uid;
    if (AudioObjectGetPropertyData(device, &prop, 0, NULL, &size, &uid)) return nil;
    return CFBridgingRelease(uid);
}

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
- (void)close;
- (void)routeChanged:(NSNotification *)note;
- (void)sendVideo:(struct video_data *)data;
- (void)sendAudio:(struct audio_data *)data;
@end

@implementation BMOutput
- (BOOL)reject:(const char *)reason {
    obs_output_set_last_error(output, reason);
    return NO;
}

- (BOOL)start {
    if (![NSThread isMainThread] || active || !obs_output_can_begin_data_capture(output, 0)) return NO;
    obs_data_t *settings = obs_output_get_settings(output);
    long long display = obs_data_get_int(settings, "display");
    bool sound = obs_data_get_bool(settings, "audio");
    obs_data_release(settings);
    NSScreen *target = nil;
    for (NSScreen *screen in NSScreen.screens)
        if (externalScreen(screen) && screenID(screen) == display) target = screen;
    if (!target) return [self reject:"Connect an extended display and select it in Tools."];
    NSString *uid = sound ? airPlayAudio() : nil;
    if (sound && !uid) return [self reject:"Choose an AirPlay audio device in macOS first."];
    video_t *video = obs_output_video(output);
    if (!video || (sound && !obs_output_audio(output))) return [self reject:"No active program mix."];
    const struct video_output_info *info = video_output_get_info(video);
    if (!info) return NO;
    bool pq = info->colorspace == VIDEO_CS_2100_PQ;
    if (info->colorspace == VIDEO_CS_2100_HLG) return [self reject:"Configure OBS for Rec. 709 or Rec. 2100 PQ."];
    if (pq && target.maximumPotentialExtendedDynamicRangeColorComponentValue <= 1)
        return [self reject:"An HDR-capable extended display is required for PQ."];
    if (!BMPrepare(&samples, info->width, info->height, info->fps_num, info->fps_den, pq))
        return [self reject:"Use even dimensions up to 4096 by 2160 and at most 60 frames per second."];
    struct video_scale_info conversion = {
        .width = samples.width, .height = samples.height,
        .format = pq ? VIDEO_FORMAT_P010 : VIDEO_FORMAT_NV12, .range = VIDEO_RANGE_PARTIAL,
        .colorspace = pq ? VIDEO_CS_2100_PQ : VIDEO_CS_709
    };
    obs_output_set_video_conversion(output, &conversion);
    struct audio_convert_info mix = {
        .samples_per_sec = 48000, .format = AUDIO_FORMAT_FLOAT, .speakers = SPEAKERS_STEREO
    };
    obs_output_set_audio_conversion(output, &mix);
    clock = [AVSampleBufferRenderSynchronizer new];
    layer = [AVSampleBufferDisplayLayer layer];
    layer.videoGravity = AVLayerVideoGravityResizeAspect;
    [clock addRenderer:layer.sampleBufferRenderer];
    if (sound) {
        audio = [AVSampleBufferAudioRenderer new];
        audio.audioOutputDeviceUniqueID = uid;
        [clock addRenderer:audio];
    }
    window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, NSWidth(target.frame), NSHeight(target.frame))
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO screen:target];
    window.releasedWhenClosed = NO;
    window.backgroundColor = NSColor.blackColor;
    window.ignoresMouseEvents = YES;
    window.level = NSStatusWindowLevel;
    window.contentView.wantsLayer = YES;
    layer.frame = window.contentView.bounds;
    layer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    [window.contentView.layer addSublayer:layer];
    [window orderFrontRegardless];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(routeChanged:)
        name:NSApplicationDidChangeScreenParametersNotification object:nil];
    @synchronized(self) {
        dropped = 0;
        primed = false;
        lastVideo = lastAudio = 0;
        active = true;
    }
    if (!obs_output_begin_data_capture(output, 0)) {
        [self close];
        return [self reject:"OBS could not begin raw program capture."];
    }
    return YES;
}

- (void)routeChanged:(NSNotification *)note {
    // A lost display can move its window onto the operator's desktop. End
    // this stream on a topology change and require a fresh route selection.
    if (active) {
        [window orderOut:nil];
        obs_output_signal_stop(output, OBS_OUTPUT_DISCONNECTED);
        [self close];
    }
}

- (void)close {
    @synchronized(self) {
        active = false;
        [clock setRate:0 time:kCMTimeInvalid];
        [layer.sampleBufferRenderer flush];
        [audio flush];
        clock = nil;
        audio = nil;
        BMRelease(&samples);
    }
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [window orderOut:nil];
    [window close];
    window = nil;
    layer = nil;
}

- (void)enqueue:(CMSampleBufferRef)buf on:(id<AVQueuedSampleBufferRendering>)renderer {
    if (!buf) { ++dropped; return; }
    if (!primed) {
        // Audio and video timestamps are both nanoseconds on the OBS clock.
        CMTime host = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTimeMake(1, 10));
        [clock setRate:1 time:CMSampleBufferGetPresentationTimeStamp(buf) atHostTime:host];
        primed = true;
    }
    [renderer enqueueSampleBuffer:buf];
    CFRelease(buf);
}

- (void)sendVideo:(struct video_data *)data {
    @synchronized(self) {
        if (!active) return;
        AVSampleBufferVideoRenderer *renderer = layer.sampleBufferRenderer;
        if (!renderer.readyForMoreMediaData || (lastVideo && data->timestamp <= lastVideo)) { ++dropped; return; }
        [self enqueue:BMVideo(&samples, data->data[0], data->linesize[0], data->data[1], data->linesize[1],
                              data->timestamp) on:renderer];
        lastVideo = data->timestamp;
    }
}

- (void)sendAudio:(struct audio_data *)data {
    @synchronized(self) {
        if (!active || !audio || !audio.readyForMoreMediaData || (lastAudio && data->timestamp <= lastAudio)) return;
        [self enqueue:BMAudio(&samples, data->data[0], data->frames, data->timestamp) on:audio];
        lastAudio = data->timestamp;
    }
}
@end

static void *createOutput(obs_data_t *settings, obs_output_t *output) {
    BMOutput *target = [BMOutput new];
    target->output = output;
    return (__bridge_retained void *)target;
}

static void destroyOutput(void *opaque) {
    BMOutput *target = (__bridge_transfer BMOutput *)opaque;
    if (NSThread.isMainThread) [target close];
    else dispatch_async(dispatch_get_main_queue(), ^{ [target close]; });
}

static bool startOutput(void *opaque) {
    @autoreleasepool { return [(__bridge BMOutput *)opaque start]; }
}

static void stopOutput(void *opaque, uint64_t timestamp) {
    BMOutput *target = (__bridge BMOutput *)opaque;
    obs_output_end_data_capture(target->output);
    if (NSThread.isMainThread) [target close];
    else dispatch_async(dispatch_get_main_queue(), ^{ [target close]; });
}

static void rawVideo(void *opaque, struct video_data *data) {
    @autoreleasepool { [(__bridge BMOutput *)opaque sendVideo:data]; }
}

static void rawAudio(void *opaque, struct audio_data *data) {
    @autoreleasepool { [(__bridge BMOutput *)opaque sendAudio:data]; }
}

static int droppedFrames(void *opaque) {
    BMOutput *target = (__bridge BMOutput *)opaque;
    @synchronized(target) { return target->dropped; }
}

static struct obs_output_info program = {
    .id = "blood_media_airplay", .flags = OBS_OUTPUT_AV, .get_name = outputName,
    .create = createOutput, .destroy = destroyOutput, .start = startOutput, .stop = stopOutput,
    .raw_video = rawVideo, .raw_audio = rawAudio, .get_dropped_frames = droppedFrames
};

// The normal frontend does not list raw program outputs in the stream
// service selector. Provide an explicit Tools action without editing profiles.
static obs_output_t *current;

static void releaseCurrent(void) {
    if (!current) return;
    if (obs_output_active(current)) obs_output_force_stop(current);
    obs_output_release(current);
    current = NULL;
}

static void toggle(void *unused) {
    @autoreleasepool {
        bool running = current && obs_output_active(current);
        releaseCurrent();
        if (running) return;
        NSAlert *dialog = [NSAlert new];
        dialog.messageText = @"Blood Media AirPlay";
        NSMutableArray<NSScreen *> *screens = [NSMutableArray array];
        for (NSScreen *screen in NSScreen.screens)
            if (externalScreen(screen)) [screens addObject:screen];
        if (!screens.count) {
            dialog.informativeText = @"Connect the receiver as a separate display in macOS, then open this menu again.";
            [dialog runModal];
            return;
        }
        dialog.informativeText = @"Choose the extended display for the OBS program. Open this menu again to stop.";
        NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 378, 64)];
        NSPopUpButton *picker = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 34, 378, 28)];
        for (NSScreen *s in screens) [picker addItemWithTitle:[NSString stringWithFormat:@"%@ (%u)", s.localizedName, screenID(s)]];
        NSButton *sound = [NSButton checkboxWithTitle:@"Send program audio to the selected AirPlay output" target:nil action:nil];
        sound.frame = NSMakeRect(0, 0, 378, 26);
        sound.enabled = airPlayAudio().length > 0;
        [box addSubview:picker];
        [box addSubview:sound];
        dialog.accessoryView = box;
        [dialog addButtonWithTitle:@"Start output"];
        [dialog addButtonWithTitle:@"Cancel"];
        if ([dialog runModal] != NSAlertFirstButtonReturn || picker.indexOfSelectedItem < 0) return;
        obs_data_t *settings = obs_data_create();
        obs_data_set_int(settings, "display", screenID(screens[picker.indexOfSelectedItem]));
        obs_data_set_bool(settings, "audio", sound.state == NSControlStateValueOn);
        current = obs_output_create(program.id, "Blood Media AirPlay", settings, NULL);
        obs_data_release(settings);
        if (current && obs_output_start(current)) return;
        const char *error = current ? obs_output_get_last_error(current) : NULL;
        dialog = [NSAlert new];
        dialog.messageText = @"Could not start AirPlay output";
        dialog.informativeText = error ? @(error) : @"Check the program format and display.";
        releaseCurrent();
        [dialog runModal];
    }
}

static void onFrontendEvent(enum obs_frontend_event event, void *unused) {
    if (event == OBS_FRONTEND_EVENT_EXIT || event == OBS_FRONTEND_EVENT_SCRIPTING_SHUTDOWN) releaseCurrent();
}

static bool frontend;

bool obs_module_load(void) {
    obs_register_output(&program);
    frontend = NSApp != nil;
    if (!frontend) return true;
    obs_frontend_add_tools_menu_item("Blood Media AirPlay…", toggle, NULL);
    obs_frontend_add_event_callback(onFrontendEvent, NULL);
    return true;
}

void obs_module_unload(void) {
    if (frontend) obs_frontend_remove_event_callback(onFrontendEvent, NULL);
    releaseCurrent();
}
