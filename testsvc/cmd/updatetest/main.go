package main

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"os"

	"complia-selfheal-test/updater"
)

func fileSha256(p string) (string, error) {
	f, err := os.Open(p)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func main() {
	if len(os.Args) < 4 {
		fmt.Fprintln(os.Stderr, "usage: updatetest <serviceName|--sibling> <currentExe> <stagedNewExe>")
		os.Exit(2)
	}
	svcName, curExe, stagedExe := os.Args[1], os.Args[2], os.Args[3]
	sha, err := fileSha256(stagedExe)
	if err != nil {
		fmt.Fprintln(os.Stderr, "hash staged:", err)
		os.Exit(1)
	}
	if svcName == "--sibling" {
		if err := updater.StageSiblingUpdate(curExe, stagedExe, sha); err != nil {
			fmt.Fprintln(os.Stderr, "StageSiblingUpdate:", err)
			os.Exit(1)
		}
		fmt.Println("SIBLING_UPDATED_OK")
		return
	}
	if err := updater.StageUpdate(curExe, stagedExe, sha); err != nil {
		fmt.Fprintln(os.Stderr, "StageUpdate:", err)
		os.Exit(1)
	}
	if err := updater.TriggerServiceRestart(svcName, curExe); err != nil {
		fmt.Fprintln(os.Stderr, "TriggerServiceRestart:", err)
		os.Exit(1)
	}
	fmt.Println("UPDATE_TRIGGERED_OK")
}
