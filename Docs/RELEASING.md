# macOS 构建与发布

开发者从当前仓库根目录运行 `python3 -B Tools/build_mac.py`，输出位于 `dist/`。脚本按 `Version.json` 注入展示版本与构建号，生成本地 arm64 ad hoc 包。它不执行公证，也不发布。普通源码提交不需要推标签。

## 发布前

1. 确认提交包含两套本地 Swift 包、依赖锁和许可证。运行 `python3 -B Tools/check_shared.py`，有配套检出时加 `--peer ../WhisperLANPhone`。更新版本时分别维护两端版本、媒体版本及可配对矩阵。
2. 在干净检出构建。保留 `WhisperCaption/Local.xcconfig` 在本机，勿提交证书或私钥。记录实际架构、Bundle 版本、构建号、签名、公证状态、SHA-256 及验收范围。
3. 若准备分发 DMG，使用本项目的开发者配置，并审阅 `scripts/build-release.sh` 的签名和导出参数。该脚本与本地 ad hoc 流程独立。确认签名身份属于本次发布者，遵循 Apple 当前分发要求。
4. 确认具备发布授权后才推送版本标签。现有工作流在 `v*` 标签上创建草稿，不会替你验证或上传本地安装包。核对下载文件、校验值、配套 iPhone 版本与已知限制，再发布。

上游项目的签名身份、发布记录及历史安装包不代表本分支的构建结果。
