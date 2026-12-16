#Requires -Version 5.1
<#
.SYNOPSIS
    StopWindowsUpdate - 彻底管理/关闭 Windows 10/11 自动更新（支持家庭版、防看门狗复活、修复“更新并关机”卡死、一键恢复）
.DESCRIPTION
    解决 Windows 10/11（含 24H2/25H2 家庭版）自动更新的四大痛点：
      1. 家庭版忽略组策略 (Policies\WindowsUpdate) -> 同步启用原生长期暂停更新机制
      2. 看门狗服务 WaaSMedicSvc 自动复活 wuauserv -> 同步禁用看门狗与计划任务
      3. 开始菜单卡死在“更新并关机 / 更新并重启” -> 重置 ShutdownFlyoutOptions 并清理 USOPrivate 状态库
      4. 自动覆盖显卡/网卡驱动引发蓝屏 -> 禁用驱动推送并锁定当前大版本
.PARAMETER Action
    非交互模式操作：Menu (默认) | Status | PauseOnly | FullDisable | FixPowerMenu | CleanCache | Restore
.PARAMETER PauseYears
    暂停更新年数（默认 10 年，建议 1~20 年）
.EXAMPLE
    .\StopWindowsUpdate.ps1
    .\StopWindowsUpdate.ps1 -Action Status
    .\StopWindowsUpdate.ps1 -Action FullDisable -PauseYears 10
    .\StopWindowsUpdate.ps1 -Action Restore
#>

[CmdletBinding()]
param(
    [ValidateSet('Menu', 'Status', 'PauseOnly', 'FullDisable', 'FixPowerMenu', 'CleanCache', 'Restore')]
    [string]$Action = 'Menu',

    [ValidateRange(1, 30)]
    [int]$PauseYears = 10
)

$ErrorActionPreference = 'Continue'
$ScriptVersion = '1.0.0'
$ScriptPath = $PSCommandPath
$ScriptDir = $PSScriptRoot
$BackupRoot = Join-Path $ScriptDir 'backups'

# ---------------------------------------------------------------------------
# 权限检查与自动提权 (UAC)
# ---------------------------------------------------------------------------
function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-SelfElevate {
    if (Test-IsAdmin) { return }
    Write-Host '[*] 需要管理员权限，正在请求 UAC 提权...' -ForegroundColor Yellow
    $argList = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', "`"$ScriptPath`"",
        '-Action', $Action,
        '-PauseYears', $PauseYears
    )
    try {
        Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs
    } catch {
        Write-Host '[!] 提权被取消，请右键选择“以管理员身份运行”。' -ForegroundColor Red
        Start-Sleep -Seconds 3
    }
    exit
}

# 仅在需要修改系统或打开菜单时强制提权；纯 Status 查询也建议管理员以完整读取
if (-not (Test-IsAdmin)) {
    Invoke-SelfElevate
}

# ---------------------------------------------------------------------------
# 辅助输出函数
# ---------------------------------------------------------------------------
function Write-Section([string]$Title) {
    Write-Host ''
    Write-Host "================ $Title ================" -ForegroundColor Cyan
}

function Write-Ok([string]$Msg)   { Write-Host "  [OK] $Msg" -ForegroundColor Green }
function Write-Warn([string]$Msg) { Write-Host "  [!!] $Msg" -ForegroundColor Yellow }
function Write-Info([string]$Msg) { Write-Host "  [--] $Msg" -ForegroundColor Gray }
function Write-Err([string]$Msg)  { Write-Host "  [XX] $Msg" -ForegroundColor Red }

function Get-OsMeta {
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
    $build = [int]($cv.CurrentBuild)
    $product = if ($build -ge 22000) { 'Windows 11' } else { 'Windows 10' }
    $displayVer = if ($cv.DisplayVersion) { $cv.DisplayVersion } else { $cv.ReleaseId }
    $edition = if ($cv.EditionID) { $cv.EditionID } else { 'Unknown' }
    return [PSCustomObject]@{
        ProductName    = $product
        DisplayVersion = $displayVer
        EditionID      = $edition
        CurrentBuild   = $build
        UBR            = $cv.UBR
        IsHome         = ($edition -match '^Core')
    }
}

function Backup-RegistryState {
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $dir = Join-Path $BackupRoot $stamp
    New-Item -ItemType Directory -Path $dir -Force | Out-Null

    $targets = @{
        'wu_ux_settings.reg'   = 'HKLM\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
        'wu_orchestrator.reg'  = 'HKLM\SOFTWARE\Microsoft\WindowsUpdate\Orchestrator'
        'wu_autoupdate.reg'    = 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update'
        'wu_policies.reg'      = 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
    }
    foreach ($file in $targets.Keys) {
        $regKey = $targets[$file]
        $outFile = Join-Path $dir $file
        reg export $regKey $outFile /y 2>&1 | Out-Null
    }
    Write-Info "已备份当前更新相关注册表到: $dir"
}

# ---------------------------------------------------------------------------
# 核心模块 1：暂停更新 + 锁版本 + 禁驱动推送（温和模式，家庭版同样生效）
# ---------------------------------------------------------------------------
function Set-PauseAndSafePolicies([int]$Years = 10) {
    $os = Get-OsMeta
    $days = $Years * 365
    $startUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $endUtc = (Get-Date).ToUniversalTime().AddDays($days).ToString('yyyy-MM-ddTHH:mm:ssZ')

    # 1. 原生暂停更新机制（对 Home / Pro / Enterprise 全部生效，看门狗不会覆盖）
    $uxPath = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
    New-Item -Path $uxPath -Force | Out-Null
    Set-ItemProperty -Path $uxPath -Name 'FlightSettingsMaxPauseDays'   -Value $days     -Type DWord
    Set-ItemProperty -Path $uxPath -Name 'PauseFeatureUpdatesStartTime' -Value $startUtc -Type String
    Set-ItemProperty -Path $uxPath -Name 'PauseFeatureUpdatesEndTime'   -Value $endUtc   -Type String
    Set-ItemProperty -Path $uxPath -Name 'PauseQualityUpdatesStartTime' -Value $startUtc -Type String
    Set-ItemProperty -Path $uxPath -Name 'PauseQualityUpdatesEndTime'   -Value $endUtc   -Type String
    Set-ItemProperty -Path $uxPath -Name 'PauseUpdatesStartTime'        -Value $startUtc -Type String
    Set-ItemProperty -Path $uxPath -Name 'PauseUpdatesExpiryTime'       -Value $endUtc   -Type String
    Write-Ok "已启用原生暂停更新，截止时间: $endUtc（共 $Years 年）"

    # 2. 禁止驱动覆盖 & 锁定当前大版本 & 禁止 OS 升级
    $wuPolicy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
    $auPolicy = "$wuPolicy\AU"
    $osUpgrade = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\OSUpgrade'
    New-Item -Path $auPolicy -Force | Out-Null
    New-Item -Path $osUpgrade -Force | Out-Null

    Set-ItemProperty -Path $wuPolicy -Name 'ExcludeWUDriversInQualityUpdate' -Value 1 -Type DWord
    Set-ItemProperty -Path $wuPolicy -Name 'DisableOSUpgrade'                -Value 1 -Type DWord
    if ($os.DisplayVersion) {
        Set-ItemProperty -Path $wuPolicy -Name 'TargetReleaseVersion'     -Value 1                  -Type DWord
        Set-ItemProperty -Path $wuPolicy -Name 'TargetReleaseVersionInfo' -Value $os.DisplayVersion -Type String
        Set-ItemProperty -Path $wuPolicy -Name 'ProductVersion'           -Value $os.ProductName    -Type String
        Write-Ok "已锁定系统大版本: $($os.ProductName) $($os.DisplayVersion)（禁止推送新版本升级）"
    }
    Set-ItemProperty -Path $auPolicy  -Name 'NoAutoRebootWithLoggedOnUsers' -Value 1 -Type DWord
    Set-ItemProperty -Path $osUpgrade -Name 'AllowOSUpgrade'                -Value 0 -Type DWord
    Write-Ok '已禁止 Windows Update 自动覆盖硬件驱动（减少更新引发蓝屏）'
}

# ---------------------------------------------------------------------------
# 核心模块 2：彻底禁用服务、看门狗、策略与计划任务（防反弹）
# ---------------------------------------------------------------------------
function Disable-UpdateServicesAndPolicies {
    # 1. 写入禁止自动更新和禁止连网策略
    $wuPolicy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
    $auPolicy = "$wuPolicy\AU"
    New-Item -Path $auPolicy -Force | Out-Null
    Set-ItemProperty -Path $wuPolicy -Name 'DoNotConnectToWindowsUpdateInternetLocations' -Value 1 -Type DWord
    Set-ItemProperty -Path $auPolicy -Name 'NoAutoUpdate' -Value 1 -Type DWord
    Set-ItemProperty -Path $auPolicy -Name 'AUOptions'    -Value 2 -Type DWord
    Write-Ok '已写入禁用自动更新与离线策略 (NoAutoUpdate=1, DoNotConnect=1)'

    # 2. 停止并禁用更新核心服务 + 看门狗服务 (WaaSMedicSvc)
    $services = @('usosvc', 'wuauserv', 'WaaSMedicSvc', 'bits')
    foreach ($s in $services) {
        Stop-Service -Name $s -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Seconds 1

    foreach ($svc in @('wuauserv', 'usosvc', 'WaaSMedicSvc')) {
        $regPath = "HKLM:\SYSTEM\CurrentControlSet\Services\$svc"
        if (Test-Path $regPath) {
            try {
                Set-ItemProperty -Path $regPath -Name 'Start' -Value 4 -Type DWord -ErrorAction Stop
                sc.exe failure $svc reset= 0 actions= "" 2>&1 | Out-Null
                Write-Ok "已停止并禁用服务: $svc (Start=4)"
            } catch {
                Write-Warn "修改服务 $svc 失败: $($_.Exception.Message)"
            }
        }
    }

    # 3. 禁用可操作的更新/看门狗计划任务
    $taskPaths = @(
        '\Microsoft\Windows\WindowsUpdate\*',
        '\Microsoft\Windows\UpdateOrchestrator\*',
        '\Microsoft\Windows\WaaSMedic\*'
    )
    $disabledCount = 0
    foreach ($tp in $taskPaths) {
        Get-ScheduledTask -TaskPath $tp -ErrorAction SilentlyContinue | ForEach-Object {
            try {
                Disable-ScheduledTask -InputObject $_ -ErrorAction Stop | Out-Null
                $disabledCount++
            } catch {
                # 部分 SYSTEM 保护任务可能返回 Access Denied，已由禁用服务+暂停策略兜底
            }
        }
    }
    Write-Ok "已禁用 $disabledCount 个更新相关计划任务"
}

# ---------------------------------------------------------------------------
# 核心模块 3：清除待重启更新标志 & 修复开始菜单“更新并关机”卡死
# ---------------------------------------------------------------------------
function Clear-PendingUpdateAndFixPowerMenu {
    # 停服务避免边清边写回
    Stop-Service -Name usosvc, wuauserv, bits -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 500

    # 1. 清除 Windows Update 待重启/待提交标志
    $removeKeys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\CommitRequired'
    )
    foreach ($k in $removeKeys) {
        if (Test-Path $k) {
            Remove-Item -Path $k -Recurse -Force -ErrorAction SilentlyContinue
            Write-Ok "已清除待更新标志: $($k.Split('\')[-1])"
        }
    }

    # 2. 重置 Orchestrator Preshutdown 与开始菜单电源按钮标志 ShutdownFlyoutOptions
    $oldOrch = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Orchestrator'
    if (Test-Path $oldOrch) {
        Set-ItemProperty -Path $oldOrch -Name 'Preshutdown' -Value 0 -Type DWord -ErrorAction SilentlyContinue
    }
    $newOrch = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\Orchestrator'
    if (Test-Path $newOrch) {
        Set-ItemProperty -Path $newOrch -Name 'ShutdownFlyoutOptions' -Value 0 -Type DWord -ErrorAction SilentlyContinue
        Write-Ok '已将 ShutdownFlyoutOptions 重置为 0（恢复普通“关机 / 重启”菜单）'
    }

    # 3. 清理 UX 预估更新时间与重启识别时间戳
    Remove-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\StateVariables' -Name 'CurrentRebootRecognitionTime' -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\RebootDowntime' -Name 'DowntimeEstimateLow', 'DowntimeEstimateHigh' -ErrorAction SilentlyContinue

    # 4. 清理 USOPrivate 状态库（抹除历史待装状态记忆，避免反复触发菜单）
    $usoStore = 'C:\ProgramData\USOPrivate\UpdateStore'
    if (Test-Path $usoStore) {
        $dbFiles = @((Join-Path $usoStore 'store.db'), (Join-Path $usoStore 'store.bak')) | Where-Object { Test-Path $_ }
        if ($dbFiles.Count -gt 0) {
            takeown /F $usoStore /A /R /D Y 2>&1 | Out-Null
            icacls $usoStore /grant '*S-1-5-32-544:(OI)(CI)F' /T /C /Q 2>&1 | Out-Null
            foreach ($f in $dbFiles) {
                Remove-Item -Path $f -Force -ErrorAction SilentlyContinue
            }
            Write-Ok '已清除 USOPrivate 历史更新状态库 (store.db)'
        }
    }

    # 5. 清空 SoftwareDistribution\DataStore 队列
    $dataStore = 'C:\Windows\SoftwareDistribution\DataStore'
    if (Test-Path $dataStore) {
        Remove-Item "$dataStore\*" -Recurse -Force -ErrorAction SilentlyContinue
        Write-Ok '已清空 Windows Update 本地队列 (SoftwareDistribution\DataStore)'
    }

    # 6. 刷新开始菜单进程（不影响用户已打开的软件窗口）
    Stop-Process -Name StartMenuExperienceHost -Force -ErrorAction SilentlyContinue
    Stop-Process -Name MusNotification, MusNotificationUx -Force -ErrorAction SilentlyContinue
    Write-Ok '已刷新开始菜单（不会关闭你当前打开的程序）'

    # 7. 诚实提示：检查底层 CBS 是否已有历史遗留补丁等待重启提交
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
        Write-Warn '检测到 CBS\RebootPending=True：说明此前已有补丁写入系统底层组件队列。'
        Write-Warn '该底层队列无法强行抹除，下次重启可能仍会短暂收尾一次旧补丁，但之后不会再自动更新。'
    }
    if (Test-Path 'C:\$WINDOWS.~BT') {
        Write-Warn '检测到 C:\$WINDOWS.~BT 存在（以前预解压的升级缓存，现在已不会自动安装）。'
        Write-Info '如需释放磁盘空间，请使用本工具的“清理缓存”功能或系统磁盘清理 (cleanmgr)。'
    }
}

# ---------------------------------------------------------------------------
# 核心模块 4：安全清理下载缓存与引导清理 C:\$WINDOWS.~BT
# ---------------------------------------------------------------------------
function Clear-UpdateCache {
    Write-Section '清理 Windows 更新下载缓存'
    Stop-Service -Name usosvc, wuauserv, bits -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1

    $dlDir = 'C:\Windows\SoftwareDistribution\Download'
    if (Test-Path $dlDir) {
        cmd /c "rd /s /q `"$dlDir`"" 2>&1 | Out-Null
        if (-not (Test-Path $dlDir)) {
            New-Item -ItemType Directory -Path $dlDir -Force | Out-Null
        }
        Write-Ok '已清理 C:\Windows\SoftwareDistribution\Download'
    }

    $postCache = 'C:\Windows\SoftwareDistribution\PostRebootEventCache.V2'
    if (Test-Path $postCache) {
        Remove-Item "$postCache\*" -Recurse -Force -ErrorAction SilentlyContinue
        Write-Ok '已清理 PostRebootEventCache.V2'
    }

    if (Test-Path 'C:\$WINDOWS.~BT') {
        Write-Warn '发现 C:\$WINDOWS.~BT（通常包含数万个受 TrustedInstaller 保护的系统硬链接）。'
        Write-Info '为避免命令行递归权限耗时过长，将为你打开系统自带“磁盘清理”工具：'
        Write-Info '  步骤：点左下角【清理系统文件】 -> 勾选【临时 Windows 安装文件 / 以前的 Windows 安装】-> 确定。'
        Start-Process -FilePath 'cleanmgr.exe' -ArgumentList '/d C'
        Write-Ok '已启动系统磁盘清理 (cleanmgr.exe)'
    } else {
        Write-Ok '未发现 C:\$WINDOWS.~BT 垃圾升级目录，C 盘很干净。'
    }
}

# ---------------------------------------------------------------------------
# 核心模块 5：一键恢复 Windows 更新默认设置
# ---------------------------------------------------------------------------
function Restore-WindowsUpdateDefaults {
    Write-Section '一键恢复 Windows 更新默认设置'

    # 1. 移除暂停时间配置
    $uxPath = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
    if (Test-Path $uxPath) {
        $pauseProps = @(
            'FlightSettingsMaxPauseDays',
            'PauseFeatureUpdatesStartTime', 'PauseFeatureUpdatesEndTime',
            'PauseQualityUpdatesStartTime', 'PauseQualityUpdatesEndTime',
            'PauseUpdatesStartTime', 'PauseUpdatesExpiryTime'
        )
        foreach ($p in $pauseProps) {
            Remove-ItemProperty -Path $uxPath -Name $p -ErrorAction SilentlyContinue
        }
        Write-Ok '已清除暂停更新设置'
    }

    # 2. 移除限制策略
    $wuPolicy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
    if (Test-Path $wuPolicy) {
        $wuProps = @(
            'ExcludeWUDriversInQualityUpdate', 'DisableOSUpgrade',
            'TargetReleaseVersion', 'TargetReleaseVersionInfo', 'ProductVersion',
            'DoNotConnectToWindowsUpdateInternetLocations'
        )
        foreach ($p in $wuProps) {
            Remove-ItemProperty -Path $wuPolicy -Name $p -ErrorAction SilentlyContinue
        }
    }
    $auPolicy = "$wuPolicy\AU"
    if (Test-Path $auPolicy) {
        foreach ($p in @('NoAutoUpdate', 'AUOptions', 'NoAutoRebootWithLoggedOnUsers')) {
            Remove-ItemProperty -Path $auPolicy -Name $p -ErrorAction SilentlyContinue
        }
    }
    $osUpgrade = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\OSUpgrade'
    if (Test-Path $osUpgrade) {
        Remove-ItemProperty -Path $osUpgrade -Name 'AllowOSUpgrade' -ErrorAction SilentlyContinue
    }
    Write-Ok '已清除 Windows Update 限制策略'

    # 3. 恢复服务启动类型（wuauserv=3 Manual, WaaSMedicSvc=3 Manual, usosvc=2 Auto）
    $restoreMap = @{
        'wuauserv'     = 3
        'WaaSMedicSvc' = 3
        'usosvc'       = 2
    }
    foreach ($svc in $restoreMap.Keys) {
        $regPath = "HKLM:\SYSTEM\CurrentControlSet\Services\$svc"
        if (Test-Path $regPath) {
            Set-ItemProperty -Path $regPath -Name 'Start' -Value $restoreMap[$svc] -Type DWord -ErrorAction SilentlyContinue
            Write-Ok "已恢复服务启动类型: $svc (Start=$($restoreMap[$svc]))"
        }
    }

    # 4. 重新启用计划任务
    $taskPaths = @(
        '\Microsoft\Windows\WindowsUpdate\*',
        '\Microsoft\Windows\UpdateOrchestrator\*',
        '\Microsoft\Windows\WaaSMedic\*'
    )
    $enabledCount = 0
    foreach ($tp in $taskPaths) {
        Get-ScheduledTask -TaskPath $tp -ErrorAction SilentlyContinue | Where-Object { $_.State -eq 'Disabled' } | ForEach-Object {
            try {
                Enable-ScheduledTask -InputObject $_ -ErrorAction Stop | Out-Null
                $enabledCount++
            } catch {}
        }
    }
    Write-Ok "已重新启用 $enabledCount 个计划任务"
    Write-Info '恢复完成！建议重启电脑后即可正常使用 Windows 更新或 Microsoft Store。'
}

# ---------------------------------------------------------------------------
# 核心模块 6：系统更新状态体检报告
# ---------------------------------------------------------------------------
function Show-StatusReport {
    $os = Get-OsMeta
    Write-Section "当前 Windows 更新状态体检 (v$ScriptVersion)"
    Write-Host ("  系统版本 : {0} {1} (Build {2}.{3}, Edition: {4})" -f $os.ProductName, $os.DisplayVersion, $os.CurrentBuild, $os.UBR, $os.EditionID) -ForegroundColor White
    if ($os.IsHome) {
        Write-Info '提示: 当前为家庭版 (Core)，系统会忽略部分组策略，因此“原生暂停 + 禁用看门狗”最为关键。'
    }

    Write-Host ''
    Write-Host '  [1] 核心服务与看门狗状态:' -ForegroundColor Cyan
    foreach ($svcName in @('wuauserv', 'usosvc', 'WaaSMedicSvc')) {
        $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        $startVal = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$svcName" -ErrorAction SilentlyContinue).Start
        $startLabel = switch ($startVal) { 2 { 'Auto' } 3 { 'Manual' } 4 { 'Disabled' } default { "$startVal" } }
        $color = if ($startVal -eq 4 -and $svc.Status -eq 'Stopped') { 'Green' } else { 'Yellow' }
        Write-Host ("      {0,-14} 状态: {1,-8} 启动类型: {2}" -f $svcName, $svc.Status, $startLabel) -ForegroundColor $color
    }

    Write-Host ''
    Write-Host '  [2] 暂停与防升级策略:' -ForegroundColor Cyan
    $ux = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings' -ErrorAction SilentlyContinue
    $wu = Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' -ErrorAction SilentlyContinue
    $au = Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' -ErrorAction SilentlyContinue
    $pauseUntil = if ($ux.PauseUpdatesExpiryTime) { $ux.PauseUpdatesExpiryTime } else { '未设置' }
    $noAuto     = if ($au.NoAutoUpdate -eq 1) { '已禁止 (1)' } else { '未设置' }
    $noDriver   = if ($wu.ExcludeWUDriversInQualityUpdate -eq 1) { '已禁止 (1)' } else { '未设置' }
    $targetVer  = if ($wu.TargetReleaseVersion -eq 1) { "已锁定 ($($wu.TargetReleaseVersionInfo))" } else { '未锁定' }
    $noNet      = if ($wu.DoNotConnectToWindowsUpdateInternetLocations -eq 1) { '已禁止 (1)' } else { '允许' }

    Write-Host "      暂停更新截止 : $pauseUntil"
    Write-Host "      自动更新开关 : $noAuto"
    Write-Host "      自动推送驱动 : $noDriver"
    Write-Host "      大版本锁定   : $targetVer"
    Write-Host "      更新联网策略 : $noNet"

    Write-Host ''
    Write-Host '  [3] 待重启更新 & 开始菜单状态:' -ForegroundColor Cyan
    $flyout = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\Orchestrator' -ErrorAction SilentlyContinue).ShutdownFlyoutOptions
    $wuReboot = Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    $cbsReboot = Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
    $btExists = Test-Path 'C:\$WINDOWS.~BT'

    $flyoutText = if ($null -eq $flyout -or $flyout -eq 0) { '0 (正常: 关机/重启)' } else { "$flyout (异常: 显示更新并关机/重启!)" }
    Write-Host "      开始菜单电源标志 (ShutdownFlyoutOptions) : $flyoutText" -ForegroundColor $(if ($null -eq $flyout -or $flyout -eq 0) { 'Green' } else { 'Red' })
    Write-Host "      Windows Update 待重启 (RebootRequired)   : $wuReboot" -ForegroundColor $(if (-not $wuReboot) { 'Green' } else { 'Red' })
    Write-Host "      底层组件待重启 (CBS RebootPending)       : $cbsReboot" -ForegroundColor $(if (-not $cbsReboot) { 'Green' } else { 'Yellow' })
    Write-Host "      预解压升级目录 (C:\`$WINDOWS.~BT)        : $btExists" -ForegroundColor $(if (-not $btExists) { 'Green' } else { 'Yellow' })
}

# ---------------------------------------------------------------------------
# 主流程入口
# ---------------------------------------------------------------------------
function Invoke-Action([string]$Selected) {
    switch ($Selected) {
        'Status' {
            Show-StatusReport
        }
        'PauseOnly' {
            Write-Section "执行温和模式（暂停 $PauseYears 年 + 禁驱动/大版本升级，不影响微软商店）"
            Backup-RegistryState
            Set-PauseAndSafePolicies -Years $PauseYears
            Clear-PendingUpdateAndFixPowerMenu
            Write-Host ''
            Write-Ok '温和模式已生效！Microsoft Store 可正常使用。'
        }
        'FullDisable' {
            Write-Section "执行彻底停用模式（暂停 $PauseYears 年 + 禁看门狗 + 清待更新标志）"
            Backup-RegistryState
            Set-PauseAndSafePolicies -Years $PauseYears
            Disable-UpdateServicesAndPolicies
            Clear-PendingUpdateAndFixPowerMenu
            Write-Host ''
            Write-Ok '彻底停用完成！自动更新、看门狗与“更新并关机”均已处理完毕。'
            Write-Info '提示: 彻底停用期间 Microsoft Store 可能无法下载应用，需要时运行本工具选“恢复默认”即可。'
        }
        'FixPowerMenu' {
            Write-Section '修复开始菜单卡死在“更新并关机 / 更新并重启”'
            Backup-RegistryState
            Clear-PendingUpdateAndFixPowerMenu
        }
        'CleanCache' {
            Clear-UpdateCache
        }
        'Restore' {
            Backup-RegistryState
            Restore-WindowsUpdateDefaults
        }
    }
}

if ($Action -ne 'Menu') {
    Invoke-Action -Selected $Action
    exit 0
}

# 交互式主菜单
while ($true) {
    Clear-Host
    Write-Host '=====================================================================' -ForegroundColor Cyan
    Write-Host "   StopWindowsUpdate v$ScriptVersion  —  彻底摆脱 Windows 10/11 自动更新" -ForegroundColor White
    Write-Host '   支持家庭版 | 禁用 WaaSMedicSvc 看门狗 | 修复“更新并关机”卡死 | 一键恢复' -ForegroundColor DarkCyan
    Write-Host '=====================================================================' -ForegroundColor Cyan

    Show-StatusReport

    Write-Host ''
    Write-Host '  请选择操作:' -ForegroundColor White
    Write-Host '    [1] 彻底停用自动更新（推荐：暂停10年 + 禁看门狗 + 修开始菜单）' -ForegroundColor Green
    Write-Host '    [2] 温和停用模式（暂停10年 + 禁驱动/大版本，保留微软商店可用）' -ForegroundColor Cyan
    Write-Host '    [3] 仅修复“更新并关机 / 更新并重启”菜单卡死' -ForegroundColor Yellow
    Write-Host '    [4] 清理已下载的更新缓存 / 唤起磁盘清理删除 $WINDOWS.~BT' -ForegroundColor Yellow
    Write-Host '    [5] 一键恢复 Windows 更新默认设置' -ForegroundColor Magenta
    Write-Host '    [0] 退出' -ForegroundColor Gray
    Write-Host ''

    $choice = Read-Host '  请输入编号 (0-5)'
    switch ($choice.Trim()) {
        '1' { Invoke-Action 'FullDisable';  Write-Host ''; Read-Host '按回车返回菜单' }
        '2' { Invoke-Action 'PauseOnly';    Write-Host ''; Read-Host '按回车返回菜单' }
        '3' { Invoke-Action 'FixPowerMenu'; Write-Host ''; Read-Host '按回车返回菜单' }
        '4' { Invoke-Action 'CleanCache';   Write-Host ''; Read-Host '按回车返回菜单' }
        '5' { Invoke-Action 'Restore';      Write-Host ''; Read-Host '按回车返回菜单' }
        '0' { exit 0 }
        default { Write-Warn '无效输入，请输入 0-5。'; Start-Sleep -Seconds 1 }
    }
}
