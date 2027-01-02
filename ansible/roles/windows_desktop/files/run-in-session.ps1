# Managed by Ansible (castle, roles/windows_desktop).
# Runs a script on this PC in the session its owner is logged in to, with admin
# rights, and hands back what it printed. winget and WSL belong to a logged-in
# user and are unreliable from SSH, which has a session without a desktop.
param([string]$Script, [hashtable]$Arguments = @{}, [int]$TimeoutMinutes = 30)
$ErrorActionPreference = 'Stop'
$me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$there = (Get-CimInstance Win32_ComputerSystem).UserName
if ($there -ne $me) { throw "Log in to Windows as $me on the PC itself and run this again (logged in now: '$there')." }

$dir = Join-Path $env:ProgramFiles 'castle\jobs'   # only an administrator writes here
$null = New-Item -ItemType Directory -Force $dir
$id = [guid]::NewGuid().ToString('N')
$job = Join-Path $dir "$id.ps1"
$argsFile = Join-Path $dir "$id.args.json"
$out = Join-Path $dir "$id.out.json"
$Arguments | ConvertTo-Json | Set-Content -Encoding UTF8 $argsFile
@'
param($Script, $ArgsFile, $Out)
$given = @{}
(Get-Content -Raw $ArgsFile | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $given[$_.Name] = $_.Value }
$result = @{ ok = $true; output = @(); error = '' }
try { $result.output = @(& $Script @given | ForEach-Object { "$_" }) } catch { $result.ok = $false; $result.error = "$_" }
$result | ConvertTo-Json | Set-Content -Encoding UTF8 "$Out.part"
Move-Item -Force "$Out.part" $Out
'@ | Set-Content -Encoding UTF8 $job

$name = "job-$id"
try {
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Minimized -File `"$job`" -Script `"$Script`" -ArgsFile `"$argsFile`" -Out `"$out`""
    $who = New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Highest
    $how = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes $TimeoutMinutes) -AllowStartIfOnBatteries
    $null = Register-ScheduledTask -TaskPath '\castle\' -TaskName $name -Action $action -Principal $who -Settings $how
    Start-ScheduledTask -TaskPath '\castle\' -TaskName $name
    $until = (Get-Date).AddMinutes($TimeoutMinutes)
    $started = Get-Date
    while (-not (Test-Path $out)) {
        if ((Get-Date) -gt $until) { throw "$Script did not finish in $TimeoutMinutes minutes" }
        $state = (Get-ScheduledTask -TaskPath '\castle\' -TaskName $name).State
        if ($state -eq 'Ready' -and (Get-Date) -gt $started.AddSeconds(20)) {
            Start-Sleep -Seconds 1
            if (-not (Test-Path $out)) { throw "$Script ended without an answer" }
        }
        Start-Sleep -Milliseconds 500
    }
    $result = Get-Content -Raw $out | ConvertFrom-Json
    if (-not $result.ok) { throw $result.error }
    $Ansible.Changed = [bool]($result.output | Where-Object { $_ -match '^changed' })
    $result.output
} finally {
    Unregister-ScheduledTask -TaskPath '\castle\' -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item -Force -ErrorAction SilentlyContinue $job, $argsFile, $out
}
