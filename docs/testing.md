# 验证与发布

本文件是 [README](../README.md) 的附录：离线回归、GitHub Actions 覆盖范围与候选包构建。

## 验证

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/selftest.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/release.ps1
```

GitHub Actions 用 Windows PowerShell 和 PowerShell 7 跑这两个测试脚本。测试目录包含中文和空格，数据为合成样例，覆盖安装、检索、修复、部分失败和回滚。真实 Agent 的触发测试需要可用的客户端和模型服务，单独记录在发布验收报告中。

GitHub Actions 还会验收从公开版 v1.0.0 更新 Codex、DSH 启动文件，以及从 v1.3.0 迁移和回滚项目。用例先运行对应旧脚本安装，再用当前版本检查结果。

维护者可以用 Python 在带 Git 历史的 Windows 克隆里生成候选包。脚本默认使用当前提交，也可用 `--revision` 选择指定提交。ZIP 内容和回归使用的升级基线都取自所选提交。它会重复归档校验 ZIP 字节，从 ZIP 解压运行双 PowerShell 回归和跨版本升级，再写入 ZIP、SHA-256 和验收记录。已有内容不同的 ZIP 或校验值会在回归前报错，便于保留旧产物并另选输出目录。

```powershell
python tools/package_candidate.py --output 'C:\path\to\candidate'
```

发布时可加 `--verify-codex` 并传入本机 `codex.exe` 的完整路径。构建会从同一份解压后的 ZIP 验证两种 PowerShell 下各五个客户端协议用例，通过后再写入候选包和含 ZIP 哈希的 `native-codex-verification.json`。用 `--revision` 选择旧版时，构建按所选版本随包的用例执行，最低支持 v1.22.1。这些用例使用本机测试服务，无需云端模型或账号。
