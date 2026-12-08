# ---------------------------------------------------------------------------
# Run this on Windows hosts where Bitwarden Desktop's SSH agent holds the key
# and there is NO private key file on disk. Wires up git's SSH-based commit
# and tag signing against the agent - no GPG involved. Signing only: it does
# not touch ~/.ssh/config or how git authenticates to GitHub.
#
# (Hosts with the private key file on disk use configure-host.ps1 instead.)
#
# Prereqs:
#   - Bitwarden Desktop is the standalone installer, NOT the Microsoft Store
#     build (see the gotchas at the top of bitwarden-agent-bridge.sh).
#   - Bitwarden Desktop > Settings > SSH Agent > Enable SSH agent, and the
#     vault is unlocked.
#   - Windows service "OpenSSH Authentication Agent" is Disabled (Bitwarden
#     needs to own the \\.\pipe\openssh-ssh-agent named pipe).
#
# -Match picks the key when the agent holds more than one: a regex tested
# against each "type base64 comment" line of ssh-add -L.
# ---------------------------------------------------------------------------
param(
    [string]$Match
)

$ErrorActionPreference = 'Stop'

$Email      = "buvinghausen@users.noreply.github.com"
$SshDir     = Join-Path $env:USERPROFILE ".ssh"
$PubPath    = Join-Path $SshDir "id_ed25519_github.pub"
$OpenSshDir = Join-Path $env:SystemRoot "System32\OpenSSH"
$SshAdd     = Join-Path $OpenSshDir "ssh-add.exe"
$SshKeygen  = Join-Path $OpenSshDir "ssh-keygen.exe"
$Pipe       = '\\.\pipe\openssh-ssh-agent'

foreach ($exe in $SshAdd, $SshKeygen) {
    if (-not (Test-Path $exe)) { throw "Missing $exe - the Windows OpenSSH client is required." }
}

Write-Host "== Checking that Bitwarden owns the agent pipe =="
$svc = Get-Service ssh-agent -ErrorAction SilentlyContinue
if ($svc -and $svc.Status -ne 'Stopped') {
    throw "The Windows 'OpenSSH Authentication Agent' service is $($svc.Status). Stop and disable it (elevated) so Bitwarden can own $Pipe."
}
if (-not [System.IO.File]::Exists($Pipe)) {
    throw "$Pipe does not exist. Enable Bitwarden Desktop > Settings > SSH Agent, and make sure Bitwarden is running."
}

Write-Host "== Reading the public key from the agent =="
$keys = @(& $SshAdd -L 2>&1)
if ($LASTEXITCODE -ne 0) {
    throw "ssh-add -L failed (exit $LASTEXITCODE): $keys. Unlock Bitwarden, and check the vault has an SSH key item."
}
$keys = @($keys | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
if ($Match) { $keys = @($keys | Where-Object { $_ -match $Match }) }
if ($keys.Count -ne 1) {
    $keys | ForEach-Object { Write-Host "  $_" }
    throw "Expected exactly one key, found $($keys.Count). Re-run with -Match <regex> to pick one."
}
$PubKey = $keys[0]
Write-Host "  $PubKey"

if (-not (Test-Path $SshDir)) { New-Item -ItemType Directory -Path $SshDir | Out-Null }
if ((Test-Path $PubPath) -and ((Get-Content $PubPath -Raw).Trim() -ne $PubKey)) {
    throw "$PubPath already exists with a different key. Move it aside first, then re-run."
}
Set-Content -Path $PubPath -Value $PubKey -Encoding ascii
Write-Host "Wrote $PubPath"

Write-Host "== git config: SSH-based signing through the Windows OpenSSH client =="
# Git for Windows bundles its own ssh-keygen, which looks for a unix socket in
# SSH_AUTH_SOCK and cannot reach the named pipe. Point git at the Windows one.
git config --global gpg.format ssh
git config --global gpg.ssh.program ($SshKeygen -replace '\\', '/')
git config --global user.signingkey ($PubPath -replace '\\', '/')
git config --global commit.gpgsign true
git config --global tag.gpgsign true

Write-Host "== Local signature verification (optional, cosmetic) =="
$AllowedSigners = Join-Path $SshDir "allowed_signers"
$Line = "$Email $PubKey"
if (-not (Test-Path $AllowedSigners)) { New-Item -ItemType File -Path $AllowedSigners | Out-Null }
if (-not (Select-String -Path $AllowedSigners -SimpleMatch $Line -Quiet)) {
    Add-Content -Path $AllowedSigners -Value $Line -Encoding ascii
}
git config --global gpg.ssh.allowedSignersFile ($AllowedSigners -replace '\\', '/')

Write-Host ""
Write-Host "== Done. The key must also be registered on GitHub as a Signing Key =="
Write-Host "  https://github.com/settings/keys"
Write-Host "== Test with: =="
Write-Host "  git commit --allow-empty -m test; git log --show-signature -1"
