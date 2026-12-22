#include "../mac/Bridge.h"
#include <stdio.h>
#include <unistd.h>
#include <assert.h>
#include <string.h>
#include <stdlib.h>
static Desk *desk;
static int certs, frames, sized, transferred;
static int decision;
static const char *fingerprint;
static const uint16_t fixture[] = {0x4e2d,0x6587,13,10,0xd83d,0xde80,0};
static void clipboard(void *o,const uint16_t *text,int n) {
    assert(n==7 && !memcmp(fixture,text,sizeof(fixture)));
    transferred=1;
    desk_key(desk,0x22,1,0);
    desk_key(desk,0x22,0,0);
}
static int32_t verify(void *o, const char *host, const char *fp, const char *old) {
    assert(!strcmp(host,"127.0.0.1") && fp && !strcasecmp(fp,fingerprint));
    certs++;
    return decision;
}
static void connected(void *o) {
    desk_mouse(desk,0x800,135,246);
}
static void frame(void *o,const uint8_t *data,int w,int h,int stride,DeskUpdate update) {
    assert(update.width>0 && update.height>0);
    assert(data && w>0 && h>0 && stride >= w*4);
    frames++;
    if (w==800 && h==600) {
        sized++;
        desk_key(desk,0x2d,1,0);
    }
}
static void cursor(void *o,const uint8_t *p,int w,int h,int x,int y) {}
int main(int argc, char **argv) {
    alarm(12);
    assert(argc==5);
    fingerprint=argv[3];
    decision=atoi(argv[4]);
    DeskCallbacks cb = { .verify=verify,.clipboard=clipboard,.connected=connected,.frame=frame,.cursor=cursor };
    desk=desk_new(cb);
    assert(desk);
    assert(desk_set_config_path(desk,argv[2]));
    desk_text(desk,fixture,6);
    int rc=desk_run(desk,"127.0.0.1",atoi(argv[1]),"sample","","sample",1024,768,100,0,1,1,DESK_AUDIO_OFF);
    fprintf(stderr,"session end=%s, verified=%d, frames=%d, resized=%d\n",desk_error(rc),certs,frames,sized);
    desk_free(desk);
    printf("CLIPRDR bidirectional transport: %d\n",transferred);
    // The third connection must recognize the saved certificate without prompting.
    return !(certs == (decision != 0) && frames && sized && transferred);
}
