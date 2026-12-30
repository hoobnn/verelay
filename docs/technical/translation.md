# 翻译服务

每个方向使用独立的连接，四家客户端都实现 `LiveTranslationSession`，输出统一的 `TranslationEvent`。代码在 `Verelay/Translation`，按服务分目录。

| | Qwen 3.8 | 豆包 2.0 | Gemini 4 | OpenAI |
| --- | --- | --- | --- | --- |
| 协议 | JSON WebSocket | protobuf WebSocket | JSON WebSocket | JSON WebSocket |
| 源语言 | 自动识别 | 需指定 | 自动识别 | 自动识别 |
| 断句 | 服务端 | 服务端短句，本地合并 | 本地 | 本地 |
| 术语表 | 协议字段 | 协议字段 | 系统指令 | 不支持 |
| 只返回文字 | 支持 | 支持 | 不支持 | 不支持 |
| 静音尾音时长 | 3 秒 | 3 秒 | 8 秒 | 8 秒 |

## Qwen

使用 `qwen3.8-livetranslate-flash-realtime`，所有音色模式都用这一模型。协议见[模型页](https://help.aliyun.com/zh/model-studio/qwen3-8-livetranslate-flash-realtime)、[客户端事件](https://help.aliyun.com/zh/model-studio/live-translator-client-events)和[服务端事件](https://help.aliyun.com/zh/model-studio/live-translator-server-events)。

- **与 qwen3.5 不同**：原文和译文都是增量（`delta`），需要追加；qwen3.5 是 `text` 加 `stash` 的全量快照，需要替换。两者混用会让字幕重复。
- **断句**：`speaker_detection`，阈值固定 0.5，没有可调的停顿时长。旧版的顶层 `turn_detection` 和 `input_audio_transcription` 不能再发送。
- **识别**：始终开启且免费，因此转录模式也使用同一模型。
- **会话配置**：建连后不能修改，再次发送 `session.update` 会被拒绝并断开。
- **音色复刻**：除顶层 `voice` 外，还必须设置 `audio.output.voice`，否则仍使用预置音色。客户端会核对服务端回显，不一致时报错。

字幕关联依赖服务端标识：`item_id` 对应原文，`response_id` 对应译文和译声，`previous_item_id` 只表示前一条消息。识别结果也使用 assistant 角色，不能凭角色判断原文与译文的关系，由 `ServerItemLinks` 确认两端类型后再关联。

## 豆包

[豆包同声传译 2.0](https://www.volcengine.com/docs/6561/1756902)的服务端按短句返回，没有句子标识。`DoubaoSegmenter` 把短句合并为整句，遇到句末、停顿 2 秒、换人或约 12 秒时另起一张卡片。

- 译声实际返回 24 kHz Float32，客户端转换为 Int16。按 Int16 直接读取会使时长翻倍并产生噪声。
- 不指定音色时服务端会克隆说话人，因此关闭克隆后必须传入预置音色。

## Gemini 与 OpenAI

两者都是没有轮次的连续流，由 `ContinuousStream.swift` 在本地切分句子，并过滤静音音频，避免误触发压低原声。两者始终生成音频，转录模式也要指定目标语言，结果在本地丢弃。

- Gemini 的中文目标要写成 `zh-Hans`，只写 `zh` 会得到繁体。英文译声可能比中文原话长，停传前需要约 6–7 秒尾部静音。
- Gemini 翻译模式始终通过 `systemInstruction` 声明源语言和目标语言方向（纯转写模式不发送），并清理服务端偶发泄漏的 `[catch-up>` 控制标记。
- OpenAI 需要单独指定转写模型，才会返回原文。

## 译声顺序

译声按回复创建顺序播放，前一条播完才播下一条。用户译声与 AI 代聊共用一个播放器，由 `ResponseAudioRouter` 保证同一时间只有一方占用：用户译声立即抢占，AI 语音等待用户译声播完。

## 连接与重连

- 服务确认配置后才开始上传。单次握手限时 10 秒，Gemini 为 15 秒，心跳回复不延长这个期限。已有会话断线后，若连续 3 次重连都未确认配置，会提示失败和已知未发出的音频时长。
- 每 5 秒发送 ping，检查到超过 9 秒没有回应时触发重连。网络切换或系统唤醒也会触发连接检查。
- 连续 10 秒没有音频且待发队列为空时，已就绪过的会话断线后等待下一段声音触发重连。
- Gemini 译声会话在产生译声后若持续静默满 8 秒且无未完成输出，会在后台预建新连接并在就绪后原子切换以隔离历史声学上下文；若预建失败或在握手期间重新开口，保留原健康会话不受影响。
- 最近的未发送音频按原顺序在重连后补发，Gemini 最多保留 5 秒，其他服务为 2 秒。已交给网络但结果未知的帧不重发，以免重复。

Qwen 实测建连约 0.3 秒，停发音频 2 分钟后仍可在原会话继续。

## 用量控制

- 上传以 40 ms 为一块。
- 对方一侧只在数字静音时停传，恢复时补发之前 0.5 秒。麦克风一侧可选（默认关闭），按帧 RMS（−33 dBFS）判定：初始暂停，说话后保留 1 秒原声，随后以数字零替代背景声直至排空完整 3 秒或 8 秒静音后停传，恢复时补发之前 0.5 秒。
- 某一侧译声音量为 0 时，Qwen 和豆包只请求文字。音量调高后会重开会话并保留字幕。

## 回放验证

`scripts/replay/` 用生产客户端回放文件并调用真实服务，用法见 [samples/README.md](../../samples/README.md)。qwen3.8 曾完整回放一段 58 秒的英文听力，无错误事件；与参考字幕相比，词错误率约 2.2%。这只是单个样本，不是基准。
