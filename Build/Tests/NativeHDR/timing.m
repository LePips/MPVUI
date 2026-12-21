/* Production frame timing with a real CoreMedia timebase and synthetic frames. */
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#include <assert.h>
#include <math.h>
#include <stdbool.h>
#include <stdio.h>

#define MP_TIME_US_TO_NS(t) ((int64_t)((t) * 1000LL))
#define MP_TIME_MS_TO_NS(t) ((int64_t)((t) * 1000000LL))
#define MP_TIME_S_TO_NS(t) ((int64_t)((t) * 1000000000LL))
#define MPCLAMP(x, lo, hi) fmin(fmax(x, lo), hi)
#define MPMIN(a, b) ((a) < (b) ? (a) : (b))
#define MP_NOPTS_VALUE (-1e20)
#define MP_VERBOSE(...) ((void)0)
#define MP_WARN(...) assert(!"CoreMedia timebase operation failed")

#include "timing_core.h"

struct mp_image {
    double pts;
};
struct vo_frame {
    struct mp_image *current;
    bool repeat, redraw;
    int64_t pts;
    double playback_rate;
    bool display_synced;
    double ideal_frame_duration, duration;
};
struct priv {
    struct mp_image *next_image;
    double next_pts;
    CMTimebaseRef timebase;
    bool presentation_host;
    int64_t expected_host_ns;
    int64_t next_present_host_ns, next_media_pts_ns, last_media_pts_ns;
    bool next_media_pts_valid, last_media_pts_valid;
    double next_timebase_rate;
    bool next_timebase_rate_valid;
    bool timebase_anchor_valid, timebase_paused, playback_paused;
    double timebase_rate, timebase_applied_rate, servo_integral;
    int64_t last_rate_update_ns, last_servo_eval_ns, diag_drift_peak_ns;
    int diag_rate_update_count, diag_anchor_count;
    int64_t pool_frame_duration_ns;
};
struct vo {
    struct priv *priv;
};

static int64_t simulated_time_ns;
static int64_t mp_time_ns(void) {
    if (simulated_time_ns)
        return simulated_time_ns;
    return CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), NSEC_PER_SEC, kCMTimeRoundingMethod_Default).value;
}

@interface TestMetrics : NSObject
@property NSInteger totalNumberOfFrames, numberOfDroppedFrames;
@end
@implementation TestMetrics
@end

@interface TestRenderer : NSObject
@property(copy) void (^reply)(TestMetrics *);
@end
@implementation TestRenderer
- (void)loadVideoPerformanceMetricsWithCompletionHandler:(void (^)(TestMetrics *))reply {
    assert(!self.reply);
    self.reply = reply;
}
@end
#define AVSampleBufferVideoRenderer TestRenderer
#define AVVideoPerformanceMetrics TestMetrics

// Image ownership is unrelated to timing. The test retains all synthetic frames.
static void mp_image_unrefp(struct mp_image **image) { *image = NULL; }
static struct mp_image *mp_image_new_ref(struct mp_image *image) { return image; }

#include "timing_functions.h"

static void test_renderer_feedback(void) {
    struct vo vo = {0};
    TestRenderer *renderer = [TestRenderer new];
    TestMetrics *metrics = [TestMetrics new];
    MPVAVFPresentationFeedback *feedback = [MPVAVFPresentationFeedback new];
    int64_t interval = llrint(1e9 / 24);
    simulated_time_ns = MP_TIME_S_TO_NS(1);
    assert(![feedback offsetFor:&vo renderer:renderer duration:interval]);
    assert(!renderer.reply);
    for (int i = 0; i < 3; i++) {
        simulated_time_ns += MP_TIME_MS_TO_NS(350);
        assert(![feedback offsetFor:&vo renderer:renderer duration:interval]);
        metrics.totalNumberOfFrames += 8;
        metrics.numberOfDroppedFrames += i == 0 ? 3 : i;
        renderer.reply(metrics);
        renderer.reply = nil;
    }
    // Initial flushes and isolated drops must not move any timestamps.
    // Repeated misses make a single bounded adjustment.
    for (int i = 0; i < 5; i++) {
        simulated_time_ns += MP_TIME_MS_TO_NS(350);
        assert([feedback offsetFor:&vo renderer:renderer duration:interval] == MP_TIME_MS_TO_NS(8));
        assert(!renderer.reply);
    }
    assert(!avf_late_frame_offset(interval, -8, -1));
    assert(!avf_late_frame_offset(interval, 8, 1));
    assert(avf_late_frame_offset(16666666, 18, 2) == 16666666 / 4);
    [feedback release];
    feedback = [MPVAVFPresentationFeedback new];
    assert(![feedback offsetFor:&vo renderer:renderer duration:interval]);
    simulated_time_ns += MP_TIME_MS_TO_NS(350);
    assert(![feedback offsetFor:&vo renderer:renderer duration:interval]);
    simulated_time_ns += MP_TIME_MS_TO_NS(350);
    assert(![feedback offsetFor:&vo renderer:renderer duration:interval]);
    [feedback release];
    renderer.reply(nil); // The previous renderer may complete after teardown.
    renderer.reply = nil;
    [renderer release];
    [metrics release];
    simulated_time_ns = 0;
}

static void present(struct vo *vo, double pts, double rate, bool redraw) {
    struct mp_image image = {.pts = pts};
    struct vo_frame frame = {
        .current = &image,
        .pts = mp_time_ns(),
        .playback_rate = rate,
        .redraw = redraw,
    };
    assert(draw_frame(vo, &frame));
    update_media_timebase_for_frame(vo);
    assert(vo->priv->timebase_rate == rate);
    assert(CMTimebaseGetRate(vo->priv->timebase) == (vo->priv->playback_paused ? 0 : rate));
    CMTime scheduled = CMSyncConvertTime(CMTimeMake(frame.pts, NSEC_PER_SEC), CMClockGetHostTimeClock(), vo->priv->timebase);
    assert(fabs(CMTimeGetSeconds(scheduled) - pts) < 0.02);
    mp_image_unrefp(&vo->priv->next_image);
}

static void test_host_cadence(void) {
    struct priv p = {.presentation_host = true};
    struct vo vo = {.priv = &p};
    struct mp_image image = {0};
    struct vo_frame frame = {.current = &image, .playback_rate = 1};
    int64_t base = MP_TIME_S_TO_NS(100);
    const double rates[] = {24000.0 / 1001, 24, 60000.0 / 1001, 60};
    for (size_t r = 0; r < sizeof(rates) / sizeof(rates[0]); r++) {
        double fps = rates[r];
        reset_media_timing(&p);
        int64_t interval = llrint(1e9 / fps);
        frame.duration = interval;
        for (int i = 0; i < 10 * fps; i++) {
            image.pts = round(1000.0 * i / fps) / 1000;
            frame.pts = base + MP_TIME_S_TO_NS(image.pts);
            assert(draw_frame(&vo, &frame));
            assert(p.next_present_host_ns == base + i * interval);
        }
    }

    // A change in phase larger than the rounding tolerance must be honored
    // immediately. So must a speed change, redraw and the first post-seek frame.
    image.pts += 0.017;
    frame.pts = p.expected_host_ns + MP_TIME_MS_TO_NS(5);
    assert(draw_frame(&vo, &frame) && p.next_present_host_ns == frame.pts);
    image.pts += 0.017;
    frame.playback_rate = 1.25;
    frame.pts = p.expected_host_ns - MP_TIME_MS_TO_NS(1);
    assert(draw_frame(&vo, &frame) && p.next_present_host_ns == frame.pts);
    frame.redraw = true;
    frame.pts = p.expected_host_ns + MP_TIME_MS_TO_NS(1);
    assert(draw_frame(&vo, &frame) && p.next_present_host_ns == frame.pts && !p.expected_host_ns);
    frame.redraw = false;
    assert(draw_frame(&vo, &frame) && p.expected_host_ns);
    reset_media_timing(&p);
    assert(!p.expected_host_ns);
    image.pts = 0;
    frame.pts = base;
    assert(draw_frame(&vo, &frame) && p.next_present_host_ns == base);
    // The host correction must not move timestamps on the media clock.
    p.presentation_host = false;
    image.pts = 0.017;
    frame.pts = p.expected_host_ns - MP_TIME_MS_TO_NS(1);
    assert(draw_frame(&vo, &frame) && p.next_present_host_ns == frame.pts && !p.expected_host_ns);
    mp_image_unrefp(&p.next_image);
}

int main(void) {
    test_renderer_feedback();
    test_host_cadence();
    struct priv p = {0};
    struct vo vo = {.priv = &p};
    assert(CMTimebaseCreateWithSourceClock(NULL, CMClockGetHostTimeClock(), &p.timebase) == noErr);
    reset_media_timing(&p);

    // Every changed rate must apply on its first frame, including small changes
    // and rates outside the removed estimator's 0.05...8 range.
    double rates[] = {1.5, 0.5, 2, 1.005, 1, 0.01, 100};
    for (size_t i = 0; i < sizeof(rates) / sizeof(rates[0]); i++) {
        int anchors = p.diag_anchor_count;
        present(&vo, 2 + i * 0.037, rates[i], false);
        assert(p.diag_anchor_count == anchors + 1);
    }

    // A paused redraw stores the new nominal rate while keeping the clock stopped.
    p.playback_paused = true;
    present(&vo, 4, 0.75, true);
    p.playback_paused = false;
    present(&vo, 4.041, 0.75, false);

    // Seek resets must not delay the first frame's new rate or infer speed from
    // the timestamp discontinuity. The same applies to irregular frame cadence.
    reset_media_timing(&p);
    present(&vo, 20, 1.25, false);
    present(&vo, 3, 1.25, false);
    present(&vo, 3.2, 1.25, false);

    CFRelease(p.timebase);
    puts("Presentation timing: first-frame speed changes, paused redraw, seek and irregular cadence passed");
    return 0;
}
