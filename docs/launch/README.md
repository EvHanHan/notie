# Notie beta launch kit

## Landing page

`index.html` is the static landing page published at **https://notie.spring-salmon.workers.dev/**. Open it locally or serve this directory with `python3 -m http.server 8080 --directory docs/launch`. It has no analytics, mailing-list service, or external fonts. Its download button links to the published beta release. The page uses a black-and-white theme. The page contains a text-only interactive demo: Command-K (or Control-K) opens a simulated capture window, and Command-Enter (or Control-Enter) appends a Markdown bullet to the on-page ideas.md preview. Buttons provide the same flow on touch devices. Notes remain only in page memory, are not uploaded or written to disk, and disappear on reload. Escape closes the editor while keeping an unsaved draft until reload.

## Hosting

The site is deployed as static assets to the Cloudflare Worker **notie**, in the **Spring Salmon** account. Cloudflare serves this static-only site at no charge under the current account configuration. The app download remains on GitHub Releases.

This is a **direct-upload deployment**; GitHub pushes do not automatically update the live site. To publish changes, open Cloudflare → Workers & Pages → notie → New deployment, and upload a folder containing only `index.html` and `assets/notie-duck.png` from this directory. Keep `assets/` nested beside `index.html`. The launch-kit README is not part of the published files. After deploying, check the icon, download link, and Command-K / Command-Enter demo at the public URL.

## Release

The existing Build Release workflow requires Apple credentials. **Build Unsigned Beta** does not.

- To test packaging without publishing: run **Build Unsigned Beta** manually from GitHub Actions. Its downloadable artifact contains a DMG and checksum.
- The first beta is published at tag `beta-v1.0.0`. To publish another beta, push a new `beta-v*` tag to a reviewed commit. The beta workflow builds the app and creates a public GitHub prerelease with `docs/BETA_RELEASE.md` as its description. It does not replace the latest stable release.
- Use a new beta tag for later releases. Update release notes and the landing-page download URL to match.
- A Git tag does not change the app's internal version; update `Resources/Info.plist` when that version needs to change.

Before inviting testers, install the downloaded DMG on a second Mac if possible. Verify capture to a disposable Markdown file, one Apple Notes/Reminders entry if used, and a short recording. Run transcription only on a non-sensitive sample and check that its first model download and output files are clear. Check both Intel and Apple Silicon before claiming both have been tested.

## 30-second demo to record

Use a clean desktop and disposable notes. Hide notifications and any private files.

1. Show Notie in the menu bar, then open New Note (0–5 seconds).
2. Type “An idea worth keeping” and save it to a Markdown file (5–12 seconds).
3. Open that file in Obsidian or another editor and show the saved bullet (12–20 seconds).
4. Return to Notie and show the destination options (20–25 seconds).
5. End on “Notie beta · macOS 14.2+” and the release page (25–30 seconds).

This is a recording plan; no demo video has been recorded yet.

## Invitation draft

I've been building Notie, a tiny Mac menu bar app for capturing ideas into Markdown, Apple Notes, or Reminders. I'm looking for a few early testers who can try installing it and saving a couple of notes.

It's an early beta for macOS 14.2+. It isn't notarized by Apple yet, so macOS may show an installation warning; the beta guide explains what to expect. No need to test every feature—I'd especially like to know whether the first capture feels quick and clear.

Download and installation guide: https://github.com/EvHanHan/notie/releases/tag/beta-v1.0.0
Feedback: https://github.com/EvHanHan/notie/issues/new?template=beta-feedback.yml

## First tester group

Invite 10–20 people who capture ideas frequently, including Markdown/Obsidian users and Apple Notes users. Ask whether they could install it, save a note, and find the result; ask what slowed them down and whether they used it again. Collect feedback before a broader announcement. Send invitations yourself; this kit does not contact anyone.
