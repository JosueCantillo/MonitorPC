# Generates a clean matte sage/charcoal geometric icon (MonitorPC.ico)
Add-Type -AssemblyName System.Drawing
$outIco = Join-Path $PSScriptRoot 'MonitorPC.ico'
$size = 64
$bmp = New-Object System.Drawing.Bitmap($size, $size)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
$g.Clear([System.Drawing.Color]::Transparent)

# Matte charcoal rounded square background
$path = New-Object System.Drawing.Drawing2D.GraphicsPath
$r = 14
$path.AddArc(2, 2, $r*2, $r*2, 180, 90)
$path.AddArc($size-2-$r*2, 2, $r*2, $r*2, 270, 90)
$path.AddArc($size-2-$r*2, $size-2-$r*2, $r*2, $r*2, 0, 90)
$path.AddArc(2, $size-2-$r*2, $r*2, $r*2, 90, 90)
$path.CloseFigure()

$bgBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 24, 26, 30))
$g.FillPath($bgBrush, $path)

$borderPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(255, 125, 166, 153), 2.5)
$g.DrawPath($borderPen, $path)

# Matte sage pulse / activity line
$pulsePen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(255, 125, 166, 153), 4.0)
$pulsePen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
$pulsePen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
$pulsePen.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
$pts = @(
  (New-Object System.Drawing.PointF(12, 34)),
  (New-Object System.Drawing.PointF(22, 34)),
  (New-Object System.Drawing.PointF(27, 20)),
  (New-Object System.Drawing.PointF(35, 45)),
  (New-Object System.Drawing.PointF(42, 28)),
  (New-Object System.Drawing.PointF(46, 34)),
  (New-Object System.Drawing.PointF(52, 34))
)
$g.DrawLines($pulsePen, $pts)

$g.Dispose()

# Save as standard PNG-in-ICO (valid on Windows Vista/10/11)
$msPng = New-Object System.IO.MemoryStream
$bmp.Save($msPng, [System.Drawing.Imaging.ImageFormat]::Png)
$pngBytes = $msPng.ToArray()
$msPng.Dispose(); $bmp.Dispose()

$fs = [System.IO.File]::Create($outIco)
$bw = New-Object System.IO.BinaryWriter($fs)
$bw.Write([uint16]0) # Reserved
$bw.Write([uint16]1) # Type: Icon
$bw.Write([uint16]1) # Count: 1
$bw.Write([byte]$size)
$bw.Write([byte]$size)
$bw.Write([byte]0)
$bw.Write([byte]0)
$bw.Write([uint16]1)
$bw.Write([uint16]32)
$bw.Write([uint32]$pngBytes.Length)
$bw.Write([uint32]22)
$bw.Write($pngBytes)
$bw.Close(); $fs.Close()
Write-Output "Icono generado: $outIco"
