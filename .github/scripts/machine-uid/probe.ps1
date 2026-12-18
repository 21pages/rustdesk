$ErrorActionPreference = 'Stop'
$port = New-Object System.IO.Ports.SerialPort 'COM1',115200,None,8,One
$port.Open()
function Report([string]$line) {
    $port.WriteLine("RD $line")
}
$stage = 'initialize'
try {
    $exe = 'C:\Program Files\RustDesk\rustdesk.exe'
    $data = 'C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk'
    $state = 'C:\RebootTest'
    $bootTime = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
    $lastBoot = $bootTime.Ticks
    if (!(Test-Path $state)) {
        Report "start build=$([Environment]::OSVersion.Version.Build)"
        New-Item -Type Directory -Path $state | Out-Null
        Copy-Item $PSCommandPath "$state\probe.ps1"
        $stage = 'schedule'
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File $state\probe.ps1"
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
        Register-ScheduledTask -TaskName RebootTest -Action $action -Trigger $trigger -RunLevel Highest -User $env:USERNAME | Out-Null
        $stage = 'install'
        Report 'install'
        Copy-Item "$PSScriptRoot\diagnostic.exe" "$state\diagnostic.exe"
        Start-Process "$state\diagnostic.exe" -ArgumentList '--silent-install'
        $round = 0
    } else {
        $round = [int](Get-Content "$state\round")
        if ($lastBoot -le [long](Get-Content "$state\lastboot")) { throw 'no reboot' }
    }
    $stage = 'service'
    Report "probe=$round stage=service"
    for ($i = 0; $i -lt 90; $i++) {
        if ((Get-Service RustDesk -ErrorAction SilentlyContinue).Status -eq 'Running') { break }
        Start-Sleep 2
    }
    if ($i -ge 90) { throw 'service not started' }
    $stage = 'identity'
    Report "probe=$round stage=identity"
    Start-Sleep -Seconds 15
    $id = ''
    for ($i = 0; $i -lt 4; $i++) {
        $output = & $exe --get-id | Out-String
        $id = [regex]::Match($output,'(?m)^\s*([0-9]{6,16})\s*$').Groups[1].Value
        if ($id) { break }
        Start-Sleep 3
    }
    $compare = 'unknown'
    if ($id) {
        if ($round -eq 0) { Set-Content "$state\first" $id }
        if (Test-Path "$state\first") {
            $compare = if ($id -eq (Get-Content "$state\first")) { 'same' } else { 'changed' }
        }
    }
    $stage = 'logs'
    Report "probe=$round stage=logs"
    $paths = @($data, 'C:\Windows\System32\config\systemprofile\AppData\Roaming\RustDesk', "$env:APPDATA\RustDesk")
    [string[]]$logs = foreach ($root in $paths) {
        foreach ($role in 'server','service') {
            Get-ChildItem "$root\log\$role\*.log" -ErrorAction SilentlyContinue |
                ForEach-Object { Get-Content -LiteralPath $_.FullName -ErrorAction SilentlyContinue }
        }
    }
    # Server logs rotate during long runs. Compare timestamped lines with the last sample.
    $history = "$state\previous-events.txt"
    $previous = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    if (Test-Path $history) {
        foreach ($line in [System.IO.File]::ReadAllLines($history)) { [void]$previous.Add($line) }
    }
    [string[]]$current = @($logs -match '\[MachineGuid\]|UUID_MISMATCH received|Latency of ')
    [System.IO.File]::WriteAllLines($history, $current)
    $logs = @($current | Where-Object { !$previous.Contains($_) })
    function Count-Events([string]$pattern) { return @($logs -match $pattern).Count }
    $confirmed = (Test-Path "$data\config\RustDesk.toml") -and
        (Select-String -Path "$data\config\RustDesk.toml" -Pattern '^key_confirmed\s*=\s*true' -Quiet)
    $started = Count-Events '\[MachineGuid\] process start role=server'
    $shutting = Count-Events '\[MachineGuid\] process start role=server .*session_ending=true'
    $ok = Count-Events '\[MachineGuid\] read ok .*empty=false'
    $primed = Count-Events '\[MachineGuid\] read ok .*empty=false caller=server_start'
    $blocked = Count-Events '\[MachineGuid\] skipping server startup during session shutdown after failed reads'
    $failed = Count-Events '\[MachineGuid\] read failed'
    $endingOK = Count-Events '\[MachineGuid\] read ok .*session_ending=true empty=false'
    $endingFailures = Count-Events '\[MachineGuid\] read failed .*session_ending=true'
    $error19 = Count-Events '\[MachineGuid\] read failed .*os_error=Some\(19\)'
    $empty = Count-Events '\[MachineGuid\] read ok .*empty=true'
    $fallback = Count-Events 'sent RegisterPk with uuid=public_key'
    $conflict = Count-Events 'UUID_MISMATCH received'
    $new = Count-Events 'ID is invalid, generating new one .*enc_id_present=true'
    $bad = Count-Events 'replacing unreadable enc_id'
    $replies = Count-Events 'Latency of .+:\s*[\d.]+ms'
    Report "boot=$round id=$compare confirmed=$confirmed responses=$replies starts=$started whileEnding=$shutting"
    Report "readsOK=$ok readFailures=$failed empty=$empty pkFallback=$fallback mismatch=$conflict regenerated=$new unreadable=$bad"
    Report "endingOK=$endingOK endingFailures=$endingFailures error19=$error19 primed=$primed blocked=$blocked"
    $shutdown = Count-Events '\[MachineGuid\] watch shutdown detected'
    $failures = Count-Events '\[MachineGuid\] watch read failed'
    $endingErrors = Count-Events 'watch read failed .*session_ending=true'
    $threadFailures = Count-Events '\[MachineGuid\] watch thread failed'
    $duplicate = @($logs -match 'watch (shutdown detected|read failed) pid=' |
        Group-Object { [regex]::Match($_, 'watch .+? pid=\d+').Value } |
        Where-Object { $_.Count -gt 1 }).Count
    Report "watch=$round shutdown=$shutdown failures=$failures duringShutdown=$endingErrors duplicate=$duplicate threadFailures=$threadFailures"
    # Keep the guest's UTC timestamps. Serial output arrives only after the next boot.
    Report "clock=$round event=boot at=$($bootTime.ToString('yyyyMMddHHmmssffffff'))"
    if ($round -gt 0) {
        foreach ($eventId in 1074,13,12) {
            $provider = if ($eventId -eq 1074) { 'User32' } else { 'Microsoft-Windows-Kernel-General' }
            $record = Get-WinEvent -FilterHashtable @{LogName='System';ProviderName=$provider;Id=$eventId} -MaxEvents 1 -ErrorAction SilentlyContinue
            if ($record) { Report "clock=$round event=$eventId at=$($record.TimeCreated.ToString('yyyyMMddHHmmssffffff'))" }
        }
    }
    foreach ($line in ($logs | Sort-Object)) {
        if ($line -notmatch '^\[([0-9-]+ [0-9:.]+) .*?\[MachineGuid\] (.+)$') { continue }
        $at = $Matches[1] -replace '\D',''
        $msg = $Matches[2]
        $prefix = "timeline=$round at=$at"
        if ($msg -match '^process start role=(server|service) pid=(\d+) session=Some\((\d+)\) uptime_ms=(\d+) session_ending=(true|false)') {
            Report "$prefix event=start role=$($Matches[1]) pid=$($Matches[2]) session=$($Matches[3]) uptime=$($Matches[4]) ending=$($Matches[5])"
        } elseif ($msg -match '^server restarted service_pid=(\d+) server_pid=(\d+) session=(\d+)') {
            Report "$prefix event=launch parent=$($Matches[1]) pid=$($Matches[2]) session=$($Matches[3])"
        } elseif ($msg -match '^watch state pid=(\d+) uptime_ms=(\d+) session_ending=(true|false)') {
            Report "$prefix event=state pid=$($Matches[1]) uptime=$($Matches[2]) ending=$($Matches[3])"
        } elseif ($msg -match '^watch shutdown detected pid=(\d+)') {
            Report "$prefix event=shutdown pid=$($Matches[1]) ending=true"
        } elseif ($msg -match '^watch read failed pid=(\d+) session_ending=(true|false) after=(true|false)') {
            $child,$ending,$after = $Matches[1],$Matches[2],$Matches[3]
            $err = if ($msg -match 'os error (\d+)') { $Matches[1] } elseif ($msg -match 'empty=true') { 'empty' } else { 'other' }
            Report "$prefix event=failed pid=$child ending=$ending after=$after error=$err"
        } elseif ($msg -match '^read (ok|failed) pid=(\d+) uptime_ms=(\d+) session_ending=(true|false).*caller=server_start') {
            Report "$prefix event=initial result=$($Matches[1]) pid=$($Matches[2]) uptime=$($Matches[3]) ending=$($Matches[4])"
        }
    }
    if ($round -eq 0 -and ($compare -ne 'same' -or !$primed)) { throw 'missing baseline' }
    if ($round -ge REBOOTS) {
        if (Test-Path "$PSScriptRoot\service.ps1") {
            $stage = 'service-test'
            . "$PSScriptRoot\service.ps1"
        }
        Report 'COMPLETE'
    } else {
        $stage = 'restart'
        Set-Content "$state\lastboot" $lastBoot
        Set-Content "$state\round" ($round + 1)
        # Vary the start of shutdown to sample both wall-clock parities.
        while ((Get-Date).Second % 2 -ne $round % 2) { Start-Sleep -Milliseconds 50 }
        Report "clock=$($round+1) event=request at=$((Get-Date).ToString('yyyyMMddHHmmssffffff'))"
        shutdown.exe /r /f /t 0
        if ($LASTEXITCODE -ne 0) { throw 'restart request failed' }
    }
} catch {
    Report "FAIL stage=$stage line=$($_.InvocationInfo.ScriptLineNumber) type=$($_.Exception.GetType().Name)"
} finally {
    $port.Close()
}
