#!/bin/zsh
# RayoFlow one-command installer for Apple Silicon Macs (macOS 14+).
# Usage:
#   ./install.sh                  # Installs RayoFlow + Large v3 Turbo Q8 (~874 MB)
#   ./install.sh --with-large-v3  # Also downloads Large v3 Q5 full 32-layer (~1.1 GB)
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_SUPPORT="$HOME/Library/Application Support/RayoFlow"
BIN_DIR="$APP_SUPPORT/bin"
MODELS_DIR="$APP_SUPPORT/models"
LAUNCH_AGENTS="$HOME/Library/LaunchAgents"
LOGS_DIR="$HOME/Library/Logs"

TURBO_MODEL="ggml-large-v3-turbo-q8_0.bin"
TURBO_URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/main/${TURBO_MODEL}"
FULL_MODEL="ggml-large-v3-q5_0.bin"
FULL_URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/main/${FULL_MODEL}"

WITH_LARGE_V3=0
for arg in "$@"; do
  case "$arg" in
    --with-large-v3) WITH_LARGE_V3=1 ;;
    -h|--help)
      echo "Usage: ./install.sh [--with-large-v3]"
      exit 0
      ;;
  esac
done

echo ""
echo "⚡ RayoFlow Installer — 100% Local macOS Dictation on Apple Silicon Metal"
echo "========================================================================="

# 1. Verify Apple Silicon + Xcode CLI tools + Homebrew + whisper-cpp
ARCH="$(uname -m)"
if [[ "$ARCH" != "arm64" ]]; then
  echo "Error: RayoFlow requires an Apple Silicon Mac (M1/M2/M3/M4, arm64). Detected: $ARCH" >&2
  exit 1
fi

if ! command -v clang++ >/dev/null 2>&1 || ! command -v swift >/dev/null 2>&1; then
  echo "Error: Xcode Command Line Tools are required. Run: xcode-select --install" >&2
  exit 1
fi

if ! command -v brew >/dev/null 2>&1; then
  echo "Error: Homebrew is required. Install it from https://brew.sh and re-run ./install.sh" >&2
  exit 1
fi

echo "[1/5] Checking Homebrew whisper-cpp..."
if ! brew list whisper-cpp >/dev/null 2>&1; then
  echo "      Installing whisper-cpp via Homebrew..."
  brew install whisper-cpp
else
  echo "      whisper-cpp is already installed."
fi

mkdir -p "$BIN_DIR" "$MODELS_DIR" "$LAUNCH_AGENTS" "$LOGS_DIR"

# Seed empty personal dictionary if missing
if [[ ! -f "$APP_SUPPORT/dictionary.json" ]]; then
  cp "$REPO_DIR/config/dictionary.example.json" "$APP_SUPPORT/dictionary.json"
fi

# 2. Download local GGML Whisper model(s)
download_model() {
  local filename="$1"
  local url="$2"
  local dest="$MODELS_DIR/$filename"
  if [[ -f "$dest" ]]; then
    echo "      Model already present: $filename"
    return 0
  fi
  echo "      Downloading $filename from HuggingFace..."
  local tmp="${dest}.part"
  rm -f "$tmp"
  curl -fL --progress-bar "$url" -o "$tmp"
  mv "$tmp" "$dest"
  echo "      Saved $dest"
}

echo "[2/5] Preparing local Whisper GGML model..."
download_model "$TURBO_MODEL" "$TURBO_URL"
if [[ "$WITH_LARGE_V3" -eq 1 ]]; then
  download_model "$FULL_MODEL" "$FULL_URL"
fi

# 3. Compile rayo-whisper-fast v9.0 engine
echo "[3/5] Compiling rayo-whisper-fast v9.0 (Apple Silicon Metal)..."
"$REPO_DIR/engine/build.sh" "$BIN_DIR/rayo-whisper-fast"
chmod +x "$BIN_DIR/rayo-whisper-fast"

# 4. Compile & install /Applications/RayoFlow.app
echo "[4/5] Building RayoFlow.app (Swift release build)..."
"$REPO_DIR/macos/scripts/build.sh"

# Stop existing RayoFlow app cleanly before replacing
osascript -e 'tell application "RayoFlow" to quit' >/dev/null 2>&1 || true
pkill -x RayoFlow >/dev/null 2>&1 || true
for _ in 1 2 3 4 5 6; do
  pgrep -x RayoFlow >/dev/null 2>&1 || break
  sleep 0.3
done

rm -rf /Applications/RayoFlow.app
ditto "$REPO_DIR/macos/dist/RayoFlow.app" /Applications/RayoFlow.app
echo "      Installed /Applications/RayoFlow.app"

# 5. Install and launch LaunchAgents
echo "[5/5] Installing LaunchAgents and starting RayoFlow..."

WHISPER_PLIST="$LAUNCH_AGENTS/com.rayoflow.whisper.plist"
APP_PLIST="$LAUNCH_AGENTS/com.rayoflow.app.plist"

cat > "$WHISPER_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.rayoflow.whisper</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BIN_DIR}/rayo-whisper-fast</string>
        <string>--model</string>
        <string>${MODELS_DIR}/${TURBO_MODEL}</string>
        <string>--port</string>
        <string>8794</string>
        <string>--threads</string>
        <string>4</string>
        <string>--uds</string>
        <string>/tmp/rayo-whisper-fast.sock</string>
        <string>--abort-sock</string>
        <string>/tmp/rayo-whisper-abort.sock</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ThrottleInterval</key>
    <integer>5</integer>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>StandardOutPath</key>
    <string>${LOGS_DIR}/rayo-whisper.log</string>
    <key>StandardErrorPath</key>
    <string>${LOGS_DIR}/rayo-whisper-error.log</string>
</dict>
</plist>
PLIST

cat > "$APP_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.rayoflow.app</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/open</string>
        <string>-g</string>
        <string>/Applications/RayoFlow.app</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>StandardOutPath</key>
    <string>${LOGS_DIR}/rayoflow-app.log</string>
    <key>StandardErrorPath</key>
    <string>${LOGS_DIR}/rayoflow-app-error.log</string>
</dict>
</plist>
PLIST

UID_NUM="$(id -u)"
launchctl bootout "gui/${UID_NUM}/com.rayoflow.whisper" >/dev/null 2>&1 || true
launchctl bootstrap "gui/${UID_NUM}" "$WHISPER_PLIST"

launchctl bootout "gui/${UID_NUM}/com.rayoflow.app" >/dev/null 2>&1 || true
launchctl bootstrap "gui/${UID_NUM}" "$APP_PLIST"

echo "      Waiting for local Metal engine to warm up..."
ENGINE_READY=0
for _ in $(seq 1 30); do
  if curl -sf http://127.0.0.1:8794/health >/dev/null 2>&1; then
    ENGINE_READY=1
    break
  fi
  sleep 0.5
done

open /Applications/RayoFlow.app

echo ""
if [[ "$ENGINE_READY" -eq 1 ]]; then
  echo "✅ RayoFlow is installed and running!"
  echo "   Engine health: $(curl -sf http://127.0.0.1:8794/health)"
else
  echo "⚠️  RayoFlow.app launched, engine is still warming up."
  echo "   Check logs: tail -f ${LOGS_DIR}/rayo-whisper-error.log"
fi
echo ""
echo "Next steps (one-time macOS permissions):"
echo "  1. Grant Microphone access when prompted."
echo "  2. Grant Accessibility access in System Settings -> Privacy & Security -> Accessibility"
echo "     (required for global Fn / Fn+Space hotkeys and instant auto-paste)."
echo ""
echo "Shortcuts:"
echo "  • Hold Fn           → Push-to-Talk"
echo "  • Double-tap Fn     → Hands-Free toggle"
echo "  • Fn + Space        → Hands-Free toggle"
echo "  • Esc               → Cancel recording"
echo ""
