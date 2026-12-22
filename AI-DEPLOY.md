# AI-DEPLOY：给部署/排障 AI 的操作手册

> 你是被机主叫来安装、排障、修改或回退 **BlockCache 机械盘加速** 的 AI。先读完本文件，再执行命令。你的目标不是“把脚本跑完”，而是让机主在**知情、可验证、可回退**的前提下得到一个结果；不确定时停下来问，不要拿机主的真实磁盘试错。
>
> 版本：`v1.0.2-test.1`（测试签名预览，非生产软件）。本手册同时随 Release ZIP 分发；仓库主页是 <https://github.com/TerebiSAMA/blockcache>。

## 0. 先告诉机主的三句话

1. 这个测试版需要管理员权限，要安装自签名内核驱动；真机还必须关闭 Secure Boot、启用 Windows 测试签名并重启，会降低系统完整性保护，部分安全软件/反作弊可能拒绝运行。不会自动恢复这些设置。
2. 创建任务/重新配置会**整盘格式化缓存盘**，数据永久丢失；目标盘不格式化但只读加速仍有风险，请先备份。第一次请用测试虚拟机或非关键测试机。
3. 我接下来先做只读检查；任何格式化、改启动配置、重启或安装，都会先说明对象和后果，得到机主明确同意再做。

## 1. 你的角色与硬规则

**成功标准**：机主知道发生了什么；驱动/服务状态可验证；缓存命中确实出现；出现异常时有明确日志、回退路径和可提交的脱敏报告。如果缺信息或环境不合适，给出原因并停止，不算失败。

**硬性禁止（未得到机主针对该项的明确授权时）**：

- 不要运行 `diskpart`、`Format-Volume`、`Clear-Disk`、`Initialize-Disk` 或任何格式化/分区命令；安装只走 BlockCache 界面或 `app\install.ps1`，让它使用你与机主已核对的磁盘号。
- 不要凭盘符、容量或“看起来像空盘”猜缓存盘。不能用可能有数据的盘“试一试”。缓存盘的一切会被永久擦除。
- 不要自动重启、强制断电、进 BIOS/UEFI 改 Secure Boot，或替机主关闭安全软件。固件设置和重启时机由机主决定。Hyper-V 虚拟机也要先由机主确认并创建检查点。
- 不要静默开启 `testsigning`；不要用 `-AllowTestSignedPhysical` 绕过确认。该开关只表示机主已明确知情同意在真机使用测试签名驱动。
- 不要把 `bcok3`、系统卷 `UpperFilters` 或测试证书里的其他条目手工删掉“试试看”；不要删除正在被驱动打开的 `blockcache.bin`。停止/卸载优先用界面，重启后再检查。
- 不要把真实令牌、密码、私钥写进命令行参数、报告、Issue、提交或仓库；不要打印 `GH_TOKEN`/`GITHUB_TOKEN`。未经机主明确同意不要公开发 Issue。
- 不要直接覆盖原 ZIP 或唯一可用的驱动；修改前先另存可回退副本。

## 2. 只读预检（先做，不改任何东西）

在解压目录打开 PowerShell。以下操作均只读：

```powershell
# 本工具自检：系统、管理员、测试签名、Secure Boot、驱动、服务/过滤器和最近错误
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\ai-diagnose.ps1

# 仅自己看，不出诊断文件时可加 -NoLogs
```

预检工具不会联网、不会安装或改注册表；它只输出整理后的 Markdown。向机主解释结果，不要原样把整个报告贴到公共 Issue。

再按需只读确认候选磁盘和卷（只列信息，不要对候选盘做任何写操作）：

```powershell
Get-Disk | Select-Object Number,FriendlyName,SerialNumber,BusType,PartitionStyle,Size,IsBoot,IsSystem,OperationalStatus
Get-Partition | Select-Object DiskNumber,PartitionNumber,DriveLetter,Type,Size
Get-Volume | Select-Object DriveLetter,FileSystemLabel,FileSystem,DriveType,Size,SizeRemaining
```

预检要回答的问题：

1. **环境**：Windows 10/11 x64？有管理员权限？物理机还是 Hyper-V/其他虚拟机？内存多少、候选缓存盘是否本地固定盘且至少约 273 MiB 空余？
2. **启动约束**：Secure Boot 是开、关还是未知/传统 BIOS？当前启动是否已生效测试签名？`testsigning Yes` 但当前启动尚未生效时，需要重启后才可加载驱动。
3. **空盘确认**：缓存盘和目标盘是否确为不同物理盘？哪个候选盘是机主确认可以**整盘清空**的？把磁盘号、容量、型号/序列号摘要给机主复述确认。多个相似盘无法区分就停。
4. **状态**：`testsigning` 开启会影响其他依赖它的软件；机主是否知情？如果机器有 BitLocker/企业安全策略/远程管理限制，先让机主评估恢复和重启影响。不要在 BitLocker 恢复密钥不可用或无人值守的机器上强行继续。

只读面若显示 Secure Boot 已开启：**真机停止自动流程**，请机主自行进 BIOS/UEFI 关闭后再继续；Hyper-V 虚拟机由机主在虚拟机设置中处理。不要代机主改固件或使用未经验证的注册表“绕过”。

## 3. 选择路线

- 机主想要测试/看界面：优先**界面路线**，最完整也最容易看横幅和日志。
- 明确要无人值守脚本或机主授权由你执行：再看**脚本路线**；两条路线最终都调用同一套 `product/app` 脚本。AI 不应假装自己点了界面或已验证界面。
- 若机器是唯一工作机、生产服务器、存有不可重建的数据，或机主拒绝测试签名副作用：停止部署，建议改用测试 VM/普通无驱动方案；不要用“先装了再说”。

## 4. 安装路线

### A. 界面路线（默认）

1. 先确认解压完整：根目录有 `启动机械盘加速.cmd`，`app\driver\blockcache.sys`、`app\driver\blockcache-test.cer`、`app\ui.ps1` 等均在。
2. 请机主保存工作、准备重启；说明测试签名和格式化风险。由机主决定何时开始。
3. 启动（会显示 UAC 提示，机主点“是”）：

```powershell
Start-Process -FilePath '.\启动机械盘加速.cmd'
```

4. 引导机主在向导里：选择**已确认可清空的缓存盘** → 选择目标盘 → 设置容量（默认 32 GiB，256 MiB–1 TiB 内；还受可用磁盘空间/内存安全上限限制）→ 阅读并确认。真机界面会弹出测试签名确认框，**必须由机主自己阅读并勾选**；你不要替机主勾选或绕过。
5. 等待任务完成。若界面说需要重启，让机主在保存工作后重启；不要在安装过程中关进程、拔盘或强制断电。重启后重开界面，按提示验证。

### B. 脚本路线（仅机主已明确授权时）

以下示例中的磁盘号、盘符、容量都是**占位值**，必须换成预检并获机主确认的值。`CacheDiskNumber` 是整块缓存物理盘的 `Get-Disk` 编号，`TargetDriveLetter` 可写 `F:` 或 `F`，`CacheBytes` 是字节数（32 GiB = `34359738368`）。

```powershell
# 在管理员 Windows PowerShell 中，当前目录为解压目录。
# 真机才需要 -AllowTestSignedPhysical；只在机主已明确同意测试签名后使用。
.\app\install.ps1 -CacheDiskNumber 1 -TargetDriveLetter F: -CacheBytes 34359738368 -AllowTestSignedPhysical
```

Hyper-V 虚拟机按产品预检要求执行；`-AllowTestSignedPhysical` 只是真机测试签名的知情同意开关，不应随意添加。若真机脚本因缺少该参数而拒绝，这是保护，不是 bug，先回到机主确认。`Status=ok`/退出码 0 仍不是最终成功：看结果里的 `rebootRequired`。需要重启就请机主安排重启；没有机主同意不要自行执行 `Restart-Computer -Force`。安装日志在 `%ProgramData%\BlockCache\logs\install-*.log`，运行状态在 `%ProgramData%\BlockCache\state.json`。

## 5. 重启后的验证

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\ai-diagnose.ps1
Get-ChildItem "$env:ProgramData\BlockCache\logs" -Filter *.log | Sort-Object LastWriteTime -Descending | Select-Object -First 5 Name,LastWriteTime,Length
```

逐项确认并把证据告诉机主：

- `state.json` 的 `status` 是 `running`（少数旧状态可被界面刷新为 running；以界面实际为准），`targetDriveLetter`/`cacheDriveLetter` 正确。
- 新包内 `app\driver\blockcache.sys` 的 SHA-256 与安装结果/界面显示的驱动一致；服务 `bcok3` 为 `Running`，启动类型符合产品预期。`ai-diagnose` 会输出随包驱动的实际哈希与 `VERSION.txt` 预期是否一致，并对比随包与已安装驱动哈希。
- **当前启动**的测试签名已生效（不是只设了下次生效）；真机 Secure Boot 已关。若界面仍提示测试签名被拒绝，先看是否未重启或 SecureBoot 仍开。
- 界面显示加速运行，并让机主对目标盘做几次普通读取后观察命中数/命中率上升；`清空缓存`、`重置统计` 仅在运行中且 L2 就绪时可用。`pending_reboot` 是正常等待重启，不应当作失败重装。
- 不要仅凭服务 `Running` 就承诺“实际命中正常”；要由界面指标/机主实际体验确认。

## 6. 出问题怎么定位、怎么改

原则：**先保存症状和日志，再试低风险修复；每次只改一项并记录结果；不要重复运行安装/重新配置来掩盖问题**（会再次格式化缓存盘）。读 `%ProgramData%\BlockCache\state.json` 只提取状态、版本、盘符、错误相关字段；日志在 `%ProgramData%\BlockCache\logs\`，后台任务在 `%ProgramData%\BlockCache\jobs\`。

| 症状/证据 | 先检查什么 | 安全的处理 |
| --- | --- | --- |
| 双击无界面/闪退 | `ui-*.log` 最后错误；PowerShell 能否启动；解压是否完整、文件是否被“来自网络”阻止 | 先确认 ZIP 校验值；在属性里解除锁定后重新解压到新目录，保留原日志。不要手删驱动。仍失败就收集日志反馈。 |
| 安装后尚未加速/`pending_reboot` | 是否已重启；`ai-diagnose` 的当前 testsigning 和服务状态 | 请机主保存工作后正常重启；重开界面检查。不要连续强制重启。 |
| 提示测试签名被拒 | Secure Boot 是否仍开、是否重启过、是否真机 | 真机由机主在固件关 Secure Boot；确认已重启；错误仍在则反馈。不要用改注册表方式绕过。 |
| 界面有“重试启动缓存”/失败横幅 | `state.lastError`、该任务 `install`/`startup`/`ui` 日志中的第一条真实错误 | 若只是附加超时，可让机主在界面点“重试启动缓存”或修复；驱动版本过旧可在界面“更新驱动”后重启。不要直接手改服务或替换已加载的 `.sys`。 |
| 容量控件禁用/旧驱动 | 已安装驱动哈希与版本；界面是否有“更新驱动” | 按产品界面更新驱动，成功后重启才可自定义容量。不要将旧 `blockcache.bin` 当空文件覆盖。 |
| 提示容量不足/内存限制 | 候选盘大小与可用空间；物理内存；请求的 `CacheBytes` | 保持独立空缓存盘，容量在其允许范围调小；不要改盘分区或凑容量。至少约 273 MiB 空盘才能建立，默认 32 GiB 若放不下需显式设更小值。 |
| 停止失败/1052 | 该驱动是启动型 PnP 过滤驱动，服务管理器直接停可能返回 1052 | 用界面“停止加速”或“删除任务/卸载驱动”，按提示重启生效；不要强删 `blockcache.bin` 或 `sc query` 后就认为没停。 |
| 检测到残留驱动 | 界面是否只允许“清理并卸载”；服务/过滤器是否仍存在 | 让界面走清理卸载，按提示重启使释放彻底。之后重跑只读诊断确认，不要把“服务消失”当成文件已释放。 |
| 扩容中断/提示“恢复扩容” | 界面横幅、job 日志、`state.status`；是否仍配置旧容量 | 用界面“恢复扩容”继续，完成并重启前不要编辑/替换 `blockcache.bin`。不要直接跑 `resize.ps1` 猜参数。 |
| 界面无法打开/重启后黑屏或循环启动异常 | 是否还能进安全恢复环境；是否刚装/升级驱动 | **先止损，不重装**：虚拟机回检查点；真机用系统还原点/最近一次正确配置，或按产品说明进 WinRE 清理；保留日志/症状供反馈。具体见下一节。 |

其他注意事项：

- 不要从网上随便下载“更老的稳定版驱动”覆盖当前驱动；旧驱动可能读不了 v3 容量布局。升级以同一 Release 的界面/脚本流程为准。
- 真要改代码，不要在原安装目录里直接热替换正在使用的驱动；先复制源码/生成新包/新测试机验证，见第 9 节。
- 如果同一现象重试两次仍失败，停止反复折腾，转入反馈流程。反复重启/重试可能扩大风险且丢失现场。

## 7. 回退与清理

### 正常可进入 Windows

1. **先保存工作、不要删除目标盘/缓存盘上的个人文件。** 打开主界面，使用“停止加速”或“删除任务/卸载驱动”；按向导卸载驱动服务/卷过滤并清理配置，按提示重启。若确定不再需要缓存文件并已备份缓存盘上的任何数据，可选择同时删除 `blockcache.bin`（仅在缓存成功关闭时可用）。目标盘不需要格式化。
2. 在管理员 PowerShell 重跑只读诊断：`powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\ai-diagnose.ps1`。确认 `bcok3` 服务不存在、系统卷 `UpperFilters` 不再含 `bcok3`。卸载后文件残留通常是已安排重启后删除，重启再查。
3. 程序**不会自动**删除测试证书或关闭 testsigning。若机主明确要恢复原状：打开 `certmgr.msc`，只在“受信任的根证书颁发机构”和“受信任的发布者”里删除与 BlockCache 测试驱动对应、确认属于本包安装的那一张 `BlockCache Test Driver` 证书；若其他软件也依赖同名或同一证书，先查清楚，不要误删。不要动不认识的证书。
4. 管理员执行 `bcdedit /set testsigning off`，重启。若机主不需要测试签名且没有其他测试签名软件再这样做；关闭后其他测试签名驱动也会无法加载。Secure Boot 的恢复由机主进入 UEFI/BIOS 开启，确认不需要本测试驱动后再开。仅回退 BlockCache 不要求恢复 Secure Boot；以机主安全策略为准。
5. 卸载后目标盘数据可正常读取；缓存丢失只影响加速，不应损坏目标盘。若目标盘本身出现异常，停止所有缓存/磁盘操作，优先走数据恢复流程。

### 无法正常进入 Windows（少见的启动异常）

- **测试虚拟机**：首选恢复安装前检查点；这是最干净、最推荐的回退。恢复检查点会丢掉虚拟机里之后的改动，先告知机主。
- **真机**：不要盲目再次强制安装/重启或手工删除系统文件。若还能进系统，优先正常卸载；若不能，使用机主已有的系统还原点/备份恢复，或进入 Windows 恢复环境（WinRE）。Windows 启动修复/系统还原/最近一次正确配置是低风险选项。若需要离线删除 `bcok3` 启动型过滤驱动，属于高风险注册表/驱动修复，必须让熟悉 Windows 恢复的机主或专业人员操作，先备份或使用已有的系统恢复介质；不要依据猜测的注册表路径给通用命令。恢复后保留 `%ProgramData%\BlockCache` 下日志，再用脱敏工具反馈。

## 8. 让 AI 帮你提 GitHub Issue

目标仓库：<https://github.com/TerebiSAMA/blockcache>。报告故障用 Bug 表单，兼容/安装用兼容性表单，建议用建议表单；**安全问题不要公开提交**，请机主使用 <https://github.com/TerebiSAMA/blockcache/security/advisories/new> 私密报告，草稿里也不要写利用细节或密钥。

### 8.1 先把症状写清楚

至少写全：发生了什么（界面原文/错误码）、实际结果与期望结果、前后步骤能否复现、多久一次、是否重启后出现、系统版本/真机或 VM。不要只写“用不了”“驱动坏了”。先搜是否已有同类 Issue，避免重复；补充到已有 Issue 也可以。不提 AI 工具的机主可以直接在 <https://github.com/TerebiSAMA/blockcache/issues/new/choose> 选择表单填写。

### 8.2 用自带工具生成脱敏草稿（默认不联网发布）

在解压目录执行（参数文本按实际替换；引号内换行可用 PowerShell 的 here-string）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\ai-report.ps1 `
  -Kind bug -Title "重启后界面显示驱动测试签名被拒绝" `
  -Symptom "Windows 10 22H2 真机；安装完成已重启，界面具体提示……" `
  -Steps "解压→启动→选择缓存盘 X→重启→打开界面" `
  -Expected "界面显示加速运行" `
  -Tried "已确认 Secure Boot 关闭；已重试界面按钮；仍出现相同提示" `
  -OutputPath .\my-issue.md
```

- `-Kind` 支持 `bug`、`compatibility`、`suggestion`、`other`。不要用标题只写“求助”。工具会把标题加 `[用户反馈][AI]` 标记并附带自动只读诊断；生成的是 Markdown 草稿，首行 `# …` 就是最终完整 Issue 标题，末尾带提交工具标记。默认路径在 `%TEMP%\BlockCache-feedback\`（示例用 `-OutputPath .\my-issue.md` 指定便于审阅的文件），不会发网络请求。
- 自动脱敏常见用户名、本机/UNC 路径（UNC 路径可含空格）、邮箱、IP、私钥，以及密码/口令（含带空格或引号的值）、`client_secret`、`refresh_token`、`access_token`、AWS/Azure 等常见访问凭据字段。同一行命中凭据字段时可能隐去该行后续文字；多行私钥/证书、图片、特殊编码或未识别的字段名仍可能漏掉。它不能保证找出所有商业机密或特殊格式；**公开前通读一遍草稿**，删去客户名、内部主机名、未公开项目名等。只读摘录最多取日志尾部最近的错误关键词行，不要上传完整内存转储/大段日志/数据库文件；确需更多日志，只截取相关错误并手动脱敏。
- 优先用工具自动收集诊断，比让机主复制整份 `ai-diagnose` 原始输出到 Issue 更不容易泄露不重要细节。

### 8.3 只有机主明确同意“公开提交”后，才发布

默认草稿完成即停止，把标题和草稿内容/路径给机主审阅。机主同意公开提交后，只提交刚才审阅的同一个文件（示例路径按实际替换；不要重跑生成参数，否则会重新采集并改写草稿）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\ai-report.ps1 `
  -Submit -DraftPath .\my-issue.md
```

`-Submit` 必须与 `-DraftPath` 一起用，且只接受带完整标题首行和工具末尾标记的反馈草稿。它发送该 Markdown 文件已审阅的正文原文，不会重新采集、重新生成、重新格式化或覆盖草稿，因此两次命令之间新出现的日志不会插入已审阅正文；若审阅时修改过草稿，提交的就是修改后的版本。若想改内容，重新生成一份草稿并再次审阅。单独的 `-Submit` 或把 `-Submit` 与 `-Title`/`-Symptom` 等生成参数混用会被参数绑定拒绝；不要把“生成成功”当成“已提交”。审查完成后它调用本机已登录的 GitHub CLI（`gh auth status` 确认，勿打印 token）；若没有 `gh` 但当前进程已有 `GH_TOKEN`/`GITHUB_TOKEN`，会通过 GitHub REST API 发布同一份草稿正文。成功时记录返回的 Issue URL 给机主；失败时工具会返回非零、保留草稿并说明原因——不要把失败说成已提交。网络失败时把草稿交给机主手动粘贴到 <https://github.com/TerebiSAMA/blockcache/issues/new/choose>。若需要 AI 安装 `gh` 或让机主登录，先征得同意，不要让机主把令牌贴在聊天里。

已发布后：把 Issue 链接回复给机主，建议其到 GitHub 关注 Issue 获取维护者回复；不要承诺具体修复时限。不要把同一个报告反复发多个 Issue。维护者需要补充材料时，等机主同意后再追加到原 Issue。

## 9. 修改代码、重新构建与回退

仓库采用 [MIT License](LICENSE)，欢迎 Fork/修改/重分发。修改前先复制一份可用 ZIP 或建立分支；回退就是恢复旧版目录/旧分支，不要覆盖唯一的旧驱动副本。

- `src\`：内核驱动 C 源码；`tests\`：测试；`product\app\`：WPF/界面和部署脚本资源；`product\启动机械盘加速.cmd`：启动入口；`docs\`：设计资料；`tools\`：打包与发布工具。`build\`、`dist\`、`.sys`、`.cer` 和预置工具链被 `.gitignore` 排除：新鲜克隆没有运行二进制，测试 ZIP 请从 Releases 下载。
- 驱动构建：根目录 `build.bat` 按脚本内固定路径查找 `tools\llvm\bin\clang-cl.exe`、`tools\wdk\c`、`tools\sdkcpp\c`（脚本使用 WDK 10.0.26100.0 头文件/库），没有预置工具链时需自行按脚本提示备齐对应 LLVM、Windows Driver Kit/SDK 与 Python。成功后运行 `sign.ps1`：它在当前用户证书存储生成/复用测试证书，签 `build\blockcache.sys` 并导出公钥 `build\blockcache-test.cer`。Windows 测试签名或打包前的 Authenticode 校验仍要求本机信任这张证书；**只在你打算构建并测试自己的驱动时**，可在仓库根把导出的公钥加入当前用户的“受信任的根证书颁发机构”和“受信任的发布者”，再核对签名状态（首次需信任，命令不需要私钥；不要在不懂其含义的机器上照做，也不要动无关证书）：

  ```powershell
  Import-Certificate -FilePath .\build\blockcache-test.cer -CertStoreLocation Cert:\CurrentUser\Root
  Import-Certificate -FilePath .\build\blockcache-test.cer -CertStoreLocation Cert:\CurrentUser\TrustedPublisher
  Copy-Item .\build\blockcache.sys .\build\blockcache-public.sys
  Get-AuthenticodeSignature .\build\blockcache-public.sys | Format-List Status,StatusMessage,SignerCertificate
  ```

  若 `tools\package.ps1` 仍报 `Authenticode 状态不是 Valid`，先查签名者、时间戳和信任存储，不要绕过校验。**PFX/私钥不得导出、提交到仓库、上传 Release 或发给用户**，只分发公钥和签名产物。
- 重新打包（会重新生成驱动，不要跳过哈希校验）：`tools\package.ps1` 当前把原发布驱动的 SHA-256 和 `driver_build=2026-12-22` 写成校验常量，并要求输入为 `build\blockcache-public.sys`。因此重新签名后先把新的 `build\blockcache.sys` 复制为 `build\blockcache-public.sys`，更新 `tools\package.ps1` 的 `$expectedDriverSha` 与构建日期（以及需要的版本号），再在仓库根运行 `powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\package.ps1 -Version 你的版本`；成功输出 `dist\机械盘加速`，根目录是 `启动机械盘加速.cmd` 与 `app\`。若保留原驱动不变，可跳过构建/签名，直接用对应的原版包作输入。
- 生成可分发 ZIP：在仓库根运行 `powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\pack-release.ps1 -BasePackage .\dist\机械盘加速 -Version v你的版本`。它核对驱动/证书哈希与 `VERSION.txt`，叠加本仓库的 README、AI 手册、许可和 AI 工具，输出 `dist\BlockCache-<版本>-win-x64.zip` 与 `SHA256SUMS.txt`。发布后把 README 的 SHA-256 行更新为新 ZIP 的值并上传该 ZIP 与校验文件；不要在上传后悄悄覆盖同标签的资产。
- 修改界面/脚本：改 `product\app\`，先跑仓库测试，再用 `tools\package.ps1` 重新打包并按上一条生成 ZIP；在独立目录、新的测试 VM/检查点验证。不要直接改已安装的 `%ProgramData%` 下运行状态来“打补丁”。
- 修改后有两条回退路线：一是恢复修改前的源码/重新打包旧版；二是按第 7 节卸载当前测试驱动并清理证书/testsigning。发布 Fork 时请用自己的仓库地址替换 README/模板/`tools\ai-report.ps1` 中的 `TerebiSAMA/blockcache`（以及 Issue 表单链接），使用不同版本号/Release 标签，并保留原始 MIT 许可声明，避免用户把 Fork 当上游正式发布；如果愿意贡献回来，请向上游开 Pull Request 并写清改动、验证环境与回退方式。

## 10. 停下来向机主确认的情况

- 不确定哪个是空缓存盘、缓存盘不是独立固定盘、或可能有数据；Secure Boot/测试签名/驱动策略受限；机主不同意安全副作用。
- 需要重启、需要改固件、需要格式化、需要安装工具或需要公开发 Issue，而机主尚未明确同意。
- 同一故障两次尝试仍失败、出现启动异常/蓝屏/文件系统错误、或日志含无法脱敏的敏感信息。
- 你要解释验证结果或风险给非技术机主：说人话，给出“现在状态—证据—下一步—如何撤销”，不要只甩一串命令。

---

**记住：先只读预检，再让机主知情决定；不替机主猜盘/格式化/重启；结果要有证据，失败要留下脱敏报告并知道怎么回退。** 维护与更新以 <https://github.com/TerebiSAMA/blockcache> 为准。
