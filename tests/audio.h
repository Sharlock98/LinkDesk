// Keep CI silent. A short, quiet stereo tone is available for local playback checks.
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <winpr/wtypes.h>
static UINT audio_confirmed(RdpsndServerContext *ctx, BYTE block, UINT16 timestamp) {
    fprintf(stderr,"RDPSND PCM acknowledged block=%u\n",block);
    return CHANNEL_RC_OK;
}
static void send_test_audio(RdpsndServerContext *ctx) {
    if (!freerdp_settings_get_bool(ctx->rdpcontext->settings, FreeRDP_AudioPlayback)) return;
    for (UINT16 i=0; i<ctx->num_client_formats; ++i) {
        const AUDIO_FORMAT *f=&ctx->client_formats[i];
        if (f->wFormatTag!=WAVE_FORMAT_PCM || f->nChannels!=2 ||
            f->wBitsPerSample!=16 || f->nSamplesPerSec!=44100) continue;
        const char *tone=getenv("LINKDESK_TEST_TONE");
        const int audible=tone && !strcmp(tone,"1");
        const size_t frames=audible ? 8820 : 882;
        INT16 samples[8820*2]={0};
        if (audible) {
            for (size_t n=0;n<frames;n++) {
                double phase=2.0*M_PI*n/44100;
                double gain=2000*fmin(1.0,fmin(n,frames-1-n)/441.0);
                samples[2*n]=(INT16)(gain*sin(440*phase));
                samples[2*n+1]=(INT16)(gain*sin(660*phase));
            }
            fprintf(stderr,"RDPSND sending 440/660 Hz test tone\n");
        }
        ctx->ConfirmBlock=audio_confirmed;
        if (ctx->SendSamples2(ctx,i,samples,frames*2*sizeof(INT16),0,0)!=CHANNEL_RC_OK)
            fprintf(stderr,"RDPSND send failed\n");
        return;
    }
}
