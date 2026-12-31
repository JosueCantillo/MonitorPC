param(
  [int]$Port = 8765,
  [string]$HtmlPath = '',
  [string]$ExePath = '',
  [string]$HelpersDll = '',
  [string]$AppVersion = '1.1.4',
  [switch]$NoBrowser,
  [switch]$ManagedByLauncher
)

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName Microsoft.VisualBasic

if ([string]::IsNullOrWhiteSpace($HelpersDll) -or -not (Test-Path -LiteralPath $HelpersDll)) {
  $cand1 = Join-Path $PSScriptRoot 'MonitorHelpers.dll'
  $cand2 = Join-Path $PSScriptRoot 'lib\MonitorHelpers.dll'
  if (Test-Path -LiteralPath $cand1) { $HelpersDll = $cand1 }
  elseif (Test-Path -LiteralPath $cand2) { $HelpersDll = $cand2 }
}
if ($HelpersDll -and (Test-Path -LiteralPath $HelpersDll)) {
  Add-Type -Path $HelpersDll
} else {
  $csFallback = Join-Path $PSScriptRoot 'MonitorHelpers.cs'
  if (Test-Path -LiteralPath $csFallback) {
    Add-Type -TypeDefinition ([System.IO.File]::ReadAllText($csFallback, [System.Text.Encoding]::UTF8))
  } else {
    throw "No se encontró MonitorHelpers.dll"
  }
}

# Prime Win32 CPU counters + async background Disk & Wi-Fi readers immediately (0 ms blocking!)
[FastMetrics]::PrimeAll()

$PowerModeGuids = @{
  efficiency  = [Guid]'961cc777-2547-4f9d-8174-7d86181b8a7a'
  balanced    = [Guid]'00000000-0000-0000-0000-000000000000'
  performance = [Guid]'ded574b5-45a0-4f42-8737-46345c09c238'
}

function Get-CurrentPowerMode {
  try {
    $g = [Guid]::Empty
    $res = [PowerOverlayApi]::PowerGetActualOverlayScheme([ref]$g)
    if ($res -eq 0) {
      $s = $g.ToString().ToLower()
      if ($s -eq '961cc777-2547-4f9d-8174-7d86181b8a7a') { return 'efficiency' }
      if ($s -eq 'ded574b5-45a0-4f42-8737-46345c09c238') { return 'performance' }
    }
  } catch {}
  return 'balanced'
}

function Set-SystemPowerMode([string]$mode) {
  if (-not $PowerModeGuids.ContainsKey($mode)) { return $false }
  try {
    $res = [PowerOverlayApi]::PowerSetActiveOverlayScheme($PowerModeGuids[$mode])
    if ($res -eq 0) { return $true }
  } catch {}
  # Fallback for desktop PCs without Modern Standby overlay schemes
  try {
    $planMap = @{
      efficiency  = 'a1841308-3541-4fab-bc81-f71556f20b4a'
      balanced    = '381b4222-f694-41f0-9685-ff5bb260df2e'
      performance = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
    }
    $null = powercfg /setactive $planMap[$mode] 2>&1
    return ($LASTEXITCODE -eq 0)
  } catch { return $false }
}

function Get-HardwareSpecs {
  $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
  $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
  $board = Get-CimInstance Win32_BaseBoard -ErrorAction SilentlyContinue
  $bios = Get-CimInstance Win32_BIOS -ErrorAction SilentlyContinue
  $cpu = Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
  $ram = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction SilentlyContinue)
  $gpu = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -notmatch 'Parsec|Virtual|Basic Display|Indirect' } |
    Select-Object -First 1
  $physDisk = Get-PhysicalDisk -ErrorAction SilentlyContinue | Select-Object -First 1
  $hasBattery = (@(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue).Count -gt 0)

  $ramTotalGB = [math]::Round((($ram | Measure-Object Capacity -Sum).Sum) / 1GB, 0)
  if ($ramTotalGB -le 0 -and $cs) { $ramTotalGB = [math]::Round($cs.TotalPhysicalMemory / 1GB, 0) }
  $ramSpeed = ($ram | Select-Object -First 1 -ExpandProperty ConfiguredClockSpeed)
  if (-not $ramSpeed) { $ramSpeed = ($ram | Select-Object -First 1 -ExpandProperty Speed) }
  $memTypeCode = ($ram | Select-Object -First 1 -ExpandProperty SMBIOSMemoryType)
  $memType = switch ($memTypeCode) {
    24 { 'DDR3' }
    26 { 'DDR4' }
    34 { 'DDR5' }
    default { 'RAM' }
  }
  $ramSummary = if ($ramSpeed) { "$ramTotalGB GB $memType-$ramSpeed" } else { "$ramTotalGB GB $memType" }
  $ramChannel = if ($ram.Count -ge 2) { 'Dual-Ch' } elseif ($ram.Count -eq 1) { '1 módulo' } else { 'RAM' }

  $cpuName = if ($cpu -and $cpu.Name) { ($cpu.Name -replace '\s+with\s+Radeon.*$','' -replace '\s+',' ').Trim() } else { 'Procesador' }
  $cpuCores = if ($cpu) { $cpu.NumberOfCores } else { [Environment]::ProcessorCount }
  $cpuThreads = if ($cpu) { $cpu.NumberOfLogicalProcessors } else { [Environment]::ProcessorCount }
  $cpuBaseGHz = if ($cpu -and $cpu.MaxClockSpeed) { [math]::Round($cpu.MaxClockSpeed / 1000.0, 1) } else { $null }
  $l2MB = if ($cpu -and $cpu.L2CacheSize) { [math]::Round($cpu.L2CacheSize / 1024.0, 0) } else { $null }
  $l3MB = if ($cpu -and $cpu.L3CacheSize) { [math]::Round($cpu.L3CacheSize / 1024.0, 0) } else { $null }

  $diskName = if ($physDisk -and $physDisk.FriendlyName) { $physDisk.FriendlyName } else { 'Disco del sistema' }
  $diskType = if ($physDisk -and $physDisk.BusType -eq 'NVMe') { 'NVMe SSD' } elseif ($physDisk -and $physDisk.MediaType) { $physDisk.MediaType } else { 'Disco' }
  $diskHealth = if ($physDisk -and $physDisk.HealthStatus) { $physDisk.HealthStatus } else { 'OK' }

  $drives = @(
    [System.IO.DriveInfo]::GetDrives() |
      Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady } |
      ForEach-Object {
        [PSCustomObject]@{
          root    = $_.Name
          label   = if ($_.VolumeLabel) { $_.VolumeLabel } else { "Disco $($_.Name.TrimEnd('\'))" }
          totalGB = [math]::Round($_.TotalSize / 1GB, 1)
          freeGB  = [math]::Round($_.AvailableFreeSpace / 1GB, 1)
        }
      }
  )

  $osCaption = if ($os -and $os.Caption) { ($os.Caption -replace '^Microsoft\s+','').Trim() } else { 'Windows' }
  $model = if ($cs -and $cs.Model -and $cs.Model -notmatch 'System Product Name|To be filled') {
    $cs.Model.Trim()
  } elseif ($board -and $board.Product) {
    "$($board.Manufacturer) $($board.Product)".Trim()
  } else {
    $env:COMPUTERNAME
  }

  return [ordered]@{
    version    = $AppVersion
    hostname   = $env:COMPUTERNAME
    model      = $model
    os         = $osCaption
    bios       = if ($bios) { $bios.SMBIOSBIOSVersion } else { '' }
    cpuName    = $cpuName
    cpuCores   = $cpuCores
    cpuThreads = $cpuThreads
    cpuBaseGHz = $cpuBaseGHz
    l2MB       = $l2MB
    l3MB       = $l3MB
    ramSummary = $ramSummary
    ramChannel = $ramChannel
    ramSticks  = $ram.Count
    gpuName    = if ($gpu -and $gpu.Name) { $gpu.Name } else { 'Gráficos integrados' }
    diskName   = $diskName
    diskType   = $diskType
    diskHealth = $diskHealth
    hasBattery = $hasBattery
    drives     = $drives
  }
}

function Get-BatteryHealthInfo {
  $info = @{ designCap = $null; fullCap = $null; cycles = $null; healthPct = $null }
  if (@(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue).Count -eq 0) { return $info }
  $tmp = Join-Path $env:TEMP ("pcmon_bat_" + [Guid]::NewGuid().ToString('N') + ".xml")
  try {
    $null = powercfg /batteryreport /xml /output $tmp 2>&1
    if (Test-Path -LiteralPath $tmp) {
      [xml]$xml = Get-Content -LiteralPath $tmp -Raw
      $b = $xml.BatteryReport.Batteries.Battery | Select-Object -First 1
      if ($b) {
        $d = [int]$b.DesignCapacity
        $f = [int]$b.FullChargeCapacity
        $c = [int]$b.CycleCount
        $info.designCap = $d; $info.fullCap = $f; $info.cycles = $c
        if ($d -gt 0) { $info.healthPct = [math]::Round([math]::Min(100, ($f / $d) * 100), 1) }
      }
    }
  } catch {}
  finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
  return $info
}

function Get-WlanDetails {
  $res = @{ ssid = $null; band = $null; signalPct = $null; rssi = $null; radio = $null }
  try {
    $raw = [FastMetrics]::GetWlanRaw()
    [FastMetrics]::StartWlanRefreshAsync()
    if (-not [string]::IsNullOrWhiteSpace($raw)) {
      foreach ($line in ($raw -split "`r?`n")) {
        $s = [string]$line
        if ($s -match '^\s*SSID\s*:\s*(.+)$') { $res.ssid = $Matches[1].Trim() }
        elseif ($s -match '^\s*(Banda|Band)\s*:\s*(.+)$') { $res.band = $Matches[2].Trim() }
        elseif ($s -match ':\s*(\d+)\s*%') { $res.signalPct = [int]$Matches[1] }
        elseif ($s -match '^\s*Rssi\s*:\s*(-?\d+)') { $res.rssi = [int]$Matches[1] }
        elseif ($s -match '^\s*(Tipo de radio|Radio type)\s*:\s*(.+)$') { $res.radio = $Matches[2].Trim() }
      }
    }
  } catch {}
  return $res
}

function Get-SteamRootPath {
  try {
    $p = (Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath
    if ($p) {
      $p = $p -replace '/','\'
      if (Test-Path -LiteralPath $p) { return $p }
    }
  } catch {}
  foreach ($c in @('C:\Program Files (x86)\Steam', 'C:\Program Files\Steam', 'D:\Steam', 'D:\Games\Steam')) {
    if (Test-Path -LiteralPath $c) { return $c }
  }
  return ''
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$sessionToken = [Guid]::NewGuid().ToString('N')
$logicalCores = [math]::Max(1, [Environment]::ProcessorCount)
$desktopPath = [Environment]::GetFolderPath('Desktop')
$dataDir = Join-Path $env:LOCALAPPDATA 'MonitorPC'
if (-not (Test-Path -LiteralPath $dataDir)) { New-Item -Path $dataDir -ItemType Directory -Force | Out-Null }
try { [System.IO.File]::WriteAllText((Join-Path $dataDir 'server.pid'), "$PID", [System.Text.Encoding]::ASCII) } catch {}
$script:customGamesPath = Join-Path $dataDir 'custom-games.json'
$script:configPath = Join-Path $dataDir 'config.json'
$script:specsCachePath = Join-Path $dataDir 'specs_cache.json'
$script:batteryCachePath = Join-Path $dataDir 'battery_cache.json'
$script:appsCachePath = Join-Path $dataDir 'apps_cache.json'

if ([string]::IsNullOrWhiteSpace($HtmlPath)) {
  $HtmlPath = Join-Path $PSScriptRoot 'index.html'
  if (-not (Test-Path -LiteralPath $HtmlPath)) {
    $HtmlPath = Join-Path $desktopPath 'especificaciones-pc.html'
  }
}

$url = "http://localhost:$Port/"

$ProtectedProcesses = @(
  'system','idle','registry','smss','csrss','wininit','services','lsass','winlogon',
  'fontdrvhost','dwm','svchost','memory compression','msmpeng','securityhealthservice',
  'securityhealthsystray','mpdefendercoreservice','explorer','powershell','pwsh','conhost',
  'openconsole','windowsterminal','cmd','searchhost','searchindexer','searchfilterhost',
  'searchprotocolhost','runtimebroker','sihost','ctfmon','taskhostw','wmiprvse','audiodg',
  'spoolsv','dllhost','dashost','lsaiso','ntoskrnl','secure system','sgrmbroker','nissrv',
  'textinputhost','startmenuexperiencehost','shellexperiencehost','shellhost','lockapp',
  'applicationframehost','backgroundtaskhost','smartscreen','comppkgsrv','wudfhost',
  'rtkauduservice64','rvcontrolsvc','tiworker','trustedinstaller','mousocoreworker',
  'unsecapp','msdtc','widgetservice','widgets','widgetboard','phoneexperiencehost',
  'systemsettings','amdnoisesuppression','amdrsserv','amdrssrcext','radeonsoftware',
  'atieclxx','atiesrxx','rtkbtmanserv','officeclicktorun','sdxhelper','gamingservices',
  'gamingservicesnet','gameinputredistservice','msedgewebview2','microsoftstartfeedprovider',
  'edgegameassist','xboxpcappft','xboxservice','tailscaled','warp-svc','midisrv',
  'dtsapo4service','dtsserviceutility','etdctrl','etdctrlhelper','etdservice',
  'crossdeviceresume','crossdeviceservice','aggregatorhost','crashpad_handler','servicehost',
  'sysinfocap','diagscap','networkcap','apphelpercap','omencap','hotkeyserviceuwp',
  'touchpointanalyticsclientservice','hpsupportsolutionsframeworkservice',
  'nvcontainer','nvdisplay.container','igfxcuiservice','monitorpc','opencode','agy'
)

$KnownDescriptions = @{
  'chrome'                    = 'Navegador web Google Chrome'
  'msedge'                    = 'Navegador web Microsoft Edge'
  'firefox'                   = 'Navegador web Mozilla Firefox'
  'brave'                     = 'Navegador web Brave'
  'opera'                     = 'Navegador web Opera'
  'discord'                   = 'App de chat, voz y comunidades'
  'curseforge'                = 'Gestor de mods para juegos (Overwolf)'
  'curse.agent.host'          = 'Agente en segundo plano de CurseForge'
  'wallpaper64'               = 'Wallpaper Engine — fondos de pantalla animados'
  'wallpaper32'               = 'Wallpaper Engine — fondos de pantalla animados'
  'wallpaperengine'           = 'Wallpaper Engine — fondos de pantalla animados'
  'parsecd'                   = 'Parsec — escritorio remoto / streaming'
  'parsec'                    = 'Parsec — escritorio remoto / streaming'
  'epicgameslauncher'         = 'Tienda y lanzador de Epic Games'
  'steam'                     = 'Plataforma y lanzador de juegos Steam'
  'spotify'                   = 'Reproductor de música Spotify'
  'xboxpcapp'                 = 'Aplicación de Xbox para PC'
  'xboxpctray'                = 'Ícono en segundo plano de Xbox'
  'tailscale-ipn'             = 'Cliente visual de red VPN Tailscale'
  'anydesk'                   = 'Escritorio remoto AnyDesk'
  'antigravity ide'           = 'Editor de desarrollo Antigravity IDE'
  'code'                      = 'Editor de código Visual Studio Code'
  'riotclientservices'        = 'Cliente de Riot Games (LoL / Valorant)'
  'riotclient'                = 'Cliente de Riot Games (LoL / Valorant)'
  'utorrent'                  = 'Cliente de descargas BitTorrent'
  'ut'                        = 'Cliente de descargas uTorrent'
  'porofessorapp'             = 'Overlay de estadísticas para League of Legends'
  'bluestacksservices'        = 'Servicios del emulador Android BlueStacks'
  'onedrive'                  = 'Sincronización en la nube Microsoft OneDrive'
  'etdctrl'                   = 'Controlador del touchpad ELAN (protegido del PC)'
  'memory compression'        = 'Compresión de memoria de Windows (protegido)'
  'svchost'                   = 'Host de servicios internos de Windows (protegido)'
  'msmpeng'                   = 'Antivirus Windows Defender (protegido)'
  'explorer'                  = 'Escritorio y barra de tareas de Windows (protegido)'
  'dwm'                       = 'Motor gráfico de ventanas de Windows (protegido)'
  'runtimebroker'             = 'Gestor de permisos de apps de Windows (protegido)'
  'msedgewebview2'            = 'Motor web compartido por apps de Windows (protegido)'
  'monitorpc'                 = 'MonitorPC (esta aplicación · protegido)'
  'powershell'                = 'Motor local de PowerShell (protegido)'
}

$script:procMetaCache = @{}

function Get-ProcessMeta($procSample, [string]$procName) {
  $lower = $procName.ToLower()
  if ($script:procMetaCache.ContainsKey($lower)) { return $script:procMetaCache[$lower] }

  $path = ''; $company = ''; $fileDesc = ''; $hasModule = $false
  if ($null -ne $procSample) {
    try { $path = $procSample.MainModule.FileName; $hasModule = (-not [string]::IsNullOrWhiteSpace($path)) } catch {}
    try { $company = [string]$procSample.MainModule.FileVersionInfo.CompanyName } catch {}
    try { $fileDesc = [string]$procSample.MainModule.FileVersionInfo.FileDescription } catch {}
  }

  $isProtected = $false
  if ($ProtectedProcesses -contains $lower) { $isProtected = $true }
  elseif (-not $hasModule) { $isProtected = $true }
  elseif ($path -match '^C:\\Windows\\' -or $path -match '\\WindowsApps\\Microsoft\.(Windows|UI|VCLibs|DesktopAppInstaller|SecHealthUI|Store|StartExperiences|Edge)') { $isProtected = $true }
  elseif ($company -match 'ELAN Microelectronics|Advanced Micro Devices|Realtek|DTS Inc|HP Inc|Hewlett-Packard|Intel Corporation|Synaptics|NVIDIA|Dell|Lenovo|ASUS|Acer') { $isProtected = $true }
  elseif ($lower -match '^(hp|amd|rtk|etd|dts|wmi|win|ms|net|svc|sec|sys|drv|cap|ui|host).*?(svc|service|cap|host|broker|helper|daemon)$') { $isProtected = $true }

  $desc = ''
  if ($KnownDescriptions.ContainsKey($lower)) {
    $desc = $KnownDescriptions[$lower]
  } elseif (-not [string]::IsNullOrWhiteSpace($fileDesc)) {
    $desc = if (-not [string]::IsNullOrWhiteSpace($company) -and $fileDesc -notlike "*$company*") { "$fileDesc ($company)" } else { $fileDesc }
    if ($isProtected) { $desc = "$desc · del sistema" }
  } elseif (-not [string]::IsNullOrWhiteSpace($company)) {
    $desc = if ($isProtected) { "Componente del sistema ($company)" } else { "Aplicación de $company" }
  } else {
    $desc = if ($isProtected) { "Proceso interno del sistema / Windows (protegido)" } else { "Aplicación de usuario en ejecución" }
  }

  $meta = @{ canKill = (-not $isProtected); desc = $desc; company = $company; path = $path }
  $script:procMetaCache[$lower] = $meta
  return $meta
}

function Test-IsClosableUserProcess([string]$procName) {
  if ([string]::IsNullOrWhiteSpace($procName)) { return $false }
  $lower = $procName.ToLower()
  if ($ProtectedProcesses -contains $lower) { return $false }
  if ($script:procMetaCache.ContainsKey($lower)) { return [bool]$script:procMetaCache[$lower].canKill }
  $sample = Get-Process -Name $procName -ErrorAction SilentlyContinue | Select-Object -First 1
  return [bool](Get-ProcessMeta $sample $procName).canKill
}

$script:hasBatteryFast = ([System.Windows.Forms.SystemInformation]::PowerStatus.BatteryChargeStatus -ne [System.Windows.Forms.BatteryChargeStatus]::NoSystemBattery)
$script:hardwareSpecs = $null
$script:batteryHealth = @{ healthPct = $null; cycles = $null }
$script:batteryRefreshStarted = $false

# Load cached battery health instantly if < 24h old
if ($script:hasBatteryFast -and (Test-Path -LiteralPath $script:batteryCachePath)) {
  try {
    $bItem = Get-Item -LiteralPath $script:batteryCachePath -ErrorAction SilentlyContinue
    if ($bItem -and ((Get-Date) - $bItem.LastWriteTime).TotalHours -lt 24) {
      $bc = [System.IO.File]::ReadAllText($script:batteryCachePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
      if ($bc) { $script:batteryHealth = @{ healthPct = $bc.healthPct; cycles = $bc.cycles }; $script:batteryRefreshStarted = $true }
    }
  } catch {}
}

function Start-BatteryHealthBackgroundRefresh {
  if ($script:batteryRefreshStarted -or -not $script:hasBatteryFast) { return }
  $script:batteryRefreshStarted = $true
  try {
    $cacheFile = $script:batteryCachePath
    $psBg = [PowerShell]::Create()
    [void]$psBg.AddScript({
      param($outCache)
      try {
        $tmp = Join-Path $env:TEMP "pcmon_bat_$([Guid]::NewGuid().ToString('N')).xml"
        $null = powercfg /batteryreport /xml /output $tmp 2>&1
        if (Test-Path -LiteralPath $tmp) {
          [xml]$xml = Get-Content -LiteralPath $tmp -Raw
          Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
          $bat = $xml.BatteryReport.Batteries.Battery | Select-Object -First 1
          if ($bat) {
            $design = [double]$bat.DesignCapacity
            $full = [double]$bat.FullChargeCapacity
            $hPct = if ($design -gt 0) { [math]::Min(100, [math]::Round(($full / $design) * 100, 0)) } else { $null }
            $cyc = [int]$bat.CycleCount
            $json = (@{ healthPct = $hPct; cycles = $cyc } | ConvertTo-Json -Compress)
            [System.IO.File]::WriteAllText($outCache, $json, [System.Text.Encoding]::UTF8)
          }
        }
      } catch {}
    }).AddArgument($cacheFile)
    $script:batBgHandle = $psBg.BeginInvoke()
    $script:batBgPs = $psBg
  } catch {}
}

function Sync-BatteryHealthFromCache {
  if ($null -ne $script:batBgHandle -and $script:batBgHandle.IsCompleted) {
    try { $script:batBgPs.EndInvoke($script:batBgHandle) } catch {}
    try { $script:batBgPs.Dispose() } catch {}
    $script:batBgHandle = $null; $script:batBgPs = $null
    if (Test-Path -LiteralPath $script:batteryCachePath) {
      try {
        $bc = [System.IO.File]::ReadAllText($script:batteryCachePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($bc) { $script:batteryHealth = @{ healthPct = $bc.healthPct; cycles = $bc.cycles } }
      } catch {}
    }
  }
}

function Get-CachedHardwareSpecs {
  if ($null -eq $script:hardwareSpecs) {
    $loaded = $false
    if (Test-Path -LiteralPath $script:specsCachePath) {
      try {
        $sc = [System.IO.File]::ReadAllText($script:specsCachePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($sc -and $sc.hostname -eq $env:COMPUTERNAME) {
          $ht = [ordered]@{}
          foreach ($prop in $sc.PSObject.Properties) { $ht[$prop.Name] = $prop.Value }
          $ht['version'] = $AppVersion
          $script:hardwareSpecs = $ht
          $loaded = $true
        }
      } catch {}
    }
    if (-not $loaded) {
      $script:hardwareSpecs = Get-HardwareSpecs
      try {
        [System.IO.File]::WriteAllText($script:specsCachePath, ($script:hardwareSpecs | ConvertTo-Json -Depth 4 -Compress), [System.Text.Encoding]::UTF8)
      } catch {}
    }
  }
  # Always refresh live fixed drives list (~1 ms)
  $script:hardwareSpecs['drives'] = @(
    [System.IO.DriveInfo]::GetDrives() |
      Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady } |
      ForEach-Object {
        [PSCustomObject]@{
          root    = $_.Name
          label   = if ($_.VolumeLabel) { $_.VolumeLabel } else { "Disco $($_.Name.TrimEnd('\'))" }
          totalGB = [math]::Round($_.TotalSize / 1GB, 1)
          freeGB  = [math]::Round($_.AvailableFreeSpace / 1GB, 1)
        }
      }
  )
  return $script:hardwareSpecs
}

$computerInfo = New-Object Microsoft.VisualBasic.Devices.ComputerInfo

function Get-ActiveNetTotals {
  $rx = [int64]0; $tx = [int64]0; $adapterName = 'Sin red'; $linkMbps = 0; $isWifi = $false
  try {
    $ifaces = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
      Where-Object {
        $_.OperationalStatus -eq 'Up' -and
        $_.NetworkInterfaceType -ne 'Loopback' -and
        $_.NetworkInterfaceType -ne 'Tunnel' -and
        $_.Name -notmatch 'VPN|Radmin|Hamachi|Tailscale|ZeroTier|WireGuard|Bluetooth|vEthernet' -and
        $_.Description -notmatch 'Virtual|Hyper-V|TAP|Loopback|Parsec|VPN|Radmin|Bluetooth'
      }
    foreach ($nic in $ifaces) {
      $stats = $nic.GetIPv4Statistics()
      $rx += $stats.BytesReceived
      $tx += $stats.BytesSent
      if ($adapterName -eq 'Sin red') {
        $adapterName = $nic.Name
        $isWifi = ($nic.NetworkInterfaceType -eq 'Wireless80211')
        if ($nic.Speed -gt 0) { $linkMbps = [math]::Round($nic.Speed / 1000000, 0) }
      }
    }
  } catch {}
  return @{ rx = $rx; tx = $tx; adapter = $adapterName; linkMbps = $linkMbps; isWifi = $isWifi }
}

function Get-NetConfigInfo {
  $gw = $null; $dns = @(); $ifaceAlias = $script:lastNet.adapter
  try {
    $ifaces = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
      Where-Object {
        $_.OperationalStatus -eq 'Up' -and
        $_.NetworkInterfaceType -ne 'Loopback' -and
        $_.NetworkInterfaceType -ne 'Tunnel' -and
        $_.Name -notmatch 'VPN|Radmin|Hamachi|Tailscale|ZeroTier|WireGuard|Bluetooth|vEthernet' -and
        $_.Description -notmatch 'Virtual|Hyper-V|TAP|Loopback|Parsec|VPN|Radmin|Bluetooth'
      }
    $target = $ifaces | Where-Object { $_.Name -eq $ifaceAlias } | Select-Object -First 1
    if (-not $target) { $target = $ifaces | Select-Object -First 1 }
    if ($target) {
      $ifaceAlias = $target.Name
      $ipProps = $target.GetIPProperties()
      $gwObj = $ipProps.GatewayAddresses | Where-Object { $_.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } | Select-Object -First 1
      if ($gwObj) { $gw = $gwObj.Address.IPAddressToString }
      $dns = @($ipProps.DnsAddresses | Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } | ForEach-Object { $_.IPAddressToString })
    }
  } catch {}
  return @{ gateway = $gw; dns = $dns; adapter = $ifaceAlias }
}

$script:lastNet = Get-ActiveNetTotals
$script:lastNetTime = [System.Diagnostics.Stopwatch]::StartNew()
$script:netConfig = @{ gateway = $null; dns = @(); adapter = $script:lastNet.adapter }
$script:netConfigAt = [DateTime]::MinValue
$script:wlanInfo = @{ ssid=$null; band=$null; signalPct=$null; rssi=$null; radio=$null }
$script:wlanInfoAt = [DateTime]::MinValue
$script:lastProcCpu = @{}
$script:lastProcTime = [System.Diagnostics.Stopwatch]::StartNew()
$script:gameModeActive = $false
$script:gameWatchActive = $false
$script:gameModePrevPower = $null
$script:gameModeActiveGame = ''
$script:discoveredGames = @{}
$script:appSizeCache = @{}

function Get-LiveMetricsJson {
  Sync-BatteryHealthFromCache
  if (-not $script:batteryRefreshStarted) { Start-BatteryHealthBackgroundRefresh }
  $cpuPct = [FastMetrics]::GetCpuPercent()
  $gpuPct = [FastMetrics]::GetGpuPercent()
  $gpuAvail = [FastMetrics]::IsGpuAvailable()
  $diskActivePct = [FastMetrics]::GetDiskActivePercent()

  $totalRamGB = [math]::Round($computerInfo.TotalPhysicalMemory / 1GB, 2)
  $freeRamGB = [math]::Round($computerInfo.AvailablePhysicalMemory / 1GB, 2)
  $usedRamGB = [math]::Round($totalRamGB - $freeRamGB, 2)
  $ramPct = if ($totalRamGB -gt 0) { [math]::Round(($usedRamGB / $totalRamGB) * 100, 1) } else { 0 }

  $sysDriveLetter = ($env:SystemDrive.TrimEnd(':'))
  if (-not $sysDriveLetter) { $sysDriveLetter = 'C' }
  $drive = [System.IO.DriveInfo]::new($sysDriveLetter)
  $diskTotalGB = [math]::Round($drive.TotalSize / 1GB, 2)
  $diskFreeGB = [math]::Round($drive.AvailableFreeSpace / 1GB, 2)
  $diskUsedGB = [math]::Round($diskTotalGB - $diskFreeGB, 2)
  $diskPct = if ($diskTotalGB -gt 0) { [math]::Round(($diskUsedGB / $diskTotalGB) * 100, 1) } else { 0 }

  $nowNet = Get-ActiveNetTotals
  $elapsedSec = $script:lastNetTime.Elapsed.TotalSeconds
  if ($elapsedSec -lt 0.2) { $elapsedSec = 1.0 }
  $downKBps = [math]::Round(([math]::Max(0, $nowNet.rx - $script:lastNet.rx) / 1KB) / $elapsedSec, 1)
  $upKBps = [math]::Round(([math]::Max(0, $nowNet.tx - $script:lastNet.tx) / 1KB) / $elapsedSec, 1)
  $script:lastNet = $nowNet
  $script:lastNetTime.Restart()

  if (([DateTime]::UtcNow - $script:netConfigAt).TotalSeconds -ge 15) {
    $script:netConfig = Get-NetConfigInfo
    $script:netConfigAt = [DateTime]::UtcNow
  }
  if ($nowNet.isWifi -and ([DateTime]::UtcNow - $script:wlanInfoAt).TotalSeconds -ge 5) {
    $script:wlanInfo = Get-WlanDetails
    $script:wlanInfoAt = [DateTime]::UtcNow
  }

  $ps = [System.Windows.Forms.SystemInformation]::PowerStatus
  $batPct = if ($script:hasBatteryFast -and $ps.BatteryLifePercent -le 1) { [math]::Round($ps.BatteryLifePercent * 100) } else { $null }
  $onAC = ($ps.PowerLineStatus -eq [System.Windows.Forms.PowerLineStatus]::Online)

  $procElapsed = $script:lastProcTime.Elapsed.TotalSeconds
  if ($procElapsed -lt 0.2) { $procElapsed = 1.0 }
  $allProcs = Get-Process -ErrorAction SilentlyContinue
  $procCount = $allProcs.Count
  $newCpuMap = @{}
  $grouped = @{}

  foreach ($p in $allProcs) {
    $pname = $p.ProcessName
    if ($pname -eq 'Idle') { continue }
    $cpuSec = $null
    try { $cpuSec = $p.TotalProcessorTime.TotalSeconds } catch {}
    $deltaCpuPct = 0.0
    if ($null -ne $cpuSec) {
      $pidKey = $p.Id
      $newCpuMap[$pidKey] = $cpuSec
      if ($script:lastProcCpu.ContainsKey($pidKey)) {
        $dCpu = $cpuSec - $script:lastProcCpu[$pidKey]
        if ($dCpu -gt 0) { $deltaCpuPct = ($dCpu / ($procElapsed * $logicalCores)) * 100.0 }
      }
    }
    if (-not $grouped.ContainsKey($pname)) {
      $grouped[$pname] = @{ count = 0; bytes = [int64]0; cpu = 0.0; gpu = 0.0; sample = $p }
    }
    $g = $grouped[$pname]
    $g.count++; $g.bytes += $p.WorkingSet64; $g.cpu += $deltaCpuPct
    $pGpu = [FastMetrics]::GetProcessGpuPercent($p.Id)
    if ($pGpu -gt 0) { $g.gpu += $pGpu }
  }
  $script:lastProcCpu = $newCpuMap
  $script:lastProcTime.Restart()

  $rawProcs = @(
    foreach ($kv in $grouped.GetEnumerator()) {
      [PSCustomObject]@{
        name   = $kv.Key
        count  = $kv.Value.count
        ramMB  = [math]::Round($kv.Value.bytes / 1MB, 1)
        cpuPct = [math]::Round([math]::Min(100, $kv.Value.cpu), 1)
        gpuPct = [math]::Round([math]::Min(100, $kv.Value.gpu), 1)
        sample = $kv.Value.sample
      }
    }
  )

  $enrich = {
    param($list)
    @(foreach ($it in $list) {
      $meta = Get-ProcessMeta $it.sample $it.name
      [PSCustomObject]@{
        name    = $it.name
        count   = $it.count
        ramMB   = $it.ramMB
        cpuPct  = $it.cpuPct
        gpuPct  = $it.gpuPct
        canKill = [bool]$meta.canKill
        desc    = $meta.desc
      }
    })
  }

  $topRam = & $enrich ($rawProcs | Sort-Object ramMB -Descending | Select-Object -First 12)
  $topCpu = & $enrich ($rawProcs | Sort-Object cpuPct -Descending | Select-Object -First 12)
  $topGpu = & $enrich ($rawProcs | Sort-Object @{E={$_.gpuPct};Descending=$true}, @{E={$_.ramMB};Descending=$true} | Select-Object -First 12)
  $uptimeSec = [PowerOverlayApi]::GetUptimeSeconds()

  $payload = [ordered]@{
    time           = (Get-Date).ToString('HH:mm:ss')
    version        = $AppVersion
    isAdmin        = $isAdmin
    powerMode      = Get-CurrentPowerMode
    gameModeActive = [bool]$script:gameModeActive
    gameModeGame   = $script:gameModeActiveGame
    cpu            = [ordered]@{ pct = $cpuPct }
    gpu            = [ordered]@{ pct = $gpuPct; available = [bool]$gpuAvail }
    ram            = [ordered]@{ totalGB = $totalRamGB; usedGB = $usedRamGB; freeGB = $freeRamGB; pct = $ramPct }
    disk           = [ordered]@{ letter = "${sysDriveLetter}:"; totalGB = $diskTotalGB; usedGB = $diskUsedGB; freeGB = $diskFreeGB; pct = $diskPct; activePct = $diskActivePct }
    network        = [ordered]@{
      adapter   = $nowNet.adapter
      isWifi    = [bool]$nowNet.isWifi
      linkMbps  = $nowNet.linkMbps
      downKBps  = $downKBps
      upKBps    = $upKBps
      gateway   = $script:netConfig.gateway
      dns       = @($script:netConfig.dns)
      ssid      = $script:wlanInfo.ssid
      band      = $script:wlanInfo.band
      signalPct = $script:wlanInfo.signalPct
      rssi      = $script:wlanInfo.rssi
    }
    battery        = [ordered]@{
      present   = [bool]$script:hasBatteryFast
      pct       = $batPct
      onAC      = $onAC
      healthPct = $script:batteryHealth.healthPct
      cycles    = $script:batteryHealth.cycles
    }
    system         = [ordered]@{ uptimeSec = $uptimeSec; processes = $procCount }
    topProcesses    = $topRam
    topProcessesCpu = $topCpu
    topProcessesGpu = $topGpu
  }
  return ($payload | ConvertTo-Json -Depth 4 -Compress)
}

# === ACTIONS ===
function Invoke-ActionEmptyRecycle {
  $beforeBytes = [int64]0
  try {
    $shell = New-Object -ComObject Shell.Application
    $bin = $shell.Namespace(10)
    foreach ($it in $bin.Items()) { $beforeBytes += [int64]$it.Size }
  } catch {}
  Clear-RecycleBin -Force -ErrorAction SilentlyContinue
  $freedMB = [math]::Round($beforeBytes / 1MB, 1)
  return @{ ok = $true; message = if ($freedMB -gt 0) { "Papelera vaciada: $freedMB MB liberados." } else { "La Papelera ya estaba vacía o fue vaciada correctamente." }; freedMB = $freedMB }
}

function Invoke-ActionPowerMode($body) {
  $mode = [string]$body.mode
  if (-not $PowerModeGuids.ContainsKey($mode)) { return @{ ok = $false; message = "Modo de energía no válido." } }
  $ok = Set-SystemPowerMode $mode
  $labels = @{ efficiency = 'Ahorro'; balanced = 'Equilibrado'; performance = 'Rendimiento' }
  return @{ ok = $ok; powerMode = $mode; message = if ($ok) { "Modo de energía cambiado a: $($labels[$mode])." } else { "No se pudo cambiar el modo de energía en este equipo." } }
}

function Invoke-ActionDiskMapStart($body) {
  $root = if ($body -and $body.root) { [string]$body.root } else { 'C:\' }
  if ($root.Length -eq 2 -and $root[1] -eq ':') { $root += '\' }
  if (-not (Test-Path -LiteralPath $root -PathType Container)) { return @{ ok = $false; message = "Unidad '$root' no disponible." } }
  $force = [bool]$body.force -or (-not [string]::Equals([DiskMapEngine]::CurrentRoot, $root, [System.StringComparison]::OrdinalIgnoreCase))
  if (-not [DiskMapEngine]::HasResult -or $force) {
    $started = [DiskMapEngine]::StartScan($root)
    return @{ ok = $true; scanning = $true; started = $started; root = $root; message = "Escaneando $root en segundo plano…" }
  }
  return @{ ok = $true; scanning = $false; ready = $true; root = $root; lastFinished = [DiskMapEngine]::LastFinished; message = "Mapa de $root listo." }
}

function Invoke-ActionDiskMapStatus {
  $root = [DiskMapEngine]::CurrentRoot
  $dl = $root.Substring(0, 1)
  $drive = [System.IO.DriveInfo]::new($dl)
  $usedBytes = [math]::Max([int64]1, [int64]($drive.TotalSize - $drive.AvailableFreeSpace))
  $scannedGB = [math]::Round([DiskMapEngine]::ScannedBytes / 1GB, 1)
  $usedGB = [math]::Round($usedBytes / 1GB, 1)
  $pct = if ([DiskMapEngine]::HasResult -and -not [DiskMapEngine]::IsScanning) { 100 } else { [math]::Min(99, [math]::Round(([DiskMapEngine]::ScannedBytes / $usedBytes) * 100, 0)) }
  return @{ ok = $true; root = $root; scanning = [bool][DiskMapEngine]::IsScanning; ready = [bool][DiskMapEngine]::HasResult; scannedGB = $scannedGB; usedGB = $usedGB; scannedDirs = [DiskMapEngine]::ScannedDirs; progressPct = $pct; elapsedSec = [math]::Round([DiskMapEngine]::ElapsedMs / 1000.0, 1); lastFinished = [DiskMapEngine]::LastFinished }
}

function Invoke-ActionDiskMapBrowse($body) {
  $target = [string]$body.path
  if ([string]::IsNullOrWhiteSpace($target)) { $target = [DiskMapEngine]::CurrentRoot }
  $resolved = [System.IO.Path]::GetFullPath($target)
  if (-not (Test-Path -LiteralPath $resolved -PathType Container)) { return @{ ok = $false; message = "La carpeta '$resolved' no existe." } }
  $entries = [DiskMapEngine]::Browse($resolved)
  $dirTotal = [int64][DiskMapEngine]::GetCachedDirSize($resolved)
  if ($dirTotal -le 0) {
    $dirTotal = [int64]($entries | Measure-Object Bytes -Sum).Sum
    if (-not $dirTotal) { $dirTotal = [int64]1 }
  }
  $formatted = @(
    foreach ($e in $entries) {
      if ($e.Bytes -lt 1048576 -and $entries.Count -gt 12) { continue }
      [PSCustomObject]@{ name = $e.Name; path = $e.Path; isDir = [bool]$e.IsDir; sizeGB = [math]::Round($e.Bytes / 1GB, 2); sizeMB = [math]::Round($e.Bytes / 1MB, 1); pct = [math]::Min(100, [math]::Round(($e.Bytes / [double][math]::Max([int64]1, $dirTotal)) * 100, 1)) }
    }
  )
  $bigFiles = @(
    foreach ($bf in ([DiskMapEngine]::GetTopBigFiles(25))) {
      [PSCustomObject]@{ name = $bf.Name; path = $bf.Path; dir = $bf.Dir; sizeGB = [math]::Round($bf.Bytes / 1GB, 2); sizeMB = [math]::Round($bf.Bytes / 1MB, 1) }
    }
  )
  return @{ ok = $true; path = $resolved; totalGB = [math]::Round($dirTotal / 1GB, 2); items = $formatted; bigFiles = $bigFiles; lastFinished = [DiskMapEngine]::LastFinished }
}

$ProtectedDataFolders = @(
  'microsoft','windows','packages','programs','temp','cache','google','amd','ati','hp',
  'hewlett-packard','realtek','elan','dts','intel','nvidia','common','comms',
  'connecteddevicesplatform','crashdumps','d3dscache','diagnostics','elevateddiagnostics',
  'fontcache','icons','isolatedstorage','low','nuget','npm','npm-cache','pip','uv',
  'python','node','dotnet','opencode','agy','antigravity','gemini','.gemini','onedrive',
  'package cache','usoshared','usoprivate','ssh','application data','start menu',
  'templates','history','squirreltemp','cef','peerdistrepub','virtualstore','publishers',
  'speech','toastnotificationmanagercompat','windowsapps','winget','monitorpc',
  'placeholdertilelogofolder','adobe','identities','internet explorer','media player',
  'network','p2p','themes','wmi','systemcertificates','crypto','protect','vault',
  'credentials','software','services','drivers','inf','logs','config','system32',
  'appdata','local','roaming','locallow','steam','discord','riot games','overwolf',
  'curseforge','parsec','tailscale','epicgameslauncher','epic','xbox','spotify',
  'wallpaperengine','wallpaper_engine','skutta software','cloudflare','warp','anydesk',
  'utorrent','mozilla','brave','opera','vscode','code','cursor','git','github','docker'
)

function Get-SafeCacheDefinitions {
  $h = $env:USERPROFILE
  return @(
    [ordered]@{ id='temp'; label='Temporales de usuario (%TEMP%)'; desc='Archivos temporales creados por Windows y apps'; paths=@($env:TEMP); requiresAdmin=$false },
    [ordered]@{ id='crashdumps'; label='Reportes de fallos (CrashDumps)'; desc='Volcados de memoria de cierres inesperados'; paths=@((Join-Path $h 'AppData\Local\CrashDumps'), (Join-Path $h 'AppData\Local\Microsoft\Windows\WER')); requiresAdmin=$false },
    [ordered]@{ id='gpu_shaders'; label='Caché de shaders gráficos (AMD / NVIDIA)'; desc='Shaders compilados (se regeneran solos al abrir juegos)'; paths=@((Join-Path $h 'AppData\Local\AMD\DxcCache'), (Join-Path $h 'AppData\Local\AMD\DxCache'), (Join-Path $h 'AppData\Local\AMD\GLCache'), (Join-Path $h 'AppData\Local\NVIDIA\DXCache'), (Join-Path $h 'AppData\Local\NVIDIA\GLCache')); requiresAdmin=$false },
    [ordered]@{ id='chrome_cache'; label='Caché temporal de Google Chrome'; desc='Solo caché web (no borra sesiones, historial ni contraseñas)'; paths=@((Join-Path $h 'AppData\Local\Google\Chrome\User Data\Default\Cache'), (Join-Path $h 'AppData\Local\Google\Chrome\User Data\Default\Code Cache')); requiresAdmin=$false },
    [ordered]@{ id='edge_cache'; label='Caché temporal de Microsoft Edge'; desc='Solo caché web (no borra sesiones ni contraseñas)'; paths=@((Join-Path $h 'AppData\Local\Microsoft\Edge\User Data\Default\Cache'), (Join-Path $h 'AppData\Local\Microsoft\Edge\User Data\Default\Code Cache')); requiresAdmin=$false },
    [ordered]@{ id='discord_cache'; label='Caché temporal de Discord'; desc='Imágenes y caché temporal (no cierra tu sesión)'; paths=@((Join-Path $h 'AppData\Roaming\discord\Cache'), (Join-Path $h 'AppData\Roaming\discord\Code Cache'), (Join-Path $h 'AppData\Roaming\discord\GPUCache')); requiresAdmin=$false },
    [ordered]@{ id='win_update'; label='Descargas de Windows Update'; desc='Instaladores ya descargados en SoftwareDistribution'; paths=@('C:\Windows\SoftwareDistribution\Download'); requiresAdmin=$true }
  )
}

function Add-KeywordTokens($tokens, [string]$raw) {
  if ([string]::IsNullOrWhiteSpace($raw)) { return }
  $clean = $raw.ToLower().TrimStart('.')
  [void]$tokens.Add($clean)
  foreach ($w in ($clean -split '[^a-z0-9]+')) { if ($w.Length -ge 4) { [void]$tokens.Add($w) } }
}

function Get-InstalledAppKeywords {
  $tokens = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
  foreach ($rp in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*','HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*')) {
    Get-ItemProperty $rp -ErrorAction SilentlyContinue | ForEach-Object {
      Add-KeywordTokens $tokens ([string]$_.DisplayName)
      Add-KeywordTokens $tokens ([string]$_.Publisher)
      if ($_.InstallLocation) { Add-KeywordTokens $tokens (Split-Path -Leaf ([string]$_.InstallLocation).TrimEnd('\')) }
    }
  }
  $steamRoot = Get-SteamRootPath
  $appDirs = @('C:\Program Files','C:\Program Files (x86)','C:\Riot Games','C:\XboxGames')
  if ($steamRoot) { $appDirs += (Join-Path $steamRoot 'steamapps\common') }
  foreach ($pf in $appDirs) {
    if (Test-Path -LiteralPath $pf) {
      Get-ChildItem -LiteralPath $pf -Directory -ErrorAction SilentlyContinue | ForEach-Object { Add-KeywordTokens $tokens $_.Name }
    }
  }
  foreach ($sr in @($desktopPath,(Join-Path $env:USERPROFILE 'Desktop'),(Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'),'C:\ProgramData\Microsoft\Windows\Start Menu\Programs')) {
    if ($sr -and (Test-Path -LiteralPath $sr)) {
      Get-ChildItem -LiteralPath $sr -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in '.lnk','.exe','.url' } | ForEach-Object { Add-KeywordTokens $tokens $_.BaseName }
    }
  }
  Get-Process -ErrorAction SilentlyContinue | ForEach-Object { Add-KeywordTokens $tokens $_.ProcessName }
  return $tokens
}

function Test-FolderMatchesInstalled([string]$folderName, $installedTokens) {
  $n = $folderName.ToLower().TrimStart('.')
  if ($ProtectedDataFolders -contains $folderName.ToLower() -or $ProtectedDataFolders -contains $n) { return $true }
  if ($n -match '^(microsoft|windows|hp|amd|realtek|elan|dts|intel|nvidia|regid\.|ms-|com\.microsoft|edge|chrome)') { return $true }
  if ($installedTokens.Contains($n)) { return $true }
  foreach ($w in @($n -split '[^a-z0-9]+' | Where-Object { $_.Length -ge 4 })) { if ($installedTokens.Contains($w)) { return $true } }
  return $false
}

function Invoke-ActionJunkScan {
  $defs = Get-SafeCacheDefinitions
  $caches = @(); $totalCacheBytes = [int64]0
  foreach ($d in $defs) {
    $sum = [int64]0
    foreach ($p in $d.paths) { if (Test-Path -LiteralPath $p) { $sum += [DiskMapEngine]::GetFolderSizeFast($p, 1200) } }
    if ($sum -ge 1048576) {
      $totalCacheBytes += $sum
      $caches += [PSCustomObject]@{ id=$d.id; label=$d.label; desc=$d.desc; sizeMB=[math]::Round($sum/1MB,1); sizeGB=[math]::Round($sum/1GB,2); requiresAdmin=[bool]$d.requiresAdmin }
    }
  }
  $caches = @($caches | Sort-Object sizeMB -Descending)
  $installedTokens = Get-InstalledAppKeywords
  $h = $env:USERPROFILE
  $leftovers = @()
  foreach ($r in @(@{label='AppData\Local';path=(Join-Path $h 'AppData\Local')},@{label='AppData\Roaming';path=(Join-Path $h 'AppData\Roaming')},@{label='ProgramData';path='C:\ProgramData'})) {
    if (-not (Test-Path -LiteralPath $r.path)) { continue }
    Get-ChildItem -LiteralPath $r.path -Directory -ErrorAction SilentlyContinue | Where-Object { ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0 } | ForEach-Object {
      if (Test-FolderMatchesInstalled $_.Name $installedTokens) { return }
      $bytes = [DiskMapEngine]::GetFolderSizeFast($_.FullName, 700)
      if ($bytes -lt 15728640) { return }
      $leftovers += [PSCustomObject]@{ name=$_.Name; location=$r.label; path=$_.FullName; sizeMB=[math]::Round($bytes/1MB,1); sizeGB=[math]::Round($bytes/1GB,2); lastModified=$_.LastWriteTime.ToString('yyyy-MM-dd'); daysOld=[int][math]::Floor(((Get-Date)-$_.LastWriteTime).TotalDays) }
    }
  }
  $leftovers = @($leftovers | Sort-Object sizeMB -Descending | Select-Object -First 25)
  $totalCacheGB = [math]::Round($totalCacheBytes / 1GB, 2)
  $totalLeftGB = [math]::Round((($leftovers | Measure-Object sizeMB -Sum).Sum) / 1024.0, 2)
  return @{ ok=$true; caches=$caches; leftovers=$leftovers; totalCacheGB=$totalCacheGB; totalLeftGB=$totalLeftGB; message="Detectados $totalCacheGB GB en cachés seguras y $($leftovers.Count) posibles restos ($totalLeftGB GB)." }
}

function Invoke-ActionJunkCleanCaches($body) {
  $ids = @($body.ids | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -Unique)
  if ($ids.Count -eq 0) { return @{ ok=$false; message='No seleccionaste ninguna categoría.' } }
  $defMap = @{}; foreach ($d in (Get-SafeCacheDefinitions)) { $defMap[$d.id] = $d }
  $freedBytes = [int64]0; $deletedCount = 0; $skippedCount = 0; $adminNeeded = $false
  foreach ($id in $ids) {
    if (-not $defMap.ContainsKey($id)) { continue }
    $def = $defMap[$id]
    if ($def.requiresAdmin -and -not $isAdmin) { $adminNeeded = $true; continue }
    foreach ($p in $def.paths) {
      if (-not (Test-Path -LiteralPath $p)) { continue }
      foreach ($it in (Get-ChildItem -LiteralPath $p -Force -ErrorAction SilentlyContinue)) {
        try {
          $sz = if ($it.PSIsContainer) { [DiskMapEngine]::GetFolderSizeFast($it.FullName, 800) } else { $it.Length }
          Remove-Item -LiteralPath $it.FullName -Recurse:$it.PSIsContainer -Force -ErrorAction Stop
          $freedBytes += $sz; $deletedCount++
        } catch { $skippedCount++ }
      }
    }
  }
  $freedMB = [math]::Round($freedBytes / 1MB, 1)
  $freedTxt = if ($freedMB -ge 1024) { "$([math]::Round($freedMB/1024.0,2)) GB" } else { "$freedMB MB" }
  $extra = if ($adminNeeded) { " (Windows Update requiere modo Admin)." } else { "" }
  return @{ ok=$true; freedMB=$freedMB; deletedCount=$deletedCount; skippedCount=$skippedCount; adminNeeded=$adminNeeded; message="Limpieza completada: $freedTxt liberados ($deletedCount elementos; $skippedCount en uso omitidos).$extra" }
}

function Invoke-ActionJunkRemoveLeftovers($body) {
  $paths = @($body.paths | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -Unique)
  if ($paths.Count -eq 0) { return @{ ok=$false; message='No seleccionaste ninguna carpeta.' } }
  $h = $env:USERPROFILE
  $allowedParents = @([System.IO.Path]::GetFullPath((Join-Path $h 'AppData\Local')),[System.IO.Path]::GetFullPath((Join-Path $h 'AppData\Roaming')),[System.IO.Path]::GetFullPath('C:\ProgramData'))
  $movedCount = 0; $failedCount = 0; $freedBytes = [int64]0
  foreach ($raw in $paths) {
    try {
      $full = [System.IO.Path]::GetFullPath([string]$raw).TrimEnd('\')
      $parent = [System.IO.Path]::GetDirectoryName($full)
      $leaf = [System.IO.Path]::GetFileName($full)
      $okP = $false; foreach ($ap in $allowedParents) { if ([string]::Equals($parent, $ap, [System.StringComparison]::OrdinalIgnoreCase)) { $okP = $true; break } }
      if (-not $okP -or ($ProtectedDataFolders -contains $leaf.ToLower()) -or -not (Test-Path -LiteralPath $full -PathType Container)) { $failedCount++; continue }
      $di = Get-Item -LiteralPath $full -Force
      if (($di.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { $failedCount++; continue }
      $sz = [DiskMapEngine]::GetFolderSizeFast($full, 1200)
      [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($full, [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs, [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin)
      $freedBytes += $sz; $movedCount++
    } catch { $failedCount++ }
  }
  $freedMB = [math]::Round($freedBytes / 1MB, 1)
  $freedTxt = if ($freedMB -ge 1024) { "$([math]::Round($freedMB/1024.0,2)) GB" } else { "$freedMB MB" }
  return @{ ok=($movedCount -gt 0); freedMB=$freedMB; movedCount=$movedCount; failedCount=$failedCount; message=if ($movedCount -gt 0) { "Enviadas $movedCount carpeta(s) a la Papelera (~$freedTxt)." } else { "No se pudieron mover las carpetas seleccionadas." } }
}

function Invoke-ActionOpenFolder($body) {
  $target = [string]$body.path
  if ([string]::IsNullOrWhiteSpace($target)) { return @{ ok=$false; message='Ruta no especificada.' } }
  try {
    $resolved = [System.IO.Path]::GetFullPath($target)
    if (-not (Test-Path -LiteralPath $resolved -PathType Container)) { return @{ ok=$false; message='La carpeta no existe.' } }
    Start-Process explorer.exe -ArgumentList "`"$resolved`""
    return @{ ok=$true; message="Carpeta abierta: $resolved" }
  } catch { return @{ ok=$false; message='No se pudo abrir la carpeta.' } }
}

function Read-StartupApprovedMap([string]$approvedPath) {
  $map = @{}
  $props = Get-ItemProperty $approvedPath -ErrorAction SilentlyContinue
  if ($props) {
    foreach ($p in $props.PSObject.Properties) {
      if ($p.Name -notmatch '^PS' -and $p.Value -and $p.Value.Length -gt 0) {
        $map[$p.Name] = (($p.Value[0] % 2) -eq 0)
      }
    }
  }
  return $map
}

function Get-FriendlyStartupInfo([string]$key, [string]$cmdOrPkg) {
  $label = $key
  $desc = 'Programa configurado para iniciar con Windows'
  $lk = $key.ToLower()

  if ($key -like 'GoogleChromeAutoLaunch*') { $label = 'Google Chrome (AutoLaunch)'; $desc = 'Precarga Chrome en segundo plano al encender' }
  elseif ($key -like 'MicrosoftEdgeAutoLaunch*') { $label = 'Microsoft Edge (AutoLaunch)'; $desc = 'Precarga Edge en segundo plano al encender' }
  elseif ($lk -eq 'ut') { $label = 'uTorrent'; $desc = 'Cliente de descargas BitTorrent' }
  elseif ($lk -eq 'com.overwolf.curseforge') { $label = 'CurseForge'; $desc = 'Gestor de mods para juegos (Overwolf)' }
  elseif ($lk -eq 'parsec.app.0') { $label = 'Parsec'; $desc = 'Escritorio remoto / streaming de baja latencia' }
  elseif ($lk -eq 'securityhealth') { $label = 'Windows Security (Defender)'; $desc = 'Protección antivirus de Windows (recomendado mantener activo)' }
  elseif ($lk -eq 'rtkauduservice') { $label = 'Realtek Audio Service'; $desc = 'Servicio de audio del PC (recomendado mantener activo)' }
  elseif ($lk -eq 'riot vanguard') { $label = 'Riot Vanguard'; $desc = 'Anticheat de Riot Games (necesario para VALORANT / LoL)' }
  elseif ($lk -eq 'radminvpn') { $label = 'Radmin VPN'; $desc = 'Red privada virtual para partidas LAN' }
  elseif ($lk -eq 'sunjavaupdatesched') { $label = 'Java Update Scheduler'; $desc = 'Comprobador automático de actualizaciones de Java' }
  elseif ($lk -eq 'adobeaamupdater-1.0') { $label = 'Adobe Updater'; $desc = 'Actualizador en segundo plano de Adobe' }
  elseif ($lk -eq 'adobe ccxprocess') { $label = 'Adobe CCX Process'; $desc = 'Componente auxiliar de Adobe Creative Cloud' }
  elseif ($lk -eq 'adobe creative cloud') { $label = 'Adobe Creative Cloud'; $desc = 'Panel y sincronización de Adobe Creative Cloud' }
  elseif ($lk -eq 'lync') { $label = 'Skype for Business / Lync'; $desc = 'Cliente de mensajería empresarial de Microsoft' }
  elseif ($lk -like '*bluestacks*') { $label = 'BlueStacks Services'; $desc = 'Servicios en segundo plano del emulador BlueStacks' }
  elseif ($lk -like '*hidhide*') { $label = 'HidHide Updater'; $desc = 'Actualizador de controlador virtual de mandos' }
  elseif ($KnownDescriptions.ContainsKey($lk)) { $desc = $KnownDescriptions[$lk] }
  elseif ($cmdOrPkg -and $cmdOrPkg -match '([^\\/"'']+)\.exe') {
    $exeBase = $Matches[1].ToLower()
    if ($KnownDescriptions.ContainsKey($exeBase)) { $desc = $KnownDescriptions[$exeBase] }
  }
  return @{ label = $label; desc = $desc }
}

function Invoke-ActionStartupList {
  $items = New-Object System.Collections.Generic.List[object]

  # 1, 2, 3: Registry Run keys (HKCU, HKLM 64-bit, HKLM 32-bit WOW6432Node)
  $regSources = @(
    @{ source='hkcu_run';   sourceLabel='Usuario';       reqAdmin=$false; runPath='HKCU:\Software\Microsoft\Windows\CurrentVersion\Run';             appPath='HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' },
    @{ source='hklm_run';   sourceLabel='Sistema';       reqAdmin=$true;  runPath='HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run';             appPath='HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' },
    @{ source='hklm_run32'; sourceLabel='Sistema 32-bit';reqAdmin=$true;  runPath='HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; appPath='HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run32' }
  )
  foreach ($rs in $regSources) {
    try {
      $runProps = Get-ItemProperty $rs.runPath -ErrorAction SilentlyContinue
      if (-not $runProps) { continue }
      $appMap = Read-StartupApprovedMap $rs.appPath
      foreach ($p in $runProps.PSObject.Properties) {
        if ($p.Name -match '^PS') { continue }
        $key = [string]$p.Name
        if ([string]::IsNullOrWhiteSpace($key)) { continue }
        $enabled = if ($appMap.ContainsKey($key)) { [bool]$appMap[$key] } else { $true }
        $info = Get-FriendlyStartupInfo $key ([string]$p.Value)
        $items.Add([PSCustomObject]@{
          key           = $key
          label         = $info.label
          desc          = $info.desc
          enabled       = $enabled
          source        = $rs.source
          sourceLabel   = $rs.sourceLabel
          requiresAdmin = [bool]$rs.reqAdmin
        })
      }
    } catch {}
  }

  # 4: Startup folders (User + All Users / ProgramData)
  $folderSources = @(
    @{ source='folder_user';   sourceLabel='Carpeta inicio';  reqAdmin=$false; dir=[Environment]::GetFolderPath('Startup');       appPath='HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder' },
    @{ source='folder_common'; sourceLabel='Carpeta sistema'; reqAdmin=$true;  dir=[Environment]::GetFolderPath('CommonStartup'); appPath='HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder' }
  )
  foreach ($fs in $folderSources) {
    try {
      if (-not $fs.dir -or -not (Test-Path -LiteralPath $fs.dir)) { continue }
      $appMap = Read-StartupApprovedMap $fs.appPath
      Get-ChildItem -LiteralPath $fs.dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'desktop.ini' } | ForEach-Object {
        $fname = [string]$_.Name
        $base = [string]$_.BaseName
        $enabled = if ($appMap.ContainsKey($fname)) { [bool]$appMap[$fname] } else { $true }
        $info = Get-FriendlyStartupInfo $base $fname
        $items.Add([PSCustomObject]@{
          key           = $fname
          label         = $info.label
          desc          = if ($info.desc -eq 'Programa configurado para iniciar con Windows') { "Acceso directo en carpeta de inicio ($fname)" } else { $info.desc }
          enabled       = $enabled
          source        = $fs.source
          sourceLabel   = $fs.sourceLabel
          requiresAdmin = [bool]$fs.reqAdmin
        })
      }
    } catch {}
  }

  # 5: UWP / Microsoft Store Startup Tasks (Task Manager -> Startup Apps)
  $uwpFriendly = @{
    'Microsoft.GamingApp'            = @{ label='Xbox App';                  desc='Aplicación de Xbox para PC y Game Pass' }
    'MSTeams'                        = @{ label='Microsoft Teams';           desc='Videollamadas y chat de Microsoft Teams' }
    'Microsoft.YourPhone'            = @{ label='Enlace Móvil (Phone Link)'; desc='Sincronización de teléfono con Windows' }
    'MicrosoftWindows.CrossDevice'   = @{ label='Dispositivos vinculados';   desc='Experiencia entre dispositivos de Windows' }
    'Microsoft.WindowsTerminal'      = @{ label='Windows Terminal';          desc='Terminal de comandos de Windows' }
    'Microsoft.StartExperiencesApp'  = @{ label='Microsoft Start (Widgets)'; desc='Noticias y widgets en segundo plano' }
    '5319275A.WhatsAppDesktop'       = @{ label='WhatsApp';                  desc='Mensajería WhatsApp Desktop (Microsoft Store)' }
    'SpotifyAB.SpotifyMusic'         = @{ label='Spotify (Store)';           desc='Reproductor de música Spotify (Microsoft Store)' }
    'Microsoft.Copilot'              = @{ label='Microsoft Copilot';         desc='Asistente Microsoft Copilot al iniciar sesión' }
    'Microsoft.OutlookForWindows'    = @{ label='Outlook (nuevo)';           desc='Correo Microsoft Outlook' }
    'Microsoft.Todo'                 = @{ label='Microsoft To Do';           desc='Lista de tareas de Microsoft' }
    'Disney.37853FC22B2CE'           = @{ label='Disney+';                   desc='Aplicación Disney+' }
  }
  try {
    $uwpRoot = 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData'
    if (Test-Path -LiteralPath $uwpRoot) {
      Get-ChildItem -LiteralPath $uwpRoot -ErrorAction SilentlyContinue | ForEach-Object {
        $pkg = [string]$_.PSChildName
        $pkgBase = ($pkg -split '_')[0]
        Get-ChildItem -LiteralPath $_.PSPath -ErrorAction SilentlyContinue | ForEach-Object {
          try {
            $taskName = [string]$_.PSChildName
            $props = Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue
            if ($null -eq $props -or $null -eq $props.State) { return }
            $st = [int]$props.State
            $enabled = ($st -eq 2 -or $st -eq 4)
            $uInfo = if ($uwpFriendly.ContainsKey($pkgBase)) {
              $uwpFriendly[$pkgBase]
            } else {
              $cleanName = ($pkgBase -replace '^[A-Za-z0-9]+\.', '' -replace 'Desktop$', '').Trim()
              if ([string]::IsNullOrWhiteSpace($cleanName)) { $cleanName = $pkgBase }
              @{ label = $cleanName; desc = "Aplicación de Microsoft Store ($taskName)" }
            }
            $items.Add([PSCustomObject]@{
              key           = "$pkg|$taskName"
              label         = $uInfo.label
              desc          = $uInfo.desc
              enabled       = $enabled
              source        = 'uwp'
              sourceLabel   = 'App Store'
              requiresAdmin = $false
            })
          } catch {}
        }
      }
    }
  } catch {}

  $sorted = @($items | Sort-Object @{E={$_.enabled};Descending=$true}, label)
  $activeCount = @($sorted | Where-Object { $_.enabled }).Count
  return @{ ok=$true; message="Apps de inicio: $activeCount activas de $($sorted.Count) (Registro, Carpetas y Store)."; items=$sorted }
}

function Invoke-ActionStartupToggle($body) {
  $key = [string]$body.key
  $source = if ($body -and $body.source) { [string]$body.source } else { 'hkcu_run' }
  $enable = [bool]$body.enabled
  $displayLabel = if ($body -and $body.label) { [string]$body.label } else { $key }
  $bytes = if ($enable) { [byte[]]@(2,0,0,0,0,0,0,0,0,0,0,0) } else { [byte[]]@(3,0,0,0,0,0,0,0,0,0,0,0) }

  if ($source -eq 'uwp') {
    $parts = $key -split '\|', 2
    if ($parts.Count -ne 2 -or [string]::IsNullOrWhiteSpace($parts[0]) -or [string]::IsNullOrWhiteSpace($parts[1])) {
      return @{ ok=$false; message='Identificador de app Store inválido.' }
    }
    if ($parts[0] -match '[\\/]' -or $parts[1] -match '[\\/]') {
      return @{ ok=$false; message='Ruta inválida.' }
    }
    $taskReg = "HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData\$($parts[0])\$($parts[1])"
    if (-not (Test-Path -LiteralPath $taskReg)) { return @{ ok=$false; message="No se encontró la tarea de inicio para '$displayLabel'." } }
    try {
      $newState = if ($enable) { 2 } else { 1 }
      Set-ItemProperty -LiteralPath $taskReg -Name 'State' -Value $newState -Type DWord
      return @{ ok=$true; key=$key; source=$source; enabled=$enable; message="Inicio automático $(if($enable){'activado'}else{'desactivado'}) para '$displayLabel'." }
    } catch { return @{ ok=$false; message="No se pudo cambiar el estado: $($_.Exception.Message)" } }
  }

  $approvedPath = switch ($source) {
    'hkcu_run'      { 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' }
    'hklm_run'      { 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' }
    'hklm_run32'    { 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run32' }
    'folder_user'   { 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder' }
    'folder_common' { 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder' }
    default         { '' }
  }
  if (-not $approvedPath) { return @{ ok=$false; message="Origen de inicio desconocido: '$source'." } }

  if ($approvedPath.StartsWith('HKLM:') -and -not $isAdmin) {
    return @{ ok=$false; requiresAdmin=$true; message="Cambiar '$displayLabel' requiere activar el modo Admin (botón arriba)." }
  }

  try {
    if (-not (Test-Path -LiteralPath $approvedPath)) { New-Item -Path $approvedPath -Force | Out-Null }
    Set-ItemProperty -LiteralPath $approvedPath -Name $key -Value $bytes -Type Binary
    return @{ ok=$true; key=$key; source=$source; enabled=$enable; message="Inicio automático $(if($enable){'activado'}else{'desactivado'}) para '$displayLabel'." }
  } catch {
    return @{ ok=$false; message="No se pudo cambiar el inicio de '$displayLabel': $($_.Exception.Message)" }
  }
}

function Invoke-ActionClosableApps {
  $items = @(
    Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -ne 'Idle' } | Group-Object ProcessName | ForEach-Object {
      $sample = $_.Group | Select-Object -First 1
      $meta = Get-ProcessMeta $sample $_.Name
      if (-not $meta.canKill) { return }
      $ramMB = [math]::Round((($_.Group | Measure-Object WorkingSet64 -Sum).Sum) / 1MB, 1)
      if ($ramMB -lt 15) { return }
      $winProc = $_.Group | Where-Object { -not [string]::IsNullOrWhiteSpace($_.MainWindowTitle) } | Select-Object -First 1
      [PSCustomObject]@{ name=$_.Name; count=$_.Count; ramMB=$ramMB; inBackground=($null -eq $winProc); title=if($winProc){$winProc.MainWindowTitle}else{''}; desc=$meta.desc }
    } | Sort-Object ramMB -Descending | Select-Object -First 25
  )
  $bgCount = @($items | Where-Object { $_.inBackground }).Count
  return @{ ok=$true; apps=$items; message="$($items.Count) aplicaciones cerrables ($bgCount en segundo plano)." }
}

function Invoke-ActionKillBatch($body) {
  $names = @($body.names | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -Unique)
  if ($names.Count -eq 0) { return @{ ok=$false; message='No seleccionaste ninguna app.' } }
  $closedApps = 0; $closedInst = 0; $freedBytes = [int64]0
  foreach ($n in $names) {
    $name = [string]$n
    if (-not (Test-IsClosableUserProcess $name)) { continue }
    $procs = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
    if ($procs.Count -eq 0) { continue }
    $appBytes = ($procs | Measure-Object WorkingSet64 -Sum).Sum
    $did = $false
    foreach ($p in $procs) { try { Stop-Process -Id $p.Id -Force -ErrorAction Stop; $closedInst++; $did = $true } catch {} }
    if ($did) { $closedApps++; $freedBytes += $appBytes }
  }
  $freedMB = [math]::Round($freedBytes / 1MB, 1)
  return @{ ok=($closedApps -gt 0); message=if ($closedApps -gt 0) { "Cerradas $closedApps app(s) (~$freedMB MB liberados)." } else { "No se pudieron cerrar las apps seleccionadas." } }
}

function Invoke-ActionKillProcess($body) {
  $name = [string]$body.name
  if ([string]::IsNullOrWhiteSpace($name) -or -not (Test-IsClosableUserProcess $name)) { return @{ ok=$false; message="Proceso protegido o no válido." } }
  return Invoke-ActionKillBatch @{ names = @($name) }
}

function Invoke-ActionPingSample {
  $gw = $script:netConfig.gateway
  $defs = @()
  if ($gw) { $defs += @{ label='Router local'; host=$gw } }
  $defs += @{ label='Cloudflare'; host='1.1.1.1' }
  $defs += @{ label='Google'; host='8.8.8.8' }
  $msArr = [DiskMapEngine]::PingManyParallel([string[]]@($defs | ForEach-Object { $_.host }), 1100)
  $targets = @()
  for ($i = 0; $i -lt $defs.Count; $i++) {
    $targets += [ordered]@{ label=$defs[$i].label; host=$defs[$i].host; ms=if($msArr[$i] -ge 0){$msArr[$i]}else{$null} }
  }
  return @{ ok=$true; time=(Get-Date).ToString('HH:mm:ss'); targets=$targets }
}

function Invoke-ActionSpeedTest($body) {
  try {
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    $sizeMB = if ($body -and $body.sizeMB) { [math]::Min(10, [math]::Max(1, [int]$body.sizeMB)) } else { 3 }
    $req = [System.Net.HttpWebRequest]::Create("https://speed.cloudflare.com/__down?bytes=$($sizeMB * 1000000)")
    $req.Timeout = 15000; $req.ReadWriteTimeout = 15000; $req.UserAgent = "MonitorPC/$AppVersion"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $resp = $req.GetResponse(); $stream = $resp.GetResponseStream()
    $buf = New-Object byte[] 65536; $totalRead = [int64]0
    while (($read = $stream.Read($buf, 0, $buf.Length)) -gt 0) { $totalRead += $read }
    $sw.Stop(); $stream.Close(); $resp.Close()
    $sec = [math]::Max(0.05, $sw.Elapsed.TotalSeconds)
    $mbps = [math]::Round((($totalRead * 8.0) / 1000000.0) / $sec, 1)
    $mbs = [math]::Round(($totalRead / 1MB) / $sec, 2)
    return @{ ok=$true; time=(Get-Date).ToString('HH:mm:ss'); mbps=$mbps; mbs=$mbs; seconds=[math]::Round($sec,2); signalPct=$script:wlanInfo.signalPct; band=$script:wlanInfo.band; message="Descarga: $mbps Mbps ($mbs MB/s)." }
  } catch { return @{ ok=$false; message="Error en test de velocidad: $($_.Exception.Message)" } }
}

function Invoke-ActionFlushDns {
  if (-not $isAdmin) { return @{ ok=$false; requiresAdmin=$true; message="Limpiar la caché DNS requiere modo Administrador." } }
  Clear-DnsClientCache
  return @{ ok=$true; message='Caché DNS limpiada correctamente.' }
}

function Invoke-ActionSetDns($body) {
  if (-not $isAdmin) { return @{ ok=$false; requiresAdmin=$true; message="Cambiar los DNS requiere modo Administrador." } }
  $preset = [string]$body.preset; $iface = $script:lastNet.adapter
  if (-not $iface -or $iface -eq 'Sin red') { return @{ ok=$false; message='No hay adaptador de red activo.' } }
  switch ($preset) {
    'cloudflare' { Set-DnsClientServerAddress -InterfaceAlias $iface -ServerAddresses ('1.1.1.1','1.0.0.1'); $msg = "DNS cambiados a Cloudflare (1.1.1.1) en '$iface'." }
    'google'     { Set-DnsClientServerAddress -InterfaceAlias $iface -ServerAddresses ('8.8.8.8','8.8.4.4'); $msg = "DNS cambiados a Google (8.8.8.8) en '$iface'." }
    'auto'       { Set-DnsClientServerAddress -InterfaceAlias $iface -ResetServerAddresses; $msg = "DNS restaurados a Automático en '$iface'." }
    default      { return @{ ok=$false; message='Preset no válido.' } }
  }
  Clear-DnsClientCache -ErrorAction SilentlyContinue
  $script:netConfig = Get-NetConfigInfo; $script:netConfigAt = [DateTime]::UtcNow
  return @{ ok=$true; message=$msg; dns=@($script:netConfig.dns) }
}

function Invoke-ActionRestartNet {
  if (-not $isAdmin) { return @{ ok=$false; requiresAdmin=$true; message="Reiniciar el adaptador requiere modo Administrador." } }
  $iface = $script:lastNet.adapter
  if (-not $iface -or $iface -eq 'Sin red') { return @{ ok=$false; message='No hay adaptador de red activo.' } }
  Restart-NetAdapter -Name $iface -Confirm:$false
  return @{ ok=$true; message="Adaptador '$iface' reiniciado." }
}

# === INSTALLED APPS & UNINSTALLER ===
function Decode-Rot13([string]$s) {
  $chars = $s.ToCharArray()
  for ($i = 0; $i -lt $chars.Length; $i++) {
    $c = [int]$chars[$i]
    if ($c -ge 65 -and $c -le 90) { $chars[$i] = [char]((($c - 65 + 13) % 26) + 65) }
    elseif ($c -ge 97 -and $c -le 122) { $chars[$i] = [char]((($c - 97 + 13) % 26) + 97) }
  }
  return -join $chars
}

function Get-UserAssistUsageMap {
  $map = @{}
  foreach ($g in @('{CEBFF5CD-ACE2-4F4F-9178-9926F41749EA}','{F4E57C4B-2036-45F0-A9AB-443BCFE33D9F}')) {
    $props = Get-ItemProperty "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\UserAssist\$g\Count" -ErrorAction SilentlyContinue
    if (-not $props) { continue }
    foreach ($p in $props.PSObject.Properties) {
      if ($p.Name -match '^PS') { continue }
      $val = $p.Value
      if (-not ($val -is [byte[]] -and $val.Length -ge 68)) { continue }
      $decRaw = Decode-Rot13 $p.Name
      if ([string]::IsNullOrWhiteSpace($decRaw)) { continue }
      $dec = $decRaw.ToLower()
      $runs = [BitConverter]::ToInt32($val, 4)
      $ft = [BitConverter]::ToInt64($val, 60)
      $dt = if ($ft -gt 0) { try { [DateTime]::FromFileTime($ft) } catch { $null } } else { $null }
      if ($null -eq $dt -or $dt.Year -lt 2015) { continue }
      $leaf = ''; try { $leaf = [System.IO.Path]::GetFileNameWithoutExtension($dec) } catch {}
      $keys = @(); if ($leaf.Length -ge 3) { $keys += $leaf }
      foreach ($w in ($dec -split '[^a-z0-9]+')) {
        if ($w.Length -ge 4 -and $w -notin @('program','files','users','appdata','local','roaming','windows','microsoft','common','desktop','programs','start','menu','update','launcher','client','setup','installer','bin','x64','x86','exe','lnk')) { $keys += $w }
      }
      foreach ($k in ($keys | Select-Object -Unique)) {
        if (-not $map.ContainsKey($k)) { $map[$k] = @{ runs=$runs; lastRun=$dt } }
        else { $map[$k].runs += $runs; if ($dt -gt $map[$k].lastRun) { $map[$k].lastRun = $dt } }
      }
    }
  }
  return $map
}

function Get-RealAppSizeMB([string]$name, [string]$installLoc, [string]$displayIcon, [double]$regSizeMB) {
  if ($regSizeMB -gt 0) { return $regSizeMB }
  $cacheKey = $name.ToLower()
  if ($script:appSizeCache.ContainsKey($cacheKey)) { return $script:appSizeCache[$cacheKey] }
  $candidateDir = ''
  if (-not [string]::IsNullOrWhiteSpace($installLoc)) {
    $cleanLoc = $installLoc.Trim().Trim('"').TrimEnd('\')
    if ($cleanLoc -and (Test-Path -LiteralPath $cleanLoc -PathType Container) -and $cleanLoc -notmatch '^[A-Z]:\\($|Windows$|Program Files$|Program Files \(x86\)$|Users\\[^\\]+$)') { $candidateDir = $cleanLoc }
  }
  if (-not $candidateDir) {
    $steamRoot = Get-SteamRootPath
    if ($steamRoot) {
      $directSteam = Join-Path (Join-Path $steamRoot 'steamapps\common') (($name -replace '[™®©:]','').Trim())
      if (Test-Path -LiteralPath $directSteam -PathType Container) { $candidateDir = $directSteam }
    }
  }
  if (-not $candidateDir -and -not [string]::IsNullOrWhiteSpace($displayIcon)) {
    $ico = ($displayIcon.Trim().Trim('"') -replace ',\d+$','').Trim()
    if ($ico -and (Test-Path -LiteralPath $ico -PathType Leaf)) {
      $dir = Split-Path -Parent $ico
      if ($dir -and $dir -notmatch '^[A-Z]:\\($|Windows|Program Files$|Program Files \(x86\)$|.*\\Steam\\steam\\games|.*\\Common Files|.*\\System32)') { $candidateDir = $dir }
    }
  }
  $measuredMB = if ($candidateDir) { [math]::Round(([DiskMapEngine]::GetFolderSizeFast($candidateDir, 500)) / 1MB, 1) } else { 0 }
  $script:appSizeCache[$cacheKey] = $measuredMB
  return $measuredMB
}

function Get-ProtectedAppDetails([string]$name, [string]$pub, $startupKeys, $approvedMap) {
  $desc = ''; $startupKey = $null; $startupEnabled = $null
  if ($name -match 'Visual C\+\+') { $desc = 'Librería esencial de Microsoft requerida por juegos y programas (no desinstalar)' }
  elseif ($name -match 'Desktop Runtime|\.NET') { $desc = 'Motor .NET necesario para ejecutar aplicaciones modernas de Windows (esencial)' }
  elseif ($name -match 'Update Health Tools') { $desc = 'Herramienta interna de Windows Update (esencial)' }
  elseif ($name -match 'Compatibility Fix Database') { $desc = 'Base interna de compatibilidad de Windows (esencial)' }
  elseif ($name -match '^Microsoft Edge') { $desc = 'Navegador integrado de Windows — puedes deshabilitar su inicio automático'; $startupKey = ($startupKeys | Where-Object { $_ -like 'MicrosoftEdgeAutoLaunch*' } | Select-Object -First 1) }
  elseif ($name -match '^AMD Software|NVIDIA') { $desc = 'Controladores gráficos del equipo — no desinstalar'; $startupKey = ($startupKeys | Where-Object { $_ -eq 'AMDNoiseSuppression' } | Select-Object -First 1) }
  elseif ($name -match 'Realtek|DTS') { $desc = 'Controlador de audio/red del equipo (esencial)' }
  elseif ($name -match 'ELAN|Synaptics') { $desc = 'Controlador del panel táctil (touchpad) (esencial)' }
  else { $desc = if ($pub) { "Componente protegido del sistema ($pub)" } else { 'Componente protegido del sistema' } }
  if ($startupKey) { $startupEnabled = if ($approvedMap.ContainsKey($startupKey)) { [bool]$approvedMap[$startupKey] } else { $true } }
  return @{ desc=$desc; startupKey=$startupKey; startupEnabled=$startupEnabled }
}

function Invoke-ActionInstalledApps($body) {
  $force = ($body -and [bool]$body.force)
  if (-not $force -and (Test-Path -LiteralPath $script:appsCachePath)) {
    try {
      $cItem = Get-Item -LiteralPath $script:appsCachePath -ErrorAction SilentlyContinue
      if ($cItem -and ((Get-Date) - $cItem.LastWriteTime).TotalHours -lt 2) {
        $rawCache = [System.IO.File]::ReadAllText($script:appsCachePath, [System.Text.Encoding]::UTF8)
        if ($rawCache -and $rawCache -notmatch 'Ã|Â') {
          $cached = $rawCache | ConvertFrom-Json
          if ($cached -and $cached.apps) {
            return @{ ok=$true; apps=@($cached.apps); cached=$true; message="$($cached.apps.Count) programas instalados." }
          }
        }
      }
    } catch {}
  }

  $runProps = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue
  $startupKeys = if ($runProps) { @($runProps.PSObject.Properties.Name | Where-Object { $_ -notmatch '^PS' }) } else { @() }
  $approvedProps = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' -ErrorAction SilentlyContinue
  $approvedMap = @{}
  if ($approvedProps) {
    foreach ($p in $approvedProps.PSObject.Properties) {
      if ($p.Name -notmatch '^PS' -and $p.Value -and $p.Value.Length -gt 0) { $approvedMap[$p.Name] = (($p.Value[0] % 2) -eq 0) }
    }
  }

  # Include real Steam LastPlayed dates so Steam games report accurate usage!
  $steamDates = @{}
  try {
    foreach ($g in @(Get-DiscoveredGames)) {
      if ($g -and $g.platform -eq 'Steam' -and $g.lastUnix -gt 0 -and $g.name) {
        try { $steamDates[([string]$g.name -replace '[™®©]','').ToLower().Trim()] = [DateTimeOffset]::FromUnixTimeSeconds($g.lastUnix).LocalDateTime } catch {}
      }
    }
  } catch {}

  $uaMap = @{}
  try { $uaMap = Get-UserAssistUsageMap } catch {}

  $runningNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
  Get-Process -ErrorAction SilentlyContinue | ForEach-Object {
    if ($_.ProcessName) { [void]$runningNames.Add(([string]$_.ProcessName).ToLower()) }
  }

  $recentAppData = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
  $cutoffRecent = (Get-Date).AddDays(-14)
  foreach ($ad in @((Join-Path $env:USERPROFILE 'AppData\Local'), (Join-Path $env:USERPROFILE 'AppData\Roaming'))) {
    if (Test-Path -LiteralPath $ad) {
      Get-ChildItem -LiteralPath $ad -Directory -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $cutoffRecent } | ForEach-Object {
        if (-not $_.Name) { return }
        $n = ([string]$_.Name).ToLower().TrimStart('.'); [void]$recentAppData.Add($n)
        foreach ($w in ($n -split '[^a-z0-9]+')) { if ($w.Length -ge 4) { [void]$recentAppData.Add($w) } }
      }
    }
  }

  $seen = @{}; $apps = @(); $now = Get-Date
  foreach ($rp in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*','HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*')) {
    Get-ItemProperty $rp -ErrorAction SilentlyContinue | ForEach-Object {
      try {
        if (-not $_.DisplayName -or $_.SystemComponent -eq 1 -or $_.ReleaseType -match 'Update|Hotfix|Security Update' -or [string]::IsNullOrWhiteSpace([string]$_.UninstallString)) { return }
        $name = ([string]$_.DisplayName).Trim()
        if ([string]::IsNullOrWhiteSpace($name)) { return }
        $nameKey = $name.ToLower()
        if ($seen.ContainsKey($nameKey)) { return }
        $seen[$nameKey] = $true
        $pub = ([string]$_.Publisher).Trim(); $ver = ([string]$_.DisplayVersion).Trim()
        $regSizeMB = 0
        if ($_.EstimatedSize) { try { $regSizeMB = [math]::Round([double]$_.EstimatedSize / 1024.0, 1) } catch {} }
        $sizeMB = Get-RealAppSizeMB $name ([string]$_.InstallLocation) ([string]$_.DisplayIcon) $regSizeMB
        $rawDate = ([string]$_.InstallDate).Trim(); $normDate = ''
        if ($rawDate -match '^(\d{4})(\d{2})(\d{2})$') { $normDate = "$($Matches[1])-$($Matches[2])-$($Matches[3])" }
        elseif ($rawDate -match '^(\d{1,2})/(\d{1,2})/(\d{4})$') { $normDate = "$($Matches[3])-$($Matches[1].PadLeft(2,'0'))-$($Matches[2].PadLeft(2,'0'))" }

        $isProt = ($name -match '^(Microsoft Visual C\+\+|Microsoft \.NET|Microsoft Windows|Windows Software|Microsoft Edge|Microsoft Update|AMD |NVIDIA |Realtek|ELAN|Synaptics|HP System|HP Support|DTS )') -or ($pub -match '^(ELAN Microelectronics|Realtek Semiconductor)')
        $protInfo = if ($isProt) { Get-ProtectedAppDetails $name $pub $startupKeys $approvedMap } else { @{ desc=''; startupKey=$null; startupEnabled=$null } }

        $matchTokens = New-Object System.Collections.Generic.List[string]
        foreach ($w in ($nameKey -split '[^a-z0-9]+')) {
          if ($w.Length -ge 4 -and $w -notin @('adobe','microsoft','google','games','studio','client','launcher','software','update','edition','windows','64bit','32bit','2020','2021','2022','2023','2024','2025','2026')) { $matchTokens.Add($w) }
        }
        $iconPath = ([string]$_.DisplayIcon).Trim().Trim('"') -replace ',\d+$',''
        if ($iconPath -match '\.exe$') {
          try {
            $ieRaw = [System.IO.Path]::GetFileNameWithoutExtension($iconPath)
            if (-not [string]::IsNullOrWhiteSpace($ieRaw) -and $ieRaw.Length -ge 3) { $matchTokens.Add($ieRaw.ToLower()) }
          } catch {}
        }
        $instLocClean = ([string]$_.InstallLocation).Trim().Trim('"').TrimEnd('\')
        if (-not [string]::IsNullOrWhiteSpace($instLocClean) -and $instLocClean.Length -gt 2) {
          try {
            $llRaw = Split-Path -Leaf $instLocClean -ErrorAction SilentlyContinue
            if (-not [string]::IsNullOrWhiteSpace($llRaw) -and $llRaw.Length -ge 4) { $matchTokens.Add($llRaw.ToLower()) }
          } catch {}
        }

        $isRunningNow = $false; foreach ($t in $matchTokens) { if ($runningNames.Contains($t)) { $isRunningNow = $true; break } }
        $bestLastRun = $null; $totalRuns = 0
        $cleanKey = ($name -replace '[™®©]','').ToLower().Trim()
        if ($steamDates.ContainsKey($cleanKey)) { $bestLastRun = $steamDates[$cleanKey] }
        foreach ($t in ($matchTokens | Select-Object -Unique)) {
          if ($uaMap.ContainsKey($t)) {
            $totalRuns += $uaMap[$t].runs
            if ($null -eq $bestLastRun -or $uaMap[$t].lastRun -gt $bestLastRun) { $bestLastRun = $uaMap[$t].lastRun }
          }
        }
        $hasRecentData = $false; foreach ($t in $matchTokens) { if ($recentAppData.Contains($t)) { $hasRecentData = $true; break } }

        $daysSinceUsed = 999; $usageLabel = 'Sin uso registrado'; $isLowUse = $false
        if ($isRunningNow) { $daysSinceUsed = 0; $usageLabel = 'En uso ahora' }
        elseif ($null -ne $bestLastRun) {
          $daysSinceUsed = [int][math]::Floor(($now - $bestLastRun).TotalDays)
          if ($daysSinceUsed -le 14) { $usageLabel = if ($daysSinceUsed -eq 0) { 'Usado hoy' } else { "Usado hace $daysSinceUsed d" } }
          else { $usageLabel = "Último uso hace $daysSinceUsed d"; $isLowUse = $true }
        } elseif ($hasRecentData) { $daysSinceUsed = 7; $usageLabel = 'Actividad reciente' }
        else { $usageLabel = if ($normDate) { "Sin uso registrado · inst. $normDate" } else { 'Sin uso registrado' }; $isLowUse = $true }

        $apps += [PSCustomObject]@{
          id=[System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes([string]$_.PSPath)); name=$name; publisher=$pub; version=$ver; installDate=$normDate;
          sizeMB=$sizeMB; sizeGB=[math]::Round($sizeMB/1024.0,2); isProtected=[bool]$isProt; infoDesc=$protInfo.desc; startupKey=$protInfo.startupKey;
          startupEnabled=$protInfo.startupEnabled; daysSinceUsed=$daysSinceUsed; usageLabel=$usageLabel; isLowUse=[bool]($isLowUse -and -not $isProt)
        }
      } catch {}
    }
  }
  $sorted = @($apps | Sort-Object @{E={$_.sizeMB};Descending=$true}, name)
  $resObj = @{ ok=$true; apps=$sorted; message="$($sorted.Count) programas instalados." }
  try { [System.IO.File]::WriteAllText($script:appsCachePath, ($resObj | ConvertTo-Json -Depth 4 -Compress), [System.Text.Encoding]::UTF8) } catch {}
  return $resObj
}

function Invoke-ActionUninstallApp($body) {
  if (Test-Path -LiteralPath $script:appsCachePath) { Remove-Item -LiteralPath $script:appsCachePath -Force -ErrorAction SilentlyContinue }
  $id = [string]$body.id
  if ([string]::IsNullOrWhiteSpace($id)) { return @{ ok=$false; message='Programa no especificado.' } }
  try { $psPath = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($id)) } catch { return @{ ok=$false; message='ID inválido.' } }
  $allowed = @('Microsoft.PowerShell.Core\Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\','Microsoft.PowerShell.Core\Registry::HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\','Microsoft.PowerShell.Core\Registry::HKEY_CURRENT_USER\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\')
  $okP = $false; foreach ($pref in $allowed) { if ($psPath.StartsWith($pref, [System.StringComparison]::OrdinalIgnoreCase)) { $okP = $true; break } }
  if (-not $okP -or -not (Test-Path -LiteralPath $psPath)) { return @{ ok=$false; message='Registro no encontrado.' } }
  $item = Get-ItemProperty -LiteralPath $psPath -ErrorAction SilentlyContinue
  $name = ([string]$item.DisplayName).Trim(); $cmd = ([string]$item.UninstallString).Trim()
  try {
    if ($cmd -match '(?i)msiexec(\.exe)?') { $a = ($cmd -replace '(?i)^"?.*?msiexec(\.exe)?"?\s*','') -replace '(?i)/I\s*\{','/X{'; Start-Process 'msiexec.exe' -ArgumentList $a }
    elseif ($cmd -match '^"([^"]+)"\s*(.*)$') { if ($Matches[2].Trim()) { Start-Process $Matches[1] -ArgumentList $Matches[2].Trim() } else { Start-Process $Matches[1] } }
    elseif ($cmd -match '^([^\s]+\.exe)\s*(.*)$') { if ($Matches[2].Trim()) { Start-Process $Matches[1] -ArgumentList $Matches[2].Trim() } else { Start-Process $Matches[1] } }
    else { Start-Process 'cmd.exe' -ArgumentList "/c $cmd" }
    return @{ ok=$true; message="Desinstalador oficial abierto para '$name'." }
  } catch { return @{ ok=$false; message="Error abriendo desinstalador: $($_.Exception.Message)" } }
}

# === GAME MODE ===
function Get-CustomGames {
  if (-not (Test-Path -LiteralPath $script:customGamesPath)) { return @() }
  try {
    $raw = [System.IO.File]::ReadAllText($script:customGamesPath, [System.Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
    return @($raw | ConvertFrom-Json)
  } catch { return @() }
}

function Save-CustomGames($list) {
  [System.IO.File]::WriteAllText($script:customGamesPath, (@($list) | ConvertTo-Json -Depth 4), [System.Text.Encoding]::UTF8)
}

function Get-DiscoveredGames {
  $games = @(); $map = @{}; $seenNames = @{}
  $fixedRoots = @([System.IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady } | ForEach-Object { $_.Name.TrimEnd('\') })
  if ($fixedRoots.Count -eq 0) { $fixedRoots = @('C:') }

  # 1. Steam (dynamic from Registry + libraryfolders.vdf across all drives)
  try {
    $steamRoot = Get-SteamRootPath
    if ($steamRoot) {
      $libCache = Join-Path $steamRoot 'appcache\librarycache'
      $steamRoots = New-Object System.Collections.Generic.List[string]
      if (Test-Path -LiteralPath (Join-Path $steamRoot 'steamapps')) { $steamRoots.Add((Join-Path $steamRoot 'steamapps')) }
      $vdfPath = Join-Path $steamRoot 'steamapps\libraryfolders.vdf'
      if (Test-Path -LiteralPath $vdfPath) {
        $vdf = [System.IO.File]::ReadAllText($vdfPath, [System.Text.Encoding]::UTF8)
        foreach ($m in [regex]::Matches($vdf, '"path"\s+"([^"]+)"')) {
          try {
            $sa = Join-Path ($m.Groups[1].Value -replace '\\\\','\') 'steamapps'
            if ((Test-Path -LiteralPath $sa) -and -not ($steamRoots -contains $sa)) { $steamRoots.Add($sa) }
          } catch {}
        }
      }
      foreach ($steamApps in $steamRoots) {
        Get-ChildItem -LiteralPath $steamApps -Filter 'appmanifest_*.acf' -ErrorAction SilentlyContinue | ForEach-Object {
          try {
            $raw = [System.IO.File]::ReadAllText($_.FullName, [System.Text.Encoding]::UTF8)
            $appid = if ($raw -match '"appid"\s+"(\d+)"') { $Matches[1] } else { '' }
            $name = if ($raw -match '"name"\s+"([^"]+)"') { ([string]$Matches[1]).Trim() } else { '' }
            $installDir = if ($raw -match '"installdir"\s+"([^"]+)"') { $Matches[1] } else { '' }
            $sizeBytes = if ($raw -match '"SizeOnDisk"\s+"(\d+)"') { [int64]$Matches[1] } else { 0 }
            $lastUnix = if ($raw -match '"LastPlayed"\s+"(\d+)"') { [int64]$Matches[1] } else { 0 }
            if ([string]::IsNullOrWhiteSpace($name) -or $name -match 'Wallpaper Engine|Proton|Steamworks|Redistributable|Steam Linux') { return }
            $coverPath = ''
            if ($appid -and (Test-Path -LiteralPath $libCache)) {
              foreach ($c in @((Join-Path $libCache "${appid}_library_600x900.jpg"),(Join-Path $libCache "${appid}\library_600x900.jpg"),(Join-Path $libCache "${appid}\library_capsule.jpg"),(Join-Path $libCache "${appid}_header.jpg"),(Join-Path $libCache "${appid}\library_header.jpg"),(Join-Path $libCache "${appid}\header.jpg"))) {
                if (Test-Path -LiteralPath $c) { $coverPath = $c; break }
              }
              if (-not $coverPath -and (Test-Path -LiteralPath (Join-Path $libCache $appid))) {
                $found = Get-ChildItem -LiteralPath (Join-Path $libCache $appid) -Filter '*.jpg' -Recurse -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '600x900|library_capsule|library_header|header' } | Sort-Object @{E={if($_.Name -match '600x900|capsule'){0}else{1}}} | Select-Object -First 1
                if ($found) { $coverPath = $found.FullName }
              }
            }
            $lastDate = ''; if ($lastUnix -gt 0) { try { $lastDate = [DateTimeOffset]::FromUnixTimeSeconds($lastUnix).LocalDateTime.ToString('yyyy-MM-dd') } catch {} }
            $id = "steam_$appid"
            $obj = [PSCustomObject]@{ id=$id; name=$name; platform='Steam'; sizeGB=[math]::Round($sizeBytes/1GB,2); lastPlayed=$lastDate; lastUnix=$lastUnix; hasCover=(-not [string]::IsNullOrWhiteSpace($coverPath)); coverPath=$coverPath; launchType='steam'; launchArg="steam://rungameid/$appid"; installDir=if($installDir){Join-Path (Join-Path $steamApps 'common') $installDir}else{''}; procHint=''; isCustom=$false; accent='#6f96a6' }
            $games += $obj; $map[$id] = $obj; $seenNames[$name.ToLower()] = $true
          } catch {}
        }
      }
    }
  } catch {}

  # 2. Epic Games (Manifests + Epic Games folders across all fixed drives)
  try {
    $epicManifestDir = 'C:\ProgramData\Epic\EpicGamesLauncher\Data\Manifests'
    if (Test-Path -LiteralPath $epicManifestDir) {
      Get-ChildItem -LiteralPath $epicManifestDir -Filter '*.item' -ErrorAction SilentlyContinue | ForEach-Object {
        try {
          $j = [System.IO.File]::ReadAllText($_.FullName, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
          $dName = ([string]$j.DisplayName).Trim()
          $iLoc = ([string]$j.InstallLocation).Trim()
          if ([string]::IsNullOrWhiteSpace($dName) -or [string]::IsNullOrWhiteSpace($iLoc) -or -not (Test-Path -LiteralPath $iLoc) -or $seenNames.ContainsKey($dName.ToLower())) { return }
          $id = "epic_" + (([string]$j.AppName) -replace '[^a-zA-Z0-9_]','')
          $exeFull = if ($j.LaunchExecutable) { Join-Path $iLoc ([string]$j.LaunchExecutable) } else { '' }
          $pHint = ''; if ($exeFull) { try { $pHint = [System.IO.Path]::GetFileNameWithoutExtension($exeFull) } catch {} }
          $obj = [PSCustomObject]@{ id=$id; name=$dName; platform='Epic Games'; sizeGB=[math]::Round([double]$j.InstallSize/1GB,2); lastPlayed=''; lastUnix=150; hasCover=$false; coverPath=''; launchType=if($j.CatalogNamespace -and $j.CatalogItemId -and $j.AppName){'uri'}else{'exe'}; launchExe=$exeFull; launchArg=if($j.CatalogNamespace -and $j.CatalogItemId -and $j.AppName){"com.epicgames.launcher://apps/$($j.CatalogNamespace)%3A$($j.CatalogItemId)%3A$($j.AppName)?action=launch&silent=true"}else{''}; installDir=$iLoc; procHint=$pHint; isCustom=$false; accent='#8a85a8' }
          $games += $obj; $map[$id] = $obj; $seenNames[$dName.ToLower()] = $true
        } catch {}
      }
    }
    $epicRoots = @('C:\Program Files\Epic Games','C:\Program Files (x86)\Epic Games') + ($fixedRoots | ForEach-Object { "$_\Epic Games" })
    foreach ($epicRoot in ($epicRoots | Select-Object -Unique)) {
      if (-not (Test-Path -LiteralPath $epicRoot)) { continue }
      Get-ChildItem -LiteralPath $epicRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        try {
          $dir = $_.FullName; $fn = ([string]$_.Name).Trim()
          if ([string]::IsNullOrWhiteSpace($fn)) { return }
          $mainExe = Get-ChildItem -LiteralPath $dir -Recurse -Depth 3 -Filter '*.exe' -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch 'Crash|Unins|Redist|Prereq|EAC|Setup|Helper|Launcher|Updater' } | Sort-Object Length -Descending | Select-Object -First 1
          if (-not $mainExe) { return }
          $pretty = switch ($fn.ToLower()) { 'rocketleague' { 'Rocket League' } default { $fn } }
          if ($seenNames.ContainsKey($pretty.ToLower())) { return }
          $id = "epicdir_" + ($fn.ToLower() -replace '[^a-z0-9]','')
          $obj = [PSCustomObject]@{ id=$id; name=$pretty; platform='Epic Games'; sizeGB=[math]::Round(([DiskMapEngine]::GetFolderSizeFast($dir, 450))/1GB,2); lastPlayed=''; lastUnix=140; hasCover=$false; coverPath=''; launchType='exe'; launchExe=$mainExe.FullName; launchArg=''; installDir=$dir; procHint=$mainExe.BaseName; isCustom=$false; accent='#7b8fa8' }
          $games += $obj; $map[$id] = $obj; $seenNames[$pretty.ToLower()] = $true
        } catch {}
      }
    }
  } catch {}

  # 3. Xbox / PC Game Pass games across all fixed drives (<Drive>:\XboxGames\*)
  try {
    foreach ($drv in $fixedRoots) {
      $xbRoot = "$drv\XboxGames"
      if (-not (Test-Path -LiteralPath $xbRoot -PathType Container)) { continue }
      Get-ChildItem -LiteralPath $xbRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        try {
          $dir = $_.FullName; $gName = ([string]$_.Name).Trim()
          if ([string]::IsNullOrWhiteSpace($gName) -or $seenNames.ContainsKey($gName.ToLower())) { return }
          $contentDir = Join-Path $dir 'Content'
          $searchDir = if (Test-Path -LiteralPath $contentDir -PathType Container) { $contentDir } else { $dir }
          $mainExe = Get-ChildItem -LiteralPath $searchDir -Recurse -Depth 3 -Filter '*.exe' -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch 'Crash|Unins|Redist|Helper|Bootstrap|Updater|EAC|Setup' } | Sort-Object Length -Descending | Select-Object -First 1
          if (-not $mainExe) { return }
          $id = 'xbox_' + ($gName.ToLower() -replace '[^a-z0-9]','')
          $pHint = if ($gName -match 'Minecraft') { 'javaw' } else { $mainExe.BaseName }
          $obj = [PSCustomObject]@{ id=$id; name=$gName; platform='Xbox / PC'; sizeGB=[math]::Round(([DiskMapEngine]::GetFolderSizeFast($dir, 450))/1GB,2); lastPlayed=''; lastUnix=135; hasCover=$false; coverPath=''; launchType='exe'; launchExe=$mainExe.FullName; launchArg=''; installDir=$dir; procHint=$pHint; isCustom=$false; accent='#6c9c78' }
          $games += $obj; $map[$id] = $obj; $seenNames[$gName.ToLower()] = $true
        } catch {}
      }
    }
  } catch {}

  # 4. Riot Games (League of Legends / VALORANT across all fixed drives)
  try {
    $riotExe = ''
    foreach ($drv in $fixedRoots) {
      $cand = "$drv\Riot Games\Riot Client\RiotClientServices.exe"
      if (Test-Path -LiteralPath $cand) { $riotExe = $cand; break }
    }
    if ($riotExe) {
      foreach ($drv in $fixedRoots) {
        if ((Test-Path -LiteralPath "$drv\Riot Games\League of Legends") -and -not $seenNames.ContainsKey('league of legends')) {
          $obj = [PSCustomObject]@{ id='riot_lol'; name='League of Legends'; platform='Riot Games'; sizeGB=[math]::Round(([DiskMapEngine]::GetFolderSizeFast("$drv\Riot Games\League of Legends", 450))/1GB,2); lastPlayed=''; lastUnix=130; hasCover=$false; coverPath=''; launchType='exe'; launchExe=$riotExe; launchArg='--launch-product=league_of_legends --launch-patchline=live'; installDir="$drv\Riot Games\League of Legends"; procHint='LeagueClientUx'; isCustom=$false; accent='#b89a5a' }
          $games += $obj; $map['riot_lol'] = $obj; $seenNames['league of legends'] = $true
        }
        if ((Test-Path -LiteralPath "$drv\Riot Games\VALORANT") -and -not $seenNames.ContainsKey('valorant')) {
          $obj = [PSCustomObject]@{ id='riot_val'; name='VALORANT'; platform='Riot Games'; sizeGB=[math]::Round(([DiskMapEngine]::GetFolderSizeFast("$drv\Riot Games\VALORANT", 450))/1GB,2); lastPlayed=''; lastUnix=129; hasCover=$false; coverPath=''; launchType='exe'; launchExe=$riotExe; launchArg='--launch-product=valorant --launch-patchline=live'; installDir="$drv\Riot Games\VALORANT"; procHint='VALORANT-Win64-Shipping'; isCustom=$false; accent='#b86b6b' }
          $games += $obj; $map['riot_val'] = $obj; $seenNames['valorant'] = $true
        }
      }
    }
  } catch {}

  # 5. Minecraft Launchers & Roblox
  try {
    $mcCandidates = @(
      @{ id='mc_tlauncher'; name='Minecraft (TLauncher)'; plat='Minecraft'; exe=(Join-Path $env:APPDATA '.minecraft\TLauncher.exe'); hint='javaw' },
      @{ id='mc_prism'; name='Prism Launcher (Minecraft)'; plat='Minecraft'; exe=(Join-Path $env:LOCALAPPDATA 'Programs\PrismLauncher\prismlauncher.exe'); hint='javaw' },
      @{ id='mc_lunar'; name='Lunar Client (Minecraft)'; plat='Minecraft'; exe=(Join-Path $env:LOCALAPPDATA 'Programs\launcher\Lunar Client.exe'); hint='javaw' },
      @{ id='mc_modrinth'; name='Modrinth (Minecraft)'; plat='Minecraft'; exe=(Join-Path $env:LOCALAPPDATA 'Programs\Modrinth App\Modrinth App.exe'); hint='javaw' },
      @{ id='mc_badlion'; name='Badlion Client (Minecraft)'; plat='Minecraft'; exe=(Join-Path $env:LOCALAPPDATA 'Programs\Badlion Client\Badlion Client.exe'); hint='javaw' },
      @{ id='mc_feather'; name='Feather Launcher (Minecraft)'; plat='Minecraft'; exe=(Join-Path $env:LOCALAPPDATA 'Programs\Feather Launcher\Feather Launcher.exe'); hint='javaw' }
    )
    foreach ($mc in $mcCandidates) {
      if ($mc.exe -and (Test-Path -LiteralPath $mc.exe) -and -not $seenNames.ContainsKey($mc.name.ToLower())) {
        $obj = [PSCustomObject]@{ id=$mc.id; name=$mc.name; platform=$mc.plat; sizeGB=3.5; lastPlayed=''; lastUnix=120; hasCover=$false; coverPath=''; launchType='exe'; launchExe=$mc.exe; launchArg=''; installDir=(Split-Path -Parent $mc.exe); procHint=$mc.hint; isCustom=$false; accent='#6c9c78' }
        $games += $obj; $map[$mc.id] = $obj; $seenNames[$mc.name.ToLower()] = $true
      }
    }
    $rbVersions = Join-Path $env:LOCALAPPDATA 'Roblox\Versions'
    if (Test-Path -LiteralPath $rbVersions) {
      $rbExe = Get-ChildItem -LiteralPath $rbVersions -Filter 'RobloxPlayerBeta.exe' -Recurse -Depth 2 -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
      if ($rbExe -and -not $seenNames.ContainsKey('roblox')) {
        $obj = [PSCustomObject]@{ id='roblox'; name='Roblox'; platform='Roblox'; sizeGB=1.2; lastPlayed=''; lastUnix=118; hasCover=$false; coverPath=''; launchType='exe'; launchExe=$rbExe.FullName; launchArg=''; installDir=(Split-Path -Parent $rbExe.FullName); procHint='RobloxPlayerBeta'; isCustom=$false; accent='#7b8fa8' }
        $games += $obj; $map['roblox'] = $obj; $seenNames['roblox'] = $true
      }
    }
  } catch {}

  # 6. Android Emulators (BlueStacks 5 / LDPlayer any version across drives + Registry)
  try {
    $bsExe = 'C:\Program Files\BlueStacks_nxt\HD-Player.exe'
    if (Test-Path -LiteralPath $bsExe) {
      $obj = [PSCustomObject]@{ id='bluestacks5'; name='BlueStacks 5'; platform='Android PC'; sizeGB=25.0; lastPlayed=''; lastUnix=110; hasCover=$false; coverPath=''; launchType='exe'; launchExe=$bsExe; launchArg=''; installDir='C:\Program Files\BlueStacks_nxt'; procHint='HD-Player'; isCustom=$false; accent='#6e8ea6' }
      $games += $obj; $map['bluestacks5'] = $obj; $seenNames['bluestacks 5'] = $true
    }
    $ldDirs = @()
    foreach ($drv in $fixedRoots) {
      foreach ($sub in @("$drv\LDPlayer","$drv\Program Files\LDPlayer","$drv\Program Files (x86)\LDPlayer")) {
        if (Test-Path -LiteralPath $sub) { $ldDirs += $sub }
      }
    }
    foreach ($ldBase in $ldDirs) {
      $ldExe = Get-ChildItem -LiteralPath $ldBase -Filter 'dnplayer.exe' -Recurse -Depth 2 -ErrorAction SilentlyContinue | Select-Object -First 1
      if ($ldExe -and -not $seenNames.ContainsKey('ldplayer')) {
        $ldDir = Split-Path -Parent $ldExe.FullName
        $ldTitle = Split-Path -Leaf $ldDir
        if ([string]::IsNullOrWhiteSpace($ldTitle) -or $ldTitle -notmatch 'LDPlayer') { $ldTitle = 'LDPlayer' }
        $obj = [PSCustomObject]@{ id='ldplayer'; name=$ldTitle; platform='Android PC'; sizeGB=[math]::Round(([DiskMapEngine]::GetFolderSizeFast($ldDir, 400))/1GB,2); lastPlayed=''; lastUnix=112; hasCover=$false; coverPath=''; launchType='exe'; launchExe=$ldExe.FullName; launchArg=''; installDir=$ldDir; procHint='dnplayer'; isCustom=$false; accent='#b89a5a' }
        $games += $obj; $map['ldplayer'] = $obj; $seenNames['ldplayer'] = $true; $seenNames[$ldTitle.ToLower()] = $true
        break
      }
    }
  } catch {}

  # 7. Desktop "Juegos" / "Games" folders (.lnk + .url) AND known game/emulator shortcuts directly on Desktop
  try {
    $sh = New-Object -ComObject WScript.Shell
    $publicDesk = [Environment]::GetFolderPath('CommonDesktopDirectory')
    $gameShortcutFolders = @()
    foreach ($dk in @($desktopPath, $publicDesk)) {
      if (-not $dk -or -not (Test-Path -LiteralPath $dk)) { continue }
      foreach ($subName in @('Juegos','Games')) {
        $cand = Join-Path $dk $subName
        if (Test-Path -LiteralPath $cand -PathType Container) { $gameShortcutFolders += $cand }
      }
    }

    $addShortcutFile = {
      param($fileObj, $sourceLabel)
      try {
        $gName = ([string]$fileObj.BaseName).Trim()
        if ([string]::IsNullOrWhiteSpace($gName) -or $seenNames.ContainsKey($gName.ToLower())) { return }
        if ($gName -match '^(LDMultiPlayer|Uninstall|Desinstalar|Readme|Manual|Setup)') { return }
        $ext = ([string]$fileObj.Extension).ToLower()
        if ($ext -eq '.lnk') {
          $lnk = $sh.CreateShortcut($fileObj.FullName)
          $tgt = ([string]$lnk.TargetPath).Trim()
          if ([string]::IsNullOrWhiteSpace($tgt) -or -not (Test-Path -LiteralPath $tgt) -or $tgt -notmatch '\.exe$') { return }
          $id = 'lnk_' + ($gName.ToLower() -replace '[^a-z0-9]','')
          $pHint = ''; try { $pHint = [System.IO.Path]::GetFileNameWithoutExtension($tgt) } catch {}
          if ($gName -match 'LDPlayer' -and $seenNames.ContainsKey('ldplayer')) { return }
          $obj = [PSCustomObject]@{ id=$id; name=$gName; platform=$sourceLabel; sizeGB=0; lastPlayed=''; lastUnix=108; hasCover=$false; coverPath=''; launchType='exe'; launchExe=$tgt; launchArg=([string]$lnk.Arguments).Trim(); installDir=(Split-Path -Parent $tgt); procHint=$pHint; isCustom=$false; accent='#7da699' }
          $games += $obj; $map[$id] = $obj; $seenNames[$gName.ToLower()] = $true
          if ($gName -match 'LDPlayer') { $seenNames['ldplayer'] = $true }
        } elseif ($ext -eq '.url') {
          $rawUrl = [System.IO.File]::ReadAllText($fileObj.FullName, [System.Text.Encoding]::UTF8)
          if ($rawUrl -match '(?im)^URL\s*=\s*(.+)$') {
            $u = $Matches[1].Trim()
            if ($u -match '^(steam|com\.epicgames\.launcher|uplay|origin|battlenet|roblox-player|xbox)://') {
              $id = 'url_' + ($gName.ToLower() -replace '[^a-z0-9]','')
              $obj = [PSCustomObject]@{ id=$id; name=$gName; platform=$sourceLabel; sizeGB=0; lastPlayed=''; lastUnix=107; hasCover=$false; coverPath=''; launchType='uri'; launchExe=''; launchArg=$u; installDir=''; procHint=''; isCustom=$false; accent='#7da699' }
              $games += $obj; $map[$id] = $obj; $seenNames[$gName.ToLower()] = $true
            }
          }
        }
      } catch {}
    }

    # Scan everything inside Desktop\Juegos or Desktop\Games
    foreach ($jf in ($gameShortcutFolders | Select-Object -Unique)) {
      Get-ChildItem -LiteralPath $jf -Recurse -Depth 2 -ErrorAction SilentlyContinue |
        Where-Object { -not $_.PSIsContainer -and $_.Extension -in @('.lnk','.url') } |
        Select-Object -First 25 | ForEach-Object { . $addShortcutFile $_ 'Carpeta Juegos' }
    }

    # Scan top-level Desktop for game .url protocols or known game/emulator .lnk shortcuts (e.g. LDPlayer 14, Minecraft, Roblox, Genshin...)
    $knownDeskPattern = 'LDPlayer|BlueStacks|MuMu|GameLoop|Minecraft|TLauncher|SKlauncher|Prism|Lunar|Roblox|Fortnite|Valorant|League of Legends|Genshin|Honkai|Zenless|Wuthering|GTA|Grand Theft Auto|Counter-Strike|CS2|Apex|Warzone|Call of Duty|EA FC|FIFA|PES|eFootball|Rocket League|Terraria|Stardew|Hollow Knight|Elden Ring|Cyberpunk|Witcher|Overwatch|Diablo|World of Warcraft|Dota|PUBG|Free Fire'
    foreach ($dk in @($desktopPath, $publicDesk)) {
      if (-not $dk -or -not (Test-Path -LiteralPath $dk)) { continue }
      Get-ChildItem -LiteralPath $dk -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -eq '.url' -or ($_.Extension -eq '.lnk' -and $_.BaseName -match $knownDeskPattern) } |
        Select-Object -First 25 | ForEach-Object { . $addShortcutFile $_ 'Escritorio' }
    }
  } catch {}

  # 8. Custom user-added games
  try {
    foreach ($cg in @(Get-CustomGames)) {
      if (-not $cg -or -not $cg.id -or -not $cg.exe -or -not (Test-Path -LiteralPath ([string]$cg.exe))) { continue }
      $cExe = [string]$cg.exe
      $cHint = if ($cg.procHint) { [string]$cg.procHint } else { try { [System.IO.Path]::GetFileNameWithoutExtension($cExe) } catch { '' } }
      $obj = [PSCustomObject]@{ id=[string]$cg.id; name=[string]$cg.name; platform='Agregado'; sizeGB=if($cg.sizeGB){[double]$cg.sizeGB}else{0}; lastPlayed=''; lastUnix=200; hasCover=$false; coverPath=''; launchType='exe'; launchExe=$cExe; launchArg=if($cg.args){[string]$cg.args}else{''}; installDir=(Split-Path -Parent $cExe); procHint=$cHint; isCustom=$true; accent='#8b7ea8' }
      $games += $obj; $map[$obj.id] = $obj
    }
  } catch {}

  $script:discoveredGames = $map
  if ($games.Count -eq 0) { return @() }
  return @($games | Sort-Object @{E={$_.lastUnix};Descending=$true}, @{E={$_.sizeGB};Descending=$true})
}

function Invoke-ActionGameRunningApps {
  $list = @()
  $seen = @{}
  $nonGameApps = @(
    'explorer','msedge','chrome','firefox','brave','opera','vivaldi','monitorpc','powershell','pwsh','cmd',
    'windowsterminal','code','devenv','idea64','pycharm64','webstorm64','antigravity','antigravity ide',
    'notepad','notepad++','taskmgr','mmc','regedit','applicationframehost','textinputhost','searchhost',
    'shellexperiencehost','systemsettings','discord','spotify','whatsapp','whatsapp.root','telegram',
    'teams','ms-teams','zoom','slack','obs64','obs32','streamlabs obs','winword','excel','powerpnt',
    'outlook','onenote','onedrive','photoshop','premiere','afterfx','illustrator','acrobat','acrord32',
    'wallpaper32','wallpaper64','wallpaperengine','steam','steamwebhelper','epicgameslauncher',
    'epicwebhelper','riotclientservices','riotclientux','riotclientuxrender','xboxpcapp','xboxpctray',
    'curseforge','curse.agent.host','overwolf','overwolfbrowser','anydesk','parsec','parsecd',
    'tailscale-ipn','utorrent','ut','qbittorrent','vlc','winrar','7zfm','mspaint','calc','calculatorapp',
    'snippingtool','screenclippinghost','winstore.app','phoneexperiencehost','lghub','lghub_agent',
    'razercentral','icue','armourycrate','ldmultiplayer','dnmultiplayer','porofessorapp','blitz','opgg'
  )
  $gamePathRx = '\\(steamapps|Epic Games|Riot Games|XboxGames|Games|Juegos|GOG Galaxy|Ubisoft|EA Games|Origin Games|Battle\.net|Roblox|LDPlayer|BlueStacks|MuMu|GameLoop|\.minecraft|Minecraft|HoYoPlay|Genshin|miHoYo)\\'
  $gameNameRx = '(?i)^(dnplayer|hd-player|mumuplayer|robloxplayerbeta|leagueclient|league of legends|valorant|cs2|gta|fortnite|rocketleague|minecraft|genshin|honkai|zenless|wuthering|terraria|stardew|eldenring|cyberpunk|r5apex|cod|pubg|dota2|overwatch|eurotrucks2|streetfighter|spider-man|bioshock|repo)'
  $gameTitleRx = '(?i)(minecraft|ldplayer|bluestacks|roblox|valorant|league of legends|fortnite|rocket league|genshin|honkai|counter-strike|gta|grand theft auto|call of duty|warzone|apex legends|terraria|stardew|elden ring|hollow knight|cyberpunk|spider-man|street fighter|euro truck|dota|overwatch|pubg|free fire|fc 2|fifa|lunar|badlion|feather|prism|fabric|forge|neoforge|optifine|tlauncher|sklauncher)'
  $gameEngineDllRx = '(?i)^(UnityPlayer\.dll|GameAssembly\.dll|XInput1_3\.dll|XInput1_4\.dll|XInput9_1_0\.dll|vulkan-1\.dll|dinput8\.dll|steam_api64\.dll|steam_api\.dll|EOSSDK-Win64-Shipping\.dll|fmod\.dll|fmodstudio\.dll|bink2w64\.dll|nvngx_dlss\.dll|amd_ags_x64\.dll|SDL2\.dll|lwjgl64\.dll|lwjgl\.dll)$'

  try {
    $procs = Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -and $_.ProcessName -ne 'Idle' }
    foreach ($grp in ($procs | Group-Object ProcessName)) {
      try {
        $pname = ([string]$grp.Name).Trim()
        if ([string]::IsNullOrWhiteSpace($pname)) { continue }
        $ln = $pname.ToLower()
        if ($nonGameApps -contains $ln -or $ProtectedProcesses -contains $ln) { continue }

        $withWin = $grp.Group | Where-Object { -not [string]::IsNullOrWhiteSpace($_.MainWindowTitle) } | Select-Object -First 1
        $sample = if ($withWin) { $withWin } else { $grp.Group | Select-Object -First 1 }
        $meta = Get-ProcessMeta $sample $pname
        if (-not $meta.canKill -or [string]::IsNullOrWhiteSpace($meta.path) -or -not (Test-Path -LiteralPath $meta.path)) { continue }

        $winTitle = if ($withWin -and $withWin.MainWindowTitle) { ([string]$withWin.MainWindowTitle).Trim() } else { '' }
        $ramMB = [math]::Round((($grp.Group | Measure-Object WorkingSet64 -Sum).Sum) / 1MB, 1)
        $gpuPct = 0.0
        foreach ($gp in $grp.Group) { $gpuPct += [FastMetrics]::GetProcessGpuPercent($gp.Id) }
        $gpuPct = [math]::Round([math]::Min(100, $gpuPct), 1)

        # Positive game/emulator verification
        $reason = ''
        if ($meta.path -match $gamePathRx) {
          $reason = 'Carpeta de juegos / emulador'
        } elseif ($ln -match $gameNameRx -or $ln -match 'shipping$|win64$') {
          $reason = 'Juego / emulador reconocido'
        } elseif ($winTitle -and $winTitle -match $gameTitleRx) {
          $reason = 'Juego abierto detectado'
        } elseif ($withWin) {
          # Inspect loaded modules for genuine game engines (Unity, Unreal, LWJGL/Minecraft, Vulkan, XInput, Steam/EOS SDK, SDL2)
          $hasEngineDll = $false
          try {
            foreach ($mod in $sample.Modules) {
              if ($mod.ModuleName -match $gameEngineDllRx) { $hasEngineDll = $true; break }
            }
          } catch {}
          if ($hasEngineDll) {
            $reason = 'Motor de juego detectado'
          } elseif ($gpuPct -ge 6.0 -and $meta.path -notmatch '\\(WindowsApps|Microsoft|Google|Mozilla|Adobe|JetBrains|Discord|Spotify|WhatsApp)\\') {
            $reason = "Uso activo de GPU ($gpuPct%)"
          }
        }

        if (-not $reason) { continue }
        # For javaw, require either game title or LWJGL (Minecraft/Java game), never random Java tools
        if ($ln -eq 'javaw' -and $reason -eq 'Carpeta de juegos / emulador' -and -not $winTitle) { continue }

        $displayName = if ($winTitle -and $winTitle.Length -le 48) { $winTitle } elseif ($winTitle) { $winTitle.Substring(0, 47) + '…' } else { $pname }
        if ($ln -eq 'dnplayer' -and -not ($displayName -match 'LDPlayer')) { $displayName = 'LDPlayer' }
        $key = ($meta.path + '|' + $displayName).ToLower()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true

        $list += [PSCustomObject]@{
          procName = $pname
          name     = $displayName
          exe      = $meta.path
          ramMB    = $ramMB
          gpuPct   = $gpuPct
          desc     = $reason
          hasWin   = (-not [string]::IsNullOrWhiteSpace($winTitle))
        }
      } catch {}
    }
  } catch {}
  $sorted = @($list | Sort-Object @{E={$_.gpuPct};Descending=$true}, @{E={$_.ramMB};Descending=$true} | Select-Object -First 14)
  return @{ ok = $true; apps = $sorted; message = "$($sorted.Count) juegos abiertos detectados." }
}

function Invoke-ActionGameAddFromProc($body) {
  $exe = ([string]$body.exe).Trim()
  $name = ([string]$body.name).Trim()
  $procName = ([string]$body.procName).Trim()
  if ([string]::IsNullOrWhiteSpace($exe) -or -not (Test-Path -LiteralPath $exe)) {
    return @{ ok = $false; message = 'No se encontró el ejecutable de esa aplicación.' }
  }
  if ([string]::IsNullOrWhiteSpace($name)) {
    $name = try { [System.IO.Path]::GetFileNameWithoutExtension($exe) } catch { 'Juego' }
  }
  $dir = Split-Path -Parent $exe; $szGB = 0
  if ($dir -and $dir -notmatch '^[A-Z]:\\($|Windows$|Program Files$|Program Files \(x86\)$|Users\\[^\\]+$)' -and $dir -notmatch '\\(java|jre|jdk|runtime)\\') {
    $szGB = [math]::Round(([DiskMapEngine]::GetFolderSizeFast($dir, 450))/1GB,2)
  }
  $list = @(Get-CustomGames)
  $newId = 'custom_' + ([Guid]::NewGuid().ToString('N').Substring(0,8))
  $list += [PSCustomObject]@{ id=$newId; name=$name; exe=$exe; args=''; procHint=$procName; sizeGB=$szGB }
  Save-CustomGames $list
  $null = Get-DiscoveredGames
  return @{ ok=$true; gameId=$newId; message="'$name' agregado desde apps abiertas." }
}

function Invoke-ActionGameAdd {
  $pickerScript = @'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$form = New-Object System.Windows.Forms.Form
$form.TopMost = $true
$form.StartPosition = 'CenterScreen'
$form.Size = New-Object System.Drawing.Size(1, 1)
$form.ShowInTaskbar = $false
$form.Opacity = 0
$form.Show()
$form.Activate()
$dlg = New-Object System.Windows.Forms.OpenFileDialog
$dlg.Title = 'Selecciona el ejecutable (.exe) o acceso directo (.lnk) de tu juego'
$dlg.Filter = 'Juegos (*.exe;*.lnk)|*.exe;*.lnk|Todos los archivos (*.*)|*.*'
$dlg.InitialDirectory = [Environment]::GetFolderPath('Desktop')
$dlg.DereferenceLinks = $false
if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
  [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
  Write-Output $dlg.FileName
}
$form.Close(); $form.Dispose()
'@
  $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($pickerScript))
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = 'powershell.exe'
  $psi.Arguments = "-NoProfile -STA -WindowStyle Hidden -EncodedCommand $enc"
  $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8; $psi.CreateNoWindow = $true
  $pickedPath = $null
  try {
    $child = [System.Diagnostics.Process]::Start($psi)
    $out = $child.StandardOutput.ReadToEnd()
    $child.WaitForExit(120000) | Out-Null
    if (-not [string]::IsNullOrWhiteSpace($out)) { $pickedPath = $out.Trim() }
  } catch { return @{ ok=$false; message="No se pudo abrir el selector: $($_.Exception.Message)" } }
  if (-not $pickedPath -or -not (Test-Path -LiteralPath $pickedPath)) { return @{ ok=$false; cancelled=$true; message='No se seleccionó ningún juego.' } }
  $targetExe = $pickedPath; $targetArgs = ''; $gameName = [System.IO.Path]::GetFileNameWithoutExtension($pickedPath)
  if ([System.IO.Path]::GetExtension($pickedPath).ToLower() -eq '.lnk') {
    try {
      $sh = New-Object -ComObject WScript.Shell; $lnk = $sh.CreateShortcut($pickedPath)
      if ($lnk.TargetPath -and (Test-Path -LiteralPath $lnk.TargetPath)) { $targetExe = $lnk.TargetPath; $targetArgs = [string]$lnk.Arguments }
    } catch {}
  }
  $dir = Split-Path -Parent $targetExe; $szGB = 0
  if ($dir -and $dir -notmatch '^[A-Z]:\\($|Windows$|Program Files$|Program Files \(x86\)$|Users\\[^\\]+$)') { $szGB = [math]::Round(([DiskMapEngine]::GetFolderSizeFast($dir, 500))/1GB,2) }
  $list = @(Get-CustomGames)
  $newId = 'custom_' + ([Guid]::NewGuid().ToString('N').Substring(0,8))
  $list += [PSCustomObject]@{ id=$newId; name=$gameName; exe=$targetExe; args=$targetArgs; sizeGB=$szGB }
  Save-CustomGames $list
  $null = Get-DiscoveredGames
  return @{ ok=$true; gameId=$newId; message="Juego '$gameName' agregado a tu biblioteca." }
}

function Invoke-ActionGameRemoveCustom($body) {
  $id = [string]$body.id
  Save-CustomGames (@(Get-CustomGames | Where-Object { $_.id -ne $id }))
  $null = Get-DiscoveredGames
  return @{ ok=$true; message='Juego eliminado de la lista personalizada.' }
}

function Invoke-ActionGameLibrary($req) {
  $games = @()
  try { $games = @(Get-DiscoveredGames) } catch { $games = @() }
  $pubGames = @(foreach ($g in $games) {
    if ($null -eq $g) { continue }
    [PSCustomObject]@{ id=[string]$g.id; name=[string]$g.name; platform=[string]$g.platform; sizeGB=$g.sizeGB; lastPlayed=[string]$g.lastPlayed; hasCover=[bool]$g.hasCover; isCustom=[bool]$g.isCustom; accent=[string]$g.accent }
  })
  $ua = if ($req -and $req.UserAgent) { [string]$req.UserAgent } else { '' }
  $curBr = if ($ua -match 'Edg/') { 'msedge' } elseif ($ua -match 'Firefox/') { 'firefox' } elseif ($ua -match 'Chrome/') { 'chrome' } else { '' }
  $recNames = @('wallpaper64','wallpaper32','curseforge','curse.agent.host','parsecd','xboxpctray','xboxpcapp')
  $bgApps = @()
  try {
    $bgApps = @(
      Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -and $_.ProcessName -ne 'Idle' } | Group-Object ProcessName | ForEach-Object {
        try {
          $pName = ([string]$_.Name).Trim()
          if ([string]::IsNullOrWhiteSpace($pName)) { return }
          $sample = $_.Group | Select-Object -First 1
          $meta = Get-ProcessMeta $sample $pName
          if (-not $meta -or -not $meta.canKill) { return }
          $ramMB = [math]::Round((($_.Group | Measure-Object WorkingSet64 -Sum).Sum)/1MB,1)
          if ($ramMB -lt 25) { return }
          $ln = $pName.ToLower(); $isCur = ($curBr -and $ln -eq $curBr -and -not $ManagedByLauncher)
          [PSCustomObject]@{ name=$pName; count=$_.Count; ramMB=$ramMB; desc=if($isCur){"$($meta.desc) · navegador donde ves este monitor"}else{$meta.desc}; recommended=($recNames -contains $ln) -and (-not $isCur); isCurrentBrowser=$isCur }
        } catch {}
      } | Sort-Object @{E={$_.recommended};Descending=$true}, @{E={$_.ramMB};Descending=$true} | Select-Object -First 10
    )
  } catch { $bgApps = @() }
  return @{ ok=$true; games=$pubGames; bgApps=$bgApps; gameModeActive=[bool]$script:gameModeActive; activeGame=$script:gameModeActiveGame; powerMode=Get-CurrentPowerMode; message="$($pubGames.Count) juegos detectados." }
}

function Invoke-ActionGameBoost($body, $req) {
  $actionsDone = @()
  if (-not $script:gameModeActive) { $script:gameModePrevPower = Get-CurrentPowerMode }
  $ua = if ($req -and $req.UserAgent) { [string]$req.UserAgent } else { '' }
  $curBr = if ($ua -match 'Edg/') { 'msedge' } elseif ($ua -match 'Firefox/') { 'firefox' } elseif ($ua -match 'Chrome/') { 'chrome' } else { '' }
  $gameId = [string]$body.gameId
  $isLaunchingGame = (-not [string]::IsNullOrWhiteSpace($gameId) -and $script:discoveredGames.ContainsKey($gameId))
  $autoHideAndReturn = ($isLaunchingGame -and ($body.autoReturn -ne $false))

  if ($body.setPerformance -ne $false) { if (Set-SystemPowerMode 'performance') { $actionsDone += 'Energía en Mejor rendimiento' } }
  if ($body.enableWinGameMode -ne $false) {
    try {
      $gbPath = 'HKCU:\Software\Microsoft\GameBar'
      if (-not (Test-Path $gbPath)) { New-Item -Path $gbPath -Force | Out-Null }
      Set-ItemProperty -Path $gbPath -Name 'AutoGameModeEnabled' -Value 1 -Type DWord
      $actionsDone += 'Modo de Juego de Windows activo'
    } catch {}
  }

  $rawClose = @($body.closeApps | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -Unique)
  $closeNow = @(); $closeBrowserDelayed = $false
  foreach ($n in $rawClose) {
    if (-not $ManagedByLauncher -and $curBr -and $n.ToLower() -eq $curBr) {
      if ($isLaunchingGame) { $closeBrowserDelayed = $true }
    } else { $closeNow += $n }
  }
  if ($closeNow.Count -gt 0) {
    $kr = Invoke-ActionKillBatch @{ names = $closeNow }
    if ($kr.ok) { $actionsDone += $kr.message }
  }

  $launchedName = ''
  if ($isLaunchingGame) {
    $g = $script:discoveredGames[$gameId]
    $launchedName = $g.name
    try {
      if ($g.launchType -eq 'steam' -or $g.launchType -eq 'uri') { Start-Process $g.launchArg }
      elseif ($g.launchType -eq 'exe') { if ($g.launchArg) { Start-Process -FilePath $g.launchExe -ArgumentList $g.launchArg } else { Start-Process -FilePath $g.launchExe } }
      $actionsDone += "Iniciando $($g.name)"

      if ($closeBrowserDelayed -and $curBr) {
        $brProc = $curBr
        $null = [System.Threading.Tasks.Task]::Run([Action]{
          [System.Threading.Thread]::Sleep(1200)
          foreach ($p in [System.Diagnostics.Process]::GetProcessesByName($brProc)) { try { $p.Kill() } catch {} }
        })
      }

      if ($autoHideAndReturn) { $script:gameWatchActive = $true }
      $dirMatch = [string]$g.installDir; $hintName = [string]$g.procHint
      $wantPrio = ($body.highPriority -ne $false); $wantReopen = $autoHideAndReturn
      $managed = [bool]$ManagedByLauncher; $reopenUrl = $url
      $prevGuid = if ($script:gameModePrevPower -and $PowerModeGuids.ContainsKey($script:gameModePrevPower)) { $PowerModeGuids[$script:gameModePrevPower] } else { $PowerModeGuids['balanced'] }

      $null = [System.Threading.Tasks.Task]::Run([Action]{
        $trackedIds = New-Object 'System.Collections.Generic.HashSet[int]'
        for ($i = 0; $i -lt 25; $i++) {
          [System.Threading.Thread]::Sleep(3000)
          try {
            foreach ($pr in [System.Diagnostics.Process]::GetProcesses()) {
              $matched = $false
              if ($hintName -and $pr.ProcessName.Equals($hintName, [System.StringComparison]::OrdinalIgnoreCase)) { $matched = $true }
              elseif ($dirMatch) { try { $fn = $pr.MainModule.FileName; if ($fn -and $fn.StartsWith($dirMatch, [System.StringComparison]::OrdinalIgnoreCase)) { $matched = $true } } catch {} }
              if ($matched) {
                [void]$trackedIds.Add($pr.Id)
                if ($wantPrio) { try { $pr.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::AboveNormal } catch {} }
              }
            }
          } catch {}
          if ($trackedIds.Count -gt 0) { break }
        }

        if ($trackedIds.Count -gt 0 -and $wantReopen) {
          while ($true) {
            [System.Threading.Thread]::Sleep(4000)
            $anyAlive = $false
            foreach ($tid in $trackedIds) {
              try { $p = [System.Diagnostics.Process]::GetProcessById($tid); if ($p -and -not $p.HasExited) { $anyAlive = $true; break } } catch {}
            }
            if (-not $anyAlive -and $dirMatch) {
              try {
                foreach ($pr in [System.Diagnostics.Process]::GetProcesses()) {
                  try { $fn = $pr.MainModule.FileName; if ($fn -and $fn.StartsWith($dirMatch, [System.StringComparison]::OrdinalIgnoreCase)) { [void]$trackedIds.Add($pr.Id); $anyAlive = $true; break } } catch {}
                }
              } catch {}
            }
            if (-not $anyAlive) { break }
          }
          try { [PowerOverlayApi]::PowerSetActiveOverlayScheme($prevGuid) | Out-Null } catch {}
          $script:gameModeActive = $false
          $script:gameModeActiveGame = ''
          $script:gameWatchActive = $false
          # If running standalone (not managed by Launcher.exe), reopen browser directly
          if (-not $managed) { try { [System.Diagnostics.Process]::Start($reopenUrl) | Out-Null } catch {} }
        } else {
          $script:gameWatchActive = $false
        }
      })
    } catch { $actionsDone += "Error iniciando $($g.name): $($_.Exception.Message)"; $script:gameWatchActive = $false }
  }

  $script:gameModeActive = $true
  $script:gameModeActiveGame = if ($launchedName) { $launchedName } else { 'Modo Juego manual' }
  return @{ ok=$true; gameModeActive=$true; activeGame=$script:gameModeActiveGame; autoCloseTab=$autoHideAndReturn; message="Modo Juego activado: " + ($actionsDone -join ' · ') }
}

function Invoke-ActionGameRestore {
  $restoredPower = if ($script:gameModePrevPower -and $PowerModeGuids.ContainsKey($script:gameModePrevPower)) { $script:gameModePrevPower } else { 'balanced' }
  $null = Set-SystemPowerMode $restoredPower
  $script:gameModeActive = $false; $script:gameModeActiveGame = ''; $script:gameWatchActive = $false
  $labels = @{ efficiency='Ahorro'; balanced='Equilibrado'; performance='Rendimiento' }
  return @{ ok=$true; gameModeActive=$false; powerMode=$restoredPower; message="Modo Juego desactivado. Plan restaurado a: $($labels[$restoredPower])." }
}

# === VERSION & GITHUB UPDATE CHECKER ===
function Get-AppConfig {
  if (Test-Path -LiteralPath $script:configPath) {
    try { return ([System.IO.File]::ReadAllText($script:configPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json) } catch {}
  }
  return [PSCustomObject]@{ updateRepo = '' }
}

$script:defaultUpdateRepo = 'JosueCantillo/MonitorPC'

function Invoke-ActionCheckUpdate($body) {
  $repo = $script:defaultUpdateRepo
  try {
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases/latest" -Headers @{ 'User-Agent' = "MonitorPC/$AppVersion" } -TimeoutSec 10
    $latest = ([string]$rel.tag_name).TrimStart('v','V')
    $hasUpdate = $false
    try { $hasUpdate = ([Version]$latest -gt [Version]$AppVersion) } catch { $hasUpdate = ($latest -ne $AppVersion) }
    $releaseUrl = [string]$rel.html_url
    $downloadUrl = $releaseUrl
    $exeAsset = @($rel.assets | Where-Object { $_.name -like '*.exe' } | Select-Object -First 1)
    $hasExeAsset = ($exeAsset.Count -gt 0 -and $exeAsset[0].browser_download_url)
    if ($hasExeAsset) { $downloadUrl = [string]$exeAsset[0].browser_download_url }
    return @{
      ok             = $true
      currentVersion = $AppVersion
      latestVersion  = $latest
      updateRepo     = $repo
      hasUpdate      = $hasUpdate
      canAutoInstall = [bool]($hasExeAsset -and $ExePath -and (Test-Path -LiteralPath $ExePath))
      downloadUrl    = $downloadUrl
      releaseUrl     = $releaseUrl
      notes          = [string]$rel.body
      message        = if ($hasUpdate) { "Nueva versión disponible: v$latest (actual: v$AppVersion)." } else { "Tienes la última versión (v$AppVersion)." }
    }
  } catch {
    return @{ ok=$false; currentVersion=$AppVersion; updateRepo=$repo; message="No se pudo comprobar actualizaciones en este momento (verifica tu conexión a internet)." }
  }
}

function Invoke-ActionInstallUpdate($body) {
  $dlUrl = [string]$body.url
  $allowedPrefix = "https://github.com/$($script:defaultUpdateRepo)/releases/download/"
  if (-not $dlUrl.StartsWith($allowedPrefix, [System.StringComparison]::OrdinalIgnoreCase) -or -not $dlUrl.EndsWith('.exe', [System.StringComparison]::OrdinalIgnoreCase)) {
    return @{ ok = $false; message = 'URL de descarga no autorizada.' }
  }
  if (-not $ExePath -or -not (Test-Path -LiteralPath $ExePath)) {
    Start-Process $dlUrl
    return @{ ok = $true; message = 'Abriendo descarga manual en el navegador…' }
  }
  try {
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    $tmpExe = Join-Path $env:TEMP ("MonitorPC_update_" + [Guid]::NewGuid().ToString('N') + '.exe')
    Invoke-WebRequest -Uri $dlUrl -OutFile $tmpExe -UseBasicParsing -TimeoutSec 60 -Headers @{ 'User-Agent' = "MonitorPC/$AppVersion" }
    $fi = Get-Item -LiteralPath $tmpExe -ErrorAction SilentlyContinue
    if (-not $fi -or $fi.Length -lt 200000) {
      Remove-Item -LiteralPath $tmpExe -Force -ErrorAction SilentlyContinue
      return @{ ok = $false; message = 'El archivo descargado parece incompleto. Intenta nuevamente.' }
    }
    $hdrBytes = [System.IO.File]::ReadAllBytes($tmpExe)
    if ($hdrBytes.Length -lt 2 -or $hdrBytes[0] -ne 0x4D -or $hdrBytes[1] -ne 0x5A) {
      Remove-Item -LiteralPath $tmpExe -Force -ErrorAction SilentlyContinue
      return @{ ok = $false; message = 'El archivo descargado no es un ejecutable válido.' }
    }

    $targetEsc = $ExePath.Replace("'", "''")
    $srcEsc = $tmpExe.Replace("'", "''")
    $updScript = @"
`$target = '$targetEsc'
`$src = '$srcEsc'
Start-Sleep -Milliseconds 1200
for (`$i = 0; `$i -lt 30; `$i++) {
  try {
    Copy-Item -LiteralPath `$src -Destination `$target -Force
    Remove-Item -LiteralPath `$src -Force -ErrorAction SilentlyContinue
    Start-Process -FilePath `$target
    break
  } catch {
    Start-Sleep -Milliseconds 400
  }
}
"@
    $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($updScript))
    Start-Process powershell.exe -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-EncodedCommand',$enc
    $script:shouldStop = $true
    return @{ ok = $true; closeSelf = $true; message = 'Actualización descargada. Reiniciando MonitorPC…' }
  } catch {
    return @{ ok = $false; message = "Error descargando la actualización: $($_.Exception.Message)" }
  }
}

function Read-JsonBody($req) {
  if (-not $req.HasEntityBody) { return @{} }
  $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
  $raw = $sr.ReadToEnd(); $sr.Close()
  if ([string]::IsNullOrWhiteSpace($raw)) { return @{} }
  return ($raw | ConvertFrom-Json)
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($url)
$started = $false
for ($try = 0; $try -lt 20; $try++) {
  try { $listener.Start(); $started = $true; break } catch { Start-Sleep -Milliseconds 250 }
}
if (-not $started) { throw "No se pudo iniciar el servidor en $url" }

if (-not $NoBrowser -and -not $ManagedByLauncher) { Start-Process $url }

$shouldStop = $false
try {
  while ($listener.IsListening -and -not $shouldStop) {
    $asyncTask = $listener.GetContextAsync()
    while (-not $asyncTask.AsyncWaitHandle.WaitOne(200)) {}
    $ctx = $asyncTask.GetAwaiter().GetResult()
    $req = $ctx.Request; $res = $ctx.Response
    $res.Headers.Add('Access-Control-Allow-Origin', "http://localhost:$Port")
    $res.Headers.Add('Access-Control-Allow-Methods', 'GET, POST, OPTIONS')
    $res.Headers.Add('Access-Control-Allow-Headers', 'Content-Type, X-Monitor-Token')
    $res.Headers.Add('Cache-Control', 'no-store')

    try {
      if ($req.HttpMethod -eq 'OPTIONS') { $res.StatusCode = 204; $res.Close(); continue }
      $path = $req.Url.AbsolutePath

      if ($path -eq '/api/health' -and $req.HttpMethod -eq 'GET') {
        $hJson = (@{ ok=$true; version=$AppVersion; gameWatchActive=[bool]$script:gameWatchActive; gameModeActive=[bool]$script:gameModeActive; isAdmin=$isAdmin } | ConvertTo-Json -Compress)
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($hJson)
        $res.ContentType = 'application/json; charset=utf-8'; $res.ContentLength64 = $bytes.Length; $res.OutputStream.Write($bytes, 0, $bytes.Length)
      }
      elseif ($path -eq '/api/specs' -and $req.HttpMethod -eq 'GET') {
        $cfg = Get-AppConfig
        $sp = Get-CachedHardwareSpecs
        $sp['updateRepo'] = [string]$cfg.updateRepo
        $sJson = ($sp | ConvertTo-Json -Depth 4 -Compress)
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($sJson)
        $res.ContentType = 'application/json; charset=utf-8'; $res.ContentLength64 = $bytes.Length; $res.OutputStream.Write($bytes, 0, $bytes.Length)
      }
      elseif ($path -eq '/api/metrics' -and $req.HttpMethod -eq 'GET') {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes((Get-LiveMetricsJson))
        $res.ContentType = 'application/json; charset=utf-8'; $res.ContentLength64 = $bytes.Length; $res.OutputStream.Write($bytes, 0, $bytes.Length)
      }
      elseif ($path -eq '/api/game-cover' -and $req.HttpMethod -eq 'GET') {
        $gid = $req.QueryString['id']
        if ($gid -and $script:discoveredGames.ContainsKey($gid)) {
          $cp = $script:discoveredGames[$gid].coverPath
          if ($cp -and (Test-Path -LiteralPath $cp)) {
            $imgBytes = [System.IO.File]::ReadAllBytes($cp)
            $res.ContentType = 'image/jpeg'; $res.ContentLength64 = $imgBytes.Length; $res.OutputStream.Write($imgBytes, 0, $imgBytes.Length)
          } else { $res.StatusCode = 404 }
        } else { $res.StatusCode = 404 }
      }
      elseif (($path -eq '/' -or $path -eq '/index.html') -and $req.HttpMethod -eq 'GET') {
        if (Test-Path -LiteralPath $HtmlPath) {
          $html = [System.IO.File]::ReadAllText($HtmlPath, [System.Text.Encoding]::UTF8)
          $html = $html.Replace('__MONITOR_TOKEN__', $sessionToken).Replace('__APP_VERSION__', $AppVersion)
          $bytes = [System.Text.Encoding]::UTF8.GetBytes($html)
          $res.ContentType = 'text/html; charset=utf-8'; $res.ContentLength64 = $bytes.Length; $res.OutputStream.Write($bytes, 0, $bytes.Length)
        } else { $res.StatusCode = 404 }
      }
      elseif ($path.StartsWith('/api/action/') -and $req.HttpMethod -eq 'POST') {
        $tok = $req.Headers['X-Monitor-Token']
        if ($tok -ne $sessionToken) {
          $res.StatusCode = 403
          $bytes = [System.Text.Encoding]::UTF8.GetBytes((@{ ok=$false; message='Token de sesión inválido. Recarga la página.' } | ConvertTo-Json -Compress))
          $res.ContentType = 'application/json; charset=utf-8'; $res.ContentLength64 = $bytes.Length; $res.OutputStream.Write($bytes, 0, $bytes.Length)
          continue
        }
        $body = Read-JsonBody $req
        $result = switch ($path) {
          '/api/action/empty-recycle'        { Invoke-ActionEmptyRecycle }
          '/api/action/power-mode'           { Invoke-ActionPowerMode $body }
          '/api/action/disk-map-start'       { Invoke-ActionDiskMapStart $body }
          '/api/action/disk-map-status'      { Invoke-ActionDiskMapStatus }
          '/api/action/disk-map-browse'      { Invoke-ActionDiskMapBrowse $body }
          '/api/action/junk-scan'            { Invoke-ActionJunkScan }
          '/api/action/junk-clean-caches'    { Invoke-ActionJunkCleanCaches $body }
          '/api/action/junk-remove-leftovers'{ Invoke-ActionJunkRemoveLeftovers $body }
          '/api/action/open-folder'          { Invoke-ActionOpenFolder $body }
          '/api/action/startup-list'         { Invoke-ActionStartupList }
          '/api/action/startup-toggle'       { Invoke-ActionStartupToggle $body }
          '/api/action/closable-apps'        { Invoke-ActionClosableApps }
          '/api/action/kill-process'         { Invoke-ActionKillProcess $body }
          '/api/action/kill-batch'           { Invoke-ActionKillBatch $body }
          '/api/action/ping-sample'          { Invoke-ActionPingSample }
          '/api/action/speed-test'           { Invoke-ActionSpeedTest $body }
          '/api/action/flush-dns'            { Invoke-ActionFlushDns }
          '/api/action/set-dns'              { Invoke-ActionSetDns $body }
          '/api/action/restart-net'          { Invoke-ActionRestartNet }
          '/api/action/installed-apps'       { Invoke-ActionInstalledApps $body }
          '/api/action/uninstall-app'        { Invoke-ActionUninstallApp $body }
          '/api/action/game-library'         { Invoke-ActionGameLibrary $req }
          '/api/action/game-add'             { Invoke-ActionGameAdd }
          '/api/action/game-running-apps'    { Invoke-ActionGameRunningApps }
          '/api/action/game-add-from-proc'   { Invoke-ActionGameAddFromProc $body }
          '/api/action/game-remove-custom'   { Invoke-ActionGameRemoveCustom $body }
          '/api/action/game-boost'           { Invoke-ActionGameBoost $body $req }
          '/api/action/game-restore'         { Invoke-ActionGameRestore }
          '/api/action/check-update'         { Invoke-ActionCheckUpdate $body }
          '/api/action/install-update'       { Invoke-ActionInstallUpdate $body }
          '/api/action/refresh-all'          {
            $script:hardwareSpecs = $null
            if (Test-Path -LiteralPath $script:specsCachePath) { Remove-Item -LiteralPath $script:specsCachePath -Force -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $script:batteryCachePath) { Remove-Item -LiteralPath $script:batteryCachePath -Force -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $script:appsCachePath) { Remove-Item -LiteralPath $script:appsCachePath -Force -ErrorAction SilentlyContinue }
            $script:batteryRefreshStarted = $false
            Start-BatteryHealthBackgroundRefresh
            [FastMetrics]::StartWlanRefreshAsync()
            $script:netConfigAt = [DateTime]::MinValue
            $script:wlanInfoAt = [DateTime]::MinValue
            $script:procMetaCache = @{}
            $script:appSizeCache = @{}
            $script:discoveredGames = @{}
            @{ ok = $true; message = 'Datos y cachés reiniciados para recarga completa.' }
          }
          '/api/action/open-url'             {
            $u = [string]$body.url
            if ($u -match '^https://github\.com/') { Start-Process $u; @{ ok=$true; message='Abriendo página de descarga…' } }
            else { @{ ok=$false; message='URL no permitida.' } }
          }
          '/api/action/elevate'              {
            if ($isAdmin) { @{ ok=$true; message='Ya está ejecutándose en modo Administrador.' } }
            else {
              try {
                if ($ExePath -and (Test-Path -LiteralPath $ExePath)) {
                  Start-Process -FilePath $ExePath -Verb RunAs
                } else {
                  Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',"`"$PSCommandPath`"",'-Port',"$Port",'-NoBrowser'
                }
                $shouldStop = $true
                @{ ok=$true; reloading=$true; closeSelf=$true; message='Reiniciando MonitorPC en modo Administrador…' }
              } catch { @{ ok=$false; message='Se canceló la solicitud de permisos de Administrador (UAC).' } }
            }
          }
          default { @{ ok=$false; message="Acción desconocida: $path" } }
        }
        $bytes = [System.Text.Encoding]::UTF8.GetBytes(($result | ConvertTo-Json -Depth 4 -Compress))
        $res.ContentType = 'application/json; charset=utf-8'; $res.ContentLength64 = $bytes.Length; $res.OutputStream.Write($bytes, 0, $bytes.Length)
      }
      else { $res.StatusCode = 404 }
    } catch {
      try {
        $res.StatusCode = 500
        $bytes = [System.Text.Encoding]::UTF8.GetBytes((@{ ok=$false; message=$_.Exception.Message } | ConvertTo-Json -Compress))
        $res.ContentType = 'application/json; charset=utf-8'; $res.ContentLength64 = $bytes.Length; $res.OutputStream.Write($bytes, 0, $bytes.Length)
      } catch {}
    } finally {
      try { $res.OutputStream.Close() } catch {}
      try { $res.Close() } catch {}
    }
  }
} finally {
  if ($listener.IsListening) { $listener.Stop() }
  $listener.Close()
  if ($null -ne $script:cpuCounter) { $script:cpuCounter.Dispose() }
  if ($null -ne $script:diskCounter) { $script:diskCounter.Dispose() }
}
