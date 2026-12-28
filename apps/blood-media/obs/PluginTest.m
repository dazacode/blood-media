// Load the optional bundle in a local libobs process. No frontend, scene,
// video capture or display selection is required to test registration.
#include <obs.h>
#include <assert.h>
#include <stdio.h>
#include <string.h>

int main(int argc, const char **argv) {
    @autoreleasepool {
        assert(argc == 4);
        assert(obs_startup("en-US", argv[2], NULL));
        struct obs_audio_info audio = { .samples_per_sec = 48000, .speakers = SPEAKERS_STEREO };
        assert(obs_reset_audio(&audio));
        struct obs_video_info video = {
            .graphics_module = argv[3], .fps_num = 60, .fps_den = 1,
            .base_width = 640, .base_height = 360, .output_width = 640, .output_height = 360,
            .output_format = VIDEO_FORMAT_NV12, .colorspace = VIDEO_CS_709, .range = VIDEO_RANGE_PARTIAL
        };
        assert(obs_reset_video(&video) == OBS_VIDEO_SUCCESS);
        obs_module_t *mod = NULL;
        assert(obs_open_module(&mod, argv[1], argv[2]) == MODULE_SUCCESS);
        assert(mod && obs_init_module(mod));
        const char *id = "blood_media_airplay";
        assert((obs_get_output_flags(id) & (OBS_OUTPUT_AV | OBS_OUTPUT_ENCODED)) == OBS_OUTPUT_AV);
        obs_output_t *stream = obs_output_create(id, "offline", NULL, NULL);
        assert(stream && !obs_output_start(stream) && !obs_output_active(stream));
        obs_output_release(stream);
        obs_shutdown();
        puts("OBS registered the raw audio/video output and refused an unselected destination");
    }
}
