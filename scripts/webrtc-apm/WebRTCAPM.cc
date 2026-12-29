#include "WebRTCAPM.h"

#include <vector>

#include "api/audio/audio_processing.h"

struct WebRTCAPM {
  rtc::scoped_refptr<webrtc::AudioProcessing> apm;
  webrtc::StreamConfig capture;
  webrtc::StreamConfig render;
  // ProcessReverseStream always writes its output somewhere.
  std::vector<float> scratch;
  std::vector<float*> scratch_channels;
};

WebRTCAPM* webrtc_apm_create(int capture_rate, int capture_channels,
                             int render_rate, int render_channels) {
  if (capture_rate < 8000 || render_rate < 8000 || capture_rate % 100 != 0 ||
      render_rate % 100 != 0 || capture_channels < 1 || render_channels < 1) {
    return nullptr;
  }
  webrtc::AudioProcessing::Config config;
  config.pipeline.multi_channel_render = render_channels > 1;
  config.pipeline.multi_channel_capture = capture_channels > 1;
  config.echo_canceller.enabled = true;
  config.high_pass_filter.enabled = true;

  auto apm = webrtc::AudioProcessingBuilder().SetConfig(config).Create();
  if (!apm) return nullptr;
  auto* state = new WebRTCAPM{
      apm, webrtc::StreamConfig(capture_rate, capture_channels),
      webrtc::StreamConfig(render_rate, render_channels), {}, {}};
  const size_t frames = state->render.num_frames();
  state->scratch.resize(frames * render_channels);
  for (int i = 0; i < render_channels; ++i) {
    state->scratch_channels.push_back(state->scratch.data() + i * frames);
  }
  return state;
}

void webrtc_apm_destroy(WebRTCAPM* apm) { delete apm; }

bool webrtc_apm_process(WebRTCAPM* state, const float* const* render,
                        float* const* capture) {
  if (state->apm->ProcessReverseStream(render, state->render, state->render,
                                       state->scratch_channels.data()) != 0) {
    return false;
  }
  state->apm->set_stream_delay_ms(0);
  return state->apm->ProcessStream(capture, state->capture, state->capture,
                                   capture) == 0;
}
