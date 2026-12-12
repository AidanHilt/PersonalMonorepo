// Package discover walks the project's two releasable-package roots
// looking for directories that meet the corresponding "releasable
// package" standard.
//
// Root 1 — the container images root (default nix/custom-images/images).
// A direct subdirectory containing a values.nix is a package if that
// file has exactly one of two literal-string fields:
//
//   - tag ("self-versioned"): version comes from cocogitto, via
//     conventional-commit-driven semver bumps. This tool syncs these
//     into cog.toml's generated [monorepo.packages.*] section.
//
//   - versionPackage ("package-versioned"): version instead tracks a
//     nixpkgs attribute path (the resolution mechanism for that is
//     implemented elsewhere). These packages are rebuilt whenever
//     changed and are never registered with cocogitto.
//
// A values.nix with neither field is treated as "not a package yet"
// (e.g. still being scaffolded) and silently skipped. A values.nix
// with both fields, or with either field present but not a plain
// string literal, is a hard error — the standard requires both
// fields to be literals so tooling can read and (for tag) rewrite
// them safely.
//
// Root 2 — the Kubernetes operators root (default
// kubernetes/operators/operators). A direct subdirectory containing a
// go.mod is an operator (the same signal the operators flake uses to
// discover them), and every operator is self-versioned: its version
// lives in a committed VERSION file holding a bare semver literal,
// which the per-package cocogitto bump hook rewrites on release. A
// missing or non-semver VERSION file is a hard error — an operator
// without one has no releasable version, and the operators flake reads
// that same file as its chart/app/image version.
//
// The two roots share one namespace: names become cocogitto package
// keys (and therefore `<name>-v<version>` tags), so a name that appears
// in both roots is a hard error rather than a silent collision.
package discover

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

// Category identifies which release model a package follows.
type Category int

const (
	// SelfVersioned packages are versioned by cocogitto via the `tag` field.
	SelfVersioned Category = iota
	// PackageVersioned packages track a nixpkgs attribute via `versionPackage`
	// and are rebuilt whenever their content changes, independent of
	// cocogitto.
	PackageVersioned
)

func (c Category) String() string {
	switch c {
	case SelfVersioned:
		return "selfVersioned"
	case PackageVersioned:
		return "packageVersioned"
	default:
		return "unknown"
	}
}

// Source identifies which discovery root a package came from. It exists
// because the two roots store their version differently (values.nix
// `tag` vs a VERSION file) and CI needs to scope a force-bump to one root
// at a time — a change confined to one flake's scaffolding must never
// bump the other root's packages.
type Source int

const (
	// SourceImages packages live under the container images root.
	SourceImages Source = iota
	// SourceOperators packages live under the operators root.
	SourceOperators
)

func (s Source) String() string {
	switch s {
	case SourceImages:
		return "images"
	case SourceOperators:
		return "operators"
	default:
		return "unknown"
	}
}

// Package represents one discovered releasable package.
type Package struct {
	// Name is the directory basename, used as the cog.toml package key
	// (self-versioned) or matrix identifier (both categories).
	Name string
	// Dir is the path to the package directory, relative to repo root.
	Dir string
	// Source says which discovery root the package came from.
	Source Source
	// ValuesNixPath is the path to values.nix, relative to repo root
	// (container image packages only). This is both the version source
	// and the file the bump hook rewrites.
	ValuesNixPath string
	// VersionFilePath is the path to the package's VERSION file, relative
	// to repo root (operator packages only). Same double duty as
	// ValuesNixPath: version source and bump-hook target.
	VersionFilePath string
	// Category indicates which of Tag / VersionPackage is populated.
	Category Category
	// Tag is the current literal tag/version value (self-versioned only).
	Tag string
	// VersionPackage is the nixpkgs attribute path this package tracks
	// (package-versioned only).
	VersionPackage string
}

// Cocogitto 7 builds a package tag out of exactly three pieces: the package
// name, the monorepo version separator, and the *global* tag_prefix from
// cog.toml. There is no per-package tag_prefix field, so these two constants
// mirror the hand-owned section of cog.toml and must be changed together with
// it (see monorepoVersionSeparator/tagPrefix there):
//
//   - cog.toml leaves monorepo_version_separator unset, so cocogitto's default
//     "-" applies.
//   - cog.toml sets tag_prefix = "v" in its fixed section, which applies to
//     package tags and the monorepo's own tags alike.
const (
	monorepoVersionSeparator = "-"
	globalTagPrefix          = "v"
)

// TagPrefix returns the full cocogitto 7 tag prefix for this package:
// package name + monorepo version separator + global tag_prefix. Appending
// the version literal (values.nix `tag` or VERSION file) yields the real git
// tag, e.g. miura + "-" + "v" + 0.1.0 -> miura-v0.1.0. This is computed, not
// read back from cog.toml, because cog.toml no longer carries a per-package
// tag_prefix — CI consumes it (via -list) to reconstruct the tags cocogitto
// would create.
func (p Package) TagPrefix() string {
	return p.Name + monorepoVersionSeparator + globalTagPrefix
}

// ChangelogPath is where cocogitto writes this package's changelog, as
// recorded in cog.toml's generated section. Both roots keep the changelog
// at the package root.
func (p Package) ChangelogPath() string {
	return filepath.Join(p.Dir, "CHANGELOG.md")
}

// bareStringLiteralRe matches a bare double-quoted string literal with
// no interpolation. Nix string interpolation uses ${...}, which is
// explicitly rejected: both `tag` and `versionPackage` must be plain
// literals so this tool (and cocogitto's bump hooks) can read and
// rewrite them with simple text tools rather than a real Nix evaluator.
var bareStringLiteralRe = regexp.MustCompile(`^"([^"$]*)"$`)

// FieldConflictError is returned when a values.nix sets both `tag`
// and `versionPackage` — a package must be exactly one category.
type FieldConflictError struct {
	ValuesNixPath string
}

func (e *FieldConflictError) Error() string {
	return fmt.Sprintf(
		"%s: has both `tag` and `versionPackage` set — a package must be "+
			"exactly one of self-versioned (tag) or package-versioned (versionPackage), not both",
		e.ValuesNixPath,
	)
}

// NonLiteralFieldError is returned when `tag` or `versionPackage` is
// present but isn't a plain string literal.
type NonLiteralFieldError struct {
	ValuesNixPath string
	Field         string
	RawExpr       string
}

func (e *NonLiteralFieldError) Error() string {
	return fmt.Sprintf(
		"%s: `%s` field is not a plain string literal (found: %s) — "+
			"the project standard requires a literal string so tooling can read and rewrite it safely",
		e.ValuesNixPath, e.Field, e.RawExpr,
	)
}

// fieldAssignRe builds a regex matching a top-level `<field> = <expr>;`
// line for the given field name. Line-based and deliberately simple —
// not a real Nix parser — because the standard requires values.nix to
// be a flat attrset with literal string fields.
func fieldAssignRe(field string) *regexp.Regexp {
	return regexp.MustCompile(`(?m)^\s*` + regexp.QuoteMeta(field) + `\s*=\s*(.+?)\s*;\s*$`)
}

var tagRe = fieldAssignRe("tag")
var versionPackageRe = fieldAssignRe("versionPackage")

// extractLiteralField looks for `<field> = "...";` in content. Returns
// found=false if the field isn't present at all. Returns an error if
// the field is present but its value isn't a bare string literal.
func extractLiteralField(re *regexp.Regexp, fieldName, valuesNixPath, content string) (value string, found bool, err error) {
	m := re.FindStringSubmatch(content)
	if m == nil {
		return "", false, nil
	}
	raw := strings.TrimSpace(m[1])
	lit := bareStringLiteralRe.FindStringSubmatch(raw)
	if lit == nil {
		return "", true, &NonLiteralFieldError{ValuesNixPath: valuesNixPath, Field: fieldName, RawExpr: raw}
	}
	return lit[1], true, nil
}

// Discover walks imagesDir (relative to root) one level deep and
// returns every eligible package (both categories), sorted by name
// for deterministic output. It returns an error (FieldConflictError
// or NonLiteralFieldError) on the first package that violates the
// standard.
func Discover(root, imagesDir string) ([]Package, error) {
	absImagesDir := filepath.Join(root, imagesDir)

	entries, err := os.ReadDir(absImagesDir)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, fmt.Errorf("images directory %s does not exist", absImagesDir)
		}
		return nil, fmt.Errorf("reading images directory %s: %w", absImagesDir, err)
	}

	var pkgs []Package
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		name := entry.Name()
		dirRel := filepath.Join(imagesDir, name)
		valuesRel := filepath.Join(dirRel, "values.nix")
		valuesAbs := filepath.Join(root, valuesRel)

		content, err := os.ReadFile(valuesAbs)
		if err != nil {
			if os.IsNotExist(err) {
				// No values.nix -> not a package under the standard, skip.
				continue
			}
			return nil, fmt.Errorf("reading %s: %w", valuesRel, err)
		}
		contentStr := string(content)

		tagVal, tagFound, err := extractLiteralField(tagRe, "tag", valuesRel, contentStr)
		if err != nil {
			return nil, err
		}
		vpVal, vpFound, err := extractLiteralField(versionPackageRe, "versionPackage", valuesRel, contentStr)
		if err != nil {
			return nil, err
		}

		switch {
		case tagFound && vpFound:
			return nil, &FieldConflictError{ValuesNixPath: valuesRel}
		case !tagFound && !vpFound:
			// Neither field present -> not a package yet, skip.
			continue
		case tagFound:
			pkgs = append(pkgs, Package{
				Name:          name,
				Dir:           dirRel,
				ValuesNixPath: valuesRel,
				Category:      SelfVersioned,
				Tag:           tagVal,
			})
		default: // vpFound
			pkgs = append(pkgs, Package{
				Name:           name,
				Dir:            dirRel,
				ValuesNixPath:  valuesRel,
				Category:       PackageVersioned,
				VersionPackage: vpVal,
			})
		}
	}

	sort.Slice(pkgs, func(i, j int) bool { return pkgs[i].Name < pkgs[j].Name })
	return pkgs, nil
}

// bareVersionRe matches the bare literal semver an operator's VERSION file
// must contain. Deliberately as strict as the values.nix literal rule: the
// operators flake embeds this string verbatim in the chart's
// version/appVersion and in the image tag, and the release workflow derives
// registry tags from it, so a non-semver (or interpolated) value has to fail
// here rather than in a half-published release.
var bareVersionRe = regexp.MustCompile(`^[0-9]+\.[0-9]+\.[0-9]+$`)

// MissingVersionFileError is returned when an operator directory has a
// go.mod (so it IS an operator) but no VERSION file.
type MissingVersionFileError struct {
	Dir string
}

func (e *MissingVersionFileError) Error() string {
	return fmt.Sprintf(
		"%s: operator directory has a go.mod but no VERSION file — every operator is a "+
			"self-versioned release package, so it needs a VERSION file containing a bare "+
			"semver literal (e.g. 0.1.0)",
		e.Dir,
	)
}

// InvalidVersionFileError is returned when an operator's VERSION file does
// not hold a single bare semver literal.
type InvalidVersionFileError struct {
	VersionFilePath string
	Contents        string
}

func (e *InvalidVersionFileError) Error() string {
	return fmt.Sprintf(
		"%s: must contain a bare semver literal on a single line (e.g. 0.1.0), found: %q — "+
			"the operators flake uses this string verbatim as the chart version, the chart "+
			"appVersion and the image tag",
		e.VersionFilePath, e.Contents,
	)
}

// DuplicateNameError is returned when the same package name is discovered
// under more than one root. Names become cocogitto package keys and
// `<name>-v<version>` tags, which live in one global namespace.
type DuplicateNameError struct {
	Name      string
	FirstDir  string
	SecondDir string
}

func (e *DuplicateNameError) Error() string {
	return fmt.Sprintf(
		"package name %q is used by both %s and %s — names must be unique across every "+
			"discovery root, because they become cocogitto package keys and <name>-v<version> tags",
		e.Name, e.FirstDir, e.SecondDir,
	)
}

// DiscoverOperators walks operatorsDir (relative to root) one level deep
// and returns every discovered operator as a self-versioned package. go.mod
// presence is the signal, matching the operators flake's own discovery rule,
// so there is no second marker file that could drift out of sync with
// reality. The version comes from <dir>/VERSION and must be a bare semver
// literal; both a missing file and a malformed one are hard errors.
func DiscoverOperators(root, operatorsDir string) ([]Package, error) {
	absOperatorsDir := filepath.Join(root, operatorsDir)

	entries, err := os.ReadDir(absOperatorsDir)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, fmt.Errorf("operators directory %s does not exist", absOperatorsDir)
		}
		return nil, fmt.Errorf("reading operators directory %s: %w", absOperatorsDir, err)
	}

	var pkgs []Package
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		name := entry.Name()
		dirRel := filepath.Join(operatorsDir, name)

		if _, err := os.Stat(filepath.Join(root, dirRel, "go.mod")); err != nil {
			if os.IsNotExist(err) {
				// No go.mod -> not an operator under the standard, skip.
				continue
			}
			return nil, fmt.Errorf("reading %s: %w", filepath.Join(dirRel, "go.mod"), err)
		}

		versionRel := filepath.Join(dirRel, "VERSION")
		content, err := os.ReadFile(filepath.Join(root, versionRel))
		if err != nil {
			if os.IsNotExist(err) {
				return nil, &MissingVersionFileError{Dir: dirRel}
			}
			return nil, fmt.Errorf("reading %s: %w", versionRel, err)
		}

		version := strings.TrimSpace(string(content))
		if !bareVersionRe.MatchString(version) {
			return nil, &InvalidVersionFileError{VersionFilePath: versionRel, Contents: string(content)}
		}

		pkgs = append(pkgs, Package{
			Name:            name,
			Dir:             dirRel,
			Source:          SourceOperators,
			VersionFilePath: versionRel,
			Category:        SelfVersioned,
			Tag:             version,
		})
	}

	sort.Slice(pkgs, func(i, j int) bool { return pkgs[i].Name < pkgs[j].Name })
	return pkgs, nil
}

// DiscoverAll runs both roots and merges the results into one package list,
// enforcing that no name appears twice across them. The returned slice is
// sorted by name so cog.toml generation is deterministic regardless of which
// root a package came from.
func DiscoverAll(root, imagesDir, operatorsDir string) ([]Package, error) {
	images, err := Discover(root, imagesDir)
	if err != nil {
		return nil, err
	}
	operators, err := DiscoverOperators(root, operatorsDir)
	if err != nil {
		return nil, err
	}

	seen := make(map[string]string, len(images)+len(operators))
	all := make([]Package, 0, len(images)+len(operators))
	for _, p := range append(images, operators...) {
		if firstDir, ok := seen[p.Name]; ok {
			return nil, &DuplicateNameError{Name: p.Name, FirstDir: firstDir, SecondDir: p.Dir}
		}
		seen[p.Name] = p.Dir
		all = append(all, p)
	}

	sort.Slice(all, func(i, j int) bool { return all[i].Name < all[j].Name })
	return all, nil
}

// FilterCategory returns the subset of pkgs matching the given category.
func FilterCategory(pkgs []Package, cat Category) []Package {
	var out []Package
	for _, p := range pkgs {
		if p.Category == cat {
			out = append(out, p)
		}
	}
	return out
}
