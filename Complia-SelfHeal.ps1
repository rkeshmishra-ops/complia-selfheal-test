<#
  Complia Self-Heal  (v1.2.0)
  One-time setup + ongoing self-heal for Complia Endpoint PCs.

  Setup (default, run once in admin PowerShell):
    - Finds the Complia Endpoint service and the Mesh Agent service.
    - Repairs a missing/broken service binary from the agent's own .prev backup or a
      hash-verified copy in the local repair cache. Never downloads a different version.
    - Starts stopped services. Never uninstalls, deletes, resets or re-enrols anything.
    - Sets both services to Automatic (Delayed Start) with restart-on-failure recovery.
    - Adds Windows Defender exclusions for the Complia folders (additive).
    - Stores this script in C:\ProgramData\Complia\SelfHeal and registers the SYSTEM
      scheduled task "Complia Self-Heal" (startup +1 min, every 5 min, network connected).
    - Prints a PASS/FAIL summary.

  Monitor (-Monitor, run by the scheduled task as SYSTEM):
    - Checks both services and whether the Complia agent is still reporting.
    - Restarts/repairs what is stuck, with backoff, and logs to
      C:\ProgramData\Complia\selfheal.log (rotated).

  Compatible with Windows PowerShell 5.1 on Windows 10 and Windows 11.
#>
[CmdletBinding()]
param(
  [switch]$Monitor,
  [switch]$NoTask
)

$ErrorActionPreference = 'Continue'
$SelfHealVersion = '1.2.0'
$Root        = Join-Path $env:ProgramData 'Complia'
$StoreDir    = Join-Path $Root 'SelfHeal'
$RepairDir   = Join-Path $StoreDir 'repair'
$LogFile     = Join-Path $Root 'selfheal.log'
$StateFile   = Join-Path $StoreDir 'state.json'
$TaskName    = 'Complia Self-Heal'
$CompliaSvc  = 'CompliaEndpoint'
$MeshSvc     = 'Mesh Agent'
$StaleMin    = 10
$MaxLogBytes = 1MB

function Write-HealLog([string]$msg) {
  try {
    if (-not (Test-Path -LiteralPath $Root)) { New-Item -ItemType Directory -Force -Path $Root | Out-Null }
    if ((Test-Path -LiteralPath $LogFile) -and ((Get-Item -LiteralPath $LogFile).Length -gt $MaxLogBytes)) {
      for ($i = 4; $i -ge 1; $i--) {
        $src = if ($i -eq 1) { $LogFile } else { "$LogFile.$($i-1)" }
        $dst = "$LogFile.$i"
        if (Test-Path -LiteralPath $src) { Move-Item -LiteralPath $src -Destination $dst -Force }
      }
    }
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $(if ($Monitor) { 'monitor' } else { 'setup' }), $msg
    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
  } catch {}
}

function Test-IsAdmin {
  try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    if ($id.User.Value -eq 'S-1-5-18') { return $true }
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  } catch { return $false }
}

function Get-Svc([string]$name) {
  try { return Get-Service -Name $name -ErrorAction Stop } catch { return $null }
}

function Get-SvcCim([string]$name) {
  try { return Get-CimInstance -ClassName Win32_Service -Filter ("Name='" + $name.Replace("'", "''") + "'") -ErrorAction Stop } catch { return $null }
}

function Get-ExeFromPathName([string]$pn) {
  if (-not $pn) { return $null }
  $pn = $pn.Trim()
  if ($pn.StartsWith('"')) { $end = $pn.IndexOf('"', 1); if ($end -gt 1) { return $pn.Substring(1, $end - 1) } }
  $m = [regex]::Match($pn, '^(.*?\.exe)', 'IgnoreCase')
  if ($m.Success) { return $m.Groups[1].Value }
  return $pn
}

function Get-DataDirFromPathName([string]$pn) {
  if ($pn) {
    $m = [regex]::Match($pn, '--data-dir\s+(?:"([^"]+)"|(\S+))')
    if ($m.Success) { if ($m.Groups[1].Success) { return $m.Groups[1].Value } return $m.Groups[2].Value }
  }
  return (Join-Path $env:ProgramData 'Complia\Endpoint')
}

function Get-Sha256([string]$path) {
  try { return (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash.ToUpperInvariant() } catch { return '' }
}

# Restore a missing service binary. Sources, in order: the agent's own .prev backup,
# then a copy in the repair cache whose SHA-256 matches repair\<name>.sha256.
function Repair-Binary([string]$exe, [string]$label) {
  if (-not $exe) { return $false }
  if (Test-Path -LiteralPath $exe) { return $true }
  $dir = Split-Path -Parent $exe
  if (-not (Test-Path -LiteralPath $dir)) { try { New-Item -ItemType Directory -Force -Path $dir | Out-Null } catch {} }
  $prev = $exe + '.prev'
  if (Test-Path -LiteralPath $prev) {
    try {
      Copy-Item -LiteralPath $prev -Destination $exe -Force -ErrorAction Stop
      Write-HealLog "$label binary was missing; restored from .prev backup."
      return $true
    } catch { Write-HealLog "$label restore from .prev failed: $($_.Exception.Message)" }
  }
  $name = Split-Path -Leaf $exe
  $cached = Join-Path $RepairDir $name
  $hashFile = Join-Path $RepairDir ($name + '.sha256')
  if ((Test-Path -LiteralPath $cached) -and (Test-Path -LiteralPath $hashFile)) {
    $want = ((Get-Content -LiteralPath $hashFile -ErrorAction SilentlyContinue | Select-Object -First 1) -split '\s+')[0]
    if ($want -and ((Get-Sha256 $cached) -eq $want.ToUpperInvariant())) {
      try {
        Copy-Item -LiteralPath $cached -Destination $exe -Force -ErrorAction Stop
        Write-HealLog "$label binary was missing; restored hash-verified copy from repair cache."
        return $true
      } catch { Write-HealLog "$label restore from repair cache failed: $($_.Exception.Message)" }
    } else { Write-HealLog "$label repair cache copy failed hash check; not used." }
  }
  Write-HealLog "$label binary is missing ($exe) and no trusted local copy exists."
  return $false
}

function Set-DelayedAuto([string]$name) {
  $out = & sc.exe config $name start= delayed-auto 2>&1 | Out-String
  return ($LASTEXITCODE -eq 0)
}

function Set-RestartRecovery([string]$name) {
  $null = & sc.exe failure $name reset= 86400 actions= restart/5000/restart/15000/restart/60000 2>&1
  $ok = ($LASTEXITCODE -eq 0)
  $null = & sc.exe failureflag $name 1 2>&1
  return $ok
}

function Start-SvcSafe([string]$name) {
  try { Start-Service -Name $name -ErrorAction Stop } catch { Write-HealLog "Start $name failed: $($_.Exception.Message)" }
  Start-Sleep -Seconds 3
  $s = Get-Svc $name
  return ($s -and $s.Status -eq 'Running')
}

# If a staged update binary (.pending_verify) fails to start, roll back to .prev automatically.
function Invoke-PendingRollback([string]$exe, [string]$svcName) {
  if (-not $exe) { return $false }
  $pend = $exe + '.pending_verify'
  $prev = $exe + '.prev'
  if (-not ((Test-Path -LiteralPath $pend) -and (Test-Path -LiteralPath $prev))) { return $false }
  try {
    Write-HealLog "$svcName failed to start with pending update; rolling back to .prev backup."
    $null = & sc.exe stop $svcName 2>&1
    Start-Sleep -Seconds 3
    $failed = $exe + '.failed'
    if (Test-Path -LiteralPath $failed) { Remove-Item -LiteralPath $failed -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $exe) { Move-Item -LiteralPath $exe -Destination $failed -Force -ErrorAction Stop }
    Copy-Item -LiteralPath $prev -Destination $exe -Force -ErrorAction Stop
    Remove-Item -LiteralPath $pend -Force -ErrorAction SilentlyContinue
    $ok = Start-SvcSafe $svcName
    Write-HealLog ("Rollback of $svcName -> " + $(if ($ok) { 'Running' } else { 'still not running' }))
    return $ok
  } catch {
    Write-HealLog "Rollback of $svcName failed: $($_.Exception.Message)"
    return $false
  }
}

function Read-State {
  $h = @{}
  try {
    if (Test-Path -LiteralPath $StateFile) {
      $o = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json
      foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = $p.Value }
    }
  } catch {}
  return $h
}
function Write-State($h) {
  try {
    if (-not (Test-Path -LiteralPath $StoreDir)) { New-Item -ItemType Directory -Force -Path $StoreDir | Out-Null }
    ($h | ConvertTo-Json -Compress) | Set-Content -LiteralPath $StateFile -Encoding UTF8
  } catch {}
}

# Backoff: allow a restart of $key if the last one was long enough ago.
# Waits 0, 5, 10, 20, then 30 minutes between attempts. Resets after 60 quiet minutes.
function Test-Backoff($state, [string]$key) {
  $now = [DateTime]::UtcNow
  $cntKey = $key + '_count'; $atKey = $key + '_last'
  $count = 0; if ($state.ContainsKey($cntKey)) { $count = [int]$state[$cntKey] }
  if ($state.ContainsKey($atKey) -and $state[$atKey]) {
    try {
      $last = [DateTime]::Parse([string]$state[$atKey]).ToUniversalTime()
      $mins = ($now - $last).TotalMinutes
      if ($mins -gt 60) { $count = 0 }
      $wait = [Math]::Min(30, 5 * [Math]::Pow(2, [Math]::Max(0, $count - 1)))
      if ($count -gt 0 -and $mins -lt $wait) { return $false }
    } catch {}
  }
  $state[$cntKey] = $count + 1
  $state[$atKey] = $now.ToString('o')
  return $true
}
function Reset-Backoff($state, [string]$key) {
  $state[$key + '_count'] = 0
}

# Last time the Complia agent wrote anything in its data folder (queue, state, logs).
function Get-LastAgentWrite([string]$dataDir) {
  try {
    if (-not (Test-Path -LiteralPath $dataDir)) { return $null }
    $f = Get-ChildItem -LiteralPath $dataDir -File -Recurse -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -ne 'install.log' } | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
    if ($f) { return $f.LastWriteTimeUtc }
  } catch {}
  return $null
}

function Resolve-HostDoH([string]$HostName) {
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  $endpoints = @(
    @{ Url = ('https://1.1.1.1/dns-query?name=' + [Uri]::EscapeDataString($HostName) + '&type=A'); Headers = @{ Accept = 'application/dns-json' } },
    @{ Url = ('https://8.8.8.8/resolve?name=' + [Uri]::EscapeDataString($HostName) + '&type=A'); Headers = @{ Accept = 'application/dns-json' } }
  )
  foreach ($ep in $endpoints) {
    try {
      $j = Invoke-RestMethod -Uri $ep.Url -Headers $ep.Headers -TimeoutSec 6 -ErrorAction Stop
      if ($j -and $j.Status -eq 0 -and $j.Answer) {
        foreach ($ans in $j.Answer) {
          if ([int]$ans.type -eq 1 -and $ans.data -match '^\d+\.\d+\.\d+\.\d+

function Get-CompliaInfo {
  $cim = Get-SvcCim $CompliaSvc
  $exe = $null; $data = $null
  if ($cim) { $exe = Get-ExeFromPathName $cim.PathName; $data = Get-DataDirFromPathName $cim.PathName }
  return @{ Cim = $cim; Exe = $exe; DataDir = $data; InstallDir = $(if ($exe) { Split-Path -Parent $exe } else { $null }) }
}

function Invoke-Monitor {
  $state = Read-State
  $info = Get-CompliaInfo
  $hubOk = Test-HubReachable

  # --- Complia Endpoint service ---
  $c = Get-Svc $CompliaSvc
  if (-not $c) {
    Write-HealLog 'CompliaEndpoint service is not installed. Nothing changed (reinstall needs the installer).'
  } else {
    $binOk = Repair-Binary $info.Exe 'Complia Endpoint'
    if ($c.Status -ne 'Running') {
      if ($binOk -and (Test-Backoff $state 'complia')) {
        $ok = Start-SvcSafe $CompliaSvc
        if (-not $ok) { $ok = Invoke-PendingRollback $info.Exe $CompliaSvc }
        Write-HealLog ("CompliaEndpoint was $($c.Status); start attempted -> " + $(if ($ok) { 'Running' } else { 'still not running' }))
      }
    } else {
      # Running: ask the Hub how old this PC's last heartbeat is (device token stays on this PC).
      $age = Get-HubHeartbeatAgeMin $info.DataDir
      $procStart = $null
      try { if ($info.Cim -and $info.Cim.ProcessId) { $procStart = (Get-Process -Id $info.Cim.ProcessId -ErrorAction Stop).StartTime.ToUniversalTime() } } catch {}
      $stale = $false
      if ($age -ne $null) {
        $upMin = if ($procStart) { ([DateTime]::UtcNow - $procStart).TotalMinutes } else { 999 }
        $minUp = $StaleMin; if ($env:COMPLIA_SELFHEAL_MIN_UPTIME_MIN -ne $null -and $env:COMPLIA_SELFHEAL_MIN_UPTIME_MIN -ne '') { try { $minUp = [double]$env:COMPLIA_SELFHEAL_MIN_UPTIME_MIN } catch {} }
        if ($age -gt $StaleMin -and $upMin -gt $minUp) { $stale = $true }
      }
      if ($stale -and $hubOk) {
        if (Test-Backoff $state 'complia_stale') {
          Write-HealLog ("CompliaEndpoint running but Hub heartbeat older than $StaleMin min while Hub is reachable; restarting.")
          try { Restart-Service -Name $CompliaSvc -Force -ErrorAction Stop } catch { Write-HealLog "Restart failed: $($_.Exception.Message)" }
        }
      } elseif (-not $stale) {
        Reset-Backoff $state 'complia'; Reset-Backoff $state 'complia_stale'
      }
    }
  }

  # --- Sampler and native host files (not services; sampler is relaunched by the service) ---
  if ($info.InstallDir) {
    foreach ($n in @('complia-endpoint-sampler.exe', 'complia-endpoint-nativehost.exe')) {
      $p = Join-Path $info.InstallDir $n
      if (-not (Test-Path -LiteralPath $p)) { $null = Repair-Binary $p $n }
    }
  }

  # --- Mesh Agent service (Live View). Watched by the same SYSTEM task, so each agent is covered when the other is down. ---
  $m = Get-Svc $MeshSvc
  if (-not $m) {
    Write-HealLog 'Mesh Agent service is not installed. Nothing changed.'
  } else {
    $mcim = Get-SvcCim $MeshSvc
    $mexe = if ($mcim) { Get-ExeFromPathName $mcim.PathName } else { $null }
    $mbin = Repair-Binary $mexe 'Mesh Agent'
    if ($m.Status -ne 'Running') {
      if ($mbin -and (Test-Backoff $state 'mesh')) {
        $ok = Start-SvcSafe $MeshSvc
        Write-HealLog ("Mesh Agent was $($m.Status); start attempted -> " + $(if ($ok) { 'Running' } else { 'still not running' }))
      }
    } else { Reset-Backoff $state 'mesh' }
  }
  if (-not $hubOk) { Write-HealLog 'Hub is not reachable from this PC (network down?). Services checked; stale check skipped.' }
  Write-State $state
}

function Get-TaskXml([string]$script) {
  $cmd = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  $argLine = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $script + '" -Monitor'
  $esc = { param($s) [Security.SecurityElement]::Escape($s) }
  return @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>Complia Self-Heal $SelfHealVersion. Keeps Complia Endpoint and Mesh Agent running. Safe to re-run.</Description></RegistrationInfo>
  <Triggers>
    <BootTrigger><Enabled>true</Enabled><Delay>PT1M</Delay></BootTrigger>
    <TimeTrigger>
      <Enabled>true</Enabled>
      <StartBoundary>2026-01-01T00:00:00</StartBoundary>
      <Repetition><Interval>PT5M</Interval><StopAtDurationEnd>false</StopAtDurationEnd></Repetition>
    </TimeTrigger>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="Microsoft-Windows-NetworkProfile/Operational"&gt;&lt;Select Path="Microsoft-Windows-NetworkProfile/Operational"&gt;*[System[EventID=10000]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
    </EventTrigger>
  </Triggers>
  <Principals><Principal id="Author"><UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel></Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <ExecutionTimeLimit>PT10M</ExecutionTimeLimit>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author"><Exec><Command>$(& $esc $cmd)</Command><Arguments>$(& $esc $argLine)</Arguments></Exec></Actions>
</Task>
"@
}

function Invoke-Setup {
  $results = New-Object System.Collections.ArrayList
  function Add-Result([string]$item, [bool]$ok, [string]$detail) {
    [void]$results.Add([pscustomobject]@{ Item = $item; Result = $(if ($ok) { 'PASS' } else { 'FAIL' }); Detail = $detail })
  }
  Write-Host ''
  Write-Host "Complia Self-Heal $SelfHealVersion - setup" -ForegroundColor Cyan
  if (-not (Test-IsAdmin)) {
    Write-Host 'FAIL: please run this in PowerShell opened with "Run as administrator".' -ForegroundColor Red
    exit 1
  }
  foreach ($d in @($Root, $StoreDir, $RepairDir)) { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null } }
  Write-HealLog "Setup started (v$SelfHealVersion)."

  # Store this script for the scheduled task.
  $stored = Join-Path $StoreDir 'Complia-SelfHeal.ps1'
  try {
    $me = $PSCommandPath
    if ($me -and ((Resolve-Path -LiteralPath $me).Path -ne $stored) ) { Copy-Item -LiteralPath $me -Destination $stored -Force -ErrorAction Stop }
    elseif (-not (Test-Path -LiteralPath $stored)) { throw 'script path unknown' }
    Add-Result 'Self-heal script stored' $true $stored
  } catch { Add-Result 'Self-heal script stored' $false $_.Exception.Message }

  # Complia Endpoint
  $info = Get-CompliaInfo
  $c = Get-Svc $CompliaSvc
  if (-not $c) {
    Add-Result 'Complia Endpoint service' $false 'Service CompliaEndpoint is not installed on this PC.'
  } else {
    $binOk = Repair-Binary $info.Exe 'Complia Endpoint'
    Add-Result 'Complia Endpoint program file' $binOk $(if ($binOk) { $info.Exe } else { "Missing: $($info.Exe)" })
    $da = Set-DelayedAuto $CompliaSvc
    Add-Result 'Complia Endpoint starts automatically (delayed)' $da ''
    $rc = Set-RestartRecovery $CompliaSvc
    Add-Result 'Complia Endpoint restarts itself after a failure' $rc 'restart after 5s, 15s, 60s; reset daily'
    $c = Get-Svc $CompliaSvc
    if ($c.Status -ne 'Running' -and $binOk) { $started = Start-SvcSafe $CompliaSvc; if (-not $started) { $null = Invoke-PendingRollback $info.Exe $CompliaSvc }; $c = Get-Svc $CompliaSvc }
    Add-Result 'Complia Endpoint running' ($c.Status -eq 'Running') ([string]$c.Status)
    foreach ($n in @('complia-endpoint-sampler.exe', 'complia-endpoint-nativehost.exe')) {
      if ($info.InstallDir) {
        $p = Join-Path $info.InstallDir $n
        $ok = Repair-Binary $p $n
        Add-Result "$n present" $ok $(if ($ok) { '' } else { 'missing' })
      }
    }
  }

  # Mesh Agent
  $m = Get-Svc $MeshSvc
  if (-not $m) {
    Add-Result 'Mesh Agent service (Live View)' $false 'Service "Mesh Agent" is not installed on this PC.'
  } else {
    $mcim = Get-SvcCim $MeshSvc
    $mexe = if ($mcim) { Get-ExeFromPathName $mcim.PathName } else { $null }
    $mbin = Repair-Binary $mexe 'Mesh Agent'
    Add-Result 'Mesh Agent program file' $mbin $(if ($mbin) { $mexe } else { "Missing: $mexe" })
    $da = Set-DelayedAuto $MeshSvc
    Add-Result 'Mesh Agent starts automatically (delayed)' $da ''
    $rc = Set-RestartRecovery $MeshSvc
    Add-Result 'Mesh Agent restarts itself after a failure' $rc ''
    $m = Get-Svc $MeshSvc
    if ($m.Status -ne 'Running' -and $mbin) { $null = Start-SvcSafe $MeshSvc; $m = Get-Svc $MeshSvc }
    Add-Result 'Mesh Agent running' ($m.Status -eq 'Running') ([string]$m.Status)
  }

  # Defender exclusions (additive only)
  try {
    if (Get-Command Add-MpPreference -ErrorAction SilentlyContinue) {
      $paths = @($Root)
      if ($info.InstallDir) { $paths += $info.InstallDir }
      if ($info.DataDir) { $paths += $info.DataDir }
      $mcim = Get-SvcCim $MeshSvc
      if ($mcim) { $mexe = Get-ExeFromPathName $mcim.PathName; if ($mexe) { $paths += (Split-Path -Parent $mexe) } }
      $paths = $paths | Where-Object { $_ } | Select-Object -Unique
      Add-MpPreference -ExclusionPath $paths -ErrorAction Stop
      Add-Result 'Windows Defender exclusions' $true ($paths -join '; ')
    } else { Add-Result 'Windows Defender exclusions' $true 'Defender tools not present; skipped' }
  } catch { Add-Result 'Windows Defender exclusions' $true ('Defender inactive or managed by third-party AV; skipped (' + $_.Exception.Message + ')') }

  # 360 Total Security detection (cannot be configured silently; guidance only)
  $three = @()
  try { $three = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^(360tray|360sd|360rp|ZhuDongFangYu|QHActiveDefense|QHSafeTray|360TotalSecurity)' } | Select-Object -ExpandProperty ProcessName -Unique) } catch {}
  if ($three.Count) {
    Add-Result '360 Total Security' $true ('Detected (' + ($three -join ', ') + '). If a Complia file was quarantined, restore it from 360 Quarantine and add the Complia folders to 360 Trust.')
  }

  # Scheduled task
  if (-not $NoTask) {
    try {
      $xml = Get-TaskXml $stored
      Register-ScheduledTask -TaskName $TaskName -Xml $xml -Force -ErrorAction Stop | Out-Null
      $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
      $kinds = @($t.Triggers | ForEach-Object { $_.CimClass.CimClassName })
      $hasBoot = $kinds -contains 'MSFT_TaskBootTrigger'
      $hasTime = $kinds -contains 'MSFT_TaskTimeTrigger'
      $hasEvt  = $kinds -contains 'MSFT_TaskEventTrigger'
      Add-Result 'Scheduled task "Complia Self-Heal"' ($hasBoot -and $hasTime -and $hasEvt) ("triggers: " + ($kinds -join ', '))
    } catch { Add-Result 'Scheduled task "Complia Self-Heal"' $false $_.Exception.Message }
  }

  $hubRes = Invoke-HubGet '/v1/update/manifest?platform=windows' @{}
  Add-Result 'Complia Hub reachable from this PC' ([bool]$hubRes.Ok) $(if ($hubRes.Ok) { 'via ' + $hubRes.Via } else { 'unreachable via primary, fallback host, and DoH' })

  Write-Host ''
  $results | Format-Table -AutoSize | Out-String -Width 220 | Write-Host
  $fails = @($results | Where-Object { $_.Result -eq 'FAIL' }).Count
  if ($fails -eq 0) { Write-Host 'OVERALL: PASS - this PC will now repair itself.' -ForegroundColor Green }
  else { Write-Host "OVERALL: FAIL - $fails item(s) need attention (see above)." -ForegroundColor Red }
  Write-Host "Log: $LogFile"
  foreach ($r in $results) { Write-HealLog ("Setup {0}: {1} {2}" -f $r.Result, $r.Item, $r.Detail) }
  Write-HealLog ("Setup finished: " + $(if ($fails -eq 0) { 'PASS' } else { "FAIL ($fails)" }))
  if ($fails -eq 0) { exit 0 } else { exit 2 }
}

if ($Monitor) { Invoke-Monitor; exit 0 } else { Invoke-Setup }
) {
            return [string]$ans.data
          }
        }
      }
    } catch {}
  }
  return $null
}

function Invoke-HttpsViaIp([string]$Ip, [string]$HostName, [string]$Path, [hashtable]$Headers) {
  $tcp = $null; $ssl = $null
  try {
    $tcp = New-Object Net.Sockets.TcpClient
    $ar = $tcp.BeginConnect($Ip, 443, $null, $null)
    if (-not $ar.AsyncWaitHandle.WaitOne(8000, $false)) { throw 'TCP connect timeout' }
    $tcp.EndConnect($ar)
    $tcp.ReceiveTimeout = 10000
    $tcp.SendTimeout = 10000
    $ssl = New-Object Net.Security.SslStream($tcp.GetStream(), $false)
    $ssl.AuthenticateAsClient($HostName, $null, [Security.Authentication.SslProtocols]::Tls12, $false)
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append("GET $Path HTTP/1.1`r`nHost: $HostName`r`nUser-Agent: CompliaSelfHeal/$SelfHealVersion`r`nConnection: close`r`n")
    if ($Headers) {
      foreach ($k in $Headers.Keys) {
        [void]$sb.Append(("{0}: {1}`r`n" -f $k, $Headers[$k]))
      }
    }
    [void]$sb.Append("`r`n")
    $reqBytes = [Text.Encoding]::ASCII.GetBytes($sb.ToString())
    $ssl.Write($reqBytes, 0, $reqBytes.Length)
    $ssl.Flush()
    $ms = New-Object IO.MemoryStream
    $buf = New-Object byte[] 8192
    while (($n = $ssl.Read($buf, 0, $buf.Length)) -gt 0) {
      $ms.Write($buf, 0, $n)
      if ($ms.Length -gt 2MB) { break }
    }
    $raw = [Text.Encoding]::UTF8.GetString($ms.ToArray())
    $sep = $raw.IndexOf("`r`n`r`n")
    if ($sep -lt 0) { return @{ Ok = $false; Status = 0; Body = '' } }
    $hdrText = $raw.Substring(0, $sep)
    $bodyText = $raw.Substring($sep + 4)
    $status = 0
    if ($hdrText -match '^HTTP/1\.[01]\s+(\d{3})') { $status = [int]$Matches[1] }
    if ($hdrText -match '(?im)^Transfer-Encoding:\s*chunked') {
      # Decode simple chunked body
      $out = New-Object Text.StringBuilder
      $pos = 0
      while ($pos -lt $bodyText.Length) {
        $rn = $bodyText.IndexOf("`r`n", $pos)
        if ($rn -lt 0) { break }
        $hex = $bodyText.Substring($pos, $rn - $pos).Trim()
        if ($hex -eq '0' -or $hex -eq '') { break }
        $len = [Convert]::ToInt32($hex, 16)
        $pos = $rn + 2
        if ($pos + $len -gt $bodyText.Length) { break }
        [void]$out.Append($bodyText.Substring($pos, $len))
        $pos += $len + 2
      }
      $bodyText = $out.ToString()
    }
    return @{ Ok = ($status -gt 0); Status = $status; Body = $bodyText }
  } catch {
    return @{ Ok = $false; Status = 0; Body = ''; Error = $_.Exception.Message }
  } finally {
    if ($ssl) { try { $ssl.Dispose() } catch {} }
    if ($tcp) { try { $tcp.Close() } catch {} }
  }
}

function Invoke-HubGet([string]$Path, [hashtable]$Headers) {
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  $primary = 'https://complia-desktop.rkeshmishra.workers.dev'
  $hasOverride = [bool]$env:COMPLIA_SELFHEAL_API
  if ($hasOverride) { $primary = [string]$env:COMPLIA_SELFHEAL_API }
  $candidates = New-Object System.Collections.ArrayList
  [void]$candidates.Add(@{ Base = $primary.TrimEnd('/'); Label = 'primary' })
  if (-not $hasOverride) {
    [void]$candidates.Add(@{ Base = 'https://agent.complia.services'; Label = 'fallback-host' })
  }

  # Pass 1: system DNS (primary, then complia.services fallback host)
  foreach ($cand in $candidates) {
    try {
      $req = [Net.HttpWebRequest]::Create($cand.Base + $Path)
      $req.Timeout = 8000
      $req.ReadWriteTimeout = 8000
      $req.Method = 'GET'
      if ($Headers) {
        foreach ($k in $Headers.Keys) { $req.Headers.Add($k, [string]$Headers[$k]) }
      }
      $resp = $req.GetResponse()
      $sr = New-Object IO.StreamReader($resp.GetResponseStream())
      $body = $sr.ReadToEnd(); $sr.Close()
      $st = [int]$resp.StatusCode; $resp.Close()
      return @{ Ok = $true; Status = $st; Body = $body; Via = $cand.Label }
    } catch [Net.WebException] {
      if ($_.Exception.Response) {
        $st = [int]$_.Exception.Response.StatusCode
        $body = ''
        try {
          $sr = New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())
          $body = $sr.ReadToEnd(); $sr.Close()
        } catch {}
        $_.Exception.Response.Close()
        return @{ Ok = $true; Status = $st; Body = $body; Via = $cand.Label }
      }
    } catch {}
  }

  # Pass 2: DNS-over-HTTPS (1.1.1.1 / 8.8.8.8) fallback for non-loopback HTTPS hosts
  foreach ($cand in $candidates) {
    try {
      $u = [Uri]$cand.Base
      if ($u.Scheme -ne 'https') { continue }
      if ($u.Host -eq 'localhost' -or $u.Host -eq '127.0.0.1' -or $u.Host -eq '::1') { continue }
      $ip = Resolve-HostDoH $u.Host
      if (-not $ip) { continue }
      $res = Invoke-HttpsViaIp $ip $u.Host $Path $Headers
      if ($res.Ok) {
        return @{ Ok = $true; Status = $res.Status; Body = $res.Body; Via = ('doh:' + $ip) }
      }
    } catch {}
  }

  return @{ Ok = $false; Status = 0; Body = ''; Via = 'none' }
}

function Test-HubReachable {
  $res = Invoke-HubGet '/v1/update/manifest?platform=windows' @{}
  return [bool]$res.Ok
}

# Returns the age in minutes of this PC's last Hub heartbeat, or $null if unknown.
# Uses GET /v1/policy with this PC's own device token; never sends a heartbeat itself.
function Get-HubHeartbeatAgeMin([string]$dataDir) {
  try {
    $sf = Join-Path $dataDir 'state.json'
    if (-not (Test-Path -LiteralPath $sf)) { return $null }
    $st = Get-Content -LiteralPath $sf -Raw -ErrorAction Stop | ConvertFrom-Json
    if (-not $st.token) { return $null }
    $res = Invoke-HubGet '/v1/policy' @{ Authorization = ('Bearer ' + [string]$st.token) }
    if (-not $res.Ok -or $res.Status -ge 400 -or -not $res.Body) { return $null }
    $resp = $res.Body | ConvertFrom-Json
    if (-not $resp.last_heartbeat_at) { return $null }
    $t = [DateTime]::Parse([string]$resp.last_heartbeat_at, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
    $srv = [DateTime]::UtcNow
    if ($resp.server_time) { try { $srv = [DateTime]::Parse([string]$resp.server_time, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal) } catch {} }
    return ($srv - $t).TotalMinutes
  } catch { return $null }
}

function Get-CompliaInfo {
  $cim = Get-SvcCim $CompliaSvc
  $exe = $null; $data = $null
  if ($cim) { $exe = Get-ExeFromPathName $cim.PathName; $data = Get-DataDirFromPathName $cim.PathName }
  return @{ Cim = $cim; Exe = $exe; DataDir = $data; InstallDir = $(if ($exe) { Split-Path -Parent $exe } else { $null }) }
}

function Invoke-Monitor {
  $state = Read-State
  $info = Get-CompliaInfo
  $hubOk = Test-HubReachable

  # --- Complia Endpoint service ---
  $c = Get-Svc $CompliaSvc
  if (-not $c) {
    Write-HealLog 'CompliaEndpoint service is not installed. Nothing changed (reinstall needs the installer).'
  } else {
    $binOk = Repair-Binary $info.Exe 'Complia Endpoint'
    if ($c.Status -ne 'Running') {
      if ($binOk -and (Test-Backoff $state 'complia')) {
        $ok = Start-SvcSafe $CompliaSvc
        if (-not $ok) { $ok = Invoke-PendingRollback $info.Exe $CompliaSvc }
        Write-HealLog ("CompliaEndpoint was $($c.Status); start attempted -> " + $(if ($ok) { 'Running' } else { 'still not running' }))
      }
    } else {
      # Running: ask the Hub how old this PC's last heartbeat is (device token stays on this PC).
      $age = Get-HubHeartbeatAgeMin $info.DataDir
      $procStart = $null
      try { if ($info.Cim -and $info.Cim.ProcessId) { $procStart = (Get-Process -Id $info.Cim.ProcessId -ErrorAction Stop).StartTime.ToUniversalTime() } } catch {}
      $stale = $false
      if ($age -ne $null) {
        $upMin = if ($procStart) { ([DateTime]::UtcNow - $procStart).TotalMinutes } else { 999 }
        $minUp = $StaleMin; if ($env:COMPLIA_SELFHEAL_MIN_UPTIME_MIN -ne $null -and $env:COMPLIA_SELFHEAL_MIN_UPTIME_MIN -ne '') { try { $minUp = [double]$env:COMPLIA_SELFHEAL_MIN_UPTIME_MIN } catch {} }
        if ($age -gt $StaleMin -and $upMin -gt $minUp) { $stale = $true }
      }
      if ($stale -and $hubOk) {
        if (Test-Backoff $state 'complia_stale') {
          Write-HealLog ("CompliaEndpoint running but Hub heartbeat older than $StaleMin min while Hub is reachable; restarting.")
          try { Restart-Service -Name $CompliaSvc -Force -ErrorAction Stop } catch { Write-HealLog "Restart failed: $($_.Exception.Message)" }
        }
      } elseif (-not $stale) {
        Reset-Backoff $state 'complia'; Reset-Backoff $state 'complia_stale'
      }
    }
  }

  # --- Sampler and native host files (not services; sampler is relaunched by the service) ---
  if ($info.InstallDir) {
    foreach ($n in @('complia-endpoint-sampler.exe', 'complia-endpoint-nativehost.exe')) {
      $p = Join-Path $info.InstallDir $n
      if (-not (Test-Path -LiteralPath $p)) { $null = Repair-Binary $p $n }
    }
  }

  # --- Mesh Agent service (Live View). Watched by the same SYSTEM task, so each agent is covered when the other is down. ---
  $m = Get-Svc $MeshSvc
  if (-not $m) {
    Write-HealLog 'Mesh Agent service is not installed. Nothing changed.'
  } else {
    $mcim = Get-SvcCim $MeshSvc
    $mexe = if ($mcim) { Get-ExeFromPathName $mcim.PathName } else { $null }
    $mbin = Repair-Binary $mexe 'Mesh Agent'
    if ($m.Status -ne 'Running') {
      if ($mbin -and (Test-Backoff $state 'mesh')) {
        $ok = Start-SvcSafe $MeshSvc
        Write-HealLog ("Mesh Agent was $($m.Status); start attempted -> " + $(if ($ok) { 'Running' } else { 'still not running' }))
      }
    } else { Reset-Backoff $state 'mesh' }
  }
  if (-not $hubOk) { Write-HealLog 'Hub is not reachable from this PC (network down?). Services checked; stale check skipped.' }
  Write-State $state
}

function Get-TaskXml([string]$script) {
  $cmd = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  $argLine = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $script + '" -Monitor'
  $esc = { param($s) [Security.SecurityElement]::Escape($s) }
  return @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>Complia Self-Heal $SelfHealVersion. Keeps Complia Endpoint and Mesh Agent running. Safe to re-run.</Description></RegistrationInfo>
  <Triggers>
    <BootTrigger><Enabled>true</Enabled><Delay>PT1M</Delay></BootTrigger>
    <TimeTrigger>
      <Enabled>true</Enabled>
      <StartBoundary>2026-01-01T00:00:00</StartBoundary>
      <Repetition><Interval>PT5M</Interval><StopAtDurationEnd>false</StopAtDurationEnd></Repetition>
    </TimeTrigger>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="Microsoft-Windows-NetworkProfile/Operational"&gt;&lt;Select Path="Microsoft-Windows-NetworkProfile/Operational"&gt;*[System[EventID=10000]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
    </EventTrigger>
  </Triggers>
  <Principals><Principal id="Author"><UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel></Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <ExecutionTimeLimit>PT10M</ExecutionTimeLimit>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author"><Exec><Command>$(& $esc $cmd)</Command><Arguments>$(& $esc $argLine)</Arguments></Exec></Actions>
</Task>
"@
}

function Invoke-Setup {
  $results = New-Object System.Collections.ArrayList
  function Add-Result([string]$item, [bool]$ok, [string]$detail) {
    [void]$results.Add([pscustomobject]@{ Item = $item; Result = $(if ($ok) { 'PASS' } else { 'FAIL' }); Detail = $detail })
  }
  Write-Host ''
  Write-Host "Complia Self-Heal $SelfHealVersion - setup" -ForegroundColor Cyan
  if (-not (Test-IsAdmin)) {
    Write-Host 'FAIL: please run this in PowerShell opened with "Run as administrator".' -ForegroundColor Red
    exit 1
  }
  foreach ($d in @($Root, $StoreDir, $RepairDir)) { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null } }
  Write-HealLog "Setup started (v$SelfHealVersion)."

  # Store this script for the scheduled task.
  $stored = Join-Path $StoreDir 'Complia-SelfHeal.ps1'
  try {
    $me = $PSCommandPath
    if ($me -and ((Resolve-Path -LiteralPath $me).Path -ne $stored) ) { Copy-Item -LiteralPath $me -Destination $stored -Force -ErrorAction Stop }
    elseif (-not (Test-Path -LiteralPath $stored)) { throw 'script path unknown' }
    Add-Result 'Self-heal script stored' $true $stored
  } catch { Add-Result 'Self-heal script stored' $false $_.Exception.Message }

  # Complia Endpoint
  $info = Get-CompliaInfo
  $c = Get-Svc $CompliaSvc
  if (-not $c) {
    Add-Result 'Complia Endpoint service' $false 'Service CompliaEndpoint is not installed on this PC.'
  } else {
    $binOk = Repair-Binary $info.Exe 'Complia Endpoint'
    Add-Result 'Complia Endpoint program file' $binOk $(if ($binOk) { $info.Exe } else { "Missing: $($info.Exe)" })
    $da = Set-DelayedAuto $CompliaSvc
    Add-Result 'Complia Endpoint starts automatically (delayed)' $da ''
    $rc = Set-RestartRecovery $CompliaSvc
    Add-Result 'Complia Endpoint restarts itself after a failure' $rc 'restart after 5s, 15s, 60s; reset daily'
    $c = Get-Svc $CompliaSvc
    if ($c.Status -ne 'Running' -and $binOk) { $started = Start-SvcSafe $CompliaSvc; if (-not $started) { $null = Invoke-PendingRollback $info.Exe $CompliaSvc }; $c = Get-Svc $CompliaSvc }
    Add-Result 'Complia Endpoint running' ($c.Status -eq 'Running') ([string]$c.Status)
    foreach ($n in @('complia-endpoint-sampler.exe', 'complia-endpoint-nativehost.exe')) {
      if ($info.InstallDir) {
        $p = Join-Path $info.InstallDir $n
        $ok = Repair-Binary $p $n
        Add-Result "$n present" $ok $(if ($ok) { '' } else { 'missing' })
      }
    }
  }

  # Mesh Agent
  $m = Get-Svc $MeshSvc
  if (-not $m) {
    Add-Result 'Mesh Agent service (Live View)' $false 'Service "Mesh Agent" is not installed on this PC.'
  } else {
    $mcim = Get-SvcCim $MeshSvc
    $mexe = if ($mcim) { Get-ExeFromPathName $mcim.PathName } else { $null }
    $mbin = Repair-Binary $mexe 'Mesh Agent'
    Add-Result 'Mesh Agent program file' $mbin $(if ($mbin) { $mexe } else { "Missing: $mexe" })
    $da = Set-DelayedAuto $MeshSvc
    Add-Result 'Mesh Agent starts automatically (delayed)' $da ''
    $rc = Set-RestartRecovery $MeshSvc
    Add-Result 'Mesh Agent restarts itself after a failure' $rc ''
    $m = Get-Svc $MeshSvc
    if ($m.Status -ne 'Running' -and $mbin) { $null = Start-SvcSafe $MeshSvc; $m = Get-Svc $MeshSvc }
    Add-Result 'Mesh Agent running' ($m.Status -eq 'Running') ([string]$m.Status)
  }

  # Defender exclusions (additive only)
  try {
    if (Get-Command Add-MpPreference -ErrorAction SilentlyContinue) {
      $paths = @($Root)
      if ($info.InstallDir) { $paths += $info.InstallDir }
      if ($info.DataDir) { $paths += $info.DataDir }
      $mcim = Get-SvcCim $MeshSvc
      if ($mcim) { $mexe = Get-ExeFromPathName $mcim.PathName; if ($mexe) { $paths += (Split-Path -Parent $mexe) } }
      $paths = $paths | Where-Object { $_ } | Select-Object -Unique
      Add-MpPreference -ExclusionPath $paths -ErrorAction Stop
      Add-Result 'Windows Defender exclusions' $true ($paths -join '; ')
    } else { Add-Result 'Windows Defender exclusions' $true 'Defender tools not present; skipped' }
  } catch { Add-Result 'Windows Defender exclusions' $true ('Defender inactive or managed by third-party AV; skipped (' + $_.Exception.Message + ')') }

  # 360 Total Security detection (cannot be configured silently; guidance only)
  $three = @()
  try { $three = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^(360tray|360sd|360rp|ZhuDongFangYu|QHActiveDefense|QHSafeTray|360TotalSecurity)' } | Select-Object -ExpandProperty ProcessName -Unique) } catch {}
  if ($three.Count) {
    Add-Result '360 Total Security' $true ('Detected (' + ($three -join ', ') + '). If a Complia file was quarantined, restore it from 360 Quarantine and add the Complia folders to 360 Trust.')
  }

  # Scheduled task
  if (-not $NoTask) {
    try {
      $xml = Get-TaskXml $stored
      Register-ScheduledTask -TaskName $TaskName -Xml $xml -Force -ErrorAction Stop | Out-Null
      $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
      $kinds = @($t.Triggers | ForEach-Object { $_.CimClass.CimClassName })
      $hasBoot = $kinds -contains 'MSFT_TaskBootTrigger'
      $hasTime = $kinds -contains 'MSFT_TaskTimeTrigger'
      $hasEvt  = $kinds -contains 'MSFT_TaskEventTrigger'
      Add-Result 'Scheduled task "Complia Self-Heal"' ($hasBoot -and $hasTime -and $hasEvt) ("triggers: " + ($kinds -join ', '))
    } catch { Add-Result 'Scheduled task "Complia Self-Heal"' $false $_.Exception.Message }
  }

  $hub = Test-HubReachable
  Add-Result 'Complia Hub reachable from this PC' $hub ''

  Write-Host ''
  $results | Format-Table -AutoSize | Out-String -Width 220 | Write-Host
  $fails = @($results | Where-Object { $_.Result -eq 'FAIL' }).Count
  if ($fails -eq 0) { Write-Host 'OVERALL: PASS - this PC will now repair itself.' -ForegroundColor Green }
  else { Write-Host "OVERALL: FAIL - $fails item(s) need attention (see above)." -ForegroundColor Red }
  Write-Host "Log: $LogFile"
  foreach ($r in $results) { Write-HealLog ("Setup {0}: {1} {2}" -f $r.Result, $r.Item, $r.Detail) }
  Write-HealLog ("Setup finished: " + $(if ($fails -eq 0) { 'PASS' } else { "FAIL ($fails)" }))
  if ($fails -eq 0) { exit 0 } else { exit 2 }
}

if ($Monitor) { Invoke-Monitor; exit 0 } else { Invoke-Setup }
