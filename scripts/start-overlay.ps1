[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$OverlayScript,

    [Parameter(Mandatory = $true)]
    [string]$StateDir
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $OverlayScript -PathType Leaf)) {
    throw "Overlay script not found: $OverlayScript"
}

[void][System.IO.Directory]::CreateDirectory($StateDir)

# Start-Process returns immediately, so the Claude Code hooks runtime never owns
# or accidentally stops the desktop UI when a turn or plugin reload finishes.
$arguments = @(
    '-NoLogo'
    '-NoProfile'
    '-STA'
    '-ExecutionPolicy', 'Bypass'
    '-WindowStyle', 'Hidden'
    '-File', ('"{0}"' -f $OverlayScript)
    '-StateDir', ('"{0}"' -f $StateDir)
)

$startOptions = @{
    FilePath = "$PSHOME\powershell.exe"
    ArgumentList = $arguments
    WorkingDirectory = $StateDir
    WindowStyle = 'Hidden'
}

Start-Process @startOptions
