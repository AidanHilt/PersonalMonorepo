package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

const playbackBinary = "/usr/bin/afplay"

var (
	alertSounds = []string{
		"/System/Library/Sounds/Ping.aiff",
		"/System/Library/Sounds/Submarine.aiff",
		"/System/Library/Sounds/Submarine.aiff",
	}

	filesystemRoot = "/"
)

func validatePlayback() (string, []string, error) {
	binary, err := validateAbsoluteFile(playbackBinary, true)
	if err != nil {
		return "", nil, fmt.Errorf("the fixed playback binary: %w", err)
	}
	sounds := make([]string, 0, len(alertSounds))
	for _, sound := range alertSounds {
		real, err := validateAbsoluteFile(sound, false)
		if err != nil {
			return "", nil, fmt.Errorf("the fixed alert sound %q: %w", sound, err)
		}
		sounds = append(sounds, real)
	}
	return binary, sounds, nil
}

func validateAbsoluteFile(path string, executable bool) (string, error) {
	if path == "" {
		return "", errors.New("no path was named")
	}
	if strings.ContainsRune(path, 0) {
		return "", errors.New("the path carries a NUL byte")
	}
	if !filepath.IsAbs(path) {
		return "", fmt.Errorf("%q is not an absolute path", path)
	}
	if path != filepath.Clean(path) {
		return "", fmt.Errorf("%q is not a clean path", path)
	}
	root, err := filepath.EvalSymlinks(filesystemRoot)
	if err != nil {
		return "", fmt.Errorf("resolving %s: %w", filesystemRoot, err)
	}
	real, err := filepath.EvalSymlinks(path)
	if err != nil {
		return "", fmt.Errorf("%q does not resolve: %w", path, err)
	}
	if root != string(filepath.Separator) {
		root += string(filepath.Separator)
	}
	if !strings.HasPrefix(real, root) {
		return "", fmt.Errorf("%q resolves to %q, which is outside %s", path, real, root)
	}
	linkInfo, err := os.Lstat(path)
	if err != nil {
		return "", fmt.Errorf("statting %q: %w", path, err)
	}
	if linkInfo.Mode()&os.ModeSymlink != 0 {
		return "", fmt.Errorf("%q is a symlink", path)
	}
	fi, err := os.Lstat(real)
	if err != nil {
		return "", fmt.Errorf("statting %q: %w", real, err)
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		return "", fmt.Errorf("%q is a symlink", path)
	}
	if !fi.Mode().IsRegular() {
		return "", fmt.Errorf("%q is not a regular file", path)
	}
	perm := fi.Mode().Perm()
	if perm&0o022 != 0 {
		return "", fmt.Errorf("%q is writable by group or other (mode %#o)", path, perm)
	}
	if executable && perm&0o111 == 0 {
		return "", fmt.Errorf("%q is not executable (mode %#o)", path, perm)
	}
	if !executable && perm&0o444 == 0 {
		return "", fmt.Errorf("%q is not readable (mode %#o)", path, perm)
	}
	return real, nil
}
