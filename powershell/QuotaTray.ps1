<#
.SYNOPSIS
    AI Quota Tray - shows the remaining 5-hour / weekly quota of Claude Code,
    OpenAI Codex and Google Antigravity (agy) in the Windows system tray.

.DESCRIPTION
    Left-click the tray icon for details, right-click for options.
    The tray icon shows the lowest remaining percentage (or the provider set with -IconSource).

    Quota is fetched on demand: when the popup opens and the cached data is older than
    -MinAgeSeconds. Background polling is off unless -IntervalSeconds is set. If a service
    answers 429 (rate limited), it is not asked again until its Retry-After time (default 10 min).

    Data sources (all read-only, nothing is ever written to your credential files):
      Claude Code : %USERPROFILE%\.claude\.credentials.json  -> api.anthropic.com/api/oauth/usage
      Codex       : %USERPROFILE%\.codex\auth.json           -> chatgpt.com/backend-api/wham/usage
      Antigravity : `agy usage --json`

.PARAMETER IntervalSeconds
    Background refresh interval. 0 = off (default). Minimum 300 when enabled.
.PARAMETER MinAgeSeconds
    Opening the popup refetches only if the data is older than this (default 120).
.PARAMETER IconSource
    Which number the tray icon shows: lowest (default), claude, codex or agy.
.PARAMETER AlertAt
    Remaining-percent thresholds that trigger a Windows notification (default 20,5).
.PARAMETER Once
    Fetch once, print JSON to the console and exit (no GUI). Handy for scripts / status lines.
.PARAMETER Install
    Start automatically when you log in to Windows.
.PARAMETER Uninstall
    Remove the autostart entry.
#>
[CmdletBinding()]
param(
    [ValidateScript({ $_ -eq 0 -or ($_ -ge 300 -and $_ -le 86400) })][int]$IntervalSeconds = 0,
    [ValidateRange(30, 3600)][int]$MinAgeSeconds = 120,
    [ValidateSet('lowest', 'claude', 'codex', 'agy')][string]$IconSource = 'lowest',
    [int[]]$AlertAt = @(20, 5),
    [switch]$Once,
    [switch]$Install,
    [switch]$Uninstall,
    # Development aid: render the popup to a PNG once data has loaded, then exit.
    [string]$Snapshot
)

$AppName = 'AI Quota Tray'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Launcher = Join-Path $ScriptDir 'Start-QuotaTray.vbs'
$StartupLnk = Join-Path ([Environment]::GetFolderPath('Startup')) "$AppName.lnk"

# ---------------------------------------------------------------------------
# Data fetching. Kept in one script block so it can run in a background
# runspace (GUI stays responsive) or directly with -Once.
# ---------------------------------------------------------------------------
$FetchCore = {
    $ErrorActionPreference = 'Stop'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    function New-Window($Group, $Label, $Remaining, $ResetsAt) {
        [pscustomobject]@{
            Group     = $Group
            Label     = $Label
            Remaining = [math]::Max(0, [math]::Min(100, [double]$Remaining))
            ResetsAt  = $ResetsAt
        }
    }

    function New-Result($Key, $Name) {
        [pscustomobject]@{ Key = $Key; Name = $Name; Plan = $null; Error = $null; Windows = @()
            Note = $null; RetryAfter = $null; AsOf = [DateTime]::UtcNow }
    }

    function ConvertTo-Utc($Value) {
        if ($null -eq $Value -or "$Value" -eq '') { return $null }
        if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
        [DateTimeOffset]::Parse("$Value", [Globalization.CultureInfo]::InvariantCulture).UtcDateTime
    }

    function Get-HttpStatus($ErrorRecord) {
        $resp = $ErrorRecord.Exception.Response
        if ($resp) { try { return [int]$resp.StatusCode } catch { } }
        0
    }

    function Get-RetryAfter($ErrorRecord) {
        $sec = 600
        try {
            $v = $ErrorRecord.Exception.Response.Headers['Retry-After']
            $n = 0
            if ($v -and [int]::TryParse("$v", [ref]$n)) { $sec = [math]::Max(300, $n) }
        }
        catch { }
        $sec
    }

    function Get-WindowLabel([double]$Seconds) {
        if ($Seconds -eq 18000) { return '5-hour' }
        if ($Seconds -eq 604800) { return 'Weekly' }
        if ($Seconds -ge 86400 -and ($Seconds % 86400) -eq 0) { return ('{0}-day' -f ($Seconds / 86400)) }
        '{0}-hour' -f [math]::Round($Seconds / 3600)
    }

    # --- Claude Code -------------------------------------------------------
    function Get-ClaudeQuota {
        $dir = $env:CLAUDE_CONFIG_DIR
        if (-not $dir) { $dir = Join-Path $env:USERPROFILE '.claude' }
        $file = Join-Path $dir '.credentials.json'
        if (-not (Test-Path $file)) { return $null }

        $r = New-Result 'claude' 'Claude Code'
        $expired = 'Login expired - open Claude Code once to refresh it'
        try {
            $o = (Get-Content $file -Raw | ConvertFrom-Json).claudeAiOauth
            if (-not $o -or -not $o.accessToken) { $r.Error = 'Not logged in to a Claude subscription'; return $r }
            $r.Plan = $o.subscriptionType
            if ($o.expiresAt -and [DateTimeOffset]::FromUnixTimeMilliseconds([int64]$o.expiresAt).UtcDateTime -lt [DateTime]::UtcNow) {
                $r.Error = $expired; return $r
            }
            $headers = @{ Authorization = "Bearer $($o.accessToken)"; 'anthropic-beta' = 'oauth-2025-04-20' }
            $u = Invoke-RestMethod -Uri 'https://api.anthropic.com/api/oauth/usage' -Headers $headers -TimeoutSec 20

            $map = [ordered]@{ five_hour = '5-hour'; seven_day = 'Weekly'; seven_day_opus = 'Weekly (Opus)'; seven_day_sonnet = 'Weekly (Sonnet)' }
            $r.Windows = @(foreach ($k in $map.Keys) {
                    $w = $u.$k
                    if ($w -and $null -ne $w.utilization) {
                        $used = $w.utilization
                        if ($null -ne $w.utilization_precise) { $used = $w.utilization_precise }
                        New-Window $null $map[$k] (100 - [double]$used) (ConvertTo-Utc $w.resets_at)
                    }
                })
        }
        catch {
            $s = Get-HttpStatus $_
            if ($s -eq 429) { $r.Error = 'Rate limited by the server'; $r.RetryAfter = Get-RetryAfter $_ }
            elseif ($s -eq 401 -or $s -eq 403) { $r.Error = $expired }
            else { $r.Error = $_.Exception.Message }
        }
        $r
    }

    # --- OpenAI Codex ------------------------------------------------------
    function Get-CodexWindows($Group, $RateLimit) {
        if (-not $RateLimit) { return }
        foreach ($w in @($RateLimit.primary_window, $RateLimit.secondary_window)) {
            if ($w -and $null -ne $w.used_percent) {
                $reset = $null
                if ($w.reset_at) { $reset = [DateTimeOffset]::FromUnixTimeSeconds([int64]$w.reset_at).UtcDateTime }
                elseif ($w.reset_after_seconds) { $reset = [DateTime]::UtcNow.AddSeconds([double]$w.reset_after_seconds) }
                New-Window $Group (Get-WindowLabel $w.limit_window_seconds) (100 - [double]$w.used_percent) $reset
            }
        }
    }

    function Get-CodexQuota {
        $dir = $env:CODEX_HOME
        if (-not $dir) { $dir = Join-Path $env:USERPROFILE '.codex' }
        $file = Join-Path $dir 'auth.json'
        if (-not (Test-Path $file)) { return $null }

        $r = New-Result 'codex' 'Codex'
        $expired = 'Login expired - open Codex once to refresh it'
        try {
            $t = (Get-Content $file -Raw | ConvertFrom-Json).tokens
            if (-not $t -or -not $t.access_token) { $r.Error = 'Not signed in with ChatGPT (API-key mode has no plan quota)'; return $r }
            $headers = @{ Authorization = "Bearer $($t.access_token)"; 'User-Agent' = 'codex-cli' }
            if ($t.account_id) { $headers['ChatGPT-Account-Id'] = $t.account_id }
            $u = Invoke-RestMethod -Uri 'https://chatgpt.com/backend-api/wham/usage' -Headers $headers -TimeoutSec 20

            $r.Plan = $u.plan_type
            $r.Windows = @(
                Get-CodexWindows $null $u.rate_limit
                foreach ($x in @($u.additional_rate_limits)) {
                    if ($x -and $x.rate_limit) { Get-CodexWindows $x.limit_name $x.rate_limit }
                }
            )
        }
        catch {
            $s = Get-HttpStatus $_
            if ($s -eq 429) { $r.Error = 'Rate limited by the server'; $r.RetryAfter = Get-RetryAfter $_ }
            elseif ($s -eq 401 -or $s -eq 403) { $r.Error = $expired }
            else { $r.Error = $_.Exception.Message }
        }
        $r
    }

    # --- Google Antigravity (agy) ------------------------------------------
    function Find-Agy {
        $cmd = Get-Command agy -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { return $cmd.Source }
        $p = Join-Path $env:LOCALAPPDATA 'agy\bin\agy.exe'
        if (Test-Path $p) { return $p }
        $null
    }

    function Get-AgyQuota {
        $exe = Find-Agy
        if (-not $exe) { return $null }

        $r = New-Result 'agy' 'Antigravity'
        try {
            $psi = New-Object Diagnostics.ProcessStartInfo
            if ([IO.Path]::GetExtension($exe) -ieq '.exe') { $psi.FileName = $exe; $psi.Arguments = 'usage --json' }
            else { $psi.FileName = $env:ComSpec; $psi.Arguments = "/c `"`"$exe`" usage --json`"" }
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            # agy's auto-updater runs in a detached process with its own (visible) console
            # window. Only the exact value 'true' is honoured.
            $psi.EnvironmentVariables['AGY_CLI_DISABLE_AUTO_UPDATE'] = 'true'
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.StandardOutputEncoding = [Text.Encoding]::UTF8

            $p = [Diagnostics.Process]::Start($psi)
            $outTask = $p.StandardOutput.ReadToEndAsync()
            $errTask = $p.StandardError.ReadToEndAsync()
            if (-not $p.WaitForExit(45000)) { try { $p.Kill() } catch { }; throw 'agy usage timed out' }

            $j = $outTask.Result | ConvertFrom-Json
            if ($j.status -and $j.status -ne 'SUCCESS') { throw "agy usage failed: $($j.status) $($errTask.Result)".Trim() }

            $r.Windows = @(foreach ($g in @($j.command.data.groups)) {
                    $group = $g.name -replace '\s+models?$', ''
                    foreach ($b in (@($g.buckets) | Sort-Object { if ($_.window -eq '5h') { 0 } else { 1 } })) {
                        $label = switch ($b.window) { '5h' { '5-hour' } 'weekly' { 'Weekly' } default { "$($b.window)" } }
                        New-Window $group $label ([double]$b.remaining_fraction * 100) (ConvertTo-Utc $b.reset_time)
                    }
                })
        }
        catch { $r.Error = $_.Exception.Message }
        $r
    }

    function Get-AllQuota([string[]]$Skip = @()) {
        $list = @(foreach ($k in 'claude', 'codex', 'agy') {
                if ($Skip -contains $k) { continue }
                $f = @{ claude = 'Get-ClaudeQuota'; codex = 'Get-CodexQuota'; agy = 'Get-AgyQuota' }[$k]
                try { & $f } catch { }
            })
        [pscustomobject]@{ Providers = @($list | Where-Object { $_ }); UpdatedAt = [DateTime]::UtcNow }
    }
}

# ---------------------------------------------------------------------------
# Command-line modes
# ---------------------------------------------------------------------------
function Set-Autostart([bool]$Enabled) {
    if ($Enabled) {
        $shell = New-Object -ComObject WScript.Shell
        $lnk = $shell.CreateShortcut($StartupLnk)
        $lnk.TargetPath = Join-Path $env:WINDIR 'System32\wscript.exe'
        $lnk.Arguments = "`"$Launcher`""
        $lnk.WorkingDirectory = $ScriptDir
        $lnk.Description = $AppName
        $lnk.Save()
    }
    elseif (Test-Path $StartupLnk) {
        Remove-Item $StartupLnk -Force
    }
}

if ($Install) { Set-Autostart $true; "Autostart enabled: $StartupLnk"; return }
if ($Uninstall) { Set-Autostart $false; 'Autostart removed.'; return }

if ($Once) {
    . $FetchCore
    $d = Get-AllQuota
    $out = @(foreach ($p in $d.Providers) {
            [pscustomobject]@{
                provider = $p.Key
                name     = $p.Name
                plan     = $p.Plan
                error    = $p.Error
                windows  = @(foreach ($w in $p.Windows) {
                        [pscustomobject]@{
                            group             = $w.Group
                            window            = $w.Label
                            remaining_percent = [math]::Round($w.Remaining, 1)
                            resets_at         = $(if ($w.ResetsAt) { $w.ResetsAt.ToString('o') } else { $null })
                        }
                    })
            }
        })
    ConvertTo-Json -InputObject $out -Depth 5
    return
}

# ---------------------------------------------------------------------------
# GUI
# ---------------------------------------------------------------------------
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class QuotaTrayNative {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool DestroyIcon(IntPtr handle);
}
'@
[void][QuotaTrayNative]::SetProcessDPIAware()
[Windows.Forms.Application]::EnableVisualStyles()

$created = $false
$mutex = New-Object Threading.Mutex($true, 'Local\AIQuotaTray', [ref]$created)
if (-not $created) { return }   # already running

$Inv = [Globalization.CultureInfo]::InvariantCulture
$Dot = ' ' + [char]0x00B7 + ' '

$Col = @{
    Bg     = [Drawing.Color]::FromArgb(22, 27, 34)
    Fg     = [Drawing.Color]::FromArgb(230, 237, 243)
    Dim    = [Drawing.Color]::FromArgb(139, 148, 158)
    Track  = [Drawing.Color]::FromArgb(48, 54, 61)
    Border = [Drawing.Color]::FromArgb(61, 68, 77)
    Green  = [Drawing.Color]::FromArgb(63, 185, 80)
    Amber  = [Drawing.Color]::FromArgb(210, 153, 34)
    Red    = [Drawing.Color]::FromArgb(248, 81, 73)
    Gray   = [Drawing.Color]::FromArgb(110, 118, 129)
}
$FontTitle = New-Object Drawing.Font('Segoe UI Semibold', 10.5)
$FontHead = New-Object Drawing.Font('Segoe UI Semibold', 9.5)
$FontBody = New-Object Drawing.Font('Segoe UI', 9)
$FontSmall = New-Object Drawing.Font('Segoe UI', 8)

# Layout in logical (96 dpi) pixels; multiplied by $S at paint time.
$L = @{ W = 360; Pad = 14; HeaderH = 34; ProvH = 24; RowH = 50; ErrH = 36; NoteH = 18; Gap = 8 }

$state = @{
    Data = $null; Busy = $false; PS = $null; Handle = $null; LastError = $null
    Alerted = @{}; HiddenAt = [DateTime]::MinValue; IconHandle = [IntPtr]::Zero; Ticks = 0; PaintError = $null
    Backoff = @{}
}

function Get-LevelColor([double]$Remaining) {
    if ($Remaining -gt 50) { return $Col.Green }
    if ($Remaining -gt 20) { return $Col.Amber }
    $Col.Red
}

function Get-WindowTitle($w) {
    if ($w.Group) { return "$($w.Group)$Dot$($w.Label)" }
    $w.Label
}

function Format-Reset($w) {
    if (-not $w.ResetsAt) {
        if ($w.Remaining -ge 99.95) { return 'not used yet' }
        return ''
    }
    $span = $w.ResetsAt - [DateTime]::UtcNow
    if ($span.TotalSeconds -le 0) { return 'resetting...' }
    if ($span.TotalDays -ge 1) { $in = '{0}d {1}h' -f [int][math]::Floor($span.TotalDays), $span.Hours }
    elseif ($span.TotalHours -ge 1) { $in = '{0}h {1}m' -f [int][math]::Floor($span.TotalHours), $span.Minutes }
    else { $in = '{0}m' -f [math]::Max(1, [int][math]::Ceiling($span.TotalMinutes)) }
    $local = $w.ResetsAt.ToLocalTime()
    $fmt = 'ddd HH:mm'
    if ($local.Date -eq [DateTime]::Today) { $fmt = 'HH:mm' }
    "resets in $in  ($($local.ToString($fmt, $Inv)))"
}

function Write-UiText($g, $Text, $Font, $Color, $X, $Y, $W, $H, [switch]$Right, [switch]$Wrap) {
    if ($Wrap) { $flags = [Windows.Forms.TextFormatFlags]'WordBreak, EndEllipsis, NoPrefix' }
    else { $flags = [Windows.Forms.TextFormatFlags]'SingleLine, VerticalCenter, EndEllipsis, NoPrefix' }
    if ($Right) { $flags = $flags -bor [Windows.Forms.TextFormatFlags]::Right }
    $rect = New-Object Drawing.Rectangle([int]$X, [int]$Y, [int]$W, [int]$H)
    [Windows.Forms.TextRenderer]::DrawText($g, [string]$Text, $Font, $rect, $Color, $flags)
}

function New-RoundRect([single]$X, [single]$Y, [single]$W, [single]$H, [single]$R) {
    $p = New-Object Drawing.Drawing2D.GraphicsPath
    $d = 2 * $R
    $p.AddArc($X, $Y, $d, $d, [single]180, [single]90)
    $p.AddArc($X + $W - $d, $Y, $d, $d, [single]270, [single]90)
    $p.AddArc($X + $W - $d, $Y + $H - $d, $d, $d, [single]0, [single]90)
    $p.AddArc($X, $Y + $H - $d, $d, $d, [single]90, [single]90)
    $p.CloseFigure()
    $p
}

# --- Tray icon ---------------------------------------------------------------
function Set-TrayIcon($Text, $BackColor) {
    $sz = [Windows.Forms.SystemInformation]::SmallIconSize.Width
    $bmp = New-Object Drawing.Bitmap($sz, $sz)
    $g = [Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.TextRenderingHint = 'AntiAliasGridFit'
    $path = New-RoundRect 0 0 ($sz - 1) ($sz - 1) ($sz * 0.22)
    $brush = New-Object Drawing.SolidBrush($BackColor)
    $g.FillPath($brush, $path)
    $fg = [Drawing.Color]::White
    if ($BackColor -eq $Col.Amber) { $fg = [Drawing.Color]::FromArgb(20, 20, 20) }
    $font = New-Object Drawing.Font('Segoe UI', [single]($sz * 0.6), [Drawing.FontStyle]::Bold, [Drawing.GraphicsUnit]::Pixel)
    $sf = New-Object Drawing.StringFormat
    $sf.Alignment = 'Center'; $sf.LineAlignment = 'Center'
    $tb = New-Object Drawing.SolidBrush($fg)
    $g.DrawString($Text, $font, $tb, (New-Object Drawing.RectangleF(0, 1, $sz, $sz)), $sf)
    $g.Dispose(); $font.Dispose(); $brush.Dispose(); $tb.Dispose(); $path.Dispose(); $sf.Dispose()

    $h = $bmp.GetHicon()
    $bmp.Dispose()
    $tray.Icon = [Drawing.Icon]::FromHandle($h)
    if ($state.IconHandle -ne [IntPtr]::Zero) { [void][QuotaTrayNative]::DestroyIcon($state.IconHandle) }
    $state.IconHandle = $h
}

function Get-IconWindow {
    if (-not $state.Data) { return $null }
    $all = @(foreach ($p in $state.Data.Providers) {
            if ($IconSource -eq 'lowest' -or $p.Key -eq $IconSource) { $p.Windows }
        })
    if ($all.Count -eq 0) { return $null }
    $all | Sort-Object Remaining | Select-Object -First 1
}

function Get-TooltipText {
    if (-not $state.Data -or $state.Data.Providers.Count -eq 0) { return $AppName }
    $parts = foreach ($p in $state.Data.Providers) {
        $short = switch ($p.Key) { 'claude' { 'Claude' } 'codex' { 'Codex' } default { 'agy' } }
        if ($p.Error) { "$short !" }
        else { $short + ' ' + ((@($p.Windows) | ForEach-Object { '{0}%' -f [math]::Floor($_.Remaining) }) -join '/') }
    }
    $t = ($parts -join ' | ') + ' @' + (Format-Clock $state.Data.UpdatedAt)
    if ($t.Length -gt 63) { $t = $t.Substring(0, 63) }
    $t
}

# --- Alerts ------------------------------------------------------------------
function Test-Alerts {
    foreach ($p in $state.Data.Providers) {
        foreach ($w in $p.Windows) {
            $base = "$($p.Key)|$($w.Group)|$($w.Label)"
            foreach ($t in $AlertAt) { if ($w.Remaining -gt $t) { $state.Alerted.Remove("$base|$t") } }
            $hit = @($AlertAt | Where-Object { $w.Remaining -le $_ } | Sort-Object)
            if ($hit.Count -gt 0 -and -not $state.Alerted.ContainsKey("$base|$($hit[0])")) {
                foreach ($t in $hit) { $state.Alerted["$base|$t"] = $true }
                $msg = '{0} {1}: {2}% left. {3}' -f $p.Name, (Get-WindowTitle $w), [math]::Floor($w.Remaining), (Format-Reset $w)
                $tray.ShowBalloonTip(10000, $AppName, $msg, [Windows.Forms.ToolTipIcon]::Warning)
            }
        }
    }
}

# --- Popup -------------------------------------------------------------------
$popup = New-Object Windows.Forms.Form
$popup.FormBorderStyle = 'None'
$popup.ShowInTaskbar = $false
$popup.TopMost = $true
$popup.StartPosition = 'Manual'
$popup.BackColor = $Col.Bg
$popup.KeyPreview = $true
$popup.Text = $AppName
$popup.GetType().GetProperty('DoubleBuffered', [Reflection.BindingFlags]'NonPublic, Instance').SetValue($popup, $true, $null)

$gfx = $popup.CreateGraphics()
$S = $gfx.DpiX / 96.0
$gfx.Dispose()

function Get-PopupHeight {
    $h = $L.Pad + $L.HeaderH
    $d = $state.Data
    if (-not $d -or $d.Providers.Count -eq 0) { $h += 40 }
    else {
        foreach ($p in $d.Providers) {
            $h += $L.ProvH + $L.Gap
            if ($p.Note) { $h += $L.NoteH }
            if ($p.Error) { $h += $L.ErrH } else { $h += $L.RowH * @($p.Windows).Count }
        }
    }
    [int](($h + $L.Pad - $L.Gap) * $S)
}

$popup.Add_Paint({
        param($src, $e)
        try {
            $g = $e.Graphics
            $g.SmoothingMode = 'AntiAlias'
            $cw = $popup.ClientSize.Width
            $x = [int]($L.Pad * $S)
            $inner = $cw - 2 * $x

            $pen = New-Object Drawing.Pen($Col.Border)
            $g.DrawRectangle($pen, 0, 0, $cw - 1, $popup.ClientSize.Height - 1)
            $pen.Dispose()

            $y = [int]($L.Pad * $S)
            Write-UiText $g 'AI Quota' $FontTitle $Col.Fg $x $y $inner (22 * $S)
            if ($state.Busy) { $upd = 'refreshing...' }
            elseif ($state.Data) { $upd = 'updated ' + $state.Data.UpdatedAt.ToLocalTime().ToString('HH:mm', $Inv) }
            else { $upd = 'loading...' }
            Write-UiText $g $upd $FontSmall $Col.Dim $x $y $inner (22 * $S) -Right
            $y += [int]($L.HeaderH * $S)

            $d = $state.Data
            if (-not $d -or $d.Providers.Count -eq 0) {
                $msg = 'Fetching quota...'
                if ($d) { $msg = 'No supported tool found (Claude Code, Codex, agy).' }
                if ($state.LastError) { $msg = $state.LastError }
                Write-UiText $g $msg $FontBody $Col.Dim $x $y $inner (40 * $S) -Wrap
                return
            }

            foreach ($p in $d.Providers) {
                Write-UiText $g $p.Name $FontHead $Col.Fg $x $y $inner ($L.ProvH * $S)
                if ($p.Plan) { Write-UiText $g ([string]$p.Plan).ToLower() $FontSmall $Col.Dim $x $y $inner ($L.ProvH * $S) -Right }
                $y += [int]($L.ProvH * $S)

                if ($p.Note) {
                    Write-UiText $g $p.Note $FontSmall $Col.Amber $x $y $inner ($L.NoteH * $S)
                    $y += [int]($L.NoteH * $S)
                }
                if ($p.Error) {
                    Write-UiText $g $p.Error $FontSmall $Col.Red $x $y $inner ($L.ErrH * $S) -Wrap
                    $y += [int]($L.ErrH * $S)
                }
                else {
                    foreach ($w in $p.Windows) {
                        $color = Get-LevelColor $w.Remaining
                        Write-UiText $g (Get-WindowTitle $w) $FontBody $Col.Fg $x $y $inner (18 * $S)
                        Write-UiText $g ('{0}% left' -f [math]::Floor($w.Remaining)) $FontBody $color $x $y $inner (18 * $S) -Right

                        $by = $y + [int](21 * $S)
                        $bh = [math]::Max(4, [int](6 * $S))
                        $track = New-RoundRect $x $by $inner $bh ($bh / 2)
                        $b = New-Object Drawing.SolidBrush($Col.Track); $g.FillPath($b, $track); $b.Dispose(); $track.Dispose()
                        $fw = $inner * $w.Remaining / 100
                        if ($fw -ge $bh) {
                            $fill = New-RoundRect $x $by $fw $bh ($bh / 2)
                            $b = New-Object Drawing.SolidBrush($color); $g.FillPath($b, $fill); $b.Dispose(); $fill.Dispose()
                        }

                        Write-UiText $g (Format-Reset $w) $FontSmall $Col.Dim $x ($by + $bh + 2 * $S) $inner (15 * $S)
                        $y += [int]($L.RowH * $S)
                    }
                }
                $y += [int]($L.Gap * $S)
            }
        }
        catch { $state.PaintError = "$($_.Exception.Message) @ line $($_.InvocationInfo.ScriptLineNumber)" }
    })

function Show-Popup {
    $w = [int]($L.W * $S)
    $h = Get-PopupHeight
    $popup.Size = New-Object Drawing.Size($w, $h)
    $cur = [Windows.Forms.Cursor]::Position
    $wa = [Windows.Forms.Screen]::FromPoint($cur).WorkingArea
    $px = [math]::Min([math]::Max($cur.X - $w / 2, $wa.Left + 8), $wa.Right - $w - 8)
    if ($cur.Y -gt $wa.Top + $wa.Height / 2) { $py = $wa.Bottom - $h - 8 } else { $py = $wa.Top + 8 }
    $popup.Location = New-Object Drawing.Point([int]$px, [int]$py)
    $popup.Show()
    $popup.Activate()
    if (-not $state.Data -or ([DateTime]::UtcNow - $state.Data.UpdatedAt).TotalSeconds -ge $MinAgeSeconds) { Start-Refresh }
}

function Hide-Popup {
    if ($popup.Visible) { $popup.Hide(); $state.HiddenAt = [DateTime]::UtcNow }
}

$popup.Add_Deactivate({ Hide-Popup })
$popup.Add_KeyDown({ param($src, $e) if ($e.KeyCode -eq 'Escape') { Hide-Popup } })

# --- Refresh -------------------------------------------------------------------
function Start-Refresh {
    if ($state.Busy) { return }
    $state.Busy = $true
    $now = [DateTime]::UtcNow
    $skip = @($state.Backoff.Keys | Where-Object { $state.Backoff[$_] -gt $now })
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript("param([string[]]`$SkipKeys)`n" + $FetchCore.ToString() + "`nGet-AllQuota -Skip `$SkipKeys")
    [void]$ps.AddParameter('SkipKeys', [string[]]$skip)
    $state.PS = $ps
    $state.Handle = $ps.BeginInvoke()
    if ($popup.Visible) { $popup.Invalidate() }
}

function Format-Clock([datetime]$Utc) {
    $Utc.ToLocalTime().ToString('HH:mm', $Inv)
}

# Combine a fresh fetch with the previous data: keep the last good numbers when a
# provider fails or is backing off, and remember 429 backoff times.
function Merge-Data($New) {
    $rank = @{ claude = 0; codex = 1; agy = 2 }
    $prev = @{}
    if ($state.Data) { foreach ($p in $state.Data.Providers) { $prev[$p.Key] = $p } }
    $now = [DateTime]::UtcNow
    $out = @{}

    foreach ($p in $New.Providers) {
        if ($p.RetryAfter) { $state.Backoff[$p.Key] = $now.AddSeconds([double]$p.RetryAfter) }
        else { $state.Backoff.Remove($p.Key) }
        $old = $prev[$p.Key]
        if ($p.Error -and $old -and @($old.Windows).Count -gt 0) {
            $why = $p.Error
            if ($p.RetryAfter) { $why = "Rate limited, next try after $(Format-Clock $state.Backoff[$p.Key])" }
            $old.Note = "$why - showing data from $(Format-Clock $old.AsOf)"
            $old.Error = $null
            $out[$p.Key] = $old
        }
        else {
            if ($p.RetryAfter) { $p.Error = "Rate limited by the server, next try after $(Format-Clock $state.Backoff[$p.Key])" }
            $out[$p.Key] = $p
        }
    }
    foreach ($k in $prev.Keys) { if (-not $out.ContainsKey($k)) { $out[$k] = $prev[$k] } }   # skipped (backing off)

    [pscustomobject]@{
        Providers = @($out.Values | Sort-Object { $rank[$_.Key] })
        UpdatedAt = $New.UpdatedAt
    }
}

function Update-Ui {
    try {
        $w = Get-IconWindow
        if ($w) { Set-TrayIcon ([string][math]::Min(99, [math]::Floor($w.Remaining))) (Get-LevelColor $w.Remaining) }
        else { Set-TrayIcon '?' $Col.Gray }
        $tray.Text = Get-TooltipText
        if ($state.Data) { Test-Alerts }
        if ($popup.Visible) {
            $popup.Height = Get-PopupHeight
            $wa = [Windows.Forms.Screen]::FromControl($popup).WorkingArea
            if ($popup.Bottom -gt $wa.Bottom - 8 -or $popup.Top -gt $wa.Top + $wa.Height / 2) { $popup.Top = $wa.Bottom - $popup.Height - 8 }
            $popup.Invalidate()
        }
    }
    catch { $state.LastError = $_.Exception.Message }
}

# --- Tray + menu -------------------------------------------------------------
$tray = New-Object Windows.Forms.NotifyIcon
$tray.Text = $AppName
Set-TrayIcon '..' $Col.Gray
$tray.Visible = $true

$menu = New-Object Windows.Forms.ContextMenuStrip
$miRefresh = $menu.Items.Add('Refresh now')
$miRefresh.Add_Click({ Start-Refresh })
$miAuto = New-Object Windows.Forms.ToolStripMenuItem('Start with Windows')
$miAuto.Checked = Test-Path $StartupLnk
$miAuto.Add_Click({
        try { Set-Autostart (-not (Test-Path $StartupLnk)) } catch { }
        $miAuto.Checked = Test-Path $StartupLnk
    })
[void]$menu.Items.Add($miAuto)
[void]$menu.Items.Add('-')
$miExit = $menu.Items.Add('Exit')
$miExit.Add_Click({ [Windows.Forms.Application]::Exit() })
$tray.ContextMenuStrip = $menu
$popup.ContextMenuStrip = $menu

$tray.Add_MouseClick({
        param($src, $e)
        if ($e.Button -ne [Windows.Forms.MouseButtons]::Left) { return }
        if ($popup.Visible) { Hide-Popup }
        elseif (([DateTime]::UtcNow - $state.HiddenAt).TotalMilliseconds -gt 300) { Show-Popup }
    })

# --- Timers ------------------------------------------------------------------
$refreshTimer = New-Object Windows.Forms.Timer
$refreshTimer.Interval = [math]::Max(1, $IntervalSeconds) * 1000
$refreshTimer.Add_Tick({ Start-Refresh })

$pollTimer = New-Object Windows.Forms.Timer
$pollTimer.Interval = 500
$pollTimer.Add_Tick({
        if ($state.Busy -and $state.Handle -and $state.Handle.IsCompleted) {
            try {
                $res = $state.PS.EndInvoke($state.Handle)
                if ($res.Count -gt 0) { $state.Data = Merge-Data $res[$res.Count - 1]; $state.LastError = $null }
            }
            catch { $state.LastError = $_.Exception.Message }
            finally {
                $state.PS.Dispose()
                $state.PS = $null; $state.Handle = $null; $state.Busy = $false
            }
            Update-Ui
            if ($Snapshot) {
                $popup.Size = New-Object Drawing.Size([int]($L.W * $S), (Get-PopupHeight))
                $bmp = New-Object Drawing.Bitmap($popup.Width, $popup.Height)
                $popup.DrawToBitmap($bmp, (New-Object Drawing.Rectangle(0, 0, $bmp.Width, $bmp.Height)))
                $bmp.Save($Snapshot, [Drawing.Imaging.ImageFormat]::Png)
                $bmp.Dispose()
                if ($state.PaintError) { Write-Host "Paint error: $($state.PaintError)" }
                if ($state.LastError) { Write-Host "Error: $($state.LastError)" }
                [Windows.Forms.Application]::Exit()
            }
        }
        $state.Ticks++
        if ($popup.Visible -and ($state.Ticks % 20) -eq 0) { $popup.Invalidate() }   # keep countdowns fresh
    })

if ($IntervalSeconds -gt 0) { $refreshTimer.Start() }
$pollTimer.Start()
Start-Refresh

try {
    [Windows.Forms.Application]::Run()
}
finally {
    $refreshTimer.Stop(); $pollTimer.Stop()
    $tray.Visible = $false
    $tray.Dispose()
    if ($state.IconHandle -ne [IntPtr]::Zero) { [void][QuotaTrayNative]::DestroyIcon($state.IconHandle) }
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
