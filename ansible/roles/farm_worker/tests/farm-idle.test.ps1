# When the idle switch lends the PC out, and above all when it does not.
#   docker run --rm -v "$PWD/ansible/roles:/r:ro" mcr.microsoft.com/powershell pwsh /r/farm_worker/tests/farm-idle.test.ps1
. "$PSScriptRoot/../files/farm-idle.ps1" -LoadOnly
$limits = @{ IdleSeconds = 900; BusyGpu = 20; BusyCpu = 30; BusyVideo = 1 }
$script:bad = 0
function Check($Name, $Change, $Want) {
    $now = @{ IdleSeconds = 1000; Locked = $false; FullScreen = $false; Gpu = 3; Video = 0; Cpu = 5; Program = '' }
    foreach ($k in $Change.Keys) { $now[$k] = $Change[$k] }
    $got = Get-InUseReason $now $limits
    if ($got -like $Want) { "ok   $Name" } else { "FAIL ${Name}: '$got', wanted '$Want'"; $script:bad++ }
}
Check 'nobody here' @{} ''
Check 'a key a moment ago' @{ IdleSeconds = 3 } 'touched*'
Check 'one second short' @{ IdleSeconds = 899 } 'touched*'
Check 'a game left on screen' @{ FullScreen = $true } '*fills the screen'
Check 'a game in a window' @{ Gpu = 60 } 'graphics card*'
Check 'a film in a window' @{ Video = 4 } 'a video*'
Check 'a render left running' @{ Cpu = 95 } 'processor*'
Check 'Minecraft left behind other windows' @{ Program = 'javaw' } 'javaw is running'
Check 'locked with Minecraft running' @{ Locked = $true; IdleSeconds = 60; Program = 'javaw' } 'javaw*'
Check 'no answer from the graphics card' @{ Gpu = $null; Video = $null } '*does not answer'
Check 'locked a minute ago' @{ Locked = $true; IdleSeconds = 60 } ''
Check 'locked this second' @{ Locked = $true; IdleSeconds = 1 } 'just locked'
Check 'locked with a render running' @{ Locked = $true; IdleSeconds = 60; Cpu = 95 } 'processor*'
function Same($Name, $Got, $Want) { if ("$Got" -eq "$Want") { "ok   $Name" } else { "FAIL ${Name}: '$Got', wanted '$Want'"; $script:bad++ } }
Same 'nvidia-smi answers' (ConvertFrom-NvidiaSmi '12, 3').Gpu 12
Same 'nvidia-smi decodes' (ConvertFrom-NvidiaSmi '12, 3').Video 3
Same 'nvidia-smi complains' $null (ConvertFrom-NvidiaSmi 'NVIDIA-SMI has failed').Gpu
Same 'first retry' (Get-RetryDelay 1) 60
Same 'third retry' (Get-RetryDelay 3) 240
Same 'retries stop growing' (Get-RetryDelay 40) 3840
exit $script:bad
