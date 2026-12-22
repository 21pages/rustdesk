$ErrorActionPreference = 'Stop'
$port = New-Object System.IO.Ports.SerialPort 'COM1',115200,None,8,One
$port.Open()
function Report([string]$line) { $port.WriteLine("RD $line") }
$stage = 'prepare'
try {
    $state = 'C:\HbbUid'
    $boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.Ticks
    if (!(Test-Path $state)) {
        Report "start build=$([Environment]::OSVersion.Version.Build)"
        New-Item -Type Directory -Path "$state\data" -Force | Out-Null
        Copy-Item $PSCommandPath "$state\probe.ps1"
        Copy-Item "$PSScriptRoot\verify.exe" "$state\verify.exe"
        $stage = 'schedule'
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File $state\probe.ps1"
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
        Register-ScheduledTask -TaskName RebootTest -Action $action -Trigger $trigger -RunLevel Highest -User $env:USERNAME | Out-Null
        $stage = 'compile'
        # Run in session 0 so interactive logoff doesn't end the measurements.
        # The host neither registers for shutdown nor blocks it.
        $source = @'
using System;
using System.Diagnostics;
using System.IO;
using System.ServiceProcess;

public class ProbeHost : ServiceBase {
    public ProbeHost() {
        ServiceName = "HbbUidCheck";
        CanShutdown = false;
        AutoLog = false;
    }

    protected override void OnStart(string[] args) {
        string dir = AppDomain.CurrentDomain.BaseDirectory;
        foreach (var mode in new [] { "cold", "warm" }) {
            var psi = new ProcessStartInfo(Path.Combine(dir, "verify.exe"),
                "watch-" + mode + " " + Path.Combine(dir, "data", mode + ".txt"));
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            Process.Start(psi);
        }
    }

    public static void Main() { ServiceBase.Run(new ProbeHost()); }
}
'@
        Add-Type -TypeDefinition $source -Language CSharp -ReferencedAssemblies 'System.dll','System.ServiceProcess.dll' -OutputType WindowsApplication -OutputAssembly "$state\ProbeHost.exe"
        $stage = 'install'
        icacls.exe "$state\data" /grant '*S-1-5-19:(OI)(CI)M' | Out-Null
        if ($LASTEXITCODE) { throw 'Output permissions failed' }
        sc.exe create HbbUidCheck binPath= "$state\ProbeHost.exe" start= demand obj= 'NT AUTHORITY\LocalService' | Out-Null
        if ($LASTEXITCODE) { throw 'Test service setup failed' }
        $round = 0
    } else {
        $stage = 'checkboot'
        $round = [int](Get-Content "$state\round")
        $prevBoot = [long](Get-Content "$state\lastboot")
        if ($boot -le $prevBoot) { throw 'No restart' }
        $event = Get-WinEvent -FilterHashtable @{ LogName='System'; Id=1074 } -MaxEvents 1
        if ($event.TimeCreated.Ticks -le $prevBoot -or $event.TimeCreated.Ticks -ge $boot) { throw 'No matching restart event' }
        Report "restart=$round event=1074"
        foreach ($mode in 'cold','warm') {
            $path = "$state\data\$mode.txt"
            $line = Get-Content $path | Where-Object { $_ -match '^raw=\d+ returned=\d+ cached=(true|false) same=(true|false) passed=(true|false) elapsedMs=\d+$' } | Select-Object -First 1
            if ($line) { Report "result=$round mode=$mode $line" }
            else { Report "missing=$round mode=$mode" }
            if ($mode -eq 'cold') {
                Get-Content $path | Where-Object { $_ -match '^guard=[a-z0-9]+ sinceMs=\d+$' } |
                    ForEach-Object { Report "startup=$round $_" }
            }
            Remove-Item $path
        }
    }
    Report "boot=$round ticks=$boot"
    if ($round -eq REBOOTS) {
        Unregister-ScheduledTask -TaskName RebootTest -Confirm:$false
        sc.exe delete HbbUidCheck | Out-Null
        Report 'COMPLETE'
    } else {
        $stage = 'arm'
        Start-Service HbbUidCheck
        foreach ($mode in 'cold','warm') {
            $path = "$state\data\$mode.txt"
            for ($i = 0; $i -lt 60; $i++) {
                $ready = Get-Content $path -ErrorAction SilentlyContinue | Where-Object { $_ -match '^ready pid=\d+ warm=(true|false)$' }
                if ($ready) { break }
                Start-Sleep -Milliseconds 250
            }
            if (!$ready) { throw 'No ready marker' }
            Report "armed=$round mode=$mode $ready"
        }
        $stage = 'restart'
        Set-Content "$state\lastboot" $boot
        Set-Content "$state\round" ($round + 1)
        Start-Sleep -Seconds 3
        shutdown.exe /r /t 0
        if ($LASTEXITCODE) { throw 'Restart request failed' }
    }
} catch {
    Report "FAIL stage=$stage line=$($_.InvocationInfo.ScriptLineNumber) type=$($_.Exception.GetType().Name)"
} finally {
    $port.Close()
}
