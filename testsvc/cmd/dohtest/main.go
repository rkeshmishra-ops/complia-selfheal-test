package main

import (
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"time"

	"complia-selfheal-test/doh"
)

func main() {
	target := "https://complia-desktop.rkeshmishra.workers.dev/health"
	if len(os.Args) > 1 && os.Args[1] != "" {
		target = os.Args[1]
	}
	client := &http.Client{
		Timeout:   20 * time.Second,
		Transport: doh.NewDoHTransport(),
	}
	resp, err := client.Get(target)
	if err != nil {
		fmt.Fprintf(os.Stderr, "FAIL: %v\n", err)
		os.Exit(1)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
	if resp.StatusCode != 200 || !strings.Contains(string(body), "complia-desktop") {
		fmt.Fprintf(os.Stderr, "FAIL: status=%d body=%s\n", resp.StatusCode, string(body))
		os.Exit(1)
	}
	fmt.Printf("OK status=%d body=%s\n", resp.StatusCode, strings.TrimSpace(string(body)))
}
