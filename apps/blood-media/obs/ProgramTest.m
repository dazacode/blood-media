// Run a generated program through libobs, including its raw output conversion
// and the production video callback. No display, audio renderer or network.
#import "Output.h"
#import <graphics/vec4.h>
#include <assert.h>
#include <stdio.h>

enum { width = 3840, height = 2160, hz = 60 };

static struct {
    BMOutput *sink;
    dispatch_semaphore_t finished;
    int pattern, ticks, pcm, minY, maxY, startupDrops;
    uint64_t videoPTS, audioPTS;
} program;

static void draw(void *opaque, uint32_t w, uint32_t h) {
    float v = (++program.pattern % hz) < hz / 2 ? 0.025f : 0.81f;
    struct vec4 color;
    vec4_set(&color, v, v, v, 1);
    gs_clear(GS_CLEAR_COLOR, &color, 1, 0);
}

static const char *name(void *unused) { return "Blood Media offscreen program"; }

static void *create(obs_data_t *settings, obs_output_t *output) {
    program.sink = [BMOutput new];
    program.sink->output = output;
    return &program;
}

static void destroy(void *opaque) {
    dispatch_semaphore_signal(program.finished);
}

static bool start(void *opaque) {
    BMOutput *sink = program.sink;
    assert(obs_output_can_begin_data_capture(sink->output, 0));
    const struct video_output_info *info = video_output_get_info(obs_output_video(sink->output));
    if (!info || ![sink prepareMix:info]) return false;
    sink->layer.frame = CGRectMake(0, 0, width, height);
    sink->active = true;
    return obs_output_begin_data_capture(sink->output, 0);
}

static void stop(void *opaque, uint64_t timestamp) {
    obs_output_end_data_capture(program.sink->output);
}

static void video(void *opaque, struct video_data *frame) {
    @autoreleasepool {
        BMOutput *sink = program.sink;
        bool pq = sink->samples.pq;
        assert(frame->data[0] && frame->data[1] && frame->timestamp > program.videoPTS);
        assert(frame->linesize[0] >= width * (pq ? 2 : 1) && frame->linesize[1] >= width * (pq ? 2 : 1));
        int code = pq ? *(const uint16_t *)frame->data[0] >> 6 : frame->data[0][0];
        if (code > program.maxY) program.maxY = code;
        if (code < program.minY) program.minY = code;
        // A cold first callback must not change the lead of the whole stream.
        if (!program.ticks) [NSThread sleepForTimeInterval:0.049];
        [sink sendVideo:frame];
        program.videoPTS = frame->timestamp;
        if (++program.ticks == 30) program.startupDrops = sink->dropped;
    }
}

static void audio(void *opaque, struct audio_data *block) {
    // Check the converted PCM and its timebase without attaching a sound device.
    assert(block->timestamp > program.audioPTS);
    CMSampleBufferRef buf = BMAudio(&program.sink->samples, block->data[0], block->frames, block->timestamp);
    assert(buf && CMSampleBufferGetNumSamples(buf) == block->frames);
    assert(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(buf), CMTimeMake(block->timestamp, NSEC_PER_SEC)) == 0);
    CFRelease(buf);
    program.audioPTS = block->timestamp;
    program.pcm += block->frames;
}

static struct obs_output_info fixture = {
    .id = "bm_generated_program", .flags = OBS_OUTPUT_AV, .get_name = name,
    .create = create, .destroy = destroy, .start = start, .stop = stop, .raw_video = video, .raw_audio = audio
};

int main(int argc, const char **argv) {
    @autoreleasepool {
        assert(argc == 4 && obs_startup("en-US", argv[2], NULL));
        struct obs_audio_info sound = { .samples_per_sec = 48000, .speakers = SPEAKERS_STEREO };
        assert(obs_reset_audio(&sound));
        bool pq = strcmp(argv[3], "nv12") != 0;
        bool planar = !strcmp(argv[3], "i010");
        assert(!pq || planar || !strcmp(argv[3], "p010"));
        struct obs_video_info info = {
            .graphics_module = argv[1], .fps_num = hz, .fps_den = 1,
            .base_width = width, .base_height = height, .output_width = width, .output_height = height,
            .output_format = !pq ? VIDEO_FORMAT_NV12 : planar ? VIDEO_FORMAT_I010 : VIDEO_FORMAT_P010,
            .colorspace = pq ? VIDEO_CS_2100_PQ : VIDEO_CS_709, .range = VIDEO_RANGE_PARTIAL, .gpu_conversion = true
        };
        assert(obs_reset_video(&info) == OBS_VIDEO_SUCCESS);
        obs_set_video_levels(203, 1000);
        program.finished = dispatch_semaphore_create(0);
        obs_register_output(&fixture);
        obs_output_t *stream = obs_output_create(fixture.id, "synthetic", NULL, NULL);
        program.minY = INT_MAX;
        obs_add_main_render_callback(draw, NULL);
        assert(stream && obs_output_start(stream));
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:7.25]];
        obs_output_stop(stream);
        obs_output_release(stream);
        // Wait until libobs disconnects both callback threads before
        // reading totals or releasing the sample pool.
        assert(dispatch_semaphore_wait(program.finished, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
        obs_remove_main_render_callback(draw, NULL);
        BMOutput *sink = program.sink;
        printf("%s 3840x2160 at 60 Hz, %d frames, drops %d (%d after tick 30), %d stereo PCM frames, Y %d–%d\n",
               argv[3], program.ticks, sink->dropped, sink->dropped - program.startupDrops,
               program.pcm, program.minY, program.maxY);
        fflush(stdout);
        assert(program.ticks >= 390 && program.pcm >= 300000 && program.minY < program.maxY);
        assert(sink->layer.sampleBufferRenderer.status == AVQueuedSampleBufferRenderingStatusRendering);
        assert(sink->dropped <= 6 && sink->dropped - program.startupDrops <= 2);
        [sink close];
        program.sink = nil;
        obs_shutdown();
    }
    return 0;
}
