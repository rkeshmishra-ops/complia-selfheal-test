//go:build windows

package updater

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// TriggerServiceRestart schedules an independent SYSTEM restart supervisor (via Windows
// Task Scheduler with a unique per-run task name, plus a breakaway detached process
// fallback) that stops ONLY the CompliaEndpoint service (never Mesh Agent), waits up
// to 45s for clean stop, retries sc start up to 3 times with AV/file-lock backoff,
// confirms the service stays RUNNING for 5s, and automatically rolls back to .prev if
// the new binary fails to start. ZERO PC reboot and ZERO employee logout.
func TriggerServiceRestart(serviceName, currentExe string) error {
	if strings.TrimSpace(serviceName) == "" {
		serviceName = "CompliaEndpoint"
	}
	dir := filepath.Dir(currentExe)
	runID := time.Now().UTC().UnixNano()
	helperPath := filepath.Join(dir, fmt.Sprintf("complia_service_restart_%d.ps1", runID))
	taskName := fmt.Sprintf("CompliaEndpointUpdateRestart-%d", runID)
	prevExe := currentExe + PrevSuffix
	pendingMarker := currentExe + PendingSuffix
	progData := os.Getenv("ProgramData")
	if progData == "" {
		progData = `C:\ProgramData`
	}
	logPath := filepath.Join(progData, "Complia", "update-restart.log")

	psQuote := func(s string) string {
		return "'" + strings.ReplaceAll(s, "'", "''") + "'"
	}

	script := fmt.Sprintf(
		"$ErrorActionPreference = 'Continue'\r\n" +
		"$svc = %s\r\n" +
		"$exe = %s\r\n" +
		"$prev = %s\r\n" +
		"$pend = %s\r\n" +
		"$log = %s\r\n" +
		"$taskName = %s\r\n" +
		"function Log([string]$m) {\r\n" +
		"  try {\r\n" +
		"    $d = Split-Path -Parent $log\r\n" +
		"    if ($d -and -not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }\r\n" +
		"    Add-Content -LiteralPath $log -Value ('{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) -Encoding UTF8\r\n" +
		"  } catch {}\r\n" +
		"}\r\n" +
		"function Wait-State([string]$want, [int]$sec) {\r\n" +
		"  for ($i = 0; $i -lt $sec; $i++) {\r\n" +
		"    $s = Get-Service -Name $svc -ErrorAction SilentlyContinue\r\n" +
		"    if ($s -and $s.Status.ToString() -eq $want) { return $true }\r\n" +
		"    Start-Sleep -Seconds 1\r\n" +
		"  }\r\n" +
		"  return $false\r\n" +
		"}\r\n" +
		"function Try-Start([int]$attempts) {\r\n" +
		"  for ($a = 1; $a -le $attempts; $a++) {\r\n" +
		"    $null = & sc.exe start $svc 2>&1\r\n" +
		"    $startExit = $LASTEXITCODE\r\n" +
		"    if ($startExit -eq 0) {\r\n" +
		"      for ($i = 0; $i -lt 25; $i++) {\r\n" +
		"        $s = Get-Service -Name $svc -ErrorAction SilentlyContinue\r\n" +
		"        if ($s -and $s.Status.ToString() -eq 'Running') {\r\n" +
		"          Start-Sleep -Seconds 5\r\n" +
		"          $s2 = Get-Service -Name $svc -ErrorAction SilentlyContinue\r\n" +
		"          if ($s2 -and $s2.Status.ToString() -eq 'Running') { return $true }\r\n" +
		"          break\r\n" +
		"        }\r\n" +
		"        if ($i -ge 4 -and $s -and $s.Status.ToString() -eq 'Stopped') { break }\r\n" +
		"        Start-Sleep -Seconds 1\r\n" +
		"      }\r\n" +
		"    }\r\n" +
		"    Log ('Start attempt ' + $a + ' did not stay Running (sc exit ' + $startExit + '); retrying')\r\n" +
		"    Start-Sleep -Seconds 3\r\n" +
		"  }\r\n" +
		"  return $false\r\n" +
		"}\r\n" +
		"Log ('Update restart supervisor started for ' + $svc + ' (' + $taskName + ')')\r\n" +
		"Start-Sleep -Seconds 2\r\n" +
		"$null = & sc.exe config $svc start= delayed-auto 2>&1\r\n" +
		"$null = & sc.exe failure $svc reset= 86400 actions= restart/5000/restart/15000/restart/60000 2>&1\r\n" +
		"$null = & sc.exe failureflag $svc 1 2>&1\r\n" +
		"$null = & sc.exe stop $svc 2>&1\r\n" +
		"if (-not (Wait-State 'Stopped' 45)) {\r\n" +
		"  Log 'Service did not reach Stopped within 45s; continuing with start check'\r\n" +
		"}\r\n" +
		"Start-Sleep -Seconds 2\r\n" +
		"if (Try-Start 3) {\r\n" +
		"  Log 'Service Running on updated binary'\r\n" +
		"} elseif (Test-Path -LiteralPath $prev) {\r\n" +
		"  Log 'New binary failed to start; rolling back to .prev'\r\n" +
		"  $null = & sc.exe stop $svc 2>&1\r\n" +
		"  $null = Wait-State 'Stopped' 20\r\n" +
		"  try {\r\n" +
		"    if (Test-Path -LiteralPath ($exe + '.failed')) { Remove-Item -LiteralPath ($exe + '.failed') -Force -ErrorAction SilentlyContinue }\r\n" +
		"    if (Test-Path -LiteralPath $exe) { Move-Item -LiteralPath $exe -Destination ($exe + '.failed') -Force -ErrorAction Stop }\r\n" +
		"    Copy-Item -LiteralPath $prev -Destination $exe -Force -ErrorAction Stop\r\n" +
		"    Remove-Item -LiteralPath $pend -Force -ErrorAction SilentlyContinue\r\n" +
		"  } catch { Log ('Rollback file swap error: ' + $_.Exception.Message) }\r\n" +
		"  if (Try-Start 3) { Log 'Rollback succeeded; service Running on .prev' } else { Log 'ERROR: Service still not Running after rollback' }\r\n" +
		"} else {\r\n" +
		"  Log 'ERROR: Service failed to start and no .prev backup exists'\r\n" +
		"}\r\n" +
		"$null = & schtasks.exe /Delete /TN $taskName /F 2>&1\r\n" +
		"Remove-Item -LiteralPath $MyInvocation.MyCommand.Path -Force -ErrorAction SilentlyContinue\r\n",
		psQuote(serviceName), psQuote(currentExe), psQuote(prevExe), psQuote(pendingMarker), psQuote(logPath), psQuote(taskName),
	)

	if err := os.WriteFile(helperPath, []byte(script), 0o700); err != nil {
		return fmt.Errorf("write restart helper: %w", err)
	}

	sysRoot := os.Getenv("SystemRoot")
	if sysRoot == "" {
		sysRoot = `C:\Windows`
	}
	psExe := filepath.Join(sysRoot, "System32", "WindowsPowerShell", "v1.0", "powershell.exe")

	// Primary path: launch via Windows Task Scheduler as an independent SYSTEM task
	// so stopping CompliaEndpoint (or its Job Object) can NEVER kill the restart supervisor.
	tr := fmt.Sprintf(`"%s" -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "%s"`, psExe, helperPath)
	createCmd := exec.Command("schtasks.exe", "/Create", "/F", "/RU", "SYSTEM", "/RL", "HIGHEST", "/SC", "ONCE", "/ST", "00:00", "/SD", "01/01/2099", "/TN", taskName, "/TR", tr)
	createCmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	if err := createCmd.Run(); err == nil {
		runCmd := exec.Command("schtasks.exe", "/Run", "/TN", taskName)
		runCmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
		if runErr := runCmd.Run(); runErr == nil {
			return nil
		}
	}

	// Fallback path: detached process with CREATE_BREAKAWAY_FROM_JOB so it survives service stop.
	const (
		createNewProcessGroup  = 0x00000200
		detachedProcess        = 0x00000008
		createNoWindow         = 0x08000000
		createBreakawayFromJob = 0x01000000
	)
	cmd := exec.Command(psExe, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File", helperPath)
	cmd.SysProcAttr = &syscall.SysProcAttr{
		HideWindow:    true,
		CreationFlags: createNewProcessGroup | detachedProcess | createNoWindow | createBreakawayFromJob,
	}
	if err := cmd.Start(); err != nil {
		cmd2 := exec.Command(psExe, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File", helperPath)
		cmd2.SysProcAttr = &syscall.SysProcAttr{
			HideWindow:    true,
			CreationFlags: createNewProcessGroup | detachedProcess | createNoWindow,
		}
		if err2 := cmd2.Start(); err2 != nil {
			return fmt.Errorf("launch restart helper: %w", err2)
		}
		_ = cmd2.Process.Release()
		return nil
	}
	_ = cmd.Process.Release()
	return nil
}
