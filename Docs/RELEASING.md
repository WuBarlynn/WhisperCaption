# macOS 构建与发布

## 本地构建

从仓库根目录运行 `python3 -B Tools/build_mac.py`，输出位于 `dist/`。脚本按 `Version.json` 注入展示版本与构建号，生成本地 arm64 ad hoc 包，不执行公证。普通开发不需要推标签。

## 自动发布（GitHub Actions）

`.github/workflows/release-macos.yml` 在以下事件运行：

| 事件 | 结果 |
| --- | --- |
| 推送到 `main` | 构建并创建 prerelease，标签形如 `v0.6.0-main.<run_number>` |
| 推送 `v*` 标签 | 构建并创建/更新正式 Release |
| 手动 `workflow_dispatch` | 与 main 相同，创建 prerelease |

流水线依次执行：共享清单校验、核心与传输包测试、Mac 单元测试、Release 构建、zip 与 DMG 打包、SHA-256、GitHub Release 上传。安装包为 ad-hoc 签名、未公证；DMG 内附首次启动说明。

## 发布前检查

1. 两仓 `Version.json` 使用相同展示版本，构建号分别递增。
2. `python3 -B Tools/check_shared.py` 通过；有配套检出时加 `--peer ../WhisperLANPhone`。
3. 确认 V2 验收范围与未通过项已记录。自动化通过不等于真机 P0 放行。
4. 推送标签后核对 Release 中的 zip、DMG、SHA-256 与配套 iPhone 0.6.0 未签名 IPA。
5. 不提交证书、私钥或 `Local.xcconfig`。本流水线不读取开发者证书。

上游项目的签名身份、历史安装包与发布记录不代表本分支的构建结果。
