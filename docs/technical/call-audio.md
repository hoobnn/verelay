# 接力通话音频实测

2026-09-20 实测于 macOS 27.0（26A428）、Apple Silicon。测试对象是运营商 IVR 机器人的真实通话，不含第三方自然人。

## 声音来自哪个进程

| 进程 | 通话中的状态 | 作用 |
| --- | --- | --- |
| `/usr/libexec/avconferenced` | 全程有输入和输出 | 渲染通话音频 |
| `callservicesd` | 无音频 | 呼叫控制 |
| `systemsoundserverd` | 仅短促脉冲 | 界面提示音 |
| FaceTime.app | 未参与 | — |

`avconferenced` 的 PID 会随 launchd 重启变化，因此按 bundle ID `com.apple.avconferenced` 查找。

## 能否采集

用 `AudioHardwareCreateProcessTap` 加私有聚合设备可以采到，格式为 48 kHz、双声道 Float32，无丢帧，峰值 0.711、RMS −18.7 dBFS。

## 能否分开双方的声音

可以，tap 里只有对方的声音。同时采集 tap 与麦克风 12 秒：

- 对方停止说话后，tap 降到 −72.2 dBFS，麦克风仍有信号。
- 两路包络相关系数只有 0.18，残余来自扬声器串入麦克风。
- 10 秒复测结论一致，人耳也听不到本机说话声。

两路时钟偏差约 0.25%，长时间使用需要处理漂移。当前实现见[音频链路](audio.md)。
