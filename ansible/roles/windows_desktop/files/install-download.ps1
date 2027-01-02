# Managed by Ansible (castle, roles/windows_desktop). Runs in the owner's session.
# Installs a program winget does not have, from its maker's own address, and only
# the very file that was checked when it was added: same hash, signed by its maker.
# One that is there already is left alone, whatever its version: it updates itself
# or the owner does.
param([string]$Name, [string]$Match, [string]$Url, [string]$Sha256, [string]$Signer, [string]$Arguments = '/S')
$ErrorActionPreference = 'Continue'   # exit codes and the checks below decide

function Find-Installed {
    Get-ItemProperty -ErrorAction SilentlyContinue -Path @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    ) | Where-Object { $_.DisplayName -like $Match } | Select-Object -First 1
}

if (Find-Installed) { 'unchanged'; return }
# Beside this script, where only an administrator can swap the file once it is checked.
$file = Join-Path $PSScriptRoot 'download.exe'
try {
    & curl.exe --fail --silent --show-error --location --retry 3 --output $file $Url
    if ($LASTEXITCODE) { throw "could not download $Name ($LASTEXITCODE) from $Url" }
    $hash = (Get-FileHash -Algorithm SHA256 -Path $file).Hash
    if ($hash -ne $Sha256) { throw "$Name is not the file that was checked: $hash" }
    $signature = Get-AuthenticodeSignature -FilePath $file
    if ("$($signature.Status)" -ne 'Valid' -or $signature.SignerCertificate.Subject -notlike "*$Signer*") {
        throw "$Name is not signed by ${Signer}: $($signature.Status), $($signature.SignerCertificate.Subject)"
    }
    # Not -Wait, which would also wait for the program if the installer starts it.
    $setup = Start-Process -FilePath $file -ArgumentList $Arguments -PassThru
    $null = $setup.Handle   # without it Windows PowerShell forgets the exit code
    $setup.WaitForExit()
    if ($setup.ExitCode -notin 0, 3010) { throw "$Name's installer failed ($($setup.ExitCode))" }
    if (-not (Find-Installed)) { throw "$Name's installer finished, but Windows lists nothing like '$Match': correct 'match' in host_vars" }
    "changed: $Name"
} finally {
    Remove-Item -Force -ErrorAction SilentlyContinue $file
}
