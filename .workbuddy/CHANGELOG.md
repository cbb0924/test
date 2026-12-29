# 变动记录（CHANGELOG）

> 每次改动在文件顶部追加一条记录，勿删除历史条目。

## 2026-12-29

- **类型**：规则 / 工程
- **改动摘要**：建立项目规则与变动记录机制，配置 GitHub Actions IPA 构建与自动下载流程。
- **关键文件**：
  - `.workbuddy/RULES.md`：项目长期规则（分层规范、编译门禁、收尾流程、安卓参考项目、多模块架构约束）。
  - `.workbuddy/CHANGELOG.md`：本变动记录。
  - `scripts/ci_ipa.py`：等待 `Build IPA` 工作流并下载解压 `legado-unsigned-ipa` 产物的辅助脚本（不包含凭据）。
- **验证**：`python -m py_compile scripts/ci_ipa.py`；`python scripts/ci_ipa.py --info-only` 查询工作流正常。
- **构建记录**：commit `39b16fb`，GitHub Actions `Build IPA` [run #5](https://github.com/cbb0924/test/actions/runs/52514641374) 结论 `success`；产物已下载到 `artifacts/legado-unsigned.ipa`（SHA256 `e9f5e4cd45cf6acca0a7739ea2cde1b7adb4f6371f2327bd8d8cdfeac27353af`）。
