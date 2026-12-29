# Verelay 使用指南

本文档补充各翻译服务的配置细节、AI 代聊、会议音频路由、本地数据管理与发布流程。

## 翻译服务配置

Verelay 支持四家实时翻译服务，所有 API Key 均保存在 macOS 登录钥匙串中。在「设置 › 翻译服务」中可随时查看或切换，填写后可直接点击「测试连接」验证，无需先保存。

Verelay 会在本次运行中复用已成功读取的钥匙串配置。应用内保存或清除后立即生效，拒绝授权后可以重试。如果在「钥匙串访问」或其他应用中修改了配置，请退出并重新打开 Verelay。

### 阿里云百炼（默认）

使用 Qwen 实时翻译模型（`qwen3.8-livetranslate-flash-realtime`）。

1. 在[阿里云百炼](https://bailian.console.aliyun.com/)（国内）或 [Alibaba Cloud Model Studio](https://modelstudio.console.alibabacloud.com/)（国际）获取 API Key 和业务空间 ID。
2. 打开设置（⌘,），在「翻译服务」中选中「阿里云百炼」并填写这两项。
3. 在同一页的「接入区域」选择账号所属地域：华北2（北京）或新加坡。

支持全部 8 种语言互译、声音克隆与术语表。静音时自动暂停上传；将某一侧的模型译声音量调为 0 时，只请求文字结果以减少用量。调试时可用环境变量 `DASHSCOPE_API_KEY`、`DASHSCOPE_WORKSPACE_ID` 覆盖钥匙串凭据。

### 豆包同声传译 2.0

使用火山引擎的[豆包同声传译 2.0](https://www.volcengine.com/docs/6561/1756902)（Seed LiveInterpret 2.0）。

1. 在[豆包语音控制台](https://console.volcengine.com/speech/app)开通「同声传译 2.0」。
2. 在「设置 › 翻译服务」中选中「豆包」，填写凭据并点击「使用此服务」。旧版控制台填写 App ID 和 Access Token；新版控制台只填 API Key，App ID 留空。
3. 在「设置 › 音频」中开启「用原说话人的音色播报」后，译文会用说话人自己的声音播放；关闭时使用这里填写的预置音色 ID（留空则使用默认的多语种音色）。

豆包支持中文、英语、日语、法语、德语、西班牙语互译（其中一方须为中文或英语），不支持韩语和俄语；支持术语表。将某一侧的模型译声音量调为 0 时只请求文字结果。调试时可用环境变量 `DOUBAO_APP_ID`、`DOUBAO_ACCESS_TOKEN`（或 `DOUBAO_API_KEY`）、`DOUBAO_SPEAKER_ID` 覆盖钥匙串凭据。

### Gemini 4 Live Translate

使用 Google 的 [Gemini 4 Live Translate](https://ai.google.dev/gemini-api/docs/models/gemini-4-live-translate)（`gemini-4-live-translate`），支持 Vertex AI 本地 ADC（默认）和 Gemini Developer API Key 两种认证方式：

1. **Vertex AI · 本地 ADC（默认）**：在 Mac 上执行 `gcloud auth application-default login`，并在已启用计费的 Google Cloud 项目中开通 Vertex AI API（`aiplatform.googleapis.com`）。在「设置 › 翻译服务」中选中「Gemini」并点击「使用此服务」，认证方式默认即为「Vertex AI · 本地 ADC」。项目 ID 优先使用设置里的填写值；留空时依次回退到 `GOOGLE_CLOUD_PROJECT` 和 ADC 文件中的 `quota_project_id`。
2. **Gemini Developer API · API Key**：将认证方式切换为「Gemini Developer API · API Key」，填写 Google AI Studio 的密钥。注意：未绑定付费账单的免费层请求可能会被 Google 用于产品改进，会议场景建议使用 Vertex AI ADC 或付费层。
3. 开启「用原说话人的音色播报」后，Gemini 会即时复刻说话人音色（无需预先训练）；关闭时使用填写的预置音色名称（默认 `Fola`）。开启「原声已是目标语言时仍转述」后，说话人直接说目标语言时也会复述，否则保持静音。

Gemini 支持全部 8 种语言任意互译和术语表。服务端始终生成音频，只要还在上传就按音频计费，转录模式或译声音量为 0 时也一样。建议在「设置 › 翻译」中开启「麦克风长时间静音时暂停上传」。调试时可用 `GEMINI_API_KEY` 临时覆盖认证方式（保留已保存的音色与转述设置，不会写回钥匙串）；未填写项目 ID 时可用 `GOOGLE_CLOUD_PROJECT` 指定项目。

### OpenAI

使用 OpenAI 的 [GPT-Realtime-Translate](https://developers.openai.com/api/docs/guides/realtime-translation)（`gpt-realtime-translate`）：在「设置 › 翻译服务」中选中「OpenAI」，填写 API Key 后点击「使用此服务」。如通过中转网关访问，再填写接口地址（网关需支持 `/realtime/translations`）。

支持全部 8 种语言任意互译，译声会自动贴近原说话人的音色，不支持预置音色和术语表。与 Gemini 一样始终生成音频并按时长计费，建议在「设置 › 翻译」中开启「麦克风长时间静音时暂停上传」。调试时可用 `OPENAI_API_KEY`、`OPENAI_BASE_URL` 覆盖钥匙串凭据。

## AI 代聊

开启后，AI 会根据你填写的通话目标和参考资料，用对方的语言直接应答。默认代聊方式为「豆包端到端实时语音」，由单一语音模型完成理解、回答与语音合成，无需另配对话模型。当前支持中英通话，AI 回答字幕仅显示所说语言，对方原话仍由翻译服务提供双语字幕。

### 启用步骤

1. **设置 › 翻译服务**：在「豆包」中填写已开通「实时语音大模型」权限的 API Key，App ID 留空。如果同声传译也使用豆包，点「使用此服务」切换即可。
2. **设置 › AI 代聊**：代聊方式选择「豆包端到端实时语音」。默认使用 Jupiter 音色，也可填写该服务支持的其他音色 ID（与同传音色、声音复刻音色分别配置）。
3. **字幕页**：点击「AI 代聊」，填写通话目标和参考资料，打开「本次会话由 AI 代聊」，然后开始会话。开始前需在「设置 › 音频」中为「对方听到」选好输出设备（见下文）。

### 声纹训练

如需用本人声音参与实时通话，可在「设置 › AI 代聊」的训练区填入控制台已分配的 `S_…` 音色 ID，选择中文或英文录音（建议 14–30 秒的清晰单人录音，支持 WAV、MP3、M4A 等格式，最大 10 MB），上传训练并查询状态。就绪后点击「用于实时通话」，下次会话生效。

训练使用 V3 接口，API Key 需同时具备音色服务和声音复刻权限。也支持后付费自定义音色名称，但首次正式合成会产生槽位费用并锁定音色，应用不会自动激活。若上传后结果不明，请先查询状态，不要直接重训。

### 接管与交还

通话中开口或点击「接管」即可介入，你说的话仍会翻译给对方。接管会断开 AI 语音会话，设备重连后仍由你接听。恢复「对方听到」的译声音量并点击「交还给 AI」，应用会用本次通话的近期对话、人工接管记录、最新目标和参考资料建立新的语音会话。新通话从空白上下文开始。

### Chat + TTS 模式

也可在「设置 › AI 代聊」中将代聊方式切换为「Chat + TTS」，选择对话模型平台（火山方舟、阿里云百炼、DeepSeek、MiniMax、OpenAI 或其他 OpenAI 兼容服务），填写 API Key 并选择模型（各平台 Key 独立保存）。该模式会为 AI 回答附带中文释义，并支持在下方配置另行训练的声音复刻音色。实现与实测见 [AI 代聊技术文档](technical/ai-agent.md)。

## 音频路由与会议接入

### 将译声送入会议或通话

需要安装回环声卡，例如 [BlackHole](https://existential.audio/blackhole/)：

1. 在「设置 › 音频」中，将「对方听到」的输出设备设为回环设备。
2. 在会议或通话软件中，将麦克风输入也设为同一个回环设备。
3. Verelay 的「我的麦克风」必须选择真实麦克风，否则会重新录进自己的译声（检测到回环时会阻止启动并提示原因）。
4. 若希望对方只听到译文、听不到你的原声，将「对方听到」的原声音量调为 0，并开启「用原说话人的音色播报」。

### 临时直接说原声

已为「对方听到」选择输出设备时，按住 ⌃⌥O（在任意应用里都有效）或会话栏的麦克风按钮，对方会直接听到你的原声，没有翻译和语音合成的延迟；原声音量调为 0 时也有效。快捷键可在「设置 › 音频」中更换或关闭。

- 按住期间说的话不翻译，也不出现在字幕中。开启录音时仍会录下。键盘和屏幕按钮同时按住时，全部松开才恢复翻译。启用回声消除后，每次按下和松开时会静音约 30 毫秒，以免滤波尾音串入另一条通路。
- 按住前说的话如果译声还没播完，会暂停，松开后继续。
- AI 代聊进行中按住即视为接管。全部松开后，点击「交还给 AI」才会恢复。

### 回声消除

采集范围为双向时，Verelay 会去掉麦克风录到的对方原声与译声，避免它们被再次翻译后传回给对方。默认开启，可在「设置 › 音频」中关闭「消除麦克风中的回声」。

如果提示麦克风音量过大，请在「系统设置 › 声音 › 输入」中调低输入音量，声音失真会影响识别和回声消除。

### 声音源与聚合设备

- 声音源可选任意应用，浏览器等多进程应用会整体采集。默认来源为 `avconferenced`，即 Mac 接听 iPhone 接力通话时的系统进程（见[接力通话音频实测](technical/call-audio.md)）。
- 采集范围支持双向、仅对方（仅应用声音）或仅自己（仅麦克风）。
- 双向采集时，若麦克风或应用声音无法打开，另一侧仍会出字幕，AI 代聊会停止。全部音源启动失败时，会话自动停止，上一通的字幕仍可查看。
- 麦克风支持聚合设备与多声道声卡，所有声道都会被采集；聚合设备中包含回环设备时同样会触发回环检查。

## 历史记录、录音与诊断

- **术语表**：在「设置 › 翻译」中填写，每行一条 `原词 = 译词`，确保人名、产品名等专有名词译法一致。
- **会话历史**默认保存在本机 `~/Library/Application Support/com.ikuyu.livetranslate-bridge/Sessions`，可在「历史」页回看、搜索和删除。在「设置 › 通用」中关闭保存后，当前会话会立即停止写入历史，已经保存的内容会保留。重新开启从下一次会话生效。写入失败时，检查可用空间和文件夹权限，然后在窗口下方点「重试」。
- **会话录音**默认关闭。请在开始会话前到「设置 › 通用」开启「同时保存录音」。通话中关闭录音或历史记录会立即停止录音，重新开启要等下一次会话。双方原声和实际播放的译声分别保存在时间对齐的 `.m4a` 文件中，原声为 16 kHz，译声为 24 kHz，均使用单声道 AAC。跳过的未播放译声不会录入。点击「历史」页的波形按钮，可在访达中定位文件。删除会话也会删除录音。
- **停止会话**会立即释放音频设备，通常最多等待 2 秒接收最后的字幕。Gemini 需要在有输入时发送最多 7 秒的静音，收尾最多等待 8 秒。超时会提示最后一句可能不完整。
- **导出**：当前字幕或任意历史会话均可通过「文件 › 导出为文档…」（⇧⌘E）导出为 Markdown、纯文本或 Word（`.docx`）。
- **诊断面板**可以查看音源进程和电平。指定的麦克风断开后，输入电平表会等待该设备恢复，所选应用的电平表继续工作。用样本回放测试翻译时会请求所选的云服务。

## 更新、迁移与发布流程

### 应用内更新

Verelay 通过 [Sparkle](https://sparkle-project.org/) 自动检查更新，安装包经 EdDSA 签名校验后才会安装。可在应用菜单点击「检查更新…」手动检查，或在「设置 › 通用 › 更新」中关闭自动检查。1.0.0 版本需手动更新一次（`brew upgrade --cask verelay` 或重新下载 DMG）。

### 从 LiveTranslate Bridge 升级

产品由 LiveTranslate Bridge 更名为 Verelay，应用继续沿用原 bundle ID、钥匙串服务名和历史数据目录（`~/Library/Application Support/com.ikuyu.livetranslate-bridge/Sessions`），既有设置、API Key、历史与录音无缝保留。Homebrew 用户运行 `brew update && brew upgrade --cask verelay` 即可完成迁移。

### CI 与发布流程

推送到 `main` 或提交 PR 时，CI（`.github/workflows/ci.yml`）运行单元测试。推送 `v*` 标签会触发 `.github/workflows/release.yml`：运行测试、构建、Developer ID 签名与公证、发布 GitHub Release 并更新 Homebrew tap（标签版本号须与工程 `MARKETING_VERSION` 一致）。Release 说明取自 `docs/releases/<标签>.md`。

Sparkle appcast 不进版本库：发布时 CI 用 `SPARKLE_ED_PRIVATE_KEY` 签名 zip 并随 Release 附上 `.zip.sparkle.json`，随后 `.github/workflows/pages.yml` 从全部 Release 重新生成 `https://hoobnn.github.io/verelay/appcast.xml`。删除某个 Release 后，需重新运行该工作流才会移除对应的更新条目。
