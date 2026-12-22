#pragma once
#include "Stream.h"
int ld_video_setup(int format, int width, int height, int hz, void *context, int flags);
int ld_video_submit(PDECODE_UNIT unit);
void ld_video_cleanup(void);
int ld_audio_setup(int configuration, const POPUS_MULTISTREAM_CONFIGURATION opus, void *context, int flags);
void ld_audio_decode(char *bytes, int size);
void ld_audio_cleanup(void);
