// Narrow macOS CoreAudio/AudioToolbox stereo PCM cue mixer for Deadeye.
// Exposes deye_audio_* C23 ABI for playing 44.1 kHz mono i16 LE cues from
// shared/cues-v2.pack with constant-power stereo panning and lock-free voices.
#import <AudioToolbox/AudioToolbox.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define DEYE_AUDIO_SAMPLE_RATE 44100.0
#define DEYE_AUDIO_MAX_CUES 512u
#define DEYE_AUDIO_MAX_VOICES 32u
#define DEYE_AUDIO_CMD_CAP 128u
#define DEYE_AUDIO_CMD_MASK (DEYE_AUDIO_CMD_CAP - 1u)
#define DEYE_AUDIO_MAX_CUE_SAMPLES (44100u * 60u) /* 60 s mono float32 max (~10.5 MB) */
#define DEYE_AUDIO_QUARTER_PI 0.7853981633974483096f

typedef struct CueBuffer {
    float *samples;
    uint32_t length;
    struct CueBuffer *next_retired;
} CueBuffer;

typedef struct {
    const float *samples;
    uint32_t length;
    float gain_l;
    float gain_r;
    uint64_t stop_epoch;
} PlayCmd;

typedef struct {
    _Atomic uint64_t seq;
    PlayCmd cmd;
} CmdSlot;

typedef struct {
    const float *samples;
    uint32_t length;
    uint32_t pos;
    float gain_l;
    float gain_r;
    uint64_t start_order;
    bool active;
} Voice;

// Control-plane lock (NEVER touched inside the real-time audio callback).
static pthread_mutex_t g_ctl_mutex = PTHREAD_MUTEX_INITIALIZER;
static AudioComponentInstance g_audio_unit = NULL;
static bool g_unit_initialized = false;
static bool g_unit_running = false;
static CueBuffer *g_retired_cues = NULL;

// Immutable-while-active cue table (published with release, read with acquire).
static _Atomic(CueBuffer *) g_cues[DEYE_AUDIO_MAX_CUES];

// Lock-free bounded MPSC command queue: producers CAS-claim, render thread reads.
static CmdSlot g_cmd_ring[DEYE_AUDIO_CMD_CAP];
static _Atomic uint64_t g_cmd_write = 0;
static uint64_t g_cmd_read = 0; // Render-thread owned.
static _Atomic uint32_t g_ring_ready = 0;

// Atomic mixer controls.
static _Atomic uint32_t g_muted = 0;
static _Atomic float g_volume = 1.0f;
static _Atomic uint64_t g_stop_epoch = 0;

// Render-thread exclusive state (never accessed from other threads while running).
static Voice g_voices[DEYE_AUDIO_MAX_VOICES];
static uint64_t g_voice_seq = 0;
static uint64_t g_rendered_stop_epoch = 0;

static void deye_audio_ensure_ring_init(void) {
    uint32_t expected = 0;
    if (atomic_compare_exchange_strong_explicit(&g_ring_ready, &expected, 1u,
                                                memory_order_acq_rel,
                                                memory_order_acquire)) {
        for (uint32_t i = 0; i < DEYE_AUDIO_CMD_CAP; ++i) {
            atomic_init(&g_cmd_ring[i].seq, i);
        }
        atomic_store_explicit(&g_ring_ready, 2u, memory_order_release);
    } else {
        while (atomic_load_explicit(&g_ring_ready, memory_order_acquire) != 2u) {
            /* Brief wait during first-time ring setup (control-plane only). */
        }
    }
}

static void deye_audio_reset_voices(void) {
    for (uint32_t i = 0; i < DEYE_AUDIO_MAX_VOICES; ++i) {
        g_voices[i].active = false;
        g_voices[i].samples = NULL;
        g_voices[i].length = 0;
        g_voices[i].pos = 0;
        g_voices[i].gain_l = 0.0f;
        g_voices[i].gain_r = 0.0f;
        g_voices[i].start_order = 0;
    }
}

static void deye_audio_drain_commands(uint64_t cur_epoch) {
    if (atomic_load_explicit(&g_ring_ready, memory_order_acquire) != 2u) {
        return;
    }
    for (;;) {
        uint64_t pos = g_cmd_read;
        CmdSlot *slot = &g_cmd_ring[pos & DEYE_AUDIO_CMD_MASK];
        uint64_t seq = atomic_load_explicit(&slot->seq, memory_order_acquire);
        if (seq != pos + 1u) {
            break;
        }
        PlayCmd cmd = slot->cmd;
        atomic_store_explicit(&slot->seq, pos + DEYE_AUDIO_CMD_CAP, memory_order_release);
        g_cmd_read = pos + 1u;

        if (cmd.stop_epoch < cur_epoch || cmd.samples == NULL || cmd.length == 0) {
            continue;
        }

        // Find a free voice, or steal the oldest active voice.
        uint32_t target = 0;
        bool found_free = false;
        uint64_t oldest_order = UINT64_MAX;
        for (uint32_t i = 0; i < DEYE_AUDIO_MAX_VOICES; ++i) {
            if (!g_voices[i].active) {
                target = i;
                found_free = true;
                break;
            }
            if (g_voices[i].start_order < oldest_order) {
                oldest_order = g_voices[i].start_order;
                target = i;
            }
        }
        (void)found_free;

        Voice *v = &g_voices[target];
        v->samples = cmd.samples;
        v->length = cmd.length;
        v->pos = 0;
        v->gain_l = cmd.gain_l;
        v->gain_r = cmd.gain_r;
        v->start_order = ++g_voice_seq;
        v->active = true;
    }
}

// Pure real-time DSP render core: zero allocations, zero ObjC, zero locks.
static void deye_audio_render_frames(float *out_l, float *out_r, uint32_t frame_count) {
    uint64_t cur_epoch = atomic_load_explicit(&g_stop_epoch, memory_order_acquire);
    if (cur_epoch != g_rendered_stop_epoch) {
        for (uint32_t i = 0; i < DEYE_AUDIO_MAX_VOICES; ++i) {
            g_voices[i].active = false;
        }
        g_rendered_stop_epoch = cur_epoch;
    }

    deye_audio_drain_commands(cur_epoch);

    const bool muted = atomic_load_explicit(&g_muted, memory_order_acquire) != 0u;
    const float master_vol = atomic_load_explicit(&g_volume, memory_order_acquire);

    if (muted || master_vol <= 0.0f) {
        memset(out_l, 0, (size_t)frame_count * sizeof(float));
        memset(out_r, 0, (size_t)frame_count * sizeof(float));
        // Advance active voices silently so unmuting stays in sync.
        for (uint32_t v_idx = 0; v_idx < DEYE_AUDIO_MAX_VOICES; ++v_idx) {
            Voice *v = &g_voices[v_idx];
            if (!v->active) {
                continue;
            }
            if (frame_count >= v->length - v->pos) {
                v->active = false;
            } else {
                v->pos += frame_count;
            }
        }
        return;
    }

    for (uint32_t i = 0; i < frame_count; ++i) {
        out_l[i] = 0.0f;
        out_r[i] = 0.0f;
    }

    for (uint32_t v_idx = 0; v_idx < DEYE_AUDIO_MAX_VOICES; ++v_idx) {
        Voice *v = &g_voices[v_idx];
        if (!v->active) {
            continue;
        }
        uint32_t rem = v->length - v->pos;
        uint32_t n = rem < frame_count ? rem : frame_count;
        const float *src = v->samples + v->pos;
        const float gl = v->gain_l;
        const float gr = v->gain_r;
        for (uint32_t i = 0; i < n; ++i) {
            float s = src[i];
            out_l[i] += s * gl;
            out_r[i] += s * gr;
        }
        v->pos += n;
        if (v->pos >= v->length) {
            v->active = false;
        }
    }

    // Apply master volume and soft-clip with tanhf so overlapping gunfights never distort.
    for (uint32_t i = 0; i < frame_count; ++i) {
        out_l[i] = tanhf(out_l[i] * master_vol);
        out_r[i] = tanhf(out_r[i] * master_vol);
    }
}

static OSStatus deye_audio_render_cb(void *in_ref_con,
                                     AudioUnitRenderActionFlags *io_action_flags,
                                     const AudioTimeStamp *in_time_stamp,
                                     UInt32 in_bus_number,
                                     UInt32 in_number_frames,
                                     AudioBufferList *io_data) {
    (void)in_ref_con;
    (void)io_action_flags;
    (void)in_time_stamp;
    (void)in_bus_number;

    if (io_data == NULL || in_number_frames == 0) {
        return noErr;
    }
    if (io_data->mNumberBuffers < 2) {
        for (UInt32 b = 0; b < io_data->mNumberBuffers; ++b) {
            if (io_data->mBuffers[b].mData != NULL && io_data->mBuffers[b].mDataByteSize > 0) {
                memset(io_data->mBuffers[b].mData, 0, io_data->mBuffers[b].mDataByteSize);
            }
        }
        return noErr;
    }

    float *out_l = (float *)io_data->mBuffers[0].mData;
    float *out_r = (float *)io_data->mBuffers[1].mData;
    UInt32 max_bytes = (UInt32)(in_number_frames * sizeof(float));
    if (out_l == NULL || out_r == NULL ||
        io_data->mBuffers[0].mDataByteSize < max_bytes ||
        io_data->mBuffers[1].mDataByteSize < max_bytes) {
        return noErr;
    }

    deye_audio_render_frames(out_l, out_r, in_number_frames);
    return noErr;
}

static void deye_audio_teardown_unit_locked(void) {
    if (g_audio_unit != NULL) {
        if (g_unit_running) {
            AudioOutputUnitStop(g_audio_unit);
            g_unit_running = false;
        }
        if (g_unit_initialized) {
            AudioUnitUninitialize(g_audio_unit);
            g_unit_initialized = false;
        }
        AudioComponentInstanceDispose(g_audio_unit);
        g_audio_unit = NULL;
    }
}

uint64_t deye_audio_init(void) {
    deye_audio_ensure_ring_init();

    pthread_mutex_lock(&g_ctl_mutex);
    if (g_audio_unit != NULL && g_unit_running) {
        pthread_mutex_unlock(&g_ctl_mutex);
        return 1u;
    }

    deye_audio_teardown_unit_locked();

    AudioComponentDescription desc;
    memset(&desc, 0, sizeof(desc));
    desc.componentType = kAudioUnitType_Output;
    desc.componentSubType = kAudioUnitSubType_DefaultOutput;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;

    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (comp == NULL) {
        pthread_mutex_unlock(&g_ctl_mutex);
        return 0u;
    }

    OSStatus err = AudioComponentInstanceNew(comp, &g_audio_unit);
    if (err != noErr || g_audio_unit == NULL) {
        g_audio_unit = NULL;
        pthread_mutex_unlock(&g_ctl_mutex);
        return 0u;
    }

    AudioStreamBasicDescription asbd;
    memset(&asbd, 0, sizeof(asbd));
    asbd.mSampleRate = DEYE_AUDIO_SAMPLE_RATE;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsFloat |
                        kAudioFormatFlagIsPacked |
                        kAudioFormatFlagIsNonInterleaved;
    asbd.mBytesPerPacket = sizeof(float);
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = sizeof(float);
    asbd.mChannelsPerFrame = 2;
    asbd.mBitsPerChannel = 32;

    err = AudioUnitSetProperty(g_audio_unit,
                               kAudioUnitProperty_StreamFormat,
                               kAudioUnitScope_Input,
                               0,
                               &asbd,
                               (UInt32)sizeof(asbd));
    if (err != noErr) {
        deye_audio_teardown_unit_locked();
        pthread_mutex_unlock(&g_ctl_mutex);
        return 0u;
    }

    AURenderCallbackStruct cb;
    cb.inputProc = deye_audio_render_cb;
    cb.inputProcRefCon = NULL;
    err = AudioUnitSetProperty(g_audio_unit,
                               kAudioUnitProperty_SetRenderCallback,
                               kAudioUnitScope_Input,
                               0,
                               &cb,
                               (UInt32)sizeof(cb));
    if (err != noErr) {
        deye_audio_teardown_unit_locked();
        pthread_mutex_unlock(&g_ctl_mutex);
        return 0u;
    }

    err = AudioUnitInitialize(g_audio_unit);
    if (err != noErr) {
        deye_audio_teardown_unit_locked();
        pthread_mutex_unlock(&g_ctl_mutex);
        return 0u;
    }
    g_unit_initialized = true;

    deye_audio_reset_voices();
    g_rendered_stop_epoch = atomic_load_explicit(&g_stop_epoch, memory_order_acquire);

    err = AudioOutputUnitStart(g_audio_unit);
    if (err != noErr) {
        deye_audio_teardown_unit_locked();
        pthread_mutex_unlock(&g_ctl_mutex);
        return 0u;
    }
    g_unit_running = true;

    pthread_mutex_unlock(&g_ctl_mutex);
    return 1u;
}

uint64_t deye_audio_load_cue(uint32_t cue_id, const uint8_t *pcm16_le, size_t byte_len) {
    if (cue_id >= DEYE_AUDIO_MAX_CUES || pcm16_le == NULL || byte_len < 2 || (byte_len & 1u) != 0) {
        return 0u;
    }
    size_t sample_count = byte_len / 2u;
    if (sample_count > DEYE_AUDIO_MAX_CUE_SAMPLES) {
        return 0u;
    }

    CueBuffer *buf = (CueBuffer *)malloc(sizeof(CueBuffer));
    if (buf == NULL) {
        return 0u;
    }
    float *samples = (float *)malloc(sample_count * sizeof(float));
    if (samples == NULL) {
        free(buf);
        return 0u;
    }

    const float scale = 1.0f / 32768.0f;
    for (size_t i = 0; i < sample_count; ++i) {
        uint16_t u = (uint16_t)pcm16_le[i * 2u] | ((uint16_t)pcm16_le[i * 2u + 1u] << 8u);
        int16_t s = (int16_t)u;
        samples[i] = (float)s * scale;
    }

    buf->samples = samples;
    buf->length = (uint32_t)sample_count;
    buf->next_retired = NULL;

    pthread_mutex_lock(&g_ctl_mutex);
    CueBuffer *prev = atomic_exchange_explicit(&g_cues[cue_id], buf, memory_order_acq_rel);
    if (prev != NULL) {
        // Defer freeing replaced buffers until deye_audio_release() stops the unit,
        // guaranteeing active render-thread pointers remain immutable and valid.
        prev->next_retired = g_retired_cues;
        g_retired_cues = prev;
    }
    pthread_mutex_unlock(&g_ctl_mutex);
    return 1u;
}

void deye_audio_play(uint32_t cue_id, float gain, float pan) {
    if (cue_id >= DEYE_AUDIO_MAX_CUES) {
        return;
    }
    if (atomic_load_explicit(&g_ring_ready, memory_order_acquire) != 2u) {
        return;
    }
    CueBuffer *buf = atomic_load_explicit(&g_cues[cue_id], memory_order_acquire);
    if (buf == NULL || buf->samples == NULL || buf->length == 0) {
        return;
    }

    // Sanitize and clamp parameters.
    if (!(gain >= 0.0f)) {
        gain = 0.0f;
    } else if (gain > 2.0f) {
        gain = 2.0f;
    }
    if (gain <= 0.0f) {
        return;
    }

    if (isnan(pan)) {
        pan = 0.0f;
    } else if (pan < -1.0f) {
        pan = -1.0f;
    } else if (pan > 1.0f) {
        pan = 1.0f;
    }

    // Constant-power stereo panning: pan in [-1, +1] -> angle in [0, pi/2].
    float angle = (pan + 1.0f) * DEYE_AUDIO_QUARTER_PI;
    float gain_l = gain * cosf(angle);
    float gain_r = gain * sinf(angle);
    uint64_t epoch = atomic_load_explicit(&g_stop_epoch, memory_order_acquire);

    // Non-blocking lock-free enqueue (CAS-claim slot; drop gracefully if full).
    uint64_t pos = atomic_load_explicit(&g_cmd_write, memory_order_relaxed);
    for (;;) {
        CmdSlot *slot = &g_cmd_ring[pos & DEYE_AUDIO_CMD_MASK];
        uint64_t seq = atomic_load_explicit(&slot->seq, memory_order_acquire);
        int64_t diff = (int64_t)seq - (int64_t)pos;
        if (diff == 0) {
            if (atomic_compare_exchange_weak_explicit(&g_cmd_write, &pos, pos + 1u,
                                                      memory_order_relaxed,
                                                      memory_order_relaxed)) {
                slot->cmd.samples = buf->samples;
                slot->cmd.length = buf->length;
                slot->cmd.gain_l = gain_l;
                slot->cmd.gain_r = gain_r;
                slot->cmd.stop_epoch = epoch;
                atomic_store_explicit(&slot->seq, pos + 1u, memory_order_release);
                return;
            }
        } else if (diff < 0) {
            // Queue is full; drop without stalling caller.
            return;
        } else {
            pos = atomic_load_explicit(&g_cmd_write, memory_order_relaxed);
        }
    }
}

void deye_audio_stop_all(void) {
    atomic_fetch_add_explicit(&g_stop_epoch, 1u, memory_order_acq_rel);
}

void deye_audio_set_muted(uint32_t muted) {
    atomic_store_explicit(&g_muted, muted ? 1u : 0u, memory_order_release);
}

void deye_audio_set_volume(float volume) {
    if (!(volume >= 0.0f)) {
        volume = 0.0f;
    } else if (volume > 1.0f) {
        volume = 1.0f;
    }
    atomic_store_explicit(&g_volume, volume, memory_order_release);
}

void deye_audio_release(void) {
    pthread_mutex_lock(&g_ctl_mutex);

    // Stop and dispose AudioUnit first so the render callback can no longer execute.
    deye_audio_teardown_unit_locked();
    deye_audio_reset_voices();

    // Free active cue buffers.
    for (uint32_t i = 0; i < DEYE_AUDIO_MAX_CUES; ++i) {
        CueBuffer *buf = atomic_exchange_explicit(&g_cues[i], NULL, memory_order_acq_rel);
        if (buf != NULL) {
            free(buf->samples);
            free(buf);
        }
    }

    // Free retired cue buffers.
    CueBuffer *r = g_retired_cues;
    g_retired_cues = NULL;
    while (r != NULL) {
        CueBuffer *next = r->next_retired;
        free(r->samples);
        free(r);
        r = next;
    }

    // Reset command queue cursors for safe potential re-initialization.
    if (atomic_load_explicit(&g_ring_ready, memory_order_acquire) == 2u) {
        for (uint32_t i = 0; i < DEYE_AUDIO_CMD_CAP; ++i) {
            atomic_store_explicit(&g_cmd_ring[i].seq, i, memory_order_relaxed);
        }
        atomic_store_explicit(&g_cmd_write, 0u, memory_order_release);
        g_cmd_read = 0u;
    }
    g_voice_seq = 0u;
    atomic_store_explicit(&g_muted, 0u, memory_order_release);
    atomic_store_explicit(&g_volume, 1.0f, memory_order_release);

    pthread_mutex_unlock(&g_ctl_mutex);
}
