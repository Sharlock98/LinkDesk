#include "Media.h"
#include <assert.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>

static atomic_int count;
static void gotFrame(void *owner, CVPixelBufferRef frame, double ms, double pts) {
    assert(CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    assert(CVPixelBufferGetWidth(frame) == 2560 && CVPixelBufferGetHeight(frame) == 1440);
    assert(CVPixelBufferGetPlaneCount(frame) == 2);
    // Synthetic input is a white frame. Check a pixel after decoding.
    CVPixelBufferLockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
    unsigned y = ((uint8_t *)CVPixelBufferGetBaseAddressOfPlane(frame, 0))[1000];
    CVPixelBufferUnlockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
    assert(y > 220 && y < 246);
    assert(ms >= 0 && pts >= 0 && pts < 0.14);
    atomic_fetch_add(&count,1);
}
static void gotData(void *o,int n,int b,uint16_t latency) { assert(n > 0); }
static void gotFormat(void *o,int c,int w,int h) { assert(w == 2560 && h == 1440); }

static void decode(const char *path, int format) {
    FILE *f = fopen(path, "rb");
    assert(f);
    fseek(f,0,SEEK_END);
    long n = ftell(f);
    assert(n > 20 && n <= 1000000);
    rewind(f);
    char *data = malloc(n);
    assert(fread(data,1,n,f)==(size_t)n);
    fclose(f);

    LDGameCallbacks cb = {.format=gotFormat,.received=gotData,.frame=gotFrame};
    atomic_store(&count,0);
    assert(ld_video_setup(format,2560,1440,60,&cb,0)==0);
    // Deliberately fragment a NAL prefix across transport packets.
    LENTRY second = {.data=data+2,.length=(int)n-2};
    LENTRY first = {.data=data,.length=2,.next=&second};
    DECODE_UNIT frame = {.frameNumber=1,.frameType=FRAME_TYPE_IDR,.fullLength=(int)n,.bufferList=&first};
    frame.fullLength -= 1;
    assert(ld_video_submit(&frame)==DR_NEED_IDR);
    frame.fullLength++;
    for (int i=0;i<8;i++) {
        frame.frameNumber = i+1;
        frame.presentationTimeUs = i*16667;
        assert(ld_video_submit(&frame)==DR_OK);
    }
    ld_video_cleanup();
    assert(atomic_load(&count)==8);
    printf("%s 1440p hardware decode: %d/8 correct NV12 frames\n",
            format==VIDEO_FORMAT_H265 ? "HEVC" : "H.264",atomic_load(&count));
    free(data);
}

int main(int argc, char **argv) {
    assert(argc==3);
    decode(argv[1],VIDEO_FORMAT_H264);
    decode(argv[2],VIDEO_FORMAT_H265);
}
