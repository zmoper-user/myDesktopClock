# myDesktopClock exe 构建脚本
# 用法: powershell.exe -NoProfile -ExecutionPolicy Bypass -File build.ps1
# 原理: Add-Type (CodeDom) 编译 launcher.cs, CompilerOptions 传 /target:winexe /win32icon
# SPDX-License-Identifier: MIT
$ErrorActionPreference = 'Stop'
$dir = $PSScriptRoot
$src = [System.IO.File]::ReadAllText((Join-Path $dir 'launcher.cs'))
$out = Join-Path $dir 'myDesktopClock.exe'
$icon = Join-Path $dir 'clock_icon.ico'

$cp = New-Object System.CodeDom.Compiler.CompilerParameters
$cp.CompilerOptions = '/nologo /target:winexe /win32icon:"' + $icon + '"'
$cp.OutputAssembly = $out
$cp.GenerateExecutable = $true
$cp.IncludeDebugInformation = $false
[void]$cp.ReferencedAssemblies.Add('System.dll')
[void]$cp.ReferencedAssemblies.Add('System.Core.dll')

Add-Type -TypeDefinition $src -CompilerParameters $cp

$exe = Get-Item $out
Write-Output ('BUILD_OK ' + $exe.FullName + ' ' + $exe.Length + 'B')

# Win32 桥接 DLL: 预编译避免运行时在 %TEMP% 生成临时 DLL 被抢删
$bridgeSrc = [System.IO.File]::ReadAllText((Join-Path $dir 'win32_bridge.cs'))
$bridgeOut = Join-Path $dir 'myDesktopClock.win32.dll'
$cp2 = New-Object System.CodeDom.Compiler.CompilerParameters
$cp2.CompilerOptions = '/nologo /target:library'
$cp2.OutputAssembly = $bridgeOut
$cp2.GenerateExecutable = $false
$cp2.IncludeDebugInformation = $false
[void]$cp2.ReferencedAssemblies.Add('System.dll')
[void]$cp2.ReferencedAssemblies.Add('System.Core.dll')
Add-Type -TypeDefinition $bridgeSrc -CompilerParameters $cp2
$dll = Get-Item $bridgeOut
Write-Output ('BUILD_OK ' + $dll.FullName + ' ' + $dll.Length + 'B')
