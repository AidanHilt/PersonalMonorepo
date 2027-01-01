package main

import (
	"bytes"
	"fmt"
	"os/exec"
	"strings"
)

const (
	chmodBinary = "/bin/chmod"
	lsBinary    = "/bin/ls"
)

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
