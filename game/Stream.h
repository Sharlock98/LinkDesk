#pragma once
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <Limelight.h>

// The upstream engine owns one active stream per process. All callbacks may
// arrive off the main thread. The client owns the owner pointer through stop.
typedef struct {
    void *owner;
    void (*stage)(void *owner, int stage);
    void (*ended)(void *owner, int status);
    void (*poorNetwork)(void *owner, bool poor);
    void (*audioError)(void *owner);
    void (*format)(void *owner, int codec, int width, int height);
    void (*received)(void *owner, int number, int bytes, uint16_t hostTime);
    void (*frame)(void *owner, CVPixelBufferRef buffer, double decodeMs, double pts);
} LDGameCallbacks;

typedef struct {
    int width, height, fps, bitrateKbps, displayHz;
    bool hevc, sound;
    uint8_t key[16];
    uint8_t iv[16];
} LDGameOptions;

int ld_game_start(const char *host, const char *version, const char *gfe, const char *rtsp,
                  int codecMask, LDGameOptions options, LDGameCallbacks callbacks);
void ld_game_stop(void);
void ld_game_silence_logs(void);
void ld_audio_buffer_ms(int milliseconds);
uint64_t ld_audio_output_frames(void);
uint64_t ld_audio_gap_frames(void);
int ld_game_private_key(const char *pem, uint8_t *buffer, size_t capacity);
bool ld_game_random(LDGameOptions *options);
