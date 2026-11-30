#include "ffdec.h"
#include <libavcodec/avcodec.h>
#include <string.h>
#include <emmintrin.h>

struct FFDec {
    AVCodecContext *ctx; AVPacket *pkt; AVFrame *fr;
    CVPixelBufferPoolRef pool; int pw, ph; OSType pfmt;
};

FFDec *ffdec_create(void) {
    const AVCodec *c = avcodec_find_decoder(AV_CODEC_ID_H264);
    if (!c) return NULL;
    FFDec *d = calloc(1, sizeof *d);
    d->ctx = avcodec_alloc_context3(c);
    d->ctx->thread_count = 1;                 // one frame of work at a time: lowest latency
    d->ctx->flags |= AV_CODEC_FLAG_LOW_DELAY;
    if (avcodec_open2(d->ctx, c, NULL) < 0) { ffdec_destroy(d); return NULL; }
    d->pkt = av_packet_alloc(); d->fr = av_frame_alloc();
    return d;
}

void ffdec_destroy(FFDec *d) {
    if (!d) return;
    avcodec_free_context(&d->ctx); av_packet_free(&d->pkt); av_frame_free(&d->fr);
    if (d->pool) CVPixelBufferPoolRelease(d->pool);
    free(d);
}

static void ensure_pool(FFDec *d, int w, int h, OSType fmt) {
    if (d->pool && d->pw == w && d->ph == h && d->pfmt == fmt) return;
    if (d->pool) CVPixelBufferPoolRelease(d->pool);
    CFMutableDictionaryRef a = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFNumberRef nw = CFNumberCreate(NULL, kCFNumberIntType, &w), nh = CFNumberCreate(NULL, kCFNumberIntType, &h);
    CFNumberRef nf = CFNumberCreate(NULL, kCFNumberSInt32Type, &fmt);
    CFDictionaryRef io = CFDictionaryCreate(NULL, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(a, kCVPixelBufferWidthKey, nw); CFDictionarySetValue(a, kCVPixelBufferHeightKey, nh);
    CFDictionarySetValue(a, kCVPixelBufferPixelFormatTypeKey, nf);
    CFDictionarySetValue(a, kCVPixelBufferIOSurfacePropertiesKey, io);
    CFDictionarySetValue(a, kCVPixelBufferMetalCompatibilityKey, kCFBooleanTrue);
    CVPixelBufferPoolCreate(NULL, NULL, a, &d->pool);
    CFRelease(nw); CFRelease(nh); CFRelease(nf); CFRelease(io); CFRelease(a);
    d->pw = w; d->ph = h; d->pfmt = fmt;
}

static void emit(FFDec *d, AVFrame *f, ffdec_frame_cb cb, void *ctx) {
    if (f->format != AV_PIX_FMT_YUV420P && f->format != AV_PIX_FMT_YUVJ420P) return;
    int full = f->color_range == AVCOL_RANGE_JPEG || f->format == AV_PIX_FMT_YUVJ420P;
    OSType fmt = full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    ensure_pool(d, f->width, f->height, fmt);
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, d->pool, &pb) != kCVReturnSuccess) return;
    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *y = CVPixelBufferGetBaseAddressOfPlane(pb, 0); size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    uint8_t *uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1); size_t uvs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    for (int r = 0; r < f->height; r++) memcpy(y + r * ys, f->data[0] + r * f->linesize[0], f->width);
    int cw = (f->width + 1) / 2, ch = (f->height + 1) / 2;
    for (int r = 0; r < ch; r++) {
        const uint8_t *u = f->data[1] + r * f->linesize[1], *v = f->data[2] + r * f->linesize[2];
        uint8_t *o = uv + r * uvs;
        int x = 0;
        for (; x + 16 <= cw; x += 16) {   // SSE2: interleave 16 U and 16 V bytes into 32 UV bytes
            __m128i a = _mm_loadu_si128((const __m128i *)(u + x)), b = _mm_loadu_si128((const __m128i *)(v + x));
            _mm_storeu_si128((__m128i *)(o + 2 * x), _mm_unpacklo_epi8(a, b));
            _mm_storeu_si128((__m128i *)(o + 2 * x + 16), _mm_unpackhi_epi8(a, b));
        }
        for (; x < cw; x++) { o[2 * x] = u[x]; o[2 * x + 1] = v[x]; }
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    // Colour tags so AVFoundation / CoreImage convert to RGB correctly.
    CFStringRef m = (f->colorspace == AVCOL_SPC_BT709 || (f->colorspace == AVCOL_SPC_UNSPECIFIED && f->height >= 720))
                    ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4;
    CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, m, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    cb(ctx, pb);
    CVPixelBufferRelease(pb);
}

int ffdec_decode(FFDec *d, const uint8_t *data, int len, ffdec_frame_cb cb, void *ctx) {
    if (av_new_packet(d->pkt, len) < 0) return -1;
    memcpy(d->pkt->data, data, len);
    int r = avcodec_send_packet(d->ctx, d->pkt);
    av_packet_unref(d->pkt);
    if (r < 0 && r != AVERROR(EAGAIN)) return r;
    while (avcodec_receive_frame(d->ctx, d->fr) == 0) { emit(d, d->fr, cb, ctx); av_frame_unref(d->fr); }
    return 0;
}
