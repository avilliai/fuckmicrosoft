# StopWindowsUpdate

> 彻底管理 / 停用 Windows 10 & Windows 11 自动更新的开源脚本工具。
> 零第三方依赖 · 全部源码透明 · 兼容家庭版（Home） · 禁用看门狗防反弹 · 修复“更新并关机”卡死 · 支持一键恢复。

---

## 为什么网上 90% 的“禁用更新脚本”在 Win11 上都会失效？

如果你试过在 `services.msc` 里禁用 `Windows Update`，或者改了组策略，但过两天它又悄悄自己爬起来把电脑更蓝屏，原因通常是这 4 个坑：

1. **看门狗服务偷偷复活**：Windows 10/11 自带 `WaaSMedicSvc`（Windows Update Medic Service），每隔几小时会自动把你禁用的 `wuauserv` 改回“手动”。
2. **家庭版（Home / Core）忽略组策略**：很多教程只改 `HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate`，但家庭版系统根本不认大部分组策略。
3. **开始菜单卡死在“更新并关机 / 更新并重启”**：即使停掉了更新服务，Windows 11 开始菜单电源按钮读的是 `HKLM\SOFTWARE\Microsoft\WindowsUpdate\Orchestrator\ShutdownFlyoutOptions`（值卡在 `10`）以及 `C:\ProgramData\USOPrivate\UpdateStore\store.db` 里的历史状态。
4. **自动推送驱动导致更新蓝屏**：很多“更新必蓝屏”的元凶是 Windows Update 偷偷覆盖了不兼容的显卡 / 网卡 / 芯片组驱动。

**StopWindowsUpdate** 针对这 4 个痛点做了完整闭环处理，并且在修改前会自动备份相关注册表，随时可一键恢复。

---

## 核心功能

| 模式 / 功能 | 做了什么 | 是否影响 Microsoft Store | 适用人群 |
| --- | --- | --- | --- |
| **[1] 彻底停用模式（推荐）** | 原生暂停 10 年 + 禁用 `wuauserv` / `usosvc` / `WaaSMedicSvc` 看门狗 + 禁计划任务 + 锁当前大版本 + 禁驱动推送 + 修复“更新并关机”菜单 | 停用期间 Store 可能无法下载应用（随时可恢复） | 彻底不想再看到任何自动更新 |
| **[2] 温和停用模式** | 原生暂停 10 年（家庭版同样生效）+ 锁当前大版本 + 禁驱动覆盖 + 修复“更新并关机”菜单 | **不影响**，Store / Xbox / WSL 均正常 | 既不想自动更新，又要正常用微软商店 |
| **[3] 仅修复电源菜单卡死** | 重置 `ShutdownFlyoutOptions = 0`、清理 `RebootRequired` / `CommitRequired` / `USOPrivate\store.db` 并刷新开始菜单 | 无影响 | 已经关了更新但菜单还是“更新并关机” |
| **[4] 清理更新缓存** | 清空 `SoftwareDistribution\Download`，若检测到 `C:\$WINDOWS.~BT` 则一键唤起系统 `cleanmgr` 安全清理 | 无影响 | 释放被预下载升级包占用的几个 G 空间 |
| **[5] 一键恢复默认** | 清除暂停与限制策略、恢复三个服务启动类型并重新启用计划任务 | 恢复正常 | 需要手动打安全补丁或使用微软商店时 |

---

## 快速使用

### 方式一：双击一键运行（小白推荐）

1. 点击右上角 **Code → Download ZIP** 下载并解压（或 `git clone` 本仓库）；
2. 直接双击 **`Run.bat`**（会自动弹出 UAC 请求管理员权限）；
3. 根据体检报告和菜单提示输入编号（如 `1` 彻底停用、`2` 温和停用、`5` 一键恢复）回车即可。

### 方式二：PowerShell 命令行模式（适合自动化 / 批量部署）

以管理员身份打开 PowerShell：

```powershell
# 查看当前系统更新与看门狗状态体检
powershell -ExecutionPolicy Bypass -File .\StopWindowsUpdate.ps1 -Action Status

# 彻底停用自动更新（默认暂停 10 年，可自定义 -PauseYears 1~30）
powershell -ExecutionPolicy Bypass -File .\StopWindowsUpdate.ps1 -Action FullDisable -PauseYears 10

# 温和模式（暂停更新 + 禁驱动/大版本，不影响微软商店）
powershell -ExecutionPolicy Bypass -File .\StopWindowsUpdate.ps1 -Action PauseOnly -PauseYears 10

# 仅修复开始菜单卡在“更新并关机 / 更新并重启”
powershell -ExecutionPolicy Bypass -File .\StopWindowsUpdate.ps1 -Action FixPowerMenu

# 清理下载缓存 / 唤起磁盘清理
powershell -ExecutionPolicy Bypass -File .\StopWindowsUpdate.ps1 -Action CleanCache

# 一键恢复 Windows 更新默认设置
powershell -ExecutionPolicy Bypass -File .\StopWindowsUpdate.ps1 -Action Restore
```

---

## 常见问题（FAQ）

**Q：安全吗？会不会把系统搞坏？**
- 全部代码开源可读，仅修改 Windows 更新相关注册表与服务启动项，不触碰系统引导（BCD）或 `WinSxS` 系统文件；
- 每次执行写操作前都会自动把原注册表导出备份到同目录的 `backups/` 文件夹；
- 随时运行工具选择 `[5] 一键恢复默认` 即可完整还原。

**Q：运行后第一次重启，为什么偶尔还是会短暂更新一次？**
- 如果在运行本工具之前，Windows 已经把某个旧补丁写进了底层组件队列（`CBS\RebootPending = True`），那么它会在最后一次重启时完成收尾（脚本体检会明确提示你这一点）。那次收尾结束后，以后就不会再自动下载或安装任何新更新。

**Q：如何安全删除 C 盘残留的 `C:\$WINDOWS.~BT` 升级垃圾目录？**
- 选择菜单 `[4]`，工具会自动帮你打开系统自带的 `cleanmgr`（磁盘清理）→ 点击左下角**「清理系统文件」** → 勾选**「临时 Windows 安装文件 / 以前的 Windows 安装」**点确定即可，无需手动折腾 `TrustedInstaller` 权限。

**Q：支持哪些系统？**
- Windows 10（1809 及以上）与 Windows 11（含 23H2 / 24H2 / 25H2），涵盖家庭版（Home）、专业版（Pro）、企业版（Enterprise）。

---

## 免责声明

长期关闭系统更新可能使设备无法及时获得最新的安全补丁。建议在稳定运行之余，按需手动恢复并选择性安装重要安全更新。本工具按“现状（AS IS）”提供，使用前请确保已保存重要工作。

## License

[MIT License](./LICENSE)
