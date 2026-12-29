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

Verelay captures any app's audio (iPhone Continuity calls, video meetings, browsers, media players) alongside your microphone, streams both to a real-time cloud translation model, and delivers two-way subtitles plus spoken translations. Original and translated audio route to separate output devices with independent volume — they speak English, you read and hear Chinese; you speak Chinese, they hear English.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/product/app-subtitles-dark.jpg">
  <img src="docs/assets/product/app-subtitles-light.jpg" alt="Verelay macOS live translation window with Chinese and English two-way subtitles in side-by-side columns">
</picture>

<sub>Built-in sample subtitle preview; follows GitHub's light/dark theme.</sub>

## Features

- **Two-way live translation & transcription**: 8 languages (Chinese, English, Japanese, Korean, French, German, Spanish, Russian) in side-by-side columns, or plain transcription mode without translation.
- **Multiple providers**: Alibaba Cloud Model Studio (Qwen), Doubao Simultaneous Interpretation 2.0, Gemini 4 Live Translate, and OpenAI GPT-Realtime-Translate.
- **Per-app capture & audio routing**: capture any app (defaults to `avconferenced` for Continuity calls), separate outputs for "What I hear" and "What others hear", 0–200% independent volumes, auto-ducking, and feedback-loop guard.
- **AI agent**: responds in the other side's language based on your call goal and reference material, with optional voice enrollment and instant takeover/handback.
- **Voice cloning & glossary**: speak translations in each speaker's own voice and keep names or product terms consistent via glossary.
- **Local history & export**: subtitles stay local with search and export to Markdown, plain text, or Word (`.docx`); optional multi-track `.m4a` recording.
- **Native macOS experience**: SwiftUI with Liquid Glass, switchable Chinese/English UI, silence-pause upload, and offline diagnostics replay.

## Install

Requires **macOS 27+** on **Apple Silicon**.

```bash
brew install --cask hoobnn/tap/verelay
```

Or download the signed and notarized DMG from [GitHub Releases](https://github.com/hoobnn/verelay/releases/latest). In-app updates are powered by Sparkle; upgrading from LiveTranslate Bridge keeps existing settings, keychain keys, and history.

## Quick start

1. Open Settings (⌘,), pick a provider under Services, and enter your credentials (stored in your login keychain).
2. In Audio, select the audio source, microphone, and output devices for both sides. macOS may ask for system audio recording access the first time you open Audio, which Verelay uses to show which apps are making sound.
3. Back on Subtitles, choose the languages and click Start (macOS prompts for microphone access on first run, and for system audio recording access if not yet granted).

### Supported translation providers

| Provider | Model | Languages | Notes |
| --- | --- | --- | --- |
| Model Studio / Bailian (default) | `qwen3.8-livetranslate-flash-realtime` | All 8 | Voice cloning & glossary; pauses on silence, text-only when translation volume is 0 |
| Doubao 2.0 | Seed LiveInterpret 2.0 | 6 (no Korean or Russian; one side must be Chinese or English) | Voice cloning; text-only when translation volume is 0 |
| Gemini 4 Live Translate | `gemini-4-live-translate` | All 8 | Vertex AI ADC or API key, native voice cloning; bills audio even for subtitles only |
| OpenAI | `gpt-realtime-translate` | All 8 | Matches the speaker's voice, no glossary; bills audio even for subtitles only |

See the [User Guide](docs/guide.en.md) for provider setup, AI agent, voice enrollment, recording formats, and debug environment variables.

### Sending translated speech into a meeting or call

Use a loopback device such as [BlackHole](https://existential.audio/blackhole/) with Zoom, Teams, Google Meet, or calls:

1. Set "What others hear" output to the loopback device, and select the same device as your meeting app's microphone.
2. Keep a real microphone as Verelay's input to avoid feedback loops.
3. Set "What others hear" original volume to 0 and turn on "Use each speaker's voice" so the other side hears only the translation in your voice.

## FAQ & limitations

- **Pricing & privacy**: free and open source; translation is billed to your own cloud account and requires an internet connection. Only subtitle text is saved locally by default; audio recording is off unless manually enabled (check local consent laws before recording calls).
- **Latency & echo**: translated speech trails by 1–3 seconds and speeds up if it falls behind. In two-way sessions the other side's voice is removed from your microphone, including crosstalk in wired headsets; headphones still give steadier results than speakers.
- **Not on the Mac App Store**: process audio taps and aggregate devices are disallowed in the sandbox.
- **Uninstall & data**: run `brew uninstall --cask verelay` or remove the app from Applications. Session history lives in `~/Library/Application Support/com.ikuyu.livetranslate-bridge/Sessions`; API keys live in your login keychain.

## Build from source

Requires Xcode 27:

```bash
open Verelay.xcodeproj     # run from Xcode
./scripts/build-app.sh     # build an unsigned dist/Verelay.app from CLI
```

Pushing a `v*` tag runs tests, signs and notarizes the build, publishes a GitHub Release, and updates the Homebrew tap and Sparkle appcast. See the [User Guide](docs/guide.en.md#updates-migration-and-releases).

## Docs

- [User Guide](docs/guide.en.md) (providers, AI agent, audio routing, env vars)
- [Changelog](CHANGELOG.md)
- Design notes (in Chinese): [Continuity call findings](docs/findings.md) · [Capture rework](docs/audio-capture-2026-09-23.md) · [Audio optimization](docs/audio-optimization-2026-09-22.md) · [Network & uplink](docs/network-audio-optimization-2026-09-28.md) · [qwen3.8 protocol](docs/qwen38-protocol-validation-2026-09-22.md) · [Segmentation](docs/server-segmentation-2026-09-22.md)

## License

[MIT](LICENSE) © 2026 hoobnn
