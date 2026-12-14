param([string]$JsonPath)
$ErrorActionPreference = 'Continue'

function Out-Json($Obj) {
    $json = $Obj | ConvertTo-Json -Depth 12
    if ($JsonPath) {
        [System.IO.File]::WriteAllText($JsonPath, $json, (New-Object System.Text.UTF8Encoding($false)))
    } else {
        [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
        Write-Output $json
    }
}

$result = @{ ok = $false; error = 'unknown' }
try {
    $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $admin) { throw 'requires elevation to stop and remove the scheduled task' }
    $root = Join-Path $env:LOCALAPPDATA 'NsGuard'
    if (Get-ScheduledTask -TaskName 'NsGuard' -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName 'NsGuard' -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName 'NsGuard' -Confirm:$false
    }
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
    $result = @{ ok = $true; uninstalled = $true }
} catch {
    $result = @{ ok = $false; error = $_.Exception.Message }
}
Out-Json $result
