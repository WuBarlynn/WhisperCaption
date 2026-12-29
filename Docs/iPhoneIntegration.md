# Mac 接入 iPhone

## 操作与边界

设置 → Speech Recognition → **Use iPhone for speech recognition**。开启后 Mac 监听局域网连接，已保存的开关在下次启动时生效。手动停止服务后，重新打开设置不会自行重启。任务运行中先 Stop 再切换后端。原 Mac 引擎的模型与密钥不需要交给手机。

首次点击 **Pair iPhone**。二维码和配对文字在短时间内有效，仅给自己的配对手机使用。手机扫码或粘贴后，在 Mac 核对设备并允许。已配对手机可以发现 Mac，也可手动输入当前主机或局域网地址。要移除设备，在已配对列表使用 **Revoke**。

[WhisperLANPhone](https://github.com/WuBarlynn/WhisperLANPhone) 加载英语模型后，在 Mac 开始。采集对象是整个系统播放声音和单独启用的 Mac 麦克风。使用耳机可减少扬声器回灌。Mac 的系统声音自动翻译受总开关和目标语言控制，麦克风走手动翻译。主窗口可查看双路气泡，CC 字幕条当前只跟随系统声音。

## 常见问题

| 现象 | 优先检查 | 恢复方式 |
| --- | --- | --- |
| 找不到 Mac | 配对服务是否在监听、网络是否隔离、手机局域网权限 | 手动输入正确地址或重新发现。不要省略身份校验。 |
| 连接成功却无法开始 | 手机是否在前台，模型是否已加载或仍在忙 | 等待模型准备完成后重新 Start。 |
| 有英文原文却没有中文 | 翻译总开关、目标语言、手机语言包、输入来源 | 系统来源可自动翻译。手机完成授权后，可在设置重试翻译。 |
| 麦克风说中文输出错误 | v4 英语模型、会话语言限定、Mac 的来源策略 | 当前版本不支持该组合，详见[下一阶段](InterpreterPlan.md)。 |
| 网络恢复后没有字幕 | 旧会话不会复活 | 确认已重连和模型状态，在 Mac 重新 Start。 |
| 编译找不到包 | 本仓库的 `Packages`、SwiftPM 锁和网络 | 重新获取完整仓库及锁定依赖。无需在父目录创建软链接。 |

## 源码定位

- `WhisperCaption/WhisperCaption/WhisperCaptionApp.swift` 负责启动监听和退出清理。
- `WhisperCaption/WhisperCaption/RemoteInference/` 负责开关、配对及远程音频引擎。
- `WhisperCaption/WhisperCaption/Capture/` 与 `LiveCaption/` 分别负责采集和字幕生命周期。
- `Packages/WhisperLANTransport` 含服务端及客户端实现。二者同时保留，便于维护端到端消息契约与本机回环夹具。
