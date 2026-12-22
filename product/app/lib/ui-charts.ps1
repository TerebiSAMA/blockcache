#requires -Version 5.1
# ui-charts.ps1 — WPF Canvas 自绘图表（Task 3）
# 纯绘制模块：不读文件、不调用驱动/服务/WMI、不阻塞 UI 线程。
# 颜色优先取 Application.Resources 的 BrushAccent / BrushSuccess / BrushChartGrid / BrushMuted，缺失时回退内置 ARGB。

function Get-BcChartNiceMax {
    param([double]$Value)
    if ([double]::IsNaN($Value) -or [double]::IsInfinity($Value) -or $Value -le 0.0) { return [double]1.0 }
    if ($Value -le 1.0) { return [double]1.0 }
    $exponent = [Math]::Floor([Math]::Log10($Value))
    $base = [Math]::Pow(10.0, $exponent)
    $fraction = $Value / $base
    $nice = 10.0
    if ($fraction -le 1.0 + 1e-9) { $nice = 1.0 }
    elseif ($fraction -le 2.0 + 1e-9) { $nice = 2.0 }
    elseif ($fraction -le 2.5 + 1e-9) { $nice = 2.5 }
    elseif ($fraction -le 5.0 + 1e-9) { $nice = 5.0 }
    return [double]($nice * $base)
}

function Format-BcChartTickValue {
    param([double]$Value)
    if ([double]::IsNaN($Value) -or [double]::IsInfinity($Value)) { return '' }
    $rounded = [Math]::Round($Value, 4)
    if ([Math]::Abs($rounded) -lt 1e-9) { return '0' }
    if ([Math]::Abs($rounded - [Math]::Round($rounded)) -lt 1e-9) {
        return ([long][Math]::Round($rounded)).ToString([Globalization.CultureInfo]::InvariantCulture)
    }
    return $rounded.ToString('0.####', [Globalization.CultureInfo]::InvariantCulture)
}

function Get-BcChartBrush {
    param([string]$Key, [string]$Fallback)
    try {
        $app = [System.Windows.Application]::Current
        if ($null -ne $app -and $null -ne $app.Resources -and $app.Resources.Contains($Key)) {
            $res = $app.Resources[$Key]
            if ($res -is [System.Windows.Media.Brush]) { return $res }
        }
    } catch { }
    try {
        $color = [System.Windows.Media.ColorConverter]::ConvertFromString($Fallback)
        return (New-Object System.Windows.Media.SolidColorBrush($color))
    } catch {
        return (New-Object System.Windows.Media.SolidColorBrush([System.Windows.Media.Color]::FromArgb(255, 37, 99, 235)))
    }
}

function Get-BcChartCanvasSize {
    param($Canvas)
    if ($null -eq $Canvas) { return $null }
    if (-not ($Canvas -is [System.Windows.Controls.Canvas])) { return $null }
    # 已布局的画布优先使用实际渲染尺寸（ActualWidth/ActualHeight），
    # 仅在实际尺寸不可用（未布局为 0 或非法值）时回退到显式 Width/Height。
    $w = [double]$Canvas.ActualWidth
    $h = [double]$Canvas.ActualHeight
    if ([double]::IsNaN($w) -or [double]::IsInfinity($w) -or $w -le 0.0) { $w = [double]$Canvas.Width }
    if ([double]::IsNaN($h) -or [double]::IsInfinity($h) -or $h -le 0.0) { $h = [double]$Canvas.Height }
    if ([double]::IsNaN($w) -or [double]::IsInfinity($w) -or $w -lt 40.0) { return $null }
    if ([double]::IsNaN($h) -or [double]::IsInfinity($h) -or $h -lt 40.0) { return $null }
    return [pscustomobject]@{ Width = [double]$w; Height = [double]$h }
}

function Get-BcChartLayout {
    param([double]$Width, [double]$Height)
    $left = 36.0
    $right = 10.0
    $top = 14.0
    $bottom = 24.0
    if ($Width -lt 120.0) {
        $left = [Math]::Max(12.0, $Width * 0.3)
        $right = [Math]::Max(4.0, $Width * 0.08)
    }
    if ($Height -lt 80.0) {
        $top = 8.0
        $bottom = 10.0
    }
    $pw = $Width - $left - $right
    $ph = $Height - $top - $bottom
    if ($pw -lt 4.0) { $pw = [Math]::Max(1.0, $Width - 4.0); $left = 2.0; $right = 2.0 }
    if ($ph -lt 4.0) { $ph = [Math]::Max(1.0, $Height - 4.0); $top = 2.0; $bottom = 2.0 }
    return [pscustomobject]@{
        Left = $left; Top = $top; Right = ($left + $pw); Bottom = ($top + $ph)
        Width = $pw; Height = $ph
    }
}

function Get-BcChartSeriesModel {
    param($Points, [int]$WindowSeconds)
    $window = [int]$WindowSeconds
    if ($window -lt 1) { $window = 1 }
    $all = New-Object 'System.Collections.Generic.List[object]'
    if ($null -ne $Points) {
        foreach ($p in @($Points)) { $all.Add($p) }
    }
    $keep = $window + 1
    $start = 0
    if ($all.Count -gt $keep) { $start = $all.Count - $keep }
    $values = New-Object 'System.Collections.Generic.List[double]'
    $valid = New-Object 'System.Collections.Generic.List[bool]'
    for ($i = $start; $i -lt $all.Count; $i++) {
        $p = $all[$i]
        $isValid = $false
        $v = 0.0
        if ($null -ne $p) {
            try {
                $d = [double]$p
                if (-not [double]::IsNaN($d) -and -not [double]::IsInfinity($d) -and $d -ge 0.0) {
                    $isValid = $true
                    $v = $d
                }
            } catch { $isValid = $false; $v = 0.0 }
        }
        $values.Add($v)
        $valid.Add($isValid)
    }
    return [pscustomobject]@{ Window = $window; Values = $values; Valid = $valid; Count = $values.Count }
}

function Test-BcChartModelHasValue {
    param($Model)
    if ($null -eq $Model) { return $false }
    for ($i = 0; $i -lt $Model.Count; $i++) {
        if ([bool]$Model.Valid[$i]) { return $true }
    }
    return $false
}

function Add-BcChartText {
    param($Canvas, [string]$Text, [double]$Left, [double]$Top, [double]$FontSize, $Brush)
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = $Text
    $tb.FontSize = $FontSize
    if ($null -ne $Brush) { $tb.Foreground = $Brush }
    [System.Windows.Controls.Canvas]::SetLeft($tb, $Left)
    [System.Windows.Controls.Canvas]::SetTop($tb, $Top)
    [void]$Canvas.Children.Add($tb)
}

function Add-BcChartPlaceholder {
    param($Canvas, $Size, [string]$Text)
    $brush = Get-BcChartBrush -Key 'BrushMuted' -Fallback '#FF64748B'
    $left = [Math]::Max(6.0, ($Size.Width - 96.0) / 2.0)
    $top = [Math]::Max(6.0, ($Size.Height - 18.0) / 2.0)
    Add-BcChartText -Canvas $Canvas -Text $Text -Left $left -Top $top -FontSize 12.0 -Brush $brush
}

function Add-BcChartGrid {
    param($Canvas, $Layout, [double]$YMax, [int]$Intervals, $GridBrush, $TextBrush)
    if ($null -eq $GridBrush) { $GridBrush = [System.Windows.Media.Brushes]::LightGray }
    if ($null -eq $TextBrush) { $TextBrush = [System.Windows.Media.Brushes]::DimGray }
    $safeIntervals = [Math]::Max(1, $Intervals)
    $safeMax = $YMax
    if ([double]::IsNaN($safeMax) -or [double]::IsInfinity($safeMax) -or $safeMax -le 0.0) { $safeMax = 1.0 }
    for ($i = 0; $i -le $safeIntervals; $i++) {
        $frac = [double]$i / [double]$safeIntervals
        $val = $safeMax * $frac
        $y = $Layout.Bottom - ($frac * $Layout.Height)
        $line = New-Object System.Windows.Shapes.Line
        $line.X1 = $Layout.Left
        $line.X2 = $Layout.Right
        $line.Y1 = $y
        $line.Y2 = $y
        $line.Stroke = $GridBrush
        $line.StrokeThickness = 1.0
        [void]$Canvas.Children.Add($line)
        $labelTop = [Math]::Max(0.0, $y - 7.0)
        Add-BcChartText -Canvas $Canvas -Text (Format-BcChartTickValue -Value $val) -Left 2.0 -Top $labelTop -FontSize 10.0 -Brush $TextBrush
    }
    # 纵向网格（不含左右边界，避免与折线端点重叠）。
    for ($j = 1; $j -le 3; $j++) {
        $x = $Layout.Left + ([double]$j / 4.0) * $Layout.Width
        $vline = New-Object System.Windows.Shapes.Line
        $vline.X1 = $x
        $vline.X2 = $x
        $vline.Y1 = $Layout.Top
        $vline.Y2 = $Layout.Bottom
        $vline.Stroke = $GridBrush
        $vline.StrokeThickness = 1.0
        [void]$Canvas.Children.Add($vline)
    }
}

function Add-BcChartSeries {
    param($Canvas, $Layout, $Model, [double]$YMax, $Brush)
    if ($null -eq $Model -or $null -eq $Brush) { return }
    $count = [int]$Model.Count
    if ($count -le 0) { return }
    $window = [int]$Model.Window
    if ($window -lt 1) { $window = 1 }
    $step = $Layout.Width / [double]$window
    $safeMax = $YMax
    if ([double]::IsNaN($safeMax) -or [double]::IsInfinity($safeMax) -or $safeMax -le 0.0) { $safeMax = 1.0 }

    $runs = New-Object 'System.Collections.Generic.List[object]'
    $run = New-Object 'System.Collections.Generic.List[System.Windows.Point]'
    for ($i = 0; $i -lt $count; $i++) {
        if ([bool]$Model.Valid[$i]) {
            $v = [double]$Model.Values[$i]
            if ($v -lt 0.0) { $v = 0.0 }
            if ($v -gt $safeMax) { $v = $safeMax }
            $age = $count - 1 - $i
            $x = $Layout.Right - ([double]$age * $step)
            $y = $Layout.Bottom - (($v / $safeMax) * $Layout.Height)
            $run.Add((New-Object System.Windows.Point($x, $y)))
        } else {
            if ($run.Count -gt 0) {
                $runs.Add($run)
                $run = New-Object 'System.Collections.Generic.List[System.Windows.Point]'
            }
        }
    }
    if ($run.Count -gt 0) { $runs.Add($run) }

    foreach ($segment in $runs) {
        if ($segment.Count -eq 1) {
            $pt = $segment[0]
            $marker = New-Object System.Windows.Shapes.Ellipse
            $marker.Width = 6.0
            $marker.Height = 6.0
            $marker.Fill = $Brush
            [System.Windows.Controls.Canvas]::SetLeft($marker, $pt.X - 3.0)
            [System.Windows.Controls.Canvas]::SetTop($marker, $pt.Y - 3.0)
            [void]$Canvas.Children.Add($marker)
        } elseif ($segment.Count -ge 2) {
            $pl = New-Object System.Windows.Shapes.Polyline
            $pc = New-Object System.Windows.Media.PointCollection
            foreach ($pt in $segment) { $pc.Add($pt) }
            $pl.Points = $pc
            $pl.Stroke = $Brush
            $pl.StrokeThickness = 2.0
            [void]$Canvas.Children.Add($pl)
        }
    }
}

function Update-BcHitChart {
    param(
        $Canvas,
        $Points,
        [int]$WindowSeconds = 60,
        [double]$YMax = 100.0
    )
    $size = Get-BcChartCanvasSize -Canvas $Canvas
    if ($null -eq $size) { return }
    $Canvas.SnapsToDevicePixels = $true
    $Canvas.Children.Clear()
    $layout = Get-BcChartLayout -Width $size.Width -Height $size.Height
    $model = Get-BcChartSeriesModel -Points $Points -WindowSeconds $WindowSeconds
    if (-not (Test-BcChartModelHasValue -Model $model)) {
        Add-BcChartPlaceholder -Canvas $Canvas -Size $size -Text '等待命中率采样…'
        return
    }
    $max = 100.0
    if (-not [double]::IsNaN($YMax) -and -not [double]::IsInfinity($YMax) -and $YMax -gt 0.0) { $max = [double]$YMax }
    $accent = Get-BcChartBrush -Key 'BrushAccent' -Fallback '#FF2563EB'
    $grid = Get-BcChartBrush -Key 'BrushChartGrid' -Fallback '#FFE2E8F0'
    $muted = Get-BcChartBrush -Key 'BrushMuted' -Fallback '#FF64748B'
    Add-BcChartGrid -Canvas $Canvas -Layout $layout -YMax $max -Intervals 4 -GridBrush $grid -TextBrush $muted
    Add-BcChartSeries -Canvas $Canvas -Layout $layout -Model $model -YMax $max -Brush $accent
    # 图例：命中率（%）
    Add-BcChartText -Canvas $Canvas -Text '命中率' -Left ([Math]::Max($layout.Left, $layout.Right - 48.0)) -Top ([Math]::Max(0.0, $layout.Top - 14.0)) -FontSize 10.0 -Brush $accent
}

function Update-BcThroughputChart {
    param(
        $Canvas,
        $ReadPoints,
        $WritePoints,
        [int]$WindowSeconds = 60,
        [double]$YMax = 0.0
    )
    $size = Get-BcChartCanvasSize -Canvas $Canvas
    if ($null -eq $size) { return }
    $Canvas.SnapsToDevicePixels = $true
    $Canvas.Children.Clear()
    $layout = Get-BcChartLayout -Width $size.Width -Height $size.Height
    $readModel = Get-BcChartSeriesModel -Points $ReadPoints -WindowSeconds $WindowSeconds
    $writeModel = Get-BcChartSeriesModel -Points $WritePoints -WindowSeconds $WindowSeconds
    $hasRead = Test-BcChartModelHasValue -Model $readModel
    $hasWrite = Test-BcChartModelHasValue -Model $writeModel
    if (-not $hasRead -and -not $hasWrite) {
        Add-BcChartPlaceholder -Canvas $Canvas -Size $size -Text '等待吞吐采样…'
        return
    }
    $dataMax = 0.0
    foreach ($m in @($readModel, $writeModel)) {
        for ($i = 0; $i -lt $m.Count; $i++) {
            if ([bool]$m.Valid[$i]) {
                $v = [double]$m.Values[$i]
                if ($v -gt $dataMax) { $dataMax = $v }
            }
        }
    }
    $max = 0.0
    if (-not [double]::IsNaN($YMax) -and -not [double]::IsInfinity($YMax) -and $YMax -gt 0.0) {
        $max = [double]$YMax
    } else {
        $max = Get-BcChartNiceMax -Value $dataMax
    }
    if ($max -le 0.0) { $max = 1.0 }

    $accent = Get-BcChartBrush -Key 'BrushAccent' -Fallback '#FF2563EB'
    $success = Get-BcChartBrush -Key 'BrushSuccess' -Fallback '#FF15803D'
    $grid = Get-BcChartBrush -Key 'BrushChartGrid' -Fallback '#FFE2E8F0'
    $muted = Get-BcChartBrush -Key 'BrushMuted' -Fallback '#FF64748B'
    Add-BcChartGrid -Canvas $Canvas -Layout $layout -YMax $max -Intervals 5 -GridBrush $grid -TextBrush $muted
    if ($hasRead) { Add-BcChartSeries -Canvas $Canvas -Layout $layout -Model $readModel -YMax $max -Brush $accent }
    if ($hasWrite) { Add-BcChartSeries -Canvas $Canvas -Layout $layout -Model $writeModel -YMax $max -Brush $success }
    # 图例（MiB/s）
    $legendTop = [Math]::Max(0.0, $layout.Top - 14.0)
    Add-BcChartText -Canvas $Canvas -Text '读取' -Left ([Math]::Max($layout.Left, $layout.Right - 68.0)) -Top $legendTop -FontSize 10.0 -Brush $accent
    Add-BcChartText -Canvas $Canvas -Text '写入' -Left ([Math]::Max($layout.Left, $layout.Right - 34.0)) -Top $legendTop -FontSize 10.0 -Brush $success
}
