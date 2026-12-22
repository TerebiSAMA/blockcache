# BlockCache 机械盘加速

用一块**空磁盘**当只读缓存盘，给另一块数据盘（例如机械硬盘 `F:`）做读加速。缓存由 Windows 内核驱动完成，关闭窗口不会中断加速。

> [!WARNING]
> **这是测试预览版，不是正式稳定版。** 驱动使用测试签名，尚未经过微软正式签名。请只在你有把握恢复的**测试虚拟机或非关键测试机**上试，重要数据先备份。测试版会改动驱动、启动配置和测试签名状态，详见下方[使用前必读](#使用前必读)。

## ⬇️ 下载测试包

### 👉 [点此下载 BlockCache v1.0.2-test.1（Windows x64 ZIP）](https://github.com/TerebiSAMA/blockcache/releases/download/v1.0.2-test.1/BlockCache-v1.0.2-test.1-win-x64.zip)

- 文件：`BlockCache-v1.0.2-test.1-win-x64.zip`，免安装解压包（**没有单文件 exe**，原因见下）。
- SHA-256：`88E72D41B130FFC7F0B93BDBAEB9DDD7BEFCB5E0A0D90FA4AEFC60B7A84A7F58`
- 下载后校验（PowerShell）：
  ```powershell
  Get-FileHash .\BlockCache-v1.0.2-test.1-win-x64.zip -Algorithm SHA256
  ```
  结果应与这里和 [Release 页面](https://github.com/TerebiSAMA/blockcache/releases) 完全一致。
- 找不到下载按钮时：打开 [全部 Releases](https://github.com/TerebiSAMA/blockcache/releases) → 点开 `v1.0.2-test.1` → 展开 **Assets** → 点 ZIP。下载后请解压到本地文件夹再运行，不要只打开、不准备解压。

**为什么是 ZIP 不是 exe？** BlockCache 不是单个绿色程序，它包含内核驱动、WPF 界面、启动脚本和证书，安装时还要注册驱动服务、安排重启。现在最不容易缺文件、也最方便查看脚本和排障的方式是完整 ZIP；根目录的 `启动机械盘加速.cmd` 就是双击入口。如果以后出现真正可靠的单个 exe 安装器，会更新在这里。

### 5 步开始测试

1. **准备测试机**：Windows 10/11 x64（管理员权限）。真机必须先自行在 BIOS/UEFI 关闭 Secure Boot；更推荐先用 Hyper-V 虚拟机。备份缓存盘上的全部数据。
2. **下载并校验**上方 ZIP。如果 Windows 提示文件来自网络，可先右键 ZIP → 属性 → 勾选“解除锁定”再解压。
3. **解压**到一个本地普通文件夹，例如 `C:\BlockCache-test\`。
4. 双击根目录 **`启动机械盘加速.cmd`** → UAC 点“是” → 按向导选择**空缓存盘**、**目标盘**和缓存容量。**缓存盘会被整盘格式化，里面的一切都会永久丢失。**
5. 按提示安装并重启，打开界面查看状态。有问题请[反馈](#有问题反馈给我)；用 AI 的请让它读 [AI-DEPLOY.md](AI-DEPLOY.md)。

## 有问题，反馈给我

所有用户问题、兼容性报告和建议都集中到 **[GitHub Issues](https://github.com/TerebiSAMA/blockcache/issues)**，我会在那边跟进。提 Issue 不需要会写代码，按模板填清楚就行：

- 🐞 [报告故障](https://github.com/TerebiSAMA/blockcache/issues/new?template=bug.yml)：发生了什么、怎么复现、是否重启过、界面提示什么。
- 🔌 [兼容性/安装问题](https://github.com/TerebiSAMA/blockcache/issues/new?template=compatibility.yml)：系统版本、虚拟机还是真机、Secure Boot/测试签名状态、卡在哪一步。
- 💡 [功能建议](https://github.com/TerebiSAMA/blockcache/issues/new?template=suggestion.yml)：希望增加或改进什么。
- 🔒 **安全问题不要公开贴**：请走 [私密漏洞报告](https://github.com/TerebiSAMA/blockcache/security/advisories/new)。

**不想手写？让 AI 整理并提交。** 解压包自带只读诊断和脱敏草稿工具：

```powershell
# 1) 只在本机生成脱敏草稿，不会联网、不会自动发布
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\ai-report.ps1 `
  -Kind bug -Title "安装后重启卡在启动界面" `
  -Symptom "我看到的症状和提示……" -Steps "我做了哪些步骤……" `
  -Expected "我以为会怎样……" -Tried "已经试过什么……" `
  -OutputPath .\my-issue.md

# 2) 人工看过草稿、确认可以公开后，才提交这份已审阅的原文件（需已登录 gh CLI 或设置 GH_TOKEN）
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\ai-report.ps1 `
  -Submit -DraftPath .\my-issue.md
```

`-Submit` 只发送 `-DraftPath` 指向的已审阅草稿，不会重新采集诊断、改写或覆盖它；不接受未指定草稿的自动提交。工具会尽量隐藏常见用户名、本机与 UNC 路径、IP、邮箱、令牌、密码（含带空格的口令）、私钥及常见云凭据；**提交前仍请亲自通读草稿**，必要时手工删改（保留首行完整标题和末尾的提交工具标记）。也可以把报告直接贴进 Issue。日志位置、提交方法和隐私边界见 [AI-DEPLOY.md 的反馈章节](AI-DEPLOY.md#8-让-ai-帮你提-github-issue)。可以用 [ai-diagnose.ps1](tools/ai-diagnose.ps1) 单独生成只读诊断。

## 让 AI 帮你部署、排障、修改或回退

把下面这段丢给你的 AI，或者让它先读解压目录里的 [AI-DEPLOY.md](AI-DEPLOY.md)：

> 请阅读 `AI-DEPLOY.md`，先只读检查这台机器是否适合测试 BlockCache，告诉我风险。没有得到我明确同意前不要格式化磁盘、不要改启动配置或关闭 Secure Boot。部署后帮我验证；如果失败，按文档定位、给出修复或回退方案，并把症状整理成脱敏 GitHub Issue 草稿给我确认。

[AI-DEPLOY.md](AI-DEPLOY.md) 是给部署/排障 AI 的操作手册，包含：硬性安全边界、只读预检命令、界面和脚本两条安装路线、成功判据、常见失败怎么改、完整回退/清理、如何修改和重新构建，以及如何用 `ai-report.ps1` 写清楚症状并提交。它不是让 AI 无脑执行格式化，每项破坏性操作都必须先得到机主明确授权。

## 它能做什么

- 把一块空盘建成 L2 只读缓存卷，为另一块数据盘提供读加速；写操作直接到目标盘，不缓存写。
- 支持自定义缓存容量：`256 MiB` 到 `1 TiB` 范围内按实际磁盘空间和内存安全上限调整，也可“尽可能大”；默认 `32 GiB`。
- 内核驱动开机自启，关掉界面或注销不停止缓存；重启后自动恢复。
- 提供安装/启用、停止、扩容恢复、卸载、更新驱动、清空缓存、重置统计等 WPF 界面操作。
- 适合 Hyper-V 测试虚拟机和愿意承担测试签名副作用的真机测试机；不面向生产环境。

## 使用前必读

- **会清空缓存盘。** 创建任务/重新配置会把选中的整块缓存盘格式化为 NTFS（卷标 `BlockCache`）。选错盘＝数据永久丢失。目标盘不格式化，但仍建议先备份重要数据。
- **缓存盘必须是独立的本地固定空盘**，不能和目标盘位于同一物理磁盘；不支持可移动盘、光驱、动态磁盘或加密卷作为缓存盘。一次只支持一个目标盘。
- **真机要关闭 Secure Boot 并开启 Windows 测试签名**：BIOS/UEFI 的安全启动需你自己进固件关闭；安装会导入随包公钥证书并在你通过界面确认后开启 testsigning，重启生效。测试模式可能显示桌面水印，降低驱动签名/系统完整性保护，部分安全软件或反作弊可能拒绝运行。程序**不会自动恢复** Secure Boot、testsigning 或删除证书。
- **Hyper-V 虚拟机**可直接进行测试签名流程，但也要先备份或做检查点，确保能回退。
- 安装会放宽启动失败保护 `MaxBootAttempt`；极少数启动异常时需进 Windows 恢复环境（WinRE）按[回退步骤](AI-DEPLOY.md#7-回退与清理)清理驱动服务。
- 产品的界面与驱动功能来自自动化回归、离屏界面测试及既有真机/虚拟机验证；本次公开发布重编了驱动以清除本机调试路径，并对最终包做了完整性、启动器与反馈工具验证，没有替代你所在环境的实际安装验收。不同硬件、系统版本和安全软件环境未必全部覆盖，这正是需要你反馈的地方。不要在唯一工作机或没有备份的重要数据盘上冒险。
- 运行要求：Windows 10/11 x64、管理员权限、系统自带 Windows PowerShell 与 WPF，不需要安装 Node/Python 等第三方运行库。界面日志位于 `%ProgramData%\BlockCache\logs\`。

## 出问题先看这里

| 情况 | 先做什么 |
| --- | --- |
| 双击没界面/闪退 | 看 `%ProgramData%\BlockCache\logs\ui-*.log`，提 Issue 时附脱敏错误行。 |
| 安装/重启后未加速 | 打开界面看状态和横幅；确认服务 `bcok3` 为 Running、缓存盘与目标盘在线；可在界面尝试“重试启动缓存”。 |
| 驱动测试签名被拒 | 确认 Secure Boot 已关、testsigning 已开启且系统已重启；仍不行请反馈系统版本和提示原文。 |
| 想停止/卸载 | 优先用界面的“停止加速”或“删除任务/卸载驱动”，按提示重启。不要直接格式化缓存盘或强删正在使用的 `blockcache.bin`。 |
| 想彻底回退 | 见 [AI-DEPLOY.md · 回退与清理](AI-DEPLOY.md#7-回退与清理)。建议先提 Issue 或让 AI 读诊断，不要盲目操作。 |

## 参与开发 / Fork

**欢迎 Fork、改代码、重新分发和提 PR；没有额外限制。** 本项目采用 [MIT License](LICENSE)。你可以直接开分支做自己的实验，不需要先征求同意；改坏了不影响上游。如果你愿意把修复或改进贡献回来，欢迎提 Pull Request，并在里面说明改了什么、怎么测的。发布问题时请保留真实症状与复现步骤，不要只写“不能用”。

仓库里包含驱动源码、应用脚本、测试和打包脚本；已编译的测试签名驱动与证书随 Release ZIP 分发，不提交进 Git。用 AI 修改时，让它先读 [`AI-DEPLOY.md` 的修改、构建与回退](AI-DEPLOY.md#9-修改代码重新构建与回退)：先保存工作副本、用新版本号生成新的测试包，再在可回退的环境验证；不要直接改原 ZIP 内文件或覆盖唯一可用的驱动副本。改动后的分支请在 PR 里说明是否重签驱动、测试环境、回退方式。

## 隐私和反馈范围

生成草稿和诊断**只在本机读取**状态、日志与驱动元数据，不包含目标盘/缓存盘文件内容。自动脱敏是最后一道保护而不是保证，公开前请检查是否含你仍不想公开的信息。请不要上传完整内存转储、私钥、密码、访问令牌、许可证密钥或商业机密；必要时只截取与问题相关的错误行。公开 Issue 会长期可见，修复进展也在那里更新。

---

版本：`v1.0.2-test.1` · 平台：Windows x64 · 发布包来源和校验以 [Releases](https://github.com/TerebiSAMA/blockcache/releases) 为准。
