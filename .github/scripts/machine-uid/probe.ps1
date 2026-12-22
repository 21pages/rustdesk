$ErrorActionPreference = 'Stop'
$probeStart = Get-Date
$port = New-Object System.IO.Ports.SerialPort 'COM1',115200,None,8,One
$port.Open()
function Report([string]$line) {
    $port.WriteLine("RD $line")
}
$stage = 'initialize'
try {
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
    if ($round -gt 0) {
        Report "clock=$round event=logonProbe at=$($probeStart.ToString('yyyyMMddHHmmssffffff'))"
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
    # Avoid launching an extra client during the shutdown experiment.
    $servicePid = (Get-CimInstance Win32_Service -Filter "Name='RustDesk' AND State='Running'").ProcessId
    $servers = @(Get-CimInstance Win32_Process -Filter "Name='rustdesk.exe' AND ParentProcessId=$servicePid" |
        Where-Object { $_.CommandLine -match '\s--server\s*$' })
    Report "live=$round servicePid=$servicePid servers=$($servers.Count)"
    $serverPid = if ($servers.Count -eq 1) { $servers[0].ProcessId } else { 0 }
    $stored = Select-String -Path "$data\config\RustDesk.toml" -Pattern '^enc_id\s*=' -ErrorAction SilentlyContinue | Select-Object -First 1
    $compare = 'unknown'
    if ($stored -and $stored.Line -match '=\s*["''][^"'']+') {
        if ($round -eq 0) { Set-Content "$state\first" $stored.Line }
        $compare = if ($stored.Line -ceq (Get-Content "$state\first")) { 'same' } else { 'changed' }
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
    [string[]]$current = @($logs -match '\[MachineGuid\]|UUID_MISMATCH received|Latency of |Got service control event: Shutdown|close received|start --server with user')
    [System.IO.File]::WriteAllLines($history, $current)
    $logs = @($current | Where-Object { !$previous.Contains($_) })
    function Count-Events([string]$pattern) { return @($logs -match $pattern).Count }
    $confirmed = (Test-Path "$data\config\RustDesk.toml") -and
        (Select-String -Path "$data\config\RustDesk.toml" -Pattern '^key_confirmed\s*=\s*true' -Quiet)
    $started = Count-Events '\[MachineGuid\] process start role=server'
    $shutting = Count-Events '\[MachineGuid\] process start role=server .*session_ending=true'
    $ok = Count-Events '\[MachineGuid\] read ok .*empty=false'
    $primed = Count-Events '\[MachineGuid\] read ok .*empty=false caller=server_start'
    $blocked = Count-Events '\[MachineGuid\] skipping server startup'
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
    Report "boot=$round encId=$compare confirmed=$confirmed responses=$replies starts=$started whileEnding=$shutting"
    Report "readsOK=$ok readFailures=$failed empty=$empty pkFallback=$fallback mismatch=$conflict regenerated=$new unreadable=$bad round=$round"
    Report "endingOK=$endingOK endingFailures=$endingFailures error19=$error19 primed=$primed blocked=$blocked"
    $serviceStarted = [int]([bool]($logs -match "process start role=service pid=$servicePid "))
    $serverStarted = [int]([bool]($logs -match "process start role=server pid=$serverPid "))
    $serverLocal = [int]([bool]($logs -match "read ok pid=$serverPid .*empty=false caller=server_start"))
    $entered = [int]([bool]($logs -match 'start --server with user'))
    $serviceFailed = Count-Events 'service could not cache MachineGuid'
    $inherited = Count-Events 'using service cache after failed local read'
    $restartCount = Count-Events 'server restarted service_pid='
    Report "path=$round pid=$serverPid serviceStart=$serviceStarted serverStart=$serverStarted localRead=$serverLocal entered=$entered"
    Report "source=$round inherited=$inherited serviceFailed=$serviceFailed relaunched=$restartCount"
    $shutdown = Count-Events 'Got service control event: Shutdown'
    $closed = Count-Events 'close received'
    $wait19 = Count-Events 'delaying server startup .*write_protected=true'
    Report "service=$round shutdown=$shutdown close=$closed wait19=$wait19"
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
        if ($line -match '^\[([0-9-]+ [0-9:.]+) .*?(Got service control event: Shutdown|close received)') {
            $at = $Matches[1] -replace '\D',''
            $event = if ($line -match 'close received') { 'close' } else { 'shutdown' }
            Report "timeline=$round at=$at event=$event"
            continue
        }
        if ($line -match '^\[([0-9-]+ [0-9:.]+) .*?start --server with user') {
            $at = $Matches[1] -replace '\D',''
            Report "timeline=$round at=$at event=entered"
            continue
        }
        if ($line -notmatch '^\[([0-9-]+ [0-9:.]+) .*?\[MachineGuid\] (.+)$') { continue }
        $at = $Matches[1] -replace '\D',''
        $msg = $Matches[2]
        $prefix = "timeline=$round at=$at"
        if ($msg -match '^process start role=(server|service) pid=(\d+) session=Some\((\d+)\) uptime_ms=(\d+) session_ending=(true|false)') {
            Report "$prefix event=start role=$($Matches[1]) pid=$($Matches[2]) session=$($Matches[3]) uptime=$($Matches[4]) ending=$($Matches[5])"
        } elseif ($msg -match '^server restarted service_pid=(\d+) server_pid=(\d+) session=(\d+)') {
            Report "$prefix event=launch parent=$($Matches[1]) pid=$($Matches[2]) session=$($Matches[3])"
        } elseif ($msg -match '^delaying server startup for (\d+)s pid=(\d+) session_ending=(true|false) write_protected=(true|false)') {
            Report "$prefix event=delay pid=$($Matches[2]) ending=$($Matches[3]) protected=$($Matches[4]) seconds=$($Matches[1])"
        } elseif ($msg -match '^using service cache after failed local read') {
            Report "$prefix event=inherited"
        } elseif ($msg -match '^skipping server startup') {
            Report "$prefix event=skip"
        } elseif ($msg -match '^read (ok|failed) pid=(\d+) uptime_ms=(\d+) session_ending=(true|false).*caller=server_start') {
            $details = "result=$($Matches[1]) pid=$($Matches[2]) uptime=$($Matches[3]) ending=$($Matches[4])"
            $errorCode = if ($msg -match 'os_error=Some\((\d+)\)') { $Matches[1] } elseif ($msg -match 'empty=true') { 'empty' } else { 'none' }
            Report "$prefix event=initial $details error=$errorCode"
        } elseif ($msg -match '^read failed pid=(\d+).*fallback=public_key') {
            Report "$prefix event=fallback pid=$($Matches[1])"
        }
    }
    if ($round -eq 0 -and ($compare -ne 'same' -or !$primed)) { throw 'missing baseline' }
    if ($round -ge REBOOTS) {
        Report 'COMPLETE'
    } else {
        $stage = 'restart'
        Set-Content "$state\lastboot" $lastBoot
        Set-Content "$state\round" ($round + 1)
        Report "clock=$($round+1) event=request at=$((Get-Date).ToString('yyyyMMddHHmmssffffff'))"
        shutdown.exe /r /f /t 0
        if ($LASTEXITCODE -ne 0) { throw 'restart request failed' }
    }
} catch {
    Report "FAIL stage=$stage line=$($_.InvocationInfo.ScriptLineNumber) type=$($_.Exception.GetType().Name)"
} finally {
    $port.Close()
}
