# Verelay 使用指南

本文档补充各翻译服务的详细配置、AI 代聊、会议音频路由、本地数据管理与维护说明。

## 翻译服务配置

Verelay 支持四家实时翻译服务，所有 API Key 均保存在 macOS 登录钥匙串中。在「设置 › 翻译服务」中可随时切换。

### 阿里云百炼（默认）

使用 Qwen 实时翻译模型（`qwen3.8-livetranslate-flash-realtime`）。

1. 在[阿里云百炼](https://bailian.console.aliyun.com/)（国内）或 [Alibaba Cloud Model Studio](https://modelstudio.console.alibabacloud.com/)（国际）获取 API Key 和业务空间 ID。
2. 打开设置（⌘,），在「翻译服务」选中「百炼」并填写这两项。
3. 在同一页的「接入区域」选择账号所属地域：华北2（北京）或新加坡。

支持全部 8 种语言互译、音色复刻与术语表。静音时暂停上传；将某一侧译声音量设为 0 时只请求文字结果以节省用量。调试时可用 `DASHSCOPE_API_KEY`、`DASHSCOPE_WORKSPACE_ID` 覆盖钥匙串凭据。

### 豆包同声传译 2.0

使用火山引擎的[豆包同声传译 2.0](https://www.volcengine.com/docs/6561/1756902)（Seed LiveInterpret 2.0）。

1. 在[豆包语音控制台](https://console.volcengine.com/speech/app)开通「同声传译 2.0」。
2. 在「设置 › 翻译服务」选中「豆包」，填写凭据后点「使用此服务」。旧版控制台填 App ID 和 Access Token；新版控制台只填 API Key，App ID 留空。
3. 打开「克隆声音」后，译文用说话人自己的音色播放；关闭时使用填写的预置音色 ID（留空则用默认的多语种音色）。

豆包支持中文、英语、日语、法语、德语、西班牙语之间互译（其中一方须为中文或英语），不支持韩语和俄语。将某一侧译声音量设为 0 时只请求文字结果。调试时可用环境变量 `DOUBAO_APP_ID`、`DOUBAO_ACCESS_TOKEN`（或 `DOUBAO_API_KEY`）、`DOUBAO_SPEAKER_ID` 覆盖钥匙串中的凭据。

### Gemini 4 Live Translate

使用 Google 的 [Gemini 4 Live Translate](https://ai.google.dev/gemini-api/docs/models/gemini-4-live-translate)（`gemini-4-live-translate`），支持 Vertex AI ADC（默认）和 Gemini Developer API Key 两种认证方式：

1. **Vertex AI（本机 ADC，默认）**：在 Mac 上执行 `gcloud auth application-default login`，并在已启用计费的 Google Cloud 项目中开通 Vertex AI API（`aiplatform.googleapis.com`）。在「设置 › 翻译服务」选中「Gemini」并点「使用此服务」，认证方式默认就是「Vertex AI · 本地 ADC」。项目 ID 优先读取设置里的填写值；留空时依次回退到 `GOOGLE_CLOUD_PROJECT` 和 ADC 文件里的 `quota_project_id`。
2. **Gemini Developer API Key**：把认证方式改为「Gemini Developer API · API Key」并填写 Google AI Studio 的密钥。注意：未绑定付费账单的 Gemini Developer API 免费层级请求可能会被 Google 用于产品改进。
3. 打开「用原说话人的音色播报」后，Gemini 会即时复刻说话人音色（无需预先训练）；关闭时使用填写的预置音色名（默认 `Fola`）。开启「原声已是目标语言时仍转述」后，说话人说出目标语言时也会复述，否则保持静音。

Gemini 支持全部 8 种语言任意互译。与百炼和豆包不同，Gemini 服务端始终生成音频并在静音时持续按音频 token 计费——包括转录模式（本机直接丢弃译声）以及译声音量为 0 时。使用 Gemini 时建议在「设置 › 翻译」中开启「麦克风长时间静音时暂停上传」。调试时可用 `GEMINI_API_KEY` 临时覆盖认证方式（保留已保存的音色与回声设置，不会写回钥匙串）；未填写项目 ID 时可用 `GOOGLE_CLOUD_PROJECT` 指定项目。

### OpenAI

使用 OpenAI 的 [GPT-Realtime-Translate](https://developers.openai.com/api/docs/guides/realtime-translation)（`gpt-realtime-translate`）：在「设置 › 翻译服务」选中「OpenAI」，填写 API Key 后点「使用此服务」。通过中转网关访问时再填接口地址，网关需支持 `/realtime/translations`。

支持全部 8 种语言互译，译声自动贴近说话人的音色。不能指定音色，也不支持术语表。与 Gemini 一样，服务端始终生成音频，按音频时长计费，转录模式和译声音量为 0 时同样计费，建议在「设置 › 翻译」中开启「麦克风长时间静音时暂停上传」。调试时可用 `OPENAI_API_KEY`、`OPENAI_BASE_URL` 覆盖钥匙串中的凭据。

## AI 代聊

开启后，AI 会根据通话目标和参考资料，用对方的语言应答。默认使用豆包端到端实时语音，直接完成语音理解、回答和语音生成，无需另外配置 Chat 模型。当前集成支持中英通话，AI 回答字幕只显示所说语言；对方原话仍由翻译服务提供双语字幕。

### 启用步骤

1. **设置 › 翻译服务**：填写已开通「端到端实时语音 3.0」权限的豆包语音 API Key，App ID 留空。同声传译也使用豆包时，把翻译服务切换为豆包。
2. **设置 › AI 代聊**：选择「豆包端到端实时语音」。默认使用 Jupiter 音色，也可填写此服务支持的音色 ID；它与同传音色、声音复刻音色分别配置。
3. **字幕页**：点「AI 代聊」，填写通话目标和参考资料，打开「本次会话由 AI 代聊」，然后开始会话。需要配置「对方听到」的输出设备（见下文）。

### 声纹训练

要使用本人声纹，可在同一设置页的训练区填写控制台已分配的 `S_…` 音色 ID，选择中文或英文录音（推荐 14–30 秒 WAV，最大 10 MB），上传训练并查询状态。成功后点「用于实时通话」，下次开始会话时使用该音色。

训练使用 V3 API，API Key 还需开通音色服务和声音复刻权限。支持后付费自定义名称，但首次正式合成会产生槽位费用并锁定音色，应用不会自动激活。提交结果未知时先查询，不自动重训。账号权限实测见[声纹训练验收记录](doubao-realtime-voice-training-validation-2026-10-23.md)。

### 接管与交还

通话中随时开口或点「接管」即可介入，接管后你的话照常翻译成对方语言。点「交还给 AI」会短暂连接新语音会话，带入最近的完整对话和人工接管记录，再继续监听。通话中修改目标和资料，会在下一次交回 AI 时生效。人工译声和 AI 的音色可能不同。

### Chat + 豆包 TTS 模式

也可在「设置 › AI 代聊」切换到「Chat + 豆包 TTS」，选择模型平台（火山方舟、阿里云百炼、DeepSeek、MiniMax、OpenAI 或其他兼容 `chat/completions` 的服务），填写 API Key 并选择模型；各平台的 Key 分别保存。此模式提供 AI 回答的中文释义，并支持另行训练的声音复刻。实测见[实时语音验收报告](doubao-realtime-integration-validation-2026-10-23.md)。

## 音频路由与会议接入

### 将译声送入会议或通话

需要安装回环声卡，例如 [BlackHole](https://existential.audio/blackhole/)：

1. 将「对方听到」的输出设为回环设备；
2. 在会议或通话软件中，将输入也设为该回环设备；
3. Verelay 的麦克风必须选择真实麦克风，否则会重新采集到自己的译声（触发防回灌检查时会禁止启动并提示原因）；
4. 若想让对方只听到译文、听不到你的原声，把「对方听到」一侧的原声音量调为 0，并打开「克隆声音」，对方听到的就是用你音色说出的译文。

### 声音源与聚合设备

- 声音源可选任意应用，浏览器等多进程应用会整体采集。默认来源为 `avconferenced`，即 Mac 接听 iPhone 接力通话时的系统进程（实测见[接力通话音频实测](findings.md)）。
- 采集范围支持双向、仅对方（仅应用声音）或仅自己（仅麦克风）。
- 麦克风支持聚合设备与多声道声卡，所有声道都会被采集；聚合设备中包含回环设备时同样会触发防回灌检查。

## 历史记录、录音与诊断

- **术语表**：每行一条 `原词 = 译词`，确保人名、产品名等专有名词译法一致。
- **会话历史**：字幕默认保存在 `~/Library/Application Support/com.ikuyu.livetranslate-bridge/Sessions`，可在「历史」页回看、搜索和删除，或在「设置 › 通用」中关闭。
- **会话录音**：在「设置 › 通用」开启「同时保存录音」后，两侧原声和播放的译声各保存为一个 `.m4a` 文件（原声 16 kHz、译声 24 kHz，单声道 AAC），四轨共用同一时间轴，可叠加回放；在「历史」页点波形按钮可在访达中定位。默认关闭，删除会话时录音一并删除。
- **导出**：当前字幕或历史会话均可通过「文件 › 导出为文档…」（⇧⌘E）导出为 Markdown、纯文本或 Word（`.docx`）。
- **诊断面板**：查看声音源进程状态与两侧电平，用样本离线回放测试翻译链路，以及清理异常退出后残留的聚合设备。

## 更新、迁移与发布流程

### 应用内更新

App 通过 [Sparkle](https://sparkle-project.org/) 自动检查更新，安装包经 EdDSA 签名校验后才会安装。可在应用菜单点「检查更新…」手动检查，或在「设置 › 通用 › 更新」关闭自动检查。1.0.0 版本需手动更新一次（`brew upgrade --cask verelay` 或重新下载 DMG）。

### 从 LiveTranslate Bridge 升级

产品由 LiveTranslate Bridge 更名为 Verelay。应用继续使用原 bundle ID、钥匙串服务名和历史数据目录（`~/Library/Application Support/com.ikuyu.livetranslate-bridge/Sessions`），既有设置、API Key、历史与录音无缝保留。Homebrew 用户运行 `brew update && brew upgrade --cask verelay` 即可完成迁移。

### CI 与发布流程

推送到 `main` 或提交 PR 时，CI（`.github/workflows/ci.yml`）运行单元测试。推送 `v*` 标签会触发 `.github/workflows/release.yml`：运行测试、构建、Developer ID 签名与公证、发布 GitHub Release 并更新 Homebrew tap（标签版本号须与工程 `MARKETING_VERSION` 一致）。

Sparkle appcast 不进版本库：发布时 CI 用 `SPARKLE_ED_PRIVATE_KEY` 签名 zip 并随 Release 附上 `.zip.sparkle.json`，随后 `.github/workflows/pages.yml` 从全部 Release 重新生成 `https://hoobnn.github.io/verelay/appcast.xml`。删除某个 Release 时对应更新条目随之移除。
