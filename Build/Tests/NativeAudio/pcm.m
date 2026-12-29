#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#include <assert.h>
#include <math.h>
#include <stdatomic.h>
#import "TestAudioSession.h"

#define MP_TIME_MS_TO_NS(x) ((int64_t)(x) * 1000000LL)
#define MPMAX(a, b) ((a) > (b) ? (a) : (b))
#define MPMIN(a, b) ((a) < (b) ? (a) : (b))
#define MPCLAMP(x, low, high) MPMIN(MPMAX(x, low), high)
#define MP_VERBOSE(...) ((void)0)
#define MP_WARN(...) ((void)0)
#define MP_ERR(...) ((void)0)
#define MP_FATAL(...) ((void)0)

// Exercise the production mobile and desktop branches on the host. Only the
// platform clock, renderer readiness, timer delivery, and source are simulated.
#undef TARGET_OS_IPHONE
#define TARGET_OS_IPHONE TEST_MOBILE
#undef TARGET_OS_IOS
#define TARGET_OS_IOS (TEST_MOBILE && !TEST_TV)
#undef TARGET_OS_TV
#define TARGET_OS_TV TEST_TV
#undef TARGET_OS_OSX
#define TARGET_OS_OSX (!TEST_MOBILE)
static char avfoundation_queue_key;
static int64_t now;
static int64_t mp_time_ns(void) { return now; }

// The macOS SDK does not expose the iOS session policies on the host.
typedef enum { RouteDefault, RouteSharedAudio, RouteIndependent, RouteSharedVideo } TestRouteSharingPolicy;
#define AVAudioSessionRouteSharingPolicy TestRouteSharingPolicy
#define AVAudioSessionRouteSharingPolicyDefault RouteDefault
#define AVAudioSessionRouteSharingPolicyLongFormAudio RouteSharedAudio

@interface TestPCMSynchronizer : NSObject
@property CMTime observedTime;
@property(nonatomic) float rate;
@property int starts;
@property int64_t pauseLatency;
@property CMTime anchor;
- (void)setRate:(float)rate time:(CMTime)time;
- (CMTime)currentTime;
@end
@implementation TestPCMSynchronizer
- (CMTime)currentTime {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    return self.observedTime;
}
- (void)setRate:(float)rate time:(CMTime)time {
    assert((rate == 0 || rate == 1) && CMTIME_IS_NUMERIC(time));
    self.anchor = time;
    self.rate = rate;
}
- (void)setRate:(float)rate {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    if (rate == 1 && _rate != 1)
        self.starts++;
    if (!rate && _rate)
        now += self.pauseLatency;
    _rate = rate;
}
@end

// Distinct, exactly representable Float32 samples on both sides of a silent
// interval. A dropped frame, a swapped channel or zero-filled tail is observable.
static float source_sample(int64_t frame, int channel) {
    if (frame >= 800 && frame < 1400)
        return 0;
    float level = (float)(1 + frame % 4096) / 8192;
    return channel == 0 ? level : -level;
}

@interface TestPCMRenderer : NSObject
@property AVQueuedSampleBufferRenderingStatus status;
@property(getter=isReadyForMoreMediaData) BOOL readyForMoreMediaData;
@property(copy) dispatch_block_t callback;
@property int requests;
@property int flushes;
@property int buffers;
@property int64_t samples;
@property CMTime lastEnd;
@property BOOL verifySignal;
@property int64_t nextFrameAfterFlush;
- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)queue usingBlock:(dispatch_block_t)callback;
- (void)stopRequestingMediaData;
- (void)enqueueSampleBuffer:(CMSampleBufferRef)sample;
- (void)flush;
@end
@implementation TestPCMRenderer
- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)queue usingBlock:(dispatch_block_t)callback {
    (void)queue;
    assert(dispatch_get_specific(&avfoundation_queue_key));
    self.requests++;
    self.callback = callback;
}
- (void)stopRequestingMediaData {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    self.callback = nil;
}
- (void)enqueueSampleBuffer:(CMSampleBufferRef)sample {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
    if (self.verifySignal) {
        // Timing is rounded to nanoseconds by the feeder. Allow a rounding
        // tick at a buffer join, well below one frame at either fixture rate.
        if (CMTIME_IS_NUMERIC(self.lastEnd))
            assert(fabs(CMTimeGetSeconds(CMTimeSubtract(pts, self.lastEnd))) <= 1e-9);
        CMBlockBufferRef data = CMSampleBufferGetDataBuffer(sample);
        CMItemCount frames = CMSampleBufferGetNumSamples(sample);
        assert(data && CMBlockBufferGetDataLength(data) == (size_t)frames * 2 * sizeof(float));
        for (CMItemCount i = 0; i < frames; i++) {
            float pair[2];
            assert(CMBlockBufferCopyDataBytes(data, i * sizeof(pair), sizeof(pair), pair) == kCMBlockBufferNoErr);
            assert(pair[0] == source_sample(self.samples + i, 0));
            assert(pair[1] == source_sample(self.samples + i, 1));
        }
    }
    if (CMTIME_IS_NUMERIC(self.lastEnd))
        assert(CMTimeCompare(pts, self.lastEnd) >= 0);
    self.buffers++;
    self.lastEnd = CMTimeAdd(pts, CMSampleBufferGetDuration(sample));
    self.samples += CMSampleBufferGetNumSamples(sample);
}
- (void)flush {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    self.lastEnd = kCMTimeInvalid;
    if (self.nextFrameAfterFlush > 0)
        self.samples = self.nextFrameAfterFlush;
    self.flushes++;
}
- (void)dealloc {
    [_callback release];
    [super dealloc];
}
@end

struct TestTimer {
    dispatch_block_t handler;
    int64_t delay;
    bool resumed, canceled;
};
static bool fail_timer_creation;
static int live_timers;
static struct TestTimer *timer_state(dispatch_source_t source) { return (void *)source; }
static dispatch_source_t test_timer_create(dispatch_source_type_t type, uintptr_t handle, unsigned long mask, dispatch_queue_t queue) {
    (void)handle;
    (void)mask;
    (void)queue;
    assert(type == DISPATCH_SOURCE_TYPE_TIMER);
    if (fail_timer_creation)
        return NULL;
    struct TestTimer *timer = calloc(1, sizeof(*timer));
    live_timers++;
    return (dispatch_source_t)timer;
}
static void test_timer_handler(dispatch_source_t source, dispatch_block_t handler) { timer_state(source)->handler = [handler copy]; }
static void test_timer_schedule(dispatch_source_t source, dispatch_time_t start, uint64_t interval, uint64_t leeway) {
    (void)leeway;
    assert(interval == DISPATCH_TIME_FOREVER);
    timer_state(source)->delay = start == DISPATCH_TIME_FOREVER ? -1 : (int64_t)start;
}
static dispatch_time_t test_timer_time(dispatch_time_t start, int64_t delta) {
    assert(start == DISPATCH_TIME_NOW && delta > 0);
    return delta;
}
static void test_timer_resume(dispatch_source_t source) { timer_state(source)->resumed = true; }
static void test_timer_cancel(dispatch_source_t source) {
    struct TestTimer *timer = timer_state(source);
    timer->canceled = true;
    // A pending callback must remain harmless once feeding is disabled.
    timer->handler();
}
static void test_timer_release(dispatch_source_t source) {
    struct TestTimer *timer = timer_state(source);
    assert(timer->resumed && timer->canceled);
    [timer->handler release];
    free(timer);
    live_timers--;
}

struct priv {
    TestPCMRenderer *renderer;
    TestPCMSynchronizer *synchronizer;
    dispatch_queue_t queue;
    CMAudioFormatDescriptionRef format_description;
    int64_t end_time_av, pcm_lookahead_ns, pcm_credit_ns, pcm_credit_time_ns;
    int pcm_chunk_samples;
    int64_t pcm_chunk_ns, pcm_retry_ns;
    dispatch_source_t feed_timer;
    bool feed_enabled, pcm_source_eof, pcm_requesting, pcm_buffered_start, pcm_resume_anchor;
    CFMutableArrayRef pcm_history;
    bool pcm_waiting_for_start;
    int64_t pcm_observed_position, pcm_last_progress, pcm_last_clock_read;
    int64_t pcm_video_sample_ns;
    int64_t pcm_unconfirmed_position;
    double opt_max_lookahead;
};
struct ao {
    struct priv *priv;
    int samplerate, sstride;
    double def_buffer;
    int reads, stops, reloads;
    int available;
    bool eof;
    atomic_bool pcm_waiting;
    atomic_bool pcm_timed_video;
    atomic_bool initial_pcm_video_sync;
    _Atomic int64_t shared_display_latency_ns;
    int wait_changes;
    int64_t read_samples, deadline, renderer_delay_ns, clock_update_ns;
    int64_t video_sample_ns;
    double clock_rate;
};
static int ao_read_data(struct ao *ao, void **data, int count, int64_t deadline, bool *eof, bool pad, bool blocking) {
    assert(!pad && blocking && count > 0);
    int actual = MPMIN(count, ao->available);
    if (ao->priv->renderer.verifySignal) {
        assert(ao->sstride == 2 * sizeof(float));
        float *samples = data[0];
        for (int i = 0; i < actual; i++) {
            samples[i * 2] = source_sample(ao->read_samples + i, 0);
            samples[i * 2 + 1] = source_sample(ao->read_samples + i, 1);
        }
    } else {
        memset(data[0], 0, actual * ao->sstride);
    }
    ao->available -= actual;
    // read_buffer stops at the requested sample count, before MP_FRAME_EOF.
    *eof = ao->eof && actual < count;
    if (*eof)
        ao->eof = false;
    ao->reads++;
    ao->read_samples += actual;
    ao->deadline = deadline;
    return actual;
}
static void ao_update_streaming_clock(struct ao *ao, int64_t delay, double rate, bool playing) {
    assert(delay >= 0 && rate >= 0);
    ao->renderer_delay_ns = delay;
    ao->clock_rate = rate;
    ao->clock_update_ns = now;
    ao->video_sample_ns = 0;
    if (!playing)
        ao->stops++;
}
static void ao_update_pcm_clock(struct ao *ao, int64_t delay_ns, int64_t sample_ns) {
    ao_update_streaming_clock(ao, delay_ns, 0, true);
    ao->video_sample_ns = sample_ns;
}
enum { AO_EVENT_PCM_WAIT_CHANGED = 16 };
static void ao_add_events(struct ao *ao, int events) {
    assert(events == AO_EVENT_PCM_WAIT_CHANGED);
    ao->wait_changes++;
}
static void ao_request_pcm_recovery(struct ao *ao) { ao->reloads++; }

#define dispatch_source_create test_timer_create
#define dispatch_source_set_event_handler test_timer_handler
#define dispatch_source_set_timer test_timer_schedule
#define dispatch_source_cancel test_timer_cancel
#define dispatch_time test_timer_time
#undef dispatch_resume
#define dispatch_resume test_timer_resume
#undef dispatch_release
#define dispatch_release test_timer_release
#include "pcm.h"
#undef dispatch_release
#undef dispatch_resume
#undef dispatch_time

static void setup_route(struct ao *ao, struct priv *p, double lookahead, double latency, int samplerate, bool airplay) {
    now = MP_TIME_MS_TO_NS(10000);
    *p = (struct priv){.opt_max_lookahead = lookahead, .pcm_buffered_start = !TEST_MOBILE || airplay};
    if (airplay) {
        p->pcm_history = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
        assert(p->pcm_history);
    }
    *ao = (struct ao){.priv = p, .samplerate = samplerate, .sstride = 8, .def_buffer = 0.2, .available = INT_MAX};
    TestAudioSession.sharedInstance.outputLatency = latency;
    p->queue = dispatch_queue_create("pcm-regression", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_set_specific(p->queue, &avfoundation_queue_key, p, NULL);
    p->renderer = [TestPCMRenderer new];
    p->synchronizer = [TestPCMSynchronizer new];
    p->synchronizer.observedTime = kCMTimeZero;
    AudioStreamBasicDescription asbd = {
        .mSampleRate = samplerate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 8,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 8,
        .mChannelsPerFrame = 2,
        .mBitsPerChannel = 32,
    };
    assert(CMAudioFormatDescriptionCreate(NULL, &asbd, 0, NULL, 0, NULL, NULL, &p->format_description) == noErr);
    assert(pcm_init_feeding(ao));
}

static void setup(struct ao *ao, struct priv *p, double lookahead, double latency, int samplerate) {
    setup_route(ao, p, lookahead, latency, samplerate, false);
}

static void teardown(struct ao *ao) {
    struct priv *p = ao->priv;
    dispatch_sync(p->queue, ^{
      pcm_stop(ao);
    });
    int requests = p->renderer.requests;
    pcm_uninit_feeding(ao);
    assert(!p->feed_timer && !p->feed_enabled && p->renderer.requests == requests);
    [p->renderer release];
    [p->synchronizer release];
    CFRelease(p->format_description);
    dispatch_release(p->queue);
    assert(!live_timers);
}

// Deliver callbacks as aggressively as an always-ready renderer can request.
static void pump(struct ao *ao) {
    struct priv *p = ao->priv;
    dispatch_sync(p->queue, ^{
      int calls = 0;
      while (p->renderer.callback) {
          assert(++calls < 1000);
          dispatch_block_t callback = [p->renderer.callback copy];
          callback();
          [callback release];
      }
    });
}

static void fire_timer(struct ao *ao, int64_t elapsed, CMTime mediaTime) {
    struct priv *p = ao->priv;
    now += elapsed;
    p->synchronizer.observedTime = mediaTime;
    dispatch_sync(p->queue, ^{
      struct TestTimer *timer = timer_state(p->feed_timer);
      assert(timer->delay >= 0 && !timer->canceled);
      timer->handler();
    });
}

static void tick(struct ao *ao, int64_t elapsed, CMTime mediaTime) {
    fire_timer(ao, elapsed, mediaTime);
    pump(ao);
}

static void test_hdmi_pcm_clock(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 0, 0.29, 48000);
    TestAudioSession.sharedInstance.portType = AVAudioSessionPortHDMI;
    a.available = 24000;
    a.eof = true;
    pcm_start(&a);
    pump(&a);
    assert(p.pcm_source_eof && a.read_samples == 24000);
    assert(a.renderer_delay_ns == MP_TIME_MS_TO_NS(500));

    tick(&a, MP_TIME_MS_TO_NS(400), CMTimeMake(4, 10));
    assert(p.feed_enabled && !a.stops); // The 100 ms tail is still queued.
    assert(a.renderer_delay_ns == MP_TIME_MS_TO_NS(100));

    TestAudioSession.sharedInstance.portType = @"AirPlay";
    tick(&a, PCM_RETRY_NS, CMTimeMake(4, 10));
    assert(a.renderer_delay_ns == MP_TIME_MS_TO_NS(100));
    tick(&a, MP_TIME_MS_TO_NS(100), CMTimeMake(5, 10));
    assert(!p.feed_enabled && a.stops == 1);
    TestAudioSession.sharedInstance.portType = nil;
    teardown(&a);
}

static void test_hdmi_video_preroll(void) {
    // Only fresh local tvOS video starts need to budget for shared latency.
    for (int route = 0; route < 4; route++) {
        struct ao a;
        struct priv p;
        setup(&a, &p, 2, 0.08, 48000);
        p.renderer.verifySignal = true;
        a.available = 24000;
        a.eof = true;
        atomic_store(&a.pcm_timed_video, route != 1);
        atomic_store(&a.shared_display_latency_ns, MP_TIME_MS_TO_NS(route == 3 ? 800 : 80));
        if (route == 2)
            p.pcm_buffered_start = true;
        int lead = TEST_TV && route == 0 ? 80 : TEST_TV && route == 3 ? 150 : 0;
        pcm_start(&a);
        if (route == 1)
            assert(!atomic_load(&a.initial_pcm_video_sync));
        pump(&a);
        assert(p.renderer.samples == 24000 && !p.pcm_observed_position);
        assert(p.end_time_av == MP_TIME_MS_TO_NS(500 + lead));
        assert(a.renderer_delay_ns == p.end_time_av);
        tick(&a, PCM_HEARTBEAT_NS, CMTimeMake(1, 20));
        assert(a.renderer_delay_ns == MP_TIME_MS_TO_NS(450 + lead));
        pcm_set_pause(&a, true);
        pcm_set_pause(&a, false);
        pump(&a);
        assert(p.end_time_av == MP_TIME_MS_TO_NS(500 + lead));
        tick(&a, MP_TIME_MS_TO_NS(450 + lead), CMTimeMake(500 + lead, 1000));
        assert(!p.feed_enabled && a.stops == 1);
        teardown(&a);
    }
}

static void test_pcm_video_clock_observations(void) {
    for (int wireless = 0; wireless <= 1; wireless++) {
        struct ao a;
        struct priv p;
        setup_route(&a, &p, 2, 0.08, 48000, wireless);
        atomic_store(&a.pcm_timed_video, true);
        pcm_start(&a);
        assert(atomic_load(&a.initial_pcm_video_sync) == (TEST_TV && !wireless));
        pump(&a);
        assert(!a.video_sample_ns);

        // A timer and the next readiness callback can read the same sample.
        // Neither the configured rate nor a stationary clock proves progress.
        tick(&a, PCM_HEARTBEAT_NS, CMTimeMake(1, 20));
        assert(a.video_sample_ns == (TEST_TV && !wireless ? now : 0));
        assert(a.clock_rate == 0 && a.renderer_delay_ns == MP_TIME_MS_TO_NS(1950));
        tick(&a, PCM_HEARTBEAT_NS, CMTimeMake(1, 20));
        assert(!a.video_sample_ns && a.renderer_delay_ns == MP_TIME_MS_TO_NS(1950));
        tick(&a, PCM_HEARTBEAT_NS, CMTimeMake(1, 10));
        assert(a.video_sample_ns == (TEST_TV && !wireless ? now : 0));
        pcm_set_pause(&a, true);
        assert(!p.pcm_video_sample_ns);
        pcm_set_pause(&a, false);
        pump(&a);
        assert(!a.video_sample_ns);
        teardown(&a);
    }
}

static void test_route_budget(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, PCM_DEFAULT_LOOKAHEAD, 2, 44100);
    assert(p.pcm_lookahead_ns == (TEST_MOBILE ? MP_TIME_MS_TO_NS(4000) : 0));
    teardown(&a);
    setup(&a, &p, 2, 0, 48000);
    assert(p.pcm_lookahead_ns == MP_TIME_MS_TO_NS(2000));
    teardown(&a);
    setup(&a, &p, 2, NAN, 48000);
    assert(p.pcm_lookahead_ns == MP_TIME_MS_TO_NS(2000));
    teardown(&a);
    setup(&a, &p, 0, 2, 48000);
    assert(!p.pcm_lookahead_ns);
    teardown(&a);
    setup(&a, &p, 2, 2, 48000);
    pcm_uninit_feeding(&a);
    fail_timer_creation = true;
    assert(!pcm_init_feeding(&a) && !p.feed_timer);
    fail_timer_creation = false;
    assert(pcm_init_feeding(&a));
    teardown(&a);
}

static void test_airplay_history_budget(void) {
    struct ao a;
    struct priv p;
    setup_route(&a, &p, PCM_DEFAULT_LOOKAHEAD, 2, 48000, true);
    // A renderer can keep requesting data before its wireless clock moves.
    // Offer a full minute so renderer readiness alone would retain 300 buffers.
    a.available = 60 * a.samplerate;
    pcm_start(&a);
    pump(&a);
    int seconds = TEST_MOBILE ? 4 : 10;
    int samples = seconds * a.samplerate;
    CFIndex buffers = CFArrayGetCount(p.pcm_history);
    if (a.read_samples != samples)
        fprintf(stderr, "AirPlay retained %ld buffers (%lld frames) with a parked clock\n", (long)buffers, (long long)a.read_samples);
    assert(a.read_samples == samples && buffers == samples / p.pcm_chunk_samples);
    tick(&a, MP_TIME_MS_TO_NS(1000), kCMTimeZero);
    assert(a.read_samples == samples && CFArrayGetCount(p.pcm_history) == buffers);
    // Refill only the retired part of the history after the clock starts.
    tick(&a, MP_TIME_MS_TO_NS(1000), CMTimeMake(1, 1));
    assert(a.read_samples == samples + a.samplerate && CFArrayGetCount(p.pcm_history) == buffers);
    assert(!a.reloads && !ao_pcm_waiting(&a));
    teardown(&a);

    // An explicit zero must still leave room for wireless route latency.
    setup_route(&a, &p, 0, 3, 48000, true);
    assert(p.pcm_lookahead_ns == MP_TIME_MS_TO_NS(TEST_MOBILE ? 5000 : 10000));
    // Bounding retained samples must not extend the original stall deadline.
    pcm_start(&a);
    pump(&a);
    tick(&a, PCM_STALL_NS - 1, kCMTimeZero);
    assert(!a.reloads && p.feed_enabled);
    tick(&a, 1, kCMTimeZero);
    assert(a.reloads == 1 && !p.feed_enabled);
    teardown(&a);
    setup_route(&a, &p, 6, 2, 48000, true);
    assert(p.pcm_lookahead_ns == MP_TIME_MS_TO_NS(6000));
    teardown(&a);
}

static void test_audio_route_sharing(void) {
    for (int music = 0; music <= 1; music++) {
        for (int pcm = 0; pcm <= 1; pcm++) {
            for (TestRouteSharingPolicy route = RouteDefault; route <= RouteSharedVideo; route++)
                assert(audio_route_policy(route, true, music, pcm) == route);
            assert(audio_route_policy(RouteIndependent, false, music, pcm) == RouteIndependent);
            assert(audio_route_policy(RouteSharedVideo, false, music, pcm) == RouteSharedVideo);
            bool shared = music || (TEST_MOBILE && !TEST_TV) || (TEST_TV && pcm);
            TestRouteSharingPolicy initial = shared ? RouteSharedAudio : RouteDefault;
            assert(audio_route_policy(RouteDefault, false, music, pcm) == initial);
            assert(audio_route_policy(RouteSharedAudio, false, music, pcm) == initial);
        }
    }
}

static void test_frozen_clock(void) {
    for (int rate = 44100; rate <= 48000; rate += 3900) {
        __block struct ao a;
        struct priv p;
        setup(&a, &p, 2, 2, rate);
        pcm_start(&a);
        pump(&a);
        int64_t expected = p.pcm_lookahead_ns * rate / 1000000000;
        assert(a.read_samples == expected && p.end_time_av == p.pcm_lookahead_ns);
        assert(timer_state(p.feed_timer)->delay == PCM_HEARTBEAT_NS);
        for (int i = 0; i < 100; i++)
            tick(&a, PCM_HEARTBEAT_NS, kCMTimeZero);
        assert(a.read_samples == expected && !a.stops && !a.reloads);
        assert(a.renderer_delay_ns == p.pcm_lookahead_ns);
        teardown(&a);
    }
}

static void test_runaway_clock(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    pcm_start(&a);
    pump(&a);
    int64_t initial = a.read_samples;
    // The renderer clock races ahead by 100 s for every 50 ms of host time.
    for (int i = 1; i <= 200; i++) {
        tick(&a, PCM_HEARTBEAT_NS, CMTimeMake(i * 100, 1));
        assert(a.read_samples <= initial + (int64_t)i * 2424);
    }
    int64_t maximum = initial + 101 * a.samplerate / 10;
    if (p.pcm_buffered_start)
        assert(a.read_samples == initial && a.renderer_delay_ns == p.pcm_lookahead_ns);
    else
        assert(maximum - a.read_samples < p.pcm_chunk_samples);
    teardown(&a);
}

static void test_steady_playback(void) {
    for (int clock_rate = 995; clock_rate <= 1005; clock_rate += 5) {
        __block struct ao a;
        struct priv p;
        setup(&a, &p, 2, 2, 44100);
        pcm_start(&a);
        pump(&a);
        int64_t initial = a.read_samples;
        // The independent audio clock can drift relative to the host clock.
        for (int i = 1; i <= 12000; i++) {
            CMTime media_time = CMTimeMake((int64_t)i * clock_rate, 20000);
            tick(&a, PCM_HEARTBEAT_NS, media_time);
            int64_t expected = initial + (int64_t)i * a.samplerate * clock_rate / 20000;
            assert(a.read_samples <= expected + 1 && expected - a.read_samples < p.pcm_chunk_samples + 1);
            assert(p.end_time_av <= p.pcm_lookahead_ns + CMTimeGetNanoseconds(media_time));
        }
        assert(!a.stops && !a.reloads);
        teardown(&a);
    }
}

static void test_short_reads_and_eof(void) {
    for (int bounded = 0; bounded <= 1; bounded++) {
        __block struct ao a;
        struct priv p;
        setup(&a, &p, bounded ? 2 : 0, 2, 48000);
        p.renderer.verifySignal = YES;
        a.available = 1200;
        pcm_start(&a);
        pump(&a);
        assert(a.reads == 1 && a.read_samples == 1200 && !a.stops);
        assert(timer_state(p.feed_timer)->delay == PCM_RETRY_NS);
        tick(&a, PCM_RETRY_NS, kCMTimeZero);
        assert(a.reads == 2 && a.read_samples == 1200);
        a.available = 2400;
        a.eof = true;
        tick(&a, PCM_RETRY_NS, kCMTimeZero);
        assert(a.read_samples == 3600 && p.renderer.samples == 3600);
        assert(!a.stops && a.renderer_delay_ns == MP_TIME_MS_TO_NS(75));
        assert(p.feed_enabled && timer_state(p.feed_timer)->delay == PCM_HEARTBEAT_NS);
        // mpv consumes the EOF marker once. A short final read can still
        // leave the entire clip in the AirPlay renderer.
        tick(&a, PCM_HEARTBEAT_NS, CMTimeMake(3599, a.samplerate));
        assert(!a.stops && a.renderer_delay_ns > 0);
        tick(&a, PCM_HEARTBEAT_NS, CMTimeMake(3600, a.samplerate));
        assert(a.stops == 1 && !p.feed_enabled && timer_state(p.feed_timer)->delay == -1);
        // A callback queued before EOF cannot pull again.
        int reads = a.reads;
        dispatch_sync(p.queue, ^{
          feed(&a);
        });
        assert(a.reads == reads);
        teardown(&a);
    }
}

static void test_pause_seek_and_teardown(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    pcm_start(&a);
    pump(&a);
    int64_t samples = a.read_samples, end = p.end_time_av;
    pcm_set_pause(&a, true);
    assert(!p.feed_enabled && !p.synchronizer.rate && timer_state(p.feed_timer)->delay == -1);
    now += MP_TIME_MS_TO_NS(60000);
    // Even if the platform clock jumps while paused, a late callback and a
    // subsequent resume cannot spend the paused minute as fresh feed credit.
    p.synchronizer.observedTime = CMTimeMake(end, 1000000000);
    dispatch_sync(p.queue, ^{
      feed(&a);
    });
    assert(a.read_samples == samples);
    pcm_set_pause(&a, false);
    pump(&a);
    assert(a.read_samples == samples && p.end_time_av == end && p.renderer.flushes == 0);
    // A seek flushes the old epoch, then gives the new one a bounded preroll.
    dispatch_sync(p.queue, ^{
      pcm_stop(&a);
    });
    p.synchronizer.observedTime = CMTimeMake(60, 1);
    pcm_start(&a);
    pump(&a);
    assert(a.read_samples == 2 * samples && p.renderer.flushes == 1);
    assert(p.end_time_av == MP_TIME_MS_TO_NS(60000) + p.pcm_lookahead_ns);
    teardown(&a);
}

// This is the public audio-pts calculation with no samples left in the
// simulated source queue: the submitted duration minus current output delay.
static int64_t presented_ns(struct ao *ao) {
    int64_t played = (now - ao->clock_update_ns) * ao->clock_rate;
    int64_t delay = MPMAX(0, ao->renderer_delay_ns - played);
    return CMTimeGetNanoseconds(CMTimeMake(ao->read_samples, ao->samplerate)) - delay;
}

static void test_early_pause_with_reanchored_airplay_clock(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    pcm_start(&a);
    pump(&a);
    const int64_t held = MP_TIME_MS_TO_NS(416);
    tick(&a, held, CMTimeMake(416, 1000));
    pcm_set_pause(&a, true);
    now += MP_TIME_MS_TO_NS(500);
    // ao_set_paused holds the core delay across the pause and rebases its
    // wall-clock sample time when the user resumes.
    a.clock_update_ns = now;
    assert(presented_ns(&a) == held);
    pcm_set_pause(&a, false);
    // The synchronizer immediately reports rate 1. Its media time first
    // stays parked and then reanchors 448 ms behind the pause position.
    assert(p.synchronizer.rate == 1);
    now += MP_TIME_MS_TO_NS(100);
    assert(presented_ns(&a) == held);
    pump(&a);
    tick(&a, PCM_HEARTBEAT_NS, CMTimeMake(-32, 1000));
    assert(presented_ns(&a) == held);
    for (int ms = 18; ms <= 518; ms += 50) {
        tick(&a, PCM_HEARTBEAT_NS, CMTimeMake(ms, 1000));
        assert(presented_ns(&a) == MPMAX(held, MP_TIME_MS_TO_NS(ms)));
    }
    assert(!a.stops && !a.reloads && !p.renderer.flushes);
    teardown(&a);
}

static void test_pause_and_gapless_during_preroll(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    a.available = 72000;
    a.eof = true;
    pcm_start(&a);
    pump(&a);
    assert(a.renderer_delay_ns == MP_TIME_MS_TO_NS(1500) && !a.stops);

    // Pause after all source samples have been submitted. No amount of
    // elapsed host time can consume a paused renderer's tail.
    pcm_set_pause(&a, true);
    now += MP_TIME_MS_TO_NS(5000);
    dispatch_sync(p.queue, ^{
      feed(&a);
    });
    assert(!a.stops && a.read_samples == 72000 && !p.synchronizer.rate);
    p.synchronizer.observedTime = CMTimeMake(1, 4);
    pcm_set_pause(&a, false);
    pump(&a);
    assert(!a.stops && a.renderer_delay_ns == MP_TIME_MS_TO_NS(1250));

    // The next file supplies contiguous audio before the first renderer
    // queue drains. Its samples must follow the first file without a flush.
    a.available = 24000;
    tick(&a, PCM_HEARTBEAT_NS, CMTimeMake(1, 2));
    tick(&a, PCM_HEARTBEAT_NS, CMTimeMake(11, 20));
    assert(a.read_samples == 96000 && p.renderer.samples == 96000);
    assert(!p.renderer.flushes && !a.stops && p.end_time_av == MP_TIME_MS_TO_NS(2000));
    assert(a.renderer_delay_ns == MP_TIME_MS_TO_NS(1450));
    a.eof = false;
    tick(&a, MP_TIME_MS_TO_NS(1500), CMTimeMake(2, 1));
    assert(a.stops == 1 && !p.feed_enabled);
    teardown(&a);
}

static void test_gapless_without_ready_callback(void) {
    for (int late = 0; late <= 1; late++) {
        struct ao a;
        struct priv p;
        setup(&a, &p, 2, 2, 48000);
        p.renderer.verifySignal = YES;
        a.available = 72000;
        a.eof = true;
        pcm_start(&a);
        pump(&a);
        assert(p.pcm_source_eof && a.read_samples == 72000);

        // No more readiness callbacks. Supply the next track either during
        // the tail or just before the timer observes the empty renderer.
        p.renderer.readyForMoreMediaData = NO;
        for (int ms = 50; ms <= 2000; ms += 50) {
            if (ms == (late ? 1500 : 1000)) {
                a.available = 24000;
                a.eof = true;
            }
            fire_timer(&a, PCM_HEARTBEAT_NS, CMTimeMake(ms, 1000));
            if (ms < 2000)
                assert(!a.stops && p.feed_enabled);
            if (!late && ms == 1400)
                assert(a.read_samples > 72000);
        }
        assert(!a.available && a.read_samples == 96000 && p.renderer.samples == 96000);
        assert(a.stops == 1 && !p.feed_enabled && !a.reloads && !p.renderer.flushes);
        teardown(&a);
    }
}

static void test_starved_renderer_recovers(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    a.available = 1200;
    pcm_start(&a);
    pump(&a);
    assert(!a.stops && a.renderer_delay_ns == MP_TIME_MS_TO_NS(25));
    tick(&a, PCM_RETRY_NS, CMTimeMake(1200, a.samplerate));
    assert(a.stops == 1 && !p.feed_enabled);
    a.available = 2400;
    pcm_start(&a);
    pump(&a);
    assert(a.read_samples == 3600 && p.renderer.samples == 3600);
    assert(a.renderer_delay_ns == MP_TIME_MS_TO_NS(50) && a.stops == 1);
    teardown(&a);
}

static void test_restart_preserves_feeding_budget(void) {
    struct ao a;
    struct priv p;
    setup(&a, &p, 2, 0, 48000);
    p.pcm_buffered_start = false;
    a.available = 2 * a.samplerate;
    pcm_start(&a);
    pump(&a);
    int64_t submitted = a.read_samples;
    assert(submitted == 2 * a.samplerate && !p.pcm_credit_ns);

    // After a forward clock jump the renderer drains faster than wall time.
    // Refilled source data can spend only the credit earned since the pull.
    tick(&a, p.pcm_chunk_ns, CMTimeMake(2, 1));
    assert(a.stops == 1 && !p.feed_enabled);
    a.available = 2 * a.samplerate;
    pcm_start(&a);
    pump(&a);
    assert(a.read_samples == submitted + p.pcm_chunk_samples);
    teardown(&a);
}

static void test_restart_preserves_wireless_tail(void) {
    struct ao a;
    struct priv p;
    setup_route(&a, &p, 2, 0, 48000, true);
    pcm_start(&a);
    pump(&a);
    int64_t submitted = a.read_samples, end = p.end_time_av;
    CFIndex saved = CFArrayGetCount(p.pcm_history);
    assert(end == p.pcm_lookahead_ns && saved > 0);
    for (int i = 0; i < 3; i++) {
        pcm_start(&a);
        pump(&a);
        assert(a.read_samples == submitted && p.end_time_av == end && !p.pcm_observed_position);
        assert(CFArrayGetCount(p.pcm_history) == saved && p.synchronizer.starts == 1);
    }
    teardown(&a);
}

static void test_invalid_clock_and_remaining_capacity(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    p.synchronizer.observedTime = kCMTimeInvalid;
    pcm_start(&a);
    pump(&a);
    assert(a.reads == 1 && timer_state(p.feed_timer)->delay == PCM_RETRY_NS);
    assert(p.synchronizer.starts == 1 && p.pcm_observed_position == 0);
    tick(&a, PCM_RETRY_NS, kCMTimeZero);
    int64_t initial = a.read_samples;
    // Leave 25 ms free until an entire request fits inside the bound.
    tick(&a, MP_TIME_MS_TO_NS(100), CMTimeMake(1, 40));
    assert(a.read_samples == initial);
    tick(&a, MP_TIME_MS_TO_NS(175), CMTimeMake(1, 5));
    assert(a.read_samples == initial + a.samplerate / 5);
    teardown(&a);
}

static void test_buffered_clock_recovers_after_invalid_readings(void) {
    struct ao a;
    struct priv p;
    setup_route(&a, &p, 2, 0, 48000, true);
    pcm_start(&a);
    pump(&a);
    assert(p.end_time_av == MP_TIME_MS_TO_NS(2000) && !p.pcm_observed_position);
    // The renderer keeps playing during a gap longer than the clock jump tolerance.
    for (int ms = 50; ms <= 300; ms += 50)
        fire_timer(&a, PCM_HEARTBEAT_NS, kCMTimeInvalid);
    assert(ao_pcm_waiting(&a) && !p.pcm_observed_position);
    for (int ms = 350; ms <= 12000; ms += 50) {
        tick(&a, PCM_HEARTBEAT_NS, CMTimeMake(ms, 1000));
        assert(p.pcm_observed_position == MP_TIME_MS_TO_NS(ms));
        assert(!ao_pcm_waiting(&a) && !a.reloads && p.feed_enabled);
    }
    assert(p.end_time_av == MP_TIME_MS_TO_NS(14000));
    teardown(&a);
}

static void test_buffered_clock_catches_up_after_freeze(void) {
    struct ao a;
    struct priv p;
    setup_route(&a, &p, 2, 0, 48000, true);
    pcm_start(&a);
    pump(&a);
    for (int ms = 50; ms <= 350; ms += 50)
        fire_timer(&a, PCM_HEARTBEAT_NS, kCMTimeZero);
    assert(ao_pcm_waiting(&a) && !p.pcm_observed_position);
    // A single jump could be a stale write head. The next moving reading
    // confirms the finite clock caught up to playback during the freeze.
    tick(&a, PCM_HEARTBEAT_NS, CMTimeMake(400, 1000));
    assert(ao_pcm_waiting(&a) && !p.pcm_observed_position);
    for (int ms = 450; ms <= 12500; ms += 50) {
        tick(&a, PCM_HEARTBEAT_NS, CMTimeMake(ms, 1000));
        assert(p.pcm_observed_position == MP_TIME_MS_TO_NS(ms));
        assert(!ao_pcm_waiting(&a) && !a.reloads && p.feed_enabled);
    }
    teardown(&a);
}

static void test_stalled_renderer_recovers_without_ready_callback(void) {
    for (int invalid = 0; invalid < 2; invalid++) {
        __block struct ao a;
        struct priv p;
        setup(&a, &p, 2, 2, 48000);
        a.available = 72000;
        a.eof = true;
        pcm_start(&a);
        pump(&a);
        assert(p.pcm_source_eof && a.renderer_delay_ns == MP_TIME_MS_TO_NS(1500));
        CMTime parked = CMTimeMake(1, 4);
        fire_timer(&a, PCM_HEARTBEAT_NS, parked);
        assert(a.renderer_delay_ns == MP_TIME_MS_TO_NS(1250));
        int requests = p.renderer.requests;
        CMTime stuck = invalid ? kCMTimeInvalid : parked;
        fire_timer(&a, p.pcm_lookahead_ns + PCM_STALL_NS - 1, stuck);
        assert(!a.reloads && !a.stops && p.renderer.requests == requests);
        fire_timer(&a, 1, stuck);
        assert(a.reloads == 1 && !a.stops && !p.feed_enabled);
        assert(a.renderer_delay_ns == MP_TIME_MS_TO_NS(1250));
        assert(timer_state(p.feed_timer)->delay == -1);
        teardown(&a);
    }
}

static void test_render_status_and_eof_without_ready_callback(void) {
    for (int failed = 0; failed < 2; failed++) {
        __block struct ao a;
        struct priv p;
        setup(&a, &p, 2, 2, 48000);
        a.available = 1200;
        a.eof = true;
        pcm_start(&a);
        pump(&a);
        fire_timer(&a, PCM_HEARTBEAT_NS, kCMTimeZero);
        assert(p.renderer.callback && p.pcm_requesting);
        int requests = p.renderer.requests;
        if (failed)
            p.renderer.status = AVQueuedSampleBufferRenderingStatusFailed;
        fire_timer(&a, PCM_HEARTBEAT_NS, failed ? kCMTimeZero : CMTimeMake(1200, 48000));
        assert(!p.feed_enabled && p.renderer.requests == requests);
        assert(a.reloads == failed && a.stops == !failed);
        assert(a.renderer_delay_ns == (failed ? MP_TIME_MS_TO_NS(25) : 0));
        teardown(&a);
    }
}

static void test_seek_uses_continuous_renderer_time(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 0, 48000);
    p.pcm_buffered_start = false;
    pcm_start(&a);
    pump(&a);
    dispatch_sync(p.queue, ^{
      pcm_stop(&a);
    });
    // The old clock is still visible on both sides of the asynchronous seek.
    p.synchronizer.observedTime = CMTimeMake(1, 2);
    pcm_start(&a);
    p.synchronizer.observedTime = CMTimeMake(3, 4);
    pump(&a);
    int64_t first_pts = MP_TIME_MS_TO_NS(750);
    assert(p.synchronizer.starts == 2 && p.pcm_observed_position == first_pts);
    assert(a.renderer_delay_ns == p.pcm_lookahead_ns && p.end_time_av == first_pts + p.pcm_lookahead_ns);
    tick(&a, PCM_WAIT_NS, CMTimeMake(1, 2));
    assert(ao_pcm_waiting(&a) && p.pcm_observed_position == first_pts);
    tick(&a, PCM_HEARTBEAT_NS, CMTimeFromNanoseconds(first_pts + PCM_HEARTBEAT_NS));
    assert(!ao_pcm_waiting(&a) && p.pcm_observed_position == first_pts + PCM_HEARTBEAT_NS);
    teardown(&a);
}

static void test_buffered_seek_uses_requested_anchor(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    p.pcm_buffered_start = true;
    pcm_start(&a);
    assert(!p.synchronizer.rate);
    pump(&a);
    int64_t end = p.end_time_av;
    dispatch_sync(p.queue, ^{
      pcm_stop(&a);
    });
    p.synchronizer.observedTime = CMTimeMake(1, 2);
    pcm_start(&a);
    p.synchronizer.observedTime = CMTimeMake(3, 4);
    pump(&a);
    assert(CMTimeGetNanoseconds(p.synchronizer.anchor) == end && a.renderer_delay_ns == p.pcm_lookahead_ns);
    tick(&a, PCM_WAIT_NS, CMTimeMake(1, 1));
    assert(ao_pcm_waiting(&a) && p.pcm_observed_position == end);
    tick(&a, PCM_HEARTBEAT_NS, CMTimeFromNanoseconds(end + PCM_HEARTBEAT_NS));
    assert(!ao_pcm_waiting(&a) && p.pcm_observed_position == end + PCM_HEARTBEAT_NS);
    teardown(&a);
}

static void test_resume_rejects_old_read_head(void) {
    struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    p.pcm_buffered_start = true;
    pcm_start(&a);
    pump(&a);
    tick(&a, MP_TIME_MS_TO_NS(400), CMTimeMake(2, 5));
    pcm_set_pause(&a, true);
    int64_t held = p.pcm_observed_position;
    int64_t old_end = p.end_time_av;
    now += MP_TIME_MS_TO_NS(500);
    pcm_set_pause(&a, false);
    assert(p.synchronizer.rate == 1 && !p.renderer.flushes);
    // Repeating the stale write head for longer than the queue duration
    // must not make that reading count as progress.
    for (int i = 0; i < 100; i++)
        tick(&a, PCM_HEARTBEAT_NS, CMTimeFromNanoseconds(old_end));
    assert(p.pcm_observed_position == held && p.end_time_av == old_end && ao_pcm_waiting(&a));
    tick(&a, PCM_HEARTBEAT_NS, CMTimeFromNanoseconds(held + MP_TIME_MS_TO_NS(20)));
    assert(p.pcm_observed_position == held + MP_TIME_MS_TO_NS(20) && !ao_pcm_waiting(&a));
    teardown(&a);
}

static void test_ready_renderer_without_callback(void) {
    struct ao a;
    struct priv p;
    setup(&a, &p, 2, 0, 48000);
    pcm_start(&a);
    pump(&a);
    int64_t initial = a.read_samples;
    fire_timer(&a, PCM_WAIT_NS, CMTimeMake(1, 4));
    assert(p.pcm_requesting && a.read_samples == initial);
    // The renderer regained capacity but never invoked the registered block.
    p.renderer.readyForMoreMediaData = YES;
    fire_timer(&a, PCM_HEARTBEAT_NS, CMTimeMake(3, 10));
    assert(a.read_samples == initial + p.pcm_chunk_samples && !a.stops);
    // HDMI can then withhold readiness for several seconds at a time. A
    // running device must still receive the actual frames before underrun.
    p.renderer.readyForMoreMediaData = NO;
    for (int ms = 350; ms <= 6350; ms += 50) {
        fire_timer(&a, PCM_HEARTBEAT_NS, CMTimeMake(ms, 1000));
        assert(p.end_time_av > MP_TIME_MS_TO_NS(ms));
        assert(p.end_time_av - MP_TIME_MS_TO_NS(ms) <= p.pcm_lookahead_ns);
    }
    assert(!a.stops && !a.reloads && !ao_pcm_waiting(&a));
    teardown(&a);
}

static void test_slow_wireless_pause_replays_only_unheard_frames(void) {
    struct ao a;
    struct priv p;
    setup_route(&a, &p, 2, 2, 48000, true);
    p.renderer.verifySignal = YES;
    pcm_start(&a);
    assert(ao_pcm_waiting(&a));
    pump(&a);
    tick(&a, MP_TIME_MS_TO_NS(450), CMTimeMake(45, 100));
    assert(!ao_pcm_waiting(&a));
    int64_t submitted = a.read_samples;
    int64_t delay = a.renderer_delay_ns;
    int64_t oldEnd = p.end_time_av;
    p.renderer.nextFrameAfterFlush = 21600;
    p.synchronizer.pauseLatency = MP_TIME_MS_TO_NS(4500);
    pcm_set_pause(&a, true);
    // The fake renderer checks every stereo frame, including the first
    // partially played buffer. Restoration never reads the source twice.
    assert(p.renderer.flushes == 1 && !p.synchronizer.rate && p.pcm_resume_anchor);
    assert(p.renderer.samples == submitted && a.read_samples == submitted);
    assert(p.pcm_observed_position == oldEnd && p.end_time_av - oldEnd == delay);
    assert(a.renderer_delay_ns == delay && !ao_pcm_waiting(&a));
    pcm_set_pause(&a, false);
    assert(CMTimeGetNanoseconds(p.synchronizer.anchor) == oldEnd && !p.pcm_resume_anchor);
    tick(&a, PCM_HEARTBEAT_NS, CMTimeFromNanoseconds(oldEnd + PCM_HEARTBEAT_NS));
    assert(p.pcm_observed_position == oldEnd + PCM_HEARTBEAT_NS && !a.reloads);
    p.renderer.nextFrameAfterFlush = 24000;
    pcm_set_pause(&a, true);
    assert(p.renderer.flushes == 2 && p.renderer.samples == a.read_samples);
    teardown(&a);
}

static void test_first_readiness_and_drain_reset(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    p.pcm_buffered_start = true;
    a.available = 9600;
    a.eof = true;
    pcm_start(&a);
    // No readiness callback. Only the first bounded buffer can be submitted.
    fire_timer(&a, PCM_WAIT_NS, kCMTimeZero);
    assert(ao_pcm_waiting(&a) && p.renderer.buffers == 1 && p.synchronizer.starts == 1);
    fire_timer(&a, PCM_HEARTBEAT_NS, kCMTimeZero);
    assert(ao_pcm_waiting(&a) && p.renderer.buffers == 1 && !a.stops);
    fire_timer(&a, p.pcm_chunk_ns, CMTimeFromNanoseconds(p.pcm_chunk_ns));
    assert(!ao_pcm_waiting(&a) && a.stops == 1);
    dispatch_sync(p.queue, ^{
      pcm_stop(&a);
      pcm_stop(&a);
    });
    assert(!p.renderer.flushes && !p.synchronizer.rate);
    teardown(&a);
}

static void test_exact_chunk_eof_without_ready_callback(void) {
    struct ao a;
    struct priv p;
    setup(&a, &p, 0, 0, 48000);
    p.pcm_buffered_start = true;
    a.available = p.pcm_chunk_samples;
    a.eof = true;
    pcm_start(&a);
    fire_timer(&a, PCM_HEARTBEAT_NS, kCMTimeZero);
    assert(a.reads == 1 && a.read_samples == 9600 && a.eof && !p.pcm_source_eof);
    fire_timer(&a, PCM_HEARTBEAT_NS, CMTimeMake(1, 20));
    assert(a.reads == 1 && !a.stops);
    fire_timer(&a, MP_TIME_MS_TO_NS(150), CMTimeMake(1, 5));
    assert(a.reads == 2 && !a.eof && p.pcm_source_eof && p.renderer.buffers == 1);
    assert(a.stops == 1 && !a.reloads && !p.feed_enabled && !ao_pcm_waiting(&a));
    teardown(&a);
}

static void test_empty_eof(void) {
    for (int valid = 0; valid < 2; valid++) {
        struct ao a;
        struct priv p;
        setup(&a, &p, 2, 2, 48000);
        p.synchronizer.observedTime = valid ? kCMTimeZero : kCMTimeInvalid;
        a.available = 0;
        a.eof = true;
        pcm_start(&a);
        pump(&a);
        assert(a.stops == 1 && !p.feed_enabled && !ao_pcm_waiting(&a));
        assert(!p.renderer.buffers && !a.reloads);
        teardown(&a);
    }
}

static void test_always_ready_buffer_cadence(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 0, 48000);
    pcm_start(&a);
    pump(&a);
    int buffers = p.renderer.buffers;
    int64_t initial = a.read_samples;
    // An always-ready callback that costs 1 ms used to submit 48 frames,
    // immediately gain another 48 frames of credit, and spin at 1000 Hz.
    for (int ms = 1; ms <= 5000; ms++)
        tick(&a, MP_TIME_MS_TO_NS(1), CMTimeMake(ms, 1000));
    assert(a.read_samples == initial + 5 * a.samplerate);
    assert(p.renderer.buffers - buffers == 25 && p.synchronizer.starts == 1);
    teardown(&a);
}

#if !TEST_MOBILE
static void test_small_queue_playback(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 0.08, 0, 48000);
    pcm_uninit_feeding(&a);
    a.def_buffer = 0.08;
    assert(pcm_init_feeding(&a));
    pcm_start(&a);
    pump(&a);
    assert(a.read_samples == 3840 && p.pcm_chunk_samples == 1920);
    int64_t elapsed = 0;
    while (elapsed < MP_TIME_MS_TO_NS(5000)) {
        int64_t retry = timer_state(p.feed_timer)->delay;
        assert(retry > 0 && retry <= MP_TIME_MS_TO_NS(20));
        elapsed += retry;
        tick(&a, retry, CMTimeMake(elapsed, 1000000000));
        assert(p.end_time_av - elapsed >= MP_TIME_MS_TO_NS(40));
        assert(p.end_time_av - elapsed <= MP_TIME_MS_TO_NS(80));
    }
    assert(!a.stops && !a.reloads && !a.wait_changes);
    teardown(&a);
}

#endif

static void test_waiting_for_renderer(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    p.pcm_buffered_start = true;
    a.available = 24000;
    a.eof = true;
    p.renderer.verifySignal = YES;
    pcm_start(&a);
    pump(&a);
    tick(&a, PCM_WAIT_NS - 1, kCMTimeZero);
    assert(!ao_pcm_waiting(&a) && !a.stops);
    tick(&a, 1, kCMTimeZero);
    assert(ao_pcm_waiting(&a) && a.wait_changes == 1);
    // A gapless successor arriving while the first sample is still parked
    // must follow that tail at 0.5 s, with exactly one renderer start.
    a.available = 24000;
    tick(&a, MP_TIME_MS_TO_NS(3000), kCMTimeZero);
    assert(ao_pcm_waiting(&a) && !a.stops && a.wait_changes == 1);
    assert(p.synchronizer.starts == 1 && p.end_time_av == MP_TIME_MS_TO_NS(1000));
    tick(&a, PCM_HEARTBEAT_NS, CMTimeMake(1, 10));
    assert(!ao_pcm_waiting(&a) && a.wait_changes == 2);
    fire_timer(&a, PCM_WAIT_NS, CMTimeMake(1, 10));
    assert(ao_pcm_waiting(&a));
    pcm_set_pause(&a, true);
    assert(!ao_pcm_waiting(&a));
    pcm_set_pause(&a, false);
    tick(&a, PCM_WAIT_NS, CMTimeMake(1, 10));
    assert(ao_pcm_waiting(&a) && p.synchronizer.starts == 2);
    tick(&a, MP_TIME_MS_TO_NS(900), CMTimeMake(1, 1));
    assert(!ao_pcm_waiting(&a) && !p.feed_enabled && a.stops == 1);
    teardown(&a);
}

static void test_pause_excludes_stall_timeout(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    pcm_start(&a);
    pump(&a);
    pcm_set_pause(&a, true);
    now += PCM_STALL_NS * 3;
    dispatch_sync(p.queue, ^{
      timer_state(p.feed_timer)->handler();
    });
    assert(!a.reloads && !p.renderer.callback && timer_state(p.feed_timer)->delay == -1);
    pcm_set_pause(&a, false);
    fire_timer(&a, PCM_HEARTBEAT_NS, kCMTimeZero);
    assert(!a.reloads && p.feed_enabled);
    teardown(&a);
}

int main(void) {
    void (*const checks[])(void) = {
        test_route_budget,
        test_airplay_history_budget,
        test_hdmi_pcm_clock,
        test_hdmi_video_preroll,
        test_pcm_video_clock_observations,
        test_audio_route_sharing,
        test_frozen_clock,
        test_runaway_clock,
        test_steady_playback,
        test_short_reads_and_eof,
        test_pause_seek_and_teardown,
        test_early_pause_with_reanchored_airplay_clock,
        test_pause_and_gapless_during_preroll,
        test_gapless_without_ready_callback,
        test_starved_renderer_recovers,
        test_restart_preserves_feeding_budget,
        test_restart_preserves_wireless_tail,
        test_invalid_clock_and_remaining_capacity,
        test_buffered_clock_recovers_after_invalid_readings,
        test_buffered_clock_catches_up_after_freeze,
        test_stalled_renderer_recovers_without_ready_callback,
        test_render_status_and_eof_without_ready_callback,
        test_pause_excludes_stall_timeout,
        test_seek_uses_continuous_renderer_time,
        test_buffered_seek_uses_requested_anchor,
        test_resume_rejects_old_read_head,
        test_slow_wireless_pause_replays_only_unheard_frames,
        test_ready_renderer_without_callback,
        test_first_readiness_and_drain_reset,
        test_exact_chunk_eof_without_ready_callback,
        test_empty_eof,
        test_always_ready_buffer_cadence,
#if !TEST_MOBILE
        test_small_queue_playback,
#endif
        test_waiting_for_renderer,
    };
    size_t count = sizeof(checks) / sizeof(checks[0]);
    @autoreleasepool {
        for (size_t i = 0; i < count; i++)
            checks[i]();
    }
    printf("{\"checksPassed\":%zu}\n", count);
    return 0;
}
