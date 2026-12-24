<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/Verelay-AppIcon-dark-256.png">
  <img src="docs/assets/Verelay-AppIcon-256.png" width="112" height="112" alt="Verelay app icon, two offset waveform bars framed by quotation marks">
</picture>

# Verelay

Live speech translation and bilingual subtitles for macOS. Calls, meetings, anything playing in a browser — translated while you listen.

[![Release](https://img.shields.io/github/v/release/hoobnn/verelay?style=flat-square)](https://github.com/hoobnn/verelay/releases/latest)
[![CI](https://img.shields.io/github/actions/workflow/status/hoobnn/verelay/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/hoobnn/verelay/actions/workflows/ci.yml)
[![macOS](https://img.shields.io/badge/macOS-27%2B-black?style=flat-square&logo=apple)](https://www.apple.com/macos/)
[![License](https://img.shields.io/badge/license-MIT-green?style=flat-square)](LICENSE)

[简体中文](README.md) · **English**

</div>

Verelay is a free, open-source (MIT) macOS app for real-time speech translation and bilingual subtitles. Use it to translate iPhone calls, video meetings and any app's audio live; it needs macOS 27 or later on Apple Silicon. It captures one app's audio (an iPhone call answered on your Mac, a video meeting, a browser, a media player) along with your microphone, sends both to Alibaba Cloud's Qwen real-time translation model (`qwen3.8-livetranslate-flash-realtime`), and gives you subtitles in both directions, plus spoken translations if you want them. Original and translated audio go to the output devices you pick, each at its own volume.

For example: the other person speaks English, you read and hear Chinese; you speak Chinese, they hear English.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/product/app-subtitles-dark.jpg">
  <img src="docs/assets/product/app-subtitles-light.jpg" alt="Verelay macOS live translation window with Chinese and English two-way subtitles in side-by-side columns">
</picture>

<sub>This is the app's built-in sample subtitle preview, not a real call. It follows GitHub's light/dark theme.</sub>

## What it's for

- iPhone calls on your Mac (Continuity): translate what the caller says, and translate your replies for them.
- Meetings across languages: capture the meeting app for bilingual captions. Add a loopback audio device and your translated voice can go into the meeting too.
- Foreign-language streams, videos and lectures: capture just the browser or player and read along.
- Plain transcription: no translation, just a timestamped record of both sides that you can export to Markdown or Word.

## Features

- Two-way translation. Their speech goes into your language, yours into theirs, and subtitles are interleaved by time in two columns.
- 8 languages: Chinese, English, Japanese, Korean, French, German, Spanish and Russian, picked separately for each side.
- Transcription mode records the original speech only, with no translation or spoken output. Both sides can use the same language.
- Capture any app; multi-process apps like browsers are captured as a whole. The default source is `avconferenced`, the system process that plays Continuity call audio.
- Capture scope: both sides, far end only (app audio), or me only (microphone).
- Audio routing: separate output devices for "What I hear" and "What others hear", independent 0–200% volumes for original and translated audio, and optional ducking of the original while the translation plays.
- Feedback-loop guard: if the microphone and an output form a loop, the app won't start and tells you why.
- Voice cloning: optionally speak translations in each speaker's own voice.
- Aggregate devices: an aggregate device or multi-channel interface works as the microphone, and every channel is captured. Loopback members still trigger the feedback-loop guard.
- Glossary: one `term = translation` per line, so names and product terms come out the same every time.
- Lower usage: uploads pause while the far end is silent, and optionally during long microphone silence. On Model Studio and Doubao, setting a side's translated volume to 0 requests text only (Gemini and OpenAI always generate audio).
- Session history: each session's subtitles are saved locally (`~/Library/Application Support/com.ikuyu.livetranslate-bridge/Sessions`) and can be reread, searched and deleted on the History tab. Turn it off in Settings › General.
- Session recordings: turn on "Also save audio recordings" in Settings › General and each side's original voice and the translated speech played for it are kept as separate `.m4a` files (mono AAC, 16 kHz originals, 24 kHz translations) on one shared timeline, so they can be laid over each other; the waveform button on the History tab shows it in Finder. Off by default; deleting a session deletes its recordings too.
- Export the current board or any saved session to Markdown, plain text or Word (.docx) from File › Export as Document… (⇧⌘E).
- Diagnostics: check the source process and both sides' levels, replay samples offline to test the translation pipeline, and clean up aggregate devices left behind by a crash.
- SwiftUI interface in Chinese or English (switchable on the fly), with Liquid Glass and light/dark appearances.

## Install

Requires macOS 27 or later on Apple Silicon.

With Homebrew:

```bash
brew install --cask hoobnn/tap/verelay
```

Or download the DMG from [GitHub Releases](https://github.com/hoobnn/verelay/releases/latest). It's signed and notarized by Apple.

### Updating

The app checks for new versions with [Sparkle](https://sparkle-project.org/) and offers to install them. You can also check by hand with Check for Updates… in the app menu, or turn automatic checks off in Settings › General › Updates. Updates are installed only after their EdDSA signature is verified. 1.0.0 predates this, so update it once by hand (`brew upgrade --cask verelay` or a fresh DMG).

### Upgrading from LiveTranslate Bridge

The app is now called Verelay. Its bundle identifier and keychain service names stay the same, so existing settings, API keys, session history and recordings remain available. The history directory is still `~/Library/Application Support/com.ikuyu.livetranslate-bridge/Sessions`. The old update feed remains available for existing installations.

Homebrew users can run `brew update` followed by `brew upgrade --cask verelay`; the tap migrates the old cask name.

## First run

1. Get an API key and workspace ID from [Alibaba Cloud Model Studio](https://modelstudio.console.alibabacloud.com/) (international) or [Bailian](https://bailian.console.aliyun.com/) (mainland China).
2. Open Settings (⌘,) and enter both; they're stored in your login keychain. On the same page, pick the region your account belongs to: Singapore or China North 2 (Beijing).
3. In Audio Routing, choose the audio source, the microphone and the output devices for both sides.
4. Go back to Subtitles, pick the two languages and click Start. The first time, macOS asks for system audio recording and microphone access.

### Using Doubao simultaneous interpretation instead

You can switch to Volcengine's [Doubao Simultaneous Interpretation 2.0](https://www.volcengine.com/docs/6561/1756902) (Seed LiveInterpret 2.0):

1. Enable Simultaneous Interpretation 2.0 in the [Doubao Speech console](https://console.volcengine.com/speech/app).
2. In Settings › Services, select Doubao, fill it in and click Use This Service. The classic console gives an App ID and Access Token; the new console gives a single API key, so leave App ID empty.
3. With voice cloning on, translations are spoken in each speaker's own voice; with it off, the preset voice ID you enter is used (empty uses a default multilingual voice).

Doubao translates between Chinese, English, Japanese, French, German and Spanish, with Chinese or English on one side; Korean and Russian aren't supported. When debugging, `DOUBAO_APP_ID`, `DOUBAO_ACCESS_TOKEN` (or `DOUBAO_API_KEY`) and `DOUBAO_SPEAKER_ID` override the keychain.

### Switching to Gemini 4 Live Translate

You can also use Google's [Gemini 4 Live Translate](https://ai.google.dev/gemini-api/docs/models/gemini-4-live-translate) (`gemini-4-live-translate`) with Vertex AI ADC (default) or a Gemini Developer API key:

1. **Vertex AI (ADC, default)**: run `gcloud auth application-default login` on your Mac and enable the Vertex AI API (`aiplatform.googleapis.com`) on a billing-enabled Google Cloud project. In Settings › Services, select Gemini and click Use This Service; Authentication defaults to "Vertex AI · Local ADC". Project ID prefers the value entered in Settings; when left empty, it falls back to `GOOGLE_CLOUD_PROJECT`, then the ADC file's `quota_project_id`.
2. **Gemini Developer API Key**: set Authentication to "Gemini Developer API · API Key" and enter your key from Google AI Studio (stored in the login keychain). Note that Gemini Developer API free-tier requests may be used by Google to improve products unless linked to a paid billing account.
3. With "Use each speaker's voice" on, Gemini replicates the speaker's voice natively without pre-enrollment; with it off, it speaks with the configured preset voice (default `Fola`). Turning on "Echo speech already in target language" repeats speech already in the target language instead of staying silent.

Gemini covers all 8 languages in the menu and every pair. Unlike Model Studio and Doubao, Gemini always generates audio server-side and bills continuous audio tokens during silence — even in transcription mode (where returned audio is discarded locally) or when translation volume is 0. Enabling "Pause microphone upload during long silences" in Settings › Translation is recommended when using Gemini. For debugging, `GEMINI_API_KEY` temporarily overrides the authentication mode at runtime (preserving saved voice and echo preferences without writing back to the keychain), and `GOOGLE_CLOUD_PROJECT` supplies the project when Settings Project ID is empty.

### Switching to OpenAI

You can also use OpenAI's [GPT-Realtime-Translate](https://developers.openai.com/api/docs/guides/realtime-translation) (`gpt-realtime-translate`): in Settings › Services, select OpenAI, enter your API key and click Use This Service. Set a base URL only for a gateway, which must forward `/realtime/translations`.

It covers every pair of the 8 languages in the menu, and translated speech follows the speaker's voice. You can't choose a voice, and the glossary isn't supported. Like Gemini, it always generates audio and bills by audio duration, including in transcription mode and at zero translation volume, so turning on "Pause microphone upload during long silences" in Settings › Translation is recommended. When debugging, `OPENAI_API_KEY` and `OPENAI_BASE_URL` override the keychain.

### AI agent

The AI answers in the other side's language using your goal and reference material. Doubao end-to-end realtime speech is the default: it understands speech, generates answers and produces speech without a separate chat model. This integration currently supports Chinese–English calls. AI subtitles show the spoken language only; the translation service still provides bilingual subtitles for the caller.

1. Settings › Services: enter a Doubao Speech API key with End-to-end Realtime Speech 3.0 access, leaving App ID empty. Select Doubao as the translation service too if you use it for simultaneous interpretation.
2. Settings › AI agent: select Doubao end-to-end realtime speech. Jupiter is the default voice; you can enter another voice ID supported by this service. Its voice is configured separately from interpretation and voice cloning.
3. On the board, open AI agent, write the goal and the material, turn on "Let the AI hold this call", and start the session. A "What others hear" output device is required (see below).

To use your own voice, enter a console-allocated `S_…` voice ID in the training section on the same settings page, select a Chinese or English recording (14–30 seconds of WAV recommended, up to 10 MB), upload it and query its status. Once ready, explicitly apply it to realtime calls; it takes effect on the next session. V3 enrollment works with an API key that has voice and voice-cloning access. Postpaid custom names are also supported, but first formal synthesis incurs a slot charge and locks the voice; the app never activates it automatically. An uncertain upload must be queried before retraining. See the [voice training validation record](docs/doubao-realtime-voice-training-validation-2026-10-23.md) for this account's permission results.

Speak or press Take Over to step in; your words continue to be translated. Hand Back briefly connects a fresh speech session with recent complete conversation pairs and the manual takeover notes, then resumes listening. Goal and material edits made during a call apply on the next handback. The AI and translated human speech may use different voices.

The Chat + Doubao TTS option remains available: pick a platform (Volcengine Ark, Alibaba Model Studio, DeepSeek, MiniMax, OpenAI, or any other `chat/completions` service), enter its API key and choose a model. Each platform keeps its own key. It provides a Chinese gloss for AI replies and supports separately trained voice clones. See the [realtime speech validation report](docs/doubao-realtime-integration-validation-2026-10-23.md) for real-service simulation with no speaker playback.

## Sending translated speech into a meeting or call

You need a loopback audio device such as [BlackHole](https://existential.audio/blackhole/):

1. Set the "What others hear" output to the loopback device.
2. In the meeting or call app, set the input to the same loopback device.
3. Keep a real microphone as Verelay's input. Otherwise the app picks up its own translated voice.
4. To have the other side hear only the translation and never your original voice, set the original volume for "What others hear" to 0 and turn on voice cloning: they hear the translation in your voice.

## FAQ

**Does it work with Zoom, Teams, Google Meet and so on?**
Yes. Audio is captured per app, not through any meeting-app integration, so just pick the meeting app (or the browser it runs in) as the source. Continuity calls are played by the system process `avconferenced`, which is the default source (see the [call audio findings](docs/findings.md), in Chinese).

**Does it record calls? Where does my data go?**
Not by default. Audio is streamed to your selected Model Studio, Doubao, Google Gemini (Vertex AI / Developer API), or OpenAI service. The AI agent uses Doubao realtime speech or your configured Chat/TTS services, depending on the mode. By default only subtitle text stays on your Mac, and you can turn that off or delete it anytime. Audio is saved locally only if you turn on "Also save audio recordings".

**How much delay is there?**
Translated speech is 1–3 seconds behind the original and speeds up when it falls behind.

**Is it free?**
The app is free and open source. Translation is billed to your own Model Studio, Doubao, Google Cloud / Gemini, or OpenAI account at the model's standard rates. Pausing on silence reduces usage; requesting text only also cuts usage on Model Studio and Doubao (Gemini and OpenAI always generate audio).

**Which account do I need? Does it work offline?**
You need your own Alibaba Cloud Model Studio, Volcengine Doubao Speech, Google Cloud (Vertex AI ADC) / Gemini API, or OpenAI account; API keys entered in Settings are kept in your login keychain, while Vertex AI ADC refreshes tokens directly from your local gcloud ADC file. Audio is sent to the selected cloud service for translation, so an internet connection is required and offline use isn't possible.

**Which languages are supported?**
Chinese, English, Japanese, Korean, French, German, Spanish and Russian, picked separately for each side. With Doubao simultaneous interpretation, Korean and Russian are not supported, and one side must be Chinese or English.

**How do I uninstall it? Where is my data?**
`brew uninstall --cask verelay`, or delete the app from Applications. Session history lives in `~/Library/Application Support/com.ikuyu.livetranslate-bridge/Sessions`; delete it from the History page or remove that folder by hand. API keys are in your login keychain.

**Intel Macs or older macOS?**
No. It needs macOS 27 or later and only ships for Apple Silicon.

## Known limitations

- Not sandboxed: the sandbox rejects process taps and aggregate devices, so it can't go on the Mac App Store.
- No audio saved by default: recordings must be turned on in Settings. Recording a call usually needs everyone's consent.
- No echo cancellation: on speakers, the microphone picks up the other side and the translated voice. Headphones or a loopback output avoid this.
- Translated speech trails the original by 1–3 seconds and speeds up when it falls behind. If you don't want the two to overlap, set that side's original volume to 0.

## Build from source

Requires Xcode 27.

```bash
open Verelay.xcodeproj    # run from Xcode
./scripts/build-app.sh                # or build an unsigned dist/Verelay.app from the command line
```

When debugging, the environment variables `DASHSCOPE_API_KEY` / `DASHSCOPE_WORKSPACE_ID` override the credentials in the keychain.

## Releases

Pushes to main and pull requests only run unit tests (`.github/workflows/ci.yml`). Pushing a `v*` tag runs `.github/workflows/release.yml`: the same tests, then build, Developer ID signing, notarization, the GitHub Release and a Homebrew tap update. The tag version has to match `MARKETING_VERSION` in the project.

The appcast for in-app updates isn't committed. During a release CI signs the zip with the repository secret `SPARKLE_ED_PRIVATE_KEY` and attaches a `.zip.sparkle.json` to the Release, then redeploys GitHub Pages (`.github/workflows/pages.yml`), which builds `https://hoobnn.github.io/verelay/appcast.xml` from all Releases. Deleting a Release removes its entry too.

## Docs

The design notes are in Chinese.

- [Changelog](CHANGELOG.md)
- [Continuity call audio findings](docs/findings.md)
- [Capture pipeline rework](docs/audio-capture-2026-09-23.md) · [Audio optimization](docs/audio-optimization-2026-09-22.md) · [Network and uplink optimization](docs/network-audio-optimization-2026-09-28.md)
- [qwen3.8 protocol integration](docs/qwen38-protocol-validation-2026-09-22.md) · [Server-side segmentation](docs/server-segmentation-2026-09-22.md)

## License

[MIT](LICENSE) © 2026 hoobnn. Free to use, modify and distribute, provided the copyright notice is kept.
