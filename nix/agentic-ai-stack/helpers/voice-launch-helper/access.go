package main

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
)

const (
	// chmodBinary and lsBinary are the macOS tools that carry and report ACL
	// entries. Both are used by absolute path: a PATH lookup could resolve to
	// a GNU coreutils shim that has no `+a` support.
	chmodBinary = "/bin/chmod"
	lsBinary    = "/bin/ls"

	// maxReasonLen bounds every reason this helper writes into a log line or
	// a response.
	maxReasonLen = 200
)

// sttSocketNamePattern is the filename picrophone's mac.ts binds inside the
// stt directory: stt-<pid>-<timestamp>.sock.
var sttSocketNamePattern = regexp.MustCompile(`^stt-[0-9]{1,20}-[0-9]{1,20}\.sock$`)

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
	path       string
	account    string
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

func truncate(s string) string {
	if len(s) <= maxReasonLen {
		return s
	}
	return s[:maxReasonLen] + "…"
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
