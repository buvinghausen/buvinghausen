# Install or update PowerShell 7 from the release zip into C:\Program Files\PowerShell\7 and make it the sshd DefaultShell. Run elevated.
#
# Why the zip and not winget: 7.7.0 ships no MSI, and winget's Microsoft.PowerShell is the MSIX, which
# sshd can't launch (the WindowsApps alias "does not exist" to it; the real file under
# C:\Program Files\WindowsApps hangs or exits at once). The zip gives sshd a real pwsh.exe at a fixed path.
# The winget MSIX can stay installed next to it; the machine PATH entry wins over its user-PATH alias.
#
# Uses PowerShell's own tools/install-powershell.ps1 (master), which installs the latest stable release.
# Run it from Windows PowerShell 5.1 or the MSIX pwsh, with no SSH sessions on this pwsh open: the
# installer moves the old folder to 7.old, and that fails while a process from it is running.
Start-Transcript (Join-Path $PSScriptRoot 'admin-pwsh-install.log') -Force | Out-Null
try {
  $dest = 'C:\Program Files\PowerShell\7'
  $exe = Join-Path $dest 'pwsh.exe'

  $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  if (-not $admin) { throw 'not elevated' }
  if ($PSHOME.TrimEnd('\') -ieq $dest) { throw "running from $dest itself; run from Windows PowerShell 5.1 or the MSIX pwsh" }

  $before = if (Test-Path $exe) { (Get-Item $exe).VersionInfo.ProductVersion -replace ' .*$' } else { 'none' }
  "before: $before"

  $params = @{ Destination = $dest }
  $machinePath = [Environment]::GetEnvironmentVariable('PATH', 'Machine') -split ';' | ForEach-Object { $_.TrimEnd('\') }
  if ($machinePath -notcontains $dest) { $params.AddToPath = $true }

  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  $src = Invoke-RestMethod 'https://raw.githubusercontent.com/PowerShell/PowerShell/master/tools/install-powershell.ps1'
  & ([scriptblock]::Create($src)) @params

  if (-not (Test-Path $exe)) { throw "$exe missing after install" }
  "after: $((Get-Item $exe).VersionInfo.ProductVersion -replace ' .*$')"

  Set-ItemProperty HKLM:\SOFTWARE\OpenSSH -Name DefaultShell -Value $exe
  "DefaultShell: $((Get-ItemProperty HKLM:\SOFTWARE\OpenSSH).DefaultShell)"
} catch { "ERROR: $_" }
Stop-Transcript | Out-Null
Start-Sleep 3
