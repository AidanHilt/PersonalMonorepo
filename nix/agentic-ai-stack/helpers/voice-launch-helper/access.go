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
	chmodBinary = "/bin/chmod"
	lsBinary    = "/bin/ls"

	maxReasonLen = 200
)

var sttSocketNamePattern = regexp.MustCompile(`^stt-[0-9]{1,20}-[0-9]{1,20}\.sock$`)

var runCommand = func(binary string, argv []string) (string, error) {
	var out bytes.Buffer
	cmd := exec.Command(binary, argv...)
	cmd.Stdout = &out
	cmd.Stderr = &out
	err := cmd.Run()
	return out.String(), err
}

type ipcAccessRule struct {
	path       string
	account    string
	permission string
}

func (r ipcAccessRule) entry() string {
	return "user:" + r.account + " allow " + r.permission
}

func (r ipcAccessRule) chmodArgv() []string {
	return []string{"+a", r.entry(), r.path}
}

func ipcAccessRules(dir, sock, account string) []ipcAccessRule {
	return []ipcAccessRule{
		{path: dir, account: account, permission: "search"},
		{path: sock, account: account, permission: "write"},
	}
}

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
