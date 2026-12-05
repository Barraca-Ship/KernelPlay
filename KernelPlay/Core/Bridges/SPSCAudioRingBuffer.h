#ifndef SPSC_AUDIO_RING_BUFFER_H
#define SPSC_AUDIO_RING_BUFFER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct KPAudioRingBuffer KPAudioRingBuffer;

/// Creates a lock-free C11 atomic SPSC stereo int16 ring buffer with `capacity_frames` stereo frames
/// (power of 2 enforced internally). Safe for real-time AVAudioSourceNode consumer thread.
KPAudioRingBuffer* kp_audio_ring_create(size_t capacity_frames);
void kp_audio_ring_destroy(KPAudioRingBuffer* rb);

/// Drops the queued audio and clears the resampler. Safe from any thread: the request is
/// applied by the consumer on its next read.
void kp_audio_ring_reset(KPAudioRingBuffer* rb);

/// Producer (emulation thread): pushes up to `frame_count` interleaved stereo int16 frames.
/// Returns the number of frames actually written.
size_t kp_audio_ring_write(KPAudioRingBuffer* rb, const int16_t* stereo_frames, size_t frame_count);

/// Returns number of stereo frames currently available for reading.
size_t kp_audio_ring_available_read(const KPAudioRingBuffer* rb);

/// Consumer (real-time audio thread): reads and linearly resamples from `source_rate` to `output_rate`
/// directly into non-interleaved float32 stereo channels (`out_left`, `out_right`).
/// Pads cleanly with silence on buffer underrun without blocking.
size_t kp_audio_ring_read_resampled_float(
    KPAudioRingBuffer* rb,
    float* out_left,
    float* out_right,
    size_t output_frames,
    double source_rate,
    double output_rate
);

#ifdef __cplusplus
}
#endif

#endif /* SPSC_AUDIO_RING_BUFFER_H */
