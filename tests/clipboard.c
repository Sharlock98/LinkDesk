// Exercise protocol handlers in-process without accessing the user's pasteboard.
#include "../mac/Bridge.c"
#include <assert.h>
#include <stdio.h>
static int requests, received, sent;
static uint16_t sample[] = { 0x4e2d, 0x6587, 13, 10, 0xd83d, 0xde80, 0 };
static UINT advertised(CliprdrClientContext *c, const CLIPRDR_FORMAT_LIST *m) {
    assert(m->numFormats==1 && m->formats[0].formatId==CF_UNICODETEXT);
    return 0;
}
static UINT requested(CliprdrClientContext *c, const CLIPRDR_FORMAT_DATA_REQUEST *m) {
    assert(m->requestedFormatId==CF_UNICODETEXT);
    requests++;
    return 0;
}
static UINT sent_text(CliprdrClientContext *c, const CLIPRDR_FORMAT_DATA_RESPONSE *m) {
    assert(m->common.msgFlags==CB_RESPONSE_OK && m->common.dataLen==sizeof(sample));
    assert(!memcmp(m->requestedFormatData,sample,sizeof(sample)));
    sent++;
    return 0;
}
static void got_text(void *owner,const uint16_t *text,int32_t length) {
    assert(length==7 && !memcmp(text,sample,sizeof(sample)));
    received++;
}
int main(void) {
    Desk *d = desk_new((DeskCallbacks){ .clipboard=got_text });
    assert(d);
    CliprdrClientContext c = { .custom=d,.ClientCapabilities=caps,.ClientFormatList=advertised,
        .ClientFormatListResponse=ack,.ClientFormatDataResponse=sent_text,
        .ClientFormatDataRequest=requested };
    d->clip=&c;
    desk_text(d,sample,6);
    assert(!monitor(&c,NULL));
    CLIPRDR_FORMAT_DATA_REQUEST request = {.requestedFormatId=CF_UNICODETEXT};
    assert(!send_text(&c,&request) && sent==1);
    CLIPRDR_FORMAT f = { .formatId=CF_UNICODETEXT };
    CLIPRDR_FORMAT_LIST list = {.numFormats=1,.formats=&f};
    assert(!formats(&c,&list));
    assert(!formats(&c,&list) && requests==1);
    CLIPRDR_FORMAT_DATA_RESPONSE response = {.common={CB_FORMAT_DATA_RESPONSE,CB_RESPONSE_OK,sizeof(sample)},
                                             .requestedFormatData=(BYTE *)sample};
    assert(!receive_text(&c,&response) && !received && requests==2);
    assert(!receive_text(&c,&response) && received==1);
    assert(!receive_text(&c,&response) && received==1);
    assert(!formats(&c,&list));
    response.common.dataLen=5;
    assert(!receive_text(&c,&response) && received==1);
    assert(desk_scan(8)==0x2e && desk_scan(9)==0x2f && desk_scan(0)==0x1e);
    printf("clipboard round-trip, stale/invalid responses and C/V/A key mappings passed. left=%x right=%x\n",desk_scan(123),desk_scan(124));
    desk_free(d);
}
