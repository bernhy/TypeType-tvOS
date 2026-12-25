#include "VP9Bridge.h"
#include <TargetConditionals.h>
#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <limits.h>

#if TARGET_OS_TV && !TARGET_OS_SIMULATOR
#include <arm_neon.h>
#include <vpx/vpx_decoder.h>
// vp8dx.h documents its legacy globals as deprecated without attributes.
// We use the supported vpx_codec_vp9_dx() accessor below.
#if defined(__clang__)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdocumentation-deprecated-sync"
#endif
#include <vpx/vp8dx.h>
#if defined(__clang__)
#pragma clang diagnostic pop
#endif

struct TTVP9Context {
    vpx_codec_ctx_t codec;
    char error[256];
};

static int fail(TTVP9Context *ctx, const char *reason) {
    snprintf(ctx->error, sizeof(ctx->error), "%s", reason);
    return -1;
}

TTVP9Context *TTVP9Create(int threads) {
    TTVP9Context *ctx = calloc(1, sizeof(*ctx));
    if (!ctx) return NULL;
    vpx_codec_dec_cfg_t config = { .threads = (unsigned int)threads };
    if (vpx_codec_dec_init(&ctx->codec, vpx_codec_vp9_dx(), &config, 0) != VPX_CODEC_OK) {
        free(ctx);
        return NULL;
    }
    if (vpx_codec_control(&ctx->codec, VP9D_SET_ROW_MT, 1) != VPX_CODEC_OK ||
        vpx_codec_control(&ctx->codec, VP9D_SET_LOOP_FILTER_OPT, 1) != VPX_CODEC_OK) {
        TTVP9Destroy(ctx);
        return NULL;
    }
    return ctx;
}

void TTVP9Destroy(TTVP9Context *ctx) {
    if (!ctx) return;
    vpx_codec_destroy(&ctx->codec);
    free(ctx);
}

const char *TTVP9Error(TTVP9Context *ctx) { return ctx->error; }

// libvpx stores low-aligned 10-bit samples. CoreVideo requires the high
// ten bits of each word. Convert and interleave in one pass, including tails.
static void copy_p010(const vpx_image_t *image, uint8_t *y, size_t ys,
                      uint8_t *uv, size_t uvs) {
    for (size_t row = 0; row < image->d_h; ++row) {
        const uint16_t *src = (const uint16_t *)(image->planes[0] + row * image->stride[0]);
        uint16_t *restrict out = (uint16_t *)(y + row * ys);
        for (size_t col = 0; col < image->d_w; ++col)
            out[col] = (uint16_t)(src[col] << 6);
    }
    for (size_t row = 0; row < image->d_h / 2; ++row) {
        const uint16_t *u = (const uint16_t *)(image->planes[1] + row * image->stride[1]);
        const uint16_t *v = (const uint16_t *)(image->planes[2] + row * image->stride[2]);
        uint16_t *restrict out = (uint16_t *)(uv + row * uvs);
        for (size_t col = 0; col < image->d_w / 2; ++col) {
            out[2 * col] = (uint16_t)(u[col] << 6);
            out[2 * col + 1] = (uint16_t)(v[col] << 6);
        }
    }
}

static int copy_image(TTVP9Context *ctx, const vpx_image_t *image, CVPixelBufferRef dest) {
    const unsigned w = image->d_w, h = image->d_h;
    const int ten = image->fmt == VPX_IMG_FMT_I42016 && image->bit_depth == 10;
    const unsigned rowBytes = w * (ten ? 2 : 1);
    if ((!ten && (image->fmt != VPX_IMG_FMT_I420 || image->bit_depth != 8)) ||
        w == 0 || h == 0 || (w & 1) || (h & 1) ||
        CVPixelBufferGetWidth(dest) != w || CVPixelBufferGetHeight(dest) != h ||
        !image->planes[0] || !image->planes[1] || !image->planes[2] ||
        image->stride[0] < (int)rowBytes || image->stride[1] < (int)(rowBytes/2) ||
        image->stride[2] < (int)(rowBytes/2))
        return fail(ctx, "unexpected VP9 output format/dimensions");
    const int full = image->range == VPX_CR_FULL_RANGE;
    const OSType expected = ten
        ? (full ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        : (full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    if (CVPixelBufferGetPixelFormatType(dest) != expected ||
        CVPixelBufferGetPlaneCount(dest) != 2)
        return fail(ctx, "VP9 output range does not match pixel buffer");
    if (CVPixelBufferLockBaseAddress(dest, 0) != kCVReturnSuccess)
        return fail(ctx, "CVPixelBufferLockBaseAddress failed");
    uint8_t *y = CVPixelBufferGetBaseAddressOfPlane(dest, 0);
    uint8_t *uv = CVPixelBufferGetBaseAddressOfPlane(dest, 1);
    const size_t ys = CVPixelBufferGetBytesPerRowOfPlane(dest, 0);
    const size_t uvs = CVPixelBufferGetBytesPerRowOfPlane(dest, 1);
    if (!y || !uv || ys < rowBytes || uvs < rowBytes) {
        CVPixelBufferUnlockBaseAddress(dest, 0);
        return fail(ctx, "invalid VP9 destination plane");
    }
    if (ten) {
        copy_p010(image, y, ys, uv, uvs);
        CVPixelBufferUnlockBaseAddress(dest, 0);
        return 1;
    }
    for (unsigned row = 0; row < h; ++row)
        memcpy(y + row * ys, image->planes[0] + row * image->stride[0], w);
    // I420 -> NV12, vectorized interleave. No RGB conversion or re-encode.
    for (unsigned row = 0; row < h/2; ++row) {
        const uint8_t *u = image->planes[1] + row * image->stride[1];
        const uint8_t *v = image->planes[2] + row * image->stride[2];
        uint8_t *out = uv + row * uvs;
        unsigned col = 0;
        for (; col + 16 <= w/2; col += 16) {
            uint8x16x2_t pair;
            pair.val[0] = vld1q_u8(u + col);
            pair.val[1] = vld1q_u8(v + col);
            vst2q_u8(out + 2 * col, pair);
        }
        for (; col < w/2; ++col) {
            out[2*col] = u[col];
            out[2*col+1] = v[col];
        }
    }
    CVPixelBufferUnlockBaseAddress(dest, 0);
    return 1;
}

int TTVP9Decode(TTVP9Context *ctx, CMSampleBufferRef packet, CVPixelBufferRef dest) {
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(packet);
    if (!block) return fail(ctx, "missing compressed VP9 block");
    size_t size = CMBlockBufferGetDataLength(block);
    if (size == 0 || size > UINT_MAX) return fail(ctx, "invalid compressed VP9 block size");
    char *bytes = NULL;
    size_t contiguous = 0;
    uint8_t *copy = NULL;
    if (CMBlockBufferGetDataPointer(block, 0, &contiguous, NULL, &bytes) != noErr ||
        contiguous < size || !bytes) {
        copy = malloc(size);
        if (!copy) return fail(ctx, "compressed VP9 allocation failed");
        if (CMBlockBufferCopyDataBytes(block, 0, size, copy) != noErr) {
            free(copy);
            return fail(ctx, "compressed VP9 copy failed");
        }
        bytes = (char *)copy;
    }
    const vpx_codec_err_t result = vpx_codec_decode(&ctx->codec,
        (const uint8_t *)bytes, (unsigned int)size, NULL, 0);
    free(copy);
    if (result != VPX_CODEC_OK) {
        const char *detail = vpx_codec_error_detail(&ctx->codec);
        return fail(ctx, detail ? detail : vpx_codec_error(&ctx->codec));
    }
    vpx_codec_iter_t iter = NULL;
    const vpx_image_t *image;
    int count = 0;
    while ((image = vpx_codec_get_frame(&ctx->codec, &iter))) {
        if (!dest) continue;
        if (++count > 1)
            return fail(ctx, "multiple display frames in a single VP9 packet");
        if (copy_image(ctx, image, dest) < 0) return -1;
    }
    return count == 0 ? 0 : 1;
}

#else
// The app and policy tests also build on the tvOS simulator, but the
// static arm64 device library is not linked into that target.
struct TTVP9Context { int unused; };
TTVP9Context *TTVP9Create(int threads) { (void)threads; return NULL; }
void TTVP9Destroy(TTVP9Context *ctx) { (void)ctx; }
int TTVP9Decode(TTVP9Context *ctx, CMSampleBufferRef packet, CVPixelBufferRef dest) {
    (void)ctx; (void)packet; (void)dest; return -1;
}
const char *TTVP9Error(TTVP9Context *ctx) { (void)ctx; return "libvpx unavailable on simulator"; }
#endif
