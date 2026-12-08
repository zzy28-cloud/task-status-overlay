[CmdletBinding()]
param(
    [string]$StateDir,
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

function Get-StatusPresentation {
    param([Parameter(Mandatory = $true)][string]$State)

    switch ($State) {
        'running' { return @{ Label = '运行中'; Color = '#D97757' } }
        'needs-input' { return @{ Label = '需人工确认/输入'; Color = '#DC5A5A' } }
        'completed' { return @{ Label = '已完成'; Color = '#3E9B6D' } }
        default { return @{ Label = '空闲'; Color = '#7A7E87' } }
    }
}

function Get-WaitingLabel {
    param([string]$WaitingFor)

    switch ($WaitingFor) {
        'permission prompt' { return '权限确认' }
        'input needed' { return '人工输入' }
        'dialog open' { return '对话框操作' }
        'goal proposal' { return '目标确认' }
        'sandbox request' { return '沙箱请求确认' }
        'worker request' { return '子任务请求确认' }
        default {
            if ([string]::IsNullOrWhiteSpace($WaitingFor)) { return '人工操作' }
            return $WaitingFor
        }
    }
}

function Get-AggregateStatus {
    param([AllowEmptyCollection()][object[]]$Sessions)

    $views = @($Sessions | ForEach-Object {
        $displayState = 'idle'
        if ($_.State -eq 'waiting') {
            $displayState = 'needs-input'
        } elseif ($_.State -eq 'running') {
            $displayState = 'running'
        } elseif (-not [string]::IsNullOrWhiteSpace([string]$_.CompletionId) -and
                  $_.CompletionId -ne $_.AcknowledgedCompletionId) {
            $displayState = 'completed'
        }

        [pscustomobject]@{
            InstanceId = $_.InstanceId
            Project = $_.Project
            State = $_.State
            WaitingFor = $_.WaitingFor
            CompletionId = $_.CompletionId
            AcknowledgedCompletionId = $_.AcknowledgedCompletionId
            AckPath = $_.AckPath
            UpdatedAt = $_.UpdatedAt
            DisplayState = $displayState
        }
    })

    $selected = $null
    $state = 'idle'
    foreach ($candidateState in @('needs-input', 'running', 'completed', 'idle')) {
        $matches = @($views | Where-Object { $_.DisplayState -eq $candidateState })
        if ($matches.Count -gt 0) {
            $selected = $matches | Sort-Object -Property UpdatedAt -Descending | Select-Object -First 1
            $state = $candidateState
            break
        }
    }

    return [pscustomobject]@{
        State = $state
        Project = if ($null -ne $selected) { $selected.Project } else { '' }
        WaitingFor = if ($null -ne $selected) { $selected.WaitingFor } else { '' }
        SessionCount = $views.Count
        Completed = @($views | Where-Object { $_.DisplayState -eq 'completed' })
    }
}

function Write-OverlayError {
    param([string]$Message)

    try {
        if (-not [string]::IsNullOrWhiteSpace($script:StateDir)) {
            [void][System.IO.Directory]::CreateDirectory($script:StateDir)
            $line = '{0} {1}{2}' -f [DateTime]::Now.ToString('s'), $Message, [Environment]::NewLine
            [System.IO.File]::AppendAllText(
                (Join-Path $script:StateDir 'overlay-error.log'),
                $line,
                [System.Text.Encoding]::UTF8
            )
        }
    } catch {
        # Logging must never take down the overlay itself.
    }
}

function Save-WindowPosition {
    try {
        $position = @{
            left = $script:OverlayWindow.Left
            top = $script:OverlayWindow.Top
        } | ConvertTo-Json -Compress
        [System.IO.File]::WriteAllText(
            (Join-Path $script:StateDir 'window.json'),
            $position,
            [System.Text.Encoding]::UTF8
        )
    } catch {
        Write-OverlayError "Could not save window position: $($_.Exception.Message)"
    }
}

function Focus-VSCode {
    param([string]$Project)

    try {
        $candidates = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
            @('Code', 'Code - Insiders', 'VSCodium') -contains $_.ProcessName -and
            $_.MainWindowHandle -ne [IntPtr]::Zero
        })
        $target = $null

        if (-not [string]::IsNullOrWhiteSpace($Project)) {
            $target = $candidates | Where-Object {
                $_.MainWindowTitle.IndexOf($Project, [StringComparison]::OrdinalIgnoreCase) -ge 0
            } | Select-Object -First 1
        }
        if ($null -eq $target) { $target = $candidates | Select-Object -First 1 }

        if ($null -ne $target) {
            $handle = $target.MainWindowHandle
            # SW_RESTORE changes a maximized/fullscreen window back to its normal
            # size, so use it only when the window actually is minimized.
            if ([ClaudeOverlayNativeMethods]::IsIconic($handle)) {
                [void][ClaudeOverlayNativeMethods]::ShowWindowAsync($handle, 9)
            } elseif (-not [ClaudeOverlayNativeMethods]::IsWindowVisible($handle)) {
                [void][ClaudeOverlayNativeMethods]::ShowWindowAsync($handle, 5)
            }
            [void][ClaudeOverlayNativeMethods]::SetForegroundWindow($handle)
        }
    } catch {
        Write-OverlayError "Could not focus VS Code: $($_.Exception.Message)"
    }
}

function Read-OverlaySessions {
    $sessions = @()
    $files = @(Get-ChildItem -LiteralPath $script:StateDir -Filter '*.json' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne 'window.json' })

    foreach ($file in $files) {
        try {
            $json = [System.IO.File]::ReadAllText($file.FullName, [System.Text.Encoding]::UTF8)
            $data = $json | ConvertFrom-Json
            $rawState = [string]$data.state
            if ($data.version -ne 1 -or @('running', 'waiting', 'idle') -notcontains $rawState) { continue }

            $updatedAt = [DateTimeOffset]::Parse([string]$data.updatedAt)
            $ackPath = [System.IO.Path]::ChangeExtension($file.FullName, '.ack')
            if ($updatedAt -lt [DateTimeOffset]::UtcNow.AddSeconds(-45)) {
                Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath $ackPath -Force -ErrorAction SilentlyContinue
                continue
            }

            $acknowledged = ''
            if ([System.IO.File]::Exists($ackPath)) {
                $acknowledged = [System.IO.File]::ReadAllText($ackPath).Trim()
            }

            $sessions += [pscustomobject]@{
                InstanceId = [string]$data.instanceId
                Project = [string]$data.project
                State = $rawState
                WaitingFor = [string]$data.waitingFor
                CompletionId = [string]$data.completionId
                AcknowledgedCompletionId = $acknowledged
                AckPath = $ackPath
                UpdatedAt = $updatedAt
            }
        } catch {
            # A file being replaced or removed is retried on the next timer tick.
        }
    }

    return $sessions
}

function Stop-OverlayAnimations {
    $script:LogoRotate.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $null)
    $script:LogoRotate.Angle = 0
    $script:StatusEllipse.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
    $script:StatusEllipse.Opacity = 1
    $script:OverlayScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $null)
    $script:OverlayScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $null)
    $script:OverlayScale.ScaleX = 1
    $script:OverlayScale.ScaleY = 1
}

function Update-OverlayPresentation {
    param([Parameter(Mandatory = $true)]$Aggregate)

    $presentation = Get-StatusPresentation -State $Aggregate.State
    $key = '{0}|{1}|{2}|{3}' -f $Aggregate.State, $Aggregate.Project, $Aggregate.WaitingFor, $Aggregate.SessionCount
    if ($key -eq $script:PresentationKey) { return }
    $script:PresentationKey = $key
    $script:CurrentDisplayState = $Aggregate.State

    Stop-OverlayAnimations
    $color = [System.Windows.Media.ColorConverter]::ConvertFromString($presentation.Color)
    $brush = New-Object System.Windows.Media.SolidColorBrush($color)
    $brush.Freeze()
    $script:StatusEllipse.Fill = $brush

    if ($Aggregate.State -eq 'running') {
        $animation = New-Object System.Windows.Media.Animation.DoubleAnimation
        $animation.From = 0.0
        $animation.To = 360.0
        $animation.Duration = [System.Windows.Duration]::new([TimeSpan]::FromSeconds(3))
        $animation.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
        $script:LogoRotate.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $animation)
    } elseif ($Aggregate.State -eq 'needs-input') {
        $animation = New-Object System.Windows.Media.Animation.DoubleAnimation
        $animation.From = 0.4
        $animation.To = 1.0
        $animation.AutoReverse = $true
        $animation.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(550))
        $animation.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
        $script:StatusEllipse.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $animation)
    } elseif ($Aggregate.State -eq 'completed') {
        $animation = New-Object System.Windows.Media.Animation.DoubleAnimation
        $animation.From = 1.0
        $animation.To = 1.14
        $animation.AutoReverse = $true
        $animation.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(160))
        $script:OverlayScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $animation)
        $script:OverlayScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $animation)
    }

    $lines = @("Claude Code · $($presentation.Label)")
    if (-not [string]::IsNullOrWhiteSpace($Aggregate.Project)) { $lines += "项目：$($Aggregate.Project)" }
    if ($Aggregate.State -eq 'needs-input') {
        $lines += "等待：$(Get-WaitingLabel -WaitingFor $Aggregate.WaitingFor)"
    }
    if ($Aggregate.SessionCount -gt 1) { $lines += "活动会话：$($Aggregate.SessionCount)" }
    $lines += ''
    if ($Aggregate.State -eq 'completed') {
        $lines += '点击返回 VS Code，并将完成状态标记为已读'
    } else {
        $lines += '点击返回 VS Code；拖动可移动位置'
    }
    $script:OverlayToolTip.Text = $lines -join [Environment]::NewLine
}

function Update-OverlayFromDisk {
    try {
        $sessions = @(Read-OverlaySessions)
        $aggregate = Get-AggregateStatus -Sessions $sessions
        $script:CurrentAggregate = $aggregate
        Update-OverlayPresentation -Aggregate $aggregate
    } catch {
        Write-OverlayError "Could not refresh state: $($_.Exception.Message)"
    }
}

function Invoke-OverlayClick {
    $aggregate = $script:CurrentAggregate
    $project = [string]$aggregate.Project

    if ($aggregate.State -eq 'completed') {
        foreach ($completed in $aggregate.Completed) {
            try {
                [System.IO.File]::WriteAllText(
                    $completed.AckPath,
                    [string]$completed.CompletionId,
                    [System.Text.Encoding]::ASCII
                )
            } catch {
                Write-OverlayError "Could not acknowledge completion: $($_.Exception.Message)"
            }
        }
        Update-OverlayFromDisk
    }

    Focus-VSCode -Project $project
}

function New-OverlayWindow {
    $window = New-Object System.Windows.Window
    $window.Width = 64
    $window.Height = 64
    $window.WindowStyle = [System.Windows.WindowStyle]::None
    $window.AllowsTransparency = $true
    $window.Background = [System.Windows.Media.Brushes]::Transparent
    $window.ResizeMode = [System.Windows.ResizeMode]::NoResize
    $window.Topmost = $true
    $window.ShowInTaskbar = $false
    $window.ShowActivated = $false
    $window.Title = 'Claude Code Status'

    $root = New-Object System.Windows.Controls.Grid
    $root.Width = 64
    $root.Height = 64
    $root.Background = [System.Windows.Media.Brushes]::Transparent
    $script:OverlayScale = New-Object System.Windows.Media.ScaleTransform(1.0, 1.0)
    $root.RenderTransformOrigin = [System.Windows.Point]::new(0.5, 0.5)
    $root.RenderTransform = $script:OverlayScale
    $window.Content = $root

    $ellipse = New-Object System.Windows.Shapes.Ellipse
    $ellipse.Width = 56
    $ellipse.Height = 56
    $ellipse.Fill = New-Object System.Windows.Media.SolidColorBrush(
        [System.Windows.Media.ColorConverter]::ConvertFromString('#7A7E87')
    )
    $shadow = New-Object System.Windows.Media.Effects.DropShadowEffect
    $shadow.BlurRadius = 12
    $shadow.ShadowDepth = 2
    $shadow.Opacity = 0.28
    $shadow.Color = [System.Windows.Media.Colors]::Black
    $ellipse.Effect = $shadow
    [void]$root.Children.Add($ellipse)
    $script:StatusEllipse = $ellipse

    $logo = New-Object System.Windows.Shapes.Path
    $logo.Data = [System.Windows.Media.Geometry]::Parse($script:ClaudeLogoPathData)
    $logo.Fill = [System.Windows.Media.Brushes]::White
    $logo.Stretch = [System.Windows.Media.Stretch]::Uniform

    $viewbox = New-Object System.Windows.Controls.Viewbox
    $viewbox.Width = 35
    $viewbox.Height = 35
    $viewbox.Child = $logo
    $script:LogoRotate = New-Object System.Windows.Media.RotateTransform(0.0)
    $viewbox.RenderTransformOrigin = [System.Windows.Point]::new(0.5, 0.5)
    $viewbox.RenderTransform = $script:LogoRotate
    [void]$root.Children.Add($viewbox)

    $script:OverlayToolTip = New-Object System.Windows.Controls.TextBlock
    $script:OverlayToolTip.Text = 'Claude Code · 空闲'
    $window.ToolTip = $script:OverlayToolTip
    [System.Windows.Controls.ToolTipService]::SetShowDuration($window, 60000)

    $menu = New-Object System.Windows.Controls.ContextMenu
    $openItem = New-Object System.Windows.Controls.MenuItem
    $openItem.Header = '返回 VS Code'
    $openItem.Add_Click({ Invoke-OverlayClick })
    [void]$menu.Items.Add($openItem)

    $resetItem = New-Object System.Windows.Controls.MenuItem
    $resetItem.Header = '重置浮窗位置'
    $resetItem.Add_Click({
        $area = [System.Windows.SystemParameters]::WorkArea
        $script:OverlayWindow.Left = $area.Right - $script:OverlayWindow.Width - 24
        $script:OverlayWindow.Top = $area.Bottom - $script:OverlayWindow.Height - 24
        Save-WindowPosition
    })
    [void]$menu.Items.Add($resetItem)

    $exitItem = New-Object System.Windows.Controls.MenuItem
    $exitItem.Header = '退出浮窗（输入 /status-overlay 可重新打开）'
    $exitItem.Add_Click({ $script:OverlayWindow.Close() })
    [void]$menu.Items.Add($exitItem)
    $window.ContextMenu = $menu

    $window.Add_MouseLeftButtonDown({
        param($sender, $eventArgs)
        $before = [System.Windows.Forms.Cursor]::Position
        try { $sender.DragMove() } catch { }
        $after = [System.Windows.Forms.Cursor]::Position
        $distance = [Math]::Abs($after.X - $before.X) + [Math]::Abs($after.Y - $before.Y)
        Save-WindowPosition
        if ($distance -le 5) { Invoke-OverlayClick }
        $eventArgs.Handled = $true
    })

    $area = [System.Windows.SystemParameters]::WorkArea
    $window.Left = $area.Right - $window.Width - 24
    $window.Top = $area.Bottom - $window.Height - 24
    $positionPath = Join-Path $script:StateDir 'window.json'
    if (Test-Path -LiteralPath $positionPath -PathType Leaf) {
        try {
            $position = [System.IO.File]::ReadAllText($positionPath) | ConvertFrom-Json
            $left = [double]$position.left
            $top = [double]$position.top
            if ($left -ge $area.Left - 16 -and $left -le $area.Right - 16 -and
                $top -ge $area.Top - 16 -and $top -le $area.Bottom - 16) {
                $window.Left = $left
                $window.Top = $top
            }
        } catch {
            Write-OverlayError "Could not restore window position: $($_.Exception.Message)"
        }
    }

    $script:OverlayWindow = $window
    $script:CurrentAggregate = Get-AggregateStatus -Sessions @()
    $script:CurrentDisplayState = 'idle'
    $script:PresentationKey = ''
    return $window
}

# Claude's installed VS Code extension uses this same logo geometry.
$script:ClaudeLogoPathData = 'M4.709 15.955l4.72-2.647.08-.23-.08-.128H9.2l-.79-.048-2.698-.073-2.339-.097-2.266-.122-.571-.121L0 11.784l.055-.352.48-.321.686.06 1.52.103 2.278.158 1.652.097 2.449.255h.389l.055-.157-.134-.098-.103-.097-2.358-1.596-2.552-1.688-1.336-.972-.724-.491-.364-.462-.158-1.008.656-.722.881.06.225.061.893.686 1.908 1.476 2.491 1.833.365.304.145-.103.019-.073-.164-.274-1.355-2.446-1.446-2.49-.644-1.032-.17-.619a2.97 2.97 0 01-.104-.729L6.283.134 6.696 0l.996.134.42.364.62 1.414 1.002 2.229 1.555 3.03.456.898.243.832.091.255h.158V9.01l.128-1.706.237-2.095.23-2.695.08-.76.376-.91.747-.492.584.28.48.685-.067.444-.286 1.851-.559 2.903-.364 1.942h.212l.243-.242.985-1.306 1.652-2.064.73-.82.85-.904.547-.431h1.033l.76 1.129-.34 1.166-1.064 1.347-.881 1.142-1.264 1.7-.79 1.36.073.11.188-.02 2.856-.606 1.543-.28 1.841-.315.833.388.091.395-.328.807-1.969.486-2.309.462-3.439.813-.042.03.049.061 1.549.146.662.036h1.622l3.02.225.79.522.474.638-.079.485-1.215.62-1.64-.389-3.829-.91-1.312-.329h-.182v.11l1.093 1.068 2.006 1.81 2.509 2.33.127.578-.322.455-.34-.049-2.205-1.657-.851-.747-1.926-1.62h-.128v.17l.444.649 2.345 3.521.122 1.08-.17.353-.608.213-.668-.122-1.374-1.925-1.415-2.167-1.143-1.943-.14.08-.674 7.254-.316.37-.729.28-.607-.461-.322-.747.322-1.476.389-1.924.315-1.53.286-1.9.17-.632-.012-.042-.14.018-1.434 1.967-2.18 2.945-1.726 1.845-.414.164-.717-.37.067-.662.401-.589 2.388-3.036 1.44-1.882.93-1.086-.006-.158h-.055L4.132 18.56l-1.13.146-.487-.456.061-.746.231-.243 1.908-1.312-.006.006z'

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class ClaudeOverlayNativeMethods {
    [DllImport("user32.dll")]
    public static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hWnd);
}
'@

if ($SelfTest) {
    function New-TestSession {
        param(
            [string]$State = 'idle',
            [string]$CompletionId = '',
            [string]$AcknowledgedCompletionId = '',
            [string]$Project = 'demo'
        )
        return [pscustomobject]@{
            InstanceId = 'test'
            Project = $Project
            State = $State
            WaitingFor = 'permission prompt'
            CompletionId = $CompletionId
            AcknowledgedCompletionId = $AcknowledgedCompletionId
            AckPath = 'test.ack'
            UpdatedAt = [DateTimeOffset]::UtcNow
        }
    }

    function Assert-OverlayState {
        param([string]$Expected, [object[]]$Sessions, [string]$Name)
        $actual = (Get-AggregateStatus -Sessions $Sessions).State
        if ($actual -ne $Expected) { throw "$Name expected $Expected but got $actual" }
    }

    Assert-OverlayState -Expected 'idle' -Sessions @() -Name 'empty'
    Assert-OverlayState -Expected 'running' -Sessions @(New-TestSession -State 'running') -Name 'running'
    Assert-OverlayState -Expected 'needs-input' -Sessions @(
        New-TestSession -State 'running'
        New-TestSession -State 'waiting'
    ) -Name 'waiting priority'
    Assert-OverlayState -Expected 'completed' -Sessions @(
        New-TestSession -CompletionId 'turn-1'
    ) -Name 'unread completion'
    Assert-OverlayState -Expected 'idle' -Sessions @(
        New-TestSession -CompletionId 'turn-1' -AcknowledgedCompletionId 'turn-1'
    ) -Name 'acknowledged completion'
    Assert-OverlayState -Expected 'running' -Sessions @(
        New-TestSession -CompletionId 'turn-1'
        New-TestSession -State 'running'
    ) -Name 'running priority'

    # Parse the logo and construct every WPF control without opening a window.
    $script:StateDir = Join-Path $env:TEMP ('claude-overlay-selftest-' + [Guid]::NewGuid().ToString('N'))
    $testWindow = New-OverlayWindow
    if ($testWindow.Width -ne 64) { throw 'WPF window smoke test failed.' }

    Update-OverlayPresentation -Aggregate (Get-AggregateStatus -Sessions @(
        New-TestSession -State 'running'
    ))
    Update-OverlayPresentation -Aggregate (Get-AggregateStatus -Sessions @(
        New-TestSession -State 'waiting'
    ))
    Update-OverlayPresentation -Aggregate (Get-AggregateStatus -Sessions @(
        New-TestSession -CompletionId 'turn-1'
    ))
    Update-OverlayPresentation -Aggregate (Get-AggregateStatus -Sessions @(
        New-TestSession -CompletionId 'turn-1' -AcknowledgedCompletionId 'turn-1'
    ))
    $testWindow = $null
    Write-Output 'Claude status overlay: 6 state tests, 4 visual states, and WPF construction passed.'
    exit 0
}

if ([string]::IsNullOrWhiteSpace($StateDir)) { throw 'StateDir is required unless -SelfTest is used.' }
$script:StateDir = $StateDir
[void][System.IO.Directory]::CreateDirectory($script:StateDir)

# One overlay per Windows user, regardless of plugin source or install version.
$userSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$createdNew = $false
$script:OverlayMutex = New-Object System.Threading.Mutex($true, "Local\ClaudeStatusOverlay-$userSid", [ref]$createdNew)
if (-not $createdNew) { exit 0 }

$script:Timer = $null
try {
    $window = New-OverlayWindow
    $script:Timer = New-Object System.Windows.Threading.DispatcherTimer
    $script:Timer.Interval = [TimeSpan]::FromMilliseconds(400)
    $script:Timer.Add_Tick({ Update-OverlayFromDisk })
    $script:Timer.Start()
    Update-OverlayFromDisk

    $application = New-Object System.Windows.Application
    $application.ShutdownMode = [System.Windows.ShutdownMode]::OnMainWindowClose
    [void]$application.Run($window)
} catch {
    Write-OverlayError "Overlay stopped: $($_.Exception.ToString())"
    throw
} finally {
    if ($null -ne $script:Timer) { $script:Timer.Stop() }
    try { $script:OverlayMutex.ReleaseMutex() } catch { }
    $script:OverlayMutex.Dispose()
}
