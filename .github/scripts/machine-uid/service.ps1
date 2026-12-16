# Sourced by the disposable guest's probe after the initial registration.
function Get-ServiceChild {
    Get-CimInstance Win32_Process -Filter "Name='rustdesk.exe' AND ParentProcessId=$servicePid" |
        Where-Object { $_.ExecutablePath -eq $exe -and $_.CommandLine -match '\s--server\s*$' }
}

$servicePid = (Get-CimInstance Win32_Service -Filter "Name='RustDesk' AND State='Running'").ProcessId
if (!$servicePid -or !$confirmed) { throw 'missing registered service' }
foreach ($trial in 1..3) {
    $stage = 'identify-child'
    $old = @(Get-ServiceChild)
    if ($old.Count -ne 1) { throw 'ambiguous or missing server' }
    $stage = 'simulate-exit'
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $result = Invoke-CimMethod -InputObject $old[0] -MethodName Terminate -Arguments @{Reason=[uint32]0}
    if ($result.ReturnValue -ne 0) { throw 'could not end guest test process' }
    $stage = 'wait-for-child'
    do {
        Start-Sleep -Milliseconds 100
        $new = @(Get-ServiceChild | Where-Object { $_.ProcessId -ne $old[0].ProcessId })
    } while (!$new.Count -and $watch.ElapsedMilliseconds -lt 15000)
    $watch.Stop()
    if ($new.Count -ne 1) { throw 'no replacement from same service' }
    $childPid = $new[0].ProcessId
    Start-Sleep -Seconds 5
    $stage = 'verify-restart'
    $message = "server restarted service_pid=$servicePid server_pid=$childPid .*previous_exit=Some\(0\)"
    $restarted = foreach ($root in $paths) {
        Get-ChildItem "$root\log\service\*.log" -ErrorAction SilentlyContinue |
            Select-String -Pattern $message -List
    }
    $same = [regex]::Match((& $exe --get-id | Out-String),'(?m)^\s*([0-9]{6,16})\s*$').Groups[1].Value -eq $id
    $alive = (Get-ServiceChild).ProcessId -eq $childPid
    Report "trial=$trial sameService=True newChild=True observedMs=$($watch.ElapsedMilliseconds) exitZero=$([bool]$restarted) alive=$alive sameID=$same"
    if (!$restarted -or !$alive -or !$same) { throw 'unexpected restart result' }
}
