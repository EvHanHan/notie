An early beta of Notie: capture ideas from your Mac menu bar into Markdown, Apple Notes, or Apple Reminders. Also includes audio/screen recording and on-device English transcription.

### New in 1.1.0

- Draw on a frozen screenshot while speaking in an existing Codex voice chat.
- Use Control–Option–D or **Draw on Screenshot** from Notie's menu.
- Drawings save after each stroke and close after a two-second pause.
- A local MCP image reader connects Notie to each user's own Codex.
- The DMG includes **Connect Notie to Codex.command** and **Notie Quick Start.txt**.

The Codex drawing connection requires Python 3.8+ and a Codex desktop version with
local MCP support. The optional setup script also requires the Codex CLI. Install
Notie in Applications before running the script, then restart the MCP connection.

**Requires macOS 14.2 or newer. Supports Apple Silicon and Intel.**

### Install

Download the DMG attached to this release, open it, and drag Notie into Applications. Launch it and look for the menu bar icon.

**This beta is not Developer ID signed or notarized by Apple.** macOS may block the first launch. If you trust this download, use System Settings → Privacy & Security → Open Anyway. Do not disable system-wide security settings. See [Apple's guidance](https://support.apple.com/en-us/102445).

Read the [beta installation and usage guide](https://github.com/EvHanHan/notie/blob/main/docs/BETA.md) before testing. The first transcription downloads approximately 475 MB; transcription currently supports English and runs locally after the download.

Please [report problems or share feedback](https://github.com/EvHanHan/notie/issues/new?template=beta-feedback.yml). Include your macOS version and reproduction steps; remove private information from logs and screenshots.

SHA256SUMS.txt contains the SHA-256 checksum for the DMG.
