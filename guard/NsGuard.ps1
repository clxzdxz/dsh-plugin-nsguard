[CmdletBinding()]
param(
    [ValidateSet('init', 'watch', 'scan', 'status', 'clean-dead', 'whitelist-add', 'whitelist-remove')]
    [string]$Action = 'watch',
    [string]$JsonPath,
    [string]$Id
)

$ErrorActionPreference = 'Continue'

# 单实例：重复启动的 watch 直接退出，避免多个守卫同时撤销同一条目。
$script:WatcherMutex = $null
if ($Action -eq 'watch') {
    $script:WatcherMutex = New-Object System.Threading.Mutex($false, 'Global\NsGuardWatcher')
    if (-not $script:WatcherMutex.WaitOne(0)) { exit 0 }
}

$Root = Join-Path $env:LOCALAPPDATA 'NsGuard'
$StatePath = Join-Path $Root 'state.json'
$LogPath = Join-Path $Root 'logs\guard.jsonl'
$QuarantineDir = Join-Path $Root 'quarantine'
$TaskName = 'NsGuard'

foreach ($d in @($Root, (Split-Path -Parent $LogPath), $QuarantineDir)) {
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
}

$WatchDefs = @(
    @{ Hive = 'HKCU'; Path = 'Software\Microsoft\Windows\CurrentVersion\Explorer\MyComputer\NameSpace'; Label = 'ThisPC/user' },
    @{ Hive = 'HKCU'; Path = 'Software\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace'; Label = 'Desktop/user' },
    @{ Hive = 'HKCU'; Path = 'Software\Microsoft\Windows\CurrentVersion\Explorer\NetworkNeighborhood\NameSpace'; Label = 'Network/user' },
    @{ Hive = 'HKCU'; Path = 'Software\Microsoft\Windows\CurrentVersion\Explorer\ControlPanel\NameSpace'; Label = 'ControlPanel/user' },
    @{ Hive = 'HKLM'; Path = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\MyComputer\NameSpace'; Label = 'ThisPC/machine' },
    @{ Hive = 'HKLM'; Path = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace'; Label = 'Desktop/machine' },
    @{ Hive = 'HKLM'; Path = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\NetworkNeighborhood\NameSpace'; Label = 'Network/machine' },
    @{ Hive = 'HKLM'; Path = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\ControlPanel\NameSpace'; Label = 'ControlPanel/machine' },
    @{ Hive = 'HKLM'; Path = 'SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Explorer\MyComputer\NameSpace'; Label = 'ThisPC/x86' },
    @{ Hive = 'HKLM'; Path = 'SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace'; Label = 'Desktop/x86' },
    @{ Hive = 'HKLM'; Path = 'SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Explorer\NetworkNeighborhood\NameSpace'; Label = 'Network/x86' }
)

function Get-HiveKey([string]$Hive) {
    switch ($Hive) {
        'HKCU' { return [Microsoft.Win32.Registry]::CurrentUser }
        'HKLM' { return [Microsoft.Win32.Registry]::LocalMachine }
        default { throw "unknown hive: $Hive" }
    }
}

function Out-Json($Obj) {
    $json = $Obj | ConvertTo-Json -Depth 12
    if ($JsonPath) {
        [System.IO.File]::WriteAllText($JsonPath, $json, (New-Object System.Text.UTF8Encoding($false)))
        exit 0
    }
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    Write-Output $json
}

function Load-State {
    $h = @{ baseline = @{}; whitelist = @(); enabled = $true }
    if (Test-Path -LiteralPath $StatePath) {
        try {
            $obj = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($obj.baseline) {
                foreach ($p in $obj.baseline.PSObject.Properties) { $h.baseline[$p.Name] = @($p.Value) }
            }
            if ($obj.whitelist) { $h.whitelist = @($obj.whitelist) }
            if ($null -ne $obj.enabled) { $h.enabled = [bool]$obj.enabled }
        } catch { }
    }
    if ($null -eq $h.whitelist) { $h.whitelist = @() }
    return $h
}

function Save-State($State) {
    $json = $State | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($StatePath, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Write-Log($Entry) {
    try {
        $line = ($Entry | ConvertTo-Json -Compress)
        [System.IO.File]::AppendAllText($LogPath, $line + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Get-EntryInfo($Def, [string]$Name) {
    $base = Get-HiveKey $Def.Hive
    $full = "$($Def.Path)\$Name"
    $display = ''
    $key = $null
    try { $key = $base.OpenSubKey($full) } catch { }
    if ($key) {
        $v = $key.GetValue('')
        if ($null -ne $v) { $display = [string]$v }
        $key.Close()
    }
    $clsidPath = if ($Def.Hive -eq 'HKCU') { "Software\Classes\CLSID\$Name" } else { "SOFTWARE\Classes\CLSID\$Name" }
    $clsidExists = $false
    $target = ''
    $icon = ''
    $clsid = $null
    try { $clsid = $base.OpenSubKey($clsidPath) } catch { }
    if ($clsid) {
        $clsidExists = $true
        $prop = $null
        try { $prop = $clsid.OpenSubKey('Instance\InitPropertyBag') } catch { }
        if ($prop) {
            $t = $prop.GetValue('Target')
            if ($null -ne $t -and "$t" -ne '') { $target = [string]$t }
            $prop.Close()
        }
        $di = $null
        try { $di = $clsid.OpenSubKey('DefaultIcon') } catch { }
        if ($di) {
            $i = $di.GetValue('')
            if ($null -ne $i) { $icon = [string]$i }
            $di.Close()
        }
        $clsid.Close()
    }
    $targetExists = $null
    if ($target -ne '') { $targetExists = Test-Path -LiteralPath $target }
    return [pscustomobject]@{
        hive = $Def.Hive
        key = $Def.Path
        id = "$($Def.Hive):$($Def.Path)\$Name"
        name = $Name
        display = $display
        target = $target
        targetExists = $targetExists
        clsidExists = $clsidExists
        icon = $icon
    }
}

function Test-Allowed($State, $Def, [string]$Name) {
    $allowed = @($State.baseline[$Def.ID]) + @($State.whitelist)
    return ($allowed -contains $Name) -or ($allowed -contains "$($Def.Hive):$($Def.Path)\$Name")
}

function Export-Key($Hive, $SubKey, $File) {
    try {
        $regPath = "$Hive\$SubKey"
        & reg.exe export "$regPath" "$File" /y 2>$null | Out-Null
        return (Test-Path -LiteralPath $File)
    } catch { return $false }
}

function Revert-Entry($Def, [string]$Name, $Reason) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $safe = ("$($Def.Hive)-$($Def.Path)-$Name" -replace '[\\/:*?"<>|\s]', '_')
    $quarantineBase = Join-Path $QuarantineDir "$stamp-$safe"
    $info = Get-EntryInfo $Def $Name
    $nsFile = "$quarantineBase.namespace.reg"
    $ExportNs = Export-Key $Def.Hive "$($Def.Path)\$Name" $nsFile
    $ExportCu = Export-Key 'HKCU' "Software\Classes\CLSID\$Name" "$quarantineBase.clsid-hkcu.reg"
    $ExportLm = Export-Key 'HKLM' "SOFTWARE\Classes\CLSID\$Name" "$quarantineBase.clsid-hklm.reg"
    $ok = $false
    $err = ''
    $base = Get-HiveKey $Def.Hive
    try {
        $base.DeleteSubKeyTree("$($Def.Path)\$Name", $false)
        $ok = $true
    } catch { $err = $_.Exception.Message }
    $entry = [pscustomobject]@{
        time = (Get-Date).ToString('o')
        action = 'reverted'
        hive = $Def.Hive
        key = $Def.Path
        name = $Name
        display = $info.display
        target = $info.target
        reason = $Reason
        ok = $ok
        error = $err
        quarantine = if ($ExportNs) { $quarantineBase } else { '' }
    }
    Write-Log $entry
    return $entry
}

function Do-Init {
    $state = Load-State
    foreach ($def in $WatchDefs) {
        $def.ID = "$($def.Hive):$($def.Path)"
        $base = Get-HiveKey $def.Hive
        $names = @()
        $key = $null
        try { $key = $base.OpenSubKey($def.Path) } catch { }
        if ($key) { $names = @($key.GetSubKeyNames()); $key.Close() }
        $state.baseline[$def.ID] = $names
    }
    Save-State $state
    $count = 0
    foreach ($k in $state.baseline.Keys) { $count += @($state.baseline[$k]).Count }
    Out-Json @{ ok = $true; action = 'init'; baselineEntries = $count; baseline = $state.baseline }
}

function Do-Watch {
    $failures = @{}
    $skipUntil = @{}
    while ($true) {
        $state = Load-State
        if (-not $state.enabled) { Start-Sleep -Seconds 2; continue }
        foreach ($def in $WatchDefs) {
            $def.ID = "$($def.Hive):$($def.Path)"
            $base = Get-HiveKey $def.Hive
            $key = $null
            try { $key = $base.OpenSubKey($def.Path) } catch { }
            if (-not $key) { continue }
            $names = @($key.GetSubKeyNames())
            $key.Close()
            foreach ($name in $names) {
                if (Test-Allowed $state $def $name) { continue }
                $entryId = "$($def.Hive):$($def.Path)\$name"
                if ($skipUntil.ContainsKey($entryId) -and (Get-Date) -lt $skipUntil[$entryId]) { continue }
                $res = Revert-Entry $def $name 'new-entry'
                if (-not $res.ok) {
                    $failures[$entryId] = 1 + [int]$failures[$entryId]
                    if ($failures[$entryId] -ge 3) {
                        $skipUntil[$entryId] = (Get-Date).AddMinutes(10)
                        $failures[$entryId] = 0
                    }
                } else {
                    $failures.Remove($entryId)
                }
            }
        }
        Start-Sleep -Milliseconds 1000
    }
}

function Do-Scan {
    $state = Load-State
    $items = @()
    foreach ($def in $WatchDefs) {
        $def.ID = "$($def.Hive):$($def.Path)"
        $base = Get-HiveKey $def.Hive
        $key = $null
        try { $key = $base.OpenSubKey($def.Path) } catch { }
        if (-not $key) { continue }
        $names = @($key.GetSubKeyNames())
        $key.Close()
        foreach ($name in $names) {
            $info = Get-EntryInfo $def $name
            $verdict = 'pending'
            if (Test-Allowed $state $def $name) {
                $verdict = 'allowed'
            } elseif ($info.target -ne '' -and $info.targetExists -eq $false) {
                $verdict = 'dead'
            }
            $items += [pscustomobject]@{
                id = $info.id
                hive = $info.hive
                key = $info.key
                label = $def.Label
                name = $info.name
                display = $info.display
                target = $info.target
                targetExists = $info.targetExists
                clsidExists = $info.clsidExists
                icon = $info.icon
                verdict = $verdict
            }
        }
    }
    Out-Json @{ ok = $true; action = 'scan'; count = $items.Count; items = $items }
}

function Do-CleanDead {
    $state = Load-State
    $reverted = @()
    foreach ($def in $WatchDefs) {
        $def.ID = "$($def.Hive):$($def.Path)"
        $base = Get-HiveKey $def.Hive
        $key = $null
        try { $key = $base.OpenSubKey($def.Path) } catch { }
        if (-not $key) { continue }
        $names = @($key.GetSubKeyNames())
        $key.Close()
        foreach ($name in $names) {
            if (Test-Allowed $state $def $name) { continue }
            $info = Get-EntryInfo $def $name
            if ($info.target -ne '' -and $info.targetExists -eq $false) {
                $res = Revert-Entry $def $name 'dead-entry'
                $reverted += $res
            }
        }
    }
    Out-Json @{ ok = $true; action = 'clean-dead'; reverted = $reverted; count = $reverted.Count }
}

function Do-Status {
    $state = Load-State
    $taskState = $null
    $taskInfo = $null
    try {
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        $taskState = [string]$task.State
        $ti = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($ti) {
            $taskInfo = @{
                state = $taskState
                lastRunTime = if ($ti.LastRunTime) { $ti.LastRunTime.ToString('o') } else { $null }
                lastTaskResult = $ti.LastTaskResult
                nextRunTime = if ($ti.NextRunTime) { $ti.NextRunTime.ToString('o') } else { $null }
            }
        } else { $taskInfo = @{ state = $taskState } }
    } catch { $taskState = 'absent' }

    $baselineCount = 0
    foreach ($k in $state.baseline.Keys) { $baselineCount += @($state.baseline[$k]).Count }
    $events = @()
    if (Test-Path -LiteralPath $LogPath) {
        $events = @(Get-Content -LiteralPath $LogPath -Tail 10 -Encoding UTF8 | ForEach-Object {
            try { $_ | ConvertFrom-Json } catch { $null }
        } | Where-Object { $_ })
    }
    $running = $false
    try {
        $proc = Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -like '*NsGuard.ps1*watch*' }
        $running = @($proc).Count -gt 0
    } catch { }

    Out-Json @{
        ok = $true
        action = 'status'
        installed = (Test-Path -LiteralPath (Join-Path $Root 'NsGuard.ps1'))
        guardProcessRunning = $running
        task = $taskInfo
        enabled = [bool]$state.enabled
        baselineEntries = $baselineCount
        whitelist = @($state.whitelist)
        recentEvents = $events
    }
}

function Do-Whitelist([string]$Mode) {
    if ([string]::IsNullOrWhiteSpace($Id)) { Out-Json @{ ok = $false; error = 'id is required (use an id or GUID from nsguard_scan)' } }
    $state = Load-State
    $list = @($state.whitelist)
    if ($Mode -eq 'add') {
        if ($list -notcontains $Id) { $list += $Id }
    } else {
        $list = @($list | Where-Object { $_ -ne $Id })
    }
    $state.whitelist = $list
    Save-State $state
    Out-Json @{ ok = $true; action = "whitelist-$Mode"; whitelist = $list }
}

switch ($Action) {
    'init' { Do-Init }
    'watch' { Do-Watch }
    'scan' { Do-Scan }
    'status' { Do-Status }
    'clean-dead' { Do-CleanDead }
    'whitelist-add' { Do-Whitelist 'add' }
    'whitelist-remove' { Do-Whitelist 'remove' }
}
