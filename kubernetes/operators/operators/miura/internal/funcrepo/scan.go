package funcrepo

import (
	"fmt"
	"path"
	"sort"
	"strings"
)

// repoPathProblem reports why p is not a clean repository-root-relative
// path ("" when it is): leading slashes, ".." escape segments, and
// non-clean forms ("./x", "a//b") would silently disagree with the
// directory math the scan, the cascade, and spec.source.path generation
// all do, so a bundle carrying one is reported instead of normalized.
func repoPathProblem(p string) string {
	if path.IsAbs(p) {
		return "path is absolute"
	}
	if strings.HasPrefix(p, "../") || p == ".." {
		return "path escapes the repository root"
	}
	if c := path.Clean(p); c != p {
		return fmt.Sprintf("path is not clean (want %q)", c)
	}
	return ""
}

// LayoutFunction is one function directory a scanned, un-parsed bundle
// resolved to: the directory in repository-root-relative form, the raw
// manifest content, and the raw ancestor defaults chain — scan root
// first, function directory last (inclusive), per docs/funcrepo.md's
// "Defaults files".
type LayoutFunction struct {
	// Dir is the repository-root-relative function directory: the value
	// the generated Function's spec.source.path must carry ("." for a
	// manifest at the repository root itself).
	Dir string `json:"dir"`
	// ManifestPath / ManifestContent locate the miura.yaml of the
	// function.
	ManifestPath    string `json:"manifestPath"`
	ManifestContent string `json:"manifestContent"`
	// DefaultsPaths / DefaultsContents are the ancestor
	// miura-defaults.yaml files on the path from the scan root (inclusive)
	// to the function directory (inclusive), in root-to-leaf order — the
	// order Cascade joins them in.
	DefaultsPaths    []string `json:"defaultsPaths,omitempty"`
	DefaultsContents []string `json:"defaultsContents,omitempty"`
}

// Scan derives the repository's function directories from the bundle a
// listing Job recorded. Bundle entries outside the scan root are ignored
// here (the Job's find is rooted at the scan root, but the scan filters
// anything it still emits there — root filtering lives in Go, one
// authority), entries for files other than the two layout file names are
// ignored, and the skipping rules of docs/funcrepo.md ("Function
// directories") are applied:
//
//   - directory names starting with "." or "_" are skipped, with their
//     whole subtrees (fixtures, examples, docs, scratch areas),
//   - descending stops at a matched function directory, so a miura.yaml
//     inside it is that function's own, never a nested function's.
//
// It returns the layout in sorted directory order, so the generated set
// (and the status.functions summary derived from it) is deterministic
// across reconciles.
func Scan(entries []BundleEntry, root string) ([]LayoutFunction, []string) {
	var problems []string
	root = normaliseScanRoot(root)
	if problem := repoPathProblem(root); problem != "" && root != "." {
		// Spec.source.root's CEL rule rejects this before a listing Job
		// ever runs; the check sits here too so Scan alone is trustworthy.
		return nil, []string{fmt.Sprintf("scan root %q: %s", root, problem)}
	}

	manifests := map[string]BundleEntry{} // function directory -> manifest entry
	defaults := map[string]BundleEntry{}  // directory -> defaults entry

	for _, entry := range entries {
		if problem := repoPathProblem(entry.Path); problem != "" {
			problems = append(problems, fmt.Sprintf("bundle entry %q: %s", entry.Path, problem))
			continue
		}
		if !underScanRoot(entry.Path, root) {
			// Emitted outside the scan root: not this funcrepo's concern.
			continue
		}
		if problem := hiddenSegmentProblem(entry.Path, root); problem != "" {
			// A layout file inside a skipped directory. Skipped-by-design,
			// not an error — the entry is dropped silently exactly as the
			// Job's find never having seen it would be.
			continue
		}
		dir := path.Dir(entry.Path)
		switch path.Base(entry.Path) {
		case ManifestFileName:
			// Duplicate miura.yaml for one directory is impossible in a
			// filesystem; only malformed bundles could carry two.
			if previous, ok := manifests[dir]; ok && previous.Path != entry.Path {
				problems = append(problems, fmt.Sprintf("duplicate manifest for directory %q (%q and %q)", dir, previous.Path, entry.Path))
			}
			manifests[dir] = entry
		case DefaultsFileName:
			if previous, ok := defaults[dir]; ok && previous.Path != entry.Path {
				problems = append(problems, fmt.Sprintf("duplicate defaults file for directory %q (%q and %q)", dir, previous.Path, entry.Path))
			}
			defaults[dir] = entry
		}
	}

	// Descending stops at a matched function directory: a manifest whose
	// directory sits strictly below another candidate's is inside that
	// function's module root and is not a function of its own.
	dirs := make([]string, 0, len(manifests))
	for dir := range manifests {
		dirs = append(dirs, dir)
	}
	sort.Strings(dirs) // a parent sorts before its descendants
	functionDirs := make([]string, 0, len(dirs))
	for i, dir := range dirs {
		nested := false
		for _, other := range dirs[:i] {
			if dir != other && dirIsUnder(dir, other) {
				nested = true
				break
			}
		}
		if !nested {
			functionDirs = append(functionDirs, dir)
		}
	}

	layout := make([]LayoutFunction, 0, len(functionDirs))
	for _, dir := range functionDirs {
		lf := LayoutFunction{
			Dir:             dir,
			ManifestPath:    manifests[dir].Path,
			ManifestContent: manifests[dir].Content,
		}
		for _, ancestor := range chainDirs(dir, root) {
			if entry, ok := defaults[ancestor]; ok {
				lf.DefaultsPaths = append(lf.DefaultsPaths, entry.Path)
				lf.DefaultsContents = append(lf.DefaultsContents, entry.Content)
			}
		}
		layout = append(layout, lf)
	}

	problems = distinctSorted(problems)
	return layout, problems
}

// normaliseScanRoot maps the spec's empty-string root (possible through
// the API when the default has not been defaulted onto a read) onto ".".
func normaliseScanRoot(root string) string {
	if root == "" {
		return "."
	}
	return root
}

// underScanRoot reports whether p (repository-root-relative) is at or
// below the scan root.
func underScanRoot(p, root string) bool {
	if root == "." {
		return true
	}
	return p == root || strings.HasPrefix(p, root+"/")
}

// dirIsUnder reports whether dir is other or lies strictly below it.
func dirIsUnder(dir, other string) bool {
	if other == "." {
		return true
	}
	return dir == other || strings.HasPrefix(dir, other+"/")
}

// hiddenSegmentProblem reports the path segment (relative to the scan
// root) whose directory the scan skips, or "" when there is none. The
// scan root itself is exempt: its own name — wherever in the repository it
// sits — is the anchor the user chose, not a skipped subdirectory.
func hiddenSegmentProblem(p, root string) string {
	rel := relativePath(p, root)
	for _, segment := range strings.Split(rel, "/") {
		if segment == "" || segment == "." {
			continue
		}
		if strings.HasPrefix(segment, ".") || strings.HasPrefix(segment, "_") {
			return segment
		}
	}
	return ""
}

// relativePath returns p's path relative to the scan root — the value spec
// fields and hostname derivation operate on. p must already be at or below
// root (the caller ensures it); for the scan root itself, and for a scan
// root of ".", the relative path of p is p unchanged except for a
// repository-root function directory, which reduces to ".".
func relativePath(p, root string) string {
	if root == "." {
		return p
	}
	if p == root {
		return "."
	}
	return strings.TrimPrefix(p, root+"/")
}

// chainDirs returns the directories on the path from the scan root
// (inclusive) to dir (inclusive), root-to-leaf: the directories a
// function's defaults cascade walks.
func chainDirs(dir, root string) []string {
	rel := relativePath(dir, root)
	chain := []string{normaliseScanRoot(root)}
	if rel == "." {
		return chain
	}
	segments := strings.Split(rel, "/")
	for i := range segments {
		chain = append(chain, joinDir(normaliseScanRoot(root), strings.Join(segments[:i+1], "/")))
	}
	return chain
}

// joinDir joins a scan root with a root-relative remainder, collapsing the
// repository root's "." so directories are always canonical
// repository-root-relative paths.
func joinDir(root, rel string) string {
	if root == "." {
		return rel
	}
	return root + "/" + rel
}

// DirBasename returns the final path element of a canonical
// repository-root-relative directory ("hello" for "user/alice/hello"). The
// scan root's own name never appears here in relative terms callers care
// about: DirBasename(".") is "", and a function directory at the scan root
// must carry a manifest `name` (its basename can only be the scan root's
// or the repository-root "." itself).
func DirBasename(dir string) string {
	if dir == "." {
		return ""
	}
	return path.Base(dir)
}

// distinctSorted returns the problems sorted and de-duplicated, so an
// Invalid condition message is stable across reconciles regardless of the
// order the scan met its inputs.
func distinctSorted(problems []string) []string {
	sort.Strings(problems)
	distinct := problems[:0]
	var previous string
	for i, p := range problems {
		if i > 0 && p == previous {
			continue
		}
		previous = p
		distinct = append(distinct, p)
	}
	return distinct
}
