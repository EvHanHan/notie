# Notie

A tiny macOS menu bar app for fast idea capture into a Markdown file, Apple Notes, or Apple Reminders.

## Beta

Notie is available as an early beta for **macOS 14.2 or newer**, on Intel and Apple Silicon. The beta is **not Developer ID signed or notarized by Apple**, so macOS may block the first launch. Read the [beta installation guide](docs/BETA.md) for installation, permissions, and known limitations.

- [Beta download](https://github.com/EvHanHan/notie/releases/tag/beta-v1.0.0).
- [Report a problem or share feedback](https://github.com/EvHanHan/notie/issues/new?template=beta-feedback.yml).
- [Website](https://notie.spring-salmon.workers.dev/) · [Launch kit and hosting notes](docs/launch/README.md).

## Download

Downloads are hosted on [GitHub Releases](https://github.com/EvHanHan/notie/releases). Choose a release marked **Notie Beta** for the current beta features.

1. Open the latest GitHub Release.
2. Download `Notie-<version>-macos-universal.dmg`.
3. Open the disk image.
4. Drag `Notie.app` into `Applications`.
5. Launch Notie from `Applications`.

## Build From Source

Notie builds with Apple Command Line Tools and Rust, so full Xcode is not required. The Rust helper builds `transcribe-cpp` and its native C++ backend locally.

1. Install Apple Command Line Tools with `xcode-select --install`.
2. Install CMake, for example with `brew install cmake`.
3. Install Rust with [rustup](https://rustup.rs), then add both app targets with `rustup target add aarch64-apple-darwin x86_64-apple-darwin`.
4. Build the app with:

```sh
./scripts/build.sh
```

5. Launch the built app with:

```sh
open build/Notie.app
```

You can also double-click `open-notie.command`, which builds and launches the app for you.

If a Rust build ends with `cmake-0.1.58` and `-mcpu=native`, update the repository and rerun `./scripts/build.sh`; the build script disables native CPU tuning so both Apple Silicon and Intel targets can be compiled.

## Package For GitHub

Create a local DMG with:

```sh
./scripts/package.sh
```

This writes a universal macOS DMG to `dist/`.

For a trusted release build, provide these environment variables before running the script:

- `SIGNING_IDENTITY`: your `Developer ID Application` certificate name
- `NOTARY_KEYCHAIN_PROFILE`: a `notarytool` keychain profile name created with Apple credentials

If those variables are omitted, the script still builds a DMG for local testing, but it will not be signed or notarized.

The repo also includes a GitHub Actions workflow in [release.yml](.github/workflows/release.yml) that:

- builds the app on macOS
- imports your `Developer ID Application` certificate from GitHub Secrets
- notarizes and staples the DMG with Apple
- uploads the DMG as a workflow artifact
- attaches the DMG to a GitHub Release when you push a tag like `v1.0.0`

For beta distribution without Apple credentials, use [beta.yml](.github/workflows/beta.yml). Run it manually to produce an artifact, or push a tag such as `beta-v1.0.0` to publish a GitHub prerelease. This workflow does not use Apple secrets.

Set these GitHub Actions secrets before shipping signed and notarized releases:

- `APPLE_CERTIFICATE_P12_BASE64`
- `APPLE_CERTIFICATE_PASSWORD`
- `APPLE_DEVELOPER_IDENTITY`
- `APPLE_API_ISSUER_ID`
- `APPLE_API_KEY_ID`
- `APPLE_API_PRIVATE_KEY_BASE64`
- `KEYCHAIN_PASSWORD`

## Use

### Draw while talking to Codex

Choose **Draw on Screenshot** from Notie's menu, or press **Control + Option + D**.
Notie freezes the display under your pointer and opens a red freehand drawing surface.
Keep talking in your existing Codex voice conversation while drawing. Each completed
stroke saves an updated image. After your first stroke, a **two-second pause** closes
the overlay automatically; a held stroke never times out. **Close** and the **Close
Drawing** menu action also save and dismiss it manually. Closing returns focus to the
app you were using. There is no drawing undo or separate Save step.

Allow **Notie** under macOS Screen Recording if asked. This feature captures a display
only on request; it does not record audio or start a voice chat. The saved screenshot
includes the entire display, including other visible windows and notifications.

The app bundles a local, read-only Python MCP server. After installing this version,
connect it to Codex from a terminal with the Codex CLI available:

```sh
zsh scripts/connect-codex.sh /Applications/Notie.app
```

For a local development build, pass `"$PWD/build/Notie.app"` instead. Restart the Codex
MCP connection/client, then say **“Look at my drawing.”** The server returns the latest
PNG and its capture revision through `read_latest_drawing`. It does not stream video
or automatically send the image when the overlay closes. No additional model API key
or cloud service is needed; Codex processes the image when it requests the tool.

The connection uses the existing `screen-ink` registration name to replace the earlier
prototype rather than leaving duplicate tools installed. Quit standalone **Screen Ink**
before trying Notie's shortcut, since both use Control + Option + D. Notie's existing
note shortcut, recording, and transcription controls remain available.

Drawings are saved in `~/Library/Application Support/Notie/Drawings/latest.png` with
metadata in `latest.json`. Each capture replaces the previous one; closing or quitting
leaves the latest capture available for discussion. Delete these two files to remove it.

Focused development checks:

```sh
python3 -m unittest discover -s codex -p 'test_*.py'
NOTIE_DRAWING_DIRECTORY="$(mktemp -d)" build/Notie.app/Contents/MacOS/Notie --test-drawing
```

To rebuild the app locally while reusing an existing transcription helper, set
`NOTIE_TRANSCRIBER_BINARY` to that helper's absolute path when running `scripts/build.sh`.
Release builds omit this variable and compile the universal helper normally.

### Notes and recording

1. Open `build/Notie.app` after building locally, or install the packaged release app from the DMG if you downloaded one from GitHub Releases.
2. Click the `✎` menu bar icon and choose **Settings → Default Note File**.
3. Press `⌘K` or click the `✎` menu bar icon and choose **New Note**.
4. Choose **Write to File**, **Apple Notes**, or **Apple Reminders** in the note window.
5. Type your note, paste a screenshot, or drag an image into the note window.
6. Press `⌘↩` or click **Save**.

Each saved note is appended to the selected file as a new Markdown bullet point.
Images are copied into a sibling `*-assets` folder and linked from the bullet.
Apple Notes entries are created through macOS automation and can include pasted or dragged images.
Apple Reminders entries are created in your default Reminders list after you grant Reminders access; pasted or dragged images are ignored because reminder items do not support them.

Before recording, choose **Settings → Recordings Folder** and select where Notie should save recordings. Choose **Record Audio** to capture system audio and microphone audio together. Choose **Record Screen** to capture your primary display (including the cursor), system audio, and microphone audio into one `screen-recording.mp4` file. When you stop, Notie mixes both audio sources into the MP4 and removes its temporary capture files; the session retains `meta.json`. You can transcribe that MP4 later with **Transcribe File…**. Choose **Stop Recording** or **Stop Screen Recording** when finished; Notie saves the session folder in a `recordings` folder inside the selected recordings folder. This setting is independent from the default Markdown file. macOS may ask for Microphone, Screen & System Audio Recording, and Screen Recording permission the first time you use these features. Recording requires macOS 14.2 or newer.

Choose **Transcribe File…** to transcribe an existing file without creating a recording. Notie accepts common audio formats macOS can decode, including M4A, MP3, WAV, AIFF, and CAF, plus common video containers including MP4, M4V, MOV, AVI, MKV, WebM, MPEG, and 3GP when macOS can decode their audio track. For video files, Notie extracts and transcribes the audio only; it does not analyze video frames. It never changes the selected file: it writes `<name>.transcript.md` and `<name>.transcript.json` beside it instead. If those names already exist, Notie creates matching numbered files such as `<name>.transcript-2.md` and `<name>.transcript-2.json`.

Transcription is started only when you choose **Transcribe File…** and runs entirely on-device using `transcribe-cpp` with the English-only Parakeet TDT 0.6B v2 Q4_K_M model. The first transcription downloads approximately 475 MB and caches it under `~/Library/Application Support/Notie/Models`; later transcriptions reuse the cached model and can work offline. Imported files are rendered as `audio`. If transcription fails, the original file remains available and the error is shown in Notie’s transcription log. Recording sessions are never transcribed automatically.

The menu keeps recording, transcription, and note actions at the top level. **Save Note** is enabled while the note window is open. **Open Folder** contains **Notes**, **Recordings**, and **Transcripts**; Notes reveals the default Markdown file in Finder. The **Settings** submenu contains the recording folder and default note file choices, plus **View Logs** for recording and transcription logs. The default file shortcut remains `⌘O`.
