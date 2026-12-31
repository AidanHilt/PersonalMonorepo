// Command voice-launch-helper is the host-side launcher for picrophone's macOS
// voice app. It serves two requests on a per-session Unix socket in an
// owner-only directory that the sandboxed `pi` account reaches through two ACL
// entries: a picrophone stt launch through /usr/bin/open on the pinned
// Picrophone.app bundle, and a bounded tts playback through the picrophone CLI
// beside it, with the text on its stdin. It never runs a shell and never takes
// an executable, an app path, an argument or an input file from a request.
package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/signal"
	"os/user"
	"path/filepath"
	"strconv"
	"syscall"
	"time"
)

const (
	defaultSttDir     = "/tmp/picrophone"
	defaultSocketRoot = "/tmp"
	defaultPiUser     = "pi"

	// socketName sits inside a fresh per-session directory.
	socketName = "launch.sock"

	// socketDirPerm and socketPerm are owner-only: the sandboxed `pi` account
	// reaches the socket through the two ACL entries ipcAccessRules names,
	// never through a group or world bit. The bearer token, not the
	// filesystem, is what authenticates a request.
	socketDirPerm = 0o700
	socketPerm    = 0o600
)

// startupInfo is the JSON line written to --info-file (mode 0600), the one
// channel the token reaches the launcher through.
type startupInfo struct {
	Socket string `json:"socket"`
	Token  string `json:"token"`
}

func main() {
	if err := run(os.Args[1:], os.Stdout, os.Stderr); err != nil {
		fmt.Fprintln(os.Stderr, "voice-launch-helper:", err)
		os.Exit(1)
	}
}

// run contains all of main's logic other than the process exit itself, so it
// can be driven by a test with fake stdout/stderr writers.
func run(args []string, stdout, stderr io.Writer) error {
	fs := flag.NewFlagSet("voice-launch-helper", flag.ContinueOnError)
	fs.SetOutput(stderr)
	appPath := fs.String("app", "", "absolute path to the pinned Picrophone.app bundle in the Nix store (required)")
	sttDir := fs.String("stt-dir", defaultSttDir, "directory the sandboxed pi account binds its stt sockets in")
	socketRoot := fs.String("socket-root", defaultSocketRoot, "parent directory for this session's socket directory (mode 0700, pi reached by ACL only)")
	infoFile := fs.String("info-file", "", "path to write the startup {socket,token} JSON line to (required, mode 0600)")
	piUser := fs.String("pi-user", defaultPiUser, "account the sandboxed pi process runs as; it owns the stt sockets and gets the two ACL entries on this session's socket")
	parentPID := fs.Int("parent-pid", 0, "if set, shut down once this PID is no longer alive")
	if err := fs.Parse(args); err != nil {
		return err
	}

	logger := log.New(stderr, "voice-launch-helper: ", log.LstdFlags)

	if *infoFile == "" {
		return errors.New("--info-file is required: it is the only channel the session token reaches the launcher through")
	}
	app, err := validateAppBundle(*appPath, storeRootPrefix)
	if err != nil {
		return err
	}
	// The playback binary is the app bundle's own sibling: it is fixed by
	// --app, never by a request.
	ttsBin, err := validateTTSBinary(filepath.Join(filepath.Dir(app), ttsBinaryName), storeRootPrefix)
	if err != nil {
		return err
	}
	if err := validateOpenBinary(openBinary); err != nil {
		return err
	}
	account, err := user.Lookup(*piUser)
	if err != nil {
		return fmt.Errorf("resolving the %q account: %w", *piUser, err)
	}
	uid, err := strconv.ParseUint(account.Uid, 10, 32)
	if err != nil {
		return fmt.Errorf("parsing the %q account's uid %q: %w", *piUser, account.Uid, err)
	}
	validator, err := newSocketValidator(*sttDir, uint32(uid))
	if err != nil {
		return err
	}

	sockDir, err := os.MkdirTemp(*socketRoot, "pi-voice-")
	if err != nil {
		return fmt.Errorf("creating the per-session socket directory: %w", err)
	}
	// Removes the listening socket with the directory, on every exit path
	// including a startup failure below.
	defer func() {
		if rmErr := os.RemoveAll(sockDir); rmErr != nil {
			logger.Printf("error removing %s: %v", sockDir, rmErr)
		}
	}()
	if err := os.Chmod(sockDir, socketDirPerm); err != nil {
		return fmt.Errorf("setting %s's mode: %w", sockDir, err)
	}
	sockPath := filepath.Join(sockDir, socketName)
	listener, err := net.Listen("unix", sockPath)
	if err != nil {
		return fmt.Errorf("binding %s: %w", sockPath, err)
	}
	defer listener.Close()
	if err := os.Chmod(sockPath, socketPerm); err != nil {
		return fmt.Errorf("setting %s's mode: %w", sockPath, err)
	}
	// The account's access is added after bind(2) and before anything below
	// announces the socket, so a launcher that saw the info file can rely on
	// the grant the profile it generates encodes. Any failure here, including
	// an entry that did not take, stops the helper before it is reachable.
	if err := applyIPCAccess(sockDir, sockPath, account.Username); err != nil {
		return fmt.Errorf("granting the %q account access to %s: %w", account.Username, sockDir, err)
	}

	token, err := newToken()
	if err != nil {
		return fmt.Errorf("generating the session token: %w", err)
	}
	info, err := json.Marshal(startupInfo{Socket: sockPath, Token: token})
	if err != nil {
		return fmt.Errorf("encoding the startup info: %w", err)
	}
	// O_EXCL: the launcher hands over a name it has not created, and a file
	// already at that path is somebody else's -- the token must not be
	// written into it.
	infoHandle, err := os.OpenFile(*infoFile, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return fmt.Errorf("creating --info-file: %w", err)
	}
	if _, err := infoHandle.Write(append(info, '\n')); err != nil {
		infoHandle.Close()
		return fmt.Errorf("writing --info-file: %w", err)
	}
	if err := infoHandle.Close(); err != nil {
		return fmt.Errorf("writing --info-file: %w", err)
	}
	fmt.Fprintf(stdout, "voice-launch-helper: listening on %s\n", sockPath)
	logger.Println("listening on", sockPath)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(sigCh)
	go func() {
		select {
		case <-sigCh:
			logger.Println("received shutdown signal")
			cancel()
		case <-ctx.Done():
		}
	}()
	if *parentPID > 0 {
		go watchParent(ctx, *parentPID, cancel, logger)
	}
	// Accept blocks; closing the listener is what unblocks it on shutdown.
	go func() {
		<-ctx.Done()
		listener.Close()
	}()

	srv := newServer(ctx, app, ttsBin, validator, token, logger)
	// A shutdown waits for the requests it cancelled, so no playback's synth
	// outlives the helper that started it.
	defer srv.wait(ttsStopGrace + 2*time.Second)
	for {
		conn, err := listener.Accept()
		if err != nil {
			if ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				return nil
			}
			return fmt.Errorf("accepting a connection on %s: %w", sockPath, err)
		}
		srv.wg.Add(1)
		go func() {
			defer srv.wg.Done()
			srv.handle(conn)
		}()
	}
}

func newToken() (string, error) {
	buf := make([]byte, 32)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf), nil
}

func watchParent(ctx context.Context, pid int, cancel context.CancelFunc, logger *log.Logger) {
	ticker := time.NewTicker(1 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			proc, err := os.FindProcess(pid)
			if err != nil {
				logger.Printf("parent pid %d no longer found: %v", pid, err)
				cancel()
				return
			}
			if err := proc.Signal(syscall.Signal(0)); err != nil {
				logger.Printf("parent pid %d no longer alive: %v", pid, err)
				cancel()
				return
			}
		}
	}
}
