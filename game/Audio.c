#include "Media.h"
#include <AudioUnit/AudioUnit.h>
#include <opus/opus_multistream.h>
#include <stdatomic.h>
#include <string.h>

// Single producer (Moonlight's audio thread) and single consumer (Core Audio).
// Leave enough room for a ~250 ms burst before the consumer can catch up.
// This capacity does not set playback latency. The consumer trims stale
// frames at the next callback and never blocks or allocates.
#define RING 16384
static struct {
    AudioUnit output;
    OpusMSDecoder *decoder;
    unsigned duration;
    atomic_uint written, read;
    atomic_uint buffered;
    atomic_uint_fast64_t outputFrames, gapFrames;
    bool priming;
    unsigned reserve, stable;
    float samples[RING][2];
} audio;

void ld_audio_buffer_ms(int milliseconds) {
    unsigned ms = milliseconds < 0 ? 0 : milliseconds > 80 ? 80 : (unsigned)milliseconds;
    atomic_store_explicit(&audio.buffered, ms * 48, memory_order_relaxed);
}
uint64_t ld_audio_output_frames(void) { return atomic_load(&audio.outputFrames); }
uint64_t ld_audio_gap_frames(void) { return atomic_load(&audio.gapFrames); }

static OSStatus render(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                       UInt32 bus, UInt32 frames, AudioBufferList *data) {
    if (!data || !data->mNumberBuffers) return noErr;
    AudioBuffer *out = &data->mBuffers[0];
    if (!out->mData || out->mDataByteSize < frames * 2 * sizeof(float)) return kAudio_ParamError;
    float *dst = out->mData;
    unsigned offset = atomic_load_explicit(&audio.read, memory_order_relaxed);
    unsigned available = atomic_load_explicit(&audio.written, memory_order_acquire) - offset;
    unsigned target = atomic_load_explicit(&audio.buffered, memory_order_relaxed) + 480;
    if (audio.priming && available < target && frames <= RING) {
        memset(dst, 0, frames * 2 * sizeof(float));
        return noErr;
    }
    audio.priming = false;
    // A Wi-Fi pause followed by a packet burst is common. Let the next burst
    // refill by the duration of the silence instead of immediately throwing
    // that audio away at the low-latency video setting. Only the audio thread
    // touches reserve and stable, and neither changes the video deadline.
    if (audio.reserve > target) target = audio.reserve;
    // Drop stale samples after a device stall instead of playing a growing delay.
    if (available > frames + target + 1440) {
        offset += available - frames - target;
        available = frames + target;
    }
    unsigned count = available < frames ? available : frames;
    for (unsigned i = 0; i < count; i++) {
        memcpy(dst + i * 2, audio.samples[(offset + i) % RING], 2 * sizeof(float));
    }
    memset(dst + count * 2, 0, (frames - count) * 2 * sizeof(float));
    atomic_fetch_add_explicit(&audio.outputFrames, count, memory_order_relaxed);
    if (count < frames) {
        atomic_fetch_add_explicit(&audio.gapFrames, frames-count, memory_order_relaxed);
        audio.reserve += frames-count;
        if (audio.reserve > 4800) audio.reserve = 4800;
        audio.stable = 0;
    } else if (audio.reserve) {
        if (audio.stable < 48000*4) audio.stable += frames;
        else {
            unsigned decay = frames / 100 + 1;
            audio.reserve = audio.reserve > decay ? audio.reserve-decay : 0;
        }
    }
    atomic_store_explicit(&audio.read, offset + count, memory_order_release);
    return noErr;
}

void ld_audio_cleanup(void) {
    if (audio.output) {
        AudioOutputUnitStop(audio.output);
        AudioUnitUninitialize(audio.output);
        AudioComponentInstanceDispose(audio.output);
        audio.output = NULL;
    }
    if (audio.decoder) opus_multistream_decoder_destroy(audio.decoder);
    audio.decoder = NULL;
}

int ld_audio_setup(int configuration, const POPUS_MULTISTREAM_CONFIGURATION opus, void *context, int sound) {
    atomic_store(&audio.outputFrames, 0);
    atomic_store(&audio.gapFrames, 0);
    if (!sound) return 0;
    if (!opus || opus->channelCount != 2 || opus->sampleRate != 48000 ||
        opus->samplesPerFrame <= 0 || opus->samplesPerFrame > 960) goto fail;
    int error = 0;
    audio.decoder = opus_multistream_decoder_create(48000, 2, opus->streams, opus->coupledStreams,
                                                   opus->mapping, &error);
    if (!audio.decoder || error != OPUS_OK) goto fail;
    audio.duration = opus->samplesPerFrame;
    atomic_store(&audio.written, 0);
    atomic_store(&audio.read, 0);
    atomic_store(&audio.buffered, 0);
    audio.reserve = audio.stable = 0;
    audio.priming = true;
    AudioComponentDescription desc = {kAudioUnitType_Output, kAudioUnitSubType_DefaultOutput,
                                      kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent component = AudioComponentFindNext(NULL, &desc);
    if (!component || AudioComponentInstanceNew(component, &audio.output)) goto fail;
    AudioStreamBasicDescription format = {
        .mSampleRate = 48000, .mFormatID = kAudioFormatLinearPCM, .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket = 8, .mFramesPerPacket = 1, .mBytesPerFrame = 8, .mChannelsPerFrame = 2, .mBitsPerChannel = 32
    };
    AURenderCallbackStruct callback = {render, NULL};
    if (AudioUnitSetProperty(audio.output, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                             &format, sizeof(format)) ||
        AudioUnitSetProperty(audio.output, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                             &callback, sizeof(callback)) ||
        AudioUnitInitialize(audio.output) || AudioOutputUnitStart(audio.output)) goto fail;
    return 0;
fail:
    ld_audio_cleanup();
    LDGameCallbacks *cb = context;
    if (cb && cb->audioError) cb->audioError(cb->owner);
    return 0; // Missing audio output must not prevent video or input.
}

void ld_audio_decode(char *bytes, int size) {
    if (!audio.decoder || size < 0) return;
    float pcm[960 * 2];
    // A null packet asks Opus to conceal a missing audio frame.
    int frames = opus_multistream_decode_float(audio.decoder, (uint8_t *)bytes, size, pcm, audio.duration, 0);
    if (frames <= 0) return;
    unsigned offset = atomic_load_explicit(&audio.written, memory_order_relaxed);
    unsigned queued = offset - atomic_load_explicit(&audio.read, memory_order_acquire);
    if (queued + frames > RING) return;
    for (int i = 0; i < frames; i++) {
        memcpy(audio.samples[(offset + i) % RING], pcm + i * 2, 2 * sizeof(float));
    }
    atomic_store_explicit(&audio.written, offset + frames, memory_order_release);
}
