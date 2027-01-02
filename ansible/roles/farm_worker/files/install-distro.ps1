# Managed by Ansible (castle, roles/farm_worker). Runs in the owner's session.
# Puts the worker's image in place of the one that is there. Only its own
# distribution: any other on this PC is left alone.
param([string]$Distro, [string]$Image, [string]$DiskDir, [string]$Name)
# Not Stop: Windows PowerShell would take wsl.exe's first word on stderr for a
# failure. What matters is checked by exit code.
$ErrorActionPreference = 'Continue'
$env:WSL_UTF8 = '1'   # otherwise wsl.exe answers in UTF-16
$marker = Join-Path $DiskDir 'image.txt'
$have = @(& wsl.exe --list --quiet 2>$null | ForEach-Object { $_.Trim() }) -contains $Distro
if ($have -and (Test-Path $marker) -and ((Get-Content -Raw $marker).Trim() -eq $Name)) { 'unchanged'; return }
if (-not (Test-Path $Image)) { throw "no image at $Image" }
# The idle switch must not start the one being replaced; the playbook starts it again.
Stop-ScheduledTask -TaskPath '\castle\' -TaskName 'farm-idle' -ErrorAction SilentlyContinue
Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" |
    Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -like '*farm-idle.ps1*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
if (Test-Path $marker) { Remove-Item $marker -ErrorAction Stop }
if ($have) {
    & wsl.exe --terminate $Distro | Out-Null
    & wsl.exe --unregister $Distro
    if ($LASTEXITCODE) { throw "could not remove the old $Distro" }
}
$null = New-Item -ItemType Directory -Force $DiskDir -ErrorAction Stop
& wsl.exe --import $Distro $DiskDir $Image --version 2
if ($LASTEXITCODE) { throw "wsl --import failed ($LASTEXITCODE). Is virtualisation (SVM) on in the BIOS?" }
# The box must be sealed before it may work.
$seen = & wsl.exe -d $Distro -u nobody --cd / --exec /bin/sh -c 'id -u; ls /mnt/c 2>/dev/null | wc -l; /usr/local/bin/nativelink --version'
if ($LASTEXITCODE) { throw "the new $Distro does not run: $seen" }
if ("$($seen[0])".Trim() -ne '65534' -or "$($seen[1])".Trim() -ne '0') { throw "the new $Distro is not sealed: $seen" }
& wsl.exe --terminate $Distro | Out-Null
Set-Content -Path $marker -Value $Name -ErrorAction Stop
'changed'
