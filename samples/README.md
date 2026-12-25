# 实测样本

本目录用于存放本地回归测试音频样本。2026-09-20 采集的原始样本来自与运营商 IVR 机器人的真实通话，不含第三方自然人。

| 文件 | 来源 | 格式 | 时长 |
| --- | --- | --- | --- |
| `downlink.wav` | 进程 tap（`avconferenced` 输出） | 48 kHz / 2ch / Int16 | 10.09 s |
| `uplink.wav` | `AVAudioEngine` 默认输入 | 48 kHz / 1ch / Int16 | 10.00 s |

以上对应 [接力通话音频实测](../docs/findings.md) 第三、四节的测量数据：3.5–6.0 秒段 `downlink` 为数字静音而 `uplink` 有信号，直接验证了两路音频可分离。

由于样本包含本机说话声，所有 `*.wav` 文件均已通过 `.gitignore` 排除，不纳入版本库。如需重新采集，请使用 `CallAudioKit` 自行录制。用途为实时翻译与转录链路的固定回归输入，避免每次验证都要拨打真实电话。

## 豆包文件回放

使用项目的 `DoubaoTranslationClient` 和应用已保存的凭据（也支持通过环境变量 `DOUBAO_API_KEY`，或 `DOUBAO_APP_ID` + `DOUBAO_ACCESS_TOKEN` 覆盖）测试真实同声传译。需要 Xcode 和 ffmpeg；输入最长 180 秒，按实际语速上传并追加 2 秒静音，会产生实际服务用量。

```bash
./scripts/replay-doubao.sh input.wav /tmp/doubao-text.jsonl text en zh
./scripts/replay-doubao.sh input.wav /tmp/doubao-audio.jsonl audio zh en preset
./scripts/replay-doubao.sh input.wav /tmp/doubao-clone.jsonl audio en zh clone
./scripts/replay-doubao.sh input.wav /tmp/doubao-transcript.jsonl transcript zh en
```

脚本不创建播放器，也不使用扬声器。输出为带时间戳的 JSONL 事件和相邻的 `.jsonl.pcm` 文件（24 kHz、单声道、Int16 LE；文字模式为空文件），且不会覆盖已有结果。`clone` 模式使用同声传译内置的实时音色克隆，不上传训练样本。退出码为 0 表示会话正常就绪与结束、原文完整，且按所选模式收到了预期的译文与音频。

## AI 端到端实时语音模拟通话

使用生产 `CallAgent` 和 `DoubaoRealtimeClient`，依次读取两段录音模拟来电并调用真实语音模型。脚本固定验收 A123 订单场景：第一段询问原定送达时间（明天下午三点），随后模拟人工接管改为四点，第二段询问最终送达时间，最后验证生成中打断与关闭确认。输入录音内容需与上述问题匹配。运行需要开通端到端实时语音权限的新版豆包 API Key，无需另配对话模型，会产生实际服务用量。

```bash
./scripts/replay-ai-realtime.sh caller-one.wav caller-two.wav /tmp/ai-realtime-new-result
```

脚本仅读取录音并保存事件、回答及 PCM 文件（24 kHz、单声道、Int16 LE），不创建播放器或音频设备；输出目录必须事先不存在。`summary.json` 中的 `passed` 为 `true` 表示模型回答保留了三点改四点的约定、接管后没有迟到音频交付，且收到了服务端关闭确认。读取钥匙串时可能触发 macOS 授权弹窗，也可通过 `DOUBAO_API_KEY` 传入凭据。详见[实时语音验收报告](../docs/doubao-realtime-integration-validation-2026-10-23.md)。
