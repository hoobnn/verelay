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

Verelay 是免费开源（MIT）的 macOS 实时语音翻译与双语字幕工具，可用于 iPhone 来电、视频会议和任意 App 的同声传译，仅支持 macOS 27 及以上的 Apple Silicon Mac。它同时采集指定应用的声音（在 Mac 上接听的 iPhone 来电、视频会议、浏览器、播放器）和麦克风，通过阿里云百炼的 Qwen 实时翻译模型（`qwen3.8-livetranslate-flash-realtime`）生成双向字幕，并可将译文语音播报。原声和译声分别输出到指定设备，音量独立调节。

典型场景：对方说英语，你看到中文字幕、听到中文译声；你说中文，对方听到英语译声。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/product/app-subtitles-dark.jpg">
  <img src="docs/assets/product/app-subtitles-light.jpg" alt="Verelay macOS 实时翻译界面：中英文双向字幕左右分栏显示">
</picture>

<sub>截图为 App 内置的示例字幕，并非真实通话，会随 GitHub 的深浅色主题切换。</sub>

## 使用场景

- 在 Mac 上接听 iPhone 来电（接力通话），双向实时翻译。
- 跨语言视频会议：采集会议软件的声音生成双语字幕；配合回环声卡，还可以将你的译声送入会议。
- 观看外语直播、视频和网课：仅采集浏览器或播放器，实时显示字幕。
- 纯转录：不翻译，按时间记录双方原话，可导出为 Markdown 或 Word。

## 功能

- 双向翻译：对方的话译成你的语言，你的话译成对方的语言，字幕按时间顺序交错显示在左右两栏。
- 支持 8 种语言：中文、英语、日语、韩语、法语、德语、西班牙语、俄语，两侧可分别选择。
- 转录模式：只记录原话，不翻译也不播报，两侧可选择同一种语言。
- 声音来源可选任意应用，浏览器等多进程应用会整体采集。默认来源为 `avconferenced`，即 Mac 接听 iPhone 来电时播放通话声音的系统进程。
- 采集范围可选：双向、仅对方（只采集应用声音）、仅自己（只采集麦克风）。
- 音频路由：「我听到」和「对方听到」分别指定输出设备，原声与译声音量均可在 0–200% 之间调节，并可开启「译声播放时自动压低原声」。
- 防回灌：麦克风与输出设备构成回环时禁止启动，并提示原因。
- 音色复刻：可使用说话人自己的音色播报译文。
- 聚合设备：麦克风可选择聚合设备或多声道声卡，所有声道都会被采集；聚合设备中包含回环设备时，同样会触发防回灌检查。
- 术语表：每行一条「原词 = 译词」，确保人名、产品名等专有名词译法一致。
- 节省用量：对方静音时暂停上传，麦克风长时间静音时也可选择暂停；使用百炼或豆包时，某一侧译声音量设为 0 只请求文字结果（Gemini 和 OpenAI 始终生成音频）。
- 会话历史：每次会话的字幕保存在本机（`~/Library/Application Support/com.ikuyu.livetranslate-bridge/Sessions`），可在「历史」页回看、搜索和删除，也可在「设置 › 通用」中关闭。
- 会话录音：在「设置 › 通用」中开启「同时保存录音」后，两侧的原声和播放的译声各保存为一个 `.m4a` 文件（原声 16 kHz、译声 24 kHz，单声道 AAC）。四个文件共用同一条时间轴，可叠加回放；在「历史」页点击波形按钮即可在访达中定位。该功能默认关闭，删除会话时录音一并删除。
- 导出：当前字幕或任意历史会话均可通过「文件 › 导出为文档…」（⇧⌘E）导出为 Markdown、纯文本或 Word（.docx）。
- 诊断面板：查看声音源进程状态和两侧电平，用样本离线回放测试翻译链路，清理异常退出后残留的聚合设备。
- 基于 SwiftUI 构建，中英文界面可随时切换，支持 Liquid Glass 和深浅色外观。

## 安装

需要 macOS 27 或更新版本，仅支持 Apple Silicon。

用 Homebrew 安装：

```bash
brew install --cask hoobnn/tap/verelay
```

也可以从 [GitHub Releases](https://github.com/hoobnn/verelay/releases/latest) 下载 DMG，安装包已签名并通过 Apple 公证。

### 更新

App 通过 [Sparkle](https://sparkle-project.org/) 自动检查新版本，发现后提示安装；也可以在应用菜单中选「检查更新…」手动检查，或在「设置 › 通用 › 更新」关闭自动检查。更新包经 EdDSA 签名校验后才会安装。1.0.0 还没有这项功能，需要手动更新一次（`brew upgrade --cask verelay` 或重新下载 DMG）。

### 从 LiveTranslate Bridge 升级

产品现已更名为 Verelay。应用继续使用原 bundle ID 与钥匙串服务名，因此设置、API Key、会话历史和录音继续可用。历史数据目录仍为 `~/Library/Application Support/com.ikuyu.livetranslate-bridge/Sessions`。旧版应用的更新入口保留兼容更新源。

Homebrew 用户先执行 `brew update`，再执行 `brew upgrade --cask verelay`；tap 会迁移旧包名。

## 首次使用

1. 在[阿里云百炼](https://bailian.console.aliyun.com/)（国内）或 [Alibaba Cloud Model Studio](https://modelstudio.console.alibabacloud.com/)（国际）获取 API Key 和业务空间 ID。
2. 打开设置（⌘,）填写这两项，凭据会保存在登录钥匙串中。在同一页的「接入区域」选择账号所属地域：华北2（北京）或新加坡。
3. 在「音频路由」中选择声音来源、麦克风和两侧的输出设备。
4. 回到字幕页，选择两种语言后点击「开始」。首次使用时，macOS 会请求系统音频录制和麦克风权限。

### 改用豆包同声传译

也可以改用火山引擎的[豆包同声传译 2.0](https://www.volcengine.com/docs/6561/1756902)（Seed LiveInterpret 2.0）：

1. 在[豆包语音控制台](https://console.volcengine.com/speech/app)开通「同声传译 2.0」。
2. 设置 › 翻译服务 中选中「豆包」，填写后点「使用此服务」。旧版控制台填 App ID 和 Access Token；新版控制台只填 API Key，App ID 留空。
3. 打开「克隆声音」后，译文用说话人自己的音色播放；关闭时使用填写的预置音色 ID（留空则用默认的多语种音色）。

豆包支持中文、英语、日语、法语、德语、西班牙语之间互译（其中一方须为中文或英语），不支持韩语和俄语。调试时可用环境变量 `DOUBAO_APP_ID`、`DOUBAO_ACCESS_TOKEN`（或 `DOUBAO_API_KEY`）、`DOUBAO_SPEAKER_ID` 覆盖钥匙串中的凭据。

### 改用 Gemini 4 Live Translate

也可以使用 Google 的 [Gemini 4 Live Translate](https://ai.google.dev/gemini-api/docs/models/gemini-4-live-translate)（`gemini-4-live-translate`），支持 Vertex AI ADC（默认）和 Gemini Developer API Key 两种认证方式：

1. **Vertex AI（本机 ADC，默认）**：在 Mac 上执行 `gcloud auth application-default login`，并在已启用计费的 Google Cloud 项目中开通 Vertex AI API（`aiplatform.googleapis.com`）。在 设置 › 翻译服务 中选中「Gemini」并点「使用此服务」，认证方式默认就是「Vertex AI · 本地 ADC」。项目 ID 优先读取设置里的填写值；留空时依次回退到 `GOOGLE_CLOUD_PROJECT` 和 ADC 文件里的 `quota_project_id`。
2. **Gemini Developer API Key**：把认证方式改为「Gemini Developer API · API Key」并填写 Google AI Studio 的密钥（保存在登录钥匙串）。注意：未绑定付费账单的 Gemini Developer API 免费层级请求可能会被 Google 用于产品改进。
3. 打开「用原说话人的音色播报」后，Gemini 会即时复刻说话人音色（无需预先训练）；关闭时使用填写的预置音色名（默认 `Fola`）。开启「原声已是目标语言时仍转述」后，说话人说出目标语言时也会复述，否则保持静音。

Gemini 支持菜单中的全部 8 种语言任意互译。与百炼和豆包不同，Gemini 服务端始终生成音频并在静音时持续按音频 token 计费——包括转录模式（本机直接丢弃译声）以及译声音量为 0 时。使用 Gemini 时建议在 设置 › 翻译 中开启「麦克风长时间静音时暂停上传」。调试时可用 `GEMINI_API_KEY` 临时覆盖认证方式（保留已保存的音色与回声设置，不会写回钥匙串）；在未填写设置项目 ID 时可用 `GOOGLE_CLOUD_PROJECT` 指定项目。

### 改用 OpenAI

也可以使用 OpenAI 的 [GPT-Realtime-Translate](https://developers.openai.com/api/docs/guides/realtime-translation)（`gpt-realtime-translate`）：在 设置 › 翻译服务 中选中「OpenAI」，填写 API Key 后点「使用此服务」。通过中转网关访问时再填接口地址，网关需支持 `/realtime/translations`。

支持菜单中的全部 8 种语言互译，译声自动贴近说话人的音色。不能指定音色，也不支持术语表。与 Gemini 一样，服务端始终生成音频，按音频时长计费，转录模式和译声音量为 0 时同样计费，建议在 设置 › 翻译 中开启「麦克风长时间静音时暂停上传」。调试时可用 `OPENAI_API_KEY`、`OPENAI_BASE_URL` 覆盖钥匙串中的凭据。

### AI 代聊

开启后，AI 会根据通话目标和参考资料，用对方的语言应答。默认使用豆包端到端实时语音，直接完成语音理解、回答和语音生成，无需另外配置 Chat 模型。当前集成支持中英通话，AI 回答字幕只显示所说语言；对方原话仍由翻译服务提供双语字幕。

1. 设置 › 翻译服务：填写已开通「端到端实时语音 3.0」权限的豆包语音 API Key，App ID 留空。同声传译也使用豆包时，把翻译服务切换为豆包。
2. 设置 › AI 代聊：选择「豆包端到端实时语音」。默认使用 Jupiter 音色，也可填写此服务支持的音色 ID；它与同传音色、声音复刻音色分别配置。
3. 在字幕页点「AI 代聊」，填写通话目标和参考资料，打开「本次会话由 AI 代聊」，然后开始会话。需要设置「对方听到」的输出设备（见下文）。

要使用本人声纹，可在同一设置页的训练区填写控制台已分配的 `S_…` 音色 ID，选择中文或英文录音（推荐 14–30 秒 WAV，最大 10 MB），上传训练并查询状态。成功后点「用于实时通话」，下次开始会话时使用该音色。训练使用 V3 API，API Key 还需开通音色服务和声音复刻权限。支持后付费自定义名称，但首次正式合成会产生槽位费用并锁定音色，应用不会自动激活。提交结果未知时先查询，不自动重训。当前账号的权限结果见[声纹训练验收记录](docs/doubao-realtime-voice-training-validation-2026-10-23.md)。

你随时开口或点「接管」就能介入，接管后你的话照常翻译成对方语言。点「交还给 AI」会短暂连接新语音会话，带入最近的完整对话和人工接管记录，再继续监听。通话中修改目标和资料，会在下一次交回 AI 时生效。人工译声和 AI 的音色可能不同。

也可切换到「Chat + 豆包 TTS」，选择模型平台（火山方舟、阿里云百炼、DeepSeek、MiniMax、OpenAI 或其他兼容 `chat/completions` 的服务），填写 API Key 并选择模型；各平台的 Key 分别保存。此模式提供 AI 回答的中文释义，并支持另行训练的声音复刻。真实服务无扬声器模拟测试见[实时语音验收报告](docs/doubao-realtime-integration-validation-2026-10-23.md)。

## 将译声送入会议或通话

需要一个回环声卡，比如 [BlackHole](https://existential.audio/blackhole/)：

1. 将「对方听到」的输出设为回环设备；
2. 在会议或通话软件中，将输入也设为该回环设备；
3. 本 App 的麦克风必须选择真实麦克风，否则会重新采集到自己的译声；
4. 想让对方只听到译文、听不到你的原声：把「对方听到」一侧的原声音量调到 0，并打开「克隆声音」，对方听到的就是用你音色说出的译文。

## 常见问题

**Zoom、腾讯会议、Teams 能用吗？**
可以。App 按应用采集声音，不依赖特定会议软件，在「声音源」中选择对应应用即可。iPhone 接力通话的声音由系统进程 `avconferenced` 播放，这也是默认声音源（实测记录见[接力通话音频实测](docs/findings.md)）。

**会录音吗？数据存在哪里？**
默认不录音。音频以流式方式发送到你选择的百炼、豆包、Google Gemini（Vertex AI / Developer API）或 OpenAI 服务；AI 代聊按所选模式调用豆包实时语音或配置的 Chat/TTS 服务。本机默认只保存字幕文字，可随时关闭或删除；只有手动开启「同时保存录音」后，才会在本机保存音频。

**译声延迟多少？**
比原话晚 1–3 秒，出现积压时会自动加速播放。

**收费吗？**
App 免费开源。翻译费用由你自己的百炼、豆包、Google Cloud / Gemini 或 OpenAI 账号按模型标准价格结算。静音时暂停上传可节省用量；使用百炼和豆包时只请求文字结果也能节省用量（Gemini 和 OpenAI 始终生成音频）。

**需要什么账号？能离线用吗？**
需要你自己的阿里云百炼、火山引擎豆包语音、Google Cloud（Vertex AI ADC）/ Gemini API 或 OpenAI 账号；设置里填写的 API Key 保存在登录钥匙串，Vertex AI 模式直接复用本机 gcloud ADC 文件刷新令牌。音频要发送到所选的云端服务做翻译，所以必须联网，不能离线使用。

**支持哪些语言？**
中文、英语、日语、韩语、法语、德语、西班牙语、俄语，两侧可分别选择。改用豆包同声传译时不支持韩语和俄语，且其中一方须为中文或英语。

**怎么卸载？数据在哪里？**
`brew uninstall --cask verelay`，或直接从「应用程序」删除。会话历史保存在 `~/Library/Application Support/com.ikuyu.livetranslate-bridge/Sessions`，可在 App 的「历史」页删除，或手动删除该目录；API Key 在登录钥匙串里。

**支持 Intel Mac 或旧版 macOS 吗？**
不支持。目前仅支持 macOS 27 及以上的 Apple Silicon Mac。

## 已知限制

- 未启用沙盒：系统会在沙盒中拒绝进程 tap 和聚合设备，因此无法上架 Mac App Store。
- 默认不保存音频：录音需在设置中手动开启。录制通话通常需要征得各方同意。
- 无回声消除：使用扬声器外放时，麦克风会同时采集到对方的声音和译声。佩戴耳机或输出到回环设备可避免此问题。
- 译声比原话晚 1–3 秒，积压时会加速。如不希望两者重叠，可将该侧原声音量调为 0。

## 从源码构建

需要 Xcode 27。

```bash
open Verelay.xcodeproj    # 在 Xcode 里运行
./scripts/build-app.sh                # 或在命令行构建未签名的 dist/Verelay.app
```

调试时可以用环境变量 `DASHSCOPE_API_KEY` / `DASHSCOPE_WORKSPACE_ID` 覆盖钥匙串里的凭据。

## 发布流程

推送到 main 或提交 PR 时，CI 只运行单元测试（`.github/workflows/ci.yml`）。推送 `v*` 标签会触发 `.github/workflows/release.yml`：先运行同一套测试，再构建、使用 Developer ID 签名并公证，最后发布 GitHub Release 并更新 Homebrew tap。标签中的版本号必须与工程中的 `MARKETING_VERSION` 一致。

应用内更新的 appcast 不进版本库：发布时 CI 用仓库 secret `SPARKLE_ED_PRIVATE_KEY` 给 zip 签名，随 Release 附上 `.zip.sparkle.json`；随后重新部署 GitHub Pages（`.github/workflows/pages.yml`），从全部 Release 生成 `https://hoobnn.github.io/verelay/appcast.xml`。删除某个 Release，它对应的更新条目也随之消失。

## 文档

- [更新日志](CHANGELOG.md)
- [接力通话音频实测](docs/findings.md)
- [采集链路重构](docs/audio-capture-2026-09-23.md) · [音频优化](docs/audio-optimization-2026-09-22.md) · [网络与上行优化](docs/network-audio-optimization-2026-09-28.md)
- [qwen3.8 协议对接](docs/qwen38-protocol-validation-2026-09-22.md) · [服务端分段关联](docs/server-segmentation-2026-09-22.md)

## 许可证

[MIT](LICENSE) © 2026 hoobnn。可自由使用、修改和分发，需保留版权声明。
