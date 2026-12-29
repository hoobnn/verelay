#ifndef WEBRTC_APM_H
#define WEBRTC_APM_H

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/// WebRTC's echo canceller (AEC3) behind a C interface. Not thread-safe:
/// every call on one instance must be serialized.
typedef struct WebRTCAPM WebRTCAPM;

/// Rates must be multiples of 100 Hz; both sides take 10 ms frames of
/// deinterleaved float samples. Returns NULL on an unsupported format.
WebRTCAPM *webrtc_apm_create(int capture_rate, int capture_channels,
                             int render_rate, int render_channels);
void webrtc_apm_destroy(WebRTCAPM *apm);

/// Feeds the 10 ms that was played, then removes it from the 10 ms that was
/// captured, in place. Returns false if WebRTC rejected either frame.
bool webrtc_apm_process(WebRTCAPM *apm, const float *const *render, float *const *capture);

#ifdef __cplusplus
}
#endif

#endif
