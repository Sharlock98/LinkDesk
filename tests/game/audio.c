// Exercise the actual producer and Core Audio render callback without
// opening a sound device or playing audio. Static state is local to this test.
#include "../../game/Audio.c"
#include <assert.h>
#include <stdio.h>
#include <limits.h>
#include <math.h>
#include <opus/opus.h>

static float output[512 * 2];
static void pull(unsigned count) {
    assert(count <= 512);
    AudioBufferList buffers = {.mNumberBuffers=1};
    buffers.mBuffers[0] = (AudioBuffer){2, count * 2 * sizeof(float), output};
    assert(render(NULL,NULL,NULL,0,count,&buffers)==noErr);
}

int main(void) {
    int error;
    OpusEncoder *encoder = opus_encoder_create(48000,2,OPUS_APPLICATION_RESTRICTED_LOWDELAY,&error);
    assert(encoder && error == OPUS_OK);
    unsigned char map[] = {0,1};
    audio.decoder = opus_multistream_decoder_create(48000,2,1,1,map,&error);
    assert(audio.decoder && error == OPUS_OK);
    audio.duration = 240;
    audio.priming = true;
    // Wrap both the ring index and the unsigned sample counter.
    atomic_store(&audio.read,UINT_MAX-159);
    atomic_store(&audio.written,UINT_MAX-159);
    float signal[480];
    for (int i=0; i<240; i++) {
        signal[2*i] = 0.2f * sinf((float)i * 0.17f);
        signal[2*i+1] = -signal[2*i];
    }
    unsigned char packet[1400];
    int bytes = opus_encode_float(encoder,signal,240,packet,sizeof(packet));
    assert(bytes>0);
    ld_audio_buffer_ms(100);
    assert(atomic_load(&audio.buffered)==3840);
    ld_audio_decode((char*)packet,bytes);
    pull(512);
    assert(audio.priming && ld_audio_output_frames()==0 && ld_audio_gap_frames()==0);
    for (int i=0; i<1024; i++) assert(output[i]==0);
    // 240 ms of packets arrive together. Keep the newest frames, then
    // trim to the 80 ms smoothing buffer plus 10 ms of playback headroom.
    for (int i=1; i<48; i++) ld_audio_decode((char*)packet,bytes);
    assert(atomic_load(&audio.written)-atomic_load(&audio.read)==11520);
    pull(512);
    assert(!audio.priming && atomic_load(&audio.written)-atomic_load(&audio.read)==4320);
    float peak = 0;
    for (int i=0; i<1024; i++) {
        assert(isfinite(output[i]));
        peak = fmaxf(peak,fabsf(output[i]));
    }
    assert(peak>0.01f);
    for (int i=0; i<9; i++) pull(480);
    assert(ld_audio_gap_frames()==0 && ld_audio_output_frames()==4832);
    pull(512);
    assert(ld_audio_gap_frames()==512 && audio.reserve==512);
    for (int i=0; i<1024; i++) assert(output[i]==0);
    ld_audio_decode(NULL,0); // lost Opus packet, conceal one frame
    pull(240);
    assert(ld_audio_gap_frames()==512 && ld_audio_output_frames()==5072);
    ld_audio_buffer_ms(-1);
    assert(atomic_load(&audio.buffered)==0);
    ld_audio_cleanup();
    opus_encoder_destroy(encoder);
    assert(ld_audio_setup(0,NULL,NULL,0)==0 && ld_audio_output_frames()==0 && ld_audio_gap_frames()==0);
    puts("Opus, 240 ms burst, counter wrap, latency bound, concealment and underrun recovery passed");
}
