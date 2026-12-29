# AI 代聊

代码在 `Verelay/Agent`。`CallAgent` 管理状态和历史，有两种方式：

| | 豆包端到端实时语音（默认） | Chat + TTS |
| --- | --- | --- |
| 输入 | 对方的音频 | 对方原话的识别结果 |
| 回答 | 单一语音模型 | 对话模型加豆包语音合成 |
| 语言 | 中文、英文 | 取决于对话模型 |
| 字幕 | 仅所说语言 | 附中文释义 |

## 实时语音

端点为 `wss://openspeech.bytedance.com/api/v3/duplex/realtime/dialogue`，只支持新版 API Key，默认音色 `zh_female_vv_jupiter_bigtts`，见[官方协议](https://docs.volcengine.com/docs/DoubaoVoice/endtoend-realtime-voice-full-duplex-version?lang=zh)。上传为 16 kHz、每 20 ms 一块，返回 24 kHz 单声道 Int16。连接断开后不会自动重连，因为每个新会话都会计费。

## 接管与交还

- 用户开口或点击「接管」时，立即取消回答并清空未播的 AI 语音，迟到的音频会被丢弃。
- 还没播出的回答从字幕和历史中撤回，已播出一部分的保留。
- **交还时新建会话**：实测在原会话中更新说明，服务端虽然确认，模型仍按旧信息回答；把同样的内容放进新会话才生效。因此交还时带上最新资料、人工接管记录和最近最多 20 组对话重新连接。
- 通话中修改目标或资料，下次交还时生效。
- Chat 返回空内容视为失败，可通过交还重试。
- 模型判断通话结束后只停止代聊，不会挂断电话。

真实模型验收过一个场景：订单原定三点，人工接管改为四点，交还后 AI 正确回答四点，接管后没有迟到音频。

## 声纹训练

训练和查询使用 V3 接口 `/api/v3/tts/voice_clone` 与 `/api/v3/tts/get_voice`，见[音色注册](https://docs.volcengine.com/docs/DoubaoVoice/tone-training-http?lang=zh)和[音色查询](https://docs.volcengine.com/docs/DoubaoVoice/tone-query-http?lang=zh)。

- API Key 所属项目需开通音色服务和声音复刻，否则返回 HTTP 403、错误码 `45000030`。
- 状态为 2（Success）或 4（Active）时才能用于通话。HTTP 200 不代表训练成功。
- 上传前保存请求 ID 与音色 ID。超时等结果不明的情况不自动重试，需先查询，避免重复消耗训练次数。
- 后付费音色首次正式合成会收取槽位费用并锁定音色，应用不会自动激活。

## 尚未验证

- 2026-10-23 测试时使用的 Key 没有音色权限，真实训练与复刻音色通话未验证。
- 真人抢话、真实通话软件和主观音质未验收。
