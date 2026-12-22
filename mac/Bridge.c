#include "Bridge.h"
#include <pthread.h>
#include <stdatomic.h>
#include <freerdp/config.h>
#include <freerdp/client.h>
#include <freerdp/client/disp.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/graphics.h>
#include <freerdp/error.h>
#include <freerdp/constants.h>
#include <freerdp/transport_io.h>
#include <winpr/synch.h>
#include <winpr/sysinfo.h>
#include <winpr/clipboard.h>

typedef struct { int key, flags, x, y; } Action;
enum { QUEUE = 4096, MAX_TEXT = 1024 * 1024 };
struct Desk {
    rdpClientContext base;
    DeskCallbacks cb;
    HANDLE wake;
    atomic_bool closing;
    pTCPConnect tcpConnect;
    BOOL tcpAttempted;
    uint64_t codecCounts[RDPGFX_CODECID_MAX];
    pthread_mutex_t lock;
    Action queue[QUEUE];
    int count;
    BOOL closeAfterInput;
    DispClientContext *disp;
    DISPLAY_CONTROL_MONITOR_LAYOUT layout;
    uint64_t maxArea;
    BOOL resizePending;
    CliprdrClientContext *clip;
    BOOL ready, changed, pending, newer;
    uint16_t *local;
    int length;
    uint64_t generation, requested;
};

// CLIPRDR exchanges little-endian UTF-16. Only text is advertised to the peer.
static UINT offer(Desk *d) {
    CLIPRDR_FORMAT f = { .formatId = CF_UNICODETEXT };
    CLIPRDR_FORMAT_LIST list = { .common.msgType = CB_FORMAT_LIST, .formats = &f,
                                 .numFormats = d->length > 0 ? 1 : 0 };
    return d->clip->ClientFormatList(d->clip, &list);
}

static UINT monitor(CliprdrClientContext *c, const CLIPRDR_MONITOR_READY *unused) {
    Desk *d = c->custom;
    CLIPRDR_GENERAL_CAPABILITY_SET caps = { CB_CAPSTYPE_GENERAL, 12, CB_CAPS_VERSION_2,
                                          CB_USE_LONG_FORMAT_NAMES };
    CLIPRDR_CAPABILITIES msg = { .common.msgType = CB_CLIP_CAPS, .cCapabilitiesSets = 1,
                                 .capabilitySets = (CLIPRDR_CAPABILITY_SET *)&caps };
    UINT rc = c->ClientCapabilities(c, &msg);
    if (rc) return rc;
    pthread_mutex_lock(&d->lock);
    d->ready = TRUE;
    d->changed = FALSE;
    rc = offer(d);
    pthread_mutex_unlock(&d->lock);
    return rc;
}

static UINT request_text(Desk *d) {
    CLIPRDR_FORMAT_DATA_REQUEST req = { .common.msgType = CB_FORMAT_DATA_REQUEST,
                                        .requestedFormatId = CF_UNICODETEXT };
    d->requested = d->generation;
    d->pending = TRUE;
    return d->clip->ClientFormatDataRequest(d->clip, &req);
}

static UINT formats(CliprdrClientContext *c, const CLIPRDR_FORMAT_LIST *msg) {
    Desk *d = c->custom;
    CLIPRDR_FORMAT_LIST_RESPONSE ok = { .common = { CB_FORMAT_LIST_RESPONSE, CB_RESPONSE_OK, 0 } };
    UINT rc = c->ClientFormatListResponse(c, &ok);
    if (rc) return rc;
    pthread_mutex_lock(&d->lock);
    d->generation++;
    d->newer = FALSE;
    for (UINT32 i = 0; i < msg->numFormats; ++i) {
        if (msg->formats[i].formatId != CF_UNICODETEXT) continue;
        if (d->pending) d->newer = TRUE;
        else rc = request_text(d);
        break;
    }
    pthread_mutex_unlock(&d->lock);
    return rc;
}

static UINT receive_text(CliprdrClientContext *c, const CLIPRDR_FORMAT_DATA_RESPONSE *msg) {
    Desk *d = c->custom;
    UINT rc = 0;
    pthread_mutex_lock(&d->lock);
    UINT32 size = msg->common.dataLen;
    BOOL deliver = (d->pending && d->requested == d->generation && (msg->common.msgFlags & CB_RESPONSE_OK)
        && size >= 2 && size <= 2*(MAX_TEXT+1) && !(size % 2) && msg->requestedFormatData);
    d->pending = FALSE;
    if (d->newer) { d->newer = FALSE; rc = request_text(d); }
    pthread_mutex_unlock(&d->lock);
    if (deliver) d->cb.clipboard(d->cb.owner, (const uint16_t *)msg->requestedFormatData, size / 2);
    return rc;
}

static UINT send_text(CliprdrClientContext *c, const CLIPRDR_FORMAT_DATA_REQUEST *msg) {
    Desk *d = c->custom;
    CLIPRDR_FORMAT_DATA_RESPONSE reply = { .common = { CB_FORMAT_DATA_RESPONSE, CB_RESPONSE_FAIL, 0 } };
    pthread_mutex_lock(&d->lock);
    if (d->length && msg->requestedFormatId == CF_UNICODETEXT) {
        reply.common.msgFlags = CB_RESPONSE_OK;
        reply.common.dataLen = (d->length + 1) * 2;
        reply.requestedFormatData = (const BYTE *)d->local;
    }
    UINT rc = c->ClientFormatDataResponse(c, &reply);
    pthread_mutex_unlock(&d->lock);
    return rc;
}

static UINT caps(CliprdrClientContext *c, const CLIPRDR_CAPABILITIES *m) { return 0; }
static UINT ack(CliprdrClientContext *c, const CLIPRDR_FORMAT_LIST_RESPONSE *m) { return 0; }
// Send a single-monitor request from the RDP worker once Windows advertises support.
static UINT display_caps(DispClientContext *c, UINT32 monitors, UINT32 a, UINT32 b) {
    Desk *d = c->custom;
    pthread_mutex_lock(&d->lock);
    d->disp = c;
    d->maxArea = monitors ? (uint64_t)a * b : 0;
    SetEvent(d->wake);
    pthread_mutex_unlock(&d->lock);
    return 0;
}
void desk_display(Desk *d, int32_t w, int32_t h, int32_t scale) {
    if (w < 200 || h < 200 || w > 8192 || h > 8192 || w % 2 || scale < 100 || scale > 200) return;
    pthread_mutex_lock(&d->lock);
    d->layout = (DISPLAY_CONTROL_MONITOR_LAYOUT){
        .Flags = DISPLAY_CONTROL_MONITOR_PRIMARY, .Width = w, .Height = h,
        .PhysicalWidth = w * 2540 / (96 * scale), .PhysicalHeight = h * 2540 / (96 * scale),
        .DesktopScaleFactor = scale, .DeviceScaleFactor = scale >= 175 ? 180 : (scale > 100 ? 140 : 100)
    };
    d->resizePending = TRUE;
    SetEvent(d->wake);
    pthread_mutex_unlock(&d->lock);
}
static void channel_up(void *ctx, const ChannelConnectedEventArgs *e) {
    Desk *d = ctx;
    if (!strcmp(e->name, DISP_DVC_CHANNEL_NAME) && e->pInterface) {
        DispClientContext *c = e->pInterface;
        c->custom = ctx;
        c->DisplayControlCaps = display_caps;
        return;
    }
    if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME)) {
        freerdp_client_OnChannelConnectedEventHandler(ctx, e);
        return;
    }
    CliprdrClientContext *c = e->pInterface;
    c->custom = ctx;
    c->ServerCapabilities = caps;
    c->MonitorReady = monitor;
    c->ServerFormatList = formats;
    c->ServerFormatListResponse = ack;
    c->ServerFormatDataResponse = receive_text;
    c->ServerFormatDataRequest = send_text;
    d->clip = c;
}
static void channel_down(void *ctx, const ChannelDisconnectedEventArgs *e) {
    if (!strcmp(e->name, DISP_DVC_CHANNEL_NAME)) {
        Desk *d = ctx;
        pthread_mutex_lock(&d->lock);
        d->disp = NULL;
        pthread_mutex_unlock(&d->lock);
        return;
    }
    if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME)) {
        freerdp_client_OnChannelDisconnectedEventHandler(ctx, e);
        return;
    }
    Desk *d = ctx;
    pthread_mutex_lock(&d->lock);
    d->clip = NULL;
    d->ready = FALSE;
    pthread_mutex_unlock(&d->lock);
}

static BOOL begin(rdpContext *ctx) {
    HGDI_WND window = ctx->gdi->primary->hdc->hwnd;
    window->invalid->null = TRUE;
    window->ninvalid = 0; // FreeRDP appends a rectangle for every invalidation.
    return TRUE;
}
// FreeRDP's first stats slots count actual surface commands by codec ID.
// Read on the paint thread, never retain the channel context in the UI.
static const char *paint_codec(Desk *d, RdpgfxClientContext *gfx) {
    if (!gfx) return NULL;
    static const char *const names[RDPGFX_CODECID_MAX] = {
        [RDPGFX_CODECID_UNCOMPRESSED] = "RGB", [RDPGFX_CODECID_CAVIDEO] = "RemoteFX",
        [RDPGFX_CODECID_CLEARCODEC] = "ClearCodec", [RDPGFX_CODECID_PLANAR] = "Planar",
        [RDPGFX_CODECID_CAPROGRESSIVE] = "Progressive",
        [RDPGFX_CODECID_CAPROGRESSIVE_V2] = "Progressive v2",
        [RDPGFX_CODECID_AVC420] = "AVC420", [RDPGFX_CODECID_AVC444] = "AVC444",
        [RDPGFX_CODECID_AVC444v2] = "AVC444 v2"
    };
    const char *name = NULL;
    uint64_t most = 0;
    for (size_t i = 0; i < RDPGFX_CODECID_MAX; i++) {
        if (!names[i]) continue;
        uint64_t n = rdpgfx_stats_value_for_index(gfx, i);
        uint64_t delta = n >= d->codecCounts[i] ? n - d->codecCounts[i] : n;
        d->codecCounts[i] = n;
        if (delta > most) { most = delta; name = names[i]; }
    }
    return name;
}
static BOOL paint(rdpContext *ctx) {
    Desk *d = (Desk *)ctx;
    rdpGdi *g = ctx->gdi;
    const GDI_RGN *r = g->primary->hdc->hwnd->invalid;
    if (!r->null) {
        DeskUpdate update = {r->x, r->y, r->w, r->h, paint_codec(d, g->gfx), NULL, 0};
        // Preserve separate damage for e.g. video + taskbar. A very fragmented
        // update is cheaper to copy as its enclosing rectangle.
        const GDI_WND *window = g->primary->hdc->hwnd;
        DeskRect rects[64];
        if (window->cinvalid && window->ninvalid > 1 && window->ninvalid <= 64 &&
            (UINT32)window->ninvalid <= window->count) {
            for (int i=0; i<window->ninvalid; ++i) {
                const GDI_RGN *part = &window->cinvalid[i];
                rects[i] = (DeskRect){part->x, part->y, part->w, part->h};
            }
            update.rects = rects;
            update.count = window->ninvalid;
        }
        d->cb.frame(d->cb.owner, g->primary_buffer, g->width, g->height, g->stride, update);
    }
    return TRUE;
}
static BOOL resize(rdpContext *ctx) {
    UINT32 w = freerdp_settings_get_uint32(ctx->settings, FreeRDP_DesktopWidth);
    UINT32 h = freerdp_settings_get_uint32(ctx->settings, FreeRDP_DesktopHeight);
    rdpGdi *g = ctx->gdi;
    const BOOL changed = w != (UINT32)g->width || h != (UINT32)g->height;
    if (!w || !h || w > 8192 || h > 8192 || !gdi_resize(g, w, h)) return FALSE;
    // FreeRDP resets GFX surfaces to 0xff. Windows can omit unchanged white
    // tiles, so the newly allocated primary must start with that same background.
    if (changed && g->gfx) {
        memset(g->primary_buffer, 0xff, (size_t)g->stride * h);
        RECTANGLE_16 area = {0, 0, (UINT16)(w - 1), (UINT16)(h - 1)};
        if (ctx->update->RefreshRect) {
            BOOL requested = ctx->update->RefreshRect(ctx, 1, &area);
            (void)requested;
        }
    }
    return TRUE;
}
static BOOL cursor(rdpContext *ctx, rdpPointer *p) {
    Desk *d = (Desk *)ctx;
    if (!p->width || !p->height || p->width > 512 || p->height > 512) return TRUE;
    BYTE *data = calloc(p->width * p->height, 4);
    if (data && freerdp_image_copy_from_pointer_data(data, PIXEL_FORMAT_RGBA32, p->width*4,
        0, 0, p->width, p->height, p->xorMaskData, p->lengthXorMask, p->andMaskData,
        p->lengthAndMask, p->xorBpp, &ctx->gdi->palette))
        d->cb.cursor(d->cb.owner, data, p->width, p->height, p->xPos, p->yPos);
    free(data);
    return TRUE;
}
static BOOL arrow(rdpContext *ctx) {
    Desk *d = (Desk *)ctx;
    d->cb.cursor(d->cb.owner, NULL, 0, 0, 0, 0);
    return TRUE;
}
static BOOL before(freerdp *rdp) {
    return PubSub_SubscribeChannelConnected(rdp->context->pubSub, channel_up) >= 0 &&
           PubSub_SubscribeChannelDisconnected(rdp->context->pubSub, channel_down) >= 0;
}
static BOOL after(freerdp *rdp) {
    rdpContext *ctx = rdp->context;
    if (!gdi_init(rdp, PIXEL_FORMAT_BGRA32)) return FALSE;
    ctx->update->BeginPaint = begin;
    ctx->update->EndPaint = paint;
    ctx->update->DesktopResize = resize;
    rdpPointer pointer = { .size = sizeof(rdpPointer), .Set = cursor, .SetDefault = arrow, .SetNull = arrow };
    graphics_register_pointer(ctx->graphics, &pointer);
    return TRUE;
}
static void ended(freerdp *rdp) {
    PubSub_UnsubscribeChannelConnected(rdp->context->pubSub, channel_up);
    PubSub_UnsubscribeChannelDisconnected(rdp->context->pubSub, channel_down);
    gdi_free(rdp);
}
static DWORD verify(freerdp *r, const char *host, UINT16 port, const char *cn, const char *subj,
                    const char *issuer, const char *fp, DWORD flags) {
    Desk *d = (Desk *)r->context;
    return d->cb.verify(d->cb.owner, host, fp, NULL);
}
static DWORD changed_cert(freerdp *r, const char *host, UINT16 port, const char *cn, const char *subj,
                          const char *issuer, const char *fp, const char *oldSubject,
                          const char *oldIssuer, const char *oldFP, DWORD flags) {
    Desk *d = (Desk *)r->context;
    return d->cb.verify(d->cb.owner, host, fp, oldFP);
}
static BOOL auth(freerdp *r, char **user, char **password, char **domain, rdp_auth_reason reason) {
    return user && *user && password && *password;
}
static BOOL init(freerdp *rdp, rdpContext *ctx) {
    rdp->PreConnect = before;
    rdp->PostConnect = after;
    rdp->PostDisconnect = ended;
    rdp->VerifyCertificateEx = verify;
    rdp->VerifyChangedCertificateEx = changed_cert;
    rdp->AuthenticateEx = auth;
    return TRUE;
}

Desk *desk_new(DeskCallbacks cb) {
    RDP_CLIENT_ENTRY_POINTS ep = { .Version = RDP_CLIENT_INTERFACE_VERSION,
        .Size = sizeof(ep), .ContextSize = sizeof(Desk), .ClientNew = init };
    Desk *d = (Desk *)freerdp_client_context_new(&ep);
    if (!d) return NULL;
    d->cb = cb;
    pthread_mutex_init(&d->lock, NULL);
    atomic_init(&d->closing, false);
    d->wake = CreateEvent(NULL, TRUE, FALSE, NULL);
    if (!d->wake) { desk_free(d); return NULL; }
    return d;
}
int32_t desk_set_config_path(Desk *d, const char *path) {
    return d && path && *path &&
           freerdp_settings_set_string(d->base.context.settings, FreeRDP_ConfigPath, path);
}
static void enqueue(Desk *d, Action a) {
    pthread_mutex_lock(&d->lock);
    if (!a.key && a.flags == PTR_FLAGS_MOVE && d->count &&
        d->queue[d->count-1].flags == PTR_FLAGS_MOVE && !d->queue[d->count-1].key)
        d->queue[d->count-1] = a;
    else if (d->count < QUEUE) d->queue[d->count++] = a;
    else atomic_store(&d->closing, true);
    SetEvent(d->wake);
    pthread_mutex_unlock(&d->lock);
}
void desk_mouse(Desk *d, int32_t flags, int32_t x, int32_t y) { enqueue(d, (Action){0,flags,x,y}); }
void desk_key(Desk *d, int32_t scan, int32_t down, int32_t repeat) { enqueue(d, (Action){scan,down,repeat,0}); }
void desk_text(Desk *d, const uint16_t *text, int32_t n) {
    if (n < 0 || n > MAX_TEXT || !text) n = 0;
    uint16_t *copy = calloc(n+1, sizeof(uint16_t));
    if (!copy) return;
    if (n) memcpy(copy, text, n*2);
    pthread_mutex_lock(&d->lock);
    free(d->local);
    d->local = copy;
    d->length = n;
    d->generation++;
    d->newer = FALSE;
    d->changed = TRUE;
    SetEvent(d->wake);
    pthread_mutex_unlock(&d->lock);
}
static BOOL flush(Desk *d) {
    Action actions[QUEUE];
    pthread_mutex_lock(&d->lock);
    int count = d->count;
    BOOL closeAfterInput = d->closeAfterInput;
    memcpy(actions, d->queue, sizeof(Action) * count);
    d->count = 0;
    ResetEvent(d->wake);
    if (d->disp && d->resizePending) {
        d->resizePending = FALSE;
        if ((uint64_t)d->layout.Width * d->layout.Height <= d->maxArea) {
            // A failed request leaves the existing desktop usable, scaled locally.
            UINT status = d->disp->SendMonitorLayout(d->disp, 1, &d->layout);
            (void)status;
        }
    }
    if (d->changed && d->ready && d->clip) {
        d->changed = FALSE;
        offer(d);
    }
    pthread_mutex_unlock(&d->lock);
    rdpInput *input = d->base.context.input;
    for (int i=0; i<count; ++i) {
        Action a = actions[i];
        if (a.key) {
            if (!freerdp_input_send_keyboard_event_ex(input, a.flags, a.x, a.key)) return FALSE;
        } else if (!freerdp_input_send_mouse_event(input, a.flags, a.x, a.y)) return FALSE;
    }
    if (closeAfterInput) {
        // Only after the last key-up was written. Allow Explorer to dispatch
        // the shortcut before the session is locked, without blocking AppKit.
        Sleep(800);
        return FALSE;
    }
    return TRUE;
}
void desk_close_after_input(Desk *d) {
    pthread_mutex_lock(&d->lock);
    d->closeAfterInput = TRUE;
    SetEvent(d->wake);
    pthread_mutex_unlock(&d->lock);
}
void desk_close(Desk *d) {
    atomic_store(&d->closing, true);
    SetEvent(d->wake);
    freerdp_abort_connect_context(&d->base.context);
}
void desk_free(Desk *d) {
    if (d->wake) CloseHandle(d->wake);
    pthread_mutex_destroy(&d->lock);
    free(d->local);
    freerdp_client_context_free(&d->base.context);
}
const char *desk_error(int32_t code) {
    return code < 0 ? "RDP initialization failed" : freerdp_get_last_error_string(code);
}

// A sleeping PC may wake on the first SYN but accept TCP connections only later.
// Retry the initial socket only. Return the connected socket straight to FreeRDP,
// so certificate validation and NLA are never part of the retry loop.
static int connect_initial_socket(rdpContext *ctx, rdpSettings *settings, const char *host,
                                  int port, DWORD timeout) {
    Desk *d = (Desk *)ctx;
    if (d->tcpAttempted)
        return d->tcpConnect(ctx, settings, host, port, timeout);
    d->tcpAttempted = TRUE;
    const UINT64 deadline = GetTickCount64() + 45000;
    BOOL waiting = FALSE;
    while (!atomic_load(&d->closing)) {
        UINT64 now = GetTickCount64();
        if (now >= deadline) break;
        DWORD remaining = (DWORD)(deadline - now);
        int fd = d->tcpConnect(ctx, settings, host, port, MIN(timeout, remaining));
        if (fd >= 0) {
            if (waiting && d->cb.waiting) d->cb.waiting(d->cb.owner, 0);
            return fd;
        }
        if (freerdp_get_last_error(ctx) != FREERDP_ERROR_CONNECT_FAILED ||
            atomic_load(&d->closing)) break;
        now = GetTickCount64();
        if (now >= deadline) break;
        remaining = (DWORD)(deadline - now);
        if (!waiting && d->cb.waiting) d->cb.waiting(d->cb.owner, (int32_t)remaining);
        waiting = TRUE;
        if (WaitForSingleObject(freerdp_abort_event(ctx), MIN(2000u, remaining)) != WAIT_TIMEOUT)
            break;
    }
    return -1;
}

int32_t desk_run(Desk *d, const char *host, int32_t port, const char *user, const char *domain,
                 const char *password, int32_t w, int32_t h, int32_t scale, int32_t graphics, int32_t clipboard,
                 int32_t wallpaper, DeskAudio audio) {
    rdpContext *ctx = &d->base.context;
    rdpSettings *s = ctx->settings;
#define S(key,v) if (!freerdp_settings_set_string(s,FreeRDP_##key,v)) return -1
#define I(key,v) if (!freerdp_settings_set_uint32(s,FreeRDP_##key,v)) return -1
#define B(key,v) if (!freerdp_settings_set_bool(s,FreeRDP_##key,v)) return -1
    if (!freerdp_set_connection_type(s, CONNECTION_TYPE_LAN)) return -1;
    S(ServerHostname, host); I(ServerPort, port);
    S(Username, user); S(Password, password);
    if (domain && *domain) { S(Domain, domain); }
    B(UseCommonStdioCallbacks, FALSE); B(CertificateCallbackPreferPEM, FALSE);
    B(NlaSecurity, TRUE); B(RdpSecurity, FALSE); B(TlsSecurity, FALSE);
    I(TcpConnectTimeout, 8000); I(DesktopWidth,w); I(DesktopHeight,h); I(ColorDepth,32);
    if (scale > 100 && scale <= 200) {
        I(DesktopScaleFactor, scale);
        I(DeviceScaleFactor, scale >= 175 ? 180 : 140);
    }
    B(SupportDisplayControl, TRUE);
    I(KeyboardLayout, 0x409); B(RedirectClipboard,clipboard);
    // FreeRDP uses AudioPlayback to load RDPSND for client-side playback.
    B(AudioPlayback, audio == DESK_AUDIO_MAC);
    B(RemoteConsoleAudio, audio == DESK_AUDIO_WINDOWS);
    B(AudioCapture,FALSE); B(RedirectDrives,FALSE);
    B(FastPathInput,TRUE); B(FastPathOutput,TRUE);
    B(SupportGraphicsPipeline, graphics != 2); B(RemoteFxCodec, TRUE);
    B(GfxH264, graphics != 2); B(GfxAVC444,graphics == 1); B(GfxAVC444v2,graphics == 1);
    B(DisableMenuAnims, graphics == 0); B(DisableWallpaper, !wallpaper);
    if (graphics == 1) {
        // Preserve chroma and gradients when Windows falls back to NSCodec or bitmaps.
        I(NSCodecColorLossLevel, 1);
        B(NSCodecAllowSubsampling, FALSE);
        B(DrawAllowColorSubsampling, FALSE);
        B(NSCodecAllowDynamicColorFidelity, FALSE);
        B(DrawAllowDynamicColorFidelity, FALSE);
        B(AllowFontSmoothing, TRUE);
    }
    I(FrameAcknowledge, 2);
    freerdp_performance_flags_make(s);
    const rdpTransportIo *defaults = freerdp_get_io_callbacks(ctx);
    if (!defaults || !defaults->TCPConnect) return -1;
    rdpTransportIo io = *defaults;
    d->tcpConnect = io.TCPConnect;
    io.TCPConnect = connect_initial_socket;
    if (!freerdp_set_io_callbacks(ctx, &io)) return -1;
    if (atomic_load(&d->closing)) return 0;
    BOOL ok = freerdp_connect(ctx->instance);
    if (ok && !atomic_load(&d->closing)) {
        d->cb.connected(d->cb.owner);
        while (!atomic_load(&d->closing) && !freerdp_shall_disconnect_context(ctx)) {
            HANDLE handles[64] = {0};
            DWORD n = freerdp_get_event_handles(ctx, handles, 63);
            if (!n || n > 63) break;
            handles[n] = d->wake;
            if (WaitForMultipleObjects(n+1, handles, FALSE, INFINITE) == WAIT_FAILED) break;
            if (atomic_load(&d->closing) || !flush(d) || !freerdp_check_event_handles(ctx)) break;
        }
    }
    int32_t result = freerdp_get_last_error(ctx);
    freerdp_disconnect(ctx->instance);
    return !ok && !result ? -1 : result;
}

#include <winpr/input.h>
int32_t desk_virtual_key(int32_t keycode) {
    return GetVirtualKeyCodeFromKeycode(keycode, WINPR_KEYCODE_TYPE_APPLE);
}

int32_t desk_scan(int32_t keycode) {
    return GetVirtualScanCodeFromVirtualKeyCode(desk_virtual_key(keycode), 4);
}
