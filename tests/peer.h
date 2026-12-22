// Test peer reads and announces only fixed synthetic text. It never uses a system pasteboard.
#include <freerdp/server/cliprdr.h>
#include <winpr/clipboard.h>
static const uint16_t fixture[] = { 0x4e2d,0x6587,13,10,0xd83d,0xde80,0 };
static UINT on_list(CliprdrServerContext *c, const CLIPRDR_FORMAT_LIST *m) {
    CLIPRDR_FORMAT_LIST_RESPONSE ok = {.common = {CB_FORMAT_LIST_RESPONSE, CB_RESPONSE_OK,0}};
    CLIPRDR_FORMAT_DATA_REQUEST req = {.common.msgType=CB_FORMAT_DATA_REQUEST,.requestedFormatId=CF_UNICODETEXT};
    if (c->ServerFormatListResponse(c,&ok) || m->numFormats!=1 || m->formats[0].formatId!=CF_UNICODETEXT)
        return ERROR_INVALID_DATA;
    return c->ServerFormatDataRequest(c,&req);
}
static UINT on_data(CliprdrServerContext *c, const CLIPRDR_FORMAT_DATA_RESPONSE *m) {
    if (m->common.dataLen!=sizeof(fixture) || !m->requestedFormatData ||
        memcmp(fixture,m->requestedFormatData,sizeof(fixture))) return ERROR_INVALID_DATA;
    CLIPRDR_FORMAT f = {.formatId=CF_UNICODETEXT};
    CLIPRDR_FORMAT_LIST list = {.common.msgType=CB_FORMAT_LIST,.numFormats=1,.formats=&f};
    return c->ServerFormatList(c,&list);
}
static UINT on_request(CliprdrServerContext *c, const CLIPRDR_FORMAT_DATA_REQUEST *m) {
    if (m->requestedFormatId!=CF_UNICODETEXT) return ERROR_INVALID_DATA;
    CLIPRDR_FORMAT_DATA_RESPONSE reply = {.common={CB_FORMAT_DATA_RESPONSE,CB_RESPONSE_OK,sizeof(fixture)},
        .requestedFormatData=(const BYTE *)fixture};
    return c->ServerFormatDataResponse(c,&reply);
}
static BOOL start_clip(testPeerContext *ctx) {
    const UINT32 flags = freerdp_settings_get_uint32(ctx->_p.settings, FreeRDP_PerformanceFlags);
    fprintf(stderr,"wallpaper requested=%d\n", (flags & PERF_DISABLE_WALLPAPER) == 0);
    fprintf(stderr,"audio client=%d server=%d microphone=%d\n",
            freerdp_settings_get_bool(ctx->_p.settings, FreeRDP_AudioPlayback),
            freerdp_settings_get_bool(ctx->_p.settings, FreeRDP_RemoteConsoleAudio),
            freerdp_settings_get_bool(ctx->_p.settings, FreeRDP_AudioCapture));
    if (!WTSVirtualChannelManagerIsChannelJoined(ctx->vcm,"cliprdr")) return TRUE;
    CliprdrServerContext *c=cliprdr_server_context_new(ctx->vcm);
    if (!c) return FALSE;
    ctx->test_clip=c;
    c->rdpcontext=&ctx->_p;
    c->ClientFormatList=on_list;
    c->ClientFormatDataResponse=on_data;
    c->ClientFormatDataRequest=on_request;
    return c->Start(c)==0;
}
static void stop_clip(testPeerContext *ctx) {
    CliprdrServerContext *c=ctx->test_clip;
    if (c) { c->Stop(c); cliprdr_server_context_free(c); }
}
