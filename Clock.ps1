# myDesktopClock - Windows 自带 PowerShell + WPF, 零依赖
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 David Kwan
# 功能: 皮肤(纯色预设 + PNG图片皮肤)/字体/字号自定义, 底色可选透明,
#       设置界面, 时间与日期独立配置, 配置持久化
# 图片皮肤目录结构: skin/<皮肤名>/0.png 1.png ... 9.png s.png(冒号)
#                   可选 skin/<皮肤名>/info.txt: height=60 spacing=4 bg=#1E1E2E|transparent name=显示名
param([switch]$SkipSingleInstance, [string]$ReadyFile = '')   # 重启/提权重启时由旧实例传入
Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName System.Windows.Forms

function global:Write-ClockError([string]$msg) {
    try {
        $p = Join-Path $PSScriptRoot 'clock_error.log'
        $lines = @()
        if (Test-Path $p) { $lines = @(Get-Content -Path $p -Encoding UTF8 -ErrorAction SilentlyContinue) }
        $lines += ('{0} | {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $msg)
        if ($lines.Count -gt 30) { $lines = @($lines | Select-Object -Last 30) }
        [System.IO.File]::WriteAllLines($p, [string[]]$lines, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

# Win32: 贴底/鼠标穿透/时间校准统一桥接
# 不使用 Add-Type 默认 %TEMP% 临时 DLL(可能被杀软或清理工具抢删导致 "未能找到文件 xxx.dll"),
# 改为编译到程序目录固定 DLL, 后续启动直接加载, 避免 Win32 类型偶发缺失
$win32BridgeSrc = @'
using System;
using System.Runtime.InteropServices;
namespace Win32 {
    public static class Native {
        [StructLayout(LayoutKind.Sequential)]
        public struct SYSTEMTIME {
            public ushort wYear, wMonth, wDayOfWeek, wDay, wHour, wMinute, wSecond, wMilliseconds;
        }
        [DllImport("user32.dll")]
        public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
        [DllImport("user32.dll")]
        public static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")]
        public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
        [DllImport("user32.dll")]
        public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);
        [DllImport("kernel32.dll")]
        public static extern bool SetSystemTime(ref SYSTEMTIME st);
        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool OpenProcessToken(IntPtr processHandle, uint desiredAccess, out IntPtr tokenHandle);
        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool GetTokenInformation(IntPtr tokenHandle, int tokenInformationClass, out int tokenInformation, int tokenInformationLength, out int returnLength);
        [DllImport("kernel32.dll")]
        private static extern IntPtr GetCurrentProcess();
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr handle);
        // 当前进程是否可提权: TokenElevationTypeFull(2)=已提权; Limited(3)=管理员组受限令牌, 可经 UAC 提权; Default(1)=普通用户
        public static bool CanElevate() {
            IntPtr token;
            if (!OpenProcessToken(GetCurrentProcess(), 0x0008, out token)) return false;
            try {
                int type, ret;
                if (!GetTokenInformation(token, 18, out type, 4, out ret)) return false;
                return type == 2 || type == 3;
            } finally { CloseHandle(token); }
        }
    }
}
'@
$win32BridgeDll = Join-Path $PSScriptRoot 'myDesktopClock.win32.dll'
if (-not ('Win32.Native' -as [type])) {
    # 优先加载随程序预编译的 DLL
    if (Test-Path $win32BridgeDll) {
        try { Add-Type -Path $win32BridgeDll -ErrorAction Stop }
        catch { Write-ClockError ('AddType load: ' + $_.Exception.Message) }
    }
    # 兜底: 用 CodeDom 编译到程序目录(不经 %TEMP%)并加载
    if (-not ('Win32.Native' -as [type])) {
        try {
            $cp = New-Object System.CodeDom.Compiler.CompilerParameters
            $cp.CompilerOptions = '/nologo /target:library'
            $cp.OutputAssembly = $win32BridgeDll
            $cp.GenerateExecutable = $false
            [void]$cp.ReferencedAssemblies.Add('System.dll')
            [void]$cp.ReferencedAssemblies.Add('System.Core.dll')
            Add-Type -TypeDefinition $win32BridgeSrc -CompilerParameters $cp -ErrorAction Stop
        } catch { Write-ClockError ('AddType compile: ' + $_.Exception.Message) }
    }
}

# ================= 配置 =================
$global:scriptPath = $PSCommandPath
$global:jsonPath = Join-Path $PSScriptRoot 'clock_settings.json'
$global:skinDir  = Join-Path $PSScriptRoot 'skin'
$global:iconPngPath = Join-Path $PSScriptRoot 'clock_icon.png'
$global:iconIcoPath = Join-Path $PSScriptRoot 'clock_icon.ico'
$global:syncLogPath = Join-Path $PSScriptRoot 'sync_log.txt'
$global:settingsOpen = $false

# 单实例检查(命名互斥体, 跨权限可靠: 高权限实例的命令行普通权限读不到, 不能用 WMI 查命令行)
# 重启/提权重启的新实例带 -SkipSingleInstance: 此时旧实例可能尚未释放互斥体,
# 新实例会先完成初始化并写 ReadyFile 通知旧实例退出, 再循环等待接管互斥体(见脚本末尾)
$global:singleInstanceMutex = $null
$global:waitMutexAfterInit = $false
$mutexName = 'Global\myDesktopClock_Clock'
$createdNew = $false
try {
    $m0 = New-Object System.Threading.Mutex($true, $mutexName, [ref]$createdNew)
    if ($createdNew) { $global:singleInstanceMutex = $m0 }
    else { try { $m0.Dispose() } catch { } }   # 未取得所有权须立即释放句柄, 否则会引用旧内核对象妨碍其销毁
} catch [System.UnauthorizedAccessException] {
    # 互斥体已存在但当前权限打不开(例如已有管理员实例在运行)
    $createdNew = $false
} catch {
    $createdNew = $true   # 互斥体不可用时不拦截启动
}
if (-not $createdNew) {
    if (-not $SkipSingleInstance) { exit }
    $global:waitMutexAfterInit = $true
}
$global:defaultCfg = @{
    mode          = 'time'
    skin          = '午夜蓝'
    bg            = '#1E1E2E'
    bgTransparent = $false
    timeVis       = $true;  timeFont = 'Consolas';            timeSize = 42; timeColor = '#89B4FA'
    dateVis       = $true;  dateFont = 'Microsoft YaHei UI';  dateSize = 13; dateColor = '#A6ADC8'; dateAlign = 'left'
    showWeekday   = $true;  dateUseSkin = $true; dateImgScale = 60; weekImgScale = 75; weekGap = 8
    imgHeight     = 60;    imgSpacing = 4
    ampmSize      = 50;    ampmGap    = 6;    ampmPos = 100;    ampmSide = 'right'
    opacity       = 0.95;   topmost  = $true;  use24h = $true; showSec = $true
    behindMode    = $false; gap      = 2
    posX          = -1;     posY     = -1
    # 时间校准
    ntpEnabled    = $false; ntpServer = 'ntp.aliyun.com'; ntpInterval = '12h'
    lastSyncTime  = '';     lastSyncResult = ''
    # 开机自启
    autoStart     = $false
}
$global:skins = @{
    '午夜蓝' = @{ bg = '#1E1E2E'; time = '#89B4FA'; date = '#A6ADC8' }
    '极简白' = @{ bg = '#FAFAFA'; time = '#222222'; date = '#888888' }
    '赛博紫' = @{ bg = '#0D0221'; time = '#FF2A6D'; date = '#05D9E8' }
    '森林绿' = @{ bg = '#14231D'; time = '#95D5B2'; date = '#A7C957' }
    '暖阳橙' = @{ bg = '#2B2118'; time = '#FFB703'; date = '#FB8500' }
    '樱粉'   = @{ bg = '#FFF0F5'; time = '#E75480'; date = '#B76E79' }
}

$global:cfg = @{}
$global:jsonHadMode = $false
foreach ($k in $global:defaultCfg.Keys) { $global:cfg[$k] = $global:defaultCfg[$k] }
if (Test-Path $global:jsonPath) {
    try {
        $loaded = Get-Content -Path $global:jsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($k in $global:defaultCfg.Keys) {
            $p = $loaded.PSObject.Properties[$k]
            if ($p -and $null -ne $p.Value) {
                $global:cfg[$k] = $p.Value
                if ($k -eq 'mode') { $global:jsonHadMode = $true }
            }
        }
    } catch { }
}

# 管理员自启任务名: 任务计划程序, 登录时触发, 以最高权限运行(无需 UAC 弹窗)
$global:adminTaskName = 'myDesktopClock'
function global:Test-AdminAutoTask {
    try {
        $t = Get-ScheduledTask -TaskName $global:adminTaskName -ErrorAction SilentlyContinue
        return [bool]$t
    } catch { return $false }
}

# 开机自启状态: HKCU Run(普通权限) 或 任务计划(管理员权限) 任一存在即视为开启
$regAuto = $null
try {
    $regAuto = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'DesktopClock' -ErrorAction SilentlyContinue
} catch { }
$global:cfg.autoStart = ([bool]$regAuto) -or (Test-AdminAutoTask)

# ================= 工具函数 =================
function global:Get-Brush([string]$hex) {
    try { return [System.Windows.Media.SolidColorBrush]::new(
        [System.Windows.Media.ColorConverter]::ConvertFromString($hex)) }
    catch { return [System.Windows.Media.SolidColorBrush]::new(
        [System.Windows.Media.ColorConverter]::ConvertFromString('#CCCCCC')) }
}

function global:Get-Font([string]$name) {
    try { return [System.Windows.Media.FontFamily]::new($name) }
    catch { return [System.Windows.Media.FontFamily]::new('Consolas') }
}

function global:Update-Swatch($btn, [string]$hex) {
    $btn.Background = Get-Brush $hex
    $btn.Foreground = Get-Brush '#FFFFFF'
    $btn.Content = $hex
}

function global:Save-Cfg {
    try {
        $global:cfg | ConvertTo-Json -Depth 3 |
            Set-Content -Path $global:jsonPath -Encoding UTF8
    } catch { }
}

# 读文本文件, 自动识别 UTF-8(BOM) / ANSI(GBK)
function global:Read-TextFile([string]$path) {
    try {
        $bytes = [System.IO.File]::ReadAllBytes($path)
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
            return [System.Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)
        }
        if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
            return [System.Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2)
        }
        return [System.Text.Encoding]::GetEncoding(936).GetString($bytes)
    } catch { return $null }
}

# ================= 时间校准 (NTP) =================
$global:ntpServers = [ordered]@{
    '阿里云       ntp.aliyun.com'      = 'ntp.aliyun.com'
    '腾讯云       ntp.tencent.com'     = 'ntp.tencent.com'
    '国家授时中心 ntp.ntsc.ac.cn'      = 'ntp.ntsc.ac.cn'
    '中国 NTP 池  cn.ntp.org.cn'       = 'cn.ntp.org.cn'
    '微软         time.windows.com'    = 'time.windows.com'
    '国际 NTP 池  pool.ntp.org'        = 'pool.ntp.org'
    '苹果         time.apple.com'      = 'time.apple.com'
}

# 是否管理员身份(SetSystemTime 需要管理员权限)
function global:Test-IsAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return ([Security.Principal.WindowsPrincipal]::new($id)).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

# 当前用户账户能否通过 UAC 提权: 已提权或管理员组受限令牌(Limited)可提权; 普通用户无管理员权限则不可
function global:Test-CanElevate {
    try {
        if (Test-IsAdmin) { return $true }
        if ('Win32.Native' -as [type]) { return [bool][Win32.Native]::CanElevate() }
    } catch { }
    return $false
}

# NTP 查询: 返回 @{ ok; offsetMs; msg } (offsetMs = 本地时钟相对服务器的偏差, 本地快为正)
function global:Sync-TimeFromNtp([string]$server) {
    $r = @{ ok = $false; offsetMs = 0.0; msg = '' }
    try {
        $udp = New-Object System.Net.Sockets.UdpClient
        $udp.Client.ReceiveTimeout = 4000
        $udp.Client.SendTimeout = 4000
        [void]$udp.Connect($server, 123)
        $pkt = New-Object byte[] 48
        $pkt[0] = 0x1B   # LI=0 VN=4 Mode=3(客户端)
        $t0 = [DateTime]::UtcNow
        [void]$udp.Send($pkt, 48)
        $ep = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Any), 0
        $resp = $udp.Receive([ref]$ep)
        $t1 = [DateTime]::UtcNow
        $udp.Close()
        if (-not $resp -or $resp.Length -lt 48) { throw '服务器响应无效' }
        # 服务器发送时间戳: 字节 40-47, 大端
        [uint64]$sec = 0
        for ($i = 40; $i -lt 44; $i++) { $sec = $sec * [uint64]256 + [uint64]$resp[$i] }
        [uint64]$frac = 0
        for ($i = 44; $i -lt 48; $i++) { $frac = $frac * [uint64]256 + [uint64]$resp[$i] }
        $t2 = [DateTime]'1900-01-01 00:00:00Z'   # NTP 纪元, 尾缀 Z 保证 Kind=Utc
        $t2 = $t2.AddSeconds($sec).AddMilliseconds($frac * 1000.0 / 4294967296.0)
        $offsetSec = ($t2.ToUniversalTime() - $t0).TotalSeconds - (($t1 - $t0).TotalSeconds / 2.0)
        $r.offsetMs = [Math]::Round($offsetSec * 1000.0)
        $r.ok = $true
    } catch {
        $r.msg = $_.Exception.Message
        if ($r.msg.Length -gt 80) { $r.msg = $r.msg.Substring(0, 80) }
    }
    return $r
}

# 把 UTC 时间写入系统时钟(需管理员权限)
function global:Set-SystemClockUtc([DateTime]$utc) {
    $st = New-Object 'Win32.Native+SYSTEMTIME'
    $st.wYear = $utc.Year;        $st.wMonth = $utc.Month
    $st.wDay = $utc.Day;          $st.wDayOfWeek = $utc.DayOfWeek
    $st.wHour = $utc.Hour;        $st.wMinute = $utc.Minute
    $st.wSecond = $utc.Second;    $st.wMilliseconds = $utc.Millisecond
    return [Win32.Native]::SetSystemTime([ref]$st)
}

# 执行一次同步: 查询 -> 校准 -> 记录(cfg + sync_log.txt)
function global:Invoke-TimeSync {
    $server = [string]$global:cfg.ntpServer
    $r = Sync-TimeFromNtp $server
    if ($r.ok) {
        if ([Math]::Abs([double]$r.offsetMs) -ge 500) {
            if (-not (Test-IsAdmin)) {
                $r.ok = $false
                $r.msg = '偏差 ' + $r.offsetMs + 'ms, 但需管理员权限才能校准(设置→其他→以管理员模式重新启动)'
            } elseif (-not (Set-SystemClockUtc ([DateTime]::UtcNow.AddSeconds($r.offsetMs / 1000.0)))) {
                $r.ok = $false
                $r.msg = '写入系统时间失败'
            }
        }
    }
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $global:cfg.lastSyncTime = $stamp
    $global:cfg.lastSyncResult = if ($r.ok) {
        ('成功 (偏差 {0:N0} ms)' -f $r.offsetMs)
    } else {
        ('失败 ({0})' -f $r.msg)
    }
    $line = '{0} | {1} | {2}' -f $stamp, $server, $global:cfg.lastSyncResult
    try { Add-Content -Path $global:syncLogPath -Value $line -Encoding UTF8 } catch { }
    Save-Cfg
    return $r
}

# 同步间隔换算
function global:Get-NtpIntervalSpan {
    switch ([string]$global:cfg.ntpInterval) {
        '1w' { return [TimeSpan]::FromHours(168) }
        '1d' { return [TimeSpan]::FromHours(24) }
        default { return [TimeSpan]::FromHours(12) }
    }
}

# 到期检查: 启动后按记录继续同步任务
function global:Check-SyncDue {
    if (-not [bool]$global:cfg.ntpEnabled) { return }
    $last = [DateTime]::MinValue
    try {
        if ([string]$global:cfg.lastSyncTime) {
            [void][DateTime]::TryParse([string]$global:cfg.lastSyncTime, [ref]$last)
        }
    } catch { }
    if (((Get-Date) - $last) -ge (Get-NtpIntervalSpan)) { Invoke-TimeSync | Out-Null }
}

# 同步日志尾部(倒序)
function global:Get-SyncLogTail([int]$n = 8) {
    if (-not (Test-Path $global:syncLogPath)) { return @() }
    $lines = @()
    try { $lines = @(Get-Content -Path $global:syncLogPath -Encoding UTF8 -ErrorAction SilentlyContinue) } catch { }
    if ($lines.Count -eq 0) { return @() }
    $tail = @($lines | Select-Object -Last $n)
    [array]::Reverse($tail)
    return $tail
}

# ================= 开机自启 =================
# 普通权限: HKCU\Run 键, 登录时由资源管理器以普通权限启动(UAC 限制, 无法自动继承管理员权限)
# 管理员模式: 任务计划程序 myDesktopClock, 登录时触发, 最高权限运行, 无需 UAC 弹窗
function global:Set-AdminAutoTask([bool]$on) {
    try {
        if ($on) {
            $exe = Join-Path $PSScriptRoot 'myDesktopClock.exe'
            $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
            if (Test-Path $exe) {
                $action = New-ScheduledTaskAction -Execute $exe -WorkingDirectory $PSScriptRoot
            } else {
                $action = New-ScheduledTaskAction -Execute 'powershell.exe' -WorkingDirectory $PSScriptRoot `
                    -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $PSCommandPath)
            }
            $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
            $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                -ExecutionTimeLimit ([TimeSpan]::Zero) -Hidden -MultipleInstances IgnoreNew
            Register-ScheduledTask -TaskName $global:adminTaskName -Action $action -Trigger $trigger `
                -Principal $principal -Settings $settings -Force | Out-Null
        } else {
            Unregister-ScheduledTask -TaskName $global:adminTaskName -Confirm:$false -ErrorAction SilentlyContinue
        }
        return $true
    } catch {
        Write-ClockError ('AdminTask: ' + $_.Exception.Message)
        return $false
    }
}

function global:Set-RunAutoStart([bool]$on) {
    try {
        $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
        $name = 'DesktopClock'
        if ($on) {
            $val = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $PSCommandPath + '"'
            if (-not (Get-ItemProperty -Path $runKey -Name $name -ErrorAction SilentlyContinue)) {
                New-ItemProperty -Path $runKey -Name $name -Value $val -PropertyType String | Out-Null
            } else {
                Set-ItemProperty -Path $runKey -Name $name -Value $val
            }
        } else {
            Remove-ItemProperty -Path $runKey -Name $name -ErrorAction SilentlyContinue
        }
        return $true
    } catch { return $false }
}

function global:Set-AutoStart([bool]$on) {
    if (Test-IsAdmin) {
        # 管理员模式: 优先注册最高权限计划任务, 并清掉 HKCU Run 避免登录时双实例
        if (Set-AdminAutoTask $on) {
            Set-RunAutoStart $false | Out-Null
            return $true
        }
        return (Set-RunAutoStart $on)
    }
    # 普通权限: 管理员任务存在时自启归任务管理(不写也不删 Run, 避免破坏管理员自启)
    if (Test-AdminAutoTask) { return $true }
    return (Set-RunAutoStart $on)
}

# 启动自愈: 自启注册项路径跟随当前程序位置(移动目录后仍能开机自启), 并清理重复/残留项
function global:Repair-AutoStart {
    try {
        $reg = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'DesktopClock' -ErrorAction SilentlyContinue
        $task = Test-AdminAutoTask
        if (-not $global:cfg.autoStart) {
            if ($reg) { Set-RunAutoStart $false | Out-Null }
            if ((Test-IsAdmin) -and $task) { Set-AdminAutoTask $false | Out-Null }
            return
        }
        if (Test-IsAdmin) {
            $needRebuild = (-not $task)
            if (-not $needRebuild) {
                try {
                    $t = Get-ScheduledTask -TaskName $global:adminTaskName -ErrorAction SilentlyContinue
                    $exe = Join-Path $PSScriptRoot 'myDesktopClock.exe'
                    $act = @($t.Actions)[0]
                    if (Test-Path $exe) {
                        if ($act.Execute -ne $exe -or [string]$act.WorkingDirectory -ne $PSScriptRoot) { $needRebuild = $true }
                    } else {
                        if ([string]$act.Arguments -notlike ('*' + $PSCommandPath + '*')) { $needRebuild = $true }
                    }
                } catch { $needRebuild = $true }
            }
            if ($needRebuild) { Set-AdminAutoTask $true | Out-Null }
            if ($reg) { Set-RunAutoStart $false | Out-Null }
        } else {
            if ($task) {
                # 已有管理员任务: 清掉残留 Run(普通权限无法删除任务, 保留任务)
                if ($reg) { Set-RunAutoStart $false | Out-Null }
            } else {
                $val = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $PSCommandPath + '"'
                if ((-not $reg) -or ([string]$reg.DesktopClock -ne $val)) { Set-RunAutoStart $true | Out-Null }
            }
        }
    } catch { }
}

# ================= 图片皮肤扫描 =================
# 结果: $global:imageSkins[名称] = @{ dir; height; spacing; bg; }
$global:imageSkins = [ordered]@{}
function global:Scan-ImageSkins {
    $global:imageSkins.Clear()
    if (-not (Test-Path $global:skinDir)) { return }
    foreach ($dir in (Get-ChildItem -Path $global:skinDir -Directory -ErrorAction SilentlyContinue)) {
        $ok = $true
        foreach ($c in @('0','1','2','3','4','5','6','7','8','9','s')) {
            if (-not (Test-Path (Join-Path $dir.FullName "$c.png"))) { $ok = $false; break }
        }
        if (-not $ok) { continue }

        $info = @{ dir = $dir.FullName; height = 60.0; spacing = 4.0; bg = $null }
        $infoPath = Join-Path $dir.FullName 'info.txt'
        if (Test-Path $infoPath) {
            foreach ($line in ((Read-TextFile $infoPath) -split "`r?`n")) {
                $t = $line.Trim()
                if ($t -eq '' -or $t.StartsWith('#') -or $t.StartsWith(';')) { continue }
                $kv = $t -split '=', 2
                if ($kv.Count -lt 2) { continue }
                $key = $kv[0].Trim().ToLower(); $val = $kv[1].Trim()
                switch ($key) {
                    'height'  { $d = 0.0; if ([double]::TryParse($val, [ref]$d) -and $d -ge 20 -and $d -le 400) { $info.height = $d } }
                    'spacing' { $d = 0.0; if ([double]::TryParse($val, [ref]$d) -and $d -ge 0 -and $d -le 80)   { $info.spacing = $d } }
                    'bg'      { if ($val -ne '') { $info.bg = $val } }
                }
            }
        }
        $global:imageSkins[$dir.Name] = $info
    }
}
Scan-ImageSkins

# 老配置迁移: 旧版没有 mode 字段, 如果当时用的是图片皮肤则自动切到皮肤模式
if (-not $global:jsonHadMode -and $global:imageSkins.Contains([string]$global:cfg.skin)) {
    $global:cfg.mode = 'skin'
}

# ================= 时钟窗口 =================
$win = New-Object System.Windows.Window
# 兜底: WPF 调度器未处理异常不让进程直接退出, 记入日志
try {
    $app = [System.Windows.Application]::Current
    if ($app) {
        $app.Add_DispatcherUnhandledException({
            param($s, $e)
            try { Write-ClockError ('Dispatcher: ' + $e.Exception.ToString()) } catch { }
            $e.Handled = $true
        })
    }
} catch { }
$win.WindowStyle = 'None'
$win.AllowsTransparency = $true
$win.ShowInTaskbar = $false
$win.Opacity = [double]$global:cfg.opacity
$win.Topmost = [bool]$global:cfg.topmost

$timeBlock = New-Object System.Windows.Controls.TextBlock
$dateBlock = New-Object System.Windows.Controls.TextBlock

# 图片皮肤用: 横排图片容器
$timeHost = New-Object System.Windows.Controls.StackPanel
$timeHost.Orientation = 'Horizontal'

# 12 小时制 AM/PM 图片容器(放在时间图片左/右侧, 垂直位置由 ampmPos 在时间图高度范围内调整)
function global:New-AmpmContainer {
    # 注意: 不要用 $host 作变量名, 它是 PowerShell 内建的自动变量(只读)
    $box = New-Object System.Windows.Controls.Grid
    $box.VerticalAlignment = 'Top'
    $box.Visibility = 'Collapsed'
    $img = New-Object System.Windows.Controls.Image
    try { [System.Windows.Media.RenderOptions]::SetBitmapScalingMode($img, 'HighQuality') } catch { }
    $img.Stretch = 'Uniform'
    $img.HorizontalAlignment = 'Left'
    $img.Visibility = 'Collapsed'
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.FontWeight = 'Bold'
    $tb.Visibility = 'Collapsed'
    [void]$box.Children.Add($img)
    [void]$box.Children.Add($tb)
    return @{ Host = $box; Img = $img; Txt = $tb }
}
$ampmL = New-AmpmContainer
$ampmR = New-AmpmContainer
# 时间行: AM/PM(左) + 时间数字 + AM/PM(右), 同一行参与对齐
$timeRow = New-Object System.Windows.Controls.StackPanel
$timeRow.Orientation = 'Horizontal'
[void]$timeRow.Children.Add($ampmL.Host)
[void]$timeRow.Children.Add($timeHost)
[void]$timeRow.Children.Add($ampmR.Host)

# 日期图片皮肤用: 横排图片容器
$dateHost = New-Object System.Windows.Controls.StackPanel
$dateHost.Orientation = 'Horizontal'

$stack = New-Object System.Windows.Controls.StackPanel
$stack.Margin = '10,6,10,8'
$stack.Children.Add($timeRow) | Out-Null
$stack.Children.Add($timeBlock) | Out-Null
$stack.Children.Add($dateHost) | Out-Null
$stack.Children.Add($dateBlock) | Out-Null
$win.Content = $stack

$global:collapsed = $false
$global:imgCache = @{}

function global:Get-Img([string]$path) {
    if (-not $global:imgCache.ContainsKey($path)) {
        try {
            $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
            $bmp.BeginInit()
            $bmp.UriSource = [Uri]::new($path)
            $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
            $bmp.EndInit()
            $bmp.Freeze()
            $global:imgCache[$path] = $bmp
        } catch { $global:imgCache[$path] = $null }
    }
    return $global:imgCache[$path]
}

function global:Is-ImageSkin {
    return ([string]$global:cfg.mode -eq 'skin') -and $global:imageSkins.Contains([string]$global:cfg.skin)
}

# 日期是否用图片皮肤渲染: 必须时间侧已启用图片皮肤
function global:Use-DateSkin {
    return (Is-ImageSkin) -and ([bool]$global:cfg.dateUseSkin)
}

# 皮肤中某张图的宽高比(像素宽/像素高), 取不到返回 0
function global:Get-ImgAspect([string]$path) {
    $b = Get-Img $path
    if ($b -and $b.PixelHeight -gt 0) { return ($b.PixelWidth / $b.PixelHeight) }
    return 0.0
}

# 皮肤 0-9 数字中最宽的宽高比(用于估算窗宽, 避免逐秒抖动)
function global:Get-SkinDigitAspect([string]$dir) {
    $maxA = 0.0
    foreach ($d in '0','1','2','3','4','5','6','7','8','9') {
        $a = Get-ImgAspect (Join-Path $dir "$d.png")
        if ($a -gt $maxA) { $maxA = $a }
    }
    if ($maxA -le 0) { $maxA = 0.6 }
    return $maxA
}

# 取皮肤数字图的主色(不透明像素平均色), 供降级元素(横杠/星期文字)使用
$global:skinInk = @{}
function global:Get-SkinInk([string]$dir) {
    if ($global:skinInk.ContainsKey($dir)) { return $global:skinInk[$dir] }
    $col = $null
    foreach ($d in '1','0','8','2','4') {
        $path = Join-Path $dir "$d.png"
        if (-not (Test-Path $path)) { continue }
        $bmp = Get-Img $path
        if (-not $bmp) { continue }
        try {
            $wb = New-Object System.Windows.Media.Imaging.WriteableBitmap($bmp)
            $stride = $wb.PixelWidth * 4
            $px = New-Object byte[] ($stride * $wb.PixelHeight)
            $wb.CopyPixels($px, $stride, 0)
            $r = 0; $g = 0; $b = 0; $n = 0
            for ($i = 0; $i -lt $px.Length; $i += 4) {
                if ($px[$i + 3] -gt 160) { $r += $px[$i]; $g += $px[$i + 1]; $b += $px[$i + 2]; $n++ }
            }
            if ($n -gt 0) {
                $col = '#{0:X2}{1:X2}{2:X2}' -f [int]($r / $n), [int]($g / $n), [int]($b / $n)
                break
            }
        } catch { }
    }
    if (-not $col) { $col = [string]$global:cfg.timeColor }
    $global:skinInk[$dir] = $col
    return $col
}

function global:Apply-Bg {
    if ($global:cfg.bgTransparent) {
        $win.Background = [System.Windows.Media.Brushes]::Transparent
    } else {
        $win.Background = Get-Brush ([string]$global:cfg.bg)
    }
}

# 取当前时间字符串(图片皮肤不含 AM/PM 后缀)
function global:Get-TimeString {
    if ($global:cfg.use24h) {
        return (Get-Date).ToString($(if ($global:cfg.showSec) { 'HH:mm:ss' } else { 'HH:mm' }))
    } else {
        return (Get-Date).ToString($(if ($global:cfg.showSec) { 'hh:mm:ss' } else { 'hh:mm' }))
    }
}

function global:Update-TimeImages {
    $info = $global:imageSkins[[string]$global:cfg.skin]
    if (-not $info) { return }
    $text = Get-TimeString
    $chars = $text.ToCharArray()
    $dir = $info.dir

    # 补齐/裁剪 Image 子元素
    while ($timeHost.Children.Count -lt $chars.Count) {
        $img = New-Object System.Windows.Controls.Image
        # 高质量缩放(Fant), 消除缩放锯齿; 枚举用字符串传参, 规避该环境的类型解析问题
        try { [System.Windows.Media.RenderOptions]::SetBitmapScalingMode($img, 'HighQuality') } catch { }
        [void]$timeHost.Children.Add($img)
    }
    while ($timeHost.Children.Count -gt $chars.Count) {
        $timeHost.Children.RemoveAt($timeHost.Children.Count - 1)
    }

    # 高度/间距取自设置(cfg), 依首图宽高比定宽
    $imgH = [double]$global:cfg.imgHeight
    $imgS = [double]$global:cfg.imgSpacing
    $sample = Get-Img (Join-Path $dir '0.png')
    $aspect = 0.6
    if ($sample -and $sample.PixelHeight -gt 0) {
        $aspect = $sample.PixelWidth / $sample.PixelHeight
    }

    for ($i = 0; $i -lt $chars.Count; $i++) {
        $ch = $chars[$i]
        $name = if ($ch -eq ':') { 's' } elseif ($ch -ge '0' -and $ch -le '9') { [string]$ch } else { $null }
        $img = $timeHost.Children[$i]
        $img.Height = $imgH
        $img.MaxWidth = $imgH * $aspect
        $img.Stretch = 'Uniform'
        $img.Margin = "0,0,$imgS,0"
        if ($name) {
            $img.Source = Get-Img (Join-Path $dir "$name.png")
            $img.Visibility = 'Visible'
        } else {
            $img.Visibility = 'Collapsed'
        }
    }
    Update-Ampm
}

# 12 小时制 AM/PM 图片: 时间使用图片皮肤且为 12 小时制时显示
# 素材: 皮肤目录下 am.png / pm.png; 缺失时用皮肤主色文本 AM/PM 降级
# 大小 = 时间图片高度 × ampmSize%; 位置 1%(贴时间图顶边)~100%(贴时间图底边), 始终不超出时间图上下边
function global:Update-Ampm {
    $on = (Is-ImageSkin) -and [bool]$global:cfg.timeVis -and (-not [bool]$global:cfg.use24h)
    if (-not $on) {
        $ampmL.Host.Visibility = 'Collapsed'
        $ampmR.Host.Visibility = 'Collapsed'
        return
    }
    $info = $global:imageSkins[[string]$global:cfg.skin]
    if (-not $info) {
        $ampmL.Host.Visibility = 'Collapsed'
        $ampmR.Host.Visibility = 'Collapsed'
        return
    }
    $dir = $info.dir
    $imgH = [double]$global:cfg.imgHeight
    $sizePct = [Math]::Min(100.0, [Math]::Max(1.0, [double]$global:cfg.ampmSize))
    $ampmH = $imgH * ($sizePct / 100.0)
    $posPct = [Math]::Min(100.0, [Math]::Max(1.0, [double]$global:cfg.ampmPos))
    # 可移动行程 = 时间图高 - AM/PM 图高; 位置百分比线性映射到 [0, 行程] → 上不过顶、下不越底
    $off = [Math]::Round(($imgH - $ampmH) * ($posPct - 1.0) / 99.0, 2)
    $gap = [Math]::Round([Math]::Max(0.0, [double]$global:cfg.ampmGap), 2)
    $isAm = ((Get-Date).Hour -lt 12)
    $label = if ($isAm) { 'AM' } else { 'PM' }
    $imgPath = Join-Path $dir $(if ($isAm) { 'am.png' } else { 'pm.png' })
    $left = ([string]$global:cfg.ampmSide -eq 'left')
    $active = if ($left) { $ampmL } else { $ampmR }
    $idle   = if ($left) { $ampmR } else { $ampmL }
    $idle.Host.Visibility = 'Collapsed'
    $active.Host.Visibility = 'Visible'
    if ($left) { $active.Host.Margin = "0,$off,$gap,0" } else { $active.Host.Margin = "$gap,$off,0,0" }
    # 右侧时把最后一个数字的右间距改为 AM/PM 间距, 使"距离"即 AM/PM 与时间数字的实际水平距离
    if (-not $left) {
        $n = $timeHost.Children.Count
        if ($n -gt 0) { $timeHost.Children[$n - 1].Margin = "0,0,$gap,0" }
    }
    $bmp = $null
    if (Test-Path $imgPath) { $bmp = Get-Img $imgPath }
    if ($bmp) {
        $active.Img.Source = $bmp
        $active.Img.Height = $ampmH
        $active.Img.MaxWidth = $ampmH * ($bmp.PixelWidth / [double]$bmp.PixelHeight)
        $active.Img.Visibility = 'Visible'
        $active.Txt.Visibility = 'Collapsed'
    } else {
        # 无 am.png/pm.png: 用皮肤数字主色文本降级
        $active.Img.Visibility = 'Collapsed'
        $active.Txt.Text = $label
        $active.Txt.FontSize = [Math]::Max(6.0, $ampmH * 0.85)
        $active.Txt.Foreground = Get-Brush (Get-SkinInk $dir)
        $active.Txt.Visibility = 'Visible'
    }
}

# 日期图片皮肤的元素序列: 年(4位) + h + 月(2位) + h + 日(2位) + [星期]
function global:Get-DateSkinItems {
    $now = Get-Date
    $idx = if ([int]$now.DayOfWeek -eq 0) { 6 } else { [int]$now.DayOfWeek - 1 }
    $items = @()
    foreach ($c in ('{0:0000}' -f $now.Year).ToCharArray()) { $items += ,@{ kind = 'digit'; ch = [string]$c } }
    $items += ,@{ kind = 'sep'; ch = 'h' }
    foreach ($c in ('{0:00}' -f $now.Month).ToCharArray()) { $items += ,@{ kind = 'digit'; ch = [string]$c } }
    $items += ,@{ kind = 'sep'; ch = 'h' }
    foreach ($c in ('{0:00}' -f $now.Day).ToCharArray()) { $items += ,@{ kind = 'digit'; ch = [string]$c } }
    if ([bool]$global:cfg.showWeekday) { $items += ,@{ kind = 'week'; ch = 'w'; idx = $idx } }
    return ,$items
}

# 星期图片: 优先 w1.png~w7.png (周一至周日), 否则用静态 w.png
function global:Get-WeekImgPath([string]$dir, [int]$idx) {
    $p = Join-Path $dir ("w" + ($idx + 1) + ".png")
    if (Test-Path $p) { return $p }
    $p = Join-Path $dir 'w.png'
    if (Test-Path $p) { return $p }
    return $null
}

function global:Update-DateImages {
    $info = $global:imageSkins[[string]$global:cfg.skin]
    if (-not $info) { return }
    # 仅当日期/相关设置变化时重建元素, 避免每秒创建十余个 WPF 对象造成内存持续堆积
    $sig = '{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}|{8}' -f `
        (Get-Date).ToString('yyyy-MM-dd'), $global:cfg.showWeekday, $global:cfg.skin, `
        $global:cfg.imgHeight, $global:cfg.dateImgScale, $global:cfg.weekImgScale, `
        $global:cfg.weekGap, $global:cfg.imgSpacing, $global:cfg.dateUseSkin
    if ($global:lastDateSig -eq $sig) { return }
    $global:lastDateSig = $sig
    $dir = $info.dir
    $imgH = [double]$global:cfg.imgHeight * ([double]$global:cfg.dateImgScale / 100.0)
    $imgS = [double]$global:cfg.imgSpacing
    $items = Get-DateSkinItems

    # 每次重建(元素类型混合: 图片/横杠矩形/文本), 图源走缓存不重复解码
    $dateHost.Children.Clear()
    $wkScale = [Math]::Max(0.2, [double]$global:cfg.weekImgScale / 100.0)
    foreach ($it in $items) {
        if ($it.kind -eq 'sep') {
            $hPath = Join-Path $dir 'h.png'
            if (Test-Path $hPath) {
                $img = New-Object System.Windows.Controls.Image
                try { [System.Windows.Media.RenderOptions]::SetBitmapScalingMode($img, 'HighQuality') } catch { }
                $img.Source = Get-Img $hPath
                $aH = Get-ImgAspect $hPath
                if ($aH -le 0) { $aH = 0.5 }
                # 形态自适应: h.png 与数字图同画布(高度比>=0.5)时等高显示+底边对齐,
                # 横杠的粗细与垂直位置完全由素材决定; 裁剪式细横杠(旧素材)压缩居中
                $sameCanvas = $false
                $srcBmp = $img.Source
                $digitBmp = Get-Img (Join-Path $dir '0.png')
                if ($srcBmp -and $digitBmp -and $digitBmp.PixelHeight -gt 0) {
                    $sameCanvas = (($srcBmp.PixelHeight / [double]$digitBmp.PixelHeight) -ge 0.5)
                }
                if ($sameCanvas) {
                    $img.Height = $imgH
                    $img.MaxWidth = $imgH * $aH
                    $img.VerticalAlignment = 'Bottom'
                } else {
                    $img.Height = $imgH * 0.16
                    $img.MaxWidth = $imgH * 0.5
                    $img.VerticalAlignment = 'Center'
                }
                $img.Stretch = 'Uniform'
                $img.Margin = "0,0,$imgS,0"
                [void]$dateHost.Children.Add($img)
            } else {
                # 无 h.png: 用矩形画一条横杠兜底 (Rectangle 在 System.Windows.Shapes)
                $rect = New-Object System.Windows.Shapes.Rectangle
                $rect.Width = $imgH * 0.32
                $rect.Height = [Math]::Max(2.0, $imgH * 0.06)
                $rect.Fill = Get-Brush (Get-SkinInk $dir)
                $rect.VerticalAlignment = 'Center'
                $rect.Margin = "0,0,$imgS,0"
                [void]$dateHost.Children.Add($rect)
            }
            continue
        }

        if ($it.kind -eq 'week') {
            # 星期与日期之间的间隔独立于字符间距
            $wg = [Math]::Max(0.0, [double]$global:cfg.weekGap)
            $wPath = Get-WeekImgPath $dir ([int]$it.idx)
            if ($wPath) {
                $img = New-Object System.Windows.Controls.Image
                try { [System.Windows.Media.RenderOptions]::SetBitmapScalingMode($img, 'HighQuality') } catch { }
                $img.Source = Get-Img $wPath
                # 大小由"星期图片大小%"独立控制, 与数字底边对齐
                $img.Height = $imgH * $wkScale
                $aW = Get-ImgAspect $wPath
                if ($aW -le 0) { $aW = 1.6 }
                $img.MaxWidth = $imgH * $wkScale * $aW
                $img.Stretch = 'Uniform'
                $img.VerticalAlignment = 'Bottom'
                $img.Margin = "$wg,0,0,0"
                [void]$dateHost.Children.Add($img)
            } else {
                # 无 w.png: 用文本渲染星期
                $tb = New-Object System.Windows.Controls.TextBlock
                $tb.Text = $global:weekdays[[int]$it.idx]
                $tb.FontFamily = Get-Font ([string]$global:cfg.dateFont)
                $tb.FontSize = [Math]::Max(8.0, $imgH * $wkScale * 0.45)
                $tb.Foreground = Get-Brush (Get-SkinInk $dir)
                $tb.VerticalAlignment = 'Bottom'
                $tb.Margin = "$wg,0,0,0"
                [void]$dateHost.Children.Add($tb)
            }
            continue
        }

        # 数字: 复用时间皮肤的数字图
        $path = Join-Path $dir "$($it.ch).png"
        $img = New-Object System.Windows.Controls.Image
        try { [System.Windows.Media.RenderOptions]::SetBitmapScalingMode($img, 'HighQuality') } catch { }
        $img.Source = Get-Img $path
        $img.Height = $imgH
        $a = Get-ImgAspect $path
        if ($a -le 0) { $a = 0.6 }
        $img.MaxWidth = $imgH * $a
        $img.Stretch = 'Uniform'
        $img.VerticalAlignment = 'Bottom'
        $img.Margin = "0,0,$imgS,0"
        [void]$dateHost.Children.Add($img)
    }
}

# 日期图片皮肤的宽度上界(数字取最宽比例), 用于窗宽自适应
function global:Get-DateSkinWidth([string]$dir) {
    $imgH = [double]$global:cfg.imgHeight * ([double]$global:cfg.dateImgScale / 100.0)
    $imgS = [double]$global:cfg.imgSpacing
    $wkScale = [Math]::Max(0.2, [double]$global:cfg.weekImgScale / 100.0)
    $maxA = Get-SkinDigitAspect $dir
    $items = Get-DateSkinItems
    $w = 0.0
    foreach ($it in $items) {
        if ($it.kind -eq 'digit') {
            $w += $imgH * $maxA
        } elseif ($it.kind -eq 'sep') {
            # 分隔符: 同画布素材按其实际宽高比, 裁剪式按压缩宽度
            $hPath = Join-Path $dir 'h.png'
            $hw = $imgH * 0.5
            if (Test-Path $hPath) {
                $srcBmp = Get-Img $hPath
                $digitBmp = Get-Img (Join-Path $dir '0.png')
                $same = $false
                if ($srcBmp -and $digitBmp -and $digitBmp.PixelHeight -gt 0) {
                    $same = (($srcBmp.PixelHeight / [double]$digitBmp.PixelHeight) -ge 0.5)
                }
                if ($same) {
                    $aH = Get-ImgAspect $hPath
                    if ($aH -le 0) { $aH = 0.5 }
                    $hw = $imgH * $aH
                }
            }
            $w += $hw
        } else {
            # 星期: 间隔 + 高度 = 日期高 × 星期比例, 宽按实际宽高比
            $wPath = Get-WeekImgPath $dir ([int]$it.idx)
            $aW = 1.6
            if ($wPath) {
                $a = Get-ImgAspect $wPath
                if ($a -gt 0) { $aW = $a }
            }
            $w += [Math]::Max(0.0, [double]$global:cfg.weekGap) + ($imgH * $wkScale * $aW)
        }
    }
    $w += $items.Count * $imgS
    return ($w + 20)
}

function global:Apply-Clock {
    $c = $global:cfg
    Apply-Bg
    $win.Opacity = [double]$c.opacity
    # 贴底模式优先级高于置顶; 关闭贴底时恢复 Z 序并解除鼠标穿透, 否则窗口仍沉在底层且无法拖动
    $behind = [bool]$c.behindMode
    if (-not $behind) {
        try {
            $helper = New-Object System.Windows.Interop.WindowInteropHelper -ArgumentList $win
            $hwnd = $helper.Handle
            if ($hwnd -ne [IntPtr]::Zero) {
                [void][Win32.Native]::SetWindowPos($hwnd, [IntPtr]0, 0, 0, 0, 0, 0x13) # HWND_TOP
            }
        } catch { }
    }
    $win.Topmost = if ($behind) { $false } else { [bool]$c.topmost }
    Set-MouseThrough $behind

    $isImg = Is-ImageSkin
    $useDateSkin = Use-DateSkin
    $timeBlock.Visibility = if ($c.timeVis -and -not $isImg) { 'Visible' } else { 'Collapsed' }
    $timeRow.Visibility   = if ($c.timeVis -and $isImg)      { 'Visible' } else { 'Collapsed' }
    $timeBlock.FontFamily = Get-Font ([string]$c.timeFont)
    $timeBlock.FontSize = [double]$c.timeSize
    $timeBlock.Foreground = Get-Brush ([string]$c.timeColor)

    $dateBlock.Visibility = if ($c.dateVis -and -not $global:collapsed -and -not $useDateSkin) { 'Visible' } else { 'Collapsed' }
    $dateHost.Visibility  = if ($c.dateVis -and -not $global:collapsed -and $useDateSkin)      { 'Visible' } else { 'Collapsed' }
    $dateBlock.FontFamily = Get-Font ([string]$c.dateFont)
    $dateBlock.FontSize = [double]$c.dateSize
    $dateBlock.Foreground = Get-Brush ([string]$c.dateColor)
    $dateBlock.Margin = "0,$([double]$c.gap),0,0"
    $dateHost.Margin = "0,$([double]$c.gap),0,0"
    # 对齐: left/center/right —— 时间与日期共用同一对齐基准, 保证边缘贴齐
    $align = switch ([string]$c.dateAlign) {
        'center' { 'Center' }
        'right'  { 'Right' }
        default  { 'Left' }
    }
    $dateBlock.HorizontalAlignment = $align
    $dateHost.HorizontalAlignment = $align
    $timeRow.HorizontalAlignment = $align
    $timeBlock.TextAlignment = switch ([string]$c.dateAlign) {
        'center' { 'Center' }
        'right'  { 'Right' }
        default  { 'Left' }
    }

    # 宽高随内容自适应
    $h = 18.0
    $w = 180.0
    if ($c.timeVis) {
        if ($isImg) {
            $info = $global:imageSkins[[string]$c.skin]
            # 数字位按最宽数字计, 冒号位按冒号图实际比例计 → 窗宽贴合实际渲染宽度
            $maxA = 0.0
            foreach ($d in '0','1','2','3','4','5','6','7','8','9') {
                $im = Get-Img (Join-Path $info.dir "$d.png")
                if ($im -and $im.PixelHeight -gt 0) {
                    $a = $im.PixelWidth / $im.PixelHeight
                    if ($a -gt $maxA) { $maxA = $a }
                }
            }
            $sample = Get-Img (Join-Path $info.dir '0.png')
            if ($maxA -le 0) {
                $maxA = 0.6
                if ($sample -and $sample.PixelHeight -gt 0) { $maxA = $sample.PixelWidth / $sample.PixelHeight }
            }
            $colonA = $maxA
            $imColon = Get-Img (Join-Path $info.dir 's.png')
            if ($imColon -and $imColon.PixelHeight -gt 0) { $colonA = $imColon.PixelWidth / $imColon.PixelHeight }
            # HH:mm:ss = 6 位数字 + 2 冒号; HH:mm = 4 位数字 + 1 冒号
            $nDigits = if ($c.showSec) { 6 } else { 4 }
            $nColons = if ($c.showSec) { 2 } else { 1 }
            $imgH = [double]$c.imgHeight
            $imgS = [double]$c.imgSpacing
            $h += $imgH
            $w = $nDigits * ($imgH * $maxA) + $nColons * ($imgH * $colonA) + ($nDigits + $nColons) * $imgS + 20
            # 12 小时制: 预留 AM/PM 宽度 + 与时间的距离(取 am/pm 图中较宽者; 无图按文本降级宽高比 1.5)
            if (-not [bool]$c.use24h) {
                $ampmH = $imgH * ([Math]::Min(100.0, [Math]::Max(1.0, [double]$c.ampmSize)) / 100.0)
                $ampmA = 0.0
                foreach ($n in 'am', 'pm') {
                    $am = Get-Img (Join-Path $info.dir "$n.png")
                    if ($am -and $am.PixelHeight -gt 0) {
                        $a2 = $am.PixelWidth / $am.PixelHeight
                        if ($a2 -gt $ampmA) { $ampmA = $a2 }
                    }
                }
                if ($ampmA -le 0) { $ampmA = 1.5 }
                $w += $ampmH * $ampmA + [Math]::Max(0.0, [double]$c.ampmGap)
            }
        } else {
            $h += [double]$c.timeSize * 1.45
            $w = [double]$c.timeSize * 7
        }
    } elseif ($c.dateVis) {
        $w = [double]$c.dateSize * 20
    }
    if ($c.dateVis -and -not $global:collapsed) {
        if ($useDateSkin) {
            # 日期用图片皮肤: 高度取图片高度, 宽度不能小于日期实际宽度
            $info = $global:imageSkins[[string]$c.skin]
            $h += [double]$c.imgHeight
            $wd = Get-DateSkinWidth $info.dir
            if ($wd -gt $w) { $w = $wd }
        } else {
            $h += [double]$c.dateSize * 2.3
        }
    }
    if ($c.timeVis -and $c.dateVis -and -not $global:collapsed) { $h += [double]$c.gap }
    $win.Height = [Math]::Max(50.0, $h)
    $win.Width = [Math]::Max(180.0, $w)

    Update-ClockText
}

# 保存窗口位置到 cfg 并落盘
function global:Save-Pos {
    try {
        $global:cfg.posX = [int]$win.Left
        $global:cfg.posY = [int]$win.Top
        Save-Cfg
    } catch { }
}

# 位置是否在虚拟屏幕范围内(防止改分辨率/换屏幕后窗口跑丢)
function global:Test-PosValid([double]$x, [double]$y) {
    $vsLeft = [System.Windows.SystemParameters]::VirtualScreenLeft
    $vsTop = [System.Windows.SystemParameters]::VirtualScreenTop
    $vsW = [System.Windows.SystemParameters]::VirtualScreenWidth
    $vsH = [System.Windows.SystemParameters]::VirtualScreenHeight
    # 至少露出 40px 以便抓回
    return ($x + $win.ActualWidth -gt $vsLeft + 40 -and $x -lt $vsLeft + $vsW - 40 -and
            $y + $win.ActualHeight -gt $vsTop + 20 -and $y -lt $vsTop + $vsH - 20)
}

$win.Add_Loaded({
  try {
    $wa = [System.Windows.SystemParameters]::WorkArea
    $x = [double]$global:cfg.posX
    $y = [double]$global:cfg.posY
    if ($x -ge 0 -and $y -ge 0 -and (Test-PosValid $x $y)) {
        $win.Left = $x
        $win.Top = $y
    } else {
        $win.Left = $wa.Right - $win.ActualWidth - 40
        $win.Top = $wa.Bottom - $win.ActualHeight - 10
    }
  } catch { Write-ClockError ('Loaded: ' + $_.Exception.Message) }
})

# --- 拖动 / 双击折叠 ---
$win.Add_MouseLeftButtonDown({
    if ($_.ClickCount -eq 2) {
        $global:collapsed = !$global:collapsed
        Apply-Clock
    } else {
        try {
            $win.DragMove()
            Save-Pos
        } catch { }
    }
})

# --- 时钟文本更新 ---
$global:weekdays = @('星期一','星期二','星期三','星期四','星期五','星期六','星期日')
function global:Update-ClockText {
    if ($global:cfg.timeVis) {
        if (Is-ImageSkin) { Update-TimeImages }
        else { $timeBlock.Text = Get-TimeString }
    }
    if ($global:cfg.dateVis) {
        if (Use-DateSkin) {
            Update-DateImages
        } else {
            $now = Get-Date
            $idx = if ([int]$now.DayOfWeek -eq 0) { 6 } else { [int]$now.DayOfWeek - 1 }
            if ([bool]$global:cfg.showWeekday) {
                $dateBlock.Text = '{0}年{1:00}月{2:00}日  {3}' -f $now.Year, $now.Month, $now.Day, $global:weekdays[$idx]
            } else {
                $dateBlock.Text = '{0}年{1:00}月{2:00}日' -f $now.Year, $now.Month, $now.Day
            }
        }
    }
}

# 贴底模式: 把窗口压到 Z 序最底(HWND_BOTTOM), 不移动/不改尺寸/不抢焦点
function global:Push-Behind {
    if (-not $global:cfg.behindMode) { return }
    try {
        $helper = New-Object System.Windows.Interop.WindowInteropHelper -ArgumentList $win
        $hwnd = $helper.Handle
        if ($hwnd -ne [IntPtr]::Zero) {
            [Win32.Native]::SetWindowPos($hwnd, [IntPtr]1, 0, 0, 0, 0, 0x13)
        }
    } catch { }
}

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(1)
$timer.Add_Tick({
    try {
        Update-ClockText
        Push-Behind
    } catch {
        Write-ClockError ('Tick: ' + $_.Exception.Message)
    }
})
$timer.Start()

# 鼠标穿透(与贴底模式联动): 贴底时点击落到下层, 关闭贴底时恢复可拖动
# 只切换 WS_EX_TRANSPARENT(0x20), 保留 WS_EX_LAYERED(0x80000) 以维持透明度渲染
function global:Set-MouseThrough([bool]$on) {
    try {
        $helper = New-Object System.Windows.Interop.WindowInteropHelper -ArgumentList $win
        $hwnd = $helper.Handle
        if ($hwnd -ne [IntPtr]::Zero) {
            $ex = [Win32.Native]::GetWindowLong($hwnd, -20)
            $new = if ($on) { $ex -bor 0x20 } else { $ex -band (-bnot 0x20) }
            if ($new -ne $ex) {
                [void][Win32.Native]::SetWindowLong($hwnd, -20, $new)
                [void][Win32.Native]::SetWindowPos($hwnd, [IntPtr]0, 0, 0, 0, 0, 0x27) # NOMOVE|NOSIZE|NOZORDER|FRAMECHANGED
            }
        }
    } catch { Write-ClockError ('Set-MouseThrough: ' + $_.Exception.Message) }
}
$win.Add_SourceInitialized({ Set-MouseThrough ([bool]$global:cfg.behindMode) })

# 时间校准调度: 每 60 秒检查一次是否到期(依据记录的上次同步时间与设置间隔)
$syncTimer = New-Object System.Windows.Threading.DispatcherTimer
$syncTimer.Interval = [TimeSpan]::FromMinutes(1)
$syncTimer.Add_Tick({
    try { Check-SyncDue } catch { Write-ClockError ('SyncTick: ' + $_.Exception.Message) }
})
$syncTimer.Start()
try { Check-SyncDue } catch { Write-ClockError ('SyncStartup: ' + $_.Exception.Message) }   # 启动时立即检查一次, 根据记录继续同步任务

$win.Add_Activated({ Push-Behind })

$win.Add_KeyDown({
    if ($_.Key -eq 'Escape') { $win.Close() }
})

# 关窗时保存位置(退出菜单/Esc 都会触发)
$win.Add_Closing({ Save-Pos })

# ================= 设置窗口 =================
function global:Show-Settings {
    Scan-ImageSkins   # 每次打开设置时重新扫描皮肤目录

    $sw = New-Object System.Windows.Window
    $sw.Title = '时钟设置'
    if ($global:appIcon) { $sw.Icon = $global:appIcon }
    $sw.WindowStyle = 'SingleBorderWindow'
    $sw.ResizeMode = 'NoResize'
    $sw.SizeToContent = 'Height'
    $sw.Width = 460
    $sw.WindowStartupLocation = 'CenterScreen'
    $sw.Topmost = $true
    $sw.ShowInTaskbar = $false
    # 不设 Owner: owned window 的 Z 序绑定时钟窗口, 时钟贴底时设置窗口会被跟着压到底层
    $sw.Add_KeyDown({ if ($_.Key -eq 'Escape') { $sw.Close() } })
    $sw.Add_Closed({ $global:settingsOpen = $false })

    $root = New-Object System.Windows.Controls.StackPanel
    $root.Margin = '12'

    function New-Row($grid, $row, $label) {
        $lb = New-Object System.Windows.Controls.TextBlock
        $lb.Text = $label; $lb.VerticalAlignment = 'Center'; $lb.Margin = '0,4,8,4'
        [System.Windows.Controls.Grid]::SetRow($lb, $row)
        [System.Windows.Controls.Grid]::SetColumn($lb, 0)
        [void]$grid.Children.Add($lb)
    }
    function New-Grid2([int]$rows = 4) {
        $g = New-Object System.Windows.Controls.Grid
        0..($rows - 1) | ForEach-Object {
            $rd = New-Object System.Windows.Controls.RowDefinition
            $rd.Height = 'auto'; [void]$g.RowDefinitions.Add($rd)
        }
        $c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = 'auto'
        $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = '*'
        [void]$g.ColumnDefinitions.Add($c0); [void]$g.ColumnDefinitions.Add($c1)
        return $g
    }
    function New-SwatchClick($cfgKey, $btn) {
        return {
            $d = New-Object System.Windows.Forms.ColorDialog
            $d.FullOpen = $true
            try {
                $cur = [System.Windows.Media.ColorConverter]::ConvertFromString([string]$global:cfg[$cfgKey])
                $d.Color = [System.Drawing.Color]::FromArgb(255, $cur.R, $cur.G, $cur.B)
            } catch { }
            if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                $global:cfg[$cfgKey] = '#{0:X2}{1:X2}{2:X2}' -f $d.Color.R, $d.Color.G, $d.Color.B
                $global:cfg.bgTransparent = $false
                Update-Swatch $btn $global:cfg[$cfgKey]
            }
        }.GetNewClosure()
    }

    # ---------- 皮肤 ----------
    $gbSkin = New-Object System.Windows.Controls.GroupBox
    $gbSkin.Header = '皮肤 (图片替换时间显示)'
    $spSkin = New-Object System.Windows.Controls.StackPanel
    $sSkin = New-Object System.Windows.Controls.ComboBox
    foreach ($name in $global:skins.Keys) { [void]$sSkin.Items.Add($name) }
    foreach ($name in $global:imageSkins.Keys) { [void]$sSkin.Items.Add($name) }
    [void]$sSkin.Items.Add('自定义')
    $curName = [string]$global:cfg.skin
    if ($global:skins.ContainsKey($curName) -or $global:imageSkins.Contains($curName)) {
        $sSkin.SelectedItem = $curName
    } else {
        $sSkin.SelectedIndex = $sSkin.Items.Count - 1
    }
    $sSkin.Width = 160
    $sSkin.HorizontalAlignment = 'Left'
    $sSkin.Add_SelectionChanged({
        $n = [string]$sSkin.SelectedItem
        if ($n -and $global:skins.ContainsKey($n)) {
            $s = $global:skins[$n]
            $global:cfg.bg = $s.bg; $global:cfg.timeColor = $s.time; $global:cfg.dateColor = $s.date
            $global:cfg.bgTransparent = $false
            Update-Swatch $sTimeColor $s.time
            Update-Swatch $sDateColor $s.date
            Update-Swatch $sBg $s.bg
            $sBgTrans.IsChecked = $false
        }
        elseif ($n -and $global:imageSkins.Contains($n)) {
            $s = $global:imageSkins[$n]
            if ($s.bg) {
                if ([string]$s.bg -eq 'transparent') {
                    $global:cfg.bgTransparent = $true
                } else {
                    $global:cfg.bgTransparent = $false
                    $global:cfg.bg = [string]$s.bg
                    Update-Swatch $sBg ([string]$s.bg)
                }
            }
            $sBgTrans.IsChecked = [bool]$global:cfg.bgTransparent
            # 皮肤自带的高度/间距作为该皮肤的默认值
            $global:cfg.imgHeight = [double]$s.height
            $global:cfg.imgSpacing = [double]$s.spacing
            $sImgH.Text = [string]$s.height
            $sImgS.Text = [string]$s.spacing
        }
    }.GetNewClosure())
    [void]$spSkin.Children.Add($sSkin)

    # 底色行: 颜色按钮 + 全透明
    $spBg = New-Object System.Windows.Controls.StackPanel
    $spBg.Orientation = 'Horizontal'
    $spBg.Margin = '0,8,0,0'
    $lbBg = New-Object System.Windows.Controls.TextBlock
    $lbBg.Text = '底色:'; $lbBg.VerticalAlignment = 'Center'; $lbBg.Margin = '0,0,8,0'
    [void]$spBg.Children.Add($lbBg)
    $sBg = New-Object System.Windows.Controls.Button
    Update-Swatch $sBg ([string]$global:cfg.bg)
    $sBg.Width = 90; $sBg.Padding = '2'
    $sBg.Add_Click((New-SwatchClick 'bg' $sBg))
    [void]$spBg.Children.Add($sBg)
    $sBgTrans = New-Object System.Windows.Controls.CheckBox
    $sBgTrans.Content = '全透明底色'
    $sBgTrans.IsChecked = [bool]$global:cfg.bgTransparent
    $sBgTrans.Margin = '12,0,0,0'; $sBgTrans.VerticalAlignment = 'Center'
    [void]$spBg.Children.Add($sBgTrans)
    [void]$spSkin.Children.Add($spBg)

    # 图片皮肤参数行: 高度 / 间距
    $spImg = New-Object System.Windows.Controls.StackPanel
    $spImg.Orientation = 'Horizontal'
    $spImg.Margin = '0,8,0,0'
    $lbImgH = New-Object System.Windows.Controls.TextBlock
    $lbImgH.Text = '图片高度:'; $lbImgH.VerticalAlignment = 'Center'; $lbImgH.Margin = '0,0,8,0'
    [void]$spImg.Children.Add($lbImgH)
    $sImgH = New-Object System.Windows.Controls.TextBox
    $sImgH.Text = [string]$global:cfg.imgHeight
    $sImgH.Width = 50; $sImgH.VerticalAlignment = 'Center'
    [void]$spImg.Children.Add($sImgH)
    $lbImgS = New-Object System.Windows.Controls.TextBlock
    $lbImgS.Text = '图片间距:'; $lbImgS.VerticalAlignment = 'Center'; $lbImgS.Margin = '16,0,8,0'
    [void]$spImg.Children.Add($lbImgS)
    $sImgS = New-Object System.Windows.Controls.TextBox
    $sImgS.Text = [string]$global:cfg.imgSpacing
    $sImgS.Width = 50; $sImgS.VerticalAlignment = 'Center'
    [void]$spImg.Children.Add($sImgS)
    [void]$spSkin.Children.Add($spImg)

    # AM/PM (12 小时制) 设置: 大小 / 距离 / 位置 / 左右
    $lbAmpmTitle = New-Object System.Windows.Controls.TextBlock
    $lbAmpmTitle.Text = 'AM/PM (12 小时制, 时间使用图片皮肤时生效):'
    $lbAmpmTitle.Margin = '0,10,0,2'
    [void]$spSkin.Children.Add($lbAmpmTitle)

    $gAmpm = New-Grid2 4

    New-Row $gAmpm 0 '大小'
    $spAmpmSize = New-Object System.Windows.Controls.StackPanel
    $spAmpmSize.Orientation = 'Horizontal'
    $sAmpmSize = New-Object System.Windows.Controls.Slider
    $sAmpmSize.Minimum = 1; $sAmpmSize.Maximum = 100
    $sAmpmSize.TickFrequency = 1; $sAmpmSize.IsSnapToTickEnabled = $true
    $sAmpmSize.Value = [Math]::Min(100.0, [Math]::Max(1.0, [double]$global:cfg.ampmSize))
    $sAmpmSize.Width = 180; $sAmpmSize.VerticalAlignment = 'Center'
    $sAmpmSize.ToolTip = 'AM/PM 图片高度 = 时间图片高度 × 该百分比'
    [void]$spAmpmSize.Children.Add($sAmpmSize)
    $lbAmpmSizeVal = New-Object System.Windows.Controls.TextBlock
    $lbAmpmSizeVal.Text = ('{0:N0}%' -f $sAmpmSize.Value)
    $lbAmpmSizeVal.Margin = '8,0,0,0'; $lbAmpmSizeVal.VerticalAlignment = 'Center'
    [void]$spAmpmSize.Children.Add($lbAmpmSizeVal)
    $sAmpmSize.Add_ValueChanged({ $lbAmpmSizeVal.Text = ('{0:N0}%' -f [Math]::Round($sAmpmSize.Value)) }.GetNewClosure())
    [System.Windows.Controls.Grid]::SetRow($spAmpmSize, 0); [System.Windows.Controls.Grid]::SetColumn($spAmpmSize, 1)
    [void]$gAmpm.Children.Add($spAmpmSize)

    New-Row $gAmpm 1 '距离'
    $spAmpmGap = New-Object System.Windows.Controls.StackPanel
    $spAmpmGap.Orientation = 'Horizontal'
    $sAmpmGap = New-Object System.Windows.Controls.TextBox
    $sAmpmGap.Text = [string]$global:cfg.ampmGap
    $sAmpmGap.Width = 50; $sAmpmGap.VerticalAlignment = 'Center'
    $sAmpmGap.ToolTip = 'AM/PM 与时间数字之间的水平距离(像素)'
    [void]$spAmpmGap.Children.Add($sAmpmGap)
    $lbAmpmGap = New-Object System.Windows.Controls.TextBlock
    $lbAmpmGap.Text = 'px'; $lbAmpmGap.VerticalAlignment = 'Center'; $lbAmpmGap.Margin = '4,0,0,0'
    [void]$spAmpmGap.Children.Add($lbAmpmGap)
    [System.Windows.Controls.Grid]::SetRow($spAmpmGap, 1); [System.Windows.Controls.Grid]::SetColumn($spAmpmGap, 1)
    [void]$gAmpm.Children.Add($spAmpmGap)

    New-Row $gAmpm 2 '位置'
    $spAmpmPos = New-Object System.Windows.Controls.StackPanel
    $spAmpmPos.Orientation = 'Horizontal'
    $sAmpmPos = New-Object System.Windows.Controls.Slider
    $sAmpmPos.Minimum = 1; $sAmpmPos.Maximum = 100
    $sAmpmPos.TickFrequency = 1; $sAmpmPos.IsSnapToTickEnabled = $true
    $sAmpmPos.Value = [Math]::Min(100.0, [Math]::Max(1.0, [double]$global:cfg.ampmPos))
    $sAmpmPos.Width = 180; $sAmpmPos.VerticalAlignment = 'Center'
    $sAmpmPos.ToolTip = 'AM/PM 的垂直位置: 1% 贴时间图片上边, 100% 贴时间图片下边; AM/PM 始终不超出时间图片上下边'
    [void]$spAmpmPos.Children.Add($sAmpmPos)
    $lbAmpmPosVal = New-Object System.Windows.Controls.TextBlock
    $lbAmpmPosVal.Text = ('{0:N0}%' -f $sAmpmPos.Value)
    $lbAmpmPosVal.Margin = '8,0,0,0'; $lbAmpmPosVal.VerticalAlignment = 'Center'
    [void]$spAmpmPos.Children.Add($lbAmpmPosVal)
    $sAmpmPos.Add_ValueChanged({ $lbAmpmPosVal.Text = ('{0:N0}%' -f [Math]::Round($sAmpmPos.Value)) }.GetNewClosure())
    [System.Windows.Controls.Grid]::SetRow($spAmpmPos, 2); [System.Windows.Controls.Grid]::SetColumn($spAmpmPos, 1)
    [void]$gAmpm.Children.Add($spAmpmPos)

    New-Row $gAmpm 3 '左右'
    $sAmpmSide = New-Object System.Windows.Controls.ComboBox
    foreach ($a in @('左侧', '右侧')) { [void]$sAmpmSide.Items.Add($a) }
    $sAmpmSide.SelectedIndex = if ([string]$global:cfg.ampmSide -eq 'left') { 0 } else { 1 }
    $sAmpmSide.Width = 90; $sAmpmSide.HorizontalAlignment = 'Left'; $sAmpmSide.VerticalAlignment = 'Center'
    $sAmpmSide.ToolTip = 'AM/PM 显示在时间的左边还是右边'
    [System.Windows.Controls.Grid]::SetRow($sAmpmSide, 3); [System.Windows.Controls.Grid]::SetColumn($sAmpmSide, 1)
    [void]$gAmpm.Children.Add($sAmpmSide)

    [void]$spSkin.Children.Add($gAmpm)

    $hint = New-Object System.Windows.Controls.TextBlock
    $hint.Text = '图片皮肤: 在程序目录 skin/皮肤名/ 下放 0-9.png 和 s.png(冒号); 12 小时制另需 am.png / pm.png; 日期另需 h.png(年月日分隔) 与 w.png(星期); 高度/间距在此设置; info.txt 仅作选中皮肤时的默认值'
    $hint.FontSize = 11
    $hint.Foreground = [System.Windows.Media.Brushes]::Gray
    $hint.Margin = '0,6,0,0'
    $hint.TextWrapping = 'Wrap'
    [void]$spSkin.Children.Add($hint)
    $gbSkin.Content = $spSkin

    # ---------- 时间部分 ----------
    $gbTime = New-Object System.Windows.Controls.GroupBox
    $gbTime.Header = '时间样式'
    $gTime = New-Grid2

    New-Row $gTime 0 '显示'
    $sTimeVis = New-Object System.Windows.Controls.CheckBox
    $sTimeVis.IsChecked = [bool]$global:cfg.timeVis
    $sTimeVis.VerticalAlignment = 'Center'; $sTimeVis.Margin = '0,4'
    [System.Windows.Controls.Grid]::SetRow($sTimeVis, 0)
    [System.Windows.Controls.Grid]::SetColumn($sTimeVis, 1)
    [void]$gTime.Children.Add($sTimeVis)

    New-Row $gTime 1 '字体'
    $sTimeFont = New-Object System.Windows.Controls.ComboBox
    $sTimeFont.ItemsSource = $global:fontList
    $sTimeFont.IsEditable = $true
    $sTimeFont.Text = [string]$global:cfg.timeFont
    $sTimeFont.Width = 240; $sTimeFont.HorizontalAlignment = 'Left'; $sTimeFont.Margin = '0,4'
    [System.Windows.Controls.Grid]::SetRow($sTimeFont, 1)
    [System.Windows.Controls.Grid]::SetColumn($sTimeFont, 1)
    [void]$gTime.Children.Add($sTimeFont)

    New-Row $gTime 2 '字号'
    $sTimeSize = New-Object System.Windows.Controls.TextBox
    $sTimeSize.Text = [string]$global:cfg.timeSize
    $sTimeSize.Width = 60; $sTimeSize.HorizontalAlignment = 'Left'; $sTimeSize.Margin = '0,4'
    [System.Windows.Controls.Grid]::SetRow($sTimeSize, 2)
    [System.Windows.Controls.Grid]::SetColumn($sTimeSize, 1)
    [void]$gTime.Children.Add($sTimeSize)

    New-Row $gTime 3 '颜色'
    $sTimeColor = New-Object System.Windows.Controls.Button
    Update-Swatch $sTimeColor ([string]$global:cfg.timeColor)
    $sTimeColor.Width = 90; $sTimeColor.HorizontalAlignment = 'Left'; $sTimeColor.Margin = '0,4'
    $sTimeColor.Add_Click((New-SwatchClick 'timeColor' $sTimeColor))
    [System.Windows.Controls.Grid]::SetRow($sTimeColor, 3)
    [System.Windows.Controls.Grid]::SetColumn($sTimeColor, 1)
    [void]$gTime.Children.Add($sTimeColor)
    $gbTime.Content = $gTime

    # ---------- 日期部分 ----------
    $gbDate = New-Object System.Windows.Controls.GroupBox
    $gbDate.Header = '日期 (可单独设置)'
    $gDate = New-Grid2 11

    New-Row $gDate 0 '显示'
    $sDateVis = New-Object System.Windows.Controls.CheckBox
    $sDateVis.IsChecked = [bool]$global:cfg.dateVis
    $sDateVis.VerticalAlignment = 'Center'; $sDateVis.Margin = '0,4'
    [System.Windows.Controls.Grid]::SetRow($sDateVis, 0)
    [System.Windows.Controls.Grid]::SetColumn($sDateVis, 1)
    [void]$gDate.Children.Add($sDateVis)

    New-Row $gDate 1 '字体'
    $sDateFont = New-Object System.Windows.Controls.ComboBox
    $sDateFont.ItemsSource = $global:fontList
    $sDateFont.IsEditable = $true
    $sDateFont.Text = [string]$global:cfg.dateFont
    $sDateFont.Width = 240; $sDateFont.HorizontalAlignment = 'Left'; $sDateFont.Margin = '0,4'
    [System.Windows.Controls.Grid]::SetRow($sDateFont, 1)
    [System.Windows.Controls.Grid]::SetColumn($sDateFont, 1)
    [void]$gDate.Children.Add($sDateFont)

    New-Row $gDate 2 '字号'
    $sDateSize = New-Object System.Windows.Controls.TextBox
    $sDateSize.Text = [string]$global:cfg.dateSize
    $sDateSize.Width = 60; $sDateSize.HorizontalAlignment = 'Left'; $sDateSize.Margin = '0,4'
    [System.Windows.Controls.Grid]::SetRow($sDateSize, 2)
    [System.Windows.Controls.Grid]::SetColumn($sDateSize, 1)
    [void]$gDate.Children.Add($sDateSize)

    New-Row $gDate 3 '颜色'
    $sDateColor = New-Object System.Windows.Controls.Button
    Update-Swatch $sDateColor ([string]$global:cfg.dateColor)
    $sDateColor.Width = 90; $sDateColor.HorizontalAlignment = 'Left'; $sDateColor.Margin = '0,4'
    $sDateColor.Add_Click((New-SwatchClick 'dateColor' $sDateColor))
    [System.Windows.Controls.Grid]::SetRow($sDateColor, 3)
    [System.Windows.Controls.Grid]::SetColumn($sDateColor, 1)
    [void]$gDate.Children.Add($sDateColor)

    New-Row $gDate 4 '对齐'
    $sDateAlign = New-Object System.Windows.Controls.ComboBox
    foreach ($a in @('左对齐', '居中', '右对齐')) { [void]$sDateAlign.Items.Add($a) }
    $sDateAlign.SelectedIndex = switch ([string]$global:cfg.dateAlign) {
        'center' { 1 }
        'right'  { 2 }
        default  { 0 }
    }
    $sDateAlign.Width = 90; $sDateAlign.HorizontalAlignment = 'Left'; $sDateAlign.Margin = '0,4'
    [System.Windows.Controls.Grid]::SetRow($sDateAlign, 4)
    [System.Windows.Controls.Grid]::SetColumn($sDateAlign, 1)
    [void]$gDate.Children.Add($sDateAlign)

    New-Row $gDate 5 '显示星期'
    $sWeekday = New-Object System.Windows.Controls.CheckBox
    $sWeekday.Content = '在日期后显示星期'
    $sWeekday.IsChecked = [bool]$global:cfg.showWeekday
    $sWeekday.VerticalAlignment = 'Center'; $sWeekday.Margin = '0,4'
    [System.Windows.Controls.Grid]::SetRow($sWeekday, 5)
    [System.Windows.Controls.Grid]::SetColumn($sWeekday, 1)
    [void]$gDate.Children.Add($sWeekday)

    New-Row $gDate 6 '日期皮肤'
    $sDateSkin = New-Object System.Windows.Controls.CheckBox
    $sDateSkin.Content = '日期使用当前时间皮肤'
    $sDateSkin.IsChecked = [bool]$global:cfg.dateUseSkin
    $sDateSkin.VerticalAlignment = 'Center'; $sDateSkin.Margin = '0,4'
    $sDateSkin.IsEnabled = ([string]$global:cfg.mode -eq 'skin')
    [System.Windows.Controls.Grid]::SetRow($sDateSkin, 6)
    [System.Windows.Controls.Grid]::SetColumn($sDateSkin, 1)
    [void]$gDate.Children.Add($sDateSkin)

    $lbDateSkinTip = New-Object System.Windows.Controls.TextBlock
    $lbDateSkinTip.TextWrapping = 'Wrap'
    $lbDateSkinTip.FontSize = 11
    $lbDateSkinTip.Foreground = [System.Windows.Media.Brushes]::Gray
    $lbDateSkinTip.Margin = '0,6,0,0'
    $lbDateSkinTip.Text = '当前时间为文字显示，日期皮肤不可用（需在"时间/皮肤"页选择"皮肤 (图片)"）。'
    [System.Windows.Controls.Grid]::SetRow($lbDateSkinTip, 7)
    [System.Windows.Controls.Grid]::SetColumn($lbDateSkinTip, 1)
    [void]$gDate.Children.Add($lbDateSkinTip)

    New-Row $gDate 8 '日期图片大小'
    $spScale = New-Object System.Windows.Controls.StackPanel
    $spScale.Orientation = 'Horizontal'
    $sDateScale = New-Object System.Windows.Controls.TextBox
    $sDateScale.Text = [string]$global:cfg.dateImgScale
    $sDateScale.Width = 50; $sDateScale.VerticalAlignment = 'Center'
    $sDateScale.ToolTip = '日期图片高度 = 时间图片高度 × 该百分比'
    [void]$spScale.Children.Add($sDateScale)
    $lbDateScale = New-Object System.Windows.Controls.TextBlock
    $lbDateScale.Text = '%'; $lbDateScale.VerticalAlignment = 'Center'; $lbDateScale.Margin = '4,0,0,0'
    [void]$spScale.Children.Add($lbDateScale)
    [System.Windows.Controls.Grid]::SetRow($spScale, 8)
    [System.Windows.Controls.Grid]::SetColumn($spScale, 1)
    [void]$gDate.Children.Add($spScale)

    New-Row $gDate 9 '星期图片大小'
    $spWeekScale = New-Object System.Windows.Controls.StackPanel
    $spWeekScale.Orientation = 'Horizontal'
    $sWeekScale = New-Object System.Windows.Controls.TextBox
    $sWeekScale.Text = [string]$global:cfg.weekImgScale
    $sWeekScale.Width = 50; $sWeekScale.VerticalAlignment = 'Center'
    $sWeekScale.ToolTip = '星期图片高度 = 日期图片高度 × 该百分比; 星期与日期数字底边对齐'
    [void]$spWeekScale.Children.Add($sWeekScale)
    $lbWeekScale = New-Object System.Windows.Controls.TextBlock
    $lbWeekScale.Text = '%'; $lbWeekScale.VerticalAlignment = 'Center'; $lbWeekScale.Margin = '4,0,0,0'
    [void]$spWeekScale.Children.Add($lbWeekScale)
    [System.Windows.Controls.Grid]::SetRow($spWeekScale, 9)
    [System.Windows.Controls.Grid]::SetColumn($spWeekScale, 1)
    [void]$gDate.Children.Add($spWeekScale)

    New-Row $gDate 10 '星期间隔'
    $spWeekGap = New-Object System.Windows.Controls.StackPanel
    $spWeekGap.Orientation = 'Horizontal'
    $sWeekGap = New-Object System.Windows.Controls.TextBox
    $sWeekGap.Text = [string]$global:cfg.weekGap
    $sWeekGap.Width = 50; $sWeekGap.VerticalAlignment = 'Center'
    $sWeekGap.ToolTip = '日期数字与星期之间的水平间隔(像素)'
    [void]$spWeekGap.Children.Add($sWeekGap)
    $lbWeekGap = New-Object System.Windows.Controls.TextBlock
    $lbWeekGap.Text = 'px'; $lbWeekGap.VerticalAlignment = 'Center'; $lbWeekGap.Margin = '4,0,0,0'
    [void]$spWeekGap.Children.Add($lbWeekGap)
    [System.Windows.Controls.Grid]::SetRow($spWeekGap, 10)
    [System.Windows.Controls.Grid]::SetColumn($spWeekGap, 1)
    [void]$gDate.Children.Add($spWeekGap)
    $gbDate.Content = $gDate

    # 日期皮肤联动: 皮肤模式下勾选"日期使用皮肤"时, 隐藏字体/字号/颜色(行1-3折叠)
    function global:Update-DateSkinUi {
        $skinMode = ([string]$global:cfg.mode -eq 'skin')
        $hide = $skinMode -and ([bool]$sDateSkin.IsChecked)
        foreach ($i in 1, 2, 3) {
            $rd = $gDate.RowDefinitions[$i]
            if ($hide) { $rd.Height = New-Object System.Windows.GridLength(0) }
            else { $rd.Height = 'auto' }
        }
        if (-not $skinMode) {
            $lbDateSkinTip.Text = '当前时间为文字显示，日期皮肤不可用（需在"时间/皮肤"页选择"皮肤 (图片)"）。'
        } elseif ([bool]$sDateSkin.IsChecked) {
            $lbDateSkinTip.Text = '日期复用当前皮肤的图片：数字用 0-9.png，年月日之间用 h.png 连接，星期用 w.png（可另备 w1-w7.png 按星期切换）；缺少 h.png/w.png 时自动降级为横杠与文字。'
        } else {
            $lbDateSkinTip.Text = '日期当前使用文字显示，字体/字号/颜色设置生效。'
        }
    }
    $sDateSkin.Add_Checked({ Update-DateSkinUi }.GetNewClosure())
    $sDateSkin.Add_Unchecked({ Update-DateSkinUi }.GetNewClosure())

    # ---------- 其他 ----------
    $gbOther = New-Object System.Windows.Controls.GroupBox
    $gbOther.Header = '其他'
    $gOther = New-Grid2 8

    New-Row $gOther 0 '开机自启'
    $spAuto = New-Object System.Windows.Controls.StackPanel
    $spAuto.Orientation = 'Vertical'
    $sAutoStart = New-Object System.Windows.Controls.CheckBox
    $sAutoStart.Content = '随 Windows 启动自动运行'
    $sAutoStart.IsChecked = [bool]$global:cfg.autoStart
    $sAutoStart.VerticalAlignment = 'Center'
    [void]$spAuto.Children.Add($sAutoStart)
    $lbAutoNote = New-Object System.Windows.Controls.TextBlock
    $lbAutoNote.Margin = '0,3,0,0'; $lbAutoNote.TextWrapping = 'Wrap'
    $lbAutoNote.FontSize = 11; $lbAutoNote.Foreground = [System.Windows.Media.Brushes]::Gray
    [void]$spAuto.Children.Add($lbAutoNote)
    [System.Windows.Controls.Grid]::SetRow($spAuto, 0); [System.Windows.Controls.Grid]::SetColumn($spAuto, 1)
    [void]$gOther.Children.Add($spAuto)

    # 自启模式说明: 管理员模式下由任务计划以最高权限自启(免 UAC); 普通权限只能普通自启
    function global:Update-AutoStartUi {
        $hasTask = Test-AdminAutoTask
        if (Test-IsAdmin) {
            $sAutoStart.IsEnabled = $true
            if ($hasTask) {
                $lbAutoNote.Text = '已启用管理员自启（任务计划，登录时触发，无 UAC 弹窗）'
            } else {
                $lbAutoNote.Text = '保存后由任务计划以管理员权限自启（登录时触发，无 UAC 弹窗）'
            }
            $lbAutoNote.ToolTip = '任务计划程序中的 myDesktopClock 任务：以最高权限运行'
        } elseif ($hasTask) {
            $sAutoStart.IsEnabled = $false
            $lbAutoNote.Text = '已启用管理员自启；修改请先以管理员模式重新启动'
            $lbAutoNote.ToolTip = '已存在最高权限的任务计划 myDesktopClock；修改自启选项需管理员权限'
            $sAutoStart.ToolTip = '管理员自启任务需在管理员模式下修改'
            [System.Windows.Controls.ToolTipService]::SetShowOnDisabled($sAutoStart, $true)
        } else {
            $sAutoStart.IsEnabled = $true
            $lbAutoNote.Text = '普通权限自启；开机即管理员需先以管理员模式重新启动'
            $lbAutoNote.ToolTip = '当前为普通权限自启（HKCU Run）。要开机即管理员权限，请先点下方「以管理员模式重新启动」再保存'
        }
    }
    Update-AutoStartUi

    New-Row $gOther 1 '24 小时制'
    $s24h = New-Object System.Windows.Controls.CheckBox
    $s24h.IsChecked = [bool]$global:cfg.use24h
    $s24h.VerticalAlignment = 'Center'
    [System.Windows.Controls.Grid]::SetRow($s24h, 1); [System.Windows.Controls.Grid]::SetColumn($s24h, 1)
    [void]$gOther.Children.Add($s24h)

    New-Row $gOther 2 '显示秒'
    $sSec = New-Object System.Windows.Controls.CheckBox
    $sSec.IsChecked = [bool]$global:cfg.showSec
    $sSec.VerticalAlignment = 'Center'
    [System.Windows.Controls.Grid]::SetRow($sSec, 2); [System.Windows.Controls.Grid]::SetColumn($sSec, 1)
    [void]$gOther.Children.Add($sSec)

    New-Row $gOther 3 '透明度'
    $spOp = New-Object System.Windows.Controls.StackPanel
    $spOp.Orientation = 'Horizontal'
    $sOpacity = New-Object System.Windows.Controls.Slider
    $sOpacity.Minimum = 0.3; $sOpacity.Maximum = 1.0
    $sOpacity.Value = [double]$global:cfg.opacity
    $sOpacity.Width = 160; $sOpacity.VerticalAlignment = 'Center'
    [void]$spOp.Children.Add($sOpacity)
    $lbOpVal = New-Object System.Windows.Controls.TextBlock
    $lbOpVal.Text = '{0:P0}' -f [double]$global:cfg.opacity
    $lbOpVal.Margin = '8,0,0,0'; $lbOpVal.VerticalAlignment = 'Center'
    [void]$spOp.Children.Add($lbOpVal)
    $sOpacity.Add_ValueChanged({ $lbOpVal.Text = '{0:P0}' -f $sOpacity.Value }.GetNewClosure())
    [System.Windows.Controls.Grid]::SetRow($spOp, 3); [System.Windows.Controls.Grid]::SetColumn($spOp, 1)
    [void]$gOther.Children.Add($spOp)

    New-Row $gOther 4 '置顶'
    $sTop = New-Object System.Windows.Controls.CheckBox
    $sTop.IsChecked = [bool]$global:cfg.topmost
    $sTop.VerticalAlignment = 'Center'
    [System.Windows.Controls.Grid]::SetRow($sTop, 4); [System.Windows.Controls.Grid]::SetColumn($sTop, 1)
    [void]$gOther.Children.Add($sTop)

    New-Row $gOther 5 '贴底模式'
    $sBehind = New-Object System.Windows.Controls.CheckBox
    $sBehind.Content = '不遮挡其他窗口'
    $sBehind.IsChecked = [bool]$global:cfg.behindMode
    $sBehind.VerticalAlignment = 'Center'
    [System.Windows.Controls.Grid]::SetRow($sBehind, 5); [System.Windows.Controls.Grid]::SetColumn($sBehind, 1)
    [void]$gOther.Children.Add($sBehind)

    New-Row $gOther 6 '时间日期间隔'
    $sGap = New-Object System.Windows.Controls.TextBox
    $sGap.Text = [string]$global:cfg.gap
    $sGap.Width = 50; $sGap.HorizontalAlignment = 'Left'; $sGap.VerticalAlignment = 'Center'
    [System.Windows.Controls.Grid]::SetRow($sGap, 6); [System.Windows.Controls.Grid]::SetColumn($sGap, 1)
    [void]$gOther.Children.Add($sGap)

    New-Row $gOther 7 '管理员模式'
    $spAdmin = New-Object System.Windows.Controls.StackPanel
    $spAdmin.Orientation = 'Horizontal'
    $btnAdmin = New-Object System.Windows.Controls.Button
    $btnAdmin.Content = '以管理员模式重新启动'
    $btnAdmin.Padding = '8,2'; $btnAdmin.VerticalAlignment = 'Center'
    $spAdminText = New-Object System.Windows.Controls.StackPanel
    $spAdminText.Orientation = 'Vertical'; $spAdminText.VerticalAlignment = 'Center'
    $spAdminText.Margin = '10,0,0,0'
    $lbAdmin = New-Object System.Windows.Controls.TextBlock
    $lbAdmin.FontSize = 12; $lbAdmin.FontWeight = 'SemiBold'
    $lbAdminNote = New-Object System.Windows.Controls.TextBlock
    $lbAdminNote.FontSize = 11; $lbAdminNote.Margin = '0,2,0,0'
    $lbAdminNote.Foreground = [System.Windows.Media.Brushes]::Gray
    $lbAdminNote.TextWrapping = 'Wrap'
    [void]$spAdminText.Children.Add($lbAdmin)
    [void]$spAdminText.Children.Add($lbAdminNote)
    # 按当前进程实际权限刷新: 管理员模式 -> 按钮禁用并显示当前状态; 普通可提权 -> 按钮可用; 普通用户 -> 禁用
    function global:Update-AdminUi {
        [System.Windows.Controls.ToolTipService]::SetShowOnDisabled($btnAdmin, $true)
        if (Test-IsAdmin) {
            $btnAdmin.IsEnabled = $false
            $btnAdmin.Content = '已在管理员模式运行'
            $btnAdmin.ToolTip = '当前时钟已以管理员权限运行，无需再次提权'
            $lbAdmin.Text = '当前：管理员模式运行'
            $lbAdmin.Foreground = [System.Windows.Media.Brushes]::SeaGreen
            $lbAdminNote.Text = '可直接写入系统时钟'
        } elseif (Test-CanElevate) {
            $btnAdmin.IsEnabled = $true
            $btnAdmin.Content = '以管理员模式重新启动'
            $btnAdmin.ToolTip = '请求 UAC 提权后重新启动时钟，重启后可直接写入系统时钟'
            $lbAdmin.Text = '当前：普通权限运行'
            $lbAdmin.Foreground = [System.Windows.Media.Brushes]::DarkOrange
            $lbAdminNote.Text = '点击左侧按钮重启并确认 UAC'
        } else {
            $btnAdmin.IsEnabled = $false
            $btnAdmin.Content = '以管理员模式重新启动'
            $btnAdmin.ToolTip = '当前 Windows 用户不属于管理员组，无法以管理员模式启动；请换用管理员账户运行'
            $lbAdmin.Text = '当前：普通用户运行'
            $lbAdmin.Foreground = [System.Windows.Media.Brushes]::Firebrick
            $lbAdminNote.Text = '当前账户无管理员权限，无法提权'
        }
    }
    Update-AdminUi
    $btnAdmin.Add_Click({
        if ((Test-IsAdmin) -or (-not (Test-CanElevate))) { return }
        Save-Cfg
        # 先关设置窗, 再请求提权启动新实例; 失败则保持当前实例继续运行
        try { $sw.Close() } catch { }
        $oldPid = $PID
        $launched = $false
        $canceled = $false
        $errMsg = ''
        # 新实例带 -SkipSingleInstance (旧实例尚未退出时不被单实例检查拦下) 和 -ReadyFile (初始化完成后写信号文件)
        $sigFile = Join-Path ([System.IO.Path]::GetTempPath()) ('myDesktopClock_ready_' + $oldPid + '.txt')
        try { Remove-Item -LiteralPath $sigFile -Force -ErrorAction SilentlyContinue } catch { }
        $runArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
                     '-File', ('"{0}"' -f $global:scriptPath), '-SkipSingleInstance', '-ReadyFile', ('"{0}"' -f $sigFile))
        try {
            $ep = Start-Process -FilePath 'powershell.exe' -Verb RunAs -WindowStyle Hidden -PassThru -ArgumentList $runArgs -ErrorAction Stop
            if ($ep) { $launched = $true }
        } catch {
            $errMsg = $_.Exception.Message
            Write-ClockError ('RunAs: ' + $errMsg)
            if ($errMsg -match '取消|cancel') {
                # 用户在 UAC 提示中选择了"否"
                $canceled = $true
            } else {
                # 回退: Shell.Application 的 runas 谓词(与资源管理器右键"以管理员身份运行"同通道)
                try {
                    $shApp = New-Object -ComObject Shell.Application
                    $shApp.ShellExecute('powershell.exe', ($runArgs -join ' '), $PSScriptRoot, 'runas', 0)
                    $launched = $true
                } catch {
                    $errMsg = $_.Exception.Message
                    if ($errMsg -match '取消|cancel') { $canceled = $true; $launched = $false }
                    Write-ClockError ('RunAs shell: ' + $errMsg)
                }
            }
        }
        if ($launched) {
            # 等待新实例写 ReadyFile(最多约 6 秒; 不依赖读取高权限进程命令行), 确认后再关闭当前实例
            $alive = $false
            for ($i = 0; $i -lt 24; $i++) {
                Start-Sleep -Milliseconds 250
                if (Test-Path -LiteralPath $sigFile) { $alive = $true; break }
            }
            try { Remove-Item -LiteralPath $sigFile -Force -ErrorAction SilentlyContinue } catch { }
            if ($alive) {
                # 先释放单实例互斥体, 让新实例立刻完成接管, 再关闭自己
                try { if ($global:singleInstanceMutex) { $global:singleInstanceMutex.Dispose(); $global:singleInstanceMutex = $null } } catch { }
                $win.Close()
            } else {
                [System.Windows.MessageBox]::Show('未能以管理员模式启动（授权被取消或系统拒绝）。时钟继续以当前权限运行。', '提示',
                    'OK', 'Warning') | Out-Null
            }
        } elseif ($canceled) {
            [System.Windows.MessageBox]::Show('已取消 UAC 授权，时钟继续以当前权限运行。', '提示',
                'OK', 'Information') | Out-Null
        } else {
            [System.Windows.MessageBox]::Show(('未能以管理员模式启动：系统拒绝了提权请求（{0}）。' -f $errMsg) +
                "`r`n可关闭此时钟后，手动右键 myDesktopClock.exe 选择「以管理员身份运行」。`r`n时钟继续以当前权限运行。", '提示',
                'OK', 'Warning') | Out-Null
        }
    }.GetNewClosure())
    [void]$spAdmin.Children.Add($btnAdmin)
    [void]$spAdmin.Children.Add($spAdminText)
    [System.Windows.Controls.Grid]::SetRow($spAdmin, 7); [System.Windows.Controls.Grid]::SetColumn($spAdmin, 1)
    [void]$gOther.Children.Add($spAdmin)
    $gbOther.Content = $gOther

    # ---------- 切换页: 时间/皮肤 (单选) / 日期 / 其他 ----------
    function global:Set-Mode([string]$m) {
        $global:cfg.mode = $m
        if ($m -eq 'skin') {
            $gbTime.Visibility = 'Collapsed'
            $gbSkin.Visibility = 'Visible'
        } else {
            $gbSkin.Visibility = 'Collapsed'
            $gbTime.Visibility = 'Visible'
        }
        # 日期皮肤依赖时间皮肤: 时间非皮肤模式时禁用
        $sDateSkin.IsEnabled = ($m -eq 'skin')
        Update-DateSkinUi
    }

    $spMode = New-Object System.Windows.Controls.StackPanel
    $spMode.Orientation = 'Horizontal'
    $spMode.Margin = '0,0,0,6'
    $rbTime = New-Object System.Windows.Controls.RadioButton
    $rbTime.Content = '时间 (文字)'
    $rbTime.GroupName = 'clockMode'
    $rbTime.Margin = '0,0,20,0'; $rbTime.VerticalAlignment = 'Center'
    $rbTime.Add_Checked({ Set-Mode 'time' }.GetNewClosure())
    [void]$spMode.Children.Add($rbTime)
    $rbSkin = New-Object System.Windows.Controls.RadioButton
    $rbSkin.Content = '皮肤 (图片)'
    $rbSkin.GroupName = 'clockMode'
    $rbSkin.VerticalAlignment = 'Center'
    $rbSkin.Add_Checked({ Set-Mode 'skin' }.GetNewClosure())
    [void]$spMode.Children.Add($rbSkin)

    # 叠放两个面板, 单选切换可见性 (避免控件重挂父级)
    $modeHost = New-Object System.Windows.Controls.Grid
    [void]$modeHost.Children.Add($gbSkin)
    [void]$modeHost.Children.Add($gbTime)

    $tabCtl = New-Object System.Windows.Controls.TabControl
    $tabCtl.Margin = '0,0,0,4'

    $tabMode = New-Object System.Windows.Controls.TabItem
    $tabMode.Header = '时间'
    $spModeTab = New-Object System.Windows.Controls.StackPanel
    $spModeTab.Margin = '12'
    [void]$spModeTab.Children.Add($spMode)
    [void]$spModeTab.Children.Add($modeHost)
    $tabMode.Content = $spModeTab
    [void]$tabCtl.Items.Add($tabMode)

    $tabDate = New-Object System.Windows.Controls.TabItem
    $tabDate.Header = '日期'
    $tabDate.Content = $gbDate
    [void]$tabCtl.Items.Add($tabDate)

    $tabOther = New-Object System.Windows.Controls.TabItem
    $tabOther.Header = '其他'
    $tabOther.Content = $gbOther
    [void]$tabCtl.Items.Add($tabOther)

    # ---------- 时间校准页 ----------
    $spSync = New-Object System.Windows.Controls.StackPanel
    $spSync.Margin = '12'

    $sNtpEn = New-Object System.Windows.Controls.CheckBox
    $sNtpEn.Content = '自动同步时间服务器校准本地时间'
    $sNtpEn.IsChecked = [bool]$global:cfg.ntpEnabled
    $sNtpEn.Margin = '0,0,0,8'
    [void]$spSync.Children.Add($sNtpEn)

    $gSync = New-Grid2 3
    New-Row $gSync 0 '时间服务器'
    $sNtpServer = New-Object System.Windows.Controls.ComboBox
    foreach ($k in $global:ntpServers.Keys) { [void]$sNtpServer.Items.Add($k) }
    $sNtpServer.Width = 240; $sNtpServer.HorizontalAlignment = 'Left'
    foreach ($k in $global:ntpServers.Keys) {
        if ($global:ntpServers[$k] -eq [string]$global:cfg.ntpServer) { $sNtpServer.SelectedItem = $k; break }
    }
    if (-not $sNtpServer.SelectedItem) { $sNtpServer.SelectedIndex = 0 }
    [System.Windows.Controls.Grid]::SetRow($sNtpServer, 0); [System.Windows.Controls.Grid]::SetColumn($sNtpServer, 1)
    [void]$gSync.Children.Add($sNtpServer)

    New-Row $gSync 1 '同步间隔'
    $sNtpInt = New-Object System.Windows.Controls.ComboBox
    foreach ($k in @('每12小时', '每天', '每星期')) { [void]$sNtpInt.Items.Add($k) }
    $sNtpInt.Width = 120; $sNtpInt.HorizontalAlignment = 'Left'
    $sNtpInt.SelectedIndex = switch ([string]$global:cfg.ntpInterval) {
        '1w' { 2 }
        '1d' { 1 }
        default { 0 }
    }
    [System.Windows.Controls.Grid]::SetRow($sNtpInt, 1); [System.Windows.Controls.Grid]::SetColumn($sNtpInt, 1)
    [void]$gSync.Children.Add($sNtpInt)

    New-Row $gSync 2 '立即同步'
    $spSyncBtn = New-Object System.Windows.Controls.StackPanel
    $spSyncBtn.Orientation = 'Horizontal'
    $btnSyncNow = New-Object System.Windows.Controls.Button
    $btnSyncNow.Content = '立即同步'; $btnSyncNow.Width = 90; $btnSyncNow.Padding = '0,2'
    [void]$spSyncBtn.Children.Add($btnSyncNow)
    $lbSyncStatus = New-Object System.Windows.Controls.TextBlock
    $lbSyncStatus.VerticalAlignment = 'Center'; $lbSyncStatus.Margin = '10,0,0,0'
    $lbSyncStatus.Text = if ([string]$global:cfg.lastSyncTime) {
        ('上次: {0} {1}' -f $global:cfg.lastSyncTime, $global:cfg.lastSyncResult)
    } else { '上次: 从未同步' }
    [void]$spSyncBtn.Children.Add($lbSyncStatus)
    [System.Windows.Controls.Grid]::SetRow($spSyncBtn, 2); [System.Windows.Controls.Grid]::SetColumn($spSyncBtn, 1)
    [void]$gSync.Children.Add($spSyncBtn)
    [void]$spSync.Children.Add($gSync)

    $lbSyncTitle = New-Object System.Windows.Controls.TextBlock
    $lbSyncTitle.Text = '同步记录 (最近 8 次, 完整记录在程序目录 sync_log.txt):'
    $lbSyncTitle.Margin = '0,10,0,4'
    [void]$spSync.Children.Add($lbSyncTitle)
    $lbSyncLog = New-Object System.Windows.Controls.ListBox
    $lbSyncLog.Height = 110
    function global:Refresh-SyncLog {
        $lbSyncLog.Items.Clear()
        foreach ($l in (Get-SyncLogTail 8)) { [void]$lbSyncLog.Items.Add($l) }
    }
    Refresh-SyncLog
    [void]$spSync.Children.Add($lbSyncLog)

    $hintNtp = New-Object System.Windows.Controls.TextBlock
    if (Test-IsAdmin) {
        $hintNtp.Text = '当前为管理员模式运行：校准结果会直接写入系统时钟。程序启动后按上次同步记录与间隔自动继续。'
    } else {
        $hintNtp.Text = '当前为普通权限运行：校准仅查询并记录偏差，写入系统时钟需管理员权限（可在「其他」页点击「以管理员模式重新启动」）。程序启动后按上次同步记录与间隔自动继续。'
    }
    $hintNtp.FontSize = 11; $hintNtp.Foreground = [System.Windows.Media.Brushes]::Gray
    $hintNtp.TextWrapping = 'Wrap'; $hintNtp.Margin = '0,8,0,0'
    [void]$spSync.Children.Add($hintNtp)

    $btnSyncNow.Add_Click({
        $disp = [string]$sNtpServer.SelectedItem
        if ($disp -and $global:ntpServers.Contains($disp)) { $global:cfg.ntpServer = [string]$global:ntpServers[$disp] }
        $r = Invoke-TimeSync
        if ($r.ok) { $lbSyncStatus.Text = ('上次: 同步成功 (偏差 {0:N0} ms)' -f $r.offsetMs) }
        else { $lbSyncStatus.Text = ('上次: 同步失败 ({0})' -f $r.msg) }
        Refresh-SyncLog
    }.GetNewClosure())

    $tabSync = New-Object System.Windows.Controls.TabItem
    $tabSync.Header = '时间校准'
    $tabSync.Content = $spSync
    [void]$tabCtl.Items.Add($tabSync)

    # ---------- 备份页 ----------
    $spBackup = New-Object System.Windows.Controls.StackPanel
    $spBackup.Margin = '12'

    $lbBackup = New-Object System.Windows.Controls.TextBlock
    $lbBackup.Text = '把当前全部设置(皮肤、字体、颜色、位置、时间校准选项等)导出为文件备份, 或从备份文件导入恢复。'
    $lbBackup.TextWrapping = 'Wrap'
    $lbBackup.Margin = '0,4,0,12'
    [void]$spBackup.Children.Add($lbBackup)

    $spBackupBtn = New-Object System.Windows.Controls.StackPanel
    $spBackupBtn.Orientation = 'Horizontal'; $spBackupBtn.Margin = '0,0,0,12'
    $btnExport = New-Object System.Windows.Controls.Button
    $btnExport.Content = '导出设置...'; $btnExport.Width = 100; $btnExport.Padding = '0,3'; $btnExport.Margin = '0,0,12,0'
    [void]$spBackupBtn.Children.Add($btnExport)
    $btnImport = New-Object System.Windows.Controls.Button
    $btnImport.Content = '导入设置...'; $btnImport.Width = 100; $btnImport.Padding = '0,3'
    [void]$spBackupBtn.Children.Add($btnImport)
    [void]$spBackup.Children.Add($spBackupBtn)

    $btnExport.Add_Click({
        try {
            $dlg = New-Object Microsoft.Win32.SaveFileDialog
            $dlg.Filter = '时钟设置备份 (*.json)|*.json'
            $dlg.FileName = 'clock_settings_backup.json'
            if ($dlg.ShowDialog()) {
                $global:cfg | ConvertTo-Json -Depth 3 |
                    Set-Content -Path $dlg.FileName -Encoding UTF8
                [System.Windows.MessageBox]::Show('设置已导出到: ' + $dlg.FileName, '导出成功',
                    'OK', 'Information') | Out-Null
            }
        } catch {
            [System.Windows.MessageBox]::Show(('导出失败: {0}' -f $_.Exception.Message), '错误',
                'OK', 'Error') | Out-Null
        }
    }.GetNewClosure())

    $btnImport.Add_Click({
        try {
            $dlg = New-Object Microsoft.Win32.OpenFileDialog
            $dlg.Filter = '时钟设置备份 (*.json)|*.json|所有文件 (*.*)|*.*'
            if ($dlg.ShowDialog()) {
                $loaded = Get-Content -Path $dlg.FileName -Raw -Encoding UTF8 | ConvertFrom-Json
                foreach ($p in $loaded.PSObject.Properties) {
                    if ($null -ne $p.Value) { $global:cfg[$p.Name] = $p.Value }
                }
                Save-Cfg
                Apply-Clock
                # 同步注册表自启状态
                Set-AutoStart ([bool]$global:cfg.autoStart) | Out-Null
                [System.Windows.MessageBox]::Show('设置已导入, 程序即将自动重启以使全部设置生效。', '导入成功',
                    'OK', 'Information') | Out-Null
                # 自动重启: 先关设置窗 -> 确认新实例拉起成功 -> 再关闭时钟窗口退出当前进程
                try { $sw.Close() } catch { }
                $newProc = $null
                try {
                    $newProc = Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -PassThru -ArgumentList @(
                        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
                        '-File', ('"{0}"' -f $global:scriptPath), '-SkipSingleInstance'
                    )
                } catch { Write-ClockError ('Restart: ' + $_.Exception.Message) }
                if ($newProc) {
                    $win.Close()
                } else {
                    [System.Windows.MessageBox]::Show('自动重启失败, 请手动重新启动程序。', '提示',
                        'OK', 'Warning') | Out-Null
                }
            }
        } catch {
            [System.Windows.MessageBox]::Show(('导入失败: {0}' -f $_.Exception.Message), '错误',
                'OK', 'Error') | Out-Null
        }
    }.GetNewClosure())

    $tabBackup = New-Object System.Windows.Controls.TabItem
    $tabBackup.Header = '备份'
    $tabBackup.Content = $spBackup
    [void]$tabCtl.Items.Add($tabBackup)

    # 默认/恢复到配置中的模式
    if ([string]$global:cfg.mode -eq 'skin') { $rbSkin.IsChecked = $true } else { $rbTime.IsChecked = $true }

    # ---------- 按钮行 ----------
    $spBtn = New-Object System.Windows.Controls.StackPanel
    $spBtn.Orientation = 'Horizontal'
    $spBtn.Margin = '0,12,0,0'
    $spBtn.HorizontalAlignment = 'Right'

    $btnOk = New-Object System.Windows.Controls.Button
    $btnOk.Content = '应用'; $btnOk.Width = 80; $btnOk.Margin = '0,0,8,0'; $btnOk.Padding = '0,4'
    $btnOk.Add_Click({
        $sz = 0.0
        $tf = $sTimeFont.Text.Trim(); if ($tf) { $global:cfg.timeFont = $tf }
        if ([double]::TryParse($sTimeSize.Text, [ref]$sz) -and $sz -ge 8 -and $sz -le 200) { $global:cfg.timeSize = $sz }
        $global:cfg.timeVis = [bool]$sTimeVis.IsChecked
        $df = $sDateFont.Text.Trim(); if ($df) { $global:cfg.dateFont = $df }
        if ([double]::TryParse($sDateSize.Text, [ref]$sz) -and $sz -ge 8 -and $sz -le 200) { $global:cfg.dateSize = $sz }
        $global:cfg.dateVis = [bool]$sDateVis.IsChecked
        $global:cfg.dateAlign = switch ([string]$sDateAlign.SelectedItem) {
            '居中'   { 'center' }
            '右对齐' { 'right' }
            default  { 'left' }
        }
        $global:cfg.showWeekday = [bool]$sWeekday.IsChecked
        $global:cfg.dateUseSkin = [bool]$sDateSkin.IsChecked
        if ([double]::TryParse($sDateScale.Text, [ref]$sz) -and $sz -ge 20 -and $sz -le 200) { $global:cfg.dateImgScale = $sz }
        if ([double]::TryParse($sWeekScale.Text, [ref]$sz) -and $sz -ge 20 -and $sz -le 200) { $global:cfg.weekImgScale = $sz }
        if ([double]::TryParse($sWeekGap.Text, [ref]$sz) -and $sz -ge 0 -and $sz -le 100) { $global:cfg.weekGap = $sz }
        $global:cfg.use24h = [bool]$s24h.IsChecked
        $global:cfg.showSec = [bool]$sSec.IsChecked
        $global:cfg.topmost = [bool]$sTop.IsChecked
        $global:cfg.behindMode = [bool]$sBehind.IsChecked
        if ([double]::TryParse($sGap.Text, [ref]$sz) -and $sz -ge 0 -and $sz -le 100) { $global:cfg.gap = $sz }
        $global:cfg.opacity = [Math]::Round($sOpacity.Value, 2)
        $global:cfg.bgTransparent = [bool]$sBgTrans.IsChecked
        if ([double]::TryParse($sImgH.Text, [ref]$sz) -and $sz -ge 20 -and $sz -le 400) { $global:cfg.imgHeight = $sz }
        if ([double]::TryParse($sImgS.Text, [ref]$sz) -and $sz -ge 0 -and $sz -le 80) { $global:cfg.imgSpacing = $sz }
        # AM/PM (12 小时制)
        $global:cfg.ampmSize = [Math]::Round($sAmpmSize.Value)
        if ([double]::TryParse($sAmpmGap.Text, [ref]$sz) -and $sz -ge 0 -and $sz -le 200) { $global:cfg.ampmGap = $sz }
        $global:cfg.ampmPos = [Math]::Round($sAmpmPos.Value)
        $global:cfg.ampmSide = if ([string]$sAmpmSide.SelectedItem -eq '左侧') { 'left' } else { 'right' }
        $sel = [string]$sSkin.SelectedItem
        if ($global:skins.ContainsKey($sel) -or $global:imageSkins.Contains($sel)) { $global:cfg.skin = $sel }
        else { $global:cfg.skin = '自定义' }

        # 时间校准
        $global:cfg.ntpEnabled = [bool]$sNtpEn.IsChecked
        $disp = [string]$sNtpServer.SelectedItem
        if ($disp -and $global:ntpServers.Contains($disp)) { $global:cfg.ntpServer = [string]$global:ntpServers[$disp] }
        $global:cfg.ntpInterval = switch ([string]$sNtpInt.SelectedItem) {
            '每天'   { '1d' }
            '每星期' { '1w' }
            default  { '12h' }
        }
        # 开机自启 (管理员模式: 任务计划最高权限自启; 普通权限: HKCU Run)
        $autoOk = Set-AutoStart ([bool]$sAutoStart.IsChecked)
        Update-AutoStartUi

        Apply-Clock
        Save-Cfg
        if (-not $autoOk) {
            [System.Windows.MessageBox]::Show('开机自启设置未能完全生效（管理员自启任务注册失败）。请查看程序目录 clock_error.log。', '提示',
                'OK', 'Warning') | Out-Null
        }
    }.GetNewClosure())
    [void]$spBtn.Children.Add($btnOk)

    $btnReset = New-Object System.Windows.Controls.Button
    $btnReset.Content = '恢复默认'; $btnReset.Width = 80; $btnReset.Margin = '0,0,8,0'; $btnReset.Padding = '0,4'
    $btnReset.Add_Click({
        foreach ($k in $global:defaultCfg.Keys) { $global:cfg[$k] = $global:defaultCfg[$k] }
        $sTimeVis.IsChecked = $global:cfg.timeVis
        $sTimeFont.Text = [string]$global:cfg.timeFont
        $sTimeSize.Text = [string]$global:cfg.timeSize
        Update-Swatch $sTimeColor ([string]$global:cfg.timeColor)
        $sDateVis.IsChecked = $global:cfg.dateVis
        $sDateFont.Text = [string]$global:cfg.dateFont
        $sDateSize.Text = [string]$global:cfg.dateSize
        Update-Swatch $sDateColor ([string]$global:cfg.dateColor)
        $sDateAlign.SelectedIndex = switch ([string]$global:cfg.dateAlign) {
            'center' { 1 }
            'right'  { 2 }
            default  { 0 }
        }
        $sWeekday.IsChecked = [bool]$global:cfg.showWeekday
        $sDateSkin.IsChecked = [bool]$global:cfg.dateUseSkin
        $sDateScale.Text = [string]$global:cfg.dateImgScale
        $sWeekScale.Text = [string]$global:cfg.weekImgScale
        $sWeekGap.Text = [string]$global:cfg.weekGap
        $s24h.IsChecked = $global:cfg.use24h
        $sSec.IsChecked = $global:cfg.showSec
        $sOpacity.Value = [double]$global:cfg.opacity
        $sTop.IsChecked = $global:cfg.topmost
        $sBehind.IsChecked = $global:cfg.behindMode
        $sGap.Text = [string]$global:cfg.gap
        Update-Swatch $sBg ([string]$global:cfg.bg)
        $sBgTrans.IsChecked = [bool]$global:cfg.bgTransparent
        $sImgH.Text = [string]$global:cfg.imgHeight
        $sImgS.Text = [string]$global:cfg.imgSpacing
        $sAmpmSize.Value = [double]$global:cfg.ampmSize
        $sAmpmGap.Text = [string]$global:cfg.ampmGap
        $sAmpmPos.Value = [double]$global:cfg.ampmPos
        $sAmpmSide.SelectedIndex = if ([string]$global:cfg.ampmSide -eq 'left') { 0 } else { 1 }
        $sSkin.SelectedItem = [string]$global:cfg.skin
        if ([string]$global:cfg.mode -eq 'skin') { $rbSkin.IsChecked = $true } else { $rbTime.IsChecked = $true }
        # 时间校准 / 开机自启
        $sNtpEn.IsChecked = [bool]$global:cfg.ntpEnabled
        foreach ($k in $global:ntpServers.Keys) {
            if ($global:ntpServers[$k] -eq [string]$global:cfg.ntpServer) { $sNtpServer.SelectedItem = $k; break }
        }
        $sNtpInt.SelectedIndex = switch ([string]$global:cfg.ntpInterval) {
            '1w' { 2 }
            '1d' { 1 }
            default { 0 }
        }
        $sAutoStart.IsChecked = [bool]$global:cfg.autoStart
        Refresh-SyncLog
        Apply-Clock
        Save-Cfg
    }.GetNewClosure())
    [void]$spBtn.Children.Add($btnReset)

    $btnClose = New-Object System.Windows.Controls.Button
    $btnClose.Content = '关闭'; $btnClose.Width = 80; $btnClose.Padding = '0,4'
    $btnClose.Add_Click({ $sw.Close() }.GetNewClosure())
    [void]$spBtn.Children.Add($btnClose)

    [void]$root.Children.Add($tabCtl)
    [void]$root.Children.Add($spBtn)
    $sw.Content = $root
    $global:settingsOpen = $true
    [void]$sw.ShowDialog()
}

# ================= 右键菜单 =================
$menu = New-Object System.Windows.Controls.ContextMenu

$miSet = New-Object System.Windows.Controls.MenuItem
$miSet.Header = '设置...'
$miSet.FontWeight = 'Bold'
$miSet.Add_Click({ Show-Settings })
$menu.Items.Add($miSet) | Out-Null

$menu.Items.Add((New-Object System.Windows.Controls.Separator)) | Out-Null

$mi24h = New-Object System.Windows.Controls.MenuItem
$mi24h.Header = '切换 12/24 小时制'
$mi24h.Add_Click({ $global:cfg.use24h = !$global:cfg.use24h; Update-ClockText; Save-Cfg })
$menu.Items.Add($mi24h) | Out-Null

$miSec = New-Object System.Windows.Controls.MenuItem
$miSec.Header = '显示/隐藏秒'
$miSec.Add_Click({ $global:cfg.showSec = !$global:cfg.showSec; Update-ClockText; Save-Cfg })
$menu.Items.Add($miSec) | Out-Null

$miTop = New-Object System.Windows.Controls.MenuItem
$miTop.Header = '窗口置顶开关'
$miTop.Add_Click({ $global:cfg.topmost = !$global:cfg.topmost; $win.Topmost = [bool]$global:cfg.topmost; Save-Cfg })
$menu.Items.Add($miTop) | Out-Null

$menu.Items.Add((New-Object System.Windows.Controls.Separator)) | Out-Null

$miExit = New-Object System.Windows.Controls.MenuItem
$miExit.Header = '退出 (Esc)'
$miExit.Add_Click({ $win.Close() })
$menu.Items.Add($miExit) | Out-Null

$win.ContextMenu = $menu

# ================= 托盘图标 =================
# 窗口/设置页标题栏图标 (BitmapImage 加载 PNG, 避开类型字面量解析问题)
try {
    $bi = New-Object System.Windows.Media.Imaging.BitmapImage
    $bi.BeginInit(); $bi.UriSource = New-Object System.Uri($global:iconPngPath); $bi.EndInit()
    $bi.Freeze()
    $win.Icon = $bi
    $global:appIcon = $bi
} catch { $global:appIcon = $null }

# 系统托盘: 左键 显示/隐藏时钟, 右键 弹出与窗口相同的菜单
$ni = $null
try {
    Add-Type -AssemblyName System.Drawing
    $ni = New-Object System.Windows.Forms.NotifyIcon
    $ni.Icon = New-Object System.Drawing.Icon($global:iconIcoPath)
    $ni.Text = '桌面时钟 - 左键设置, 右键菜单'
    $ni.Visible = $true
    $ni.Add_MouseUp({
        if ([string]$_.Button -eq 'Left') {
            # 左键: 打开设置(防重入), 时钟若被隐藏先召回
            if ($global:settingsOpen) { return }
            if (-not $win.IsVisible) { try { $win.Show() } catch { } }
            try { Show-Settings } catch { }
        } elseif ([string]$_.Button -eq 'Right') {
            if (-not $win.IsVisible) { try { $win.Show() } catch { } }
            $menu.PlacementTarget = $win
            $menu.Placement = 'MousePoint'
            $menu.IsOpen = $true
        }
    })
    $win.Add_Closing({ if ($ni) { try { $ni.Visible = $false; $ni.Dispose() } catch { } } })
} catch { }

# ================= 字体列表 + 启动 =================
$global:fontList = [System.Windows.Media.Fonts]::SystemFontFamilies |
    ForEach-Object { $_.Source } | Sort-Object

# 启动自愈: 自启注册项跟随当前程序位置并清理重复项
try { Repair-AutoStart } catch { }

# 重启握手: 通知旧实例新实例已就绪(旧实例据此关闭自身); 并等待旧实例释放单实例互斥体
if ($ReadyFile) {
    try { [System.IO.File]::WriteAllText($ReadyFile, [string]$PID) } catch { }
}
if ($global:waitMutexAfterInit) {
    $created2 = $false
    for ($i = 0; $i -lt 80 -and -not $created2; $i++) {
        Start-Sleep -Milliseconds 100
        $m2 = $null
        try {
            $m2 = New-Object System.Threading.Mutex($true, $mutexName, [ref]$created2)
            if ($created2) { $global:singleInstanceMutex = $m2 }
        } catch [System.UnauthorizedAccessException] { $created2 = $false } catch { break }
        if (-not $created2 -and $m2) { try { $m2.Dispose() } catch { } }   # 每次失败尝试都必须释放句柄
    }
    if (-not $created2) {
        Write-ClockError 'SingleInstance: 旧实例未释放互斥体, 新实例退出'
        exit
    }
}

Apply-Clock
[void]$win.ShowDialog()
