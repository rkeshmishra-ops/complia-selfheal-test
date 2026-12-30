$ErrorActionPreference = 'Continue'
$root = $PSScriptRoot
$lineFile = Join-Path $root 't66-oneliner-final.txt'
$line = ([IO.File]::ReadAllText($lineFile)).Trim()
$oldFile = Join-Path $root 't66-oneliner.txt'
$ps51 = [IO.Path]::GetFullPath((Join-Path $env:SystemRoot 'System32/WindowsPowerShell/v1.0/powershell.exe'))
$cmd = [IO.Path]::GetFullPath((Join-Path $env:SystemRoot 'System32/cmd.exe'))
$pw = Get-Command pwsh.exe -ErrorAction SilentlyContinue
$pwsh = if ($pw) { $pw.Source } else { $null }
$want = '3817819E58F7D8A03E3767A8814668DFB0C0404AA9F744A698E0495A511EAC7E'
$rows = New-Object System.Collections.ArrayList
$nl = [Environment]::NewLine

function Record([string]$name, [bool]$ok, [string]$detail) {
  $res = if ($ok) { 'PASS' } else { 'FAIL' }
  [void]$rows.Add([pscustomobject]@{ Mode = $name; Result = $res; Detail = $detail })
  Write-Host ("[CROSS-SHELL] [{0}] {1} :: {2}" -f $res, $name, $detail)
}

function Run-Pasted([string]$shell, [string]$mode, [string]$file) {
  $text = ([IO.File]::ReadAllText($file)).Trim()
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.RedirectStandardInput = $true
  $psi.EnvironmentVariables.Remove('PSExecutionPolicyPreference')
  $psi.EnvironmentVariables['COMPLIA_SELFHEAL_API'] = 'http://127.0.0.1:18080'
  $psi.EnvironmentVariables['COMPLIA_TEST_LINE'] = $file
  $inputText = $null

  if ($shell -eq 'cmd') {
    $psi.FileName = $cmd
    if ($mode -eq 'stdin') {
      $psi.Arguments = '/d /q'
      $inputText = $text + $nl
    } else {
      $psi.Arguments = '/d /c ' + $text
    }
  } else {
    if ($shell -eq 'ps51') { $psi.FileName = $ps51 } else { $psi.FileName = $pwsh }
    if ($mode -eq 'stdin') {
      $psi.Arguments = '-NoProfile -ExecutionPolicy Restricted -Command -'
      $inputText = $text + $nl
    } else {
      # The outer PowerShell parses the exact file content as a console would.
      # Any unprotected $variable in that content would be expanded here.
      $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Restricted -Command ' + '$t = [IO.File]::ReadAllText($env:COMPLIA_TEST_LINE).Trim(); Invoke-Expression $t'
    }
  }

  if ($null -ne $inputText) {
    # Redirect from a BOM-free file. .NET Framework writes a BOM when it opens
    # Process.StandardInput, which a real console paste would never contain.
    $inputFile = Join-Path $env:TEMP 'complia-cross-stdin.txt'
    [IO.File]::WriteAllBytes($inputFile, [Text.Encoding]::ASCII.GetBytes($inputText))
    $innerCommand = '"' + $psi.FileName + '" ' + $psi.Arguments + ' < "' + $inputFile + '"'
    $psi.FileName = $cmd
    $psi.Arguments = '/d /s /c "' + $innerCommand + '"'
    $inputText = $null
  }
  $p = New-Object System.Diagnostics.Process
  $p.StartInfo = $psi
  [void]$p.Start()
  $so = $p.StandardOutput.ReadToEndAsync()
  $se = $p.StandardError.ReadToEndAsync()
  if ($null -ne $inputText) {
    $bytes = [Text.Encoding]::ASCII.GetBytes($inputText)
    $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
    $p.StandardInput.BaseStream.Flush()
  }
  $p.StandardInput.Close()
  if (-not $p.WaitForExit(180000)) {
    & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null
    return @{ Out = 'TIMEOUT'; Code = -1 }
  }
  $out = ''
  if ($so.Wait(10000)) { $out += $so.Result }
  if ($se.Wait(10000)) { $out += $nl + $se.Result }
  return @{ Out = $out; Code = $p.ExitCode }
}

function Get-Policy {
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $ps51
  $psi.Arguments = '-NoProfile -NonInteractive -Command "Get-ExecutionPolicy -Scope LocalMachine; Get-ExecutionPolicy"'
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.EnvironmentVariables.Remove('PSExecutionPolicyPreference')
  $p = [Diagnostics.Process]::Start($psi)
  $o = $p.StandardOutput.ReadToEnd()
  $e = $p.StandardError.ReadToEnd()
  $p.WaitForExit()
  return (($o + ' ' + $e).Trim() -replace '\s+', ',')
}

$pf = 'C:\Program Files\Complia\Endpoint'
$exe = Join-Path $pf 'complia-endpoint-service.exe'
$hosts = Join-Path $env:SystemRoot 'System32/drivers/etc/hosts'
$hostsBackup = [IO.File]::ReadAllBytes($hosts)
$stored = Join-Path $env:ProgramData 'Complia/SelfHeal/Complia-SelfHeal.ps1'
$reg = 'HKLM:\SOFTWARE\Microsoft\PowerShell\1\ShellIds\Microsoft.PowerShell'
$userReg = 'HKCU:\SOFTWARE\Microsoft\PowerShell\1\ShellIds\Microsoft.PowerShell'
if (-not (Test-Path $reg)) { New-Item -Path $reg -Force | Out-Null }
if (-not (Test-Path $userReg)) { New-Item -Path $userReg -Force | Out-Null }
$oldMachine = (Get-ItemProperty -Path $reg -Name ExecutionPolicy -ErrorAction SilentlyContinue).ExecutionPolicy
$oldUser = (Get-ItemProperty -Path $userReg -Name ExecutionPolicy -ErrorAction SilentlyContinue).ExecutionPolicy

function Stop-Endpoint {
  Stop-Service 'CompliaEndpoint' -Force -ErrorAction SilentlyContinue
  for ($i = 0; $i -lt 15; $i++) {
    if ((Get-Service CompliaEndpoint -ErrorAction SilentlyContinue).Status -eq 'Stopped') { break }
    Start-Sleep 1
  }
}

function Scenario([string]$shell, [string]$mode, [string]$condition, [string]$file = $lineFile) {
  $name = $shell + ' / ' + $mode + ' / ' + $condition
  if ($file -ne $lineFile) { $name = 'fallback encoded / ' + $name }
  try {
    [IO.File]::WriteAllBytes($hosts, $hostsBackup)
    Stop-Endpoint

    if ($condition -eq 'stale 2.2.3 install') {
      New-Item -ItemType Directory -Force -Path $pf | Out-Null
      Copy-Item (Join-Path $root 'dummysvc-223.exe') $exe -Force
      $data = Join-Path $env:ProgramData 'Complia\Endpoint'
      $bin = '"' + $exe + '" --data-dir "' + $data + '"'
      & sc.exe config CompliaEndpoint binPath= $bin | Out-Null
    }

    $before = [string](Get-Service CompliaEndpoint).Status
    if ($condition -eq 'restricted') {
      Start-Service CompliaEndpoint -ErrorAction SilentlyContinue
      Start-Sleep 1
      $before = [string](Get-Service CompliaEndpoint).Status
    }

    # Force each run to download and install the self-heal script again.
    Remove-Item -LiteralPath (Join-Path $env:TEMP 'Complia-SelfHeal.ps1') -Force -ErrorAction SilentlyContinue
    Set-Content -LiteralPath $stored -Value '# previous self-heal script' -Encoding Ascii
    Unregister-ScheduledTask -TaskName 'Complia Self-Heal' -Confirm:$false -ErrorAction SilentlyContinue

    Set-ItemProperty -Path $reg -Name ExecutionPolicy -Value 'Restricted'
    Set-ItemProperty -Path $userReg -Name ExecutionPolicy -Value 'Restricted'
    $policy = Get-Policy

    $dns = ''
    if ($condition -eq 'dns blackhole') {
      Add-Content -LiteralPath $hosts -Value ($nl + '0.0.0.0 complia-desktop.rkeshmishra.workers.dev' + $nl) -Encoding Ascii
      Clear-DnsClientCache -ErrorAction SilentlyContinue
      try { $dns = ([Net.Dns]::GetHostAddresses('complia-desktop.rkeshmishra.workers.dev') | ForEach-Object { $_.IPAddressToString }) -join ',' } catch { $dns = 'unresolved' }
    }

    $r = Run-Pasted $shell $mode $file
    Write-Host ("----- output: " + $name + " -----")
    Write-Host $r.Out
    Start-Sleep 1

    $svc = [string](Get-Service CompliaEndpoint -ErrorAction SilentlyContinue).Status
    $mesh = [string](Get-Service 'Mesh Agent' -ErrorAction SilentlyContinue).Status
    $task = [bool](Get-ScheduledTask -TaskName 'Complia Self-Heal' -ErrorAction SilentlyContinue)
    $hash = if (Test-Path $stored) { (Get-FileHash -LiteralPath $stored -Algorithm SHA256).Hash } else { 'missing' }

    $pathOk = $true
    if ($condition -eq 'stale 2.2.3 install') {
      $pn = (Get-CimInstance Win32_Service -Filter "Name='CompliaEndpoint'").PathName
      $running = (Get-Content 'C:\selfheal-test\running-version.txt' -Raw -ErrorAction SilentlyContinue)
      $pathOk = ($pn -like '*Program Files*') -and ((Get-FileHash $exe).Hash -eq (Get-FileHash (Join-Path $root 'dummysvc-223.exe')).Hash) -and ($running -eq '2.2.3')
    }
    $dnsOk = ($condition -ne 'dns blackhole') -or ($dns -eq '0.0.0.0') -or ($dns -eq 'unresolved')
    $beforeOk = ($condition -eq 'restricted') -or ($before -eq 'Stopped')
    $restrictedOk = ($policy -eq 'Restricted,Restricted')
    $ok = ($r.Out -match 'OVERALL: PASS') -and ($r.Out -notmatch 'Hash mismatch - aborted|OVERALL: FAIL') -and ($svc -eq 'Running') -and ($mesh -eq 'Running') -and $task -and ($hash -eq $want) -and $pathOk -and $dnsOk -and $beforeOk -and $restrictedOk
    Record $name $ok ("exit=" + $r.Code + " before=" + $before + " svc=" + $svc + " mesh=" + $mesh + " task=" + $task + " hashOk=" + ($hash -eq $want) + " pathOk=" + $pathOk + " policy=" + $policy + " dns=" + $dns)
  } catch {
    Record $name $false $_.Exception.Message
  } finally {
    [IO.File]::WriteAllBytes($hosts, $hostsBackup)
    Clear-DnsClientCache -ErrorAction SilentlyContinue
  }
}

try {
  Record 'line format' (($line.Length -gt 0) -and ($line.Length -lt 4000) -and ($line -notmatch '[\r\n$%!]') -and (@([IO.File]::ReadAllLines($lineFile)).Count -eq 1)) ("chars=" + $line.Length + " sha256=" + (Get-FileHash $lineFile -Algorithm SHA256).Hash)

  Set-ItemProperty -Path $reg -Name ExecutionPolicy -Value 'Restricted'
  Set-ItemProperty -Path $userReg -Name ExecutionPolicy -Value 'Restricted'
  foreach ($mode in @('command','stdin')) {
    $neg = Run-Pasted 'ps51' $mode $oldFile
    Write-Host ("----- negative control: old line / " + $mode + " -----")
    Write-Host $neg.Out
    Record ('negative control old line / ps51 / ' + $mode) (($neg.Out -notmatch 'OVERALL: PASS') -and ($neg.Out -match 'ParserError|MissingExpression|ExpectedExpression|UnexpectedToken|Missing closing|Expected expression')) 'original line must fail when parsed by PowerShell'
  }

  $shells = @('ps51','cmd')
  if ($pwsh) { $shells += 'pwsh' } else { Record 'pwsh' $false 'pwsh not installed on runner' }

  foreach ($condition in @('restricted','stopped service','stale 2.2.3 install','dns blackhole')) {
    foreach ($shell in $shells) {
      Scenario $shell 'command' $condition
    }
  }

  # Feed the literal line through the shells' standard input, as in a pasted console session.
  foreach ($shell in $shells) {
    Scenario $shell 'stdin' 'dns blackhole'
  }
} finally {
  [IO.File]::WriteAllBytes($hosts, $hostsBackup)
  Clear-DnsClientCache -ErrorAction SilentlyContinue
  if ($null -ne $oldMachine) { Set-ItemProperty -Path $reg -Name ExecutionPolicy -Value $oldMachine }
  else { Remove-ItemProperty -Path $reg -Name ExecutionPolicy -ErrorAction SilentlyContinue }
  if ($null -ne $oldUser) { Set-ItemProperty -Path $userReg -Name ExecutionPolicy -Value $oldUser }
  else { Remove-ItemProperty -Path $userReg -Name ExecutionPolicy -ErrorAction SilentlyContinue }
}

Write-Host '===== CROSS-SHELL MATRIX ====='
foreach ($row in $rows) { Write-Host ("{0} | {1} | {2}" -f $row.Result, $row.Mode, $row.Detail) }
$fails = @($rows | Where-Object { $_.Result -eq 'FAIL' }).Count
Write-Host ("CROSS-SHELL TOTAL: " + $rows.Count + "  FAILS: " + $fails)
if ($fails -gt 0) { exit 1 }
exit 0
