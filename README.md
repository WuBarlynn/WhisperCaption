# WhisperCaption · macOS

在 Mac 上分别采集系统播放声音和可选的麦克风，显示实时原文、译文和对话历史。基于 [Albond 的 WhisperCaption](https://github.com/albond/WhisperCaption) 修改，保留本机 WhisperKit、Deepgram、ElevenLabs、主字幕窗、CC 字幕条、快捷键、截图与导出，并提供可选的 iPhone 识别后端。

**配套 iPhone 客户端为 [WhisperLANPhone](https://github.com/WuBarlynn/WhisperLANPhone)。** 两个仓库独立构建。Mac 可单独使用。启用 iPhone 模式后，两端需要配对并在同一可互通的局域网中运行。

| 路径 | 当前行为 |
| --- | --- |
| 关闭 iPhone 模式 | 沿用原 Mac 引擎、模型和翻译设置。选择云引擎会经过相应服务。 |
| 开启 iPhone 模式 | Mac 发送两路独立的音频样本。手机按需下载并加载英语模型，执行识别与 Apple Translation。Mac 决定何时翻译和如何显示。 |
| 系统声音 | 英语识别。打开翻译并设置目标语言后自动翻译。 |
| Mac 麦克风 | 可选，当前 iPhone 模式仅识别英语，翻译需要手动触发。中文识别与自动英译见[实施方案](Docs/InterpreterPlan.md)。 |

源码以 Mac 0.5.5（20）为版本基线，对接媒体协议 v4。手机历史打包版本为 0.5.7（22），0.5.8（23）为开发源码。拆分后的双端尚未完成全量构建与真机联调。这里的版本号不表示已发布安装包。

## 快速开始

1. 使用 macOS 15 或更新系统。允许系统音频捕获，需要识别自己时再允许麦克风。确认局域网可用。
2. 在设置的 Speech Recognition 中打开 **Use iPhone for speech recognition**。选择 **Pair iPhone**，在手机扫描二维码或粘贴配对文字，核对设备后在 Mac 允许。已配对设备可直接连接。
3. 在 iPhone 下载、加载一个英语模型，保持 App 在前台。回到 Mac，按需开启麦克风、翻译和目标语言，点击 **Start**。原文可先于译文出现。
4. 断开后旧会话结束。即使手机重连成功，也要在 Mac 再次点击 **Start**。关闭 iPhone 模式可继续使用原 Mac 功能。

仅需本机识别可跳过配对，按设置选择本地模型目录。麦克风权限与会议软件的静音开关相互独立。开启远程模式前请确认音频可发送到配对设备。窗口隐藏选项不能保证所有录屏或共享工具都排除字幕，请自行核对共享预览。

## 从源码构建

建议使用 Xcode 26.3、Swift 6.2 和 Python 3.10 或更新版本。在仓库根目录执行以下命令。首次构建需要能解析 GitHub 上的 SwiftPM 依赖。

```sh
python3 -B Tools/check_shared.py
python3 -B Tools/build_mac.py
```

脚本在缺失时按模板生成本机 `WhisperCaption/Local.xcconfig`，从 `Version.json` 读取版本，将 Apple Silicon 本地 ad hoc App 和 ZIP 写到 `dist/`。如用 Xcode，先准备该配置文件，再打开 `WhisperCaption/WhisperCaption.xcodeproj`，选 `WhisperCaption` scheme。公开分发另见[发布说明](Docs/RELEASING.md)。

## 开发入口

- [Mac 接入、配对和故障排查](Docs/iPhoneIntegration.md)
- [现有架构、协议与优化顺序](Docs/Architecture.md)
- [中英双向字幕开发方案](Docs/InterpreterPlan.md) 和 [测试与验收用例](Docs/Acceptance.md)
- [共享代码维护](Docs/Shared.md) 和 [开发交接](Docs/AI_HANDOFF.md)

原作与本仓库的许可见 [LICENSE](LICENSE)。传输依赖声明见 [TransportNotices.txt](WhisperCaption/WhisperCaption/RemoteInference/TransportNotices.txt)。手机专用 SDK、模型及其许可由配套仓库管理。
