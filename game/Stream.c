#include "Stream.h"
#include <openssl/pem.h>
#include <openssl/rand.h>
#include <openssl/crypto.h>
#include <stdlib.h>
#include <string.h>
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_media.h>
#include <sys/ioctl.h>
#include <sys/sockio.h>
#include <unistd.h>

// Match only directly connected IPv4 Wi-Fi peers. No SSID, active network
// probe or global interface change is needed. Keep the core's automatic
// address/MTU policy for DNS, off-link addresses and other interfaces.
static bool wifi_lan(const char *name) {
    struct in_addr remote;
    if (inet_pton(AF_INET, name, &remote) != 1) return false;
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return false;
    bool wifi = false;
    for (struct ifaddrs *it = list; it != NULL; it = it->ifa_next) {
        if (!(it->ifa_flags & IFF_UP) || !(it->ifa_flags & IFF_BROADCAST) ||
            !it->ifa_addr || it->ifa_addr->sa_family != AF_INET || !it->ifa_netmask) continue;
        in_addr_t addr = ((struct sockaddr_in *)it->ifa_addr)->sin_addr.s_addr;
        in_addr_t mask = ((struct sockaddr_in *)it->ifa_netmask)->sin_addr.s_addr;
        if (!mask || ((remote.s_addr ^ addr) & mask) != 0) continue;
        int fd = socket(AF_INET, SOCK_DGRAM, 0);
        if (fd < 0) break;
        struct ifmediareq media = {0};
        strlcpy(media.ifm_name, it->ifa_name, sizeof(media.ifm_name));
        wifi = ioctl(fd, SIOCGIFMEDIA, &media) == 0 && IFM_TYPE(media.ifm_active) == IFM_IEEE80211;
        close(fd);
        break;
    }
    freeifaddrs(list);
    return wifi;
}

// The core can log request metadata. Never print it (especially pairing queries).
static void quiet(const char *format, ...) {}
void ld_game_silence_logs(void) { LiSetLoggingCallback(quiet); }

// SecKeyCreateWithData needs the external RSA representation, not PKCS#8.
int ld_game_private_key(const char *pem, uint8_t *buffer, size_t capacity) {
    BIO *input = BIO_new_mem_buf(pem, -1);
    if (!input) return -1;
    EVP_PKEY *key = PEM_read_bio_PrivateKey(input, NULL, NULL, NULL);
    BIO_free(input);
    if (!key) return -1;
    int size = i2d_PrivateKey(key, NULL);
    int n = size > 0 && (size_t)size <= capacity ? i2d_PrivateKey(key, &buffer) : -1;
    EVP_PKEY_free(key);
    return n;
}

bool ld_game_random(LDGameOptions *options) {
    memset(options->iv, 0, sizeof(options->iv));
    return RAND_bytes(options->key, 16) == 1 && RAND_bytes(options->iv, 4) == 1;
}

#include "Media.h"
#include <pthread.h>

static LDGameCallbacks listener;
static pthread_mutex_t owner_lock = PTHREAD_MUTEX_INITIALIZER;

static void on_stage(int stage) {
    listener.stage(listener.owner, stage);
}

static void on_quality(int status) {
    listener.poorNetwork(listener.owner, status == CONN_STATUS_POOR);
}

static void on_termination(int status) {
    // This callback can be delivered by a detached notification thread.
    pthread_mutex_lock(&owner_lock);
    if (listener.owner) listener.ended(listener.owner, status);
    pthread_mutex_unlock(&owner_lock);
}

static void release_owner(void) {
    pthread_mutex_lock(&owner_lock);
    listener.owner = NULL;
    pthread_mutex_unlock(&owner_lock);
}

void ld_game_stop(void) {
    LiStopConnection();
    release_owner();
}

int ld_game_start(const char *host, const char *version, const char *gfe, const char *rtsp,
                  int codecMask, LDGameOptions options, LDGameCallbacks callbacks) {
    pthread_mutex_lock(&owner_lock);
    if (listener.owner || !callbacks.owner) {
        pthread_mutex_unlock(&owner_lock);
        return -1;
    }
    listener = callbacks;
    pthread_mutex_unlock(&owner_lock);
    ld_game_silence_logs();
    SERVER_INFORMATION server;
    LiInitializeServerInformation(&server);
    server.address = host;
    server.serverInfoAppVersion = version;
    server.serverInfoGfeVersion = gfe;
    server.rtspSessionUrl = rtsp;
    server.serverCodecModeSupport = codecMask;

    STREAM_CONFIGURATION config;
    LiInitializeStreamConfiguration(&config);
    config.width = options.width;
    config.height = options.height;
    config.fps = options.fps;
    config.bitrate = options.bitrateKbps;
    config.packetSize = 1392;
    // In the pinned core, REMOTE requests unmarked host traffic for both
    // streams. Separate voice and video classes on some access points
    // delayed audio by >200 ms even with continuous video. The connection
    // is still direct to the paired LAN host, with the same encryption.
    config.streamingRemotely = wifi_lan(host) ? STREAM_CFG_REMOTE : STREAM_CFG_AUTO;
    config.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
    config.supportedVideoFormats = VIDEO_FORMAT_H264 | (options.hevc ? VIDEO_FORMAT_H265 : 0);
    config.clientRefreshRateX100 = options.displayHz * 100;
    config.colorSpace = COLORSPACE_REC_709;
    config.colorRange = COLOR_RANGE_LIMITED;
    config.encryptionFlags = ENCFLG_ALL;
    memcpy(config.remoteInputAesKey, options.key, sizeof(options.key));
    memcpy(config.remoteInputAesIv, options.iv, sizeof(options.iv));

    CONNECTION_LISTENER_CALLBACKS connections;
    LiInitializeConnectionCallbacks(&connections);
    connections.stageStarting = on_stage;
    connections.connectionTerminated = on_termination;
    connections.connectionStatusUpdate = on_quality;

    DECODER_RENDERER_CALLBACKS renderer;
    LiInitializeVideoCallbacks(&renderer);
    renderer.setup = ld_video_setup;
    renderer.cleanup = ld_video_cleanup;
    renderer.submitDecodeUnit = ld_video_submit;
    // Decoding belongs on the core's decode thread, not the network thread.
    renderer.capabilities = CAPABILITY_SLICES_PER_FRAME(1);

    AUDIO_RENDERER_CALLBACKS audio;
    LiInitializeAudioCallbacks(&audio);
    audio.init = ld_audio_setup;
    audio.cleanup = ld_audio_cleanup;
    audio.decodeAndPlaySample = ld_audio_decode;
    // The Opus callback only decodes into a non-blocking SPSC ring. Using
    // the core's extra 30-packet queue can discard a whole 150 ms burst.
    audio.capabilities = CAPABILITY_DIRECT_SUBMIT | CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION;
    int ret = LiStartConnection(&server, &config, &connections, &renderer, &audio,
                                &listener, 0, &listener, options.sound);
    OPENSSL_cleanse(&config, sizeof(config));
    if (ret != 0) release_owner(); // LiStartConnection unwinds itself on failure.
    return ret;
}
