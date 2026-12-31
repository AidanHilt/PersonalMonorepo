// Command voice-launch-helper is the host-side launcher for picrophone's
// macOS voice app. It runs as the invoking host user, outside the nono
// sandbox, on a per-session Unix socket in an owner-only directory that
// exactly one other account (the sandboxed `pi`) reaches through two ACL
// entries. It authenticates each request with one per-session bearer token and
// serves two of them: a picrophone stt launch, run through /usr/bin/open on the
// pinned pi-extra-extensions Picrophone.app bundle, and a bounded tts playback,
// run through the picrophone CLI in that same bundle with the text on its stdin
// and a validated voice and speaking rate, the rate translated from the one
// factor a request names into the units the engine behind it takes.
// It never runs a shell and never takes an executable, an app path, an argument
// or an input file from a request.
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
	"math"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"os/user"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf8"
)

const (
	// openBinary is the only executable this helper ever runs. macOS's own
	// Launch Services front end, never taken from a request.
	openBinary = "/usr/bin/open"

	// appBundleName is the bundle the pinned pi-extra-extensions output
	// carries; --app names it inside storeRootPrefix.
	appBundleName = "Picrophone.app"

	// ttsBinaryName is the picrophone CLI that ships in the same directory as
	// the app bundle. --app's own directory is where it is looked up, so a
	// request never names an executable.
	ttsBinaryName = "picrophone"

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

	// maxRequestBytes bounds the whole request line. A stt launch keeps the
	// tighter maxSttRequestBytes below; the headroom exists only for spoken
	// text, which is bounded separately by maxTTSBytes.
	maxRequestBytes    = maxTTSBytes + 4096
	maxSttRequestBytes = 4096
	maxArgvArgs        = 16
	maxReasonLen       = 200

	// maxTTSBytes bounds the spoken text one request may carry. It travels on
	// the request line and on the child's stdin, never in argv.
	maxTTSBytes = 32 * 1024

	requestReadTimeout   = 5 * time.Second
	responseWriteTimeout = 5 * time.Second
	openTimeout          = 20 * time.Second
	stderrTailLimit      = 2048

	// ttsPlaybackMin/Max bound one playback. The allowance scales with the
	// text (ttsPlaybackPerByte) so a long readout is not cut off, and the
	// ceiling keeps a wedged synth from holding the session's helper forever.
	ttsPlaybackMin     = 40 * time.Second
	ttsPlaybackPerByte = 250 * time.Millisecond
	ttsPlaybackMax     = 3 * time.Minute

	// ttsStopGrace is how long a cancelled playback gets between the group
	// SIGTERM and the group SIGKILL.
	ttsStopGrace = 2 * time.Second

	// ttsRateMin/ttsRateMax bound the rate a request may name, as a multiple of
	// the engine's own default speaking rate (1.0). A request never carries a
	// backend's own units: nativeRate translates this one factor below. The
	// stack's own default factor lives with the extension, not here.
	ttsRateMin = 0.5
	ttsRateMax = 2.0

	// avDefaultRate is AVSpeechUtterance's default speaking rate. The av engine's
	// --rate is an absolute rate on that scale, which macOS clamps to 0..1.
	avDefaultRate = 0.5

	// sayDefaultWPM is `say`'s default speaking rate, in whole words per minute.
	// The say engine's --rate takes that same integer scale.
	sayDefaultWPM = 175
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

// ttsVoicePattern is an AVSpeech voice identifier or a Qwen3 speaker id. It is
// bounded and character-restricted so nothing but a voice name can travel in
// the one argument a request influences.
var ttsVoicePattern = regexp.MustCompile(`^[A-Za-z0-9 ._:-]{1,64}$`)

// launchRequest is the one JSON object a client may send. Exactly one of Argv
// (a stt launch) and TTS (a playback) is set.
type launchRequest struct {
	Token string      `json:"token"`
	Argv  []string    `json:"argv,omitempty"`
	TTS   *ttsRequest `json:"tts,omitempty"`
}

// ttsRequest is one bounded playback request. The text is spoken; it never
// reaches this helper's argv, its environment, a file or a log. Rate is a
// multiple of the engine's own default speaking rate, and a pointer so an
// absent rate stays distinguishable from 0 and absent from the argv the helper
// builds.
type ttsRequest struct {
	Text   string   `json:"text"`
	Engine string   `json:"engine,omitempty"`
	Voice  string   `json:"voice,omitempty"`
	Rate   *float64 `json:"rate,omitempty"`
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

// ttsOptions is the validated subset of picrophone's `tts` command line.
type ttsOptions struct {
	text   string
	engine string
	voice  string
	// rate is the request's multiple of the engine's own default speaking rate,
	// or 0 when the request named none, which leaves that default in place.
	rate float64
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

// validateTTSBinary resolves the picrophone CLI that ships beside the pinned
// app and refuses anything the sandboxed account could have written: it has to
// be the named binary, inside storeRoot, symlink-free, executable, and not
// group- or other-writable.
func validateTTSBinary(path, storeRoot string) (string, error) {
	if path == "" {
		return "", errors.New("the picrophone tts binary was not named")
	}
	if strings.ContainsRune(path, 0) {
		return "", errors.New("the picrophone tts binary carries a NUL byte")
	}
	if !filepath.IsAbs(path) {
		return "", fmt.Errorf("the picrophone tts binary %q is not an absolute path", path)
	}
	if path != filepath.Clean(path) {
		return "", fmt.Errorf("the picrophone tts binary %q is not a clean path", path)
	}
	if filepath.Base(path) != ttsBinaryName {
		return "", fmt.Errorf("the picrophone tts binary %q does not name %s", path, ttsBinaryName)
	}
	realStore, err := filepath.EvalSymlinks(storeRoot)
	if err != nil {
		return "", fmt.Errorf("resolving %s: %w", storeRoot, err)
	}
	real, err := filepath.EvalSymlinks(path)
	if err != nil {
		return "", fmt.Errorf("the picrophone tts binary %q does not resolve: %w", path, err)
	}
	if !strings.HasPrefix(real, realStore+string(filepath.Separator)) {
		return "", fmt.Errorf("the picrophone tts binary %q resolves to %q, which is outside %s", path, real, realStore)
	}
	fi, err := os.Lstat(real)
	if err != nil {
		return "", fmt.Errorf("statting %q: %w", real, err)
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		return "", fmt.Errorf("the picrophone tts binary %q is a symlink", path)
	}
	if !fi.Mode().IsRegular() {
		return "", fmt.Errorf("the picrophone tts binary %q is not a regular file", path)
	}
	perm := fi.Mode().Perm()
	if perm&0o022 != 0 {
		return "", fmt.Errorf("the picrophone tts binary %q is writable by group or other (mode %#o)", path, perm)
	}
	if perm&0o111 == 0 {
		return "", fmt.Errorf("the picrophone tts binary %q is not executable (mode %#o)", path, perm)
	}
	return real, nil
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

// argv builds the argv handed to the pinned picrophone binary: the fixed
// `tts` subcommand, then the allow-listed options, with any rate already
// translated into the units the named engine takes. The text is never here --
// it travels on the child's stdin.
func (o ttsOptions) argv() []string {
	argv := []string{"tts"}
	if o.engine != "" {
		argv = append(argv, "--engine", o.engine)
	}
	if o.voice != "" {
		argv = append(argv, "--voice", o.voice)
	}
	if native, ok := nativeRate(o.engine, o.rate); ok {
		argv = append(argv, "--rate", native)
	}
	return argv
}

// nativeRate translates one request's rate factor into the value the named
// engine's own --rate takes, and reports whether that engine takes one at all.
//
// The factor is the only scale a request names, because the engines behind
// picrophone's --rate do not share one: av takes an absolute AVSpeechUtterance
// rate, where the default is 0.5 and macOS clamps to 0..1, and say takes whole
// words per minute, where the default is 175. qwen has no rate control, and an
// unpinned (or auto) engine may resolve to any of them, so neither is handed a
// number in units nothing there defined -- the engine keeps its own default.
func nativeRate(engine string, factor float64) (string, bool) {
	if factor <= 0 {
		return "", false
	}
	switch engine {
	case "av":
		rate := math.Min(factor*avDefaultRate, 1)
		return strconv.FormatFloat(math.Round(rate*1000)/1000, 'f', -1, 64), true
	case "say":
		return strconv.Itoa(int(math.Round(factor * sayDefaultWPM))), true
	default:
		return "", false
	}
}

// engineName is the engine as a message names it: picrophone's own `auto` when
// the request pinned none.
func engineName(engine string) string {
	if engine == "" {
		return "auto"
	}
	return engine
}

// parseTTSRequest accepts one bounded playback request and refuses everything
// it does not name: no engine outside the fixed list, no voice that is not a
// voice name, no text past the bound.
func parseTTSRequest(req *ttsRequest) (ttsOptions, error) {
	var opts ttsOptions
	if req == nil {
		return opts, errors.New("the request carries no tts playback")
	}
	if strings.ContainsRune(req.Text, 0) {
		return opts, errors.New("the tts request carries a NUL byte")
	}
	if !utf8.ValidString(req.Text) {
		return opts, errors.New("the tts text is not valid UTF-8")
	}
	if strings.TrimSpace(req.Text) == "" {
		return opts, errors.New("the tts request carries no text")
	}
	if len(req.Text) > maxTTSBytes {
		return opts, fmt.Errorf("the tts text is %d bytes, at most %d are allowed", len(req.Text), maxTTSBytes)
	}
	switch req.Engine {
	case "", "auto", "av", "say", "qwen":
		opts.engine = req.Engine
	default:
		return opts, fmt.Errorf("tts engine %q is not one of auto, av, say or qwen", truncate(req.Engine))
	}
	if req.Voice != "" {
		if !ttsVoicePattern.MatchString(req.Voice) {
			return opts, fmt.Errorf("tts voice %q is not a voice identifier", truncate(req.Voice))
		}
		opts.voice = req.Voice
	}
	if req.Rate != nil {
		// The factor window is the one the extension normalizes into, whatever
		// engine the request names: the units a backend takes are nativeRate's.
		rate := *req.Rate
		if math.IsNaN(rate) || math.IsInf(rate, 0) || rate < ttsRateMin || rate > ttsRateMax {
			return opts, fmt.Errorf("tts rate %g is not between %g and %g", rate, ttsRateMin, ttsRateMax)
		}
		opts.rate = rate
	}
	opts.text = req.Text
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

// ttsInvocation is everything one playback runs: the pinned binary, the argv
// this helper built and the text to speak. It is a value so a test can observe
// the exact invocation without starting a process.
type ttsInvocation struct {
	binary string
	argv   []string
	text   string
}

// The causes that can end one playback. context.Cause reports whichever one
// cancelled the playback's context first.
var (
	errPlaybackSettled = errors.New("the playback already finished")
	errClientGone      = errors.New("the client closed the connection")
	errPlaybackTimeout = errors.New("the playback ran out of time")
)

type server struct {
	// ctx is the helper's own lifetime: a shutdown cancels every playback.
	ctx       context.Context
	app       string
	ttsBin    string
	validator *socketValidator
	token     string
	logger    *log.Logger
	// runOpen is the test seam for launching the app.
	runOpen func(ctx context.Context, argv []string) (string, error)
	// play is the test seam for a playback.
	play func(ctx context.Context, inv ttsInvocation) error
	// ttsTimeout is the test seam for a playback's bound.
	ttsTimeout func(textBytes int) time.Duration
	// wg tracks the requests in flight, so a shutdown can wait for them.
	wg sync.WaitGroup
}

func newServer(ctx context.Context, app, ttsBin string, validator *socketValidator, token string, logger *log.Logger) *server {
	if ctx == nil {
		ctx = context.Background()
	}
	return &server{ctx: ctx, app: app, ttsBin: ttsBin, validator: validator, token: token, logger: logger}
}

func (s *server) handle(conn net.Conn) {
	defer conn.Close()

	line, err := readRequestLine(conn, maxRequestBytes)
	if err != nil {
		s.logf("rejected a request: %v", err)
		s.respond(conn, launchResponse{Error: err.Error()})
		return
	}
	var req launchRequest
	decoder := json.NewDecoder(bytes.NewReader(line))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&req); err != nil {
		s.logf("rejected a malformed request: %v", err)
		s.respond(conn, launchResponse{Error: "the request is not valid JSON: " + err.Error()})
		return
	}
	// Never log the request's token, and never let a mismatch reveal how much
	// of it matched.
	if subtle.ConstantTimeCompare([]byte(req.Token), []byte(s.token)) != 1 {
		s.logf("rejected a request with an invalid session token")
		s.respond(conn, launchResponse{Error: "invalid session token"})
		return
	}

	switch {
	case req.TTS != nil && req.Argv != nil:
		s.logf("rejected a request that asks for both a launch and a playback")
		s.respond(conn, launchResponse{Error: "the request carries both a launch and a tts playback"})
	case req.TTS != nil:
		s.handleTTS(conn, req.TTS)
	case req.Argv != nil:
		s.handleStt(conn, line, req.Argv)
	default:
		s.logf("rejected a request that asks for neither a launch nor a playback")
		s.respond(conn, launchResponse{Error: "the request carries neither a launch nor a tts playback"})
	}
}

// handleStt serves the launch half: one validated Picrophone.app launch, whose
// answer reports whether the app was handed to Launch Services.
func (s *server) handleStt(conn net.Conn, line []byte, args []string) {
	if len(line) > maxSttRequestBytes {
		s.logf("rejected a launch request: larger than %d bytes", maxSttRequestBytes)
		s.respond(conn, launchResponse{Error: fmt.Sprintf("the launch request is larger than %d bytes", maxSttRequestBytes)})
		return
	}
	opts, err := parseSttArgv(args)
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

// handleTTS serves the playback half: one authenticated, bounded request whose
// connection stays open until the audio has played, so its answer carries the
// real outcome. A client that hangs up, the request's own bound and a helper
// shutdown each cancel the playback and the process group behind it.
func (s *server) handleTTS(conn net.Conn, req *ttsRequest) {
	opts, err := parseTTSRequest(req)
	if err != nil {
		s.logf("rejected a tts request: %v", err)
		s.respond(conn, launchResponse{Error: err.Error()})
		return
	}

	ctx, cancel := context.WithCancelCause(s.ctx)
	defer cancel(errPlaybackSettled)
	expire := time.AfterFunc(s.ttsBound(len(opts.text)), func() { cancel(errPlaybackTimeout) })
	defer expire.Stop()

	// The request's own read deadline has to go: a read that expires during the
	// watch below would look like a client hang-up. The watch lasts as long as
	// the audio does.
	if err := conn.SetReadDeadline(time.Time{}); err != nil {
		s.logf("error clearing the read deadline: %v", err)
	}

	// Nothing may follow the request line, so any read result at all is the
	// client's side closing: a barge-in, an explicit stop or a dead client.
	go func() {
		buf := make([]byte, 1)
		for {
			if _, err := conn.Read(buf); err != nil {
				cancel(errClientGone)
				return
			}
		}
	}()

	s.logf("playing %d bytes of speech through the pinned %s binary", len(opts.text), ttsBinaryName)
	if opts.rate > 0 {
		if _, ok := nativeRate(opts.engine, opts.rate); !ok {
			// The rate has nowhere to go, and saying so is what keeps this from
			// reading as a rate the playback actually used.
			s.logf("the %s engine has no speaking rate; leaving it at its own default", engineName(opts.engine))
		}
	}
	if err := s.startPlayback(ctx, opts); err != nil {
		reason := ttsFailureReason(context.Cause(ctx), err)
		s.logf("playback failed: %s", truncate(reason))
		s.respond(conn, launchResponse{Error: reason})
		return
	}
	s.logf("playback finished")
	s.respond(conn, launchResponse{OK: true})
}

// wait blocks until every accepted request has finished, or the bound expires.
func (s *server) wait(bound time.Duration) {
	done := make(chan struct{})
	go func() {
		s.wg.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(bound):
	}
}

// ttsBound is the time one playback of textBytes is allowed.
func (s *server) ttsBound(textBytes int) time.Duration {
	if s.ttsTimeout != nil {
		return s.ttsTimeout(textBytes)
	}
	return ttsPlaybackTimeout(textBytes)
}

// ttsPlaybackTimeout scales an allowance with the text, floored and capped so
// neither a one-word reply nor a wedged synth can hold the helper.
func ttsPlaybackTimeout(textBytes int) time.Duration {
	bound := ttsPlaybackPerByte * time.Duration(textBytes)
	if bound < ttsPlaybackMin {
		bound = ttsPlaybackMin
	}
	if bound > ttsPlaybackMax {
		bound = ttsPlaybackMax
	}
	return bound
}

// startPlayback runs one playback through the pinned binary.
func (s *server) startPlayback(ctx context.Context, opts ttsOptions) error {
	inv := ttsInvocation{binary: s.ttsBin, argv: opts.argv(), text: opts.text}
	if s.play != nil {
		return s.play(ctx, inv)
	}
	return runTTS(ctx, inv)
}

// ttsFailureReason renders why a playback did not finish, from the cause that
// ended it. Nothing here can carry the spoken text: the only inputs are
// sentinels and the child's own exit status.
func ttsFailureReason(cause, err error) string {
	switch {
	case errors.Is(cause, errClientGone):
		return "the tts playback was cancelled: the client closed the connection"
	case errors.Is(cause, errPlaybackTimeout):
		return "the tts playback did not finish within its bound"
	case cause != nil:
		return "the tts playback was cancelled: the voice helper is shutting down"
	case err != nil:
		return "the pinned picrophone tts binary failed: " + truncate(err.Error())
	}
	return "the tts playback failed"
}

// runTTS runs the pinned picrophone binary's tts subcommand with the text on
// stdin, in a process group of its own so a cancelled playback takes any synth
// it forked with it. Both output streams are discarded: an engine may echo the
// text it was given, so nothing it writes reaches a log or a response.
func runTTS(ctx context.Context, inv ttsInvocation) error {
	cmd := exec.Command(inv.binary, inv.argv...)
	cmd.Stdin = strings.NewReader(inv.text)
	cmd.Stdout = io.Discard
	cmd.Stderr = io.Discard
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		return err
	}
	waited := make(chan error, 1)
	go func() { waited <- cmd.Wait() }()

	select {
	case err := <-waited:
		return err
	case <-ctx.Done():
	}
	signalGroup(cmd.Process.Pid, syscall.SIGTERM)
	select {
	case err := <-waited:
		return err
	case <-time.After(ttsStopGrace):
		signalGroup(cmd.Process.Pid, syscall.SIGKILL)
		return <-waited
	}
}

// signalGroup signals the whole process group whose leader is pid, so a synth
// the binary forked cannot outlive its playback.
func signalGroup(pid int, signal syscall.Signal) {
	if pid <= 0 {
		return
	}
	_ = syscall.Kill(-pid, signal)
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

// readRequestLine reads one newline-terminated request, bounded by limit, and
// nothing after it.
func readRequestLine(conn net.Conn, limit int) ([]byte, error) {
	if err := conn.SetReadDeadline(time.Now().Add(requestReadTimeout)); err != nil {
		return nil, fmt.Errorf("setting a read deadline: %w", err)
	}
	reader := bufio.NewReaderSize(io.LimitReader(conn, int64(limit)+1), limit+1)
	line, err := reader.ReadBytes('\n')
	if len(line) > limit {
		return nil, fmt.Errorf("the launch request is larger than %d bytes", limit)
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
