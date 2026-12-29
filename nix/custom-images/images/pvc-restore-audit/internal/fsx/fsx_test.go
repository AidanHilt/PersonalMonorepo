package fsx_test

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/fsx"
)

func TestWriteFileAtomicReplacesContent(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "state.json")

	if err := fsx.WriteFileAtomic(path, []byte("one"), 0o640); err != nil {
		t.Fatalf("write: %v", err)
	}
	if err := fsx.WriteFileAtomic(path, []byte("two"), 0o640); err != nil {
		t.Fatalf("rewrite: %v", err)
	}
	body, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	if string(body) != "two" {
		t.Fatalf("content %q; want two", body)
	}
	if _, err := os.Stat(path + fsx.TempSuffix); !os.IsNotExist(err) {
		t.Fatalf("atomic write left its temporary file behind")
	}
}

func TestAppendFileCreatesAndAppends(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "records.log")

	if err := fsx.AppendFile(path, []byte("a\n"), 0o640); err != nil {
		t.Fatalf("append: %v", err)
	}
	if err := fsx.AppendFile(path, []byte("b\n"), 0o640); err != nil {
		t.Fatalf("append: %v", err)
	}
	body, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	if string(body) != "a\nb\n" {
		t.Fatalf("content %q; want a\\nb\\n", body)
	}
}

func TestTruncateDropsTail(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "records.log")
	if err := os.WriteFile(path, []byte("keep-drop"), 0o600); err != nil {
		t.Fatalf("seed: %v", err)
	}
	if err := fsx.Truncate(path, 4); err != nil {
		t.Fatalf("truncate: %v", err)
	}
	body, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	if string(body) != "keep" {
		t.Fatalf("content %q; want keep", body)
	}
}

func TestMkdirAllIsIdempotent(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "a", "b")
	if err := fsx.MkdirAll(target); err != nil {
		t.Fatalf("mkdir: %v", err)
	}
	if err := fsx.MkdirAll(target); err != nil {
		t.Fatalf("mkdir again: %v", err)
	}
}

func TestRemoveToleratesMissingFile(t *testing.T) {
	dir := t.TempDir()
	if err := fsx.Remove(filepath.Join(dir, "never-existed")); err != nil {
		t.Fatalf("remove missing: %v", err)
	}
}

func TestExistsAndDigest(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "x")
	if ok, err := fsx.Exists(path); err != nil || ok {
		t.Fatalf("Exists(missing) = %v, %v", ok, err)
	}
	if err := os.WriteFile(path, []byte("x"), 0o600); err != nil {
		t.Fatalf("seed: %v", err)
	}
	if ok, err := fsx.Exists(path); err != nil || !ok {
		t.Fatalf("Exists(present) = %v, %v", ok, err)
	}
	if got := fsx.Digest([]byte("")); got != "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" {
		t.Fatalf("digest of the empty string is %q", got)
	}
}

func TestListDirMissingIsEmpty(t *testing.T) {
	entries, err := fsx.ListDir(filepath.Join(t.TempDir(), "absent"))
	if err != nil {
		t.Fatalf("ListDir: %v", err)
	}
	if len(entries) != 0 {
		t.Fatalf("ListDir returned %d entries", len(entries))
	}
}
