// Small C wrapper around libavcodec's H.264 decoder that outputs IOSurface-backed NV12
// CVPixelBuffers (what the camera extension and the preview layer take).
#pragma once
#include <stdint.h>
#include <CoreVideo/CoreVideo.h>
typedef struct FFDec FFDec;
typedef void (*ffdec_frame_cb)(void *ctx, CVPixelBufferRef pb);
FFDec *ffdec_create(void);
void ffdec_destroy(FFDec *d);
/// Decodes one Annex-B chunk (parameter sets and/or one access unit). Returns <0 on error.
int ffdec_decode(FFDec *d, const uint8_t *data, int len, ffdec_frame_cb cb, void *ctx);
