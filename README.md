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

Verelay 同时采集指定应用的声音（在 Mac 上接听的 iPhone 来电、会议软件、浏览器、播放器）和麦克风，通过云端实时翻译服务生成双向字幕并播报译文。原声和译声可以分别输出到不同设备，音量独立调节——对方说英语，你看到中文字幕、听到中文译声；你说中文，对方听到英语译声。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/product/app-subtitles-dark.jpg">
  <img src="docs/assets/product/app-subtitles-light.jpg" alt="Verelay macOS 实时翻译界面：中英文双向字幕左右分栏显示">
</picture>

<sub>截图为 App 内置示例字幕，会随 GitHub 深浅色主题切换。</sub>

## 特性

- **双向实时翻译与纯转录**：支持中文、英语、日语、韩语、法语、德语、西班牙语、俄语，字幕按时间顺序显示在左右两栏；也可关闭翻译，只记录原话。
- **可选多家翻译服务**：支持阿里云百炼（Qwen）、豆包同声传译 2.0、Gemini 4 Live Translate 和 OpenAI GPT-Realtime-Translate。
- **采集任意应用与独立路由**：可采集任意应用的声音（默认 `avconferenced`，即 Mac 接听 iPhone 来电的系统进程），「我听到」和「对方听到」分别指定输出设备并独立调音，播报译声时可自动压低原声，形成回环时自动拦截。
- **AI 代聊**：根据通话目标和参考资料用对方语言自动应答，支持训练本人声纹，随时开口接管或交还 AI。
- **声音克隆与术语表**：可开启「用原说话人的音色播报」让译文贴近说话人原声，也能通过术语表统一专有名词的译法。
- **本地记录与导出**：字幕默认保存在本机，可回看、搜索，或导出为 Markdown、纯文本和 Word（`.docx`）；需要时也可开启「同时保存录音」，将双方原声与译声分别保存为 `.m4a`。
- **原生界面与用量控制**：基于 SwiftUI 构建，支持 Liquid Glass 和中英文切换；静音时可自动暂停上传以减少消耗，并内置诊断回放工具。

## 安装

需要 **macOS 27+** 与 **Apple Silicon**。

```bash
brew install --cask hoobnn/tap/verelay
```

也可以从 [GitHub Releases](https://github.com/hoobnn/verelay/releases/latest) 下载已签名公证的 DMG。内置 Sparkle 自动更新；从旧名 LiveTranslate Bridge 升级会自动保留设置、钥匙串凭据和历史记录。

## 快速开始

1. 打开设置（⌘,），在「翻译服务」中选择服务并填写凭据（保存在登录钥匙串）。
2. 在「音频」中选择声音源、麦克风和两侧的输出设备。首次打开「音频」时，macOS 可能会请求系统音频录制权限，用于识别正在发声的应用。
3. 回到字幕页，选择语言后点击「开始」（首次使用需授予麦克风权限；如尚未授予系统音频录制权限，也会在此时请求）。

### 支持的翻译服务

| 服务 | 模型 | 支持语言 | 特点 |
| --- | --- | --- | --- |
| 阿里云百炼（默认） | `qwen3.8-livetranslate-flash-realtime` | 全部 8 种 | 支持声音克隆和术语表；静音不上传，译声音量调为 0 时只返回文字 |
| 豆包同声传译 2.0 | Seed LiveInterpret 2.0 | 6 种（不含韩语、俄语，且一方须为中文或英语） | 支持声音克隆；译声音量调为 0 时只返回文字 |
| Gemini 4 Live Translate | `gemini-4-live-translate` | 全部 8 种 | 支持 Vertex AI ADC 或 API Key，即时克隆说话人声音；仅看字幕也会按音频计费 |
| OpenAI | `gpt-realtime-translate` | 全部 8 种 | 译声自动贴近原说话人声音，不支持术语表；仅看字幕也会按音频计费 |

各服务详细配置、AI 代聊、声纹训练、录音格式与调试环境变量见 [使用指南](docs/guide.md)。

### 将译声送入会议或通话

配合 [BlackHole](https://existential.audio/blackhole/) 等回环声卡，就能把译声送进 Zoom、腾讯会议、Teams 或通话：

1. 将「对方听到」的输出设为回环设备，再把会议软件的麦克风设为同一个回环设备。
2. Verelay 的麦克风保持选择真实麦克风，防止录进自己的译声。
3. 把「对方听到」的原声音量调为 0 并开启「用原说话人的音色播报」，对方就只会听到用你声音说出的译文。

## 常见问题与限制

- **费用与隐私**：App 免费开源，翻译费用由你自己的云端账号按标准价格结算，需要联网使用。默认只在本机保存字幕，不录音（录音需在设置中手动开启，录制通话请先征得各方同意）。
- **延迟与回声**：译声比原话晚 1–3 秒，积压时会自动加速；双向使用时会自动消除麦克风录到的对方声音（含有线耳麦的线间串音）；扬声器外放时仍建议戴耳机，效果更稳定。
- **未上架 Mac App Store**：采集其他应用的声音和使用聚合设备无法在沙盒中运行。
- **卸载与数据位置**：运行 `brew uninstall --cask verelay` 或直接移出「应用程序」。会话历史保存在 `~/Library/Application Support/com.ikuyu.livetranslate-bridge/Sessions`，API Key 保存在登录钥匙串。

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
