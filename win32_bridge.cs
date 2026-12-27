// myDesktopClock Win32 桥接: 贴底/鼠标穿透/系统时间校准
// 预编译为 myDesktopClock.win32.dll 随程序分发, 避免运行时 Add-Type 在 %TEMP% 编译 DLL 被杀软/清理工具抢删
// SPDX-License-Identifier: MIT
// Copyright (c) 2026 David Kwan
using System;
using System.Runtime.InteropServices;

namespace Win32
{
    public static class Native
    {
        [StructLayout(LayoutKind.Sequential)]
        public struct SYSTEMTIME
        {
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
        public static bool CanElevate()
        {
            IntPtr token;
            if (!OpenProcessToken(GetCurrentProcess(), 0x0008, out token)) return false;
            try
            {
                int type, ret;
                if (!GetTokenInformation(token, 18, out type, 4, out ret)) return false;
                return type == 2 || type == 3;
            }
            finally { CloseHandle(token); }
        }
    }
}
