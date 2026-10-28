// orbd is the entrypoint of an Amp orb running as an Agent Substrate actor.
//
// Substrate has no exec API, so the dispatch program cannot run
// `amp orb bootstrap` inside the actor the way the Docker example does with
// `docker exec`. Instead orbd listens on the actor's HTTP port (reached
// through atenet-router with the `ate-target-actor` header, which also
// resumes a suspended actor) and starts the bootstrap when it is handed a
// token:
//
//	GET  /readyz     wakeup probe
//	POST /bootstrap  {"token": "...", "ampUrl": "..."}: (re)start amp orb bootstrap
//	GET  /status     whether bootstrap runs, and its pid
//
// A spawn after a pause restores the actor from a full snapshot, so the old
// bootstrap process comes back with dead connections and an expired token.
// A bootstrap with a new token therefore replaces the running one; the same
// token while it still runs is a no-op, which keeps spawn idempotent.
package main

import (
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"sync"
	"syscall"
	"time"
)

var diagCommands = [][]string{
	{"id"},
	{"grep", "Cap", "/proc/self/status"},
	{"ls", "-ln", "/usr/local/bin", "/home"},
	{"runuser", "-u", "user", "--", "id"},
	{"runuser", "-u", "user", "--", "/usr/local/bin/amp", "--version"},
	{"runuser", "-u", "user", "--", "sudo", "-n", "true"},
	{"/usr/local/bin/amp", "--version"},
	{"sudo", "-n", "true"},
	{"git", "ls-remote", "--heads", "https://github.com/octocat/Hello-World"},
	{"curl", "-sS", "-o", "/dev/null", "-w", "%{http_code}\n", "-m", "10", "https://ampcode.com/"},
}

type bootstrapRequest struct {
	Token  string `json:"token"`
	AmpURL string `json:"ampUrl"`
}

type supervisor struct {
	mu    sync.Mutex
	cmd   *exec.Cmd
	token string
	done  chan struct{}
}

func (s *supervisor) running() bool {
	if s.cmd == nil {
		return false
	}
	select {
	case <-s.done:
		return false
	default:
		return true
	}
}

// stop kills the bootstrap's whole process group and waits for it to exit.
func (s *supervisor) stop() {
	if !s.running() {
		return
	}
	pgid := s.cmd.Process.Pid
	_ = syscall.Kill(-pgid, syscall.SIGTERM)
	select {
	case <-s.done:
	case <-time.After(10 * time.Second):
		_ = syscall.Kill(-pgid, syscall.SIGKILL)
		<-s.done
	}
}

func (s *supervisor) start(req bootstrapRequest) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.running() && s.token == req.Token {
		return false, nil
	}
	s.stop()

	env := []string{
		"HOME=/home/user",
		"USER=user",
		"LOGNAME=user",
		"SHELL=/bin/bash",
		"PATH=/home/user/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
		"LANG=C.UTF-8",
		"ORB_TOKEN=" + req.Token,
	}
	if req.AmpURL != "" {
		env = append(env, "AMP_URL="+req.AmpURL)
	}
	// runuser drops to the image's default user, as Amp expects. Substrate's
	// gVisor sandbox cannot run it (the image's files all belong to root,
	// uid 1000 cannot exec, and setuid sudo is ignored), so there
	// ORBD_RUN_AS=root runs the bootstrap as root, still in /home/user.
	cmd := exec.Command("runuser", "-u", "user", "--", "/usr/local/bin/amp", "orb", "bootstrap")
	if os.Getenv("ORBD_RUN_AS") == "root" {
		cmd = exec.Command("/usr/local/bin/amp", "orb", "bootstrap")
		env[1], env[2] = "USER=root", "LOGNAME=root"
	}
	cmd.Dir = "/home/user"
	cmd.Env = env
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		return false, err
	}
	done := make(chan struct{})
	go func() {
		err := cmd.Wait()
		log.Printf("orbd: amp orb bootstrap (pid %d) exited: %v", cmd.Process.Pid, err)
		close(done)
	}()
	s.cmd, s.token, s.done = cmd, req.Token, done
	log.Printf("orbd: started amp orb bootstrap (pid %d)", cmd.Process.Pid)
	return true, nil
}

func main() {
	addr := os.Getenv("ORBD_ADDR")
	if addr == "" {
		addr = ":80"
	}
	s := &supervisor{}

	http.HandleFunc("/readyz", func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte("ok\n"))
	})
	http.HandleFunc("/status", func(w http.ResponseWriter, r *http.Request) {
		s.mu.Lock()
		defer s.mu.Unlock()
		st := map[string]any{"running": s.running()}
		if s.running() {
			st["pid"] = s.cmd.Process.Pid
		}
		json.NewEncoder(w).Encode(st)
	})
	http.HandleFunc("/bootstrap", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "POST only", http.StatusMethodNotAllowed)
			return
		}
		var req bootstrapRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.Token == "" {
			http.Error(w, "body must be JSON with a token", http.StatusBadRequest)
			return
		}
		started, err := s.start(req)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		if started {
			w.WriteHeader(http.StatusAccepted)
			w.Write([]byte("started\n"))
			return
		}
		w.Write([]byte("already running\n"))
	})

	// Substrate has no exec API, so GET /diag reports a fixed set of facts
	// about the sandbox (users, permissions, capabilities, egress). It takes
	// no input.
	http.HandleFunc("/diag", func(w http.ResponseWriter, r *http.Request) {
		for _, c := range diagCommands {
			out, err := exec.Command(c[0], c[1:]...).CombinedOutput()
			fmt.Fprintf(w, "$ %s\n%s", strings.Join(c, " "), out)
			if err != nil {
				fmt.Fprintf(w, "(%v)\n", err)
			}
		}
	})

	log.Printf("orbd: listening on %s", addr)
	log.Fatal(http.ListenAndServe(addr, nil))
}
