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
