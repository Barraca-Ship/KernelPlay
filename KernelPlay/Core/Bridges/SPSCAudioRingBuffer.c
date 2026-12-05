#include "SPSCAudioRingBuffer.h"

#if defined(_MSC_VER) && !defined(__clang__)
#include <windows.h>
typedef volatile LONG64 kp_atomic_size_t;
static inline void kp_atomic_init(kp_atomic_size_t* obj, size_t val) {
    *obj = (LONG64)val;
}
static inline size_t kp_atomic_load_acquire(kp_atomic_size_t* obj) {
    return (size_t)InterlockedOr64(obj, 0);
}
static inline size_t kp_atomic_load_relaxed(kp_atomic_size_t* obj) {
    return (size_t)(*obj);
}
static inline void kp_atomic_store_release(kp_atomic_size_t* obj, size_t val) {
    InterlockedExchange64(obj, (LONG64)val);
}
static inline void kp_atomic_increment(kp_atomic_size_t* obj) {
    InterlockedIncrement64(obj);
}
#else
#include <stdatomic.h>
typedef _Atomic size_t kp_atomic_size_t;
static inline void kp_atomic_init(kp_atomic_size_t* obj, size_t val) {
    atomic_init(obj, val);
}
static inline size_t kp_atomic_load_acquire(kp_atomic_size_t* obj) {
    return atomic_load_explicit(obj, memory_order_acquire);
}
static inline size_t kp_atomic_load_relaxed(kp_atomic_size_t* obj) {
    return atomic_load_explicit(obj, memory_order_relaxed);
}
static inline void kp_atomic_store_release(kp_atomic_size_t* obj, size_t val) {
    atomic_store_explicit(obj, val, memory_order_release);
}
static inline void kp_atomic_increment(kp_atomic_size_t* obj) {
    atomic_fetch_add_explicit(obj, 1, memory_order_acq_rel);
}
#endif

#include <stdlib.h>
#include <string.h>

struct KPAudioRingBuffer {
    size_t capacity;       // Always power of 2 (in stereo frames)
    size_t mask;
    int16_t* storage;      // capacity * 2 int16 samples (L, R)

    kp_atomic_size_t write_idx;
    kp_atomic_size_t read_idx;

    // Reset requests come from control threads (pause/stop) while the render thread may be
    // reading. They only publish where to skip to; the consumer applies them itself, so the
    // consumer stays the only writer of read_idx and of the resampler state below.
    kp_atomic_size_t discard_until;     // past value of write_idx; frames before it are dropped
    kp_atomic_size_t reset_generation;  // bumped on every reset request
    size_t applied_generation;          // consumer-owned

    // Resampler state owned strictly by the single consumer (audio render thread)
    double phase;
    float prev_left;
    float prev_right;
    float curr_left;
    float curr_right;
    bool has_curr_sample;
};

static size_t next_power_of_two(size_t n) {
    if (n < 64) return 64;
    size_t p = 1;
    while (p < n) {
        p <<= 1;
    }
    return p;
}

KPAudioRingBuffer* kp_audio_ring_create(size_t capacity_frames) {
    KPAudioRingBuffer* rb = (KPAudioRingBuffer*)calloc(1, sizeof(KPAudioRingBuffer));
    if (!rb) return NULL;

    rb->capacity = next_power_of_two(capacity_frames);
    rb->mask = rb->capacity - 1;
    rb->storage = (int16_t*)calloc(rb->capacity * 2, sizeof(int16_t));
    if (!rb->storage) {
        free(rb);
        return NULL;
    }

    kp_atomic_init(&rb->write_idx, 0);
    kp_atomic_init(&rb->read_idx, 0);
    kp_atomic_init(&rb->discard_until, 0);
    kp_atomic_init(&rb->reset_generation, 0);
    rb->applied_generation = 0;
    return rb;
}

void kp_audio_ring_destroy(KPAudioRingBuffer* rb) {
    if (!rb) return;
    free(rb->storage);
    free(rb);
}

/// Effective read position: the pending discard point when a reset is still ahead of `r`.
/// The producer may refill the discarded slots before the consumer applies the reset; the
/// consumer then reads at most one callback of discarded audio, never out-of-bounds memory.
static inline size_t effective_read_index(KPAudioRingBuffer* rb, size_t w, size_t r) {
    const size_t d = kp_atomic_load_acquire(&rb->discard_until);
    return (w - d) < (w - r) ? d : r;
}

void kp_audio_ring_reset(KPAudioRingBuffer* rb) {
    if (!rb) return;
    kp_atomic_store_release(&rb->discard_until, kp_atomic_load_acquire(&rb->write_idx));
    // Atomic increment: resets can come from several threads at once (pause, stop, restart).
    kp_atomic_increment(&rb->reset_generation);
}

/// Consumer side: applies a pending reset (drops the frames written before it and clears the
/// resampler).
static void apply_pending_reset(KPAudioRingBuffer* rb) {
    const size_t generation = kp_atomic_load_acquire(&rb->reset_generation);
    if (generation == rb->applied_generation) return;
    rb->applied_generation = generation;
    const size_t w = kp_atomic_load_acquire(&rb->write_idx);
    const size_t r = kp_atomic_load_relaxed(&rb->read_idx);
    kp_atomic_store_release(&rb->read_idx, effective_read_index(rb, w, r));
    rb->phase = 0.0;
    rb->prev_left = 0.0f;
    rb->prev_right = 0.0f;
    rb->curr_left = 0.0f;
    rb->curr_right = 0.0f;
    rb->has_curr_sample = false;
}

size_t kp_audio_ring_available_read(const KPAudioRingBuffer* rb) {
    if (!rb) return 0;
    KPAudioRingBuffer* mutable_rb = (KPAudioRingBuffer*)rb;
    const size_t w = kp_atomic_load_acquire(&mutable_rb->write_idx);
    const size_t r = kp_atomic_load_acquire(&mutable_rb->read_idx);
    return w - effective_read_index(mutable_rb, w, r);
}

size_t kp_audio_ring_write(KPAudioRingBuffer* rb, const int16_t* stereo_frames, size_t frame_count) {
    if (!rb || !stereo_frames || frame_count == 0) return 0;

    const size_t w = kp_atomic_load_relaxed(&rb->write_idx);
    const size_t r = effective_read_index(rb, w, kp_atomic_load_acquire(&rb->read_idx));
    size_t used = w - r;
    if (used > rb->capacity) used = rb->capacity;
    const size_t free_frames = rb->capacity - used;
    const size_t to_write = frame_count < free_frames ? frame_count : free_frames;
    if (to_write == 0) return 0;

    const size_t start_slot = w & rb->mask;
    const size_t first_chunk = rb->capacity - start_slot;
    if (to_write <= first_chunk) {
        memcpy(rb->storage + (start_slot * 2), stereo_frames, to_write * 2 * sizeof(int16_t));
    } else {
        memcpy(rb->storage + (start_slot * 2), stereo_frames, first_chunk * 2 * sizeof(int16_t));
        const size_t second_chunk = to_write - first_chunk;
        memcpy(rb->storage, stereo_frames + (first_chunk * 2), second_chunk * 2 * sizeof(int16_t));
    }

    kp_atomic_store_release(&rb->write_idx, w + to_write);
    return to_write;
}

static inline bool pop_one_float_frame(KPAudioRingBuffer* rb, float* out_l, float* out_r) {
    const size_t w = kp_atomic_load_acquire(&rb->write_idx);
    const size_t r = kp_atomic_load_relaxed(&rb->read_idx);
    if (w == r) {
        return false;
    }

    const size_t slot = r & rb->mask;
    const int16_t s_l = rb->storage[slot * 2];
    const int16_t s_r = rb->storage[slot * 2 + 1];
    kp_atomic_store_release(&rb->read_idx, r + 1);

    *out_l = (float)s_l / 32768.0f;
    *out_r = (float)s_r / 32768.0f;
    return true;
}

size_t kp_audio_ring_read_resampled_float(
    KPAudioRingBuffer* rb,
    float* out_left,
    float* out_right,
    size_t output_frames,
    double source_rate,
    double output_rate
) {
    if (!out_left || !out_right || output_frames == 0) return 0;
    if (!rb || source_rate <= 0.0 || output_rate <= 0.0) {
        memset(out_left, 0, output_frames * sizeof(float));
        memset(out_right, 0, output_frames * sizeof(float));
        return 0;
    }

    apply_pending_reset(rb);

    if (!rb->has_curr_sample) {
        if (!pop_one_float_frame(rb, &rb->curr_left, &rb->curr_right)) {
            memset(out_left, 0, output_frames * sizeof(float));
            memset(out_right, 0, output_frames * sizeof(float));
            return 0;
        }
        rb->prev_left = rb->curr_left;
        rb->prev_right = rb->curr_right;
        rb->has_curr_sample = true;
    }

    const double step = source_rate / output_rate;
    size_t frames_produced = 0;

    for (size_t i = 0; i < output_frames; ++i) {
        while (rb->phase >= 1.0) {
            float next_l = 0.0f;
            float next_r = 0.0f;
            if (!pop_one_float_frame(rb, &next_l, &next_r)) {
                // Smooth fade-out on underrun for remaining buffer frames
                for (size_t j = i; j < output_frames; ++j) {
                    out_left[j] = 0.0f;
                    out_right[j] = 0.0f;
                }
                rb->curr_left *= 0.5f;
                rb->curr_right *= 0.5f;
                return frames_produced;
            }
            rb->prev_left = rb->curr_left;
            rb->prev_right = rb->curr_right;
            rb->curr_left = next_l;
            rb->curr_right = next_r;
            rb->phase -= 1.0;
        }

        const float frac = (float)rb->phase;
        out_left[i] = rb->prev_left + (rb->curr_left - rb->prev_left) * frac;
        out_right[i] = rb->prev_right + (rb->curr_right - rb->prev_right) * frac;
        rb->phase += step;
        frames_produced++;
    }

    return frames_produced;
}
