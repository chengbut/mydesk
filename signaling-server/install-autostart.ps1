<#
.SYNOPSIS
  Install mydesk signaling server autostart on Windows (current user, no admin needed).

.DESCRIPTION
  Registers a Scheduled Task "mydesk-signaling" that runs server.py with
  pythonw.exe (no console window) at every logon of the current user, and
  starts it immediately unless -NoStart is given. If Scheduled Task
  registration is blocked by policy, falls back to a shortcut in the
  current user's Startup folder.

  Re-running this script is safe: it replaces the previous task/shortcut.

  TLS note: server.py serves wss instead of ws when both environment
  variables MYDESK_TLS_CERT and MYDESK_TLS_KEY are set for the server
  process (e.g. via setx for the user). Without them it serves plaintext
  ws and prints a warning - prefer running it over Tailscale/LAN only.

.PARAMETER Port
  TCP port for the signaling server. Default 8080 (must match the app).

.PARAMETER PythonwPath
  Full path to pythonw.exe. Auto-detected from PATH / py launcher if omitted.

.PARAMETER NoStart
  Only register autostart; do not start the server now.

.PARAMETER AddFirewallRule
  Also add an inbound Windows Firewall allow rule for the port (needs an
  elevated PowerShell). Without it, other devices on the LAN may be blocked
  by the firewall even though the server is running.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\install-autostart.ps1
  powershell -ExecutionPolicy Bypass -File .\install-autostart.ps1 -Port 8080 -AddFirewallRule
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 65535)]
    [int]$Port = 8080,
    [string]$PythonwPath,
    [switch]$NoStart,
    [switch]$AddFirewallRule
)

$ErrorActionPreference = 'Stop'
$TaskName = 'mydesk-signaling'
$ScriptDir = $PSScriptRoot
if (-not $ScriptDir) { $ScriptDir = (Get-Location).Path }
$ServerPy = Join-Path $ScriptDir 'server.py'
$ShortcutName = 'mydesk-signaling.lnk'

if (-not (Test-Path -LiteralPath $ServerPy)) {
    throw "server.py not found next to this script: $ServerPy"
}

function Resolve-Pythonw {
    param([string]$Explicit)
    if ($Explicit) {
        if (-not (Test-Path -LiteralPath $Explicit)) {
            throw "PythonwPath does not exist: $Explicit"
        }
        return (Resolve-Path -LiteralPath $Explicit).Path
    }
    $cmd = Get-Command pythonw.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    # py launcher: ask it where python.exe lives, pythonw.exe sits beside it.
    $py = Get-Command py.exe -ErrorAction SilentlyContinue
    if ($py) {
        $exe = & $py.Source -3 -c 'import sys; print(sys.executable)' 2>$null
        if ($exe) {
            $candidate = Join-Path (Split-Path -Parent $exe.Trim()) 'pythonw.exe'
            if (Test-Path -LiteralPath $candidate) { return $candidate }
        }
    }
    $cmd = Get-Command python.exe -ErrorAction SilentlyContinue
    if ($cmd) {
        $candidate = Join-Path (Split-Path -Parent $cmd.Source) 'pythonw.exe'
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    throw 'pythonw.exe not found. Install Python 3 (python.org, check "Add python.exe to PATH") or pass -PythonwPath.'
}

$Pythonw = Resolve-Pythonw -Explicit $PythonwPath
Write-Host "pythonw : $Pythonw"
Write-Host "server  : $ServerPy"
Write-Host "port    : $Port"

function Install-StartupShortcut {
    $startup = [Environment]::GetFolderPath('Startup')
    $lnkPath = Join-Path $startup $ShortcutName
    $shell = New-Object -ComObject WScript.Shell
    $lnk = $shell.CreateShortcut($lnkPath)
    $lnk.TargetPath = $Pythonw
    $lnk.Arguments = "`"$ServerPy`" $Port"
    $lnk.WorkingDirectory = $ScriptDir
    $lnk.Description = 'mydesk signaling server'
    $lnk.Save()
    Write-Host "Autostart installed via Startup folder shortcut: $lnkPath"
    return $lnkPath
}

$installedViaTask = $false
try {
    # Stop a previous instance so the port is free for the new one.
    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($existing -and $existing.State -eq 'Running') {
        Stop-ScheduledTask -TaskName $TaskName
        Start-Sleep -Milliseconds 500
    }

    $action = New-ScheduledTaskAction -Execute $Pythonw `
        -Argument "`"$ServerPy`" $Port" -WorkingDirectory $ScriptDir
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $principal = New-ScheduledTaskPrincipal `
        -UserId "$env:USERDOMAIN\$env:USERNAME" `
        -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -MultipleInstances IgnoreNew `
        -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) `
        -ExecutionTimeLimit (New-TimeSpan -Seconds 0)

    Register-ScheduledTask -TaskName $TaskName -Action $action `
        -Trigger $trigger -Principal $principal -Settings $settings `
        -Description 'mydesk signaling server (pythonw server.py)' `
        -Force | Out-Null
    $installedViaTask = $true
    Write-Host "Autostart installed via Scheduled Task '$TaskName' (at logon, current user)."
}
catch {
    Write-Warning "Scheduled Task registration failed ($($_.Exception.Message)); falling back to Startup folder."
    Install-StartupShortcut | Out-Null
}

if ($AddFirewallRule) {
    $ruleName = "mydesk-signaling-$Port"
    try {
        if (-not (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)) {
            New-NetFirewallRule -DisplayName $ruleName -Direction Inbound `
                -Protocol TCP -LocalPort $Port -Action Allow -Profile Private | Out-Null
        }
        Write-Host "Firewall inbound rule '$ruleName' (TCP $Port, Private profile) is in place."
    }
    catch {
        Write-Warning "Could not add firewall rule (run PowerShell as Administrator): $($_.Exception.Message)"
    }
}
else {
    Write-Host "Note: if other devices cannot reach ws://<this-pc-ip>:$Port, allow TCP $Port in Windows Firewall (re-run with -AddFirewallRule from an elevated PowerShell)."
}

if (-not $NoStart) {
    if ($installedViaTask) {
        Start-ScheduledTask -TaskName $TaskName
    }
    else {
        Start-Process -FilePath $Pythonw -ArgumentList "`"$ServerPy`"", "$Port" `
            -WorkingDirectory $ScriptDir -WindowStyle Hidden
    }
    Start-Sleep -Seconds 1
    $listening = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    if ($listening) {
        Write-Host "Server is running and listening on port $Port."
    }
    else {
        Write-Warning "Server was started but port $Port is not listening yet. Check Task Scheduler '$TaskName' history, or run manually: `"$Pythonw`" `"$ServerPy`" $Port (use python.exe instead of pythonw.exe to see errors)."
    }
}

Write-Host 'Done. Remove autostart later with uninstall-autostart.ps1.'
