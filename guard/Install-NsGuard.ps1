param([string]$JsonPath)
$ErrorActionPreference = 'Stop'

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
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $admin = ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $admin) { throw 'requires elevation: start DeepSeek Harness as Administrator (or run this installer from an elevated PowerShell)' }

    $root = Join-Path $env:LOCALAPPDATA 'NsGuard'
    foreach ($d in @($root, (Join-Path $root 'logs'), (Join-Path $root 'quarantine'), (Join-Path $root 'bin'))) {
        New-Item -ItemType Directory -Force -Path $d | Out-Null
    }
    $engineSrc = Join-Path $PSScriptRoot 'NsGuard.ps1'
    if (-not (Test-Path -LiteralPath $engineSrc)) { throw "engine missing: $engineSrc" }
    $engine = Join-Path $root 'NsGuard.ps1'
    Copy-Item -LiteralPath $engineSrc -Destination $engine -Force

    $statePath = Join-Path $root 'state.json'
    if (-not (Test-Path -LiteralPath $statePath)) {
        $initJson = Join-Path $env:TEMP ("nsguard-init-" + [guid]::NewGuid().ToString('n') + '.json')
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $engine -Action init -JsonPath $initJson | Out-Null
        Remove-Item -LiteralPath $initJson -Force -ErrorAction SilentlyContinue
    }

    $user = "{0}\{1}" -f $env:USERDOMAIN, $env:USERNAME
    $arg = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$engine`" -Action watch"
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -MultipleInstances IgnoreNew `
        -ExecutionTimeLimit (New-TimeSpan -Days 3650) `
        -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    if (Get-ScheduledTask -TaskName 'NsGuard' -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName 'NsGuard' -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName 'NsGuard' -Confirm:$false
    }
    # 旧 watcher 的清理交给引擎自带的全局互斥量：新实例拿不到锁会自己退出，不会出现双守卫。
    Start-Sleep -Milliseconds 800
    Register-ScheduledTask -TaskName 'NsGuard' -Action $action -Trigger $trigger -Principal $principal `
        -Settings $settings -Description 'NsGuard: revert new Explorer shell namespace registry entries' | Out-Null
    Start-ScheduledTask -TaskName 'NsGuard'
    Start-Sleep -Milliseconds 1500
    $task = Get-ScheduledTask -TaskName 'NsGuard'
    $result = @{
        ok = $true
        installed = $true
        elevated = $admin
        task = [string]$task.State
        guard = $engine
        state = $statePath
    }
} catch {
    $result = @{ ok = $false; error = $_.Exception.Message; elevated = $false }
}
Out-Json $result
