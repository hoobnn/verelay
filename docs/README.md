# 文档目录

| 位置 | 内容 |
| --- | --- |
| [guide.md](guide.md) · [guide.en.md](guide.en.md) | 使用指南：服务配置、AI 代聊、音频路由、历史与录音、发布流程 |
| [technical/audio.md](technical/audio.md) | 音频链路：采集、播放、回声消除、设备路由 |
| [technical/translation.md](technical/translation.md) | 翻译服务：各家协议要点、断句、重连、用量控制 |
| [technical/ai-agent.md](technical/ai-agent.md) | AI 代聊：实时语音、接管与交还、声纹训练 |
| [technical/call-audio.md](technical/call-audio.md) | 接力通话音频实测 |
| [releases/](releases/) | 各版本的 GitHub Release 说明，发布后不再改动 |
| [assets/](assets/) | README 与项目主页使用的图片 |

## 代码目录

| 位置 | 内容 |
| --- | --- |
| `Verelay/App` | 应用入口、主窗口、菜单命令、自动更新 |
| `Verelay/CallAudioKit` | 音频采集、播放、设备与底层工具 |
| `Verelay/Translation` | 翻译服务客户端，`Shared` 为公用部分 |
| `Verelay/Agent` | AI 代聊 |
| `Verelay/Models` | 会话状态、历史与录音、诊断、设置 |
| `Verelay/Views` | 界面，按页面分目录 |
| `Verelay/Localization`、`Verelay/Resources` | 中英文案、图标与第三方许可 |
| `VerelayTests`、`VerelayUITests` | 单元测试（按模块分目录）与界面测试 |
| `Vendor` | 预编译的第三方库 |
| `scripts` | 应用构建、更新源合并；`replay` 为真实服务回放，`webrtc-apm` 为回声消除库的构建 |
| `samples` | 本地音频样本，不进版本库 |
| `site` | 项目主页 |

## 维护约定

技术文档按主题维护，只记录当前实现、关键实测和取舍原因。实现变化时直接修改对应文档，不按日期新增文件；过去的记录可在 Git 历史中查看。
