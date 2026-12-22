#pragma once
#include <stdint.h>
typedef struct Desk Desk;
typedef enum { DESK_AUDIO_MAC, DESK_AUDIO_WINDOWS, DESK_AUDIO_OFF } DeskAudio;
typedef struct { int32_t x, y, width, height; } DeskRect;
typedef struct {
    int32_t x, y, width, height;
    const char *codec;
    // Synchronous paint callback only. Swift copies the rectangles, never this pointer.
    const DeskRect *rects;
    int32_t count;
} DeskUpdate;
typedef struct {
    void *owner;
    int32_t (*verify)(void *, const char *, const char *, const char *);
    void (*connected)(void *);
    void (*frame)(void *, const uint8_t *, int32_t, int32_t, int32_t, DeskUpdate);
    void (*clipboard)(void *, const uint16_t *, int32_t);
    void (*cursor)(void *, const uint8_t *, int32_t, int32_t, int32_t, int32_t);
    void (*waiting)(void *, int32_t remaining_ms);
} DeskCallbacks;
Desk *desk_new(DeskCallbacks callbacks);
int32_t desk_set_config_path(Desk *, const char *path);
int32_t desk_run(Desk *, const char *host, int32_t port, const char *user, const char *domain,
                 const char *password, int32_t width, int32_t height, int32_t scale, int32_t graphics, int32_t clipboard,
                 int32_t wallpaper, DeskAudio audio);
const char *desk_error(int32_t code);
void desk_display(Desk *, int32_t width, int32_t height, int32_t scale);
void desk_close(Desk *);
void desk_close_after_input(Desk *);
void desk_free(Desk *);
void desk_key(Desk *, int32_t scan, int32_t down, int32_t repeat);
void desk_mouse(Desk *, int32_t flags, int32_t x, int32_t y);
void desk_text(Desk *, const uint16_t *, int32_t length);
int32_t desk_virtual_key(int32_t keycode);
int32_t desk_scan(int32_t keycode);
