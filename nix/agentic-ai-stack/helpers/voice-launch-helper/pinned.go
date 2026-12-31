package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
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
)

// storeRootPrefix constrains --app to the read-only Nix store, so the app can
// never live somewhere the sandboxed `pi` account could rewrite. A variable
// only so a test can point it at a fixture; nothing at run time changes it.
var storeRootPrefix = "/nix/store"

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

// validateTTSBinary resolves the picrophone CLI beside the pinned app and
// refuses anything the sandboxed account could have written.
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
