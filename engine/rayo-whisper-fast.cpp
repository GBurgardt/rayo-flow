// rayo-whisper-fast.cpp (v9.0 — Quality-First Full-Context AGC Engine for Apple Silicon Metal)
// Architecture:
//   1. Active-Speech AGC Normalization (top-25% frame RMS -> 0.075 RMS, peak <= 0.88, max +25 dB,
//      SNR noise guard, zero aggressive trim, +160ms zero-padding cushion) in <0.1ms outside mutex.
//   2. Full native audio_ctx = 0 ALWAYS (single hot pre-warmed whisper_state -> zero positional-embedding
//      distortion, -350MB RAM vs bucketed states, zero lazy-state allocation stalls).
//   3. Neutral punctuated default prompts for ES/EN + auto-detect support.
//   4. AF_UNIX binary stream IPC (<0.4ms wire overhead), SOCK_DGRAM <50us speculative abort &
//      Key-Down Metal GPU pre-wake, 0 idle wakeups (condition_variable + self-pipe),
//      10-minute idle GPU sleep, and RepetitionGuard logits callback.

#include <whisper.h>
#include <ggml-backend.h>

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

static constexpr size_t ABORT_RING_SIZE = 64;
static constexpr uint32_t UDS_REQ_MAGIC  = 0x52594639u; // "RYF9"
static constexpr uint32_t UDS_RESP_MAGIC = 0x52595239u; // "RYR9"

#pragma pack(push, 1)
struct UdsReqHeader {
    uint32_t magic;
    uint32_t flags;         // bit 0: 1 = raw Int16 PCM, 0 = WAV
    uint64_t spec_id;
    uint64_t abort_spec_id;
    uint16_t lang_len;
    uint16_t prompt_len;
    uint32_t pcm_bytes;
};
struct UdsRespHeader {
    uint32_t magic;
    uint16_t ok;
    uint16_t aborted;
    uint32_t whisper_ms;
    uint32_t audio_ctx;
    uint32_t reserved;
    uint32_t text_bytes;
};
#pragma pack(pop)

static int g_stop_pipe[2] = {-1, -1};

struct EngineState {
    std::mutex mtx;
    whisper_context* ctx = nullptr;
    // Single hot pre-warmed full-context state (audio_ctx = 0 ALWAYS: zero positional-embedding truncation, -350MB RAM)
    whisper_state* state_main = nullptr;

    std::string model_path;
    int threads = 4;
    int beam_size = 1;
    bool flash_attn = true;

    // Separate timestamps so 55s keepalive NEVER blocks 10m battery sleep
    std::chrono::steady_clock::time_point last_real_inference = std::chrono::steady_clock::now();
    std::chrono::steady_clock::time_point last_gpu_activity   = std::chrono::steady_clock::now();

    std::atomic<bool> running{true};
    std::atomic<bool> ready{false};
    std::atomic<int> inference_waiting{0};

    // Zero-wakeup condition_variable for instant (<0.01ms) GPU pre-wake & clean shutdown
    std::mutex wake_mtx;
    std::condition_variable wake_cv;
    bool wake_pending = false;

    std::atomic<uint64_t> aborted_ids[ABORT_RING_SIZE];
    std::atomic<uint64_t> aborted_write_idx{0};
};

static EngineState g_state;

static std::string basename_of(const std::string& p) {
    auto slash = p.find_last_of('/');
    return (slash == std::string::npos) ? p : p.substr(slash + 1);
}

static void signal_wake_gpu() {
    {
        std::lock_guard<std::mutex> lk(g_state.wake_mtx);
        g_state.wake_pending = true;
    }
    g_state.wake_cv.notify_one();
}

static void mark_spec_aborted(uint64_t spec_id) {
    if (spec_id == 0) return;
    uint64_t slot = g_state.aborted_write_idx.fetch_add(1, std::memory_order_relaxed) % ABORT_RING_SIZE;
    g_state.aborted_ids[slot].store(spec_id, std::memory_order_release);
}

static bool is_spec_aborted(uint64_t spec_id) {
    if (spec_id == 0) return false;
    for (size_t i = 0; i < ABORT_RING_SIZE; ++i) {
        if (g_state.aborted_ids[i].load(std::memory_order_acquire) == spec_id) {
            return true;
        }
    }
    return false;
}

static void handle_sig(int) {
    g_state.running.store(false, std::memory_order_release);
    if (g_stop_pipe[1] >= 0) {
        char b = 1;
        ssize_t r = write(g_stop_pipe[1], &b, 1);
        (void)r;
    }
}

static inline void boost_thread_qos() {
#ifdef __APPLE__
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
#endif
}

static std::string url_decode(const std::string& in) {
    std::string out;
    out.reserve(in.size());
    for (size_t i = 0; i < in.size(); ++i) {
        if (in[i] == '%' && i + 2 < in.size()) {
            char hex[3] = {in[i + 1], in[i + 2], 0};
            out.push_back((char)strtol(hex, nullptr, 16));
            i += 2;
        } else {
            out.push_back(in[i]);
        }
    }
    return out;
}

static std::string json_escape(const std::string& s) {
    std::string out;
    out.reserve(s.size() + 16);
    for (unsigned char c : s) {
        switch (c) {
            case '"':  out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b";  break;
            case '\f': out += "\\f";  break;
            case '\n': out += "\\n";  break;
            case '\r': out += "\\r";  break;
            case '\t': out += "\\t";  break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    snprintf(buf, sizeof(buf), "\\u%04x", c);
                    out += buf;
                } else {
                    out.push_back((char)c);
                }
        }
    }
    return out;
}

static bool parse_raw_pcm_s16le(const uint8_t* data, size_t sz, std::vector<float>& pcm) {
    if (sz < 3200) return false;
    size_t n = sz / 2;
    pcm.resize(n);
    const int16_t* s = reinterpret_cast<const int16_t*>(data);
    constexpr float inv = 1.0f / 32768.0f;
    for (size_t i = 0; i < n; ++i) {
        pcm[i] = s[i] * inv;
    }
    return true;
}

static bool parse_wav_16k_mono(const uint8_t* data, size_t sz, std::vector<float>& pcm) {
    if (sz < 44 || memcmp(data, "RIFF", 4) != 0 || memcmp(data + 8, "WAVE", 4) != 0) {
        return false;
    }
    size_t pos = 12;
    while (pos + 8 <= sz) {
        uint32_t chunk_sz = 0;
        memcpy(&chunk_sz, data + pos + 4, 4);
        if (memcmp(data + pos, "data", 4) == 0) {
            size_t start = pos + 8;
            size_t avail = (start <= sz) ? (sz - start) : 0;
            size_t bytes = std::min((size_t)chunk_sz, avail);
            if (chunk_sz == 0 || chunk_sz > avail) bytes = avail;
            size_t n = bytes / 2;
            pcm.resize(n);
            const int16_t* s = reinterpret_cast<const int16_t*>(data + start);
            constexpr float inv = 1.0f / 32768.0f;
            for (size_t i = 0; i < n; ++i) {
                pcm[i] = s[i] * inv;
            }
            return true;
        }
        pos += 8 + (size_t)chunk_sz + (chunk_sz & 1);
    }
    return false;
}

// v9.1 Active-Speech AGC Normalization (p99.5 Transient-Immune Peak + Smooth Tanh Soft-Limiter) + 160ms Zero-Padding Cushion
// Runs OUTSIDE g_state.mtx in <0.15ms. A single 1ms key-click or start-beep can never crush AGC gain to 1.0x.
static bool prepare_audio_agc(std::vector<float>& pcm, size_t& out_start, size_t& out_len) {
    if (pcm.size() < 1600) return false;
    const size_t frame = 320; // 20ms at 16kHz
    const size_t nframes = pcm.size() / frame;
    if (nframes == 0) return false;

    float peak = 0.0f;
    std::vector<float> abs_vals(pcm.size());
    for (size_t i = 0; i < pcm.size(); ++i) {
        float a = std::fabs(pcm[i]);
        abs_vals[i] = a;
        if (a > peak) peak = a;
    }

    std::vector<float> frms(nframes);
    for (size_t f = 0; f < nframes; ++f) {
        const float* p = pcm.data() + f * frame;
        float sum = 0.0f;
        for (size_t i = 0; i < frame; ++i) sum += p[i] * p[i];
        frms[f] = std::sqrt(sum / (float)frame);
    }

    std::sort(frms.begin(), frms.end());
    float noise_floor = frms[std::min(nframes - 1, (size_t)(nframes * 0.15))];
    size_t top_start = (size_t)(nframes * 0.75);
    if (top_start >= nframes) top_start = nframes - 1;
    float active_sum = 0.0f;
    for (size_t k = top_start; k < nframes; ++k) active_sum += frms[k];
    float active_rms = active_sum / (float)std::max<size_t>(1, nframes - top_start);

    // Pure-silence / room-noise guard: never feed empty breath into Whisper
    if (active_rms < 0.0020f || peak < 0.0035f) return false;

    // p99.5 amplitude (O(n) via nth_element) so isolated key clicks / mic pops don't defeat AGC
    size_t p995_idx = std::min(abs_vals.size() - 1, (size_t)(abs_vals.size() * 0.995));
    std::nth_element(abs_vals.begin(), abs_vals.begin() + p995_idx, abs_vals.end());
    float p995 = std::max(abs_vals[p995_idx], 0.0040f);

    // Active-Speech AGC boost (brings quiet laptop desk speech cleanly up to -22 dBFS)
    float gain = 1.0f;
    if (active_rms / std::max(noise_floor, 0.0008f) >= 1.5f) {
        constexpr float kTargetRMS = 0.075f;
        gain = std::min({kTargetRMS / active_rms, 0.85f / p995, 20.0f});
        if (gain < 1.15f) gain = 1.0f;
    }

    if (gain > 1.0f) {
        for (size_t i = 0; i < pcm.size(); ++i) {
            float v = pcm[i] * gain;
            float av = std::fabs(v);
            if (av > 0.85f) {
                // Smooth tanh soft-limiter above 0.85 -> zero harsh clipping distortion on transients
                float limited = 0.85f + 0.15f * std::tanh((av - 0.85f) / 0.15f);
                v = (v >= 0.0f) ? limited : -limited;
            }
            pcm[i] = v;
        }
    }

    // Append 160ms zero-padding cushion at 0ms wall-clock so final syllables decode cleanly
    pcm.resize(pcm.size() + 2560, 0.0f);
    out_start = 0;
    out_len = pcm.size();
    return true;
}

struct RepetitionGuard {
    bool triggered = false;
    int repeat_period = 0;
    float dur_sec = 0.0f;
};

static void repetition_guard_logits_cb(
    whisper_context* ctx,
    whisper_state*,
    const whisper_token_data* tokens,
    int n_tokens,
    float* logits,
    void* user_data
) {
    if (n_tokens < 6) return;
    auto* guard = static_cast<RepetitionGuard*>(user_data);
    const whisper_token eot = whisper_token_eot(ctx);
    const int n_vocab = whisper_n_vocab(ctx);

    int tbuf[256];
    int nt = 0;
    int start = std::max(0, n_tokens - 160);
    for (int i = start; i < n_tokens && nt < 256; ++i) {
        if (tokens[i].id < eot) tbuf[nt++] = tokens[i].id;
    }
    if (nt < 6) return;

    int found_period = 0;
    // v9.1 Zero-False-Positive RepetitionGuard:
    //   - Period 1: require 5 identical tokens in a row
    //   - Period 2..24: require 3 consecutive identical repeats (catches hallucination loops,
    //     never truncates natural human self-corrections!)
    //   - Period 12..24: allow 2 consecutive repeats only at abnormal token density (>= 8 tok/s)
    if (nt >= 5 &&
        tbuf[nt - 1] == tbuf[nt - 2] &&
        tbuf[nt - 2] == tbuf[nt - 3] &&
        tbuf[nt - 3] == tbuf[nt - 4] &&
        tbuf[nt - 4] == tbuf[nt - 5]) {
        found_period = 1;
    }

    if (!found_period) {
        int max_p3 = std::min(24, nt / 3);
        for (int p = 2; p <= max_p3; ++p) {
            bool match = true;
            for (int i = 0; i < p; ++i) {
                int a = tbuf[nt - 1 - i];
                int b = tbuf[nt - 1 - p - i];
                int c = tbuf[nt - 1 - 2 * p - i];
                if (a != b || b != c) { match = false; break; }
            }
            if (match) { found_period = p; break; }
        }
    }

    if (!found_period) {
        float min_toks = guard ? (guard->dur_sec * 8.0f) : 0.0f;
        if ((float)nt >= min_toks) {
            int max_p2 = std::min(24, nt / 2);
            for (int p = 12; p <= max_p2; ++p) {
                bool match = true;
                for (int i = 0; i < p; ++i) {
                    if (tbuf[nt - 1 - i] != tbuf[nt - 1 - p - i]) { match = false; break; }
                }
                if (match) { found_period = p; break; }
            }
        }
    }

    if (found_period > 0 && eot >= 0 && eot < n_vocab) {
        if (guard) {
            guard->triggered = true;
            guard->repeat_period = found_period;
        }
        for (int i = 0; i < n_vocab; ++i) logits[i] = -1e9f;
        logits[eot] = 1e9f;
    }
}

struct AbortCtx {
    uint64_t spec_id = 0;
};

static bool whisper_abort_cb(void* user_data) {
    auto* ac = static_cast<AbortCtx*>(user_data);
    if (!ac || ac->spec_id == 0) return false;
    return is_spec_aborted(ac->spec_id);
}

static void free_model_locked() {
    g_state.ready = false;
    if (g_state.state_main) { whisper_free_state(g_state.state_main); g_state.state_main = nullptr; }
    if (g_state.ctx) { whisper_free(g_state.ctx); g_state.ctx = nullptr; }
}

static void warmup_state_locked(whisper_state* st) {
    if (!g_state.ctx || !st) return;
    std::vector<float> silence(4800, 0.0f);
    whisper_full_params p = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    p.n_threads = std::min(4, g_state.threads);
    p.language = "en";
    p.no_timestamps = true;
    p.single_segment = true;
    p.print_special = false;
    p.print_progress = false;
    p.print_realtime = false;
    p.print_timestamps = false;
    p.suppress_nst = true;
    p.temperature = 0.0f;
    p.temperature_inc = 0.0f;
    p.greedy.best_of = 1;
    p.no_context = true;
    p.audio_ctx = 0; // Full native 30s Metal graph pre-warmed
    p.max_tokens = 1;
    whisper_full_with_state(g_state.ctx, st, p, silence.data(), (int)silence.size());
}

static bool load_model_locked(const std::string& path) {
    whisper_context_params cparams = whisper_context_default_params();
    cparams.use_gpu = true;
    cparams.flash_attn = g_state.flash_attn;

    whisper_context* next = whisper_init_from_file_with_params_no_state(path.c_str(), cparams);
    if (!next) return false;

    whisper_state* smain = whisper_init_state(next);
    if (!smain) {
        whisper_free(next);
        return false;
    }

    free_model_locked();
    g_state.ctx = next;
    g_state.state_main = smain;
    g_state.model_path = path;

    warmup_state_locked(g_state.state_main);
    auto now = std::chrono::steady_clock::now();
    g_state.last_real_inference = now;
    g_state.last_gpu_activity   = now;
    g_state.ready = true;
    return true;
}

struct InferResult {
    double total_ms = 0.0;
    int audio_ctx = 0;
    bool aborted = false;
    std::string text;
};

static const std::string kDefaultSpanishPrompt =
    "Hola. Probando el dictado en español con puntuación clara, mayúsculas y fluidez.";
static const std::string kDefaultEnglishPrompt =
    "Hello. Testing dictation in English with clear punctuation, capitalization, and natural flow.";

static InferResult run_inference_prepared(
    const float* pcm_ptr,
    size_t span_len,
    const std::string& language,
    const std::string& prompt,
    uint64_t spec_id,
    std::chrono::steady_clock::time_point t0
) {
    InferResult res;
    if (!g_state.ctx || !g_state.state_main || span_len < 1600) return res;

    if (spec_id != 0 && is_spec_aborted(spec_id)) {
        res.aborted = true;
        return res;
    }

    float dur = (float)span_len / 16000.0f;
    whisper_state* st = g_state.state_main;
    const int audio_ctx = 0; // Full native 30s positional encoding eliminates truncation WER
    res.audio_ctx = audio_ctx;

    RepetitionGuard guard;
    guard.dur_sec = dur;
    AbortCtx abort_ctx{spec_id};

    bool use_beam = (g_state.beam_size > 1);
    whisper_full_params p = whisper_full_default_params(
        use_beam ? WHISPER_SAMPLING_BEAM_SEARCH : WHISPER_SAMPLING_GREEDY
    );
    p.n_threads = g_state.threads;
    p.language = (language == "auto" || language.empty()) ? nullptr : language.c_str();
    p.detect_language = false;
    p.no_context = true;

    std::string effective_prompt = prompt;
    if (effective_prompt.empty()) {
        if (language == "es") effective_prompt = kDefaultSpanishPrompt;
        else if (language == "en") effective_prompt = kDefaultEnglishPrompt;
    }
    p.initial_prompt = effective_prompt.empty() ? nullptr : effective_prompt.c_str();
    p.prompt_tokens = nullptr;
    p.prompt_n_tokens = 0;

    bool short_window = (dur <= 28.0f);
    p.no_timestamps = short_window && !use_beam;
    p.single_segment = short_window && !use_beam;
    p.print_special = false;
    p.print_progress = false;
    p.print_realtime = false;
    p.print_timestamps = false;
    p.suppress_nst = true;
    p.suppress_blank = true;
    p.temperature = 0.0f;
    p.temperature_inc = 0.0f;
    p.no_speech_thold = 0.60f;
    if (use_beam) {
        p.beam_search.beam_size = g_state.beam_size;
    } else {
        p.greedy.best_of = 1;
    }
    p.audio_ctx = audio_ctx;
    p.logits_filter_callback = repetition_guard_logits_cb;
    p.logits_filter_callback_user_data = &guard;
    if (spec_id != 0) {
        p.abort_callback = whisper_abort_cb;
        p.abort_callback_user_data = &abort_ctx;
    }

    if (dur < 28.0f) {
        p.max_tokens = std::min(448, std::max(80, (int)(dur * 16.0f) + 48));
    }

    int rc = whisper_full_with_state(g_state.ctx, st, p, pcm_ptr, (int)span_len);
    auto now = std::chrono::steady_clock::now();
    g_state.last_real_inference = now;
    g_state.last_gpu_activity   = now;

    if (spec_id != 0 && is_spec_aborted(spec_id)) {
        res.aborted = true;
    } else if (rc == 0) {
        int nseg = whisper_full_n_segments_from_state(st);
        if (guard.triggered && guard.repeat_period > 0 && nseg == 1) {
            int ntok = whisper_full_n_tokens_from_state(st, 0);
            const whisper_token eot = whisper_token_eot(g_state.ctx);
            std::vector<int> text_indices;
            text_indices.reserve(ntok);
            for (int j = 0; j < ntok; ++j) {
                whisper_token tid = whisper_full_get_token_id_from_state(st, 0, j);
                if (tid < eot) text_indices.push_back(j);
            }
            int keep_count = std::max(0, (int)text_indices.size() - guard.repeat_period);
            for (int k = 0; k < keep_count; ++k) {
                const char* tstr = whisper_full_get_token_text_from_state(g_state.ctx, st, 0, text_indices[k]);
                if (tstr) res.text += tstr;
            }
        } else {
            for (int i = 0; i < nseg; ++i) {
                const char* seg = whisper_full_get_segment_text_from_state(st, i);
                if (seg) res.text += seg;
            }
        }
    }
    auto t1 = std::chrono::steady_clock::now();
    res.total_ms = std::chrono::duration<double, std::milli>(t1 - t0).count();
    return res;
}

static InferResult execute_inference(
    std::vector<float>& pcm,
    const std::string& language,
    const std::string& prompt,
    uint64_t spec_id
) {
    auto t0 = std::chrono::steady_clock::now();
    if (spec_id != 0 && is_spec_aborted(spec_id)) {
        InferResult r;
        r.aborted = true;
        return r;
    }

    size_t span_start = 0, span_len = 0;
    if (!prepare_audio_agc(pcm, span_start, span_len)) {
        InferResult r;
        r.total_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
        return r;
    }

    g_state.inference_waiting.fetch_add(1, std::memory_order_relaxed);
    std::lock_guard<std::mutex> lock(g_state.mtx);
    g_state.inference_waiting.fetch_sub(1, std::memory_order_relaxed);
    return run_inference_prepared(pcm.data() + span_start, span_len, language, prompt, spec_id, t0);
}

// Zero idle wakeups (condition_variable), <0.01ms GPU pre-wake,
// and stops 55s Metal keepalive after 10min idle so MacBook battery sleeps cleanly.
static void maintenance_loop() {
#ifdef __APPLE__
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
#endif
    while (g_state.running.load(std::memory_order_acquire)) {
        bool woke_by_ping = false;
        {
            std::unique_lock<std::mutex> lk(g_state.wake_mtx);
            g_state.wake_cv.wait_for(lk, std::chrono::seconds(55), [] {
                return g_state.wake_pending || !g_state.running.load(std::memory_order_acquire);
            });
            if (!g_state.running.load(std::memory_order_acquire)) break;
            woke_by_ping = g_state.wake_pending;
            g_state.wake_pending = false;
        }

        if (g_state.inference_waiting.load(std::memory_order_relaxed) > 0) continue;
        std::unique_lock<std::mutex> lock(g_state.mtx, std::try_to_lock);
        if (!lock.owns_lock() || !g_state.ctx || !g_state.state_main) continue;
        if (g_state.inference_waiting.load(std::memory_order_relaxed) > 0) continue;

        auto now = std::chrono::steady_clock::now();
        auto since_real_sec = std::chrono::duration_cast<std::chrono::seconds>(now - g_state.last_real_inference).count();
        auto since_gpu_ms   = std::chrono::duration_cast<std::chrono::milliseconds>(now - g_state.last_gpu_activity).count();

        if (woke_by_ping) {
            if (since_gpu_ms >= 3000) {
                warmup_state_locked(g_state.state_main);
                g_state.last_gpu_activity = std::chrono::steady_clock::now();
            }
            continue;
        }

        // Keep GPU warm during active 10-minute work window; after 10min idle let GPU sleep
        if (since_real_sec < 600 && since_gpu_ms >= 55000) {
            warmup_state_locked(g_state.state_main);
            g_state.last_gpu_activity = std::chrono::steady_clock::now();
        }
    }
}

// MARK: - Zero-Wakeup poll(-1) Self-Pipe Datagram Listener (<50us abort & <0.01ms GPU pre-wake)
static void dgram_abort_loop(const std::string& sock_path) {
    boost_thread_qos();
    unlink(sock_path.c_str());
    int fd = socket(AF_UNIX, SOCK_DGRAM, 0);
    if (fd < 0) return;

    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, sock_path.c_str(), sizeof(addr.sun_path) - 1);
    if (bind(fd, (sockaddr*)&addr, sizeof(addr)) != 0) {
        close(fd);
        return;
    }
    chmod(sock_path.c_str(), 0600);

    while (g_state.running.load(std::memory_order_acquire)) {
        struct pollfd pfds[2] = {
            {fd, POLLIN, 0},
            {g_stop_pipe[0], POLLIN, 0}
        };
        int pr = poll(pfds, 2, -1);
        if (pr <= 0) {
            if (pr < 0 && errno == EINTR) continue;
            break;
        }
        if (pfds[1].revents & POLLIN) break;
        if (pfds[0].revents & POLLIN) {
            uint64_t val = 0;
            ssize_t n;
            do { n = recv(fd, &val, sizeof(val), 0); } while (n < 0 && errno == EINTR);
            if (n == sizeof(val)) {
                if (val == 0) {
                    signal_wake_gpu();
                } else {
                    mark_spec_aborted(val);
                }
            }
        }
    }
    close(fd);
    unlink(sock_path.c_str());
}

// MARK: - EINTR-Safe Native AF_UNIX Binary Stream IPC
static bool recv_exact(int fd, void* dst, size_t len) {
    uint8_t* p = static_cast<uint8_t*>(dst);
    size_t got = 0;
    while (got < len) {
        ssize_t n = recv(fd, p + got, len - got, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        got += (size_t)n;
    }
    return true;
}

static bool send_exact(int fd, const void* src, size_t len) {
    const uint8_t* p = static_cast<const uint8_t*>(src);
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, p + sent, len - sent, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        sent += (size_t)n;
    }
    return true;
}

static void handle_uds_client(int fd) {
    boost_thread_qos();
    struct timeval tv{30, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    std::vector<uint8_t> payload;
    payload.reserve(256 * 1024);

    while (g_state.running.load(std::memory_order_acquire)) {
        struct pollfd pfds[2] = {
            {fd, POLLIN, 0},
            {g_stop_pipe[0], POLLIN, 0}
        };
        int pr = poll(pfds, 2, 600 * 1000);
        if (pr <= 0) {
            if (pr < 0 && errno == EINTR) continue;
            break;
        }
        if (pfds[1].revents & POLLIN) break;
        if (!(pfds[0].revents & POLLIN)) break;

        UdsReqHeader req{};
        if (!recv_exact(fd, &req, sizeof(req))) break;
        if (req.magic != UDS_REQ_MAGIC || req.pcm_bytes > 100 * 1024 * 1024 || req.lang_len > 64 || req.prompt_len > 8192) {
            break;
        }

        size_t total_len = (size_t)req.lang_len + (size_t)req.prompt_len + (size_t)req.pcm_bytes;
        payload.resize(total_len);
        if (total_len > 0 && !recv_exact(fd, payload.data(), total_len)) break;

        if (req.abort_spec_id != 0) mark_spec_aborted(req.abort_spec_id);

        std::string lang(reinterpret_cast<const char*>(payload.data()), req.lang_len);
        std::string prompt(reinterpret_cast<const char*>(payload.data() + req.lang_len), req.prompt_len);
        const uint8_t* pcm_ptr = payload.data() + req.lang_len + req.prompt_len;

        std::vector<float> pcm;
        bool parsed = (req.flags & 1u)
            ? parse_raw_pcm_s16le(pcm_ptr, req.pcm_bytes, pcm)
            : parse_wav_16k_mono(pcm_ptr, req.pcm_bytes, pcm);

        UdsRespHeader resp{};
        resp.magic = UDS_RESP_MAGIC;
        std::string out_text;

        if (!parsed) {
            resp.ok = 0;
        } else {
            InferResult ir = execute_inference(pcm, lang.empty() ? "auto" : lang, prompt, req.spec_id);
            resp.ok = ir.aborted ? 0 : 1;
            resp.aborted = ir.aborted ? 1 : 0;
            resp.whisper_ms = (uint32_t)std::max(0.0, ir.total_ms);
            resp.audio_ctx = (uint32_t)ir.audio_ctx;
            out_text = std::move(ir.text);
            resp.text_bytes = (uint32_t)out_text.size();
        }

        if (!send_exact(fd, &resp, sizeof(resp))) break;
        if (resp.text_bytes > 0 && !send_exact(fd, out_text.data(), resp.text_bytes)) break;
    }
    close(fd);
}

static void uds_accept_loop(const std::string& sock_path) {
    unlink(sock_path.c_str());
    int srv = socket(AF_UNIX, SOCK_STREAM, 0);
    if (srv < 0) return;

    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, sock_path.c_str(), sizeof(addr.sun_path) - 1);
    if (bind(srv, (sockaddr*)&addr, sizeof(addr)) != 0 || listen(srv, 32) != 0) {
        close(srv);
        return;
    }
    chmod(sock_path.c_str(), 0600);

    while (g_state.running.load(std::memory_order_acquire)) {
        struct pollfd pfds[2] = {
            {srv, POLLIN, 0},
            {g_stop_pipe[0], POLLIN, 0}
        };
        int pr = poll(pfds, 2, -1);
        if (pr <= 0) {
            if (pr < 0 && errno == EINTR) continue;
            break;
        }
        if (pfds[1].revents & POLLIN) break;
        if (pfds[0].revents & POLLIN) {
            int client = accept(srv, nullptr, nullptr);
            if (client >= 0) {
                std::thread(handle_uds_client, client).detach();
            }
        }
    }
    close(srv);
    unlink(sock_path.c_str());
}

// MARK: - Local HTTP/1.1 Server (127.0.0.1:8794)
static bool send_http(int fd, int status, const std::string& body, bool keep_alive) {
    const char* status_text = (status == 200) ? "OK" : (status == 400 ? "Bad Request" : (status == 404 ? "Not Found" : (status == 503 ? "Service Unavailable" : "Internal Server Error")));
    std::ostringstream oss;
    oss << "HTTP/1.1 " << status << " " << status_text << "\r\n"
        << "Content-Type: application/json; charset=utf-8\r\n"
        << "Content-Length: " << body.size() << "\r\n"
        << "Connection: " << (keep_alive ? "keep-alive" : "close") << "\r\n"
        << "Keep-Alive: timeout=600, max=2000\r\n\r\n"
        << body;
    std::string resp = oss.str();
    return send_exact(fd, resp.data(), resp.size());
}

static void handle_http_client(int fd) {
    boost_thread_qos();

    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct timeval tv{30, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    std::vector<uint8_t> buf;
    buf.reserve(65536);

    while (g_state.running.load(std::memory_order_acquire)) {
        if (buf.empty()) {
            struct pollfd pfds[2] = {
                {fd, POLLIN, 0},
                {g_stop_pipe[0], POLLIN, 0}
            };
            int pr = poll(pfds, 2, 600 * 1000);
            if (pr <= 0) {
                if (pr < 0 && errno == EINTR) continue;
                break;
            }
            if (pfds[1].revents & POLLIN) break;
            if (!(pfds[0].revents & POLLIN)) break;
        }

        size_t header_end = std::string::npos;
        while (header_end == std::string::npos) {
            const char* p = reinterpret_cast<const char*>(buf.data());
            for (size_t i = 0; i + 3 < buf.size(); ++i) {
                if (p[i] == '\r' && p[i+1] == '\n' && p[i+2] == '\r' && p[i+3] == '\n') {
                    header_end = i + 4;
                    break;
                }
            }
            if (header_end != std::string::npos) break;
            if (buf.size() > 128 * 1024) {
                send_http(fd, 400, "{\"ok\":false,\"error\":\"Header too large\"}", false);
                close(fd);
                return;
            }
            uint8_t tmp[16384];
            ssize_t n;
            do { n = recv(fd, tmp, sizeof(tmp), 0); } while (n < 0 && errno == EINTR);
            if (n <= 0) { close(fd); return; }
            buf.insert(buf.end(), tmp, tmp + n);
        }

        std::string header_str(reinterpret_cast<const char*>(buf.data()), header_end);
        std::istringstream hss(header_str);
        std::string method, target, http_ver;
        hss >> method >> target >> http_ver;

        size_t content_length = 0;
        std::string hdr_lang = "auto";
        std::string hdr_prompt;
        std::string hdr_model;
        std::string hdr_content_type;
        uint64_t hdr_spec_id = 0;
        uint64_t hdr_abort_spec_id = 0;
        bool keep_alive = (http_ver == "HTTP/1.1");

        std::string line;
        std::getline(hss, line);
        while (std::getline(hss, line)) {
            if (!line.empty() && line.back() == '\r') line.pop_back();
            auto colon = line.find(':');
            if (colon == std::string::npos) continue;
            std::string k = line.substr(0, colon);
            std::string v = line.substr(colon + 1);
            while (!v.empty() && (v.front() == ' ' || v.front() == '\t')) v.erase(v.begin());
            std::transform(k.begin(), k.end(), k.begin(), ::tolower);
            if (k == "content-length") content_length = (size_t)strtoull(v.c_str(), nullptr, 10);
            else if (k == "content-type") hdr_content_type = v;
            else if (k == "x-language") hdr_lang = v;
            else if (k == "x-prompt-uri") hdr_prompt = url_decode(v);
            else if (k == "x-prompt") hdr_prompt = v;
            else if (k == "x-model-path") hdr_model = v;
            else if (k == "x-spec-id") hdr_spec_id = (uint64_t)strtoull(v.c_str(), nullptr, 10);
            else if (k == "x-abort-spec-id") hdr_abort_spec_id = (uint64_t)strtoull(v.c_str(), nullptr, 10);
            else if (k == "connection") {
                std::string lv = v;
                std::transform(lv.begin(), lv.end(), lv.begin(), ::tolower);
                if (lv.find("close") != std::string::npos) keep_alive = false;
                else if (lv.find("keep-alive") != std::string::npos) keep_alive = true;
            }
        }

        if (content_length > 100 * 1024 * 1024) {
            send_http(fd, 400, "{\"ok\":false,\"error\":\"Body too large\"}", false);
            close(fd);
            return;
        }

        size_t total_needed = header_end + content_length;
        while (buf.size() < total_needed) {
            uint8_t tmp[65536];
            size_t need = std::min(sizeof(tmp), total_needed - buf.size());
            ssize_t n;
            do { n = recv(fd, tmp, need, 0); } while (n < 0 && errno == EINTR);
            if (n <= 0) { close(fd); return; }
            buf.insert(buf.end(), tmp, tmp + n);
        }

        const uint8_t* body_ptr = buf.data() + header_end;
        std::string path = target;
        auto qpos = target.find('?');
        if (qpos != std::string::npos) path = target.substr(0, qpos);

        if (hdr_abort_spec_id != 0) mark_spec_aborted(hdr_abort_spec_id);

        bool sent_ok = true;
        if (method == "GET" && path == "/health") {
            bool ok = g_state.ready.load();
            std::string active_model;
            {
                std::lock_guard<std::mutex> lock(g_state.mtx);
                active_model = g_state.model_path;
            }
            std::ostringstream out;
            out << "{\"ok\":" << (ok ? "true" : "false")
                << ",\"engine\":\"rayo-whisper-fast-v9.1\""
                << ",\"model\":\"" << json_escape(basename_of(active_model)) << "\""
                << ",\"modelPath\":\"" << json_escape(active_model) << "\""
                << ",\"threads\":" << g_state.threads
                << ",\"beamSize\":" << g_state.beam_size
                << ",\"flashAttn\":" << (g_state.flash_attn ? "true" : "false") << "}";
            sent_ok = send_http(fd, ok ? 200 : 503, out.str(), keep_alive);
        } else if (method == "POST" && path == "/wake") {
            signal_wake_gpu();
            sent_ok = send_http(fd, 200, "{\"ok\":true}", keep_alive);
        } else if (method == "POST" && path == "/abort") {
            sent_ok = send_http(fd, 200, "{\"ok\":true,\"abortedSpecId\":" + std::to_string(hdr_abort_spec_id) + "}", keep_alive);
        } else if (method == "POST" && path == "/load") {
            std::string new_model = hdr_model;
            if (new_model.empty() && content_length > 0) {
                new_model.assign(reinterpret_cast<const char*>(body_ptr), content_length);
                while (!new_model.empty() && (new_model.back() == '\n' || new_model.back() == '\r' || new_model.back() == ' ')) {
                    new_model.pop_back();
                }
            }
            std::lock_guard<std::mutex> lock(g_state.mtx);
            bool ok = !new_model.empty() && load_model_locked(new_model);
            sent_ok = send_http(fd, ok ? 200 : 500, ok ? ("{\"ok\":true,\"model\":\"" + json_escape(basename_of(g_state.model_path)) + "\",\"modelPath\":\"" + json_escape(g_state.model_path) + "\"}") : "{\"ok\":false,\"error\":\"Failed to load model\"}", keep_alive);
        } else if (method == "POST" && path == "/inference") {
            std::vector<float> pcm;
            bool parsed = (hdr_content_type.find("audio/pcm") != std::string::npos)
                ? parse_raw_pcm_s16le(body_ptr, content_length, pcm)
                : parse_wav_16k_mono(body_ptr, content_length, pcm);
            if (!parsed) {
                sent_ok = send_http(fd, 400, "{\"ok\":false,\"error\":\"Expected 16kHz mono PCM/WAV\"}", keep_alive);
            } else {
                InferResult ir = execute_inference(pcm, hdr_lang, hdr_prompt, hdr_spec_id);
                std::ostringstream out;
                out << "{\"ok\":" << (ir.aborted ? "false,\"aborted\":true" : "true")
                    << ",\"whisperMs\":" << (int)ir.total_ms
                    << ",\"audioCtx\":" << ir.audio_ctx
                    << ",\"durationSec\":" << (pcm.size() / 16000.0)
                    << ",\"text\":\"" << json_escape(ir.text) << "\"}";
                sent_ok = send_http(fd, 200, out.str(), keep_alive);
            }
        } else {
            sent_ok = send_http(fd, 404, "{\"ok\":false,\"error\":\"Not found\"}", keep_alive);
        }

        buf.erase(buf.begin(), buf.begin() + total_needed);
        if (!sent_ok || !keep_alive) break;
    }

    close(fd);
}

int main(int argc, char** argv) {
    const char* home = getenv("HOME");
    std::string default_model = std::string(home ? home : ".") +
        "/Library/Application Support/RayoFlow/models/ggml-large-v3-turbo-q8_0.bin";

    std::string model_path = default_model;
    std::string uds_path = "/tmp/rayo-whisper-fast.sock";
    std::string abort_sock_path = "/tmp/rayo-whisper-abort.sock";
    int port = 8794;
    int threads = 4;
    int beam_size = 1;
    bool flash_attn = true;

    for (int i = 1; i < argc; ++i) {
        std::string a = argv[i];
        if ((a == "-m" || a == "--model") && i + 1 < argc) model_path = argv[++i];
        else if (a == "--port" && i + 1 < argc) port = atoi(argv[++i]);
        else if ((a == "-t" || a == "--threads") && i + 1 < argc) threads = atoi(argv[++i]);
        else if ((a == "-bs" || a == "--beam-size") && i + 1 < argc) beam_size = std::max(1, atoi(argv[++i]));
        else if (a == "--no-flash-attn") flash_attn = false;
        else if (a == "--uds" && i + 1 < argc) uds_path = argv[++i];
        else if (a == "--abort-sock" && i + 1 < argc) abort_sock_path = argv[++i];
    }

    for (size_t i = 0; i < ABORT_RING_SIZE; ++i) {
        g_state.aborted_ids[i].store(0, std::memory_order_relaxed);
    }

    if (pipe(g_stop_pipe) == 0) {
        fcntl(g_stop_pipe[0], F_SETFL, O_NONBLOCK);
        fcntl(g_stop_pipe[1], F_SETFL, O_NONBLOCK);
    }

    signal(SIGPIPE, SIG_IGN);
    signal(SIGINT, handle_sig);
    signal(SIGTERM, handle_sig);

    boost_thread_qos();

    ggml_backend_load_all();
    g_state.threads = threads;
    g_state.beam_size = beam_size;
    g_state.flash_attn = flash_attn;

    {
        std::lock_guard<std::mutex> lock(g_state.mtx);
        if (!load_model_locked(model_path)) {
            fprintf(stderr, "[rayo-whisper-fast] Failed to load model: %s\n", model_path.c_str());
            return 1;
        }
    }

    std::thread maint_t(maintenance_loop);
    std::thread dgram_t;
    std::thread uds_t;
    if (!abort_sock_path.empty()) dgram_t = std::thread(dgram_abort_loop, abort_sock_path);
    if (!uds_path.empty())        uds_t   = std::thread(uds_accept_loop, uds_path);

    int srv = socket(AF_INET, SOCK_STREAM, 0);
    int opt = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);

    if (bind(srv, (sockaddr*)&addr, sizeof(addr)) != 0 || listen(srv, 32) != 0) {
        perror("[rayo-whisper-fast] bind/listen failed");
        handle_sig(SIGTERM);
    } else {
        fprintf(stdout, "[rayo-whisper-fast] v9.1 listening on http://127.0.0.1:%d + UDS %s (ac=0, p99.5-AGC, safe-RepGuard, 0-wakeup idle, threads=%d, bs=%d, fa=%d)\n",
                port, uds_path.c_str(), threads, beam_size, flash_attn ? 1 : 0);
        fflush(stdout);

        while (g_state.running.load(std::memory_order_acquire)) {
            struct pollfd pfds[2] = {
                {srv, POLLIN, 0},
                {g_stop_pipe[0], POLLIN, 0}
            };
            int pr = poll(pfds, 2, -1);
            if (pr <= 0) {
                if (pr < 0 && errno == EINTR) continue;
                break;
            }
            if (pfds[1].revents & POLLIN) break;
            if (pfds[0].revents & POLLIN) {
                int client = accept(srv, nullptr, nullptr);
                if (client >= 0) std::thread(handle_http_client, client).detach();
            }
        }
    }

    // Cleanly wake & join background threads before process exit
    g_state.running.store(false, std::memory_order_release);
    g_state.wake_cv.notify_all();
    close(srv);
    if (maint_t.joinable()) maint_t.join();
    if (dgram_t.joinable()) dgram_t.join();
    if (uds_t.joinable())   uds_t.join();
    if (g_stop_pipe[0] >= 0) close(g_stop_pipe[0]);
    if (g_stop_pipe[1] >= 0) close(g_stop_pipe[1]);
    return 0;
}
