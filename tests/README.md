# 测试与验收

> 说明：本文件记录驱动开发期（M2 研究期）的测试床流程，脚本里硬编码了 C:\bc、H:（L2 测试文件）、F:（目标盘）等路径；验证对象为 v3 布局驱动及旧版手册流程。当前产品版 v1.0.2 的安装、使用与验收请以仓库根目录 README.md 和 product/app/README.txt 为准。

所有命令默认在 **管理员 PowerShell** 中运行（`install.cmd` / `sc` / `bcdedit` 都需要提权）。
普通权限下这些脚本会以 `Access denied` 失败——这是环境限制，不是驱动 bug。

## 0. 一次性准备

最省事的做法：管理员 PowerShell 里跑两条 `.cmd`，一条管准备、一条管验收。
`.cmd` 内部全部用 `-ExecutionPolicy Bypass -File` 调 `.ps1`，所以**不受系统执行策略影响**
（默认的 `Restricted` 会直接拒绝 `.\xxx.ps1`，报「禁止运行脚本」）。

```powershell
cd D:\blockcache   # 换成你本地的仓库或项目目录

# 1) 准备 + 安装（自提权，会弹 UAC）
.\tests\install.cmd
#    依次做：
#      a. prep-l2.ps1  在 H: 建 32 GiB 缓存文件 H:\bcache.bin
#      b. setup-admin.ps1
#         - 把 build\blockcache-test.cer 导入 LocalMachine\Root 与 TrustedPublisher
#         - bcdedit /set testsigning on
#         - 复制驱动到 %SystemDrive%\bc 并 sc create blockcache（start= demand）

# 2) 重启（测试签名生效）
#    重启后桌面右下角会出现 "测试模式" 水印，属正常

# 3) 验收（自提权）：启动 + selftest + 100 次 load/unload
.\tests\verify.cmd
```

改了驱动源码后**不用重启**（服务是 `start= demand`），重新 staging 即可：

```powershell
.\build.bat ; .\sign.ps1
.\tests\restage.cmd      # 自提权：覆盖 C:\bc\blockcache.sys，然后跑 verify.cmd
```

> 驱动是 `start= demand`，不开机自动加载。必须在 F: 挂载之后再 `sc start`，
> 否则 `\DosDevices\F:` 还不存在，驱动解析不到目标卷，什么都不会挂。
> `verify.cmd` 已经先 `sc start blockcache` 再跑 selftest。

### 手工等价命令（不想用 .cmd 时）

```powershell
.\sign.ps1                                              # 自签名，不需要管理员
powershell -NoProfile -ExecutionPolicy Bypass -File tests\prep-l2.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tests\setup-admin.ps1
# 重启
sc start blockcache
powershell -NoProfile -ExecutionPolicy Bypass -File tests\selftest.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tests\load-unload.ps1 -Cycles 100
```

## 1. M2 验收：控制面 + L2 + 真实读命中

```powershell
.\selftest.ps1
```

期望输出以 `RESULT: ALL PASS` 结尾。脚本检查项：

1. 服务 `blockcache` 状态为 Running
2. `\\.\BlockCacheCtrl` 可打开
3. `GET_VERSION` 返回 `0x00020000`
4. 在 VolumeId 0..5 中找到唯一挂载的卷（只有 F: 会挂）
5. `ENABLE` / `RESET_STATS` / `EXCLUDE` / `INVALIDATE` / `DISABLE` 全部成功
6. `GET_STATS` 返回 14 个计数器
7. `H:\bcache.bin` 打开成功，槽位数为 8,388,608
8. 对同一 4K 块做两次**绕过 Windows 文件缓存**的读：第二次必须是命中
9. 系统内没有设备报 PnP 错误码

第 8 项需要 `F:\bc-test.bin` 存在（至少 4K）。没有就跳过并在输出里标 `[SKIP]`。
换测试文件：`.\selftest.ps1 -DataFile 'F:\some\bigfile.bin' -TestOffset 4096`。

### 手工看统计

```powershell
. .\cachectl.ps1
Get-BCVersion
Get-BCL2Info -VolumeId 1
Get-BCStats  -VolumeId 1
```

`VolumeId` 通常是 1（第一个也是唯一一个挂载的卷）。不确定就用 `selftest.ps1` 的探测逻辑，
或 `Get-BCL2Info` 逐个试 0..5。

## 2. M1 验收：100 次 load-unload

```powershell
.\load-unload.ps1 -Cycles 100
```

脚本会逐轮 `sc start` / `sc stop`，校验每轮 `STATE=RUNNING` 与 `STATE=STOPPED`，
结束后再打开一次 `\\.\BlockCacheCtrl`；全过输出 `RESULT: ALL PASS`。
调试时先 `-Cycles 5`；想看每轮输出加 `-Verbose`。

循环期间另开一个窗口跑 `verifier` 观察（见第 4 节）。

## 3. 性能对比（fio）

缓存打开与关闭各跑一遍同一作业，比较 IOPS：

```powershell
# 基线：禁用缓存
. .\cachectl.ps1
Disable-BC -VolumeId 1
Reset-BCStats -VolumeId 1
fio .\fio\4k-random-read.fio --filename=\\.\PhysicalDrive1 --section=baseline

# 缓存：第一遍预热，第二遍计时
Enable-BC -VolumeId 1
Reset-BCStats -VolumeId 1
fio .\fio\4k-random-read.fio --filename=\\.\PhysicalDrive1 --section=cached
Get-BCStats -VolumeId 1
```

`--filename` 要填 F: 所在的物理盘（本机是 `\\.\PhysicalDrive1`，ST2000DM006）。
记录 `IOPS`、平均延迟、`ReadHitCount/ReadCount`。
**验收线：4K 随机读 IOPS 相对基线有可复现提升，且命中率 > 0。**

## 4. 失效正确性

写入测试文件后，旧数据不应再命中：

```powershell
Reset-BCStats -VolumeId 1
# 用你的写入方式写一个大文件（或直接 cp）
Get-BCStats -VolumeId 1   # InvalidatedBlocks 应 > 0
```

## 5. Verifier（强制）

```powershell
verifier /standard /driver blockcache.sys
# 需要重启才生效；重启后跑上面的所有负载
verifier /query
verifier /reset          # 测完关闭
```

**验收线：`/query` 中 blockcache.sys 的 "Pool Allocations Failed" 等为 0，无 IRQL 报告。**

## 6. 卸载

```powershell
sc stop blockcache
.\uninstall.cmd
bcdedit /set testsigning off
Remove-Item H:\bcache.bin -Force   # 缓存文件，删掉即完全复原
```