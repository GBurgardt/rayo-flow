# RayoFlow

100% local macOS dictation on Apple Silicon. Offline, instant, free.

![RayoFlow Benchmark](assets/benchmark-verdict.png)

## Install

Requires Apple Silicon (M1–M4), macOS 14+, and [Homebrew](https://brew.sh).

```bash
git clone https://github.com/GBurgardt/rayo-flow.git
cd rayo-flow
./install.sh
```

Grant **Microphone** and **Accessibility** in System Settings on first launch.  
*(Tip: set **System Settings → Keyboard → Press 🌐 key to → Do Nothing**.)*

## Shortcuts

| Key | Action |
|---|---|
| `Fn` (hold) | Push-to-talk |
| `Fn × 2` or `Fn + Space` | Hands-free toggle |
| `Esc` | Cancel |
| `⌃⌘V` | Re-paste last |

## Uninstall

```bash
./uninstall.sh          # keeps models & history
./uninstall.sh --purge  # removes everything
```

MIT
