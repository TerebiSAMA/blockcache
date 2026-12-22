# 机械盘加速（BlockCache）

面向 Windows 10/11 x64 的块级只读缓存：用一块 SSD 为机械硬盘（数据卷）做 L2 读缓存，加速 4 KiB 随机读与顺序读。
仓库包含内核过滤驱动源码、整盘缓存管理界面（PowerShell + WPF）以及构建与测试脚本。

> 当前版本：**v1.0.2 测试签名预览版**。驱动使用自签名测试证书（`BlockCache Test Driver`），**没有**微软正式签名，仅在开启 Windows 测试签名、关闭 Secure Boot 并信任该证书的机器上运行。请只在测试机上使用。

## 工作原理

- **卷过滤驱动**（`src/`）：挂接到目标卷的设备栈顶，拦截 `IRP_MJ_READ / WRITE / DEVICE_CONTROL / POWER` 等。
  - 读：查 L1 内存哈希表 + L2 缓存盘块映射，命中直接从缓存返回；未命中转发下层，并在完成后回填缓存。
  - 写：全部直通（write-through），并使覆盖到的缓存块失效，不改变目标盘数据语义。
  - L2 布局：缓存盘根目录 `blockcache.bin`，v3 超级块 + 8 字节/块索引 + 4 KiB 对齐数据区，支持整盘非 2 的幂块数（如 465.75 GiB）。
  - 故障策略：L2 IO 错误时该卷自动 bypass 永久直通；掉电/损坏时拒绝损坏索引并重建缓存。
- **管理端**（`product/`）：整盘初始化/格式化缓存盘、选择目标盘、设置缓存容量（256 MiB–1 TiB，或「设为最大」）、运行中调整容量、开始/停止加速、清空缓存、重置统计、实时命中率/吞吐曲线、旧驱动升级、卸载清理。
- **兼容性**：旧 v2 缓存文件继续按 v2 布局打开；新建/重配置/扩缩容后的文件使用 v3。

## 目录结构

| 路径 | 内容 |
| --- | --- |
| `src/` | 驱动源码（`driver.c`、`l2.c`、`l2layout.h`、`blockcache.h`、`reloc.c`） |
| `product/` | 产品脚本与界面（`启动机械盘加速.cmd`、`app/` 下的安装、扩容、卸载、UI 等脚本） |
| `product/app/README.txt` | **完整用户手册**（安装、向导、容量调整、选项、卸载、测试签名要求、限制） |
| `tests/` | 产品回归（`product-unit.ps1`、`ui-smoke.ps1`）与开发期测试床脚本（`tests/README.md`） |
| `docs/M0-设计文档.md` | 最早的设计文档（架构/IRP 表/里程碑；与当前实现存在演进差异） |
| `tools/package.ps1`、`tools/setdllc.py` | 测试包打包校验脚本、PE `DllCharacteristics` 修正工具 |
| `build.bat`、`sign.ps1` | 驱动构建与测试签名脚本 |

## 构建驱动

构建需要（均因体积原因不随仓库分发）：

- 便携 LLVM（`clang-cl.exe`、`lld-link.exe`）放到 `tools/llvm/bin/`
- WDK 10.0.26100 的 km 头文件与库：`tools/wdk/c/Include/10.0.26100.0/{km,km/crt,shared}`、`tools/wdk/c/Lib/10.0.26100.0/km/x64/`
- Windows SDK 10.0.26100 的 shared 头文件：`tools/sdkcpp/c/Include/10.0.26100.0/shared/`
- Python（`tools/setdllc.py` 用于把链接产物的 `DllCharacteristics` 修正为 `0x4160`）

```bat
build.bat
```

产物为 `build\blockcache.sys`。随后测试签名（不需要管理员）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\sign.ps1
```

`sign.ps1` 在 `Cert:\CurrentUser\My` 创建或复用证书 `CN=BlockCache Test Driver`，签名 `build\blockcache.sys` 并导出公钥 `build\blockcache-test.cer`。

### 打包测试包（维护者）

`tools/package.ps1` 把 `product/`、签名后的驱动与测试证书打成 `dist\机械盘加速` 测试包，并在打包时检查：脚本 BOM/LF、禁止私钥文件、禁止内容（工作区路径、占位口令、当前用户名）、驱动 SHA256 固定值、驱动签名者等。**脚本内固定的是 v1.0.2 分发二进制的哈希**；从源码重新构建后哈希会变化，需要先更新 `tools/package.ps1` 中的驱动哈希（以及必要时证书哈希）再打包。仓库不包含预编译的 `.sys`、测试证书或签好名的测试包。

## 安装与使用

完整步骤、注意事项与已知限制见 **`product/app/README.txt`**。简要流程：

1. 准备一块**空**的本地固定磁盘作为缓存盘（会被整盘初始化并格式化为 NTFS，数据永久丢失）；目标盘只做只读加速，不会被格式化。
2. 在测试机启用测试签名：关闭 Secure Boot、`bcdedit /set testsigning on`，把 `sign.ps1` 生成的（或测试包附带的）`blockcache-test.cer` 导入「受信任的根证书颁发机构」与「受信任的发布者」，重启。
3. 双击 `product\启动机械盘加速.cmd`（需要管理员，UAC 同意）；按向导新建任务并重启，重启后驱动自动附加目标卷并打开缓存。
4. 读取目标盘文件两遍，界面命中统计应上升。

脚本方式（管理员 PowerShell；参数以 `install.ps1` 的 `param` 块与脚本内校验为准）：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File product\app\install.ps1 -CacheDiskNumber <N> -TargetDriveLetter <盘符> -CacheBytes <字节数> -AllowTestSignedPhysical
```

（`-AllowTestSignedPhysical` 仅真机需要；不走界面时真机必须显式传入。）

### 清空缓存与重置统计

两项操作只在「加速运行中」且界面检测到就绪的 L2 缓存卷时可用，确认后以异步后台作业 `product/app/cache-ops.ps1` 调用驱动，期间写操作按钮与容量控件禁用（细节见 `product/app/README.txt` 第六节）：

- **清空缓存**（`-Action Invalidate`）：只清空缓存内容与索引，不影响目标盘数据；缓存继续运行，命中率会下降并随访问重新预热。
- **重置统计**（`-Action ResetStats`）：只重置累计命中率与吞吐统计，不清空缓存内容；界面曲线重新开始采样。

## 测试

仓库不包含测试虚拟机与历史证据，只保留脚本：

- 产品回归（当前版本）：`powershell -NoProfile -ExecutionPolicy Bypass -File tests\product-unit.ps1`（单元/脚本契约/打包检查），`tests\ui-smoke.ps1`（离屏 WPF 界面回归）。
  仓库不含 `build\`、`dist\` 产物，`product-unit.ps1` 中依赖 `build\blockcache-shutdown-bounded.sys` / 测试证书与 `dist\机械盘加速\app` 打包产物的 2 项检查在缺少产物时自动跳过，其余检查在源码检出下运行。
- 开发期测试床：见 `tests/README.md` 与 `tests/adversarial-*.ps1`、`bench-fio.ps1`、`selftest.ps1` 等；这些脚本硬编码了 `C:\bc`、`F:`（目标盘）、`H:`（L2 测试文件）等测试环境路径，按需调整后再用。

## 已知限制 / 状态

- 仅支持 Windows 10/11 x64；驱动未做微软正式签名，需要测试签名模式，会显示「测试模式」水印，部分安全软件/反作弊可能拒绝运行。
- 一次只支持一个目标盘；只做读缓存（写直通），不支持延迟写回。
- 界面与脚本依赖 Windows PowerShell 与 WPF，不依赖第三方组件；无内置日志上传。
- 文档与脚本反映测试版（v1.0.2）的开发状态；部分界面操作（清空缓存/重置统计的真实驱动链路、旧驱动升级、虚拟机图形界面截图验收等）的验证程度见 `product/app/README.txt` 末尾。

## 许可

本仓库暂未附开源许可证（默认保留所有权利）。在仓库所有者添加许可证前，请勿假定可以再分发或商用。
