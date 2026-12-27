// Command voice-launch-helper is the host-side launcher for picrophone's
// macOS voice app. It runs as the invoking host user, outside the nono
// sandbox, on a per-session Unix socket in an owner-only directory that
// exactly one other account (the sandboxed `pi`) reaches through two ACL
// entries. It authenticates each request with one per-session bearer token,
// validates the requested Picrophone stt launch, and runs /usr/bin/open on
// the pinned pi-extra-extensions Picrophone.app bundle. It never runs a
// shell and never takes an executable or an app path from a request.
package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"os/user"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	// openBinary is the only executable this helper ever runs. macOS's own
	// Launch Services front end, never taken from a request.
	openBinary = "/usr/bin/open"

	// appBundleName is the bundle the pinned pi-extra-extensions output
	// carries; --app names it inside storeRootPrefix.
	appBundleName = "Picrophone.app"

	// chmodBinary and lsBinary are the macOS tools that carry and report ACL
	// entries. Both are used by absolute path: a PATH lookup could resolve to
	// a GNU coreutils shim that has no `+a` support.
	chmodBinary = "/bin/chmod"
	lsBinary    = "/bin/ls"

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

	maxRequestBytes = 4096
	maxArgvArgs     = 16
	maxReasonLen    = 200

	requestReadTimeout   = 5 * time.Second
	responseWriteTimeout = 5 * time.Second
	openTimeout          = 20 * time.Second
	stderrTailLimit      = 2048
)

// storeRootPrefix constrains --app to the read-only Nix store, so the app can
// never live somewhere the sandboxed `pi` account could rewrite. A variable
// only so a test can point it at a fixture; nothing at run time changes it.
var storeRootPrefix = "/nix/store"

// sttSocketNamePattern is the filename picrophone's mac.ts binds inside the
// stt directory: stt-<pid>-<timestamp>.sock.
var sttSocketNamePattern = regexp.MustCompile(`^stt-[0-9]{1,20}-[0-9]{1,20}\.sock$`)

// localePattern is a BCP-47-shaped tag, bounded so a request cannot smuggle
// anything but a locale through --locale.
var localePattern = regexp.MustCompile(`^[A-Za-z]{2,3}(-[A-Za-z0-9]{1,8})*$`)

// modelPattern is a WhisperKit model identifier.
var modelPattern = regexp.MustCompile(`^[A-Za-z0-9._-]{1,64}$`)

// launchRequest is the one JSON object a client may send.
type launchRequest struct {
	Token string   `json:"token"`
	Argv  []string `json:"argv"`
}

// launchResponse is this helper's reply; Error is only ever set on
// OK == false and is bounded before it is written.
type launchResponse struct {
	OK    bool   `json:"ok"`
	Error string `json:"error,omitempty"`
}

// startupInfo is the JSON line written to --info-file (mode 0600), the one
// channel the token reaches the launcher through.
type startupInfo struct {
	Socket string `json:"socket"`
	Token  string `json:"token"`
}

// sttOptions is the validated subset of picrophone's `stt` command line.
type sttOptions struct {
	socket    string
	silenceMs int
	locale    string
	engine    string
	model     string
	onDevice  bool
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

	srv := newServer(app, validator, token, logger)
	for {
		conn, err := listener.Accept()
		if err != nil {
			if ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				return nil
			}
			return fmt.Errorf("accepting a connection on %s: %w", sockPath, err)
		}
		go srv.handle(conn)
	}
}

func newToken() (string, error) {
	buf := make([]byte, 32)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf), nil
}

// validateAppBundle resolves --app and refuses anything the sandboxed
// account could have written: it has to be the named bundle, inside
// storeRoot, symlink-free, and not group- or other-writable.
func validateAppBundle(path, storeRoot string) (string, error) {
	if path == "" {
		return "", errors.New("--app is required")
	}
	if strings.ContainsRune(path, 0) {
		return "", errors.New("--app carries a NUL byte")
	}
	if !filepath.IsAbs(path) {
		return "", fmt.Errorf("--app %q is not an absolute path", path)
	}
	if path != filepath.Clean(path) {
		return "", fmt.Errorf("--app %q is not a clean path", path)
	}
	if filepath.Base(path) != appBundleName {
		return "", fmt.Errorf("--app %q does not name %s", path, appBundleName)
	}
	realStore, err := filepath.EvalSymlinks(storeRoot)
	if err != nil {
		return "", fmt.Errorf("resolving %s: %w", storeRoot, err)
	}
	real, err := filepath.EvalSymlinks(path)
	if err != nil {
		return "", fmt.Errorf("--app %q does not resolve: %w", path, err)
	}
	if !strings.HasPrefix(real, realStore+string(filepath.Separator)) {
		return "", fmt.Errorf("--app %q resolves to %q, which is outside %s", path, real, realStore)
	}
	fi, err := os.Lstat(real)
	if err != nil {
		return "", fmt.Errorf("statting %q: %w", real, err)
	}
	if !fi.IsDir() {
		return "", fmt.Errorf("--app %q is not a directory", path)
	}
	if perm := fi.Mode().Perm(); perm&0o022 != 0 {
		return "", fmt.Errorf("--app %q is writable by group or other (mode %#o)", path, perm)
	}
	return real, nil
}

// validateOpenBinary refuses an open(1) that is a symlink or writable by
// anyone but its owner.
func validateOpenBinary(path string) error {
	fi, err := os.Lstat(path)
	if err != nil {
		return fmt.Errorf("statting %s: %w", path, err)
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("%s is a symlink", path)
	}
	if !fi.Mode().IsRegular() {
		return fmt.Errorf("%s is not a regular file", path)
	}
	if perm := fi.Mode().Perm(); perm&0o022 != 0 {
		return fmt.Errorf("%s is writable by group or other (mode %#o)", path, perm)
	}
	return nil
}

// runCommand runs one fixed binary with an argv this helper built and returns
// its combined output. A variable only so a test can observe the exact
// invocation; nothing at run time replaces it.
var runCommand = func(binary string, argv []string) (string, error) {
	var out bytes.Buffer
	cmd := exec.Command(binary, argv...)
	cmd.Stdout = &out
	cmd.Stderr = &out
	err := cmd.Run()
	return out.String(), err
}

// ipcAccessRule is one macOS ACL entry the helper applies to its own IPC path:
// a named account and the single permission it is granted.
type ipcAccessRule struct {
	// path is the directory or socket the entry is applied to.
	path string
	// account is the one user the entry names.
	account string
	// permission is the one ACL permission the entry grants.
	permission string
}

// entry renders the chmod(1) ACL text, e.g. "user:pi allow search".
func (r ipcAccessRule) entry() string {
	return "user:" + r.account + " allow " + r.permission
}

// chmodArgv is the /bin/chmod invocation that adds this entry.
func (r ipcAccessRule) chmodArgv() []string {
	return []string{"+a", r.entry(), r.path}
}

// ipcAccessRules is the whole filesystem access the sandboxed account gets to
// this helper's IPC path: traverse the session directory, and the write that
// connect(2) checks on the socket. Nothing else, for nobody else.
func ipcAccessRules(dir, sock, account string) []ipcAccessRule {
	return []ipcAccessRule{
		{path: dir, account: account, permission: "search"},
		{path: sock, account: account, permission: "write"},
	}
}

// applyIPCAccess adds every rule and then re-reads the entries, so a chmod
// that silently did nothing (an unsupported filesystem, a stripped ACL) stops
// startup instead of publishing a socket the sandbox could never reach. It
// runs after bind(2) and before the helper announces the socket, which is what
// makes the launcher's "info file exists" gate also mean "access is in place".
func applyIPCAccess(dir, sock, account string) error {
	rules := ipcAccessRules(dir, sock, account)
	for _, rule := range rules {
		if out, err := runCommand(chmodBinary, rule.chmodArgv()); err != nil {
			return fmt.Errorf("%s %q on %s: %w%s", chmodBinary, rule.entry(), rule.path, err, tail(out))
		}
	}
	for _, rule := range rules {
		out, err := runCommand(lsBinary, []string{"-lde", rule.path})
		if err != nil {
			return fmt.Errorf("%s -lde %s: %w%s", lsBinary, rule.path, err, tail(out))
		}
		if !aclGranted(out, rule.account, rule.permission) {
			return fmt.Errorf("%s does not carry %q after %s +a, so the sandboxed account could not reach it", rule.path, rule.entry(), chmodBinary)
		}
	}
	return nil
}

// aclGranted reports whether an `ls -lde` listing carries an allow entry for
// account that includes permission. Entries are listed one per line in shapes
// like " 0: user:pi allow search"; a deny entry, or the same permission on a
// different account, is not a grant.
func aclGranted(listing, account, permission string) bool {
	needle := "user:" + account + " allow"
	for _, line := range strings.Split(listing, "\n") {
		at := strings.Index(line, needle)
		if at < 0 {
			continue
		}
		for _, word := range strings.FieldsFunc(line[at+len(needle):], func(r rune) bool {
			return r == ' ' || r == '\t' || r == ','
		}) {
			if word == permission {
				return true
			}
		}
	}
	return false
}

// tail renders a command's output as one bounded, prefixed reason fragment.
func tail(out string) string {
	flat := strings.Join(strings.Fields(out), " ")
	if flat == "" {
		return ""
	}
	return ": " + truncate(flat)
}

// socketValidator decides whether one requested stt socket path is the socket
// the sandboxed account just bound: a direct child of the stt directory, with
// picrophone's own name, pi-owned, and reachable without following a symlink.
type socketValidator struct {
	dir     string
	realDir string
	piUID   uint32
}

func newSocketValidator(dir string, piUID uint32) (*socketValidator, error) {
	if strings.ContainsRune(dir, 0) {
		return nil, errors.New("the stt socket directory carries a NUL byte")
	}
	if !filepath.IsAbs(dir) {
		return nil, fmt.Errorf("the stt socket directory %q is not an absolute path", dir)
	}
	if dir != filepath.Clean(dir) {
		return nil, fmt.Errorf("the stt socket directory %q is not a clean path", dir)
	}
	realDir, err := filepath.EvalSymlinks(dir)
	if err != nil {
		return nil, fmt.Errorf("resolving the stt socket directory %q: %w", dir, err)
	}
	return &socketValidator{dir: dir, realDir: realDir, piUID: piUID}, nil
}

// validate returns the resolved path to connect the app to, or an error
// naming why the requested path is not this session's stt socket.
func (v *socketValidator) validate(requested string) (string, error) {
	if requested == "" {
		return "", errors.New("the launch request carries no stt socket")
	}
	if strings.ContainsRune(requested, 0) {
		return "", errors.New("the stt socket path carries a NUL byte")
	}
	if !filepath.IsAbs(requested) {
		return "", fmt.Errorf("stt socket %q is not an absolute path", requested)
	}
	if requested != filepath.Clean(requested) {
		return "", fmt.Errorf("stt socket %q is not a clean path", requested)
	}
	base := filepath.Base(requested)
	if filepath.Dir(requested) != v.dir {
		return "", fmt.Errorf("stt socket %q is not directly inside %s", requested, v.dir)
	}
	if !sttSocketNamePattern.MatchString(base) {
		return "", fmt.Errorf("stt socket name %q is not a picrophone stt socket", base)
	}

	dirInfo, err := os.Lstat(v.realDir)
	if err != nil {
		return "", fmt.Errorf("stt socket directory %s is not usable: %w", v.dir, err)
	}
	if dirInfo.Mode()&os.ModeSymlink != 0 || !dirInfo.IsDir() {
		return "", fmt.Errorf("stt socket directory %s is not a real directory", v.dir)
	}
	if uid, ok := fileUID(dirInfo); !ok || uid != v.piUID {
		return "", fmt.Errorf("stt socket directory %s is not owned by the pi account", v.dir)
	}

	resolved := filepath.Join(v.realDir, base)
	info, err := os.Lstat(resolved)
	if err != nil {
		return "", fmt.Errorf("stt socket %s is not present: %w", requested, err)
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return "", fmt.Errorf("stt socket %s is a symlink", requested)
	}
	if info.Mode()&os.ModeSocket == 0 {
		return "", fmt.Errorf("stt socket %s is not a unix socket", requested)
	}
	if uid, ok := fileUID(info); !ok || uid != v.piUID {
		return "", fmt.Errorf("stt socket %s is not owned by the pi account", requested)
	}
	real, err := filepath.EvalSymlinks(resolved)
	if err != nil {
		return "", fmt.Errorf("stt socket %s does not resolve: %w", requested, err)
	}
	if real != resolved {
		return "", fmt.Errorf("stt socket %s resolves to %s", requested, real)
	}
	return resolved, nil
}

func fileUID(info os.FileInfo) (uint32, bool) {
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, false
	}
	return stat.Uid, true
}

// parseSttArgv accepts exactly picrophone's `stt` command line, in the shape
// mac.ts builds it, and refuses every token it does not name.
func parseSttArgv(argv []string) (sttOptions, error) {
	var opts sttOptions
	if len(argv) == 0 {
		return opts, errors.New("the launch request carries no arguments")
	}
	if len(argv) > maxArgvArgs {
		return opts, fmt.Errorf("the launch request carries %d arguments, at most %d are allowed", len(argv), maxArgvArgs)
	}
	if argv[0] != "stt" {
		return opts, fmt.Errorf("subcommand %q is not \"stt\"", truncate(argv[0]))
	}
	seen := make(map[string]bool, len(argv))
	value := func(i int, token string) (string, error) {
		if i+1 >= len(argv) {
			return "", fmt.Errorf("%s requires a value", token)
		}
		return argv[i+1], nil
	}
	for i := 1; i < len(argv); i++ {
		token := argv[i]
		switch token {
		case "--socket", "--silence-ms", "--locale", "--engine", "--model", "--on-device":
		default:
			return opts, fmt.Errorf("argument %q is not a picrophone stt option", truncate(token))
		}
		if seen[token] {
			return opts, fmt.Errorf("%s is given more than once", token)
		}
		seen[token] = true
		switch token {
		case "--on-device":
			opts.onDevice = true
		case "--socket":
			v, err := value(i, token)
			if err != nil {
				return opts, err
			}
			opts.socket = v
			i++
		case "--silence-ms":
			v, err := value(i, token)
			if err != nil {
				return opts, err
			}
			ms, err := strconv.Atoi(v)
			if err != nil || ms < 1 || ms > 60000 {
				return opts, fmt.Errorf("--silence-ms %q is not a value between 1 and 60000", truncate(v))
			}
			opts.silenceMs = ms
			i++
		case "--locale":
			v, err := value(i, token)
			if err != nil {
				return opts, err
			}
			if !localePattern.MatchString(v) {
				return opts, fmt.Errorf("--locale %q is not a locale tag", truncate(v))
			}
			opts.locale = v
			i++
		case "--engine":
			v, err := value(i, token)
			if err != nil {
				return opts, err
			}
			if v != "apple" && v != "whisper" {
				return opts, fmt.Errorf("--engine %q is not apple or whisper", truncate(v))
			}
			opts.engine = v
			i++
		case "--model":
			v, err := value(i, token)
			if err != nil {
				return opts, err
			}
			if !modelPattern.MatchString(v) {
				return opts, fmt.Errorf("--model %q is not a model identifier", truncate(v))
			}
			opts.model = v
			i++
		}
	}
	if opts.socket == "" {
		return opts, errors.New("the launch request carries no --socket")
	}
	return opts, nil
}

// openArgv builds the argv handed to /usr/bin/open: the fixed app bundle
// first, then the validated options. Nothing here comes from a request except
// already-validated values.
func (o sttOptions) openArgv(app, socketPath string) []string {
	argv := []string{"-n", app, "--args", "stt", "--socket", socketPath}
	if o.silenceMs > 0 {
		argv = append(argv, "--silence-ms", strconv.Itoa(o.silenceMs))
	}
	if o.locale != "" {
		argv = append(argv, "--locale", o.locale)
	}
	if o.onDevice {
		argv = append(argv, "--on-device")
	}
	if o.engine != "" {
		argv = append(argv, "--engine", o.engine)
	}
	if o.model != "" {
		argv = append(argv, "--model", o.model)
	}
	return argv
}

type server struct {
	app       string
	validator *socketValidator
	token     string
	logger    *log.Logger
	// runOpen is the test seam for launching the app.
	runOpen func(ctx context.Context, argv []string) (string, error)
}

func newServer(app string, validator *socketValidator, token string, logger *log.Logger) *server {
	return &server{app: app, validator: validator, token: token, logger: logger}
}

func (s *server) handle(conn net.Conn) {
	defer conn.Close()

	line, err := readRequestLine(conn)
	if err != nil {
		s.logf("rejected a launch request: %v", err)
		s.respond(conn, launchResponse{Error: err.Error()})
		return
	}
	var req launchRequest
	decoder := json.NewDecoder(bytes.NewReader(line))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&req); err != nil {
		s.logf("rejected a malformed launch request: %v", err)
		s.respond(conn, launchResponse{Error: "the launch request is not valid JSON: " + err.Error()})
		return
	}
	// Never log the request's token, and never let a mismatch reveal how much
	// of it matched.
	if subtle.ConstantTimeCompare([]byte(req.Token), []byte(s.token)) != 1 {
		s.logf("rejected a launch request with an invalid session token")
		s.respond(conn, launchResponse{Error: "invalid session token"})
		return
	}

	opts, err := parseSttArgv(req.Argv)
	if err != nil {
		s.logf("rejected a launch request: %v", err)
		s.respond(conn, launchResponse{Error: err.Error()})
		return
	}
	socketPath, err := s.validator.validate(opts.socket)
	if err != nil {
		s.logf("rejected a launch request: %v", err)
		s.respond(conn, launchResponse{Error: err.Error()})
		return
	}

	argv := opts.openArgv(s.app, socketPath)
	tail, err := s.launch(context.Background(), argv)
	if err != nil {
		reason := "could not run " + openBinary + ": " + err.Error()
		if tail != "" {
			reason += ": " + tail
		}
		s.logf("launching Picrophone.app for %s failed: %s", socketPath, truncate(reason))
		s.respond(conn, launchResponse{Error: reason})
		return
	}
	s.logf("launched Picrophone.app for %s", socketPath)
	s.respond(conn, launchResponse{OK: true})
}

func (s *server) launch(ctx context.Context, argv []string) (string, error) {
	if s.runOpen != nil {
		return s.runOpen(ctx, argv)
	}
	return runOpen(ctx, argv)
}

func (s *server) respond(conn net.Conn, body launchResponse) {
	body.Error = truncate(body.Error)
	if err := conn.SetWriteDeadline(time.Now().Add(responseWriteTimeout)); err != nil {
		s.logf("error setting a write deadline: %v", err)
		return
	}
	if err := json.NewEncoder(conn).Encode(body); err != nil {
		s.logf("error writing the response: %v", err)
	}
}

func (s *server) logf(format string, args ...any) {
	if s.logger != nil {
		s.logger.Printf(format, args...)
	}
}

// readRequestLine reads one newline-terminated request, bounded by
// maxRequestBytes, and nothing after it.
func readRequestLine(conn net.Conn) ([]byte, error) {
	if err := conn.SetReadDeadline(time.Now().Add(requestReadTimeout)); err != nil {
		return nil, fmt.Errorf("setting a read deadline: %w", err)
	}
	reader := bufio.NewReaderSize(io.LimitReader(conn, maxRequestBytes+1), maxRequestBytes+1)
	line, err := reader.ReadBytes('\n')
	if len(line) > maxRequestBytes {
		return nil, fmt.Errorf("the launch request is larger than %d bytes", maxRequestBytes)
	}
	if err != nil {
		if errors.Is(err, io.EOF) {
			return nil, errors.New("the launch request is not newline-terminated")
		}
		return nil, fmt.Errorf("reading the launch request: %w", err)
	}
	return line, nil
}

// runOpen runs the fixed open(1) with an argv this helper built, and returns
// a bounded tail of its stderr, where Launch Services states its reason.
func runOpen(ctx context.Context, argv []string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, openTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, openBinary, argv...)
	stderr := &boundedBuffer{limit: stderrTailLimit}
	cmd.Stderr = stderr
	err := cmd.Run()
	return stderr.excerpt(), err
}

type boundedBuffer struct {
	kept    []byte
	dropped bool
	limit   int
}

func (b *boundedBuffer) Write(p []byte) (int, error) {
	b.kept = append(b.kept, p...)
	if over := len(b.kept) - b.limit; over > 0 {
		b.kept = b.kept[over:]
		b.dropped = true
	}
	return len(p), nil
}

func (b *boundedBuffer) excerpt() string {
	flat := strings.Join(strings.Fields(string(b.kept)), " ")
	if flat == "" {
		return ""
	}
	if len(flat) > maxReasonLen {
		flat = flat[len(flat)-maxReasonLen:]
	}
	if b.dropped {
		return "…" + flat
	}
	return flat
}

func truncate(s string) string {
	if len(s) <= maxReasonLen {
		return s
	}
	return s[:maxReasonLen] + "…"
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
