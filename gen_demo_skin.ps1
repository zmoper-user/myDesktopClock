# 生成演示图片皮肤 "霓虹数字" (0-9.png + s.png + h.png + w.png) - 透明底霓虹青色 (WPF TextBlock 渲染)
Add-Type -AssemblyName PresentationFramework

$skinDir = Join-Path $PSScriptRoot 'skin\霓虹数字'
New-Item -ItemType Directory -Path $skinDir -Force | Out-Null

$brush = New-Object System.Windows.Media.SolidColorBrush(
    [System.Windows.Media.Color]::FromRgb(0, 229, 255))

function Save-Glyph([string]$file, [string]$text, [double]$fontSize, [double]$scaleY = 1.0) {
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = $text
    $tb.FontFamily = 'Segoe UI'
    $tb.FontWeight = 'Bold'
    $tb.FontSize = $fontSize
    $tb.Foreground = $brush
    $tb.Padding = '10,8,10,8'

    $maxSize = New-Object System.Windows.Size([double]::MaxValue, [double]::MaxValue)
    $tb.Measure($maxSize)
    $sz = $tb.DesiredSize
    $tb.Arrange((New-Object System.Windows.Rect((New-Object System.Windows.Point(0, 0)), $sz)))

    $w = [Math]::Max(4, [Math]::Ceiling($sz.Width))
    $h = [Math]::Max(4, [Math]::Ceiling($sz.Height * $scaleY))
    $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap(
        [int]$w, [int]$h, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
    $rtb.Render($tb)

    $encoder = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $encoder.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
    $fs = [System.IO.File]::Create((Join-Path $skinDir $file))
    $encoder.Save($fs)
    $fs.Dispose()
}

# 按字形实际范围裁剪(去掉行内空白), 用于横杠这类细长图形
function Save-GlyphCrop([string]$file, [string]$text, [double]$fontSize) {
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = $text
    $tb.FontFamily = 'Segoe UI'
    $tb.FontWeight = 'Bold'
    $tb.FontSize = $fontSize
    $tb.Foreground = $brush

    $maxSize = New-Object System.Windows.Size([double]::MaxValue, [double]::MaxValue)
    $tb.Measure($maxSize)
    $sz = $tb.DesiredSize
    $tb.Arrange((New-Object System.Windows.Rect((New-Object System.Windows.Point(0, 0)), $sz)))

    $w = [int][Math]::Max(4, [Math]::Ceiling($sz.Width))
    $h = [int][Math]::Max(4, [Math]::Ceiling($sz.Height))
    $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap(
        $w, $h, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
    $rtb.Render($tb)

    # 扫描 alpha 求非透明包围盒
    $stride = $w * 4
    $pixels = New-Object byte[] ($stride * $h)
    $rtb.CopyPixels($pixels, $stride, 0)
    $minX = $w; $maxX = -1; $minY = $h; $maxY = -1
    for ($y = 0; $y -lt $h; $y++) {
        $row = $y * $stride
        for ($x = 0; $x -lt $w; $x++) {
            if ($pixels[$row + $x * 4 + 3] -gt 8) {
                if ($x -lt $minX) { $minX = $x }
                if ($x -gt $maxX) { $maxX = $x }
                if ($y -lt $minY) { $minY = $y }
                if ($y -gt $maxY) { $maxY = $y }
            }
        }
    }
    if ($maxX -lt $minX -or $maxY -lt $minY) { return }

    $rect = New-Object System.Windows.Int32Rect($minX, $minY, ($maxX - $minX + 1), ($maxY - $minY + 1))
    $crop = New-Object System.Windows.Media.Imaging.CroppedBitmap($rtb, $rect)

    $encoder = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $encoder.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($crop))
    $fs = [System.IO.File]::Create((Join-Path $skinDir $file))
    $encoder.Save($fs)
    $fs.Dispose()
}

# 数字 + 时间冒号
foreach ($ch in @('0','1','2','3','4','5','6','7','8','9','s')) {
    $text = if ($ch -eq 's') { ':' } else { $ch }
    Save-Glyph "$ch.png" $text 240
}

# 12 小时制 AM / PM (与数字同样式)
Save-Glyph 'am.png' 'AM' 240
Save-Glyph 'pm.png' 'PM' 240

# 日期分隔符: 横杠 (与数字同画布等高, 横杠在画布中的垂直位置由字形自然位置决定)
Save-Glyph 'h.png' '-' 240

# 星期: w1-w7 = 星期一至星期日, w.png 为通用占位
$weeks = @('星期一','星期二','星期三','星期四','星期五','星期六','星期日')
for ($i = 0; $i -lt $weeks.Count; $i++) {
    Save-Glyph ("w" + ($i + 1) + ".png") $weeks[$i] 96
}
Save-Glyph 'w.png' '星期' 96

$info = "name=霓虹数字`r`nheight=64`r`nspacing=6`r`nbg=transparent"
[System.IO.File]::WriteAllText((Join-Path $skinDir 'info.txt'), $info, (New-Object System.Text.UTF8Encoding $true))

$readme = @"
图片皮肤使用方法:
1. 在本目录下新建子文件夹, 文件夹名即皮肤名
2. 放入数字图片: 0.png 1.png ... 9.png, 时间冒号 s.png
   am.png / pm.png  12 小时制上下午标识; 可在设置-时间-皮肤里调大小/距离/位置/左右
3. 日期(仅当时间为皮肤模式时生效):
   h.png  年月日之间的分隔符(横杠); 建议与数字图同画布等高, 横杠画在画布中的对应位置, 程序会等高显示并与数字底边对齐; 过小的裁剪式横杠会按内部系数压缩居中显示
   w.png  星期; 也可另备 w1.png~w7.png 对应周一至周日(优先使用)
   日期的数字直接复用 0-9.png, 显示格式为 2026-12-25 星期五
4. 可选放一个 info.txt 自定义参数(UTF-8 或 ANSI 编码均可):
   height=64        显示高度(像素, 默认 60)
   spacing=6        字符间距(像素, 默认 4)
   bg=transparent   底色, 可写颜色如 bg=#1E1E2E, 或写 transparent 表示全透明
5. 保存后打开时钟右键菜单-设置, 皮肤下拉框里就能选到
"@
[System.IO.File]::WriteAllText((Join-Path $PSScriptRoot 'skin\皮肤说明.txt'), $readme, (New-Object System.Text.UTF8Encoding $true))

Write-Output "SKIN_GEN_OK"
Get-ChildItem $skinDir | ForEach-Object { "{0}  {1}B" -f $_.Name, $_.Length }
