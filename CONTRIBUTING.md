# 贡献指南

感谢关注 DesktopClock！欢迎通过 Issue 反馈问题、提交 PR 改进代码或补充皮肤素材。

## 开发环境

- Windows 10 / 11
- Windows PowerShell 5.1（系统自带，无需安装任何依赖）
- 可选：Visual Studio Code（PowerShell 扩展便于调试）

## 代码约定

- 主程序为单文件 `Clock.ps1`，UTF-8 **带 BOM** 编码（PowerShell 5.1 无 BOM 时中文按 ANSI 解析会乱码，务必保持）
- 注释使用中文，与现有风格保持一致
- 优先使用 `New-Object` 创建 WPF 类型；类型字面量（`[Some.Type]`）在本项目运行环境的历史上出现过解析问题，改动前请先验证
- 新增设置项需要三处同步：
  1. `$global:defaultCfg` 默认值
  2. 设置界面控件 + 「应用」读取 + 「恢复默认」重置
  3. `Apply-Clock`（或对应渲染函数）中的生效逻辑

## 提交前检查

1. 语法检查通过：

   ```powershell
   $err = $null
   [void][System.Management.Automation.Language.Parser]::ParseFile(
       '<路径>/Clock.ps1', [ref]$null, [ref]$err)
   $err.Count   # 应为 0
   ```

2. 实际运行验证过改动效果（本项目多个历史 bug 属"静默失败"——不报错但渲染异常，务必肉眼确认 UI）
3. 涉及皮肤格式的改动，同步更新 `README.md` 的皮肤格式章节与 `skin/皮肤说明.txt`
4. 用户可见的行为变化，更新 `CHANGELOG.md`（Unreleased 段）

## 反馈 Issue 时请附上

- Windows 版本
- 复现步骤
- 如涉及显示问题：截图（设置窗口或时钟区域）
- `clock_settings.json` 内容（如与配置相关）

## 分支模型

- `main` 为稳定分支
- 功能开发请从 `main` 拉出特性分支（如 `feat/date-skin-scale`），PR 回 `main`
