// Apple AudioUnit host for offline or live microphone PCM. No capture device
// is opened. Each channel has a separate voice model and sample clock.
#include <AudioToolbox/AudioToolbox.h>
#include <math.h>
#include <pthread.h>
#include <string.h>

typedef struct {
    AudioUnit unit;
    uint64_t id, position;
    const float *input;
    UInt32 available;
} Isolation;

enum { MAX_VOICES = 16, VOICE_BLOCK = 1024 };
static Isolation voices[MAX_VOICES];
static uint64_t next_voice;
static pthread_mutex_t voice_lock = PTHREAD_MUTEX_INITIALIZER;

static OSStatus feed(void *user, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *when,
                     UInt32 bus, UInt32 count, AudioBufferList *buffers) {
    Isolation *s = user;
    if (!s->input || count > s->available || buffers->mNumberBuffers != 1)
        return kAudio_ParamError;
    AudioBuffer *b = buffers->mBuffers;
    if (b->mData && b->mDataByteSize < count * sizeof(float))
        return kAudio_ParamError;
    if (b->mData) memcpy(b->mData, s->input, count * sizeof(float));
    else b->mData = (void *)s->input;
    b->mDataByteSize = count * sizeof(float);
    b->mNumberChannels = 1;
    s->input += count;
    s->available -= count;
    return noErr;
}

static void clear_voice(Isolation *s) {
    if (s->unit) {
        AudioUnitUninitialize(s->unit);
        AudioComponentInstanceDispose(s->unit);
    }
    *s = (Isolation){0};
}

#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 130000
static AudioComponent isolation_component(void) API_AVAILABLE(macos(13.0)) {
    AudioComponentDescription desc = {
        kAudioUnitType_Effect, kAudioUnitSubType_AUSoundIsolation, kAudioUnitManufacturer_Apple, 0, 0
    };
    return AudioComponentFindNext(NULL, &desc);
}

static bool start_voice(Isolation *s, uint32_t hz, uint32_t mix, uint32_t high) API_AVAILABLE(macos(13.0)) {
    AudioComponent c = isolation_component();
    if (!c || AudioComponentInstanceNew(c, &s->unit)) return false;
    AudioStreamBasicDescription fmt = {
        .mSampleRate = hz, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
        .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4,
        .mChannelsPerFrame = 1, .mBitsPerChannel = 32
    };
    AURenderCallbackStruct cb = { feed, s };
    UInt32 block = VOICE_BLOCK;
    if (AudioUnitSetProperty(s->unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &block, sizeof block) ||
        AudioUnitSetProperty(s->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, sizeof fmt) ||
        AudioUnitSetProperty(s->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &fmt, sizeof fmt) ||
        AudioUnitSetProperty(s->unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb) ||
        AudioUnitSetParameter(s->unit, kAUSoundIsolationParam_WetDryMixPercent, kAudioUnitScope_Global, 0, mix, 0))
        return false;
    if (high) {
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 150000
        if (__builtin_available(macOS 15.0, *)) {
            if (AudioUnitSetParameter(s->unit, kAUSoundIsolationParam_SoundToIsolate, kAudioUnitScope_Global, 0,
                                      kAUSoundIsolationSoundType_HighQualityVoice, 0)) return false;
        } else
#endif
        return false;
    }
    return AudioUnitInitialize(s->unit) == noErr;
}
#endif

uint64_t bmedia_voice_open(uint32_t hz, uint32_t mix, uint32_t high) {
    if (hz < 8000 || hz > 96000 || mix > 100 || high > 1) return 0;
    uint64_t id = 0;
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 130000
    if (__builtin_available(macOS 13.0, *)) {
        pthread_mutex_lock(&voice_lock);
        for (size_t i = 0; i < MAX_VOICES; ++i) {
            Isolation *s = &voices[i];
            if (s->id) continue;
            if (start_voice(s, hz, mix, high)) {
                next_voice += MAX_VOICES;
                if (!next_voice) next_voice = MAX_VOICES;
                id = s->id = next_voice + i;
            } else clear_voice(s);
            break;
        }
        pthread_mutex_unlock(&voice_lock);
    }
#endif
    return id;
}

uint32_t bmedia_voice_latency(uint64_t id, uint32_t hz) {
    pthread_mutex_lock(&voice_lock);
    Isolation *s = &voices[id % MAX_VOICES];
    Float64 seconds = 0;
    UInt32 size = sizeof seconds;
    if (!id || id != s->id || AudioUnitGetProperty(s->unit, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &seconds, &size)
        || !(seconds >= 0 && seconds <= 1)) seconds = 0;
    pthread_mutex_unlock(&voice_lock);
    return (uint32_t)llround(seconds * hz);
}

// Blood slices are borrowed only during this call. Convert little-endian S16
// using memcpy so neither alignment nor the lifetime of a Blood Vec leaks out.
uint32_t bmedia_voice_render(uint64_t id, uint8_t *pcm, size_t size, uint32_t channels, uint32_t ch) {
    if (!id || !pcm || !channels || channels > 2 || ch >= channels || !size || size % (2 * channels)) return 0;
    pthread_mutex_lock(&voice_lock);
    Isolation *s = &voices[id % MAX_VOICES];
    bool ok = s->id == id;
    float in[VOICE_BLOCK], out[VOICE_BLOCK];
    for (size_t at = 0, n = size / (2 * channels); ok && at < n; ) {
        UInt32 count = (n - at > VOICE_BLOCK) ? VOICE_BLOCK : (UInt32)(n - at);
        uint8_t *ptr = pcm + 2 * (at * channels + ch);
        for (UInt32 i = 0; i < count; ++i) {
            int16_t v;
            memcpy(&v, ptr + 2 * i * channels, 2);
            in[i] = v * (1.0f / 32768.0f);
        }
        s->input = in;
        s->available = count;
        AudioTimeStamp t = { .mSampleTime = (Float64)s->position, .mFlags = kAudioTimeStampSampleTimeValid };
        AudioBufferList buffers = { 1, {{1, count * sizeof(float), out}} };
        AudioUnitRenderActionFlags flags = 0;
        OSStatus result = AudioUnitRender(s->unit, &flags, &t, 0, count, &buffers);
        s->input = NULL;
        if (result || s->available || buffers.mBuffers[0].mDataByteSize != count * sizeof(float)) {
            ok = false;
            break;
        }
        for (UInt32 i = 0; i < count; ++i) {
            if (!isfinite(out[i])) { ok = false; break; }
            int16_t sample = (int16_t)lrintf(fmaxf(-32768, fminf(32767, out[i] * 32768.0f)));
            memcpy(ptr + 2 * i * channels, &sample, 2);
        }
        at += count;
        s->position += count;
    }
    pthread_mutex_unlock(&voice_lock);
    return ok;
}

void bmedia_voice_close(uint64_t id) {
    pthread_mutex_lock(&voice_lock);
    Isolation *s = &voices[id % MAX_VOICES];
    if (id && s->id == id) clear_voice(s);
    pthread_mutex_unlock(&voice_lock);
}

// The public BNNS activation API accepts an in-memory FP16 spectrum. Keep
// model-free hosts compatible with macOS versions preceding BNNSGraph.
#include <Accelerate/Accelerate.h>
uint32_t bmedia_voice_swiglu(const double *levels, size_t n, const double *depth, size_t nd,
                             double *cuts, size_t nc) {
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 120000 && defined(__arm64__)
    if (__builtin_available(macOS 12.0, *)) {
        if (!levels || !depth || !cuts || n != 257 || n != nd || n != nc) return 0;
        __fp16 x[257], gate[257];
        for (size_t i = 0; i < n; ++i) {
            if (!(levels[i] >= -128 && levels[i] <= 128 && depth[i] >= 0 && depth[i] <= 24)) return 0;
            x[i] = (__fp16)levels[i];
        }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        BNNSNDArrayDescriptor vector = {
            .layout = BNNSDataLayoutVector, .size = {n}, .stride = {1},
            .data_type = BNNSDataTypeFloat16, .data = x
        };
        BNNSLayerParametersActivation silu = {
            .i_desc = vector, .o_desc = vector, .activation.function = BNNSActivationFunctionSiLU
        };
        silu.o_desc.data = gate;
        if (BNNSDirectApplyActivationBatch(&silu, NULL, 1, n, n)) return 0;
#pragma clang diagnostic pop
        for (size_t i = 0; i < n; ++i) {
            __fp16 v = (__fp16)(gate[i] * (__fp16)depth[i]);
            if (!isfinite((float)v)) return 0;
            cuts[i] = v;
        }
        return 1;
    }
#endif
    return 0;
}
