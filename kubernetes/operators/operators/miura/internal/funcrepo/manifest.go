// Package funcrepo holds the pure, client-free layout logic behind the
// FunctionRepository reconciler: parsing repository documents, scanning the
// listing bundle into function directories, cascading defaults, validating
// the resolved layout, and generating the managed Function objects — see
// docs/funcrepo.md (authoritative spec). The controller
// (internal/controller/funcrepo_controller.go) drives it; correctness lives
// here, so there are no Kubernetes API clients of any kind in this package
// and no import of internal/controller (the controller imports this
// package, so the import direction is one-way by design).
//
// Everything exported is table-testable pure data shaping: given the bundle
// a listing Job recorded and the funcrepo's spec, Resolve produces either
// the complete set of generated Functions (to be applied by the caller) or
// the complete, sorted list of problems in the layout — validate-then-apply
// semantics, docs/funcrepo.md's "Sync mechanics" step 3.
package funcrepo

import (
	"fmt"
	"sort"
	"strings"

	miurav1alpha1 "miura/api/v1alpha1"
	"sigs.k8s.io/yaml"
)

// The label scheme every generated Function carries. They are what backs
// the controller's sweep List selector and its child watch (an owner
// reference cannot back either) — the same label-sweep, no-finalizer
// contract as every other miura-owned child. The constants live here rather
// than in the controller package so the pure package can stamp the labels
// without an import cycle; the controller references these, and does not
// declare its own. (The listing Job's bundle ConfigMap carries them too.)
const (
	// LabelManaged marks every object miura generated.
	LabelManaged = "miura.io/managed"
	// LabelManagedValue is LabelManaged's only value.
	LabelManagedValue = "true"
	// LabelFuncrepo names the FunctionRepository that generated the
	// Function.
	LabelFuncrepo = "miura.io/funcrepo"
	// LabelFuncrepoNamespace names the namespace of the FunctionRepository
	// that generated the Function. A generated Function always lives in
	// the same namespace, so this is redundant information — but it makes
	// the sweep's selector and the child watch's map function self-contained,
	// and it is the documented pair (docs/funcrepo.md, "Sync mechanics").
	LabelFuncrepoNamespace = "miura.io/funcrepo-namespace"
)

// The file names that make up a repository layout.
const (
	// ManifestFileName is the per-function manifest file name.
	ManifestFileName = "miura.yaml"
	// DefaultsFileName is the cascade defaults file name.
	DefaultsFileName = "miura-defaults.yaml"
)

// NameTemplateKey is the placeholder a defaults-file hostname carries, and
// that a manifest hostname may carry too, expanded per generated function:
// "{name}.legacy.apps.example.com".
const NameTemplateKey = "{name}"

// BundleEntry is one repository file the listing Job collected: its path
// relative to the repository root, and its raw content. The bundle is a
// flat list of these, not a path-keyed map, because Kubernetes ConfigMap
// data keys forbid the "/" a repository path almost always contains; the
// ConfigMap's single "bundle" data value carries the whole list as one
// YAML document.
type BundleEntry struct {
	// Path is the file's repository-root-relative path, e.g.
	// "services/hello/miura.yaml".
	Path string `json:"path"`
	// Content is the file's raw content.
	Content string `json:"content"`
}

// FileKind distinguishes a manifest from a defaults file at parse time, so
// ParseLayoutFile can enforce the field-ownership table's per-file rules
// (a `name` field is manifest-only).
type FileKind int

const (
	// KindManifest is a miura.yaml document.
	KindManifest FileKind = iota
	// KindDefaults is a miura-defaults.yaml document.
	KindDefaults
)

// Manifest is the parsed shape of a miura.yaml or miura-defaults.yaml
// document: a miura.yaml is `Function.spec`-shaped (the build/runtime/
// triggers sections, per the field-ownership table) plus one extra key,
// `name`. There is no apiVersion/kind wrapper — repository files are data,
// not kubectl-applyable objects.
//
// The struct deliberately has no `source` and no `paused` field: those are
// forbidden in repository files (docs/funcrepo.md, "Field ownership"), so
// ParseLayoutFile's strict decode captures them in a wrapper around this
// struct — reporting them as ownership errors by name — rather than
// silently accepting them here.
type Manifest struct {
	// Name overrides the effective generated name (else the directory's
	// basename). Manifest files only.
	Name string `json:"name,omitempty"`

	// Build carries the per-function build knobs (mainPackage, env,
	// baseImage). build.registry/imageRepository/pushSecretRef remain on
	// the struct so their presence can be reported as an ownership error;
	// they are never cascaded or generated.
	Build miurav1alpha1.BuildSpec `json:"build,omitempty"`
	// Runtime carries the running-function settings.
	Runtime miurav1alpha1.RuntimeSpec `json:"runtime,omitempty"`
	// Triggers carries how traffic reaches the function.
	Triggers miurav1alpha1.TriggersSpec `json:"triggers,omitempty"`
}

// IsLayoutFile reports whether name (a file base name) is one of the two
// layout file names the scanner cares about. Every other file in the
// repository is invisible to the scan.
func IsLayoutFile(name string) bool {
	return name == ManifestFileName || name == DefaultsFileName
}

// ParseLayoutFile parses one repository file (its repository-root-relative
// path for diagnostics) into a Manifest. It returns all problems found in
// this one file — parse errors and field-ownership violations together —
// as a sorted, distinct list, because validation is atomic: every problem
// ends up in the Synced=False/Invalid message at once.
//
// Strictness is the point: sigs.k8s.io/yaml round-trips through JSON, so
// UnmarshalStrict rejects unknown fields exactly the way the Function CRD
// rejects unknown spec fields — a typo like `minsale` must fail this sync
// loudly rather than be silently dropped.
func ParseLayoutFile(kind FileKind, path, content string) (Manifest, []string) {
	var problems []string
	addf := func(format string, args ...interface{}) {
		problems = append(problems, path+": "+fmt.Sprintf(format, args...))
	}

	// The strict decode's target is Manifest plus the two fields a
	// repository file may never set. Manifest itself excludes them (see
	// its doc comment: they are not its fields), so they are captured
	// here — embedded Manifest is flattened, its keys stay top-level —
	// which is what lets their presence be reported as a named
	// ownership error rather than as a generic unknown-field error. This
	// ONE pass is the unknown-key authority: UnmarshalStrict's
	// DisallowUnknownFields rejects everything Manifest and this
	// wrapper do not declare, so a typo like `minsale` still fails.
	document := struct {
		Manifest
		// Source is captured only to detect and reject it: which
		// repository and which ref are funcrepo-level properties, never
		// per-function ones.
		Source miurav1alpha1.SourceSpec `json:"source,omitempty"`
		// Paused is likewise captured only to be rejected: a whole-repo
		// pause via spec.paused is the granularity (docs/funcrepo.md,
		// "Paused"). Any appearance — a `paused: false` too — is the
		// author reaching for the wrong layer.
		Paused *bool `json:"paused,omitempty"`
	}{}
	if err := yaml.UnmarshalStrict([]byte(content), &document); err != nil {
		addf("%v", err)
		sort.Strings(problems)
		return document.Manifest, problems
	}
	manifest := document.Manifest

	if document.Source != (miurav1alpha1.SourceSpec{}) {
		addf("field %q is forbidden in a repository file (the FunctionRepository CR owns it)", "source")
	}
	if document.Paused != nil {
		addf("field %q is forbidden in a repository file (pause the whole FunctionRepository instead)", "paused")
	}
	if manifest.Build.Registry != "" {
		addf("field %q is forbidden in a repository file (the FunctionRepository CR owns it)", "build.registry")
	}
	if manifest.Build.ImageRepository != "" {
		addf("field %q is forbidden in a repository file (the FunctionRepository CR owns it)", "build.imageRepository")
	}
	if manifest.Build.PushSecretRef != nil {
		addf("field %q is forbidden in a repository file (the FunctionRepository CR owns it)", "build.pushSecretRef")
	}
	if kind == KindDefaults && manifest.Name != "" {
		addf("field %q is forbidden in a %s (only a %s may name a function)", "name", DefaultsFileName, ManifestFileName)
	}

	sort.Strings(problems)
	return manifest, problems
}

// ParseBundle parses the listing Job's single bundle value (data.bundle of
// the ConfigMap named after the Job) into its repository files. It returns
// a sorted, distilled problem list for the Invalid condition when the
// document is not parseable.
//
// A path that is not repository-root-relative (absolute, or containing a
// ".." segment after cleaning) is a record-side/malformed-bundle problem,
// not a user-layout problem — but it is still a failure, loudly reported,
// because a bundle that lies about its paths would otherwise generate
// Functions sourcing directories that do not exist.
func ParseBundle(bundle string) (entries []BundleEntry, problems []string) {
	entries = []BundleEntry{}
	addf := func(format string, args ...interface{}) {
		problems = append(problems, fmt.Sprintf("listing bundle: "+format, args...))
	}
	if strings.TrimSpace(bundle) == "" {
		// Not an error: an empty layout is valid (the apply degenerates
		// into a pure sweep).
		return entries, nil
	}
	if err := yaml.UnmarshalStrict([]byte(bundle), &entries); err != nil {
		addf("%v", err)
		sort.Strings(problems)
		return nil, problems
	}
	seen := map[string]bool{}
	for _, entry := range entries {
		if seen[entry.Path] {
			addf("duplicate entry for path %q", entry.Path)
		}
		seen[entry.Path] = true
		if problem := repoPathProblem(entry.Path); problem != "" {
			addf("entry path %q: %s", entry.Path, problem)
		}
	}
	sort.Strings(problems)
	return entries, problems
}
