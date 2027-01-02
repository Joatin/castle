# Managed by Ansible (castle, roles/farm_worker).
# Lends this PC to knight's build farm while nobody uses it. Runs in the owner's
# session from logon, without admin rights, and works by itself from then on.
#
# Starts the worker when all of it is true, twice in a row:
#   - no keyboard, mouse or gamepad for IdleMinutes, or the screen is locked
#   - nothing fills the screen (a game, a film, a presentation)
#   - none of the named programs (Minecraft's Java) holds much memory
#   - the graphics card and the processor are nearly idle, and no video is decoding
# Stops it within a second or two of the first key, mouse or gamepad movement.
# The log, and the only place this says what it did: %LOCALAPPDATA%\castle\farm.log
param(
    [string]$Settings = "$PSScriptRoot\settings.json",
    [switch]$LoadOnly   # the tests read the functions and run nothing
)
$ErrorActionPreference = 'Stop'

# The whole decision, apart from Windows so that it can be tested anywhere.
# Returns why the PC counts as in use, or '' when the farm may have it.
function Get-InUseReason($Now, $Limits) {
    if ($Now.Locked) {
        # The hand that locked it is still on the keyboard.
        if ($Now.IdleSeconds -lt 10) { return 'just locked' }
    } else {
        if ($Now.IdleSeconds -lt $Limits.IdleSeconds) { return "touched $([int]$Now.IdleSeconds) s ago" }
        if ($Now.FullScreen) { return 'something fills the screen' }
    }
    if ($Now.Program) { return "$($Now.Program) is running" }
    # No answer from the graphics card is no proof that it is idle.
    if ($null -eq $Now.Gpu) { return 'the graphics card does not answer' }
    if ($Now.Gpu -ge $Limits.BusyGpu) { return "graphics card at $($Now.Gpu) %" }
    if ($Now.Video -ge $Limits.BusyVideo) { return "a video is playing ($($Now.Video) %)" }
    if ($Now.Cpu -ge $Limits.BusyCpu) { return "processor at $($Now.Cpu) %" }
    return ''
}

# nvidia-smi's "12, 0" -> Gpu 12, Video 0; anything else -> nulls.
function ConvertFrom-NvidiaSmi([string]$Line) {
    if ($Line -match '^\s*(\d+)\s*,\s*(\d+)\s*$') { return @{ Gpu = [int]$Matches[1]; Video = [int]$Matches[2] } }
    return @{ Gpu = $null; Video = $null }
}

# A worker that dies young is tried again later and later, up to about an hour.
function Get-RetryDelay([int]$Failures) {
    return 60 * [int][Math]::Pow(2, [Math]::Max(0, [Math]::Min($Failures, 7) - 1))
}

if ($LoadOnly) { return }

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class CastleInput {
    [StructLayout(LayoutKind.Sequential)] struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
    [StructLayout(LayoutKind.Sequential)] struct XINPUT_STATE {
        public uint packet; public ushort buttons; public byte lt, rt; public short lx, ly, rx, ry; }
    [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO info);
    [DllImport("kernel32.dll")] static extern uint GetTickCount();
    [DllImport("shell32.dll")] static extern int SHQueryUserNotificationState(out int state);
    [DllImport("xinput1_4.dll")] static extern uint XInputGetState(uint index, out XINPUT_STATE state);
    static uint[] packets = new uint[4];
    static bool[] seen = new bool[4];
    static uint padTick = GetTickCount();

    // Seconds since the last key, mouse or gamepad movement. Windows does not
    // count gamepads; their packet number changes when anything on them does.
    public static double IdleSeconds() {
        for (uint i = 0; i < 4; i++) {
            XINPUT_STATE s;
            bool there = false;
            try { there = XInputGetState(i, out s) == 0; } catch (DllNotFoundException) { break; }
            if (there && (!seen[i] || s.packet != packets[i])) { padTick = GetTickCount(); packets[i] = s.packet; }
            seen[i] = there;
        }
        LASTINPUTINFO info = new LASTINPUTINFO();
        info.cbSize = (uint)Marshal.SizeOf(info);
        if (!GetLastInputInfo(ref info)) return 0;
        uint now = GetTickCount();  // unsigned: right across its wrap at 49.7 days
        return Math.Min(unchecked(now - info.dwTime), unchecked(now - padTick)) / 1000.0;
    }
    // 1: locked or screen saver. 2, 3, 4: full screen, Direct3D full screen, presentation.
    public static int ScreenState() { int s; return SHQueryUserNotificationState(out s) == 0 ? s : 5; }
}
'@

$cfg = Get-Content -Raw $Settings | ConvertFrom-Json
$limits = @{ IdleSeconds = 60 * $cfg.idle_minutes; BusyGpu = $cfg.busy_gpu; BusyCpu = $cfg.busy_cpu; BusyVideo = $cfg.busy_video }
$logDir = Join-Path $env:LOCALAPPDATA 'castle'
$null = New-Item -ItemType Directory -Force $logDir
$log = Join-Path $logDir 'farm.log'
$workerLog = Join-Path $logDir 'worker.log'

function Write-Log([string]$Text) {
    if ((Test-Path $log) -and (Get-Item $log).Length -gt 1MB) { Move-Item -Force $log "$log.old" }
    Add-Content -Path $log -Encoding UTF8 -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $Text"
}

function Get-Now {
    $now = @{ IdleSeconds = [CastleInput]::IdleSeconds(); Gpu = $null; Video = $null; Cpu = 0; Program = '' }
    $state = [CastleInput]::ScreenState()
    $now.Locked = $state -eq 1
    $now.FullScreen = $state -in 2, 3, 4
    # The slow questions only when the quick ones leave it open.
    if ($now.Locked -or ($now.IdleSeconds -ge $limits.IdleSeconds -and -not $now.FullScreen)) {
        $big = Get-Process -Name $cfg.busy_programs -ErrorAction SilentlyContinue |
            Where-Object { $_.WorkingSet64 -ge $cfg.busy_program_gb * 1GB } | Select-Object -First 1
        if ($big) { $now.Program = $big.ProcessName }
        try {
            $line = & "$env:SystemRoot\System32\nvidia-smi.exe" --query-gpu=utilization.gpu,utilization.decoder --format=csv,noheader,nounits | Select-Object -First 1
            $gpu = ConvertFrom-NvidiaSmi $line
            $now.Gpu = $gpu.Gpu; $now.Video = $gpu.Video
        } catch { $now.Gpu = $null }
        $now.Cpu = [int](Get-CimInstance Win32_Processor | Measure-Object LoadPercentage -Average).Average
    }
    return $now
}

function Start-Worker {
    Start-Process -FilePath "$env:SystemRoot\System32\wsl.exe" -WindowStyle Hidden -PassThru `
        -ArgumentList '-d', $cfg.distro, '-u', 'nobody', '--cd', '/', '--exec', '/usr/local/bin/farm-start' `
        -RedirectStandardOutput $workerLog -RedirectStandardError "$workerLog.err"
}

function Stop-Worker {
    # Kill first, then end the distribution: the killed worker's connection closes,
    # and knight sends its unfinished actions out again at once. Ended outright,
    # knight would only miss it after half a minute. Windows PowerShell turns what a
    # program writes to stderr into an error, and there is nothing to do about one here.
    $ErrorActionPreference = 'Continue'
    & "$env:SystemRoot\System32\wsl.exe" -d $cfg.distro -u root --cd / --exec /bin/sh -c 'kill -KILL -1' 2>&1 | Out-Null
    Start-Sleep -Milliseconds 300
    & "$env:SystemRoot\System32\wsl.exe" --terminate $cfg.distro 2>&1 | Out-Null
}

# One switch at a time: ending its task may leave an earlier one running.
Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" |
    Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -like '*farm-idle.ps1*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Write-Log 'watching'
Stop-Worker   # one left by an earlier run of this script
$failures = 0
$free = 0
$said = ''
while ($true) {
    try {
        $why = Get-InUseReason (Get-Now) $limits
        # What holds it back although nobody is here, once per kind.
        $kind = $why -replace '[\d(].*$', ''
        if ($why -and $why -notmatch '^(touched|just locked)' -and $kind -ne $said) { Write-Log "nobody here, but $why"; $said = $kind }
        if ($why) { $free = 0; Start-Sleep -Seconds 10; continue }
        $free++
        if ($free -lt 2) { Start-Sleep -Seconds 5; continue }

        $free = 0
        $said = ''
        $began = Get-Date
        $wasLocked = [CastleInput]::ScreenState() -eq 1
        $worker = Start-Worker
        Write-Log 'free: the farm has it'
        $stopped = ''
        while (-not $worker.HasExited) {
            Start-Sleep -Milliseconds 1000
            if ([CastleInput]::IdleSeconds() -lt 2) { $stopped = 'someone is here'; break }
            if ($wasLocked -and [CastleInput]::ScreenState() -ne 1) { $stopped = 'unlocked'; break }
        }
        Stop-Worker
        $minutes = [int]((Get-Date) - $began).TotalMinutes
        if ($stopped) {
            $failures = 0
            Write-Log "${stopped}: given back after $minutes min"
        } else {
            if ($minutes -ge 10) { $failures = 1 } else { $failures++ }
            $wait = Get-RetryDelay $failures
            Write-Log "the worker ended by itself after $minutes min (see worker.log); next try in $wait s"
            Start-Sleep -Seconds $wait
        }
    } catch {
        Write-Log "error: $_"
        try { Stop-Worker } catch { Write-Log "could not stop: $_" }
        Start-Sleep -Seconds 60
    }
}
