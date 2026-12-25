<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/Verelay-AppIcon-dark-256.png">
  <img src="docs/assets/Verelay-AppIcon-256.png" width="112" height="112" alt="Verelay 应用图标，一对引号围住两道高低错落的声波">
</picture>

# Verelay

macOS 实时语音翻译与双语字幕工具，适用于通话、会议和任意 App 的音频。

[![Release](https://img.shields.io/github/v/release/hoobnn/verelay?style=flat-square)](https://github.com/hoobnn/verelay/releases/latest)
[![CI](https://img.shields.io/github/actions/workflow/status/hoobnn/verelay/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/hoobnn/verelay/actions/workflows/ci.yml)
[![macOS](https://img.shields.io/badge/macOS-27%2B-black?style=flat-square&logo=apple)](https://www.apple.com/macos/)
[![License](https://img.shields.io/badge/license-MIT-green?style=flat-square)](LICENSE)

**简体中文** · [English](README.en.md)

</div>

Verelay 同时采集指定应用的声音（Mac 上接听的 iPhone 接力通话、会议软件、浏览器、播放器）和麦克风，通过云端实时翻译模型生成双向字幕并播报译声。原声与译声可分别输出到不同设备并独立调音——对方说英语，你看到中文字幕、听到中文译声；你说中文，对方听到英语译声。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/product/app-subtitles-dark.jpg">
  <img src="docs/assets/product/app-subtitles-light.jpg" alt="Verelay macOS 实时翻译界面：中英文双向字幕左右分栏显示">
</picture>

<sub>截图为 App 内置示例字幕，会随 GitHub 深浅色主题切换。</sub>

## 特性

- **双向实时翻译与纯转录**：支持中、英、日、韩、法、德、西、俄 8 种语言，左右分栏交错显示字幕；也可关闭翻译仅记录原话。
- **多翻译引擎**：支持阿里云百炼（Qwen）、豆包同声传译 2.0、Gemini 4 Live Translate、OpenAI GPT-Realtime-Translate。
- **任意应用采集与音频路由**：按应用采集（默认 `avconferenced`，即 iPhone 接力通话），「我听到」「对方听到」独立选设备、0–200% 调音、自动压低原声、防回灌保护。
- **AI 代聊**：根据通话目标和参考资料用对方语言自动应答，支持声纹训练，随时开口接管与交还 AI。
- **音色复刻与术语表**：可用说话人自己的音色播报译文，通过术语表统一专有名词译法。
- **本地记录与导出**：字幕默认存本机，支持搜索和导出为 Markdown / TXT / Word（`.docx`）；可选同步保存分轨 `.m4a` 录音。
- **原生体验与省量控制**：SwiftUI + Liquid Glass，中英文界面随时切换；支持静音暂停上传、诊断回放测试。

## 安装

需要 **macOS 27+** 与 **Apple Silicon**。

```bash
brew install --cask hoobnn/tap/verelay
```

也可以从 [GitHub Releases](https://github.com/hoobnn/verelay/releases/latest) 下载已签名公证的 DMG。内置 Sparkle 自动更新；从旧名 LiveTranslate Bridge 升级会自动保留设置、钥匙串凭据和历史记录。

## 快速开始

1. 打开设置（⌘,），在「翻译服务」选择服务并填写凭据（保存在登录钥匙串）。
2. 在「音频路由」选择声音来源、麦克风和两侧输出设备。
3. 回到字幕页，选择语言后点击「开始」（首次使用需授予系统音频录制和麦克风权限）。

### 支持的翻译服务

| 服务 | 模型 | 说明 |
| --- | --- | --- |
| 阿里云百炼（默认） | `qwen3.8-livetranslate-flash-realtime` | 8 语种、支持音色复刻与术语表；静音与零译声音量均省量 |
| 豆包同声传译 2.0 | Seed LiveInterpret 2.0 | 6 语种（不含韩/俄，一方须为中/英）、支持音色复刻；零音量省量 |
| Gemini 4 Live Translate | `gemini-4-live-translate` | 8 语种、支持 Vertex AI ADC 或 API Key、即时音色复刻；始终按音频计费 |
| OpenAI | `gpt-realtime-translate` | 8 语种、自动贴近原声、不支持术语表；始终按音频计费 |

各服务详细配置、AI 代聊、声纹训练、录音格式与调试环境变量见 [使用指南](docs/guide.md)。

### 将译声送入会议或通话

配合 [BlackHole](https://existential.audio/blackhole/) 等回环声卡即可把译声送入 Zoom、腾讯会议、Teams 或通话：

1. 将「对方听到」输出设为回环设备，并在会议软件中把输入设为同一回环设备；
2. Verelay 的麦克风保持选择真实麦克风，避免回灌；
3. 将「对方听到」的原声音量调为 0 并开启「克隆声音」，对方即可只听到用你音色说出的译文。

## 常见问题与限制

- **费用与隐私**：App 免费开源，翻译费用由你自己的云端账号按标准价格结算，需联网使用。默认只在本机保存字幕，不录音（录音需手动开启，通话录音请先征得各方同意）。
- **延迟与回声**：译声比原话晚 1–3 秒，积压时会自动加速；无回声消除，外放会串音，建议佩戴耳机或输出到回环设备。
- **未上架 Mac App Store**：采集进程音频与聚合设备无法在沙盒中运行。
- **卸载与数据位置**：执行 `brew uninstall --cask verelay` 或直接移出应用程序。会话历史在 `~/Library/Application Support/com.ikuyu.livetranslate-bridge/Sessions`，API Key 在登录钥匙串。

## 从源码构建

需要 Xcode 27：

```bash
open Verelay.xcodeproj     # 在 Xcode 中运行
./scripts/build-app.sh     # 命令行构建未签名的 dist/Verelay.app
```

推送 `v*` 标签会自动触发测试、签名公证、GitHub Release、Homebrew tap 与 Sparkle appcast 更新，详见 [使用指南](docs/guide.md#更新迁移与发布流程)。

## 文档

- [使用指南](docs/guide.md)（翻译服务配置、AI 代聊、音频路由、环境变量）
- [更新日志](CHANGELOG.md)
- 技术记录：[接力通话实测](docs/findings.md) · [采集链路重构](docs/audio-capture-2026-09-23.md) · [音频优化](docs/audio-optimization-2026-09-22.md) · [网络与上行优化](docs/network-audio-optimization-2026-09-28.md) · [qwen3.8 协议](docs/qwen38-protocol-validation-2026-09-22.md) · [服务端分段](docs/server-segmentation-2026-09-22.md)

## 许可证

[MIT](LICENSE) © 2026 hoobnn
