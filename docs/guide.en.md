# Verelay User Guide

Detailed configuration for translation providers, AI agent, meeting audio routing, local data, and releases.

## Translation providers

Verelay supports four real-time translation providers. All API keys are stored in your macOS login keychain. You can inspect or switch providers anytime in Settings › Services, and use Test Connection to verify credentials before saving.

Verelay reuses credentials it has successfully read for the rest of the current run. Saving or clearing a key in Verelay updates the cache immediately. You can retry after denying access. If you edit an item in Keychain Access or another app, quit and reopen Verelay to reload it.

### Alibaba Cloud Model Studio / Bailian (default)

Uses Alibaba Cloud's Qwen real-time translation model (`qwen3.8-livetranslate-flash-realtime`).

1. Get an API key and workspace ID from [Alibaba Cloud Model Studio](https://modelstudio.console.alibabacloud.com/) (international) or [Bailian](https://bailian.console.aliyun.com/) (mainland China).
2. Open Settings (⌘,), select Model Studio under Services, and enter both fields.
3. On the same page, pick the region your account belongs to: Singapore or China North 2 (Beijing).

Supports all 8 languages, voice cloning, and glossary. Uploads pause during silence, and setting a side's translated voice volume to 0 requests text only to reduce usage. When debugging, `DASHSCOPE_API_KEY` and `DASHSCOPE_WORKSPACE_ID` override the keychain.

### Doubao Simultaneous Interpretation 2.0

Uses Volcengine's [Doubao Simultaneous Interpretation 2.0](https://www.volcengine.com/docs/6561/1756902) (Seed LiveInterpret 2.0).

1. Enable Simultaneous Interpretation 2.0 in the [Doubao Speech console](https://console.volcengine.com/speech/app).
2. In Settings › Services, select Doubao, fill in your credentials, and click Use This Service. The classic console gives an App ID and Access Token; the new console gives a single API key (leave App ID empty).
3. With "Use each speaker's voice" on in Settings › Audio, translations are spoken in each speaker's own voice; with it off, the preset voice ID entered here is used (leave empty for a default multilingual voice).

Doubao translates between Chinese, English, Japanese, French, German, and Spanish, with Chinese or English on one side; Korean and Russian aren't supported. The glossary is supported. Setting translated voice volume to 0 requests text only. When debugging, `DOUBAO_APP_ID`, `DOUBAO_ACCESS_TOKEN` (or `DOUBAO_API_KEY`), and `DOUBAO_SPEAKER_ID` override the keychain.

### Gemini 4 Live Translate

Uses Google's [Gemini 4 Live Translate](https://ai.google.dev/gemini-api/docs/models/gemini-4-live-translate) (`gemini-4-live-translate`), with Vertex AI local ADC (default) or a Gemini Developer API key:

1. **Vertex AI · Local ADC (default)**: run `gcloud auth application-default login` on your Mac and enable the Vertex AI API (`aiplatform.googleapis.com`) on a billing-enabled Google Cloud project. In Settings › Services, select Gemini and click Use This Service; Authentication defaults to "Vertex AI · Local ADC". Project ID prefers the value entered in Settings; when left empty, it falls back to `GOOGLE_CLOUD_PROJECT`, then the ADC file's `quota_project_id`.
2. **Gemini Developer API · API Key**: switch Authentication to "Gemini Developer API · API Key" and enter your key from Google AI Studio. Note that Gemini Developer API free-tier requests may be used by Google to improve products; use Vertex AI ADC or a paid tier for meetings.
3. With "Use each speaker's voice" on, Gemini replicates the speaker's voice natively without pre-enrollment; with it off, it speaks with the configured preset voice name (default `Fola`). Turning on "Echo speech already in target language" repeats speech already in the target language instead of staying silent.

Gemini covers every pair of the 8 languages and supports the glossary. It always generates audio and bills for it as long as audio is being uploaded, even in transcription mode or at zero translation volume. Turning on "Pause microphone upload during long silences" in Settings › Translation is recommended. For debugging, `GEMINI_API_KEY` temporarily overrides authentication at runtime (preserving saved voice and echo settings without writing back to the keychain), and `GOOGLE_CLOUD_PROJECT` supplies the project when Settings Project ID is empty.

### OpenAI

Uses OpenAI's [GPT-Realtime-Translate](https://developers.openai.com/api/docs/guides/realtime-translation) (`gpt-realtime-translate`): in Settings › Services, select OpenAI, enter your API key, and click Use This Service. Set a base URL only for a gateway, which must forward `/realtime/translations`.

Covers every pair of the 8 languages, and translated speech follows the speaker's voice. Preset voices and glossary aren't supported. Like Gemini, it always generates audio and bills by audio duration, even in transcription mode or at zero translation volume; turning on "Pause microphone upload during long silences" in Settings › Translation is recommended. When debugging, `OPENAI_API_KEY` and `OPENAI_BASE_URL` override the keychain.

## AI agent

When enabled, the AI answers in the other side's language using your goal and reference material. Doubao end-to-end realtime speech is the default backend: it understands speech, generates answers, and produces speech without a separate chat model. This mode currently supports Chinese–English calls. AI subtitles show the spoken language only; the translation service still provides bilingual subtitles for the caller.

### Setup

1. **Settings › Services**: enter a Doubao Speech API key with Realtime Speech Model access, leaving App ID empty. Click Use This Service if you also use Doubao for simultaneous interpretation.
2. **Settings › AI agent**: choose "Doubao end-to-end realtime speech". Jupiter is the default voice; you can enter another voice ID supported by this service (configured separately from interpretation and voice cloning).
3. **Subtitles**: open AI agent, enter the call goal and reference material, turn on "Let the AI hold this call", and start the session. Make sure "What others hear" has an output device selected in Settings › Audio (see below).

### Voice enrollment

To use your own voice, enter a console-allocated `S_…` voice ID in the training section of Settings › AI agent, select a Chinese or English recording (14–30 seconds of clear single-speaker audio recommended; WAV, MP3, M4A and similar formats, up to 10 MB), upload it, and query its status. Once ready, click "Use for realtime calls"; it takes effect on the next session.

V3 enrollment requires an API key with voice and Voice Cloning access. Postpaid custom voice names are supported, but first formal synthesis incurs a slot charge and locks the voice; the app never activates it automatically. Query an uncertain upload before retraining.

### Take over and hand back

Speak or press Take over to step in. Your speech continues to be translated. Taking over closes the AI voice session and keeps you in control across device changes. Unmute the translated output for the other side, then choose “Hand back to AI” to reconnect with recent exchanges from this call, manual takeover notes, and the latest goal and reference material. New calls start with an empty conversation.

### Chat + TTS mode

You can also switch the backend to "Chat + TTS" in Settings › AI agent, pick a platform (Volcengine Ark, Alibaba Model Studio, DeepSeek, MiniMax, OpenAI, or another OpenAI-compatible service), enter its API key, and choose a model; each platform keeps its own key. This mode provides a Chinese gloss for AI replies and supports separately trained voice clones. See the [AI agent technical notes](technical/ai-agent.md) (in Chinese).

## Audio routing and meetings

### Sending translated speech into a meeting or call

Install a loopback audio device such as [BlackHole](https://existential.audio/blackhole/):

1. In Settings › Audio, set the "What others hear" output device to the loopback device.
2. In the meeting or call app, set the microphone input to the same loopback device.
3. Keep a real microphone under "My microphone" in Verelay so it doesn't pick up its own translated voice (the feedback-loop guard blocks startup if a loop is detected).
4. To let the other side hear only the translation, set the original volume for "What others hear" to 0 and turn on "Use each speaker's voice".

### Speaking untranslated for a moment

With an output device chosen for "What others hear", hold ⌃⌥O (from any app) or the microphone button in the session bar to let the other side hear your own voice, without the delay of translation and speech synthesis. This works even if the original volume is 0. Change or turn off the shortcut in Settings › Audio.

- Speech during a hold stays out of the translation and subtitles. It is still recorded if recordings are on. If you hold both the shortcut and the button, release both to resume translation. Echo cancellation silences about 30 ms at each transition so the filter tail cannot cross into the other path.
- Translated speech still playing from before pauses, and continues when you let go.
- During an AI agent call, holding counts as taking over. Release all controls before clicking "Hand back to AI" to resume.

### Echo removal

When both sides are captured, Verelay takes the other side's voice and its translation back out of your microphone, so they are not translated again and sent back. It is on by default; turn off "Remove echo from the microphone" in Settings › Audio if you don't need it.

If Verelay says your microphone is too loud, lower the input volume in System Settings › Sound › Input. Distortion affects both recognition and echo removal.

### Audio sources and aggregate devices

- Capture any app; multi-process apps such as browsers are captured as a whole. The default source is `avconferenced`, the system process that plays Continuity call audio (see [Continuity call audio findings](technical/call-audio.md), in Chinese).
- Capture scope can be set to both sides, far end only (app audio), or me only (microphone).
- If one source fails to open during two-way capture, subtitles continue on the other side and the AI agent stops. If all selected sources fail to open, the session stops and the previous transcript remains available.
- Aggregate devices and multi-channel audio interfaces work as the microphone with all channels captured; loopback members still trigger the feedback-loop guard.

## History, recordings, and diagnostics

- **Glossary**: configure under Settings › Translation (one `term = translation` per line) to keep names and product terms consistent.
- **Session history** is saved locally in `~/Library/Application Support/com.ikuyu.livetranslate-bridge/Sessions`. Reread, search, and delete sessions on the History tab, or turn off saving in Settings › General. Turning it off stops new saves immediately and leaves existing history intact. Turning it back on applies to the next session. If a write fails, check free space and folder access, then click Retry in the window.
- **Session recordings** are off by default. Enable “Also save audio recordings” in Settings › General before starting a session. Turning off recording or history stops recording immediately. Turning it back on takes effect with the next session. Each side’s original speech and rendered translations are separate `.m4a` files on one timeline (mono AAC, 16 kHz originals, 24 kHz translations). Skipped speech that never played is excluded. Click the waveform button in History to reveal the files in Finder. Deleting the session removes its recordings.
- **Stop** releases audio devices immediately and normally waits up to two seconds for final text. With Gemini, a session that received audio can send up to seven seconds of trailing silence and wait up to eight seconds in total. A timeout notice means the last sentence may be incomplete.
- **Export**: export the current board or any saved session to Markdown, plain text, or Word (`.docx`) via File › Export as Document… (⇧⌘E).
- **Diagnostics** shows source processes and audio levels. If the selected microphone disconnects, the input meter waits for that device while the app meter continues. Translating a sample file uses your selected cloud service.

## Updates, migration, and releases

### In-app updates

Verelay checks for updates via [Sparkle](https://sparkle-project.org/) and verifies EdDSA signatures before installing. Check manually via Check for Updates… in the app menu, or disable automatic checks in Settings › General › Updates. Version 1.0.0 predates Sparkle and requires one manual update (`brew upgrade --cask verelay` or a fresh DMG).

### Upgrading from LiveTranslate Bridge

LiveTranslate Bridge was renamed to Verelay. The bundle identifier, keychain service names, and session history path (`~/Library/Application Support/com.ikuyu.livetranslate-bridge/Sessions`) remain unchanged, so settings, API keys, history, and recordings carry over automatically. Homebrew users can run `brew update && brew upgrade --cask verelay`.

### CI and release pipeline

Pushes to `main` and pull requests run unit tests (`.github/workflows/ci.yml`). Pushing a `v*` tag triggers `.github/workflows/release.yml`, which runs tests, builds, signs with Developer ID, notarizes, publishes a GitHub Release, and updates the Homebrew tap (the tag version must match `MARKETING_VERSION`). Release notes come from `docs/releases/<tag>.md`.

The Sparkle appcast isn't committed: CI signs each release zip with `SPARKLE_ED_PRIVATE_KEY`, attaches `.zip.sparkle.json`, and `.github/workflows/pages.yml` rebuilds `https://hoobnn.github.io/verelay/appcast.xml` from all Releases. After deleting a Release, run that workflow again to remove its entry.
