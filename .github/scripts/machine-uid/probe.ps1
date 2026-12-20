$ErrorActionPreference = 'Stop'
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
    $control = "$state\serviceOnly"
    if ($round -gt 0) {
        $mode = if (Test-Path $control) { 'serviceOnly' } else { 'combined' }
        Report "group=$round mode=$mode"
        if (Test-Path $control) { Remove-Item $control }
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
    $stored = Select-String -Path "$data\config\RustDesk.toml" -Pattern '^enc_id\s*=' -ErrorAction SilentlyContinue | Select-Object -First 1
    $compare = 'unknown'
    if ($stored) {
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
    [string[]]$current = @($logs -match '\[MachineGuid\]|UUID_MISMATCH received|Latency of |Got service control event: Shutdown|close received')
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
    Report "readsOK=$ok readFailures=$failed empty=$empty pkFallback=$fallback mismatch=$conflict regenerated=$new unreadable=$bad"
    Report "endingOK=$endingOK endingFailures=$endingFailures error19=$error19 primed=$primed blocked=$blocked"
    $shutdown = Count-Events 'Got service control event: Shutdown'
    $closed = Count-Events 'close received'
    $deferred = Count-Events 'deferring server restart for 3s'
    $byService = Count-Events 'deferring server restart .*service_ending=true'
    $byChild = Count-Events 'deferring server restart .*previous_exit=1115'
    Report "defer=$round total=$deferred serviceFlag=$byService childExit=$byChild"
    $waitEnding = Count-Events 'delaying server startup .*session_ending=true'
    $wait19 = Count-Events 'delaying server startup .*write_protected=true'
    Report "service=$round shutdown=$shutdown close=$closed waitEnding=$waitEnding wait19=$wait19"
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
        if ($line -notmatch '^\[([0-9-]+ [0-9:.]+) .*?\[MachineGuid\] (.+)$') { continue }
        $at = $Matches[1] -replace '\D',''
        $msg = $Matches[2]
        $prefix = "timeline=$round at=$at"
        if ($msg -match '^probe (actor=\d+ step=[a-zA-Z0-9 =_-]+)') {
            Report "trace=$round at=$at $($Matches[1])"
        } elseif ($msg -match '^process start role=(server|service) pid=(\d+) session=Some\((\d+)\) uptime_ms=(\d+) session_ending=(true|false)') {
            Report "$prefix event=start role=$($Matches[1]) pid=$($Matches[2]) session=$($Matches[3]) uptime=$($Matches[4]) ending=$($Matches[5])"
        } elseif ($msg -match '^server restarted service_pid=(\d+) server_pid=(\d+) session=(\d+)') {
            Report "$prefix event=launch parent=$($Matches[1]) pid=$($Matches[2]) session=$($Matches[3])"
        } elseif ($msg -match '^deferring server restart for 3s service_ending=(true|false) previous_exit=(\d+)') {
            Report "$prefix event=defer ending=$($Matches[1]) exit=$($Matches[2])"
        } elseif ($msg -match '^delaying server startup for 3s pid=(\d+) session_ending=(true|false) write_protected=(true|false)') {
            Report "$prefix event=delay pid=$($Matches[1]) ending=$($Matches[2]) protected=$($Matches[3])"
        } elseif ($msg -match '^skipping server startup') {
            Report "$prefix event=skip"
        } elseif ($msg -match '^read (ok|failed) pid=(\d+) uptime_ms=(\d+) session_ending=(true|false).*caller=server_start') {
            Report "$prefix event=initial result=$($Matches[1]) pid=$($Matches[2]) uptime=$($Matches[3]) ending=$($Matches[4])"
        }
    }
    if ($round -eq 0 -and ($compare -ne 'same' -or !$primed)) { throw 'missing baseline' }
    if ($round -ge REBOOTS) {
        # Do not mix injected failures with any real shutdown or reboot counts.
        $stage = 'fault'
        Report "probe=$round stage=fault"
        $conf = "$data\config\RustDesk.toml"
        $marker = "$state\inject19"
        $servicePid = (Get-CimInstance Win32_Service -Filter "Name='RustDesk' AND State='Running'").ProcessId
        function Get-Servers {
            Get-CimInstance Win32_Process -Filter "Name='rustdesk.exe' AND ParentProcessId=$servicePid" |
                Where-Object { $_.CommandLine -match '\s--server\s*$' }
        }
        function Get-ServerEvents {
            foreach ($root in $paths) {
                Get-ChildItem "$root\log\server\*.log" -ErrorAction SilentlyContinue |
                    ForEach-Object { Get-Content -LiteralPath $_.FullName -ErrorAction SilentlyContinue }
            }
        }
        $old = @(Get-Servers)
        if (!$servicePid -or $old.Count -ne 1 -or $compare -ne 'same') { throw 'missing baseline server' }
        $hash = (Get-FileHash $conf).Hash
        $baseline = @(Get-ServerEvents)
        # Only the startup preflight sees this fault. Leave the normal UUID path intact.
        $delayPattern = 'delaying server startup for 3s pid=(\d+) session_ending=false write_protected=true'
        $stage = 'fault-delay'
        try {
            New-Item -ItemType File -Path $marker | Out-Null
            $result = Invoke-CimMethod -InputObject $old[0] -MethodName Terminate -Arguments @{Reason=[uint32]0}
            if ($result.ReturnValue -ne 0) { throw 'could not end guest test process' }
            $unchanged = $false
            for ($i = 0; $i -lt 50; $i++) {
                Start-Sleep -Milliseconds 250
                $delta = @(Get-ServerEvents | Where-Object { $baseline -cnotcontains $_ })
                $delays = @($delta -match $delayPattern)
                $released = @($delta -match 'retry failed after ERROR_WRITE_PROTECT, allowing UUID fallback')
                if ($delays.Count -and !$released.Count) { $unchanged = (Get-FileHash $conf).Hash -eq $hash }
                if ($released.Count -and ($delta -match 'start --server with user')) { break }
            }
            Start-Sleep -Seconds 3
            $stage = 'fault-recovery'
            $delta = @(Get-ServerEvents | Where-Object { $baseline -cnotcontains $_ })
            $delays = @($delta -match $delayPattern)
            $released = @($delta -match 'retry failed after ERROR_WRITE_PROTECT, allowing UUID fallback')
            $started = @($delta -match 'process start role=server').Count
            $entered = @($delta -match 'start --server with user').Count
            $failed19 = @($delta -match 'read failed .*session_ending=false caller=server_start os_error=Some\(19\)').Count
            $blocked = @($delta -match 'skipping server startup|replacing unreadable enc_id|sent RegisterPk with uuid=public_key').Count
            foreach ($line in ($delta -match '\[MachineGuid\] probe ' | Sort-Object)) {
                if ($line -match '^\[([0-9-]+ [0-9:.]+) .*?\[MachineGuid\] probe (actor=\d+ step=[a-zA-Z0-9 =_-]+)') {
                    $at = $Matches[1] -replace '\D',''
                    Report "simulation=19 at=$at $($Matches[2])"
                }
            }
            Report "faultCounts delays=$($delays.Count) releases=$($released.Count) starts=$started entered=$entered error19=$failed19 blocked=$blocked"
            if ($delays.Count -ne 1 -or $released.Count -ne 1) { throw 'missing or repeated delay' }
            $waitingPid = [int][regex]::Match($delays[0],$delayPattern).Groups[1].Value
            $replacement = @(Get-Servers)
            $sameProcess = $replacement.Count -eq 1 -and $replacement[0].ProcessId -eq $waitingPid -and $waitingPid -ne $old[0].ProcessId
            $sameId = (Select-String -Path $conf -Pattern '^enc_id\s*=' | Select-Object -First 1).Line -ceq (Get-Content "$state\first")
            function Get-LogTime([string]$line) {
                $time = [regex]::Match($line,'^\[([0-9-]+ [0-9:.]+)').Groups[1].Value
                return [datetime]::Parse($time,[Globalization.CultureInfo]::InvariantCulture)
            }
            $elapsed = [math]::Round(((Get-LogTime $released[0]) - (Get-LogTime $delays[0])).TotalMilliseconds)
            $passed = $sameProcess -and $sameId -and $unchanged -and $started -eq 1 -and $entered -eq 1 -and $failed19 -gt 0 -and !$blocked -and $elapsed -ge 2950 -and $elapsed -lt 6000
            Report "fault pid=$waitingPid delayMs=$elapsed sameProcess=$sameProcess unchangedDuringWait=$unchanged sameId=$sameId passed=$passed"
            if (!$passed) { throw 'persistent preflight error caused a restart or unexpected write' }
        } finally {
            Remove-Item $marker -ErrorAction SilentlyContinue
        }
        # Simulate a child reporting shutdown while Windows keeps running.
        $stage = 'resume'
        function Get-ServiceEvents {
            foreach ($root in $paths) {
                Get-ChildItem "$root\log\service\*.log" -ErrorAction SilentlyContinue |
                    ForEach-Object { Get-Content -LiteralPath $_.FullName -ErrorAction SilentlyContinue }
            }
        }
        $forceService = "$state\forceService"
        foreach ($code in 1115,0) {
            $currentChild = @(Get-Servers)
            if ($currentChild.Count -ne 1) { throw 'missing child before resume test' }
            $oldPid = $currentChild[0].ProcessId
            $previousService = @(Get-ServiceEvents)
            if ($code -eq 0) { New-Item -ItemType File -Path $forceService | Out-Null }
            try {
                $result = Invoke-CimMethod -InputObject $currentChild[0] -MethodName Terminate -Arguments @{Reason=[uint32]$code}
                if ($result.ReturnValue -ne 0) { throw 'could not simulate shutdown exit in guest' }
                for ($i = 0; $i -lt 40; $i++) {
                    Start-Sleep -Milliseconds 250
                    $child = @(Get-Servers | Where-Object { $_.ProcessId -ne $oldPid })
                    if ($child.Count -eq 1) { break }
                }
                if ($child.Count -ne 1) { throw 'service did not resume' }
                Start-Sleep -Seconds 3
                $events = @(Get-ServiceEvents | Where-Object { $previousService -cnotcontains $_ })
                $check = @($events -match "step=check old=$oldPid code=$code ")
                $hold = @($events -match "step=defer old=$oldPid code=$code")
                $permit = @($events -match 'step=permit old=0 resumed=true')
                $launch = @($events -match "step=launch reason=watchdog new=$($child[0].ProcessId) ")
                Report "resumeCounts exit=$code checks=$($check.Count) deferred=$($hold.Count) permits=$($permit.Count) launched=$($launch.Count)"
                foreach ($line in ($events -match '\[MachineGuid\] probe ' | Sort-Object)) {
                    if ($line -match '^\[([0-9-]+ [0-9:.]+) .*?\[MachineGuid\] probe (actor=\d+ step=[a-zA-Z0-9 =_-]+)') {
                        $at = $Matches[1] -replace '\D',''
                        Report "simulation=$code at=$at $($Matches[2])"
                    }
                }
                if ($check.Count -ne 1 -or $hold.Count -ne 1 -or $permit.Count -ne 1 -or $launch.Count -ne 1) { throw 'missing or repeated service delay' }
                $waitMs = [math]::Round(((Get-LogTime $launch[0]) - (Get-LogTime $hold[0])).TotalMilliseconds)
                $alive = (Get-Servers).ProcessId -eq $child[0].ProcessId
                $sameId = (Select-String -Path $conf -Pattern '^enc_id\s*=' | Select-Object -First 1).Line -ceq (Get-Content "$state\first")
                Report "resume exit=$code waitMs=$waitMs alive=$alive sameId=$sameId"
                if ($waitMs -lt 2950 -or $waitMs -gt 6000 -or !$alive -or !$sameId) { throw 'unexpected relaunch result' }
            } finally {
                if (Test-Path $forceService) { Remove-Item $forceService }
            }
        }
        Report 'COMPLETE'
    } else {
        $stage = 'restart'
        # ABBA pairs offset wall-clock parity and use the same installation and identity.
        if (($round + 1) -in 2,3,6,7,10) { New-Item -ItemType File -Path $control | Out-Null }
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
