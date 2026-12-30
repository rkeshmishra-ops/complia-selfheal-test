# Real Windows test matrix for Complia-SelfHeal.ps1 and agent updater (runs under Windows PowerShell 5.1)
$ErrorActionPreference = 'Continue'
$results = New-Object System.Collections.ArrayList
function Check([string]$case, [string]$what, [bool]$ok, [string]$detail = '') {
  [void]$results.Add([pscustomobject]@{ Case = $case; Check = $what; Result = $(if ($ok) { 'PASS' } else { 'FAIL' }); Detail = $detail })
  Write-Host ("[{0}] {1} :: {2} {3}" -f $(if ($ok) { 'PASS' } else { 'FAIL' }), $case, $what, $detail)
}

$ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$work = 'C:\selfheal-test'
New-Item -ItemType Directory -Force -Path $work | Out-Null
Write-Host ("OS: " + (Get-CimInstance Win32_OperatingSystem).Caption + " " + (Get-CimInstance Win32_OperatingSystem).Version)
Write-Host ("PS: " + (& $ps51 -NoProfile -Command '$PSVersionTable.PSVersion.ToString()'))

# 0. Verify live hash-pinned download from complia-desktop worker
$expectedHash = '3817819e58f7d8a03e3767a8814668dfb0c0404aa9f744a698e0495a511eac7e'.ToUpperInvariant()
$liveUrl = 'https://complia-desktop.rkeshmishra.workers.dev/v1/scripts/selfheal.ps1'
$setup = Join-Path $work 'Complia-SelfHeal.ps1'
try {
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  Invoke-WebRequest -UseBasicParsing -Uri $liveUrl -OutFile $setup -TimeoutSec 30 -ErrorAction Stop
  $gotHash = (Get-FileHash -LiteralPath $setup -Algorithm SHA256).Hash.ToUpperInvariant()
  Check 'live download' 'Worker serves Complia-SelfHeal.ps1 with matching SHA-256' ($gotHash -eq $expectedHash) "got=$gotHash"
} catch {
  Check 'live download' 'Worker serves Complia-SelfHeal.ps1 with matching SHA-256' $false $_.Exception.Message
  Copy-Item (Join-Path $PSScriptRoot 'Complia-SelfHeal.ps1') $setup -Force
}

# 0b. Parse check under PS 5.1
$perr = & $ps51 -NoProfile -Command ('$e=$null; [void][System.Management.Automation.Language.Parser]::ParseFile(''' + $setup + ''', [ref]$null, [ref]$e); $e.Count')
Check 'powershell 5.1' 'Parses in Windows PowerShell 5.1 with 0 errors' ([int]$perr -eq 0) "errors=$perr"

# Fake Hub returning last_heartbeat_at + server_time on /v1/policy
$mock = @'
$l = New-Object Net.HttpListener
$l.Prefixes.Add('http://127.0.0.1:18080/')
$l.Start()
while ($l.IsListening) {
  $c = $l.GetContext()
  $age = 1
  $f = 'C:\selfheal-test\hb-age.txt'
  if (Test-Path $f) { $age = [int](Get-Content $f) }
  $hb = [DateTime]::UtcNow.AddMinutes(-$age).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
  $body = '{"ok":true,"last_heartbeat_at":"' + $hb + '","server_time":"' + [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ') + '"}'
  $b = [Text.Encoding]::UTF8.GetBytes($body)
  $c.Response.ContentType = 'application/json'
  $c.Response.OutputStream.Write($b, 0, $b.Length)
  $c.Response.Close()
}
'@
Set-Content -Path (Join-Path $work 'mock.ps1') -Value $mock
Start-Process $ps51 -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $work 'mock.ps1') -WindowStyle Hidden
Start-Sleep 2
[Environment]::SetEnvironmentVariable('COMPLIA_SELFHEAL_API', 'http://127.0.0.1:18080', 'Machine')
$env:COMPLIA_SELFHEAL_API = 'http://127.0.0.1:18080'
Set-Content C:\selfheal-test\hb-age.txt '1'

# Install services in C:\Program Files (with spaces, matching T66)
$cdir = 'C:\Program Files\Complia\Endpoint'
$mdir = 'C:\Program Files\Mesh Agent'
New-Item -ItemType Directory -Force -Path $cdir, $mdir | Out-Null
$cexe = Join-Path $cdir 'complia-endpoint-service.exe'
$mexe = Join-Path $mdir 'MeshAgent.exe'
Copy-Item (Join-Path $PSScriptRoot 'dummysvc-v1.exe') $cexe -Force
Copy-Item (Join-Path $PSScriptRoot 'dummysvc-v1.exe') $mexe -Force
Set-Content (Join-Path $cdir 'complia-endpoint-sampler.exe') 'sampler'
Set-Content (Join-Path $cdir 'complia-endpoint-nativehost.exe') 'nativehost'
$data = Join-Path $env:ProgramData 'Complia\Endpoint'
New-Item -ItemType Directory -Force -Path $data | Out-Null
Set-Content (Join-Path $data 'state.json') '{"device_id":"dev_test","token":"test-token"}'
Set-Content (Join-Path $data 'keep-me.txt') 'important'
$bin1 = '"' + $cexe + '" --data-dir "' + $data + '"'
New-Service -Name 'CompliaEndpoint' -BinaryPathName $bin1 -DisplayName 'Complia Endpoint Service' -StartupType Automatic | Out-Null
New-Service -Name 'Mesh Agent' -BinaryPathName ('"' + $mexe + '" MeshAgent') -StartupType Automatic | Out-Null
Start-Service 'CompliaEndpoint'; Start-Service 'Mesh Agent'
Start-Sleep 2

function Run-Setup { $o = & $ps51 -NoProfile -ExecutionPolicy Bypass -File $setup 2>&1 | Out-String; $code = $LASTEXITCODE; return @{ Out = $o; Code = $code } }
function Svc([string]$n) { return Get-Service -Name $n }
function SvcPid([string]$n) { return (Get-CimInstance Win32_Service -Filter "Name='$n'").ProcessId }
function StartMode([string]$n) { return (Get-CimInstance Win32_Service -Filter "Name='$n'").StartMode + '/' + (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$n").DelayedAutostart }
function FailureCfg([string]$n) { return (& sc.exe qfailure $n | Out-String) }

# 1. Fresh run
$r = Run-Setup
Write-Host $r.Out
Check 'fresh run' 'Setup exit code 0 (overall PASS)' ($r.Code -eq 0) "exit=$($r.Code)"
Check 'fresh run' 'Summary printed OVERALL: PASS' ($r.Out -match 'OVERALL: PASS')
Check 'fresh run' 'CompliaEndpoint delayed auto' ((StartMode 'CompliaEndpoint') -eq 'Auto/1') (StartMode 'CompliaEndpoint')
Check 'fresh run' 'Mesh Agent delayed auto' ((StartMode 'Mesh Agent') -eq 'Auto/1') (StartMode 'Mesh Agent')
$fq = FailureCfg 'CompliaEndpoint'
Check 'fresh run' 'CompliaEndpoint recovery restarts 3 times, reset 1 day' (($fq -match 'RESTART') -and (([regex]::Matches($fq, 'RESTART')).Count -ge 3) -and ($fq -match '86400')) ''
$t = Get-ScheduledTask -TaskName 'Complia Self-Heal' -ErrorAction SilentlyContinue
$kinds = @($t.Triggers | ForEach-Object { $_.CimClass.CimClassName })
Check 'fresh run' 'Task registered as SYSTEM' ($t -and $t.Principal.UserId -match 'SYSTEM|S-1-5-18') ([string]$t.Principal.UserId)
Check 'fresh run' 'Task has BootTrigger (PT1M), TimeTrigger (PT5M), EventTrigger (10000)' (($kinds -contains 'MSFT_TaskBootTrigger') -and ($kinds -contains 'MSFT_TaskTimeTrigger') -and ($kinds -contains 'MSFT_TaskEventTrigger')) ($kinds -join ',')
$boot = $t.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskBootTrigger' }
$tt = $t.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskTimeTrigger' }
$et = $t.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskEventTrigger' }
Check 'fresh run' 'Trigger intervals exact (PT1M / PT5M / 10000)' (($boot.Delay -eq 'PT1M') -and ($tt.Repetition.Interval -eq 'PT5M') -and ($et.Subscription -match 'EventID=10000')) ''
Check 'fresh run' 'Script stored in ProgramData' (Test-Path "$env:ProgramData\Complia\SelfHeal\Complia-SelfHeal.ps1")

# 2. Re-run (idempotency)
$r2 = Run-Setup
Check 're-run' 'Second run exit 0 and idempotent' (($r2.Code -eq 0) -and (@(Get-ScheduledTask -TaskName 'Complia Self-Heal').Count -eq 1)) "exit=$($r2.Code)"
Check 're-run' 'Existing data untouched' ((Get-Content (Join-Path $data 'keep-me.txt')) -eq 'important')

$stored = "$env:ProgramData\Complia\SelfHeal\Complia-SelfHeal.ps1"
function Run-Monitor { & $ps51 -NoProfile -ExecutionPolicy Bypass -File $stored -Monitor 2>&1 | Out-String }

# 3. Service killed (hard crash -> SCM recovery)
$oldPid = SvcPid 'CompliaEndpoint'
Stop-Process -Id $oldPid -Force -ErrorAction SilentlyContinue
Start-Sleep 9
$newPid = SvcPid 'CompliaEndpoint'
Check 'service killed' 'SCM recovery automatically restarted killed CompliaEndpoint' (((Svc 'CompliaEndpoint').Status -eq 'Running') -and ($newPid -ne $oldPid) -and ($newPid -gt 0)) "pid $oldPid -> $newPid"

# 4. Service stopped cleanly (the update case: sc stop exit 0 -> SCM recovery does NOT fire -> Monitor restarts it)
& sc.exe stop CompliaEndpoint | Out-Null
Start-Sleep 7
$stoppedAfterClean = (Svc 'CompliaEndpoint').Status -eq 'Stopped'
Remove-Item "$env:ProgramData\Complia\SelfHeal\state.json" -ErrorAction SilentlyContinue
$null = Run-Monitor
Start-Sleep 3
Check 'service stopped cleanly' 'Clean stop stayed Stopped until Monitor restarted it' ($stoppedAfterClean -and ((Svc 'CompliaEndpoint').Status -eq 'Running')) ("wasStopped=$stoppedAfterClean now=" + (Svc 'CompliaEndpoint').Status)

# 5. Both services stopped
Stop-Service 'CompliaEndpoint' -Force; Stop-Service 'Mesh Agent' -Force
Start-Sleep 2
Remove-Item "$env:ProgramData\Complia\SelfHeal\state.json" -ErrorAction SilentlyContinue
$null = Run-Monitor
Start-Sleep 3
Check 'both services stopped' 'Both CompliaEndpoint and Mesh Agent restarted' (((Svc 'CompliaEndpoint').Status -eq 'Running') -and ((Svc 'Mesh Agent').Status -eq 'Running')) ("complia=" + (Svc 'CompliaEndpoint').Status + " mesh=" + (Svc 'Mesh Agent').Status)

# 6. Full update-swap path (healthy v2 binary using real Go updater.StageUpdate + TriggerServiceRestart)
$meshPidBefore = SvcPid 'Mesh Agent'
$stagedV2 = Join-Path $cdir 'complia-endpoint-service.exe.staged'
Copy-Item (Join-Path $PSScriptRoot 'dummysvc-v2.exe') $stagedV2 -Force
$uOut = & (Join-Path $PSScriptRoot 'updatetest.exe') 'CompliaEndpoint' $cexe $stagedV2 2>&1 | Out-String
Write-Host "Update v2 trigger: $uOut"
$deadline = (Get-Date).AddSeconds(45)
while ((Get-Date) -lt $deadline) {
  Start-Sleep 2
  $rv = if (Test-Path 'C:\selfheal-test\running-version.txt') { (Get-Content 'C:\selfheal-test\running-version.txt' -Raw).Trim() } else { '' }
  if ($rv -eq 'v2' -and (Svc 'CompliaEndpoint').Status -eq 'Running') { break }
}
$rvNow = if (Test-Path 'C:\selfheal-test\running-version.txt') { (Get-Content 'C:\selfheal-test\running-version.txt' -Raw).Trim() } else { '' }
$meshPidAfter = SvcPid 'Mesh Agent'
Check 'update-swap (healthy)' 'Service restarted onto v2 binary and stayed Running' (((Svc 'CompliaEndpoint').Status -eq 'Running') -and ($rvNow -eq 'v2') -and (Test-Path ($cexe + '.prev'))) "ver=$rvNow status=$((Svc 'CompliaEndpoint').Status)"
Check 'update-swap (healthy)' 'Mesh Agent untouched during update (same PID)' ($meshPidBefore -eq $meshPidAfter) "meshPid $meshPidBefore -> $meshPidAfter"
# Clear pending_verify so v2 becomes known-good before rollback test
Remove-Item ($cexe + '.pending_verify') -Force -ErrorAction SilentlyContinue

# 7. Full update-swap path (broken binary -> automatic rollback to .prev!)
$meshPidBefore2 = SvcPid 'Mesh Agent'
Set-Content 'C:\selfheal-test\running-version.txt' 'none'
$stagedBad = Join-Path $cdir 'complia-endpoint-service.exe.staged'
Copy-Item (Join-Path $PSScriptRoot 'brokensvc.exe') $stagedBad -Force
$uBadOut = & (Join-Path $PSScriptRoot 'updatetest.exe') 'CompliaEndpoint' $cexe $stagedBad 2>&1 | Out-String
Write-Host "Update broken trigger: $uBadOut"
$deadline = (Get-Date).AddSeconds(75)
while ((Get-Date) -lt $deadline) {
  Start-Sleep 3
  $rv = if (Test-Path 'C:\selfheal-test\running-version.txt') { (Get-Content 'C:\selfheal-test\running-version.txt' -Raw).Trim() } else { '' }
  if ($rv -eq 'v2' -and (Svc 'CompliaEndpoint').Status -eq 'Running' -and (-not (Test-Path ($cexe + '.pending_verify')))) { break }
}
$rvRb = if (Test-Path 'C:\selfheal-test\running-version.txt') { (Get-Content 'C:\selfheal-test\running-version.txt' -Raw).Trim() } else { '' }
$meshPidAfter2 = SvcPid 'Mesh Agent'
Check 'update-swap (broken -> rollback)' 'Auto-rolled back to .prev (v2) and Running' (((Svc 'CompliaEndpoint').Status -eq 'Running') -and ($rvRb -eq 'v2') -and (-not (Test-Path ($cexe + '.pending_verify')))) "ver=$rvRb status=$((Svc 'CompliaEndpoint').Status)"
Check 'update-swap (broken -> rollback)' 'Mesh Agent still untouched during rollback' ($meshPidBefore2 -eq $meshPidAfter2) "meshPid $meshPidBefore2 -> $meshPidAfter2"

# 7b. Self-heal monitor rollback when service is stopped with broken .pending_verify
Stop-Service 'CompliaEndpoint' -Force
Copy-Item $cexe ($cexe + '.prev') -Force
Copy-Item (Join-Path $PSScriptRoot 'brokensvc.exe') $cexe -Force
Set-Content ($cexe + '.pending_verify') '2026-12-30T00:00:00Z'
Remove-Item "$env:ProgramData\Complia\SelfHeal\state.json" -ErrorAction SilentlyContinue
$null = Run-Monitor
Start-Sleep 4
Check 'selfheal rollback' 'Complia-SelfHeal Monitor rolled back broken pending binary' (((Svc 'CompliaEndpoint').Status -eq 'Running') -and (-not (Test-Path ($cexe + '.pending_verify')))) ("status=" + (Svc 'CompliaEndpoint').Status)

# 8. Stale heartbeat via /v1/policy -> Monitor restarts stuck agent; fresh heartbeat -> left alone
$env:COMPLIA_SELFHEAL_MIN_UPTIME_MIN = '0'
Set-Content C:\selfheal-test\hb-age.txt '25'
$before = SvcPid 'CompliaEndpoint'
Remove-Item "$env:ProgramData\Complia\SelfHeal\state.json" -ErrorAction SilentlyContinue
$null = Run-Monitor
Start-Sleep 4
$after = SvcPid 'CompliaEndpoint'
Check 'stale heartbeat' 'Running service restarted when /v1/policy heartbeat > 10 min old' (($after -ne $before) -and ((Svc 'CompliaEndpoint').Status -eq 'Running')) "pid $before -> $after"
Set-Content C:\selfheal-test\hb-age.txt '1'
$before2 = SvcPid 'CompliaEndpoint'
$null = Run-Monitor
Start-Sleep 2
$after2 = SvcPid 'CompliaEndpoint'
Check 'fresh heartbeat' 'Healthy service left alone when heartbeat fresh' ($after2 -eq $before2) "pid $before2 -> $after2"
Remove-Item Env:COMPLIA_SELFHEAL_MIN_UPTIME_MIN -ErrorAction SilentlyContinue

# 9. Network adapter disabled and re-enabled
$ad = Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } | Select-Object -First 1
Stop-Service 'Mesh Agent' -Force
$netDetail = 'no adapter'
if ($ad) {
  try {
    Disable-NetAdapter -Name $ad.Name -Confirm:$false
    Start-Sleep 4
    $null = Run-Monitor
  } finally {
    Enable-NetAdapter -Name $ad.Name -Confirm:$false
  }
  $deadline = (Get-Date).AddSeconds(90)
  while ((Get-Date) -lt $deadline -and -not (Test-Connection 1.1.1.1 -Count 1 -Quiet -ErrorAction SilentlyContinue)) { Start-Sleep 3 }
  Start-Sleep 4
  Remove-Item "$env:ProgramData\Complia\SelfHeal\state.json" -ErrorAction SilentlyContinue
  $null = Run-Monitor
  $netDetail = $ad.Name
}
Start-Sleep 3
Check 'network disabled/re-enabled' 'Mesh Agent & CompliaEndpoint running after network returns' (((Svc 'Mesh Agent').Status -eq 'Running') -and ((Svc 'CompliaEndpoint').Status -eq 'Running')) $netDetail

# 10. Scheduled-task boot trigger (schtasks /run + trigger verification)
Stop-Service 'CompliaEndpoint' -Force; Stop-Service 'Mesh Agent' -Force
Remove-Item "$env:ProgramData\Complia\SelfHeal\state.json" -ErrorAction SilentlyContinue
schtasks /run /tn "Complia Self-Heal" | Out-String | Write-Host
Start-Sleep 18
$ti = Get-ScheduledTaskInfo -TaskName 'Complia Self-Heal'
Check 'scheduled-task trigger' 'schtasks /run started both services (LastTaskResult 0)' (((Svc 'CompliaEndpoint').Status -eq 'Running') -and ((Svc 'Mesh Agent').Status -eq 'Running') -and ($ti.LastTaskResult -eq 0)) ("complia=" + (Svc 'CompliaEndpoint').Status + " mesh=" + (Svc 'Mesh Agent').Status + " last=" + $ti.LastTaskResult)

# 11. Binaries missing (service exe from .prev, sampler from hash-verified repair cache, MeshAgent from .prev)
Stop-Service 'CompliaEndpoint' -Force
Copy-Item $cexe ($cexe + '.prev') -Force
Remove-Item $cexe -Force
Remove-Item "$env:ProgramData\Complia\SelfHeal\state.json" -ErrorAction SilentlyContinue
$null = Run-Monitor
Start-Sleep 3
Check 'binaries missing' 'Service exe restored from .prev and Running' ((Test-Path $cexe) -and ((Svc 'CompliaEndpoint').Status -eq 'Running'))
$samp = Join-Path $cdir 'complia-endpoint-sampler.exe'
$rd = "$env:ProgramData\Complia\SelfHeal\repair"
Copy-Item $samp (Join-Path $rd 'complia-endpoint-sampler.exe') -Force
Set-Content (Join-Path $rd 'complia-endpoint-sampler.exe.sha256') ((Get-FileHash $samp).Hash)
Remove-Item $samp -Force
$null = Run-Monitor
Check 'binaries missing' 'Sampler restored from hash-verified repair cache' (Test-Path $samp)
Stop-Service 'Mesh Agent' -Force
Copy-Item $mexe ($mexe + '.prev') -Force
Remove-Item $mexe -Force
Remove-Item "$env:ProgramData\Complia\SelfHeal\state.json" -ErrorAction SilentlyContinue
$null = Run-Monitor
Start-Sleep 3
Check 'binaries missing' 'MeshAgent.exe restored from .prev and Running' ((Test-Path $mexe) -and ((Svc 'Mesh Agent').Status -eq 'Running'))

# 12. Install on a D: path (Gorakhnath layout: D:\Complia\Endpoint\bin)
if (-not (Test-Path 'D:\')) {
  New-Item -ItemType Directory -Force -Path 'C:\selfheal-d' | Out-Null
  & subst D: C:\selfheal-d
}
$ddir = 'D:\Complia\Endpoint\bin'
$ddata = 'D:\Complia\Data'
New-Item -ItemType Directory -Force -Path $ddir, $ddata | Out-Null
$dexe = Join-Path $ddir 'complia-endpoint-service.exe'
Stop-Service 'CompliaEndpoint' -Force
Copy-Item (Join-Path $PSScriptRoot 'dummysvc-v1.exe') $dexe -Force
Set-Content (Join-Path $ddir 'complia-endpoint-sampler.exe') 'sampler'
Set-Content (Join-Path $ddir 'complia-endpoint-nativehost.exe') 'nativehost'
Set-Content (Join-Path $ddata 'state.json') '{"device_id":"dev_d","token":"test-token"}'
& sc.exe config CompliaEndpoint binPath= ('"' + $dexe + '" --data-dir "' + $ddata + '"') | Out-Null
Remove-Item "$env:ProgramData\Complia\SelfHeal\state.json" -ErrorAction SilentlyContinue
$rD = Run-Setup
Check 'D: install path' 'Setup passes and starts CompliaEndpoint from D:\Complia\Endpoint\bin' (($rD.Code -eq 0) -and ((Svc 'CompliaEndpoint').Status -eq 'Running')) ("exit=$($rD.Code) status=" + (Svc 'CompliaEndpoint').Status)

# Update-swap on D: path
$dStaged = Join-Path $ddir 'complia-endpoint-service.exe.staged'
Set-Content 'C:\selfheal-test\running-version.txt' 'v1'
Copy-Item (Join-Path $PSScriptRoot 'dummysvc-v2.exe') $dStaged -Force
$null = & (Join-Path $PSScriptRoot 'updatetest.exe') 'CompliaEndpoint' $dexe $dStaged 2>&1 | Out-String
$deadline = (Get-Date).AddSeconds(45)
while ((Get-Date) -lt $deadline) {
  Start-Sleep 2
  $rv = if (Test-Path 'C:\selfheal-test\running-version.txt') { (Get-Content 'C:\selfheal-test\running-version.txt' -Raw).Trim() } else { '' }
  if ($rv -eq 'v2' -and (Svc 'CompliaEndpoint').Status -eq 'Running') { break }
}
$rvD = if (Test-Path 'C:\selfheal-test\running-version.txt') { (Get-Content 'C:\selfheal-test\running-version.txt' -Raw).Trim() } else { '' }
Check 'D: install path' 'Update-swap succeeds on D:\Complia\Endpoint\bin' (((Svc 'CompliaEndpoint').Status -eq 'Running') -and ($rvD -eq 'v2')) "ver=$rvD"


# 13. ExecutionPolicy Restricted and AllSigned (exact T66 one-liner execution via -ExecutionPolicy Bypass)
$epSha = '3817819E58F7D8A03E3767A8814668DFB0C0404AA9F744A698E0495A511EAC7E'
foreach ($epMode in @('Restricted', 'AllSigned')) {
  $epTmp = Join-Path $env:TEMP ("Complia-SelfHeal-" + $epMode + ".ps1")
  Remove-Item $epTmp -Force -ErrorAction SilentlyContinue
  $epCmd = "[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12; " +
    "Invoke-WebRequest -UseBasicParsing 'https://complia-desktop.rkeshmishra.workers.dev/v1/scripts/selfheal.ps1' -OutFile '$epTmp' -TimeoutSec 20; " +
    "if ((Get-FileHash '$epTmp' -Algorithm SHA256).Hash -ne '$epSha') { throw 'Hash mismatch' }; " +
    "& '$ps51' -NoProfile -ExecutionPolicy Bypass -File '$epTmp' -NoTask"
  $epOut = & $ps51 -NoProfile -ExecutionPolicy $epMode -Command $epCmd 2>&1 | Out-String
  $epCode = $LASTEXITCODE
  Check ("exec-policy " + $epMode) ("One-liner runs Self-Heal 1.2.0 under " + $epMode + " via -ExecutionPolicy Bypass") (($epCode -eq 0) -and ($epOut -match 'OVERALL: PASS')) ("exit=$epCode")
}

# 14. DNS failure for primary host simulated with hosts-file blackhole (Self-Heal 1.2.0 DoH + Agent 2.5.5 DoH + one-liner DoH)
$hostsPath = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
$hostsBackup = Get-Content -LiteralPath $hostsPath -Raw
$origSelfhealApi = $env:COMPLIA_SELFHEAL_API
try {
  $blackhole = "`r`n0.0.0.0 complia-desktop.rkeshmishra.workers.dev`r`n0.0.0.0 agent.complia.services`r`n"
  Add-Content -LiteralPath $hostsPath -Value $blackhole -Encoding Ascii
  Clear-DnsClientCache -ErrorAction SilentlyContinue
  Remove-Item Env:COMPLIA_SELFHEAL_API -ErrorAction SilentlyContinue

  # 14a. Confirm system DNS/HTTP to primary host actually fails under blackhole
  $sysBlocked = $false
  try {
    Invoke-WebRequest -UseBasicParsing 'https://complia-desktop.rkeshmishra.workers.dev/health' -TimeoutSec 5 -ErrorAction Stop | Out-Null
  } catch { $sysBlocked = $true }
  Check 'dns-blackhole' 'System HTTP to primary host fails under hosts-file blackhole' $sysBlocked

  # 14b. Self-Heal 1.2.0 Hub check succeeds via DoH fallback
  $bhOut = & $ps51 -NoProfile -ExecutionPolicy Bypass -File $setup -NoTask 2>&1 | Out-String
  $bhCode = $LASTEXITCODE
  Check 'dns-blackhole' 'Self-Heal 1.2.0 reaches Hub via DoH under hosts-file blackhole' (($bhCode -eq 0) -and ($bhOut -match 'via doh:') -and ($bhOut -match 'OVERALL: PASS')) ("exit=$bhCode")

  # 14c. Agent 2.5.5 Go DoH transport reaches /health under hosts-file blackhole
  $goDohOut = & (Join-Path $PSScriptRoot 'dohtest.exe') 'https://complia-desktop.rkeshmishra.workers.dev/health' 2>&1 | Out-String
  $goDohCode = $LASTEXITCODE
  Check 'dns-blackhole' 'Agent 2.5.5 Go DoH transport reaches Hub under hosts-file blackhole' (($goDohCode -eq 0) -and ($goDohOut -match 'OK status=200')) ($goDohOut.Trim())

  # 14d. One-liner raw-IP DoH + HTTP/1.0 download passes SHA-256 verification under hosts-file blackhole
  $dohFile = Join-Path $env:TEMP 'Complia-SelfHeal-DoH.ps1'
  Remove-Item $dohFile -Force -ErrorAction SilentlyContinue
  $dohDlOk = $false; $dohGot = ''
  try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $ip = ((Invoke-RestMethod 'https://1.1.1.1/dns-query?name=complia-desktop.rkeshmishra.workers.dev&type=A' -Headers @{Accept='application/dns-json'}).Answer | Where-Object type -eq 1 | Select-Object -First 1).data
    $t = New-Object Net.Sockets.TcpClient($ip,443)
    $s = New-Object Net.Security.SslStream($t.GetStream(),$false)
    $s.AuthenticateAsClient('complia-desktop.rkeshmishra.workers.dev')
    $b = [Text.Encoding]::ASCII.GetBytes("GET /v1/scripts/selfheal.ps1 HTTP/1.0`r`nHost: complia-desktop.rkeshmishra.workers.dev`r`nConnection: close`r`n`r`n")
    $s.Write($b,0,$b.Length)
    $ms = New-Object IO.MemoryStream
    $s.CopyTo($ms); $s.Dispose(); $t.Close()
    $r = [Text.Encoding]::UTF8.GetString($ms.ToArray())
    [IO.File]::WriteAllText($dohFile, $r.Substring($r.IndexOf("`r`n`r`n")+4), (New-Object Text.UTF8Encoding($false)))
    $dohGot = (Get-FileHash $dohFile -Algorithm SHA256).Hash.ToUpperInvariant()
    $dohDlOk = ($dohGot -eq $epSha)
  } catch { $dohGot = $_.Exception.Message }
  Check 'dns-blackhole' 'One-liner DoH fallback downloads Self-Heal 1.2.0 with matching SHA-256' $dohDlOk ("got=$dohGot")
} finally {
  Set-Content -LiteralPath $hostsPath -Value $hostsBackup -NoNewline -Encoding Ascii
  Clear-DnsClientCache -ErrorAction SilentlyContinue
  if ($origSelfhealApi) { $env:COMPLIA_SELFHEAL_API = $origSelfhealApi }
}


# 14. Agent 2.5.6 updater swap and rollback (real Go updater from the 2.5.6 source tree)
# The service may now run from D:\Complia\Endpoint\bin (Gorakhnath layout), so target the registered binary.
$svcPath256 = ((Get-CimInstance Win32_Service -Filter "Name='CompliaEndpoint'").PathName -replace '^"([^"]+).*$','$1')
if ($svcPath256 -and (Test-Path $svcPath256)) { $cdir = Split-Path -Parent $svcPath256; $cexe = $svcPath256 }
Write-Host "2.5.6 swap target: $cexe"
function RunningVer { if (Test-Path 'C:\selfheal-test\running-version.txt') { (Get-Content 'C:\selfheal-test\running-version.txt' -Raw).Trim() } else { '' } }
Stop-Service 'CompliaEndpoint' -Force -ErrorAction SilentlyContinue
Start-Sleep 2
# Point the service at this binary (earlier cases may have moved it to D:\Complia\Endpoint\bin).
Stop-Service 'CompliaEndpoint' -Force -ErrorAction SilentlyContinue
Start-Sleep 2
& sc.exe config CompliaEndpoint binPath= ('"' + $cexe + '"') | Out-Null
$cdir = Split-Path -Parent $cexe
Copy-Item (Join-Path $PSScriptRoot 'dummysvc-253.exe') $cexe -Force
Remove-Item ($cexe + '.prev'), ($cexe + '.pending_verify') -Force -ErrorAction SilentlyContinue
Set-Content 'C:\selfheal-test\running-version.txt' 'none'
Start-Service 'CompliaEndpoint'
Start-Sleep 4
$meshPid256 = SvcPid 'Mesh Agent'
$staged256 = Join-Path $cdir 'complia-endpoint-service.exe.staged'
Copy-Item (Join-Path $PSScriptRoot 'dummysvc-256.exe') $staged256 -Force
$o256 = & (Join-Path $PSScriptRoot 'updatetest.exe') 'CompliaEndpoint' $cexe $staged256 2>&1 | Out-String
Write-Host "Update 2.5.6 trigger: $o256"
$deadline = (Get-Date).AddSeconds(45)
while ((Get-Date) -lt $deadline) {
  Start-Sleep 2
  if ((RunningVer) -eq '2.5.6' -and (Svc 'CompliaEndpoint').Status -eq 'Running') { break }
}
$curIs256 = ((Get-FileHash $cexe).Hash -eq (Get-FileHash (Join-Path $PSScriptRoot 'dummysvc-256.exe')).Hash)
$prevIs253 = $false
if (Test-Path ($cexe + '.prev')) { $prevIs253 = ((Get-FileHash ($cexe + '.prev')).Hash -eq (Get-FileHash (Join-Path $PSScriptRoot 'dummysvc-253.exe')).Hash) }
Check 'update-swap 2.5.6 (healthy)' 'Service swapped 2.5.3 -> 2.5.6, stayed Running, .prev kept 2.5.3' (((Svc 'CompliaEndpoint').Status -eq 'Running') -and $curIs256 -and $prevIs253) ("curIs256=$curIs256 prevIs253=$prevIs253 marker=" + (RunningVer) + " status=" + (Svc 'CompliaEndpoint').Status)
Check 'update-swap 2.5.6 (healthy)' 'Mesh Agent untouched during 2.5.6 update (same PID)' ($meshPid256 -eq (SvcPid 'Mesh Agent')) ("meshPid $meshPid256 -> " + (SvcPid 'Mesh Agent'))
Remove-Item ($cexe + '.pending_verify') -Force -ErrorAction SilentlyContinue

$meshPid256b = SvcPid 'Mesh Agent'
Set-Content 'C:\selfheal-test\running-version.txt' 'none'
Copy-Item (Join-Path $PSScriptRoot 'brokensvc.exe') $staged256 -Force
$oBad256 = & (Join-Path $PSScriptRoot 'updatetest.exe') 'CompliaEndpoint' $cexe $staged256 2>&1 | Out-String
Write-Host "Update broken-after-2.5.6 trigger: $oBad256"
$deadline = (Get-Date).AddSeconds(75)
while ((Get-Date) -lt $deadline) {
  Start-Sleep 3
  if ((RunningVer) -eq '2.5.6' -and (Svc 'CompliaEndpoint').Status -eq 'Running' -and (-not (Test-Path ($cexe + '.pending_verify')))) { break }
}
$rbIs256 = ((Get-FileHash $cexe).Hash -eq (Get-FileHash (Join-Path $PSScriptRoot 'dummysvc-256.exe')).Hash)
Check 'update-swap 2.5.6 (broken -> rollback)' 'Broken update auto-rolled back to .prev (2.5.6) and Running' (((Svc 'CompliaEndpoint').Status -eq 'Running') -and $rbIs256 -and (-not (Test-Path ($cexe + '.pending_verify')))) ("rbIs256=$rbIs256 marker=" + (RunningVer) + " status=" + (Svc 'CompliaEndpoint').Status)
Check 'update-swap 2.5.6 (broken -> rollback)' 'Mesh Agent untouched during 2.5.6 rollback (same PID)' ($meshPid256b -eq (SvcPid 'Mesh Agent')) ("meshPid $meshPid256b -> " + (SvcPid 'Mesh Agent'))

# 15. Banner reaches a standard user and the Default profile (agent 2.5.6 banner code, commit c483431)
$bannerExe = Join-Path $PSScriptRoot 'banner\banner.test.exe'
$env:COMPLIA_BANNER_ALLUSERS_CI = '1'
$bOut = & $bannerExe '-test.v' '-test.run' '^TestBannerReachesStandardUserAndDefaultProfile$' 2>&1 | Out-String
$bCode = $LASTEXITCODE
Remove-Item Env:COMPLIA_BANNER_ALLUSERS_CI -ErrorAction SilentlyContinue
Write-Host $bOut
$bPass = ($bCode -eq 0) -and ($bOut -match '--- PASS: TestBannerReachesStandardUserAndDefaultProfile') -and ($bOut -notmatch '--- SKIP')
Check 'banner all users' 'TestBannerReachesStandardUserAndDefaultProfile passes (standard user + Default profile, Picture mode)' $bPass ("exit=$bCode")
$stdLeft = [bool](Get-LocalUser -Name 'CompliaBannerStd' -ErrorAction SilentlyContinue)
Check 'banner all users' 'Temporary standard test user removed afterwards' (-not $stdLeft) "left=$stdLeft"
if ($stdLeft) { net user CompliaBannerStd /delete | Out-Null }


# 16. Rollback target must not be the buggy 2.5.4 binary
$svcPathKg = ((Get-CimInstance Win32_Service -Filter "Name='CompliaEndpoint'").PathName -replace '^"([^"]+).*$','$1')
Stop-Service 'CompliaEndpoint' -Force -ErrorAction SilentlyContinue
Start-Sleep 2
Copy-Item (Join-Path $PSScriptRoot 'complia-256.exe') $svcPathKg -Force
Copy-Item (Join-Path $PSScriptRoot 'complia-254.exe') ($svcPathKg + '.prev') -Force
Set-Content ($svcPathKg + '.pending_verify') 'pending'
$stagedKg = $svcPathKg + '.staged'
Copy-Item (Join-Path $PSScriptRoot 'complia-257.exe') $stagedKg -Force
$stageOut = & (Join-Path $PSScriptRoot 'updatetest.exe') 'CompliaEndpoint' $svcPathKg $stagedKg 2>&1 | Out-String
Write-Host "known-good stage: $stageOut"
$prevHash = (Get-FileHash ($svcPathKg + '.prev') -Algorithm SHA256).Hash.ToLower()
$badHash = 'd5c08c26f677e61d7b1b73d0d983864efe15bddf1a289e20a0cb2fa4419e4ca0'
$goodHash = '2340238438ff7f29e21b3389f49fbcbec9cacb875d392d1c885d120dc12c85b3'
Check 'rollback known-good' 'Banned 2.5.4 .prev is replaced by known-good 2.5.6 before the next update' (($prevHash -eq $goodHash) -and ($prevHash -ne $badHash)) ("prev=$prevHash")

# 16b. Locked running sibling (sampler) + stale .pending_verify + banned 2.5.4 .prev
$sibDir = Join-Path $env:TEMP 'complia-sib-lock-test'
New-Item -ItemType Directory -Force -Path $sibDir | Out-Null
$sibExe = Join-Path $sibDir 'complia-endpoint-sampler.exe'
$sibPrev = $sibExe + '.prev'
$sibPend = $sibExe + '.pending_verify'
$sibStaged = $sibExe + '.staged'
# Use powershell.exe copy as a real running process that holds an active Windows image lock on complia-endpoint-sampler.exe
Copy-Item (Join-Path $env:SystemRoot "System32/WindowsPowerShell/v1.0/powershell.exe") $sibExe -Force
$sibOldHash = (Get-FileHash $sibExe -Algorithm SHA256).Hash.ToLower()
Copy-Item (Join-Path $PSScriptRoot 'complia-254.exe') $sibPrev -Force
Set-Content $sibPend '2026-12-30T09:00:00Z'
Copy-Item (Join-Path $PSScriptRoot 'dummysvc-v2.exe') $sibStaged -Force
$sibNewHash = (Get-FileHash $sibStaged -Algorithm SHA256).Hash.ToLower()
$sibProc = Start-Process -FilePath $sibExe -ArgumentList '-NoProfile -Command "Start-Sleep 45"' -PassThru -WindowStyle Hidden
Start-Sleep 2
$sibOut = & (Join-Path $PSScriptRoot 'updatetest.exe') '--sibling' $sibExe $sibStaged 2>&1 | Out-String
$sibExit = $LASTEXITCODE
Write-Host "locked-sibling stage (exit=$sibExit): $sibOut"
$sibCurHash = (Get-FileHash $sibExe -Algorithm SHA256).Hash.ToLower()
$sibPrevHash = if (Test-Path $sibPrev) { (Get-FileHash $sibPrev -Algorithm SHA256).Hash.ToLower() } else { '' }
$sibPendExists = Test-Path $sibPend
Stop-Process -Id $sibProc.Id -Force -ErrorAction SilentlyContinue
Start-Sleep 1
Remove-Item $sibDir -Recurse -Force -ErrorAction SilentlyContinue
Check 'locked sibling update' 'Running/locked sampler binary replaced without manual help' (($sibExit -eq 0) -and ($sibCurHash -eq $sibNewHash)) ("exit=$sibExit cur=$sibCurHash want=$sibNewHash")
Check 'locked sibling update' 'Stale sibling .pending_verify cleared and banned 2.5.4 .prev replaced with known-good' ((-not $sibPendExists) -and ($sibPrevHash -eq $sibOldHash) -and ($sibPrevHash -ne $badHash)) ("pend=$sibPendExists prev=$sibPrevHash")

# 17. Exact T66 one-liner scenarios
$one = (Get-Content (Join-Path $PSScriptRoot 't66-oneliner.txt') -Raw).Trim()
$ps51one = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
function Invoke-T66Line([string]$policy) {
  $stdout = Join-Path $env:TEMP ('t66-out-' + $policy + '.txt')
  $stderr = Join-Path $env:TEMP ('t66-err-' + $policy + '.txt')
  Remove-Item $stdout, $stderr -Force -ErrorAction SilentlyContinue
  $arg = '-NoProfile -ExecutionPolicy ' + $policy + ' -Command ' + $one
  $proc = Start-Process -FilePath $ps51one -ArgumentList $arg -Wait -PassThru -NoNewWindow -RedirectStandardOutput $stdout -RedirectStandardError $stderr
  $out = ''
  if (Test-Path $stdout) { $out += Get-Content $stdout -Raw }
  if (Test-Path $stderr) { $out += Get-Content $stderr -Raw }
  return @{ Out = $out; Code = $proc.ExitCode }
}
function Heal-TaskPresent {
  return [bool](Get-ScheduledTask -TaskName 'Complia Self-Heal' -ErrorAction SilentlyContinue)
}

# Restore a runnable dummy service before the one-liner scenarios. The known-good case stages the real agent binary, which is not a Windows service host.
Stop-Service 'CompliaEndpoint' -Force -ErrorAction SilentlyContinue
Start-Sleep 2
$svcRestore = ((Get-CimInstance Win32_Service -Filter "Name='CompliaEndpoint'").PathName -replace '^"([^"]+).*$','$1')
Copy-Item (Join-Path $PSScriptRoot 'dummysvc-v1.exe') $svcRestore -Force
Start-Service 'CompliaEndpoint' -ErrorAction SilentlyContinue
Start-Sleep 2
$rA = Invoke-T66Line 'Restricted'
Write-Host ('RESTRICTED OUTPUT: ' + $rA.Out)
Write-Host ('RESTRICTED OUTPUT: ' + $rA.Out)
Check 't66 one-liner' 'Exact T66 line runs under ExecutionPolicy Restricted' (($rA.Out -match 'OVERALL: PASS') -and (Heal-TaskPresent)) ("exit=$($rA.Code) task=$(Heal-TaskPresent)")

Stop-Service 'CompliaEndpoint' -Force -ErrorAction SilentlyContinue
Start-Sleep 2
$rB = Invoke-T66Line 'Bypass'
$stB = (Get-Service 'CompliaEndpoint' -ErrorAction SilentlyContinue).Status
Check 't66 one-liner' 'Exact T66 line starts a stopped CompliaEndpoint service' (($stB -eq 'Running') -and (Heal-TaskPresent)) ("status=$stB exit=$($rB.Code)")

$pf = 'C:\Program Files\Complia\Endpoint'
New-Item -ItemType Directory -Force -Path $pf | Out-Null
Copy-Item (Join-Path $PSScriptRoot 'dummysvc-v1.exe') (Join-Path $pf 'complia-endpoint-service.exe') -Force
Stop-Service 'CompliaEndpoint' -Force -ErrorAction SilentlyContinue
Start-Sleep 2
& sc.exe config CompliaEndpoint binPath= ('"' + (Join-Path $pf 'complia-endpoint-service.exe') + '"') | Out-Null
$rC = Invoke-T66Line 'Bypass'
$stC = (Get-Service 'CompliaEndpoint' -ErrorAction SilentlyContinue).Status
$pathC = (Get-CimInstance Win32_Service -Filter "Name='CompliaEndpoint'").PathName
Check 't66 one-liner' 'Exact T66 line repairs a stale install at C:\Program Files\Complia\Endpoint' (($stC -eq 'Running') -and ($pathC -like '*Program Files*') -and (Heal-TaskPresent)) ("status=$stC path=$pathC")

$hostsPath2 = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
$hostsBackup2 = Get-Content -LiteralPath $hostsPath2 -Raw
try {
  Add-Content -LiteralPath $hostsPath2 -Value "`r`n0.0.0.0 complia-desktop.rkeshmishra.workers.dev`r`n" -Encoding Ascii
  Clear-DnsClientCache -ErrorAction SilentlyContinue
  $rD = Invoke-T66Line 'Bypass'
  Check 't66 one-liner' 'Exact T66 line succeeds with workers.dev DNS blackholed via DoH' (($rD.Out -match 'OVERALL: PASS') -and (Heal-TaskPresent)) ("exit=$($rD.Code)")
} finally {
  Set-Content -LiteralPath $hostsPath2 -Value $hostsBackup2 -NoNewline -Encoding Ascii
  Clear-DnsClientCache -ErrorAction SilentlyContinue
}

$job = Start-Job -ScriptBlock {
  param($line, $ps)
  & $ps -NoProfile -ExecutionPolicy Bypass -Command $line
} -ArgumentList $one, $ps51one
Start-Sleep 2
Stop-Job $job -ErrorAction SilentlyContinue
Remove-Job $job -Force -ErrorAction SilentlyContinue
$rE = Invoke-T66Line 'Bypass'
$stE = (Get-Service 'CompliaEndpoint' -ErrorAction SilentlyContinue).Status
Check 't66 one-liner' 'Exact T66 line recovers after an interrupted mid-run and leaves self-heal installed' (($rE.Out -match 'OVERALL: PASS') -and ($stE -eq 'Running') -and (Heal-TaskPresent)) ("status=$stE task=$(Heal-TaskPresent)")

& $ps51 -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'test-cross-shell.ps1')
$crossCode = $LASTEXITCODE
Check 'cross-shell one-liner' 'Exact final line works via powershell.exe, cmd.exe and pwsh' ($crossCode -eq 0) ('exit=' + $crossCode)

Write-Host '===== UPDATE RESTART LOG ====='
Get-Content "$env:ProgramData\Complia\update-restart.log" -ErrorAction SilentlyContinue | Select-Object -Last 40
Write-Host '===== SELFHEAL LOG ====='
Get-Content "$env:ProgramData\Complia\selfheal.log" -ErrorAction SilentlyContinue | Select-Object -Last 50
Write-Host '===== MATRIX ====='
$results | Format-Table -AutoSize | Out-String -Width 220 | Write-Host
$fails = @($results | Where-Object { $_.Result -eq 'FAIL' }).Count
Write-Host ("TOTAL CHECKS: " + $results.Count + "  FAILS: " + $fails)
if ($fails -gt 0) { exit 1 }
exit 0
