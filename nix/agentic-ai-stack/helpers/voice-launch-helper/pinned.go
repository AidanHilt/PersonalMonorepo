package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

const (
	openBinary = "/usr/bin/open"

	appBundleName = "Picrophone.app"

	ttsBinaryName = "picrophone"
)

var storeRootPrefix = "/nix/store"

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
