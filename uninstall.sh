#!/bin/zsh
# Cleanly uninstalls RayoFlow from macOS.
# Usage:
#   ./uninstall.sh          # Removes app, LaunchAgents, and engine binary (preserves models & recordings)
#   ./uninstall.sh --purge  # Also deletes ~/Library/Application Support/RayoFlow (models, recordings, settings)
set -euo pipefail

PURGE=0
for arg in "$@"; do
  case "$arg" in
    --purge) PURGE=1 ;;
    -h|--help)
      echo "Usage: ./uninstall.sh [--purge]"
      exit 0
      ;;
  esac
done

UID_NUM="$(id -u)"
APP_SUPPORT="$HOME/Library/Application Support/RayoFlow"
LAUNCH_AGENTS="$HOME/Library/LaunchAgents"

echo "Stopping RayoFlow app and local Whisper engine..."
osascript -e 'tell application "RayoFlow" to quit' >/dev/null 2>&1 || true
pkill -x RayoFlow >/dev/null 2>&1 || true

launchctl bootout "gui/${UID_NUM}/com.rayoflow.app" >/dev/null 2>&1 || true
launchctl bootout "gui/${UID_NUM}/com.rayoflow.whisper" >/dev/null 2>&1 || true
pkill -f "rayo-whisper-fast" >/dev/null 2>&1 || true

rm -f "$LAUNCH_AGENTS/com.rayoflow.app.plist"
rm -f "$LAUNCH_AGENTS/com.rayoflow.whisper.plist"
rm -f /tmp/rayo-whisper-fast.sock /tmp/rayo-whisper-abort.sock
rm -rf /Applications/RayoFlow.app
rm -rf "$APP_SUPPORT/bin"

if [[ "$PURGE" -eq 1 ]]; then
  rm -rf "$APP_SUPPORT"
  echo "✅ RayoFlow completely uninstalled and all local models/recordings removed."
else
  echo "✅ RayoFlow uninstalled."
  echo "   Local models, settings, and recordings were preserved in:"
  echo "   $APP_SUPPORT"
  echo "   Run './uninstall.sh --purge' to delete them as well."
fi
