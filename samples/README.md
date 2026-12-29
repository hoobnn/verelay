# 音频样本与回放

本目录存放本地回归用的音频。样本含本机说话声，所有 `*.wav` 都被 `.gitignore` 排除。

| 文件 | 来源 | 格式 | 时长 |
| --- | --- | --- | --- |
| `downlink.wav` | 与运营商 IVR 通话时的 `avconferenced` 输出 | 48 kHz / 2ch / Int16 | 10.09 s |
| `uplink.wav` | 同一通话的麦克风输入，不含成句人声，不适合验证识别 | 48 kHz / 1ch / Int16 | 10.00 s |

## 翻译服务回放

用生产客户端和应用已保存的凭据调用真实服务，会产生用量。需要 Xcode 和 ffmpeg（Gemini 脚本没有 ffmpeg 时改用系统自带的 `afconvert`）。

```bash
./scripts/replay/translation.sh input.wav out.jsonl [text|audio] [preset|once|always]
./scripts/replay/doubao.sh input.wav out.jsonl [text|audio|transcript] [源语言] [目标语言] [preset|clone]
./scripts/replay/gemini.sh input.wav out.jsonl [text|audio|transcript] [源语言] [目标语言] [preset|clone]
```

`translation.sh` 使用阿里云百炼。结果为 JSONL 事件和相邻的 `.pcm` 音频（24 kHz、单声道、Int16 LE），不会播放声音，也不会覆盖已有文件。凭据也可用[使用指南](../docs/guide.md)中的环境变量传入。

## AI 代聊回放

```bash
./scripts/replay/ai-realtime.sh caller-one.wav caller-two.wav new-output-directory
```

用两段录音模拟来电，验证人工接管、交还和打断。录音内容固定：

1. `Hello, I am calling about order A123. When will it arrive?`
2. `Please confirm the final delivery time for order A123.`

需要开通实时语音权限的新版豆包 API Key，也可通过 `DOUBAO_API_KEY` 传入。输出目录必须不存在；`summary.json` 中 `passed` 为 `true` 表示通过。
