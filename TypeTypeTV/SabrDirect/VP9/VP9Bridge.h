#ifndef TYPETYPE_VP9_BRIDGE_H
#define TYPETYPE_VP9_BRIDGE_H
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct TTVP9Context TTVP9Context;
TTVP9Context * _Nullable TTVP9Create(int threads);
void TTVP9Destroy(TTVP9Context * _Nonnull context);
// 1 = visible output, 0 = no output/discarded, -1 = decoder/copy failure.
// A null destination still decodes reference frames without allocating NV12.
int TTVP9Decode(TTVP9Context * _Nonnull context,
                CMSampleBufferRef _Nonnull packet,
                CVPixelBufferRef _Nullable destination);
const char * _Nonnull TTVP9Error(TTVP9Context * _Nonnull context);

#ifdef __cplusplus
}
#endif
#endif
