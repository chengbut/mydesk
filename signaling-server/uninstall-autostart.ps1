<#
.SYNOPSIS
  Remove mydesk signaling server autostart from Windows.

.DESCRIPTION
  Stops and unregisters the Scheduled Task "mydesk-signaling", removes the
  Startup folder shortcut if present, and removes the firewall rule created
  by install-autostart.ps1 -AddFirewallRule (if present; needs elevation).
  Safe to run when nothing is installed: missing pieces are skipped.

.PARAMETER Port
  Port used at install time, only needed to find the firewall rule.
  Default 8080.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\uninstall-autostart.ps1
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 65535)]
    [int]$Port = 8080
)

$ErrorActionPreference = 'Stop'
$TaskName = 'mydesk-signaling'
$ShortcutName = 'mydesk-signaling.lnk'
$removed = $false

$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($task) {
    if ($task.State -eq 'Running') {
        Stop-ScheduledTask -TaskName $TaskName
        Write-Host "Stopped running task '$TaskName'."
    }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "Removed Scheduled Task '$TaskName'."
    $removed = $true
}

$lnkPath = Join-Path ([Environment]::GetFolderPath('Startup')) $ShortcutName
if (Test-Path -LiteralPath $lnkPath) {
    Remove-Item -LiteralPath $lnkPath -Force
    Write-Host "Removed Startup shortcut: $lnkPath"
    $removed = $true
    # A shortcut-launched pythonw is not tied to a task; warn instead of
    # killing arbitrary python processes.
    $listening = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    if ($listening) {
        Write-Warning "Something is still listening on port $Port (possibly the shortcut-launched server). End that pythonw.exe process in Task Manager if it is the signaling server."
    }
}

$ruleName = "mydesk-signaling-$Port"
$rule = Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue
if ($rule) {
    try {
        $rule | Remove-NetFirewallRule
        Write-Host "Removed firewall rule '$ruleName'."
        $removed = $true
    }
    catch {
        Write-Warning "Could not remove firewall rule '$ruleName' (run PowerShell as Administrator): $($_.Exception.Message)"
    }
}

if (-not $removed) {
    Write-Host 'Nothing to remove: no mydesk-signaling autostart found.'
}
else {
    Write-Host 'Done. mydesk signaling will no longer start at logon.'
}
