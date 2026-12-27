# Folio

A quiet Mac app for reading one good essay a day, thinking it through, and explaining it out loud.

![Cover](preview-cover.jpg)

## What it does

- **One essay a day.** A new one opens each morning after 4 am, once you have finished the last. A missed essay waits until you finish or skip it.
- **A shelf that fills itself.** Folio reads the public feeds of 39 publications, scores each essay on how well it argues, and adds up to three a day. You can switch sources off or add your own.
- **Practice.** Every essay ends with three thinking questions and a 90-second "explain it to a friend", with your pace and filler words.
- **Progress.** This week against last week, reading days, reading speed and speaking history.
- **Focus.** A 60-minute reading timer.

![Progress, with example numbers](preview-progress.jpg)

## Build and install

You need a Mac with macOS 14 or later and Apple's Command Line Tools (`xcode-select --install`). Xcode is not needed.

```bash
./build.sh
```

This makes `Folio.app` in this folder. Drag it to Applications. It is signed only for local use, so on another Mac you may have to approve it in System Settings, Privacy & Security.

## Optional: Gemini

Reading, practice and progress work without a key. With a Gemini key in Folio's Settings, you also get feedback on your answers, speaking coaching, briefs and an essay written for you each morning. The key is stored in the Mac's Keychain, never in this repository.

## Where things are

| Path | What it is |
|---|---|
| `web/index.html` | The whole interface and its logic |
| `web/input.css`, `web/tailwind.css` | Tailwind source and the compiled result |
| `Sources/main.swift` | The Mac app: window, saving, feeds, Keychain, speech, Gemini |
| `tools/css.mjs` | Rebuilds the CSS after a change to classes: `node tools/css.mjs <a project with tailwindcss 4 installed>` |
| `tools/icon.html` | Source of the app icon |

Your library is saved on your Mac in `~/Library/Application Support/Folio/library.json` and is not part of this repository. Essays belong to their authors and are fetched for personal reading.
