// Package fsx holds the durable-file primitives the audit depends on: an
// atomic replace that survives a crash between write and rename, an ordered
// append with an fsync before it returns, and directory fsyncs so a rename or
// unlink itself is durable.
//
// Every file this program writes goes through here so the fsync ordering is
// reviewable in one place: a record is always durable before the state it
// describes is materialized.
package fsx

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
)

// TempSuffix marks the in-progress file of an atomic replace. A leftover
// *.tmp file is an interrupted write and is never read as state.
const TempSuffix = ".tmp"

// ErrShortWrite reports a write that did not accept every byte.
var ErrShortWrite = errors.New("short write")

// ErrCapacity reports evidence that would cross one of the audit's byte caps.
// The audit reports it instead of deleting evidence to make room.
var ErrCapacity = errors.New("evidence exceeds its byte cap")

// CapacityError is a write a configured cap forbids. It carries the numbers an
// operator needs to decide between raising the cap and archiving evidence by
// hand, which are the only two ways forward.
type CapacityError struct {
	// Dir is the directory whose cap the write would cross.
	Dir string
	// Budget is the cap in bytes.
	Budget int64
	// Used is what the audit already occupies in Dir.
	Used int64
	// Need is what the refused write would add.
	Need int64
	// What names the write.
	What string
}

// Error renders the cap, the footprint and the refused write.
func (e *CapacityError) Error() string {
	return fmt.Sprintf("%s: %d bytes of a %d-byte cap are in use and %s needs %d more",
		e.Dir, e.Used, e.Budget, e.What, e.Need)
}

// Is reports every capacity error as ErrCapacity, so callers can test for the
// class without matching the message.
func (e *CapacityError) Is(target error) bool { return target == ErrCapacity }

// Check reports a capacity error when used+need would exceed budget.
func Check(dir string, budget, used, need int64, what string) error {
	if used+need <= budget {
		return nil
	}
	return &CapacityError{Dir: dir, Budget: budget, Used: used, Need: need, What: what}
}

// Digest is the hex SHA-256 of b.
func Digest(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

// ReadFile reads name, returning os.ErrNotExist wrapped when it is absent so
// callers can distinguish "never written" from "unreadable".
func ReadFile(name string) ([]byte, error) {
	return os.ReadFile(name)
}

// Exists reports whether name exists.
func Exists(name string) (bool, error) {
	_, err := os.Stat(name)
	switch {
	case err == nil:
		return true, nil
	case errors.Is(err, fs.ErrNotExist):
		return false, nil
	default:
		return false, err
	}
}

// WriteFileAtomic replaces name with data and fsyncs both the file and its
// directory before returning, so the new content is what a crash-restarted
// process reads. The temporary file is created in the same directory to keep
// the rename on one filesystem.
func WriteFileAtomic(name string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(name)
	tmp, err := os.OpenFile(name+TempSuffix, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, perm)
	if err != nil {
		return fmt.Errorf("create %s: %w", name+TempSuffix, err)
	}
	if err := writeAll(tmp, data); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write %s: %w", name+TempSuffix, err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("fsync %s: %w", name+TempSuffix, err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close %s: %w", name+TempSuffix, err)
	}
	if err := os.Rename(name+TempSuffix, name); err != nil {
		return fmt.Errorf("rename %s: %w", name, err)
	}
	return SyncDir(dir)
}

// AppendFile appends data to name, creating it if needed, and fsyncs the file
// before returning. The append is a single write of the whole buffer so a
// crash leaves either nothing or a prefix, never interleaved bytes.
func AppendFile(name string, data []byte, perm os.FileMode) error {
	created := false
	if ok, err := Exists(name); err != nil {
		return err
	} else if !ok {
		created = true
	}
	f, err := os.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_APPEND, perm)
	if err != nil {
		return fmt.Errorf("open %s: %w", name, err)
	}
	if err := writeAll(f, data); err != nil {
		_ = f.Close()
		return fmt.Errorf("append %s: %w", name, err)
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return fmt.Errorf("fsync %s: %w", name, err)
	}
	if err := f.Close(); err != nil {
		return fmt.Errorf("close %s: %w", name, err)
	}
	if created {
		return SyncDir(filepath.Dir(name))
	}
	return nil
}

// Truncate cut name down to size and fsyncs it. Used only to drop a torn tail
// record that a crash left behind.
func Truncate(name string, size int64) error {
	f, err := os.OpenFile(name, os.O_WRONLY, 0)
	if err != nil {
		return fmt.Errorf("open %s: %w", name, err)
	}
	if err := f.Truncate(size); err != nil {
		_ = f.Close()
		return fmt.Errorf("truncate %s: %w", name, err)
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return fmt.Errorf("fsync %s: %w", name, err)
	}
	return f.Close()
}

// MkdirAll creates dir and fsyncs its parent so the new entry is durable.
func MkdirAll(dir string) error {
	if err := os.MkdirAll(dir, 0o750); err != nil {
		return fmt.Errorf("mkdir %s: %w", dir, err)
	}
	return SyncDir(filepath.Dir(dir))
}

// SyncDir fsyncs a directory so entries created, renamed or removed in it are
// durable. Some filesystems refuse a directory fsync; that refusal is reported
// rather than ignored because the ordering guarantee depends on it.
func SyncDir(dir string) error {
	f, err := os.Open(dir)
	if err != nil {
		return fmt.Errorf("open dir %s: %w", dir, err)
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return fmt.Errorf("fsync dir %s: %w", dir, err)
	}
	if err := f.Close(); err != nil {
		return fmt.Errorf("close dir %s: %w", dir, err)
	}
	return nil
}

// Remove deletes name and fsyncs its directory. A missing file is not an
// error: removal is only ever used to clear a marker that a crash may already
// have removed.
func Remove(name string) error {
	if err := os.Remove(name); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return fmt.Errorf("remove %s: %w", name, err)
	}
	return SyncDir(filepath.Dir(name))
}

// RemoveAll deletes a stray temporary file if present.
func RemoveAll(name string) error {
	if err := os.RemoveAll(name); err != nil {
		return fmt.Errorf("remove %s: %w", name, err)
	}
	return nil
}

// OwnedBytes totals the bytes the audit occupies in dir: the regular files
// directly inside it whose name satisfies own, plus every regular file inside
// a subdirectory whose name satisfies own. Files that share the mount but
// belong to something else are not counted, so a cap never fires on data the
// audit did not write.
func OwnedBytes(dir string, own func(name string) bool) (int64, error) {
	entries, err := ListDir(dir)
	if err != nil {
		return 0, err
	}
	var total int64
	for _, entry := range entries {
		if !own(entry.Name()) {
			continue
		}
		path := filepath.Join(dir, entry.Name())
		if entry.IsDir() {
			inside, err := treeBytes(path)
			if err != nil {
				return 0, err
			}
			total += inside
			continue
		}
		info, err := entry.Info()
		if err != nil {
			return 0, fmt.Errorf("stat %s: %w", path, err)
		}
		if info.Mode().IsRegular() {
			total += info.Size()
		}
	}
	return total, nil
}

// treeBytes totals every regular file below dir, recursively.
func treeBytes(dir string) (int64, error) {
	var total int64
	err := filepath.WalkDir(dir, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.IsDir() {
			return nil
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		if info.Mode().IsRegular() {
			total += info.Size()
		}
		return nil
	})
	if err != nil {
		return 0, fmt.Errorf("walk %s: %w", dir, err)
	}
	return total, nil
}

// ListDir returns the directory entries of dir, sorted by name by the standard
// library, and an empty slice when dir does not exist.
func ListDir(dir string) ([]os.DirEntry, error) {
	entries, err := os.ReadDir(dir)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("read dir %s: %w", dir, err)
	}
	return entries, nil
}

func writeAll(w io.Writer, b []byte) error {
	n, err := w.Write(b)
	if err != nil {
		return err
	}
	if n != len(b) {
		return ErrShortWrite
	}
	return nil
}
