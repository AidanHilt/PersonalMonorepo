package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestValidateAppBundlePinsTheStoreBundle(t *testing.T) {
	store := shortTempDir(t)
	app := filepath.Join(store, "abc-pi-extra-extensions", "node_modules", "picrophone-darwin", "bin", appBundleName)
	if err := os.MkdirAll(app, 0o755); err != nil {
		t.Fatalf("creating the fixture bundle: %v", err)
	}
	if err := os.Chmod(app, 0o555); err != nil {
		t.Fatalf("making the fixture bundle read-only: %v", err)
	}
	realStore, err := filepath.EvalSymlinks(store)
	if err != nil {
		t.Fatalf("resolving the fixture store: %v", err)
	}
	realApp := filepath.Join(realStore, "abc-pi-extra-extensions", "node_modules", "picrophone-darwin", "bin", appBundleName)
	got, err := validateAppBundle(app, store)
	if err != nil {
		t.Fatalf("validateAppBundle(%q): %v", app, err)
	}
	if got != realApp {
		t.Errorf("validateAppBundle = %q, want the resolved %q", got, realApp)
	}

	for _, tc := range []struct {
		name string
		path string
	}{
		{"empty", ""},
		{"relative", appBundleName},
		{"outside the store", "/Applications/" + appBundleName},
		{"wrong bundle name", filepath.Join(filepath.Dir(app), "Other.app")},
		{"unclean", app + "/../" + appBundleName},
		{"missing", filepath.Join(filepath.Dir(app), "Missing.app")},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := validateAppBundle(tc.path, store); err == nil {
				t.Fatalf("validateAppBundle(%q) accepted an unpinned app", tc.path)
			}
		})
	}
}

func TestValidateAppBundleRefusesAGroupWritableBundle(t *testing.T) {
	store := shortTempDir(t)
	app := filepath.Join(store, "bundle", appBundleName)
	if err := os.MkdirAll(app, 0o755); err != nil {
		t.Fatalf("creating the fixture bundle: %v", err)
	}
	if err := os.Chmod(app, 0o777); err != nil {
		t.Fatalf("loosening the fixture bundle: %v", err)
	}
	if _, err := validateAppBundle(app, store); err == nil {
		t.Fatal("validateAppBundle accepted a bundle writable by group or other")
	}
}

func TestValidateTTSBinaryPinsTheStoreBinary(t *testing.T) {
	store := shortTempDir(t)
	binDir := filepath.Join(store, "abc-pi-extra-extensions", "node_modules", "picrophone-darwin", "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatalf("creating the fixture bin directory: %v", err)
	}
	binary := filepath.Join(binDir, ttsBinaryName)
	if err := os.WriteFile(binary, []byte("#!/bin/sh\n"), 0o555); err != nil {
		t.Fatalf("creating the fixture binary: %v", err)
	}
	realStore, err := filepath.EvalSymlinks(store)
	if err != nil {
		t.Fatalf("resolving the fixture store: %v", err)
	}
	realBinary := filepath.Join(realStore, "abc-pi-extra-extensions", "node_modules", "picrophone-darwin", "bin", ttsBinaryName)
	got, err := validateTTSBinary(binary, store)
	if err != nil {
		t.Fatalf("validateTTSBinary(%q): %v", binary, err)
	}
	if got != realBinary {
		t.Errorf("validateTTSBinary = %q, want the resolved %q", got, realBinary)
	}

	// Each refusal names the binary, so each fixture sits in its own directory.
	fixture := func(t *testing.T, dir string, perm os.FileMode) string {
		t.Helper()
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("creating %s: %v", dir, err)
		}
		path := filepath.Join(dir, ttsBinaryName)
		if err := os.WriteFile(path, []byte("#!/bin/sh\n"), perm); err != nil {
			t.Fatalf("creating %s: %v", path, err)
		}
		// Explicit, because the process umask clears write bits on create.
		if err := os.Chmod(path, perm); err != nil {
			t.Fatalf("setting %s's mode: %v", path, err)
		}
		return path
	}

	// A directory where the binary should be is not the binary either.
	directoryCase := filepath.Join(binDir, "directory", ttsBinaryName)
	if err := os.MkdirAll(directoryCase, 0o755); err != nil {
		t.Fatalf("creating the directory fixture: %v", err)
	}
	outside := fixture(t, shortTempDir(t), 0o555)
	notExecutable := fixture(t, filepath.Join(binDir, "not-executable"), 0o644)
	groupWritable := fixture(t, filepath.Join(binDir, "group-writable"), 0o575)

	for _, tc := range []struct {
		name string
		path string
	}{
		{"empty", ""},
		{"relative", ttsBinaryName},
		{"outside the store", outside},
		{"a directory", directoryCase},
		{"absent", filepath.Join(binDir, "absent", ttsBinaryName)},
		{"not executable", notExecutable},
		{"group writable", groupWritable},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := validateTTSBinary(tc.path, store); err == nil {
				t.Fatalf("validateTTSBinary(%q) accepted an unpinned binary", tc.path)
			}
		})
	}
}
