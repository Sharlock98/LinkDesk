#include "Media.h"
#include <VideoToolbox/VideoToolbox.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// One decoder per Moonlight connection. Setup and cleanup bracket the core's
// decoder thread. The VideoToolbox callback can run on another thread.
static struct {
    LDGameCallbacks callback;
    bool hevc;
    VTDecompressionSessionRef decoder;
    CMVideoFormatDescriptionRef format;
    atomic_bool broken;
    atomic_int pending;
    uint8_t *scratch;
    size_t capacity;
} video;

static void decoded(void *context, void *ref, OSStatus status, VTDecodeInfoFlags flags,
                    CVImageBufferRef image, CMTime pts, CMTime duration) {
    atomic_fetch_sub(&video.pending, 1);
    if (status != noErr) {
        atomic_store(&video.broken, true);
        return;
    }
    if (!image || (flags & kVTDecodeInfo_FrameDropped)) return;
    double ms = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - (uintptr_t)ref) / 1e6;
    video.callback.frame(video.callback.owner, image, ms, CMTimeGetSeconds(pts));
}

static void destroy_decoder(void) {
    if (video.decoder) {
        VTDecompressionSessionWaitForAsynchronousFrames(video.decoder);
        VTDecompressionSessionInvalidate(video.decoder);
        CFRelease(video.decoder);
        video.decoder = NULL;
    }
    if (video.format) { CFRelease(video.format); video.format = NULL; }
    atomic_store(&video.pending, 0);
}

void ld_video_cleanup(void) {
    destroy_decoder();
    free(video.scratch);
    video.scratch = NULL;
    video.capacity = 0;
}

int ld_video_setup(int format, int width, int height, int hz, void *context, int flags) {
    if (!context || (format != VIDEO_FORMAT_H265 && format != VIDEO_FORMAT_H264)) return -1;
    video.hevc = format == VIDEO_FORMAT_H265;
    video.callback = *(LDGameCallbacks *)context;
    atomic_store(&video.broken, false);
    video.callback.format(video.callback.owner, format, width, height);
    return 0;
}

static bool configure(const uint8_t *sets[], const size_t sizes[]) {
    CMVideoFormatDescriptionRef format = NULL;
    OSStatus status = video.hevc ?
        CMVideoFormatDescriptionCreateFromHEVCParameterSets(NULL, 3, sets, sizes, 4, NULL, &format) :
        CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, 2, sets, sizes, 4, &format);
    if (status != noErr || !format) return false;
    CMVideoDimensions dim = CMVideoFormatDescriptionGetDimensions(format);
    if (dim.width <= 0 || dim.width > 4096 || dim.height <= 0 || dim.height > 2304) {
        CFRelease(format);
        return false;
    }
    if (video.decoder && CFEqual(video.format, format) && !atomic_load(&video.broken)) {
        CFRelease(format);
        return true;
    }
    destroy_decoder();
    video.format = format;
    atomic_store(&video.broken, false);
    const void *specKey[] = {kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder};
    const void *truth[] = {kCFBooleanTrue};
    CFDictionaryRef spec = CFDictionaryCreate(NULL, specKey, truth, 1,
                                               &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    // Sunshine is asked for SDR 8-bit video range (Rec.709). Request decoder
    // surfaces Metal can sample directly without staging a 4-byte RGB image.
    int32_t pixel = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt32Type, &pixel);
    const void *keys[] = {kCVPixelBufferMetalCompatibilityKey, kCVPixelBufferPixelFormatTypeKey};
    const void *values[] = {kCFBooleanTrue, number};
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, keys, values, 2,
                                               &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    VTDecompressionOutputCallbackRecord record = {decoded, NULL};
    status = VTDecompressionSessionCreate(NULL, format, spec, attrs, &record, &video.decoder);
    CFRelease(attrs); CFRelease(number); CFRelease(spec);
    if (status != noErr) { destroy_decoder(); return false; }
    VTSessionSetProperty(video.decoder, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
    return true;
}

// Find both 3- and 4-byte Annex B prefixes, even if a packet ends midway
// through a prefix. Input is coalesced once before being handed to CoreMedia.
static size_t prefix(const uint8_t *bytes, size_t n, size_t start, size_t *payload) {
    for (size_t i = start + 2; i < n; ) {
        const uint8_t *one = memchr(bytes + i, 1, n - i);
        if (!one) break;
        i = (size_t)(one - bytes);
        if (!bytes[i - 1] && !bytes[i - 2]) {
            *payload = i + 1;
            return i - ((i >= start + 3 && bytes[i - 3] == 0) ? 3 : 2);
        }
        ++i;
    }
    return n;
}

static bool prepare(const uint8_t *src, size_t n, bool idr, uint8_t *output, size_t *used) {
    const uint8_t *sets[3] = {NULL};
    size_t sizes[3] = {0}, payload = 0;
    if (prefix(src, n, 0, &payload) == n) return false;
    bool hasSlice = false;
    while (payload < n) {
        size_t next = n;
        size_t end = prefix(src, n, payload, &next);
        const uint8_t *body = src + payload;
        size_t count = end - payload;
        if (count < (video.hevc ? 2u : 1u)) return false;
        int type = video.hevc ? ((body[0] >> 1) & 63) : (body[0] & 31);
        int index = type - (video.hevc ? 32 : 7);
        if (index >= 0 && index < (video.hevc ? 3 : 2)) {
            sets[index] = body;
            sizes[index] = count;
        } else {
            hasSlice |= video.hevc ? type < 32 : (type >= 1 && type <= 5);
            uint32_t length = htonl((uint32_t)count);
            memcpy(output + *used, &length, 4);
            memcpy(output + *used + 4, body, count);
            *used += count + 4;
        }
        payload = next;
    }
    if (!hasSlice) return false;
    if (idr && (!sets[0] || !sets[1] || (video.hevc && !sets[2]) || !configure(sets, sizes))) return false;
    return video.decoder && !atomic_load(&video.broken);
}

int ld_video_submit(PDECODE_UNIT unit) {
    if (!unit || unit->fullLength <= 0 || unit->fullLength > 16 * 1024 * 1024) return DR_NEED_IDR;
    video.callback.received(video.callback.owner, unit->frameNumber, unit->fullLength, unit->frameHostProcessingLatency);
    const size_t n = unit->fullLength;
    if (n > video.capacity) {
        uint8_t *tmp = realloc(video.scratch, n);
        if (!tmp) return DR_NEED_IDR;
        video.scratch = tmp;
        video.capacity = n;
    }
    size_t position = 0;
    for (PLENTRY e = unit->bufferList; e; e = e->next) {
        if (e->length <= 0 || !e->data || (size_t)e->length > n - position) return DR_NEED_IDR;
        memcpy(video.scratch + position, e->data, e->length);
        position += e->length;
    }
    if (position != n) return DR_NEED_IDR;
    // Each NAL needs at most one extra byte (3-byte prefix -> 4-byte length).
    uint8_t *data = malloc(n + n / 3 + 1);
    size_t used = 0;
    if (!data || !prepare(video.scratch, n, unit->frameType == FRAME_TYPE_IDR, data, &used)) {
        free(data);
        return DR_NEED_IDR;
    }
    CMBlockBufferRef block = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(NULL, data, used, kCFAllocatorMalloc, NULL,
                                           0, used, 0, &block) != noErr) {
        free(data);
        return DR_NEED_IDR;
    }
    CMSampleBufferRef sample = NULL;
    CMSampleTimingInfo timing = {kCMTimeInvalid, CMTimeMake((int64_t)unit->presentationTimeUs, 1000000), kCMTimeInvalid};
    OSStatus status = CMSampleBufferCreateReady(NULL, block, video.format, 1, 1, &timing, 1, &used, &sample);
    CFRelease(block);
    if (status != noErr) return DR_NEED_IDR;
    if (atomic_load(&video.pending) >= 3) VTDecompressionSessionWaitForAsynchronousFrames(video.decoder);
    atomic_fetch_add(&video.pending, 1);
    void *stamp = (void *)(uintptr_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    status = VTDecompressionSessionDecodeFrame(video.decoder, sample, kVTDecodeFrame_EnableAsynchronousDecompression,
                                               stamp, NULL);
    CFRelease(sample);
    if (status != noErr) {
        atomic_store(&video.broken, true);
        return DR_NEED_IDR;
    }
    return DR_OK;
}
