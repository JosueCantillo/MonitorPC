param(
  [string]$Notes = ''
)

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

$repo = 'JosueCantillo/MonitorPC'
$exePath = Join-Path $PSScriptRoot 'dist\MonitorPC.exe'

# 1. Compilar
& (Join-Path $PSScriptRoot 'compilar.bat') nopause
if (-not (Test-Path -LiteralPath $exePath)) { throw "No se encontró $exePath" }

# 2. Leer versión desde MonitorPC.exe
$vi = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($exePath)
$verParts = $vi.FileVersion.Split('.')
$version = "$($verParts[0]).$($verParts[1]).$($verParts[2])"
$tag = "v$version"
if ([string]::IsNullOrWhiteSpace($Notes)) {
  $Notes = "MonitorPC $tag - versión portable para Windows 10/11."
}

# 3. Obtener token guardado en Git Credential Manager
$inp = "protocol=https`nhost=github.com`n`n"
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = 'git.exe'
$psi.Arguments = 'credential fill'
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
$p = [System.Diagnostics.Process]::Start($psi)
$p.StandardInput.Write($inp)
$p.StandardInput.Close()
$out = $p.StandardOutput.ReadToEnd()
$p.WaitForExit(5000) | Out-Null

$token = ''
foreach ($line in ($out -split "`r?`n")) {
  if ($line -match '^password=(.+)$') { $token = $Matches[1].Trim() }
}
if (-not $token) { throw 'No se encontró sesión guardada de GitHub en Git Credential Manager.' }

# 4. Commit & push si hay cambios
git add -A
$st = git status --porcelain
if ($st) {
  git commit -m "Release $tag"
}
git push -u origin main

# 5. Crear Release y subir MonitorPC.exe
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$headers = @{
  Authorization = "token $token"
  'User-Agent'  = "MonitorPC/$version"
  Accept        = 'application/vnd.github+json'
}

$relBody = @{
  tag_name   = $tag
  name       = "MonitorPC $tag"
  body       = $Notes
  draft      = $false
  prerelease = $false
} | ConvertTo-Json -Compress

try {
  $rel = Invoke-RestMethod -Method Post -Uri "https://api.github.com/repos/$repo/releases" -Headers $headers -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($relBody))
} catch {
  $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases/tags/$tag" -Headers $headers
  foreach ($a in @($rel.assets)) {
    if ($a.name -eq 'MonitorPC.exe') {
      Invoke-RestMethod -Method Delete -Uri "https://api.github.com/repos/$repo/releases/assets/$($a.id)" -Headers $headers | Out-Null
    }
  }
}

$uploadUrl = ($rel.upload_url -replace '\{\?name,label\}$', '') + '?name=MonitorPC.exe'
$exeBytes = [System.IO.File]::ReadAllBytes($exePath)
$asset = Invoke-RestMethod -Method Post -Uri $uploadUrl -Headers $headers -ContentType 'application/octet-stream' -Body $exeBytes

Write-Output "[OK] Publicado: $($rel.html_url)"
Write-Output "[OK] Descarga directa: $($asset.browser_download_url)"
