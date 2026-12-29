#include <assert.h>
#include <stdio.h>
#include "avfoundation_pip.h"

static CVPixelBufferRef sized_buffer(OSType format, int width, int height) {
    CVPixelBufferRef result = NULL;
    NSDictionary *attrs = @{(id)kCVPixelBufferMetalCompatibilityKey : @YES, (id)kCVPixelBufferIOSurfacePropertiesKey : @{}};
    assert(CVPixelBufferCreate(NULL, width, height, format, (CFDictionaryRef)attrs, &result) == kCVReturnSuccess);
    return result;
}

static CVPixelBufferRef buffer(OSType format) { return sized_buffer(format, 64, 32); }

static void compare_pixel(const struct avf_overlay_color *color, const struct pip_params *params, const uint8_t bgra[4]) {
    double yuv[3] = {0.42, -0.08, 0.07};
    pip_rgb input = simd_make_float3(64 + 876 * yuv[0], 512 + 896 * yuv[1], 512 + 896 * yuv[2]);
    pip_rgb rgb = simd_make_float3(bgra[2], bgra[1], bgra[0]) / 255.0f;
    pip_rgb result = pip_pixel(params, input, rgb, bgra[3] / 255.0f);
    avf_blend_pixel(color, bgra, yuv);
    assert(fabs(result.x - (64 + 876 * yuv[0])) < 0.1);
    assert(fabs(result.y - (512 + 896 * yuv[1])) < 0.1);
    assert(fabs(result.z - (512 + 896 * yuv[2])) < 0.1);
}

static void fill(CVPixelBufferRef src, CVPixelBufferRef sub) {
    assert(CVPixelBufferLockBaseAddress(src, 0) == 0);
    for (int plane = 0; plane < 2; plane++) {
        uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(src, plane);
        for (size_t y = 0; y < CVPixelBufferGetHeightOfPlane(src, plane); y++) {
            uint16_t *row = (uint16_t *)(base + y * CVPixelBufferGetBytesPerRowOfPlane(src, plane));
            for (int x = 0; x < 64; x++)
                row[x] = (plane ? 512 : 64 + 12 * x) << 6;
        }
    }
    CVPixelBufferUnlockBaseAddress(src, 0);
    assert(CVPixelBufferLockBaseAddress(sub, 0) == 0);
    for (int y = 0; y < 32; y++) {
        uint8_t *row = (uint8_t *)CVPixelBufferGetBaseAddress(sub) + y * CVPixelBufferGetBytesPerRow(sub);
        memset(row, 0, 64 * 4);
        memset(row, 255, 8 * 4);
        row[32 + 2] = row[32 + 3] = 128;
    }
    CVPixelBufferUnlockBaseAddress(sub, 0);
}

static int read_code(CVPixelBufferRef buffer, int plane, int x) {
    assert(CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly) == 0);
    uint16_t *base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane);
    int code = base[x] >> 6;
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return code;
}

static void test_color(struct avf_pip_context *ctx, enum avf_transfer trc, double white) {
    OSType format = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    CVPixelBufferRef src = buffer(format), dst = buffer(format), gpu = buffer(format), sub = buffer(kCVPixelFormatType_32BGRA);
    fill(src, sub);
    struct avf_overlay_color color = {
        .transfer = trc,
        .kr = .2627,
        .kb = .0593,
        .white_nits = white,
        .rgb_matrix = {{.627403896, .329283038, .043313066}, {.069097289, .919540395, .011362316}, {.016391439, .088013308, .895595253}}};
    struct pip_params p;
    assert(avf_pip_prepare(&p, &color, format, NULL));
    p.overlay = 1;
    compare_pixel(&color, &p, (uint8_t[]){0, 0, 0, 0});
    compare_pixel(&color, &p, (uint8_t[]){255, 255, 255, 255});
    compare_pixel(&color, &p, (uint8_t[]){0, 0, 0, 128});
    compare_pixel(&color, &p, (uint8_t[]){7, 33, 64, 74});
    assert(avf_pip_cpu(&p, src, sub, dst));
    assert(read_code(src, 0, 0) == 64 && read_code(dst, 0, 40) == 544);
    double nits[3] = {(read_code(dst, 0, 0) - 64) / 876.0, 0, 0};
    nits[1] = nits[2] = nits[0];
    avf_to_nits(trc, nits, color.kr, color.kb);
    double expected = trc == AVF_PQ || trc == AVF_HLG ? white : 100;
    assert(fabs(nits[0] - expected) < expected * 0.01);
    if (ctx->pipeline) {
        assert(avf_pip_gpu(ctx, &p, src, sub, gpu));
        for (int plane = 0; plane < 2; plane++) {
            for (int x = 0; x < 64; x++)
                assert(abs(read_code(dst, plane, x) - read_code(gpu, plane, x)) <= 1);
        }
    }

    if (trc == AVF_HLG || trc == AVF_PQ) {
        p.tone_map = 1;
        CVPixelBufferRef sdr = buffer(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
        assert(avf_pip_cpu(&p, src, sub, sdr));
        if (ctx->pipeline)
            assert(avf_pip_gpu(ctx, &p, src, sub, sdr));
        avf_pip_tag(src, sdr, AVF_PIP_SDR);
        assert(CFEqual(CVBufferGetAttachment(sdr, kCVImageBufferTransferFunctionKey, NULL), kCVImageBufferTransferFunction_ITU_R_709_2));
        CVPixelBufferRelease(sdr);
    }
    CVPixelBufferRelease(src);
    CVPixelBufferRelease(dst);
    CVPixelBufferRelease(gpu);
    CVPixelBufferRelease(sub);
}

static void test_routes(struct avf_pip_context *ctx) {
    OSType format = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    CVPixelBufferRef src = buffer(format), dst = buffer(format), sub = buffer(kCVPixelFormatType_32BGRA);
    fill(src, sub);
    fill(dst, sub);
    assert(avf_pip_route(src) == AVF_PIP_COMPOSITED);
    CFStringRef rpu = CFSTR("DolbyVisionRPUData"), session = CFSTR("MPVUI.NativeDolbyVisionSession");
    CFStringRef profile = CFSTR("MPVUI.NativeDolbyVisionSessionProfile");
    CFStringRef compatibility = CFSTR("MPVUI.NativeDolbyVisionSessionCompatibility");
    CFStringRef converted = CFSTR("MPVUI.NativeDolbyVisionProfile7To81");
    avf_set_data(src, rpu, (uint8_t[]){1, 2, 3}, 3);
    assert(avf_pip_route(src) == AVF_PIP_VIDEO_ONLY);
    avf_set_attachment(src, session, kCFBooleanTrue);
    avf_set_attachment(src, profile, (CFNumberRef) @8);
    assert(avf_pip_route(src) == AVF_PIP_VIDEO_ONLY);
    avf_set_attachment(src, compatibility, (CFNumberRef) @1);
    assert(avf_pip_route(src) == AVF_PIP_HDR10);
    avf_set_attachment(src, compatibility, (CFNumberRef) @4);
    assert(avf_pip_route(src) == AVF_PIP_HLG);
    avf_set_attachment(src, profile, (CFNumberRef) @7);
    avf_set_attachment(src, compatibility, (CFNumberRef) @6);
    assert(avf_pip_route(src) == AVF_PIP_VIDEO_ONLY);
    avf_set_attachment(src, converted, kCFBooleanTrue);
    assert(avf_pip_route(src) == AVF_PIP_HDR10);
    CVBufferRemoveAttachment(src, converted);
    avf_set_attachment(src, profile, (CFNumberRef) @5);
    assert(avf_pip_route(src) == AVF_PIP_CONVERTED);
    CFStringRef keys[] = {
        rpu, session, profile, compatibility, converted, CFSTR("HDR10PlusPerFrameData"), kCVImageBufferContentLightLevelInfoKey};
    for (int route = AVF_PIP_HDR10; route <= AVF_PIP_SDR; route++) {
        for (size_t i = 0; i < sizeof(keys) / sizeof(*keys); i++)
            CVBufferSetAttachment(dst, keys[i], kCFBooleanTrue, kCVAttachmentMode_ShouldNotPropagate);
        avf_pip_tag(src, dst, route);
        for (size_t i = 0; i < sizeof(keys) / sizeof(*keys); i++)
            assert(!CVBufferHasAttachment(dst, keys[i]));
        assert(CVBufferHasAttachment(src, rpu));
        CFStringRef transfer = route == AVF_PIP_SDR   ? kCVImageBufferTransferFunction_ITU_R_709_2
                               : route == AVF_PIP_HLG ? kCVImageBufferTransferFunction_ITU_R_2100_HLG
                                                      : kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ;
        assert(CFEqual(CVBufferGetAttachment(dst, kCVImageBufferTransferFunctionKey, NULL), transfer));
        if (route == AVF_PIP_HLG || route == AVF_PIP_HDR10) {
            if (@available(macOS 15.0, *)) {
                CVPixelBufferRef hd = sized_buffer(format, 1920, 1080);
                assert(CVPixelBufferLockBaseAddress(hd, 0) == kCVReturnSuccess);
                for (int i = 0; i < 2; i++) {
                    uint16_t *plane = CVPixelBufferGetBaseAddressOfPlane(hd, i);
                    size_t samples = CVPixelBufferGetBytesPerRowOfPlane(hd, i) * CVPixelBufferGetHeightOfPlane(hd, i) / 2;
                    for (size_t k = 0; k < samples; k++)
                        plane[k] = 512 << 6;
                }
                CVPixelBufferUnlockBaseAddress(hd, 0);
                avf_pip_tag(src, hd, route);
                bool regenerated = avf_pip_generate(ctx, hd, 24);
                assert(regenerated == CVBufferHasAttachment(hd, rpu));
                printf("PiP regenerated %s Dolby Vision metadata: %s\n", route == AVF_PIP_HLG ? "HLG" : "PQ", regenerated ? "yes" : "no");
                CVPixelBufferRelease(hd);
                if (ctx->generator)
                    CFRelease(ctx->generator);
                ctx->generator = NULL;
            }
        }
    }
    CVPixelBufferRelease(src);
    CVPixelBufferRelease(dst);
    CVPixelBufferRelease(sub);
}

// Exercise the actual VO route selection with a deterministic allocation
// failure. The Profile 5 path must never use the unconverted YUV compositor.
struct priv {
    bool osd_cache_valid, has_subtitle, has_subtitle_track;
    enum avf_pip_presentation pending_presentation;
    CVPixelBufferRef cachedSubtitleBuffer;
    struct avf_pip_context pip;
    int64_t pool_frame_duration_ns;
    OSType outputPool;
    struct avf_overlay_color color;
    int permitted_bits;
};
struct vo {
    struct priv *priv;
};
typedef struct {
    struct {
        size_t size;
        const uint8_t *data;
    } *dovi;
    double nominal_fps;
} mp_image_t;

static bool create_output_pool(struct vo *vo, int w, int h, OSType format) {
    assert(w == 64 && h == 32);
    vo->priv->outputPool = format;
    return true;
}

static CVReturn allocate_frame(struct vo *vo, OSType format, CVPixelBufferRef *dst) {
    if (vo->priv->permitted_bits < (format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ? 10 : 8))
        return kCVReturnWouldExceedAllocationThreshold;
    *dst = buffer(format);
    return kCVReturnSuccess;
}

#define avf_pool_get_buffer_for_frame(vo, pool, reserve, dst) allocate_frame(vo, pool, dst)
#define mp_time_ns() 0
#define MP_TIME_S_TO_NS(s) ((int64_t)(s) * 1000000000)
#define MP_VERBOSE(...) ((void)0)
#define get_overlay_color(vo, src) ((vo)->priv->color)
#define composite_frame(...) (abort(), (CVPixelBufferRef)NULL)
#define composite_yuv_frame(...) (abort(), (CVPixelBufferRef)NULL)
#define copy_pixel_buffer_planes(...) (abort(), false)
#include "pip_frame.h"

static void test_recovery(struct pl_dovi_metadata *dovi, struct avf_overlay_color color, CVPixelBufferRef src, CVPixelBufferRef sub) {
    struct priv p = {.has_subtitle = true, .has_subtitle_track = true, .color = color, .cachedSubtitleBuffer = sub};
    struct vo vo = {.priv = &p};
    mp_image_t frame = {.nominal_fps = 24};
    p.pip.retry_gpu_ns = 1; // Metal unavailable in the background.
    avf_set_data(src, CFSTR("DolbyVisionRPUData"), (uint8_t[]){1, 2, 3}, 3);
    avf_set_attachment(src, CFSTR("MPVUI.NativeDolbyVisionSession"), kCFBooleanTrue);
    avf_set_attachment(src, CFSTR("MPVUI.NativeDolbyVisionSessionProfile"), (CFNumberRef) @5);
    assert(!pip_frame(&vo, &frame, src, false, false, false) && p.pending_presentation == AVF_PIP_VIDEO_ONLY);
    p.osd_cache_valid = true;
    assert(!pip_frame(&vo, &frame, src, false, false, false) && p.pending_presentation == AVF_PIP_VIDEO_ONLY);
    frame.dovi = &(typeof(*frame.dovi)){sizeof(*dovi), (uint8_t *)dovi};
    // No available output buffers. Returning NULL preserves the input sample.
    assert(!pip_frame(&vo, &frame, src, false, false, false) && p.pending_presentation == AVF_PIP_VIDEO_ONLY);
    assert(CVBufferHasAttachment(src, CFSTR("DolbyVisionRPUData")) && read_code(src, 0, 0) == 64);

    p.permitted_bits = 8;
    CVPixelBufferRef out = pip_frame(&vo, &frame, src, false, false, false);
    assert(out && p.pending_presentation == AVF_PIP_SDR);
    assert(CVPixelBufferGetPixelFormatType(out) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    assert(!CVBufferHasAttachment(out, CFSTR("DolbyVisionRPUData")));
    assert(CVPixelBufferLockBaseAddress(out, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess);
    assert(*(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(out, 0) > 200);
    CVPixelBufferUnlockBaseAddress(out, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(out);

    p.permitted_bits = 10;
    out = pip_frame(&vo, &frame, src, false, false, false);
    assert(out && p.pending_presentation == AVF_PIP_CONVERTED && read_code(out, 0, 0) > 500);
    assert(!CVBufferHasAttachment(out, CFSTR("DolbyVisionRPUData")));
    CVPixelBufferRelease(out);
    // A gap in cues holds the output format. Deselecting the track restores the source.
    p.has_subtitle = false;
    p.cachedSubtitleBuffer = NULL;
    out = pip_frame(&vo, &frame, src, false, false, false);
    assert(out && p.pending_presentation == AVF_PIP_CONVERTED && read_code(out, 0, 0) < 500);
    CVPixelBufferRelease(out);
    p.has_subtitle_track = false;
    assert(!pip_frame(&vo, &frame, src, false, false, false) && p.pending_presentation == AVF_PIP_ORIGINAL);
    assert(CVBufferHasAttachment(src, CFSTR("DolbyVisionRPUData")) && read_code(src, 0, 0) == 64);
    avf_pip_release(&p.pip);
}

static void test_reshape(struct avf_pip_context *ctx) {
    OSType format = kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
    struct avf_overlay_color color = {
        .transfer = AVF_PQ, .kr = .2627, .kb = .0593, .white_nits = 203, .rgb_matrix = {{1, 0, 0}, {0, 1, 0}, {0, 0, 1}}};
    struct pip_params p;
    struct pl_dovi_metadata dovi = {0};
    // An incomplete mapping cannot be interpreted as plain YCbCr.
    assert(!avf_pip_prepare(&p, &color, format, &dovi));
    for (int i = 0; i < 3; i++) {
        dovi.nonlinear.m[i][i] = 1;
        dovi.linear.m[i][i] = 1;
        dovi.comp[i].num_pivots = 2;
        dovi.comp[i].pivots[1] = 1;
        dovi.comp[i].poly_coeffs[0][1] = 1;
    }
    dovi.comp[0].method[0] = 1;
    dovi.comp[0].mmr_order[0] = 4;
    assert(!avf_pip_prepare(&p, &color, format, &dovi));
    // Restore a valid MMR curve on the next frame. Each order includes
    // both the component and the cross-products of the input channels.
    dovi.comp[0].mmr_order[0] = 3;
    dovi.comp[0].mmr_coeffs[0][0][0] = 0.5f;
    dovi.comp[0].mmr_coeffs[0][1][3] = 0.75f;
    dovi.comp[0].mmr_coeffs[0][2][6] = 0.25f;
    assert(avf_pip_prepare(&p, &color, format, &dovi));
    float v = pip_reshape(&p.curve[0], simd_make_float3(.5f, .5f, .5f), 0);
    assert(fabsf(v - (0.25f + 0.75f / 16 + 0.25f / 512)) < 1e-6f);
    CVPixelBufferRef src = buffer(format), sub = buffer(kCVPixelFormatType_32BGRA);
    CVPixelBufferRef dst = buffer(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    fill(src, sub);
    test_recovery(&dovi, color, src, sub);
    assert(avf_pip_cpu(&p, src, NULL, dst));
    assert(read_code(src, 0, 0) == 64);
    assert(read_code(dst, 0, 0) != 64);
    if (ctx->pipeline) {
        CVPixelBufferRef gpu = buffer(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
        assert(avf_pip_gpu(ctx, &p, src, NULL, gpu));
        for (int plane = 0; plane < 2; plane++)
            for (int x = 0; x < 64; x++)
                assert(abs(read_code(dst, plane, x) - read_code(gpu, plane, x)) <= 1);
        CVPixelBufferRelease(gpu);
    }
    CVPixelBufferRelease(dst);
    CVPixelBufferRelease(src);
    CVPixelBufferRelease(sub);
}

int main(void) {
    @autoreleasepool {
        struct avf_pip_context ctx = {0};
        NSError *error = nil;
        if (MTLCreateSystemDefaultDevice() && !avf_pip_init_gpu(&ctx, &error)) {
            NSLog(@"PiP GPU failure %@", error);
            return 1;
        }
        test_routes(&ctx);
        test_reshape(&ctx);
        for (int i = AVF_SRGB; i <= AVF_LINEAR; i++) {
            test_color(&ctx, i, 203);
            test_color(&ctx, i, 120);
        }
        printf("PiP CPU%s pixel checks passed\n", ctx.pipeline ? " and Metal" : "");
        avf_pip_release(&ctx);
    }
    return 0;
}
