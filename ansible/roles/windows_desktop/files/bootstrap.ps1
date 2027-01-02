# The one thing done by hand on a new Windows PC: open SSH for the admin Mac, and
# for nothing else. Everything after it is Ansible's (gambit.yml).
#
# In PowerShell as administrator:
#   Set-ExecutionPolicy -Scope Process Bypass; .\bootstrap.ps1
param(
    # The admin Mac: group_vars/all.yml, ssh_allowed_cidrs and admin_ssh_pubkey_file.
    [string]$From = '192.168.1.83',
    [string]$Key = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPOdhDmck5j1aSd1p1/elEtGc5jnwVGsXHL2iyaGxXn6'
)
$ErrorActionPreference = 'Stop'

# The firewall rule first: installing the server adds one that lets everybody in.
$rule = 'OpenSSH-Server-In-TCP'
function Limit-Ssh {
    if (Get-NetFirewallRule -Name $rule -ErrorAction SilentlyContinue) {
        Set-NetFirewallRule -Name $rule -Enabled True -Profile Any -Action Allow -Direction Inbound -Protocol TCP -LocalPort 22 -RemoteAddress $From
    } else {
        $null = New-NetFirewallRule -Name $rule -DisplayName 'SSH from the admin Mac (castle)' -Enabled True -Profile Any -Action Allow -Direction Inbound -Protocol TCP -LocalPort 22 -RemoteAddress $From
    }
}
Limit-Ssh
$capability = Get-WindowsCapability -Online -Name 'OpenSSH.Server*'
if ($capability.State -ne 'Installed') { $null = Add-WindowsCapability -Online -Name $capability.Name }
Limit-Ssh

# PowerShell, not cmd, answers SSH: what Ansible expects (inventory.yml).
$null = New-Item -Force -Path 'HKLM:\SOFTWARE\OpenSSH'
Set-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -Value "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"

Start-Service sshd   # the first start writes its settings and host keys
Set-Service -Name sshd -StartupType Automatic

# Keys only. For an administrator, Windows reads the keys from this file, and only
# when nobody but administrators can write it (by SID: names differ by language).
$keys = "$env:ProgramData\ssh\administrators_authorized_keys"
if (-not (Test-Path $keys) -or -not (Select-String -Quiet -SimpleMatch $Key $keys)) { Add-Content -Encoding ascii $keys $Key }
$null = icacls.exe $keys /inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F'
$config = "$env:ProgramData\ssh\sshd_config"
$text = Get-Content $config
if (-not ($text -match '^PasswordAuthentication no')) {
    # At the top: everything after a Match line belongs to that Match.
    Set-Content -Encoding ascii $config (@('PasswordAuthentication no') + ($text -notmatch '^PasswordAuthentication '))
}
Restart-Service sshd

"Ready. For inventory.yml: ansible_user is '$($env:USERNAME)', this PC is called '$($env:COMPUTERNAME)'."
