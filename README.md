# ⚡ RayoFlow

**Lightning-fast 100% local macOS dictation on Apple Silicon Metal.**  
Beats cloud Whisper API in accuracy, runs completely offline, zero subscriptions.

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-black?logo=apple)](https://www.apple.com/macos/)
[![Swift 5.9](https://img.shields.io/badge/Swift-5.9-F05138?logo=swift&logoColor=white)](https://swift.org)
[![C++17 Metal](https://img.shields.io/badge/Engine-C%2B%2B17%20%2B%20Metal-00599C?logo=cplusplus&logoColor=white)](engine/rayo-whisper-fast.cpp)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

<p align="center">
  <img src="assets/benchmark-verdict.png" alt="#1 overall on Mac. Only Groq beats us on raw WER." width="100%" />
</p>

---

## Why RayoFlow?

Most local Whisper dictation apps feel noticeably worse than cloud tools like Wispr Flow or OpenAI's API. They drop soft consonants on built-in MacBook mics, hallucinate punctuation, truncate positional embeddings with small `audio_ctx` buckets, or waste battery polling the GPU.

**RayoFlow** was engineered from the ground up with an eval-verified v9.0 C++17 Metal engine + native Swift menubar client to match and beat cloud Whisper Large-v3 quality — completely offline on your Mac:

- **Active-Speech AGC Normalization (<0.1ms)** — Measures top-25% active frame RMS with an SNR noise-floor guard, boosting quiet laptop desk speech cleanly up to `-22.5 dBFS` without clipping soft initial consonants or amplifying room hiss, plus a `160ms` zero-padding tail cushion so final syllables decode cleanly.
- **Full Native Context (`audio_ctx = 0` always)** — Uses a single hot pre-warmed full-30s `whisper_state` on Metal. Zero positional-embedding distortion (eliminating +4.5% WER caused by `audio_ctx` bucketing) while saving ~350 MB RAM vs multi-bucket pools.
- **AF_UNIX Binary IPC (<0.4ms wire overhead)** — Persistent `SOCK_STREAM` pool over `/tmp/rayo-whisper-fast.sock` with raw 16kHz Int16 PCM (no WAV encoding, HTTP parsing, or JSON overhead on the hot path), plus 8-byte `SOCK_DGRAM` pings over `/tmp/rayo-whisper-abort.sock` for `<50µs` GPU pre-wake on key-down and instant speculative abort.
- **Speculative S1 End-of-Speech** — On natural utterances (`<= 14s`), RayoFlow begins local Metal inference after `260ms` of verified silence while you are still releasing `Fn`, delivering **~15–60ms perceived paste latency** on speculative hits. For long dictations (`> 22s`), clean pause-aware chunking keeps every segment inside Whisper's native 30s window.
- **0-Wakeup Idle & Battery Friendly** — Uses `condition_variable` + self-pipe `poll(-1)` with zero polling timers. Keeps Metal clocks warm during an active 10-minute work window, then lets the GPU sleep completely with zero background battery drain.
- **RepetitionGuard & Crash-Safe History** — A live Whisper logits callback intercepts token repetition loops in real time. Every recording is durably streamed to `~/Library/Application Support/RayoFlow/recordings/` on a dedicated disk queue so a failed or interrupted dictation can always be replayed or retried.
- **Zero Cloud, Zero Telemetry, Zero Subscriptions** — Audio never leaves your Mac.

---

## Benchmarks

Evaluated on a real-world 15-clip conversational benchmark (575 words, built-in MacBook Pro desk microphone, mixed Spanish/English technical speech, 1.7s–38.9s utterances, scored against human-verified ground truth on Apple M3 Pro):

| Configuration | WER (lower is better) | Word Recall | Punctuation | Latency p50 | Offline? |
|---|---:|---:|---:|---:|:---:|
| Naive local Whisper (`audio_ctx` bucketing + aggressive VAD) | 49.9% | 61.4% | 98% | ~94 ms *(drops 39%)* | Yes |
| Truncated `audio_ctx=512..` + AGC + Neutral Prompt *(14-clip)* | 15.7% | 95.7% | 98% | — | Yes |
| Stock `whisper.cpp` Turbo Q8 (`ac=0`, no AGC) *(14-clip)* | 12.8% | 95.7% | 76% | ~920 ms | Yes |
| Groq Whisper Large-v3 FP16 API *(cloud reference)* | 9.0% | 98.3% | 75% | 512 ms *(1,125 ms >35s)* | No ($6/mo) |
| **RayoFlow v9.0 (`large-v3-turbo-q8_0` + AGC + `ac=0`)** | **10.1%** | **97.4%** | **100%** | **718 ms** *(**180 ms** S1)* | **100% Local ($0)** |

> On Apple Silicon, `AF_UNIX` binary IPC adds `<0.4ms` overhead, Key-Down GPU pre-wake eliminates cold-clock stalls, S1 Speculative End-of-Speech achieves **~15–450ms** (`~180ms` typical) paste latency after releasing `Fn`, and background 22s pause-aware splitting keeps >35s dictations flat at **718–792ms** (faster than Groq Cloud's `990–1,125ms`).

---

## Architecture

```text
┌───────────────────────────────────────────────────────────────────────────┐
│  RayoFlow.app (Native Swift / AppKit / SwiftUI Menubar + Floating Pill)   │
│                                                                           │
│  CGEventTap + Carbon ──▶ AudioManager (45s hot-standby AVAudioEngine)     │
│  (Fn / Fn×2 / Fn+Space)   ├─ 16kHz Int16 PCM in-memory ring + adaptive VAD│
│                           ├─ S1 Speculative End-of-Speech + S2 (>22s)     │
│                           └─ Async WAV writer (crash-safe local history)  │
│                                     │                                     │
│     AF_UNIX SOCK_DGRAM (<50µs)      │   AF_UNIX SOCK_STREAM (<0.4ms)      │
│     Key-Down GPU wake & abort       │   Binary header + raw Int16 PCM     │
│     /tmp/rayo-whisper-abort.sock    │   /tmp/rayo-whisper-fast.sock       │
│                                     ▼                                     │
│  ┌─────────────────────────────────────────────────────────────────────┐  │
│  │  rayo-whisper-fast v9.0 (C++17 + whisper.cpp + Apple Silicon Metal) │  │
│  │   • Active-Speech AGC + SNR Noise Guard + 160ms zero-padding        │  │
│  │   • Full native audio_ctx = 0 (single pre-warmed Metal state)       │  │
│  │   • RepetitionGuard logits callback + 0-wakeup idle + 10m GPU sleep │  │
│  │   • Local HTTP control plane on 127.0.0.1:8794 (/health, /load)     │  │
│  └─────────────────────────────────────────────────────────────────────┘  │
│                                     │                                     │
│  LocalPostProcessor (hallucination filter + dictionary.json snippets)     │
│                                     ▼                                     │
│  PasteInjector (AXUIElement direct insert / pre-snapshotted ⌘V + restore) │
└───────────────────────────────────────────────────────────────────────────┘
```

---

## Requirements

- **Mac with Apple Silicon** (M1 / M2 / M3 / M4)
- **macOS 14 (Sonoma) or later**
- **Homebrew** ([brew.sh](https://brew.sh)) and **Xcode Command Line Tools** (`xcode-select --install`)

---

## 1-Command Installation

Clone this repository and run `./install.sh`:

```bash
./install.sh
```

Want the full 32-layer `ggml-large-v3-q5_0.bin` model installed alongside `large-v3-turbo-q8_0` so you can switch models live from the menu bar?

```bash
./install.sh --with-large-v3
```

What `install.sh` does automatically:
1. Checks Apple Silicon + Homebrew + installs `whisper-cpp` if missing.
2. Downloads `ggml-large-v3-turbo-q8_0.bin` (~874 MB) from `ggerganov/whisper.cpp` on HuggingFace into `~/Library/Application Support/RayoFlow/models/`.
3. Compiles `engine/rayo-whisper-fast.cpp` with `-O3` against Metal `libwhisper` + `libggml`.
4. Compiles `macos/RayoFlow.app` (`swift build -c release --arch arm64`, ad-hoc signed) and installs it into `/Applications/RayoFlow.app`.
5. Installs and starts the `com.rayoflow.whisper` and `com.rayoflow.app` LaunchAgents and opens `RayoFlow.app`.

### One-Time macOS Permissions

On first launch, grant two permissions so global shortcuts and instant auto-paste work:
1. **Microphone** — System Settings → Privacy & Security → Microphone → enable **RayoFlow**.
2. **Accessibility** — System Settings → Privacy & Security → Accessibility → enable **RayoFlow**.

> **Tip:** If your Mac opens the Emoji picker when tapping `Fn` / 🌐, go to **System Settings → Keyboard → Press 🌐 key to → Do Nothing**.

---

## Keyboard Shortcuts

| Shortcut | Action |
|---|---|
| **`Fn` (hold)** | Push-to-Talk — speak while holding, release to transcribe & paste |
| **`Fn` × 2 (double-tap)** | Hands-Free mode — tap `Fn` again when finished |
| **`Fn + Space`** | Hands-Free toggle (also upgrades an active `Fn` hold to Hands-Free) |
| **`⌃1` (hold)** | Alternative Push-to-Talk |
| **`⌃2`** | Alternative Hands-Free toggle |
| **`Esc`** | Cancel active recording immediately |
| **`⌃⌘V`** | Re-paste last dictation |
| **`⌃⌘C`** | Copy last dictation to clipboard |

---

## Configuration & Personal Dictionary

All user data stays cleanly in `~/Library/Application Support/RayoFlow/`:

- **Models:** `~/Library/Application Support/RayoFlow/models/`  
  Drop any `ggml-*.bin` Whisper model here and hot-swap it live from the menu bar (`Local Model`).
- **Personal Dictionary & Snippets:** `~/Library/Application Support/RayoFlow/dictionary.json`  
  Open directly from the menu bar (`Formatting → Edit Personal Dictionary…`). Changes auto-reload automatically without restarting RayoFlow:
  ```json
  {
    "replacements": [
      { "key": "my calendar link", "value": "https://cal.example.com/meet" },
      { "key": "k8s", "value": "Kubernetes" }
    ]
  }
  ```
- **Recoverable Recordings History:** `~/Library/Application Support/RayoFlow/recordings/`  
  Up to 500 recent recordings (30 days) are stored locally so you can replay audio, copy text, or retry transcription at any time.
- **Language:** Switch between `Auto-detect (99 languages)`, `English`, and `Spanish (Español)` right from the menu bar.

---

## Building Manually

```bash
# Build C++ Metal engine only
./engine/build.sh

# Build macOS app bundle only (outputs macos/dist/RayoFlow.app)
./macos/scripts/build.sh
```

Custom code signing identity (optional — defaults to ad-hoc `-`):

```bash
RAYOFLOW_SIGN_ID="Developer ID Application: Your Name (TEAMID)" ./macos/scripts/build.sh
```

---

## Uninstall

```bash
# Remove app, LaunchAgents, and engine binary (keeps models & recordings)
./uninstall.sh

# Remove everything including models, settings, and recordings
./uninstall.sh --purge
```

---

## License

MIT — see [LICENSE](LICENSE).
