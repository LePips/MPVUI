#import "TestAudioSession.h"
#include <assert.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>

#undef TARGET_OS_TV
#define TARGET_OS_TV TEST_TV
#define MPMAX(a, b) ((a) > (b) ? (a) : (b))
#define MPMIN(a, b) ((a) < (b) ? (a) : (b))
#define MP_TIME_MS_TO_NS(x) ((int64_t)(x) * 1000000LL)
#define MP_TIME_NS_TO_S(x) ((x) / 1e9)
#define MP_NOPTS_VALUE (-0x1p63)
#define MP_STATS(...) ((void)0)
#define MP_WARN(...) ((void)0)
#define MP_VERBOSE(...) ((void)0)
#define MP_ERR(...) ((void)0)

struct buffer_state {
    int lock;
    bool playing, paused, hw_paused;
    int64_t device_clock_time_ns, device_delay_ns, paused_delay_ns, end_time_ns;
    int64_t pcm_video_sample_ns;
    double device_clock_rate;
    int *queue, *pending;
};
struct ao {
    struct buffer_state *buffer_state;
    struct {
        bool write;
    } *driver;
    int samplerate;
    bool device_clock;
    atomic_bool initial_pcm_video_sync;
    int event;
    _Atomic int64_t shared_display_latency_ns;
};
struct mp_pcm_state {
    double delay;
};
static int64_t now;
static int64_t mp_time_ns(void) { return now; }
static void mp_mutex_lock(int *lock) { assert((*lock)++ == 0); }
static void mp_mutex_unlock(int *lock) { assert(--(*lock) == 0); }
static int mp_async_queue_get_samples(int *queue) { return *queue; }
static int mp_aframe_get_size(int *frame) { return *frame; }
static void get_dev_state(struct ao *ao, struct mp_pcm_state *state) {
    (void)ao;
    state->delay = 0.1;
}
static bool ao_untimed(struct ao *ao) {
    (void)ao;
    return false;
}
static bool ao_uses_device_clock(struct ao *ao) { return ao->device_clock; }
static void ao_request_reload(struct ao *ao) { (void)ao; }

enum { VS_NONE, VS_DEFAULT, VS_DISPLAY_RESAMPLE };
enum { STATUS_READY, STATUS_PLAYING, STATUS_DRAINING, STATUS_EOF };
enum {
    VO_CAP_UNTIMED = 1,
    AO_EVENT_PCM_FALLBACK,
    AO_EVENT_PCM_RECOVERY,
    MPSEEK_EXACT,
    MPSEEK_ABSOLUTE,
    PT_ERROR,
    MPV_ERROR_AO_INIT_FAILED
};
struct vo {
    struct {
        int caps;
        const char *name;
    } *driver;
    struct {
        int video_sync;
    } *opts;
};
struct MPOpts {
    double autosync, audio_delay, default_max_pts_correction;
    bool untimed, initial_audio_sync;
};
struct mp_decoder_wrapper {
    bool passthrough;
    int restarts;
};
struct ao_chain {
    double last_out_pts;
    bool spdif_failed, spdif_passthrough;
    bool pcm_recovery_attempted;
    double pcm_recovery_pts;
    struct {
        int *f;
    } *filter;
    struct {
        struct mp_decoder_wrapper *dec;
    } *track;
};
struct MPContext {
    struct ao *ao;
    struct ao_chain *ao_chain;
    struct vo *video_out;
    struct MPOpts *opts;
    struct {
        bool is_sparse;
    } *vo_chain;
    struct {
        bool seekable;
    } *demuxer;
    struct {
        int type;
    } seek, current_seek;
    int audio_status, video_status, play_dir, error_playing, stop_play;
    bool display_sync_active, drop_message_shown, hrseek_active;
    double audio_speed, video_speed, video_pts, delay, time_frame, last_av_difference;
    double total_avsync_change;
    double playback_pts, hrseek_pts;
    double queued_seek;
};

// The reload test observes the seek issued to the demuxer while the old AO
// still has a valid clock. The remaining calls tear down the simulated AO.
static bool ao_query_and_reset_events(struct ao *ao, int event) {
    if (ao->event != event)
        return false;
    ao->event = 0;
    return true;
}
static void issue_refresh_seek(struct MPContext *ctx, int kind) {
    (void)ctx;
    (void)kind;
    abort();
}
static void queue_seek(struct MPContext *ctx, int type, double pts, int precision, int flags) {
    assert(type == MPSEEK_ABSOLUTE && precision == MPSEEK_EXACT && flags == 0);
    ctx->queued_seek = pts;
}
static void ao_reset(struct ao *ao) { ao->buffer_state->playing = false; }
static void uninit_audio_out(struct MPContext *ctx) { ctx->ao = NULL; }
static void reinit_audio_filters(struct MPContext *ctx) { (void)ctx; }
static void reset_audio_state(struct MPContext *ctx) { (void)ctx; }
static void mp_output_chain_reset_harder(void *filter) { (void)filter; }
static void mp_filter_wakeup(void *filter) { (void)filter; }
static void mp_wakeup_core(struct MPContext *ctx) { (void)ctx; }
static void error_on_track(struct MPContext *ctx, void *track) {
    (void)ctx;
    (void)track;
    abort();
}
static void mp_decoder_wrapper_set_spdif_flag(struct mp_decoder_wrapper *dec, bool flag) { dec->passthrough = flag; }
static bool mp_decoder_wrapper_reinit(struct mp_decoder_wrapper *dec) {
    dec->restarts++;
    return true;
}

#include "video_sync.h"

static void change_route(NSString *port, double latency) {
    TestAudioSession *session = TestAudioSession.sharedInstance;
    session.portType = port;
    session.outputLatency = latency;
    [NSNotificationCenter.defaultCenter postNotificationName:AVAudioSessionRouteChangeNotification object:session];
}
static void close_observer(AVObserver *observer) {
    [observer invalidate];
    [NSNotificationCenter.defaultCenter removeObserver:observer];
    [observer release];
}
static void check_time(double actual, double expected) { assert(fabs(actual - expected) < 1e-9); }

static void test_video_and_audio_clocks(void) {
    int queued = 2400, pending = 2400;
    struct buffer_state buffer = {
        .playing = true, .device_delay_ns = 1000000000, .device_clock_rate = 0.5, .queue = &queued, .pending = &pending};
    struct ao ao = {.driver = &(__typeof__(*ao.driver)){}, .buffer_state = &buffer, .samplerate = 48000, .device_clock = true};
    struct ao_chain chain = {.last_out_pts = 10, .filter = &(__typeof__(*chain.filter)){}};
    struct MPOpts opts = {.audio_delay = 0.125, .initial_audio_sync = true};
    struct vo vo = {.opts = &(__typeof__(*vo.opts)){VS_DEFAULT}, .driver = &(__typeof__(*vo.driver)){}};
    struct MPContext ctx = {.opts = &opts,
                            .ao = &ao,
                            .ao_chain = &chain,
                            .video_out = &vo,
                            .audio_status = STATUS_PLAYING,
                            .video_status = STATUS_PLAYING,
                            .audio_speed = 2,
                            .video_speed = 2,
                            .video_pts = 8,
                            .delay = 0.25,
                            .play_dir = 1,
                            .demuxer = &(__typeof__(*ctx.demuxer)){true}};
    change_route(AVAudioSessionPortHDMI, 0.29);
    AVObserver *observer = [[AVObserver alloc] initWithAO:&ao];

    // At half device-clock rate, 200 ms elapsed consumes 100 ms of device
    // queue. Playback at 2x maps each second of output delay to two media seconds.
    now = 200000000;
    check_time(ao_get_delay(&ao), 1.0); // 900 ms device plus 100 ms software
    check_time(playing_audio_pts(&ctx), 8.0);
    double video_delay = TEST_TV ? 0.71 : 1.0;
    // Decoder EOF leaves the same samples queued. Both scheduling and
    // reported drift must still include the device clock during drain.
    for (int status = STATUS_PLAYING; status <= STATUS_DRAINING; status++) {
        ctx.audio_status = status;
        ctx.time_frame = ctx.last_av_difference = 0;
        vo.opts->video_sync = VS_DEFAULT;
        ctx.display_sync_active = false;
        update_avsync_before_frame(&ctx);
        check_time(ctx.time_frame, video_delay - ctx.delay / ctx.video_speed);
        vo.opts->video_sync = VS_DISPLAY_RESAMPLE;
        ctx.display_sync_active = true;
        update_av_diff(&ctx, 0.05);
        check_time(ctx.last_av_difference, 10.0 - 2 * video_delay - 8.0 + 0.125 + 0.05);
    }
    buffer.playing = false;
    assert(!has_audio_clock(&ctx));
    buffer.playing = true;
    ao.device_clock = false;
    assert(!has_audio_clock(&ctx));
    ao.device_clock = true;
    ctx.audio_status = STATUS_PLAYING;

    // A parked native clock can still have 100 ms to play. Display delay
    // saturates at zero for that component and leaves software buffers intact.
    buffer.device_clock_rate = 0;
    buffer.device_delay_ns = 100000000;
    check_time(ao_get_delay_for_video(&ao), TEST_TV ? 0.1 : 0.2);
    queued = pending = 0;
    check_time(ao_get_delay_for_video(&ao), TEST_TV ? 0 : 0.1);
    check_time(playing_audio_pts(&ctx), 9.8);
    change_route(@"AirPlay", 0.29);
    check_time(ao_get_delay_for_video(&ao), 0.1);
    check_time(playing_audio_pts(&ctx), 9.8);

    // An HDMI renderer flush can request reopening before the route changes.
    change_route(AVAudioSessionPortHDMI, 0.29);
    ctx.queued_seek = MP_NOPTS_VALUE;
    reload_audio_output(&ctx);
    check_time(ctx.queued_seek, 9.8);
    close_observer(observer);
}

static void test_initial_pcm_alignment(void) {
    struct ao ao = {.device_clock = true};
    struct ao_chain chain = {.last_out_pts = 10.04};
    struct MPOpts opts = {.initial_audio_sync = true, .default_max_pts_correction = -1};
    struct vo vo = {.opts = &(__typeof__(*vo.opts)){VS_DEFAULT}, .driver = &(__typeof__(*vo.driver)){.name = "avfoundation"}};
    struct MPContext ctx = {.opts = &opts, .ao = &ao, .ao_chain = &chain, .video_out = &vo, .audio_status = STATUS_PLAYING};
    atomic_store(&ao.initial_pcm_video_sync, true);
    adjust_sync(&ctx, 10, 1.0 / 24);
    check_time(ctx.delay, 0.04);
    check_time(ctx.total_avsync_change, 0.04);

    // Subsequent frames keep mpv's drift correction. The next seek can
    // establish a fresh phase, subject to explicit limits and discontinuities.
    ctx.delay = 0;
    adjust_sync(&ctx, 10, 1.0 / 24);
    check_time(ctx.delay, 0.004);
    atomic_store(&ao.initial_pcm_video_sync, true);
    opts.default_max_pts_correction = 0.001;
    ctx.delay = 0;
    adjust_sync(&ctx, 10, 1.0 / 24);
    check_time(ctx.delay, 0.001);
    atomic_store(&ao.initial_pcm_video_sync, true);
    opts.default_max_pts_correction = -1;
    ctx.delay = 0;
    adjust_sync(&ctx, 9, 1.0 / 24);
    check_time(ctx.delay, 0.4 / 24);
    atomic_store(&ao.initial_pcm_video_sync, true);
    vo.driver->name = "gpu-next";
    ctx.delay = 0;
    adjust_sync(&ctx, 10, 1.0 / 24);
    check_time(ctx.delay, 0.004);
}

static void test_pcm_video_deadlines(void) {
    int queued = 4800;
    struct buffer_state buffer = {.playing = true, .queue = &queued};
    struct ao ao = {.driver = &(__typeof__(*ao.driver)){}, .buffer_state = &buffer, .samplerate = 48000, .device_clock = true};
    struct MPOpts opts = {0};
    struct vo vo = {.opts = &(__typeof__(*vo.opts)){VS_DEFAULT}, .driver = &(__typeof__(*vo.driver)){}};
    struct MPContext ctx = {
        .opts = &opts, .ao = &ao, .video_out = &vo, .audio_status = STATUS_PLAYING, .video_status = STATUS_PLAYING, .video_speed = 1};
    change_route(AVAudioSessionPortHDMI, 0.08);
    AVObserver *observer = [[AVObserver alloc] initWithAO:&ao];

    // A 24 fps stream needs evenly spaced deadlines even though the renderer
    // only reports its position every 50 ms. Keep audio on measured progress.
    const int64_t start = MP_TIME_MS_TO_NS(10000);
    const int64_t heartbeat = MP_TIME_MS_TO_NS(50);
    for (int i = 0; i < 24; i++) {
        int64_t elapsed = (int64_t)i * 1000000000 / 24;
        int64_t observed = elapsed / heartbeat * heartbeat;
        now = start + elapsed;
        buffer.pcm_video_sample_ns = TEST_TV ? start + observed : 0;
        buffer.device_delay_ns = MP_TIME_MS_TO_NS(1500) - observed;
        ctx.delay = 1.4 - MP_TIME_NS_TO_S(elapsed);
        update_avsync_before_frame(&ctx);
        check_time(ctx.time_frame, TEST_TV ? 0.12 : 0.2 + MP_TIME_NS_TO_S(elapsed - observed));
        check_time(ao_get_delay(&ao), 1.6 - MP_TIME_NS_TO_S(observed));
    }
    close_observer(observer);
    if (!TEST_TV)
        return;

    // Stop predicting after one heartbeat and its timer leeway. The HDMI
    // adjustment and interpolation must never consume software-queued audio.
    buffer.device_delay_ns = MP_TIME_MS_TO_NS(500);
    buffer.pcm_video_sample_ns = now;
    now += MP_TIME_MS_TO_NS(200);
    check_time(ao_get_delay_for_video(&ao), 0.465);
    check_time(ao_get_delay(&ao), 0.6);
    buffer.paused = true;
    check_time(ao_get_delay_for_video(&ao), 0.52);
    buffer.paused = false;
    buffer.pcm_video_sample_ns = 0;
    check_time(ao_get_delay_for_video(&ao), 0.52);
    buffer.pcm_video_sample_ns = now + MP_TIME_MS_TO_NS(1);
    check_time(ao_get_delay_for_video(&ao), 0.52);
    buffer.pcm_video_sample_ns = now - heartbeat;
    buffer.device_delay_ns = MP_TIME_MS_TO_NS(90);
    check_time(ao_get_delay_for_video(&ao), 0.1);
    check_time(ao_get_delay(&ao), 0.19);
    buffer.playing = false;
    check_time(ao_get_delay_for_video(&ao), 0.1);
}

static void test_route_reload_with_audio_delay(void) {
    int queued = 0;
    struct buffer_state buffer = {.device_delay_ns = 500000000, .queue = &queued};
    struct ao ao = {.driver = &(__typeof__(*ao.driver)){}, .buffer_state = &buffer, .samplerate = 48000, .device_clock = true};
    struct ao_chain chain = {.last_out_pts = 30.5, .filter = &(__typeof__(*chain.filter)){}};
    struct MPOpts opts = {.initial_audio_sync = true};
    struct MPContext ctx = {.opts = &opts,
                            .ao_chain = &chain,
                            .audio_status = STATUS_PLAYING,
                            .audio_speed = 1,
                            .play_dir = 1,
                            .hrseek_active = true,
                            .demuxer = &(__typeof__(*ctx.demuxer)){true}};
    enum { AUDIO_ONLY, COVER_ART, FINISHED_VIDEO, SYNC_DISABLED, TIMED_VIDEO };
    for (int mode = AUDIO_ONLY; mode <= TIMED_VIDEO; mode++) {
        opts.initial_audio_sync = mode != SYNC_DISABLED;
        ctx.vo_chain = mode == AUDIO_ONLY ? NULL : &(__typeof__(*ctx.vo_chain)){.is_sparse = mode == COVER_ART};
        ctx.video_status = mode == AUDIO_ONLY || mode == FINISHED_VIDEO ? STATUS_EOF : STATUS_PLAYING;
        for (int sign = -1; sign <= 1; sign += 2) {
            ctx.ao = &ao;
            buffer.playing = true;
            opts.audio_delay = sign * 0.75;
            ctx.queued_seek = MP_NOPTS_VALUE;
            reload_audio_output(&ctx);
            check_time(ctx.queued_seek, mode == TIMED_VIDEO ? 30 + opts.audio_delay : 30);

            // Starting at the exact seek target must reproduce the audible sample.
            ctx.video_pts = ctx.hrseek_pts = ctx.queued_seek;
            double audio_pts;
            assert(get_sync_pts(&ctx, &audio_pts));
            check_time(audio_pts, opts.initial_audio_sync ? 30 : MP_NOPTS_VALUE);
        }
    }
}

static void test_route_observation(void) {
    struct ao ao = {0};
    AVObserver *observer = [[AVObserver alloc] initWithAO:&ao];
    for (NSNumber *value in @[ @(NAN), @(INFINITY), @(-1), @(0) ]) {
        change_route(AVAudioSessionPortHDMI, value.doubleValue);
        assert(atomic_load(&ao.shared_display_latency_ns) == 0);
    }
    change_route(AVAudioSessionPortHDMI, 1e15);
    assert(atomic_load(&ao.shared_display_latency_ns) == (TEST_TV ? 10000000000LL : 0));
    change_route(nil, 0.29);
    assert(atomic_load(&ao.shared_display_latency_ns) == 0);
    [observer invalidate];
    change_route(AVAudioSessionPortHDMI, 0.29);
    assert(atomic_load(&ao.shared_display_latency_ns) == 0);
    close_observer(observer);
}

static void test_renderer_recovery_limit(void) {
    struct ao_chain chain = {0};
    assert(retry_pcm_output(&chain, 12.5));
    assert(!retry_pcm_output(&chain, 12.5001));
    assert(retry_pcm_output(&chain, 35));
    assert(!retry_pcm_output(&chain, 35));
    chain = (struct ao_chain){0};
    assert(retry_pcm_output(&chain, MP_NOPTS_VALUE));
    assert(!retry_pcm_output(&chain, MP_NOPTS_VALUE));
}

static void test_pcm_recovery_after_compressed_failure(void) {
    int queued = 0;
    struct buffer_state buffer = {.queue = &queued};
    struct ao ao = {.driver = &(__typeof__(*ao.driver)){}, .buffer_state = &buffer, .samplerate = 48000, .device_clock = true};
    struct mp_decoder_wrapper decoder = {.passthrough = true};
    struct ao_chain chain = {.last_out_pts = 12,
                             .spdif_passthrough = true,
                             .track = &(__typeof__(*chain.track)){.dec = &decoder},
                             .filter = &(__typeof__(*chain.filter)){}};
    struct MPContext ctx = {.ao = &ao, .ao_chain = &chain};
    ao.event = AO_EVENT_PCM_FALLBACK;
    reload_audio_output(&ctx);
    assert(chain.spdif_failed && !decoder.passthrough && decoder.restarts == 1);

    // Recovering the sample-buffer renderer on this route must keep PCM.
    ctx.ao = &ao;
    ao.event = AO_EVENT_PCM_RECOVERY;
    reload_audio_output(&ctx);
    assert(chain.pcm_recovery_attempted && !ctx.stop_play);
    assert(chain.spdif_failed && !decoder.passthrough && decoder.restarts == 1);

    ctx.ao = &ao;
    ao.event = AO_EVENT_PCM_RECOVERY;
    reload_audio_output(&ctx);
    assert(ctx.stop_play == PT_ERROR && ctx.error_playing == MPV_ERROR_AO_INIT_FAILED);
    assert(!decoder.passthrough && decoder.restarts == 1);

    // A separate route change can still retry compressed output.
    ctx.stop_play = 0;
    ctx.ao = &ao;
    reload_audio_output(&ctx);
    assert(!chain.spdif_failed && decoder.passthrough && decoder.restarts == 2);
}

int main(void) {
    void (*const checks[])(void) = {
        test_initial_pcm_alignment,
        test_video_and_audio_clocks,
        test_pcm_video_deadlines,
        test_route_reload_with_audio_delay,
        test_route_observation,
        test_renderer_recovery_limit,
        test_pcm_recovery_after_compressed_failure,
    };
    size_t count = sizeof(checks) / sizeof(checks[0]);
    @autoreleasepool {
        for (size_t i = 0; i < count; i++)
            checks[i]();
    }
    printf("{\"checksPassed\":%zu}\n", count);
    return 0;
}
