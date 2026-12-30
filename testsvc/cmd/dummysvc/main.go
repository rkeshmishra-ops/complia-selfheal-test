package main

import (
	"os"
	"path/filepath"
	"time"

	"golang.org/x/sys/windows/svc"
)

var ver = "v1"

type h struct{}

func (h) Execute(args []string, r <-chan svc.ChangeRequest, s chan<- svc.Status) (bool, uint32) {
	s <- svc.Status{State: svc.StartPending}
	s <- svc.Status{State: svc.Running, Accepts: svc.AcceptStop | svc.AcceptShutdown}
	_ = os.MkdirAll("C:\\selfheal-test", 0755)
	if len(os.Args) <= 1 || os.Args[1] != "MeshAgent" {
		_ = os.WriteFile("C:\\selfheal-test\\running-version.txt", []byte(ver), 0644)
	}
	dir := filepath.Join(os.Getenv("ProgramData"), "Complia", "Endpoint")
	_ = os.MkdirAll(dir, 0755)
	t := time.NewTicker(20 * time.Second)
	defer t.Stop()
	for {
		select {
		case c := <-r:
			if c.Cmd == svc.Stop || c.Cmd == svc.Shutdown {
				s <- svc.Status{State: svc.StopPending}
				return false, 0
			}
		case <-t.C:
			_ = os.WriteFile(filepath.Join(dir, "queue.json"), []byte(time.Now().String()), 0644)
		}
	}
}

func main() {
	name := "CompliaEndpoint"
	if len(os.Args) > 1 && os.Args[1] == "MeshAgent" {
		name = "Mesh Agent"
	}
	_ = svc.Run(name, h{})
}
