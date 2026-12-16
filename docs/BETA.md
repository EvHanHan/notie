# Try the Notie beta

Notie is a macOS menu bar app for capturing ideas into a Markdown file, Apple Notes, or Apple Reminders. This early beta is for people comfortable testing an app that is not signed with an Apple Developer ID or notarized by Apple.

## Requirements and download

- macOS 14.2 or newer, on Apple Silicon or Intel.
- Download the DMG from a release explicitly marked **Notie Beta** on the [releases page](https://github.com/EvHanHan/notie/releases). Older releases may not contain the features described here.
- Internet access for the first transcription: approximately 475 MB of model data is downloaded from Hugging Face. Subsequent transcriptions use the cached model and can work offline. Transcription currently supports English.

## Install

1. Open the downloaded DMG.
2. Drag **Notie.app** into **Applications**.
3. Open Notie from Applications. It appears in the menu bar, without a regular Dock window.
4. If macOS blocks it because the developer cannot be verified, and you trust this download, open **System Settings → Privacy & Security**. Find the blocked-app entry and choose **Open Anyway**, then confirm the prompt.

This beta is ad-hoc signed, not Developer ID signed or notarized. Apple's [installation guidance](https://support.apple.com/en-us/102445) explains these warnings. Managed Macs may prevent exceptions; do not disable system-wide security settings to install Notie.

## Your first capture

1. In the Notie menu, select **Settings → Default Note File** and choose a Markdown file. To use Obsidian, choose a file inside your vault; no Obsidian plugin is required.
2. Select **New Note** in the menu or try **⌘K**. The global shortcut can conflict with another app; use the menu if it does.
3. Choose **Write to File**, enter an idea, and press **⌘↩** to save.
4. Open your destination file. The note is appended as a Markdown bullet. Images are stored in a sibling assets folder.

You can also select Apple Notes or Apple Reminders in the capture window. Apple Notes can receive images; Reminders ignores images.

## Screenshot drawing with Codex

The 1.1.0 beta adds **Draw on Screenshot** and **Control–Option–D**. Draw while talking
in Codex, then pause for two seconds to save and close. A held stroke stays open.

Install the app in Applications, then run **Connect Notie to Codex.command** from
the DMG. This connects the local image reader to your own Codex account; it does
not share someone else's credentials. Python 3.8+ and local MCP support are required;
the script also requires the Codex CLI. See **Notie Quick Start.txt** on the DMG for
manual setup. Restart the Codex connection, grant Notie Screen Recording permission
when asked, and say “Look at my drawing” after drawing.

The latest annotated display image stays in
`~/Library/Application Support/Notie/Drawings/` until replaced or deleted. It may
include other visible windows and notifications. It is sent to Codex when its
drawing tool is called, not automatically when drawing mode closes.

## Recording and transcription

Choose **Settings → Recordings Folder** before recording. Use **Record Audio** or **Record Screen**, then stop the recording from the menu. macOS requests the permissions needed by the selected feature, such as microphone, screen and system audio recording, Apple Notes automation, or Reminders access.

Transcription starts only when you choose **Transcribe File…**. It runs on your Mac, writes Markdown and JSON files beside the source, and does not change the source file. Recordings are not transcribed automatically. Use a short, non-sensitive sample for your first test.

## Send feedback

[Report a beta issue](https://github.com/EvHanHan/notie/issues/new?template=beta-feedback.yml). Include your macOS version, Intel or Apple Silicon, what you tried, what you expected, and what happened. **Settings → View Logs** provides recording and transcription logs; review and redact private paths or content before sharing them.

For this beta, the most useful feedback is whether installation, the first capture, and finding your saved note were clear. Mention which destination you use most and anything that interrupted your work.

## Remove Notie

Quit Notie from its menu and remove Notie.app from Applications. Your saved notes, images, recordings, transcripts, and downloaded model remain. The model cache is under `~/Library/Application Support/Notie/Models`; delete that folder separately if you want to reclaim the space.
