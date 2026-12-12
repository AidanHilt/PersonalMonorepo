package funcrepo

import (
	"reflect"
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"

	miurav1alpha1 "miura/api/v1alpha1"
)

// The pure-logic package is where a repository layout's correctness lives,
// so the coverage here is deliberately table-heavy: parse, scan, cascade,
// and resolve are pinned as data shaping, in the same builder-level style
// (no fake client, no cluster) the controller package's tests use.

func testInputs(root string) Inputs {
	return Inputs{
		URL:             "https://example.com/team/functions",
		Commit:          "0123456789abcdef0123456789abcdef01234567",
		Root:            root,
		DefaultDomain:   "apps.example.com",
		Namespace:       "team-a",
		Name:            "team-repo",
		Registry:        "ghcr.io/example",
		ImageRepository: "ghcr-overrides/team-repo",
		PushSecretRef:   "push",
	}
}

func entry(path, content string) BundleEntry {
	return BundleEntry{Path: path, Content: content}
}

func mustProblems(t *testing.T, problems []string) []string {
	t.Helper()
	return problems
}

// TestParseLayoutFile pins the document shape and the field-ownership
// table: what parses, and what a repository file may never set.
func TestParseLayoutFile(t *testing.T) {
	tests := []struct {
		name     string
		kind     FileKind
		path     string
		body     string
		want     Manifest
		problems []string
	}{
		{
			name: "manifest parses",
			kind: KindManifest,
			path: "hello/miura.yaml",
			body: `name: hello
build:
  mainPackage: ./cmd/hello
  env:
    CGO_ENABLED: "0"
runtime:
  minScale: 1
triggers:
  http:
    hostname: hello.example.com
`,
			want: Manifest{
				Name: "hello",
				Build: miurav1alpha1.BuildSpec{
					MainPackage: "./cmd/hello",
					Env:         map[string]string{"CGO_ENABLED": "0"},
				},
				Runtime: miurav1alpha1.RuntimeSpec{MinScale: int32PtrFuncrepo(1)},
				Triggers: miurav1alpha1.TriggersSpec{
					HTTP: &miurav1alpha1.HTTPTrigger{Hostname: "hello.example.com"},
				},
			},
		},
		{
			name: "unknown field is a strict-decode error",
			kind: KindManifest,
			path: "hello/miura.yaml",
			body: `name: hello
minsale: 1
`,
			problems: []string{`hello/miura.yaml: error unmarshaling JSON: while decoding JSON: json: unknown field "minsale"`},
		},
		{
			name: "source is forbidden",
			kind: KindManifest,
			path: "hello/miura.yaml",
			body: `name: hello
source:
  url: https://example.com/other
  ref: main
triggers:
  http:
    hostname: hello.example.com
`,
			problems: []string{`hello/miura.yaml: field "source" is forbidden in a repository file (the FunctionRepository CR owns it)`},
		},
		{
			name: "paused presence is forbidden, even false",
			kind: KindManifest,
			path: "hello/miura.yaml",
			body: `name: hello
paused: false
triggers:
  http:
    hostname: hello.example.com
`,
			problems: []string{`hello/miura.yaml: field "paused" is forbidden in a repository file (pause the whole FunctionRepository instead)`},
		},
		{
			name: "build registry is forbidden",
			kind: KindManifest,
			path: "hello/miura.yaml",
			body: `name: hello
build:
  mainPackage: .
  registry: ghcr.io/other
`,
			problems: []string{`hello/miura.yaml: field "build.registry" is forbidden in a repository file (the FunctionRepository CR owns it)`},
		},
		{
			name: "build imageRepository is forbidden",
			kind: KindManifest,
			path: "hello/miura.yaml",
			body: `name: hello
build:
  imageRepository: team/hello
`,
			problems: []string{`hello/miura.yaml: field "build.imageRepository" is forbidden in a repository file (the FunctionRepository CR owns it)`},
		},
		{
			name: "build pushSecretRef is forbidden",
			kind: KindManifest,
			path: "hello/miura.yaml",
			body: `name: hello
build:
  pushSecretRef:
    name: push-other
`,
			problems: []string{`hello/miura.yaml: field "build.pushSecretRef" is forbidden in a repository file (the FunctionRepository CR owns it)`},
		},
		{
			name: "name in a defaults file is forbidden",
			kind: KindDefaults,
			path: "miura-defaults.yaml",
			body: `name: hello
`,
			problems: []string{`miura-defaults.yaml: field "name" is forbidden in a miura-defaults.yaml (only a miura.yaml may name a function)`},
		},
		{
			name: "defaults file parses without name",
			kind: KindDefaults,
			path: "miura-defaults.yaml",
			body: `runtime:
  minScale: 2
triggers:
  http:
    hostname: "{name}.legacy.example.com"
`,
			want: Manifest{
				Runtime:  miurav1alpha1.RuntimeSpec{MinScale: int32PtrFuncrepo(2)},
				Triggers: miurav1alpha1.TriggersSpec{HTTP: &miurav1alpha1.HTTPTrigger{Hostname: "{name}.legacy.example.com"}},
			},
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			manifest, problems := ParseLayoutFile(tt.kind, tt.path, tt.body)
			gotProblems := mustProblems(t, problems)
			if !reflect.DeepEqual(gotProblems, tt.problems) {
				t.Errorf("problems =\n%s\nwant\n%s", strings.Join(gotProblems, "\n"), strings.Join(tt.problems, "\n"))
			}
			if len(tt.problems) == 0 && !reflect.DeepEqual(manifest, tt.want) {
				t.Errorf("manifest =\n%+v\nwant\n%+v", manifest, tt.want)
			}
		})
	}
}

// TestParseLayoutFileLegitimateFields pins the regression where the
// forbidden-field pass decoded the same document strictly against a struct
// holding only source/paused — a strict SUBSET of Manifest's fields — so it
// reported unknown-field errors for triggers/build on every real repository
// file. The one strict decode into Manifest is the unknown-key authority, so
// these documents must parse with no problem at all — unless they carry a
// field the ownership table actually forbids.
func TestParseLayoutFileLegitimateFields(t *testing.T) {
	tests := []struct {
		name     string
		kind     FileKind
		path     string
		body     string
		want     Manifest
		problems []string
	}{
		{
			name: "manifest with http trigger and build env parses",
			kind: KindManifest,
			path: "hello/miura.yaml",
			body: `triggers:
  http:
    auth:
      mode: None
build:
  env:
    CGO_ENABLED: "0"
`,
			want: Manifest{
				Build: miurav1alpha1.BuildSpec{
					Env: map[string]string{"CGO_ENABLED": "0"},
				},
				Triggers: miurav1alpha1.TriggersSpec{
					HTTP: &miurav1alpha1.HTTPTrigger{
						Auth: miurav1alpha1.AuthSpec{Mode: miurav1alpha1.AuthModeNone},
					},
				},
			},
		},
		{
			name: "manifest with jwt auth and mintGroups parses",
			kind: KindManifest,
			path: "hello/miura.yaml",
			body: `triggers:
  http:
    auth:
      mode: Jwt
      jwt:
        audiences:
          - team-api
        requiredGroups:
          - team-readers
        mintGroups:
          - team-builders
`,
			want: Manifest{
				Triggers: miurav1alpha1.TriggersSpec{
					HTTP: &miurav1alpha1.HTTPTrigger{
						Auth: miurav1alpha1.AuthSpec{
							Mode: miurav1alpha1.AuthModeJwt,
							JWT: &miurav1alpha1.JWTAuthSpec{
								Audiences:      []string{"team-api"},
								RequiredGroups: []string{"team-readers"},
								MintGroups:     []string{"team-builders"},
							},
						},
					},
				},
			},
		},
		{
			name: "manifest with events and schedules parses",
			kind: KindManifest,
			path: "events-sink/miura.yaml",
			body: `triggers:
  events:
    - broker: default
      filter:
        type: io.miura.fixture.event
  schedules:
    - cron: "*/15 * * * *"
      data: '{"fixture":"events-sink"}'
`,
			want: Manifest{
				Triggers: miurav1alpha1.TriggersSpec{
					Events: []miurav1alpha1.EventTrigger{
						{
							Broker: "default",
							Filter: map[string]string{"type": "io.miura.fixture.event"},
						},
					},
					Schedules: []miurav1alpha1.ScheduleTrigger{
						{Cron: "*/15 * * * *", Data: `{"fixture":"events-sink"}`},
					},
				},
			},
		},
		{
			name: "defaults file with build env parses",
			kind: KindDefaults,
			path: "miura-defaults.yaml",
			body: `build:
  env:
    CGO_ENABLED: "0"
`,
			want: Manifest{
				Build: miurav1alpha1.BuildSpec{
					Env: map[string]string{"CGO_ENABLED": "0"},
				},
			},
		},
		{
			name: "source is still forbidden next to legitimate fields",
			kind: KindManifest,
			path: "hello/miura.yaml",
			body: `source:
  url: https://example.com/repo.git
triggers:
  http:
    auth:
      mode: None
build:
  env:
    CGO_ENABLED: "0"
`,
			problems: []string{`hello/miura.yaml: field "source" is forbidden in a repository file (the FunctionRepository CR owns it)`},
		},
		{
			name: "paused is still forbidden in a defaults file",
			kind: KindDefaults,
			path: "miura-defaults.yaml",
			body: `paused: true
build:
  env:
    CGO_ENABLED: "0"
`,
			problems: []string{`miura-defaults.yaml: field "paused" is forbidden in a repository file (pause the whole FunctionRepository instead)`},
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			manifest, problems := ParseLayoutFile(tt.kind, tt.path, tt.body)
			if !reflect.DeepEqual(problems, tt.problems) {
				t.Errorf("problems =\n%s\nwant\n%s", strings.Join(problems, "\n"), strings.Join(tt.problems, "\n"))
			}
			if len(tt.problems) == 0 && !reflect.DeepEqual(manifest, tt.want) {
				t.Errorf("manifest =\n%+v\nwant\n%+v", manifest, tt.want)
			}
		})
	}
}

// TestParseBundle pins the bundle document (a flat {path, content} list,
// one ConfigMap data value) and the path hygiene errors a malformed
// recording produces.
func TestParseBundle(t *testing.T) {
	bundle := `- path: miura.yaml
  content: |
    name: root-fn
    triggers:
      http:
        hostname: root.example.com
- path: services/hello/miura.yaml
  content: |
    triggers:
      http: {}
`
	entries, problems := ParseBundle(bundle)
	if len(problems) > 0 {
		t.Fatalf("problems = %v, want none", problems)
	}
	if len(entries) != 2 || entries[0].Path != "miura.yaml" || entries[1].Path != "services/hello/miura.yaml" {
		t.Fatalf("entries = %+v, want the two bundle paths", entries)
	}
	if !strings.Contains(entries[1].Content, "http: {}") {
		t.Errorf("entry content = %q, want the raw manifest body", entries[1].Content)
	}

	if _, problems := ParseBundle("not: a: list: of: entries"); len(problems) == 0 {
		t.Error("ParseBundle accepted a malformed bundle document")
	}

	entries, problems = ParseBundle("")
	if len(problems) != 0 || len(entries) != 0 {
		t.Errorf("empty bundle = (%v, %v), want (empty, no problems)", entries, problems)
	}

	_, problems = ParseBundle("- path: '/absolute'\n  content: x\n- path: ../escape\n  content: x\n- path: a//b\n  content: x\n- path: a\n  content: x\n- path: a\n  content: y\n")
	if len(problems) != 4 {
		t.Errorf("problems = %v, want 4 hygiene problems (absolute, escape, unclean, duplicate)", problems)
	}
}

// TestScan pins the directory rules: the defaults chain, the hidden and
// underscore skips, descending that stops at a matched function directory,
// and filtering to the scan root.
func TestScan(t *testing.T) {
	bundle := []BundleEntry{
		// Two functions under the scan root, one with two ancestors of
		// defaults.
		entry("user/alice/hello/miura.yaml", "name: hello"),
		entry("user/alice/miura-defaults.yaml", "runtime: {}"),
		entry("user/miura-defaults.yaml", "runtime: {}"),
		entry("user/alice/hello/miura-defaults.yaml", "runtime: {}"),
		// A nested miura.yaml inside a matched function directory: not a
		// function of its own.
		entry("user/alice/hello/sub/miura.yaml", "name: nested"),
		// A hidden and an underscore directory, each carrying a layout
		// file: skipped with their subtrees.
		entry(".github/hello/miura.yaml", "name: gh"),
		entry("_examples/hello/miura.yaml", "name: ex"),
		entry("user/.hidden/hello/miura.yaml", "name: hid"),
		// Files outside the scan root: ignored.
		entry("other/hello/miura.yaml", "name: out"),
		entry("miura-defaults.yaml", "ignored: above the scan root"),
		// Unrelated files: invisible to the scan.
		entry("user/alice/hello/main.go", "package main"),
	}

	layout, problems := Scan(bundle, "user")
	if len(problems) > 0 {
		t.Fatalf("problems = %v, want none", problems)
	}
	if len(layout) != 1 {
		t.Fatalf("layout = %+v, want exactly the user/alice/hello function dir", layout)
	}
	lf := layout[0]
	if lf.Dir != "user/alice/hello" || lf.ManifestPath != "user/alice/hello/miura.yaml" {
		t.Errorf("function dir = %+v, want user/alice/hello", lf)
	}
	// The chain is scan-root first: "user", then "user/alice", then the
	// function directory's own defaults.
	wantChain := []string{"user/miura-defaults.yaml", "user/alice/miura-defaults.yaml", "user/alice/hello/miura-defaults.yaml"}
	if !reflect.DeepEqual(lf.DefaultsPaths, wantChain) {
		t.Errorf("defaults chain = %v, want %v", lf.DefaultsPaths, wantChain)
	}

	// The repository root as the scan root: the chain gains the root's own
	// defaults file.
	layout, problems = Scan([]BundleEntry{
		entry("miura-defaults.yaml", "root defaults"),
		entry("hello/miura.yaml", "name: hello"),
	}, ".")
	if len(problems) > 0 {
		t.Fatalf("problems = %v, want none", problems)
	}
	if len(layout) != 1 || layout[0].Dir != "hello" {
		t.Fatalf("layout = %+v, want exactly the root-level hello function dir", layout)
	}
	if want := []string{"miura-defaults.yaml"}; !reflect.DeepEqual(layout[0].DefaultsPaths, want) {
		t.Errorf("defaults chain = %v, want %v", layout[0].DefaultsPaths, want)
	}

	// A function exactly at a non-root scan root: dir is the root itself,
	// spec.source.path is the root, no labels derive.
	layout, problems = Scan([]BundleEntry{
		entry("services/miura.yaml", "name: gateway"),
		entry("services/sub/miura.yaml", "name: sub"),
	}, "services")
	if len(problems) > 0 {
		t.Fatalf("problems = %v, want none", problems)
	}
	if len(layout) != 1 || layout[0].Dir != "services" {
		t.Fatalf("layout = %+v, want only the scan-root function; a nested manifest is not a function", layout)
	}
}

// TestCascade pins the per-field depth rules: scalars override, maps merge
// key-wise, lists are atomic, runtime env replaces, and auth is atomic.
func TestCascade(t *testing.T) {
	rootDefaults := Manifest{
		Build: miurav1alpha1.BuildSpec{
			Env: map[string]string{"A": "root", "ROOT_ONLY": "yes"},
		},
		Runtime: miurav1alpha1.RuntimeSpec{
			Env: []corev1.EnvVar{{Name: "SHARED", Value: "root"}},
		},
		Triggers: miurav1alpha1.TriggersSpec{
			HTTP: &miurav1alpha1.HTTPTrigger{Hostname: "{name}.root.example.com"},
			Events: []miurav1alpha1.EventTrigger{
				{Broker: "default", Filter: map[string]string{"type": "root"}},
			},
		},
	}
	leafDefaults := Manifest{
		Build: miurav1alpha1.BuildSpec{
			Env: map[string]string{"A": "leaf"},
		},
		Runtime: miurav1alpha1.RuntimeSpec{
			Env: []corev1.EnvVar{{Name: "LEAF", Value: "yes"}},
		},
		Triggers: miurav1alpha1.TriggersSpec{
			// The deeper defaults file replaces the events list wholesale
			// (lists are atomic), yet entries surviving from the root layer
			// never reappear — deeper set wins outright.
			Events: []miurav1alpha1.EventTrigger{
				{Broker: "default", Filter: map[string]string{"source": "leaf"}},
			},
		},
	}
	manifest := Manifest{
		Name: "bob",
		Runtime: miurav1alpha1.RuntimeSpec{
			MinScale: int32PtrFuncrepo(2),
			Env:      []corev1.EnvVar{{Name: "MINE", Value: "one"}},
		},
		Triggers: miurav1alpha1.TriggersSpec{
			// The manifest wins outright over both defaults files.
			HTTP: &miurav1alpha1.HTTPTrigger{Hostname: "literal.example.com"},
		},
	}

	cascade := Cascade(manifest, []Manifest{rootDefaults, leafDefaults})

	if cascade.Name != "bob" {
		t.Errorf("name = %q, want bob (the manifest wins)", cascade.Name)
	}
	if got := cascade.Build.Env; !reflect.DeepEqual(got, map[string]string{"A": "leaf", "ROOT_ONLY": "yes"}) {
		t.Errorf("build.env = %v, want the key-wise deeper-wins merge", got)
	}
	if got := cascade.Runtime.Env; !reflect.DeepEqual(got, []corev1.EnvVar{{Name: "MINE", Value: "one"}}) {
		t.Errorf("runtime.env = %v, want the manifest's list (replacement, not append)", got)
	}
	if cascade.Runtime.MinScale == nil || *cascade.Runtime.MinScale != 2 {
		t.Errorf("runtime.minScale = %v, want the manifest's value", cascade.Runtime.MinScale)
	}
	if hostname := cascade.Triggers.HTTP.Hostname; hostname != "literal.example.com" {
		t.Errorf("hostname = %q, want the manifest literal (wins over the defaults templates)", hostname)
	}
	if got := cascade.Triggers.Events; !reflect.DeepEqual(got, []miurav1alpha1.EventTrigger{
		{Broker: "default", Filter: map[string]string{"source": "leaf"}},
	}) {
		t.Errorf("triggers.events = %+v, want the deepest set list, atomically", got)
	}

	// Without the manifest, the deepest defaults hostname template wins.
	cascade = Cascade(Manifest{}, []Manifest{rootDefaults, leafDefaults})
	if hostname := cascade.Triggers.HTTP.Hostname; hostname != "{name}.root.example.com" {
		t.Errorf("hostname = %q, want the shallowest set template (the leaf set no hostname)", hostname)
	}

	// Auth is atomic: a deeper layer setting any part of it replaces the
	// whole block, so a deeper None never inherits a shallower jwt.
	authed := Manifest{
		Triggers: miurav1alpha1.TriggersSpec{
			HTTP: &miurav1alpha1.HTTPTrigger{
				Auth: miurav1alpha1.AuthSpec{
					Mode: miurav1alpha1.AuthModeJwt,
					JWT:  &miurav1alpha1.JWTAuthSpec{Audiences: []string{"root"}},
				},
			},
		},
	}
	none := Manifest{
		Triggers: miurav1alpha1.TriggersSpec{
			HTTP: &miurav1alpha1.HTTPTrigger{Auth: miurav1alpha1.AuthSpec{Mode: miurav1alpha1.AuthModeNone}},
		},
	}
	cascade = Cascade(none, []Manifest{authed})
	if cascade.Triggers.HTTP.Auth.Mode != miurav1alpha1.AuthModeNone || cascade.Triggers.HTTP.Auth.JWT != nil {
		t.Errorf("auth = %+v, want the deeper block wholesale (no mixed mode+jwt child)", cascade.Triggers.HTTP.Auth)
	}
}

// TestCascadeMintGroups pins the mint gate declaration's replacement
// semantics. auth.jwt.mintGroups is list-shaped, but its consumer (the
// miura-auth Terraform module's per-application policy bindings) fails
// closed on an empty declaration, so nothing may survive THROUGH an
// explicit empty list: an inherited group merged into a `mintGroups: []`
// would silently reopen minting. The auth block is atomic, which is what
// gives the list its replacement — and its nil-vs-empty — behaviour.
func TestCascadeMintGroups(t *testing.T) {
	// authWith is the one block these cases vary: Jwt mode with a single
	// audience and mintGroups exactly as passed (nil = the key is absent,
	// []string{} = an explicit "nobody may mint").
	authWith := func(mintGroups []string) Manifest {
		return Manifest{
			Triggers: miurav1alpha1.TriggersSpec{
				HTTP: &miurav1alpha1.HTTPTrigger{
					Auth: miurav1alpha1.AuthSpec{
						Mode: miurav1alpha1.AuthModeJwt,
						JWT:  &miurav1alpha1.JWTAuthSpec{Audiences: []string{"team-api"}, MintGroups: mintGroups},
					},
				},
			},
		}
	}

	tests := []struct {
		name     string
		manifest Manifest
		defaults []Manifest
		want     []string
	}{
		{
			name:     "an explicit empty manifest list overrides the defaults list",
			manifest: authWith([]string{}),
			defaults: []Manifest{authWith([]string{"team-builders", "ci"})},
			want:     []string{},
		},
		{
			name:     "a manifest list replaces rather than extends the defaults list",
			manifest: authWith([]string{"other"}),
			defaults: []Manifest{authWith([]string{"team-builders", "ci"})},
			want:     []string{"other"},
		},
		{
			name:     "a manifest without an auth block inherits the defaults list",
			manifest: Manifest{},
			defaults: []Manifest{authWith([]string{"team-builders"})},
			want:     []string{"team-builders"},
		},
		{
			name:     "the leaf defaults list replaces the root one",
			manifest: Manifest{},
			defaults: []Manifest{authWith([]string{"root"}), authWith([]string{"leaf"})},
			want:     []string{"leaf"},
		},
		{
			name:     "no declaration anywhere stays absent",
			manifest: Manifest{},
			defaults: []Manifest{authWith(nil)},
			want:     nil,
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			cascade := Cascade(tt.manifest, tt.defaults)
			if cascade.Triggers.HTTP == nil || cascade.Triggers.HTTP.Auth.JWT == nil {
				t.Fatalf("cascade = %+v, want the jwt auth block", cascade.Triggers.HTTP)
			}
			got := cascade.Triggers.HTTP.Auth.JWT.MintGroups
			if !reflect.DeepEqual(got, tt.want) {
				// DeepEqual distinguishes nil from an empty list on purpose:
				// the empty list is the explicit fail-closed declaration.
				t.Errorf("mintGroups = %#v, want %#v", got, tt.want)
			}
		})
	}
}

// TestResolveMintGroups pins the whole path the mint gate declaration takes
// through the layout: the strict decode learns the key, the cascade hands it
// down (with an explicit empty list overriding an inherited one), and the
// generated Function carries it on its spec verbatim.
func TestResolveMintGroups(t *testing.T) {
	functions, problems := Resolve([]BundleEntry{
		entry("miura-defaults.yaml", `triggers:
  http:
    hostname: "{name}.team.example.com"
    auth:
      mode: Jwt
      jwt:
        audiences:
          - team-api
        mintGroups:
          - team-builders
`),
		entry("open/miura.yaml", `triggers:
  http: {}
`),
		entry("closed/miura.yaml", `triggers:
  http:
    auth:
      mode: Jwt
      jwt:
        audiences:
          - team-api
        mintGroups: []
`),
	}, testInputs("."))
	if len(problems) > 0 {
		t.Fatalf("problems =\n%s\nwant none", strings.Join(problems, "\n"))
	}

	byName := map[string]*miurav1alpha1.Function{}
	for _, fn := range functions {
		byName[fn.Name] = fn
	}

	open := byName["open"]
	if open == nil || open.Spec.Triggers.HTTP == nil || open.Spec.Triggers.HTTP.Auth.JWT == nil {
		t.Fatalf("open = %+v, want the inherited jwt auth block", open)
	}
	if got := open.Spec.Triggers.HTTP.Auth.JWT.MintGroups; !reflect.DeepEqual(got, []string{"team-builders"}) {
		t.Errorf("open mintGroups = %#v, want the defaults list inherited", got)
	}

	closed := byName["closed"]
	if closed == nil || closed.Spec.Triggers.HTTP == nil || closed.Spec.Triggers.HTTP.Auth.JWT == nil {
		t.Fatalf("closed = %+v, want its own jwt auth block", closed)
	}
	// The explicit empty list is what overrides the inherited one; the
	// generated Function carries it as an empty (not inherited) list.
	if got := closed.Spec.Triggers.HTTP.Auth.JWT.MintGroups; !reflect.DeepEqual(got, []string{}) {
		t.Errorf("closed mintGroups = %#v, want the manifest's empty list, not the inherited one", got)
	}
}

// TestResolve pins the whole resolve pipeline over a repository: generation,
// hostname precedence/derivation, and the atomicity of validation
// (every problem reported, nothing generated).
func TestResolve(t *testing.T) {
	happy := []BundleEntry{
		entry("miura-defaults.yaml", `build:
  baseImage: "cgr.dev/chainguard/team-base:latest"
triggers:
  http:
    hostname: "{name}.team.example.com"
`),
		entry("gateway/miura.yaml", `name: gateway
triggers:
  http:
    hostname: gateway.example.com
`),
		entry("user/alice/hello/miura.yaml", `triggers:
  schedules:
  - cron: "*/5 * * * *"
`),
		entry("user/bob/hi/miura.yaml", `triggers:
  http: {}
`),
	}

	functions, problems := Resolve(happy, testInputs("."))
	if len(problems) > 0 {
		t.Fatalf("problems =\n%s\nwant none", strings.Join(problems, "\n"))
	}
	if len(functions) != 4 {
		t.Fatalf("functions = %d, want 4", len(functions))
	}
	byName := map[string]*miurav1alpha1.Function{}
	for _, fn := range functions {
		byName[fn.Name] = fn
	}

	gateway := byName["gateway"]
	if gateway == nil {
		t.Fatal("no gateway function generated")
	}
	if gateway.Spec.Triggers.HTTP == nil || gateway.Spec.Triggers.HTTP.Hostname != "gateway.example.com" {
		t.Errorf("gateway hostname = %+v, want the manifest literal", gateway.Spec.Triggers.HTTP)
	}
	if gateway.Spec.Source.URL != "https://example.com/team/functions" ||
		gateway.Spec.Source.Path != "gateway" ||
		gateway.Spec.Source.Ref != "0123456789abcdef0123456789abcdef01234567" {
		t.Errorf("gateway source = %+v, want the funcrepo source pinned to the resolved commit", gateway.Spec.Source)
	}
	if gateway.Spec.Source.PollInterval != nil {
		t.Errorf("gateway pollInterval = %v, want unset (children never poll)", gateway.Spec.Source.PollInterval)
	}
	if gateway.Spec.Build.MainPackage != "." ||
		gateway.Spec.Build.BaseImage != "cgr.dev/chainguard/team-base:latest" ||
		gateway.Spec.Build.Registry != "ghcr.io/example" ||
		gateway.Spec.Build.ImageRepository != "ghcr-overrides/team-repo" ||
		gateway.Spec.Build.PushSecretRef == nil || gateway.Spec.Build.PushSecretRef.Name != "push" {
		t.Errorf("gateway build = %+v, want the cascade and funcrepo build spec", gateway.Spec.Build)
	}
	if got := gateway.Labels; !reflect.DeepEqual(got, map[string]string{
		"miura.io/managed":            "true",
		"miura.io/funcrepo":           "team-repo",
		"miura.io/funcrepo-namespace": "team-a",
	}) {
		t.Errorf("gateway labels = %v, want the managed funcrepo label scheme", got)
	}

	hi := byName["hi"]
	if hi == nil {
		t.Fatal("no hi function generated")
	}
	// No defaults hostname resolved for the user subtree (the root
	// defaults set one — it is inherited), derivation suppressed; the
	// template expansion names this one function.
	if hostname := hi.Spec.Triggers.HTTP.Hostname; hostname != "hi.team.example.com" {
		t.Errorf("hi hostname = %q, want the inherited defaults template expanded to its own name", hostname)
	}

	hello := byName["hello"]
	if hello == nil {
		t.Fatal("no hello function generated")
	}
	// The hello function inherits the root defaults' http trigger (its own
	// manifest asks only for schedules), with the template expanded to its
	// own name.
	if hello.Spec.Triggers.HTTP == nil || hello.Spec.Triggers.HTTP.Hostname != "hello.team.example.com" {
		t.Errorf("hello triggers.http = %+v, want the inherited trigger with its own name", hello.Spec.Triggers.HTTP)
	}
	schedules := hello.Spec.Triggers.Schedules
	if len(schedules) != 1 || schedules[0].Cron != "*/5 * * * *" {
		t.Errorf("hello schedules = %+v, want one cron entry from the cascade", schedules)
	}

	// A schedule-only function whose chain sets no http trigger at all:
	// valid, cluster-local, untouched by hostname logic.
	_, problems = Resolve([]BundleEntry{
		entry("worker/miura.yaml", `triggers:
  schedules:
  - cron: "@hourly"
`),
	}, testInputs("."))
	if len(problems) > 0 {
		t.Errorf("problems = %v, want none for a schedule-only function", problems)
	}

	// Every-problems-at-once: a bad basename, a name collision, a hostname
	// collision, an invalid defaults template, and an invalid directory
	// label all land in one sorted message.
	_, problems = Resolve([]BundleEntry{
		entry(".BAD NAME/miura.yaml", "name: bad"),
		entry("one/miura.yaml", "name: clash"),
		entry("two/miura.yaml", "name: clash"),
		entry("a/miura.yaml", `triggers:
  http:
    hostname: shared.example.com
`),
		entry("b/miura.yaml", `triggers:
  http:
    hostname: shared.example.com
`),
		entry("user/miura-defaults.yaml", `triggers:
  http:
    hostname: "no-template.example.com"
`),
		entry("user/BAD_DIR/x/miura.yaml", "name: x"),
	}, testInputs("."))
	if len(problems) == 0 {
		t.Fatal("problems = none, want the full sorted list")
	}
	for _, want := range []string{
		`one/miura.yaml`,
		`two/miura.yaml`,
		`shared.example.com`,
		`no-template.example.com`,
	} {
		if !containsPrefix(problems, want) {
			t.Errorf("problems missing an entry containing %q:\n%s", want, strings.Join(problems, "\n"))
		}
	}
	if !sortStringsAreSorted(problems) {
		t.Errorf("problems are not sorted:\n%s", strings.Join(problems, "\n"))
	}
}

// TestResolveHostnameBase pins the two base-domain rules (the settled
// "optional + derived-host error" hybrid): a function whose hostname
// would be DERIVED from directory labels needs a base and errors in its
// absence, while a function directly at the scan root goes cluster-local
// (no hostname, no http.hostname touched otherwise) when no base resolves
// — never an error. Manifest literals never need the base at all.
func TestResolveHostnameBase(t *testing.T) {
	bundle := []BundleEntry{
		entry("hello/miura.yaml", `triggers:
  http: {}
`),
	}
	in := testInputs(".")
	in.DefaultDomain = ""
	in.Domain = ""

	functions, problems := Resolve(bundle, in)
	if len(problems) != 1 || !strings.Contains(problems[0], "no base domain is configured") {
		t.Fatalf("(functions, problems) = (%v, %v), want nil and one missing-configuration problem", functions != nil, problems)
	}
	if functions != nil {
		t.Error("functions generated despite validation problems")
	}

	// A manifest literal never needs the base.
	functions, problems = Resolve([]BundleEntry{
		entry("hello/miura.yaml", `triggers:
  http:
    hostname: hello.example.net
`),
	}, in)
	if len(problems) > 0 {
		t.Fatalf("problems = %v, want none (a manifest hostname is a full literal)", problems)
	}
	if len(functions) != 1 || functions[0].Spec.Triggers.HTTP.Hostname != "hello.example.net" {
		t.Fatalf("functions = %+v, want the literal hostname kept", functions)
	}

	// The funcrepo's own domain wins over the operator default.
	functions, problems = Resolve(bundle, testInputsWithDomain(".", "team.example.net"))
	if len(problems) > 0 {
		t.Fatalf("problems = %v, want none", problems)
	}
	if len(functions) != 1 || functions[0].Spec.Triggers.HTTP.Hostname != "hello.team.example.net" {
		t.Errorf("hostname = %+v, want hello.team.example.net from spec.domain", functions)
	}

	// A function directly at the scan root with no hostname anywhere in
	// its chain: cluster-local when no base resolves — never an error,
	// exactly like a user-authored Function in a deployment with an empty
	// --default-domain. The http trigger itself is kept (its manifest may
	// carry auth config); only the hostname stays unset.
	atRoot := []BundleEntry{
		entry("miura.yaml", `triggers:
  http: {}
`),
	}
	functions, problems = Resolve(atRoot, in)
	if len(problems) > 0 {
		t.Fatalf("problems = %v, want none for a scan-root function without a base", problems)
	}
	if len(functions) != 1 || functions[0].Spec.Triggers.HTTP == nil || functions[0].Spec.Triggers.HTTP.Hostname != "" {
		t.Fatalf("functions = %+v, want a cluster-local function (http kept, hostname unset)", functions)
	}

	// The same repository shape uses the bare "<name>.<base>" when the
	// funcrepo's own domain resolves — but a manifest at the repository
	// root has no directory basename to fall back on, so it needs a name
	// regardless of the domain (the naming rule, independent of hostnames).
	functions, problems = Resolve([]BundleEntry{
		entry("miura.yaml", `name: gateway
triggers:
  http: {}
`),
	}, testInputsWithDomain(".", "team.example.net"))
	if len(problems) > 0 {
		t.Fatalf("problems = %v, want none for the named scan-root function", problems)
	}
	if len(functions) != 1 || functions[0].Spec.Triggers.HTTP.Hostname != "gateway.team.example.net" {
		t.Fatalf("hostname = %+v, want gateway.team.example.net (bare <name>.<base>)", functions)
	}
}

// TestResolveNestedDerivation pins a derived hostname exactly per the doc's
// example: every directory between the scan root and the function directory
// contributes its basename, leaf-most first.
func TestResolveNestedDerivation(t *testing.T) {
	functions, problems := Resolve([]BundleEntry{
		entry("user/alice/hello/miura.yaml", `triggers:
  http: {}
`),
	}, testInputsWithDomain(".", "apps.example.com"))
	if len(problems) > 0 {
		t.Fatalf("problems = %v, want none", problems)
	}
	if len(functions) != 1 {
		t.Fatalf("functions = %d, want 1", len(functions))
	}
	want := "hello.alice.user.apps.example.com"
	if got := functions[0].Spec.Triggers.HTTP.Hostname; got != want {
		t.Errorf("derived hostname = %q, want %q", got, want)
	}
}

// TestResolveEmptyLayout pins the empty-repository case: valid; the apply
// degenerates into a pure sweep on the controller side.
func TestResolveEmptyLayout(t *testing.T) {
	functions, problems := Resolve(nil, testInputs("."))
	if len(problems) != 0 || len(functions) != 0 {
		t.Errorf("(functions, problems) = (%v, %v), want (empty, none)", functions, problems)
	}
}

func testInputsWithDomain(root, domain string) Inputs {
	in := testInputs(root)
	in.Domain = domain
	return in
}

func containsPrefix(problems []string, substr string) bool {
	for _, p := range problems {
		if strings.Contains(p, substr) {
			return true
		}
	}
	return false
}

func sortStringsAreSorted(problems []string) bool {
	for i := 1; i < len(problems); i++ {
		if problems[i-1] > problems[i] {
			return false
		}
	}
	return true
}

// int32PtrFuncrepo mirrors the controller package's int32Ptr: the pure
// package must not import internal/controller (its own import of this
// package is why), so a two-line local helper is re-declared here, exactly
// as the plan's note prescribes for the reverse direction.
func int32PtrFuncrepo(v int32) *int32 {
	return &v
}
