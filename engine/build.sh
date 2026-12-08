#!/bin/zsh
# Compiles engine/rayo-whisper-fast against Homebrew whisper-cpp + ggml (Apple Silicon Metal).
set -euo pipefail
cd "$(dirname "$0")"

if ! command -v brew >/dev/null 2>&1; then
  echo "Error: Homebrew is required. Install it from https://brew.sh" >&2
  exit 1
fi

WHISPER_PREFIX="$(brew --prefix whisper-cpp 2>/dev/null || true)"
if [[ -z "$WHISPER_PREFIX" || ! -d "$WHISPER_PREFIX" ]]; then
  echo "Error: whisper-cpp formula not found. Run: brew install whisper-cpp" >&2
  exit 1
fi

GGML_PREFIX="$(brew --prefix ggml 2>/dev/null || echo "$WHISPER_PREFIX")"
OUT_BIN="${1:-./rayo-whisper-fast}"

INCLUDE_FLAGS=(-I"$WHISPER_PREFIX/include")
LIB_FLAGS=(-L"$WHISPER_PREFIX/lib" -Wl,-rpath,"$WHISPER_PREFIX/lib")

if [[ -d "$WHISPER_PREFIX/libexec/include" ]]; then
  INCLUDE_FLAGS+=(-I"$WHISPER_PREFIX/libexec/include")
fi
if [[ -d "$WHISPER_PREFIX/libexec/lib" ]]; then
  LIB_FLAGS+=(-L"$WHISPER_PREFIX/libexec/lib" -Wl,-rpath,"$WHISPER_PREFIX/libexec/lib")
fi
if [[ "$GGML_PREFIX" != "$WHISPER_PREFIX" && -d "$GGML_PREFIX/include" ]]; then
  INCLUDE_FLAGS+=(-I"$GGML_PREFIX/include")
  LIB_FLAGS+=(-L"$GGML_PREFIX/lib" -Wl,-rpath,"$GGML_PREFIX/lib")
fi

clang++ -O3 -std=c++17 rayo-whisper-fast.cpp \
  "${INCLUDE_FLAGS[@]}" \
  "${LIB_FLAGS[@]}" \
  -lwhisper -lggml \
  -o "$OUT_BIN"

echo "OK compiled $OUT_BIN"
