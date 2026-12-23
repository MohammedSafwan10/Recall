<p align="center">
  <img src="Resources/AppIcon_1024.png" width="120" height="120" alt="Recall icon" />
</p>

<h1 align="center">Recall</h1>

<p align="center">
  Fast, minimal native macOS clipboard manager. Press <code>Option + V</code> anywhere.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14%2B-black?style=flat-square" alt="macOS 14+" />
  <img src="https://img.shields.io/badge/Swift-Native%20AppKit-orange?style=flat-square" alt="Swift Native AppKit" />
  <img src="https://img.shields.io/badge/Size-~2%20MB-gray?style=flat-square" alt="Size ~2 MB" />
  <img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License" />
</p>

---

Recall brings a Windows `Win + V` style floating clipboard popup to macOS, built in 100% native Swift, AppKit, and SQLite with zero external dependencies.

### Features

- **Instant `Option + V` popup** anywhere on screen, including over full-screen apps, snapped to your cursor or text caret and draggable by the top bar.
- **Auto-Copy Screenshots** watches your macOS screenshots folder so normal `Cmd + Shift + 3` and `Cmd + Shift + 4` screenshots automatically copy to your clipboard and appear in Recall (toggleable in the menu bar).
- **Text and images** with automatic categories (`All`, `Pinned`, `Images`, `Links`, `Code`), Retina image thumbnails, and live color swatches for hex codes.
- **Full preview** on `Space` (or `Option + Space` while searching) for full-resolution images and long text or code snippets.
- **Multi-word search** powered by SQLite WAL mode with SHA-256 deduplication and background processing so the UI stays responsive.
- **Pinning and retention limits** with unlimited pinned items, configurable unpinned history caps (500 to 10,000 text items, 25 to 250 images), and per-category clear actions.
- **Privacy aware** by respecting macOS `ConcealedType` and `TransientType` pasteboard flags so password manager copies are skipped.
- **Launch at Login** via native macOS `SMAppService` right from the menu bar.

### Shortcuts

| Shortcut | Action |
|---|---|
| `Option + V` | Open or close Recall |
| `Type` | Filter history (supports multi-word search and app names) |
| `Up` / `Down` | Move selection |
| `Enter` | Paste selected item |
| `Cmd + 1` to `Cmd + 9` | Quick paste item 1 through 9 |
| `Space` | Toggle full preview (`Option + Space` while typing a query) |
| `Cmd + P` | Pin or unpin selected item |
| `Tab` / `Shift + Tab` | Switch filter tabs |
| `Cmd + Delete` | Delete selected item (when search is empty) |
| `Esc` | Close preview or dismiss Recall |

### Build and Install

Requires macOS 14+ and Xcode Command Line Tools (`swift`).

```sh
git clone https://github.com/MohammedSafwan10/Recall.git
cd Recall
./Scripts/build-app.sh
cp -R Recall.app /Applications/Recall.app
open /Applications/Recall.app
```

For instant auto-paste into the active app, grant Accessibility access to `/Applications/Recall.app` in **System Settings > Privacy & Security > Accessibility**.

If you have an `Apple Development` certificate in your Keychain, `build-app.sh` uses it automatically so macOS keeps your Accessibility permission across rebuilds. You can also specify a signing identity manually:

```sh
CODESIGN_IDENTITY="Your Signing Identity" ./Scripts/build-app.sh
```

### Architecture

| File | Responsibility |
|---|---|
| `Sources/Recall/Models.swift` | Clip data models, filters, hex color and content classifier |
| `Sources/Recall/Storage.swift` | Thread-safe SQLite WAL store, deduplication, pruning, ImageIO thumbnails |
| `Sources/Recall/ClipboardMonitor.swift` | Lightweight pasteboard watcher with password-manager filtering |
| `Sources/Recall/HotKeyAndPaste.swift` | Carbon `Option + V` hotkey, `CGEvent` auto-paste, cursor/caret positioning |
| `Sources/Recall/PanelController.swift` | Non-activating floating `NSPanel`, focus restoration, keyboard routing |
| `Sources/Recall/RecallView.swift` | Native frosted-glass SwiftUI interface, list, drag handles, full preview |
| `Sources/Recall/main.swift` | Single-instance guard, menu bar controls, Launch at Login (`SMAppService`) |

Local data is stored at `~/Library/Application Support/Recall/`.

### License

MIT
