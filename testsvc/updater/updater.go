package updater

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const PendingSuffix = ".pending_verify"
const PrevSuffix = ".prev"

// VerifyFileSHA256 verifies a file's SHA-256 hex digest against expectedHex.
func VerifyFileSHA256(path, expectedHex string) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return err
	}
	got := hex.EncodeToString(h.Sum(nil))
	if got != expectedHex {
		return fmt.Errorf("sha256 mismatch: got %s want %s", got, expectedHex)
	}
	return nil
}

// Buggy 2.5.4 binaries must never be kept as the rollback target.
var bannedRollbackSHA256 = map[string]bool{
	"d5c08c26f677e61d7b1b73d0d983864efe15bddf1a289e20a0cb2fa4419e4ca0": true, // service 2.5.4
	"98cd33aa17caa7ac24ce05b0aed9b3cbd3826502f1d5d7687e8c5e2970dea23c": true, // sampler 2.5.4
	"2fcc7950346d69384b95d09048d0c903c28b7887b0a4f56f424d4f78492606ea": true, // nativehost 2.5.4
}

func fileSHA256(path string) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return ""
	}
	return hex.EncodeToString(h.Sum(nil))
}

func fileExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

func isBannedRollback(path string) bool {
	sum := fileSHA256(path)
	return sum != "" && bannedRollbackSHA256[sum]
}

// replaceBinary overwrites dest with src. A running Windows executable cannot be
// opened for writing, but it can usually be renamed. If the overwrite fails,
// move the existing file aside and put the new file in its place.
func replaceBinary(src, dest string) error {
	if err := copyFile(src, dest); err == nil {
		return nil
	}
	aside := dest + ".old-" + strconv.FormatInt(time.Now().UTC().UnixNano(), 16)
	if err := os.Rename(dest, aside); err != nil {
		return err
	}
	if err := os.Rename(src, dest); err != nil {
		if copyErr := copyFile(src, dest); copyErr != nil {
			_ = os.Rename(aside, dest)
			return copyErr
		}
	}
	return nil
}

func copyFile(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o755)
	if err != nil {
		return err
	}
	_, err = io.Copy(out, in)
	cerr := out.Close()
	if err != nil {
		return err
	}
	return cerr
}

// RepairRollbackTarget replaces a banned .prev (the buggy 2.5.4 build) with the
// currently running binary, but only when that binary is not itself awaiting
// health verification.
func RepairRollbackTarget(currentExe string) {
	prevPath := currentExe + PrevSuffix
	if !isBannedRollback(prevPath) {
		return
	}
	if _, err := os.Stat(currentExe + PendingSuffix); err == nil {
		return
	}
	if isBannedRollback(currentExe) {
		return
	}
	_ = copyFile(currentExe, prevPath)
}

// StageUpdate backs up currentExe to currentExe+".prev", replaces currentExe with stagedNewExe,
// and writes a ".pending_verify" marker so the new process must pass its 60s post-restart health check.
func StageUpdate(currentExe, stagedNewExe, expectedSHA256 string) error {
	expectedSHA256 = strings.ToLower(strings.TrimSpace(expectedSHA256))
	if len(expectedSHA256) != 64 {
		return errors.New("expectedSHA256 is required (64-hex SHA-256) before staging update")
	}
	if err := VerifyFileSHA256(stagedNewExe, expectedSHA256); err != nil {
		return err
	}
	// Prevent staging the exact same version twice from overwriting the known-good rollback (.prev) binary!
	if VerifyFileSHA256(currentExe, expectedSHA256) == nil {
		_ = os.Remove(stagedNewExe)
		return nil
	}
	prevPath := currentExe + PrevSuffix
	RepairRollbackTarget(currentExe)
	if isBannedRollback(prevPath) && !isBannedRollback(currentExe) {
		_ = copyFile(currentExe, prevPath)
	}
	// If a previous unverified update is still pending verification AND a known-good .prev already exists,
	// preserve the known-good .prev copy instead of overwriting it with an unverified binary.
	if _, pendErr := os.Stat(currentExe + PendingSuffix); pendErr == nil {
		if _, prevErr := os.Stat(prevPath); prevErr == nil && !isBannedRollback(prevPath) {
			if err := replaceBinary(stagedNewExe, currentExe); err != nil {
				return fmt.Errorf("replace pending binary: %w", err)
			}
			_ = os.Remove(stagedNewExe)
			_ = os.WriteFile(currentExe+PendingSuffix, []byte(time.Now().UTC().Format(time.RFC3339)), 0600)
			return nil
		}
	}
	backupPath := prevPath
	_ = os.Remove(prevPath)
	if err := os.Rename(currentExe, prevPath); err != nil {
		// .prev can be locked by another process (seen on Gorakhnath sampler .prev).
		// Keep a known-good copy under .prevgood and move the current file aside.
		alt := currentExe + ".prevgood"
		_ = os.Remove(alt)
		if err2 := os.Rename(currentExe, alt); err2 != nil {
			return fmt.Errorf("backup previous binary: %w", err)
		}
		backupPath = alt
	}
	if err := os.Rename(stagedNewExe, currentExe); err != nil {
		_ = os.Rename(backupPath, currentExe)
		return fmt.Errorf("install new binary: %w", err)
	}
	if backupPath != prevPath && !isBannedRollback(backupPath) {
		_ = copyFile(backupPath, prevPath)
	}
	_ = os.WriteFile(currentExe+PendingSuffix, []byte(time.Now().UTC().Format(time.RFC3339)), 0600)
	return nil
}

func cleanupOldAside(base string) {
	matches, err := filepath.Glob(base + ".old-*")
	if err != nil {
		return
	}
	for _, m := range matches {
		_ = os.Remove(m)
	}
}

// StageSiblingUpdate replaces a sibling binary (sampler or nativehost) safely even when
// the previous executable or .prev is currently running/locked on Windows.
// Sibling binaries do not run VerifyPostRestartHealth, so any stale .pending_verify
// marker is removed rather than created, and a banned 2.5.4 .prev is never kept.
func StageSiblingUpdate(currentExe, stagedNewExe, expectedSHA256 string) error {
	expectedSHA256 = strings.ToLower(strings.TrimSpace(expectedSHA256))
	if len(expectedSHA256) != 64 {
		return errors.New("expectedSHA256 is required (64-hex SHA-256) before staging sibling update")
	}
	if err := VerifyFileSHA256(stagedNewExe, expectedSHA256); err != nil {
		return err
	}
	cleanupOldAside(currentExe)
	_ = os.Remove(currentExe + PendingSuffix)
	if VerifyFileSHA256(currentExe, expectedSHA256) == nil {
		_ = os.Remove(stagedNewExe)
		return nil
	}
	prevPath := currentExe + PrevSuffix
	if fileExists(currentExe) && !isBannedRollback(currentExe) {
		if err := copyFile(currentExe, prevPath); err != nil {
			asidePrev := prevPath + ".old-" + strconv.FormatInt(time.Now().UTC().UnixNano(), 16)
			_ = os.Rename(prevPath, asidePrev)
			if err2 := copyFile(currentExe, prevPath); err2 != nil {
				_ = copyFile(currentExe, currentExe+".prevgood")
			}
		}
	} else if isBannedRollback(prevPath) {
		_ = os.Remove(prevPath)
	}
	if err := replaceBinary(stagedNewExe, currentExe); err != nil {
		return fmt.Errorf("replace sibling binary: %w", err)
	}
	_ = os.Remove(stagedNewExe)
	_ = os.Remove(currentExe + PendingSuffix)
	return nil
}

// Rollback restores currentExe+".prev" back to currentExe and clears the pending marker.
func Rollback(currentExe string) error {
	prevPath := currentExe + PrevSuffix
	if isBannedRollback(prevPath) || !fileExists(prevPath) {
		alt := currentExe + ".prevgood"
		if fileExists(alt) && !isBannedRollback(alt) {
			prevPath = alt
		}
	}
	if _, err := os.Stat(prevPath); err != nil {
		return errors.New("no previous binary (.prev) available for rollback")
	}
	if isBannedRollback(prevPath) {
		return errors.New("rollback target is a banned build")
	}
	brokenPath := currentExe + ".failed"
	_ = os.Remove(brokenPath)
	_ = os.Rename(currentExe, brokenPath)
	if err := os.Rename(prevPath, currentExe); err != nil {
		return fmt.Errorf("restore previous binary: %w", err)
	}
	_ = os.Remove(currentExe + PendingSuffix)
	return nil
}

// VerifyPostRestartHealth checks if an update is pending verification. If healthCheck() returns nil
// within timeout (default 60s), the update is promoted (pending marker removed). Otherwise, it
// automatically rolls back to currentExe+".prev".
func VerifyPostRestartHealth(currentExe string, timeout time.Duration, healthCheck func() error) (rolledBack bool, err error) {
	marker := currentExe + PendingSuffix
	if _, statErr := os.Stat(marker); statErr != nil {
		return false, nil
	}
	crashes := readCrashCount(marker) + 1
	_ = os.WriteFile(marker, []byte(fmt.Sprintf("%s crash_count=%d", time.Now().UTC().Format(time.RFC3339), crashes)), 0600)
	if crashes >= 3 {
		if rbErr := Rollback(currentExe); rbErr != nil {
			return false, fmt.Errorf("repeated crash and rollback failed: %w", rbErr)
		}
		return true, errors.New("auto-rolled-back: new version crashed repeatedly")
	}
	if timeout <= 0 {
		timeout = 60 * time.Second
	}
	ch := make(chan error, 1)
	go func() { ch <- healthCheck() }()

	select {
	case res := <-ch:
		if res == nil {
			_ = os.Remove(marker)
			RepairRollbackTarget(currentExe)
			return false, nil
		}
		if rbErr := Rollback(currentExe); rbErr != nil {
			return false, fmt.Errorf("health check failed (%v) and rollback failed: %w", res, rbErr)
		}
		return true, res
	case <-time.After(timeout):
		if rbErr := Rollback(currentExe); rbErr != nil {
			return false, fmt.Errorf("health check timed out and rollback failed: %w", rbErr)
		}
		return true, errors.New("post-restart health check timed out")
	}
}

func readCrashCount(marker string) int {
	raw, err := os.ReadFile(marker)
	if err != nil {
		return 0
	}
	text := string(raw)
	idx := strings.LastIndex(text, "crash_count=")
	if idx < 0 {
		return 0
	}
	n, err := strconv.Atoi(strings.TrimSpace(text[idx+len("crash_count="):]))
	if err != nil || n < 0 {
		return 0
	}
	return n
}

// IsNewerVersion returns true ONLY if candidate is strictly greater than current (semver X.Y.Z).
// Rejects equal versions, malformed versions, and downgrades.
func IsNewerVersion(candidate, current string) bool {
	parse := func(v string) ([3]int, bool) {
		v = strings.TrimPrefix(strings.TrimSpace(v), "v")
		if idx := strings.IndexAny(v, "-+"); idx >= 0 {
			v = v[:idx]
		}
		parts := strings.Split(v, ".")
		if len(parts) < 2 || len(parts) > 3 {
			return [3]int{}, false
		}
		var nums [3]int
		for i := 0; i < len(parts); i++ {
			n, err := strconv.Atoi(parts[i])
			if err != nil || n < 0 {
				return [3]int{}, false
			}
			nums[i] = n
		}
		return nums, true
	}
	c, ok1 := parse(candidate)
	cur, ok2 := parse(current)
	if !ok1 || !ok2 {
		return false
	}
	for i := 0; i < 3; i++ {
		if c[i] > cur[i] {
			return true
		}
		if c[i] < cur[i] {
			return false
		}
	}
	return false
}
