# 从 clock_icon.png 生成多尺寸 clock_icon.ico (16~256px, PNG 帧打包)
# 用途: 托盘图标 + 窗口标题栏图标 + 以后编译 EXE 时 /win32icon:clock_icon.ico
Add-Type -AssemblyName PresentationFramework

$pngPath = Join-Path $PSScriptRoot 'clock_icon.png'
$icoPath = Join-Path $PSScriptRoot 'clock_icon.ico'
if (-not (Test-Path $pngPath)) { Write-Output "PNG_NOT_FOUND"; exit 1 }

$src = [System.Windows.Media.Imaging.BitmapFrame]::Create((New-Object System.Uri($pngPath)))
$sizes = @(16, 24, 32, 48, 64, 128, 256)

$frames = @()
foreach ($s in $sizes) {
    $tb = New-Object System.Windows.Media.Imaging.TransformedBitmap
    $tb.BeginInit()
    $tb.Source = $src
    $tb.Transform = New-Object System.Windows.Media.ScaleTransform(($s / $src.PixelWidth), ($s / $src.PixelHeight))
    $tb.EndInit()

    $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($tb))
    $ms = New-Object System.IO.MemoryStream
    $enc.Save($ms)
    $frames += ,@($s, $ms.ToArray())
}

# 手工打包 ICO 容器: ICONDIR(6B) + N x ICONDIRENTRY(16B) + PNG 数据
$count = $frames.Count
$out = New-Object System.IO.MemoryStream
$header = New-Object byte[] 6
$header[2] = 1          # 类型: 图标
$header[4] = $count     # 帧数
$out.Write($header, 0, 6)

$offset = 6 + 16 * $count
foreach ($f in $frames) {
    $s = $f[0]; $b = $f[1]
    $e = New-Object byte[] 16
    $wb = if ($s -ge 256) { 0 } else { $s }   # 256 在 ICO 里记为 0
    $e[0] = $wb; $e[1] = $wb
    $e[4] = 1; $e[6] = 32                     # planes=1, bitcount=32
    $sz = $b.Length
    $e[8]  = $sz -band 0xFF; $e[9]  = ($sz -shr 8)  -band 0xFF
    $e[10] = ($sz -shr 16) -band 0xFF; $e[11] = ($sz -shr 24) -band 0xFF
    $e[12] = $offset -band 0xFF; $e[13] = ($offset -shr 8)  -band 0xFF
    $e[14] = ($offset -shr 16) -band 0xFF; $e[15] = ($offset -shr 24) -band 0xFF
    $out.Write($e, 0, 16)
    $offset += $sz
}
foreach ($f in $frames) { $b = $f[1]; $out.Write($b, 0, $b.Length) }

[System.IO.File]::WriteAllBytes($icoPath, $out.ToArray())
Write-Output ("ICO_OK " + (Get-Item $icoPath).Length + "B frames=" + $count)
