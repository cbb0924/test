# 变动记录（CHANGELOG）

> 每次改动在文件顶部追加一条记录，勿删除历史条目。

## 2026-12-29

- **类型**：规则 / 工程
- **改动摘要**：建立项目规则与变动记录机制，配置 GitHub Actions IPA 构建与自动下载流程。
- **关键文件**：
  - `.workbuddy/RULES.md`：项目长期规则（分层规范、编译门禁、收尾流程、安卓参考项目、多模块架构约束）。
  - `.workbuddy/CHANGELOG.md`：本变动记录。
  - `scripts/ci_ipa.py`：等待 `Build IPA` 工作流并下载解压 `legado-unsigned-ipa` 产物的辅助脚本（不包含凭据）。
- **验证**：`python -m py_compile scripts/ci_ipa.py`；GitHub Actions `Build IPA` 工作流构建见下方构建记录。
- **构建记录**：待本次提交推送后补充（运行链接与 IPA 产物路径）。
