// myDesktopClock 启动器
// 职责: 单实例互斥 + 以隐藏窗口方式拉起同目录 Clock.ps1, 无控制台黑框
// 编译: csc /nologo /target:winexe /out:myDesktopClock.exe /win32icon:clock_icon.ico launcher.cs
// SPDX-License-Identifier: MIT
// Copyright (c) 2026 David Kwan
using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Threading;

namespace myDesktopClock
{
    internal static class Program
    {
        [STAThread]
        private static void Main()
        {
            bool createdNew;
            using (var mutex = new Mutex(true, "myDesktopClock_SingleInstance", out createdNew))
            {
                if (!createdNew) return;   // 已有实例在跑

                string dir = Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location);
                if (string.IsNullOrEmpty(dir)) return;
                string script = Path.Combine(dir, "Clock.ps1");
                if (!File.Exists(script)) return;

                var psi = new ProcessStartInfo
                {
                    FileName = "powershell.exe",
                    Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + script + "\"",
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    WorkingDirectory = dir
                };
                Process.Start(psi);
            }
        }
    }
}
