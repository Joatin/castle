# Managed by Ansible (castle, roles/windows_desktop). Runs in the owner's session.
# Installs what is missing from the list. Never removes, and leaves updates to the apps.
param([string]$List)
$ErrorActionPreference = 'Continue'   # winget's exit codes decide, not its stderr
$failed = @(); $added = @()
# In two steps: Windows PowerShell hands a JSON list down the pipeline as one object.
$apps = Get-Content -Raw $List -ErrorAction Stop | ConvertFrom-Json
foreach ($app in $apps) {
    $source = if ($app.source) { $app.source } else { 'winget' }
    & winget.exe list --exact --id $app.id --source $source --accept-source-agreements --disable-interactivity | Out-Null
    if ($LASTEXITCODE -eq 0) { continue }
    $scope = if ($app.scope) { '--scope', $app.scope } else { @() }
    & winget.exe install --exact --id $app.id --source $source @scope --silent --accept-source-agreements --accept-package-agreements --disable-interactivity | Out-Host
    if ($LASTEXITCODE -eq 0) { $added += $app.id } else { $failed += "$($app.id) ($LASTEXITCODE)" }
}
if ($failed) { throw "not installed: $($failed -join ', ')" }
if ($added) { "changed: $($added -join ', ')" } else { 'unchanged' }
