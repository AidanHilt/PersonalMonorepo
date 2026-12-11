package funcrepo

import (
	"fmt"
	"sort"
	"strings"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/validation"

	miurav1alpha1 "miura/api/v1alpha1"
)

// Inputs carries everything the controller knows and Resolve needs: the
// repository identity and its resolved commit, the scan boundary, the two
// hostname bases (the funcrepo's own domain first), the funcrepo's
// coordinates (for labels and the imageRepository default), and the
// build-infrastructure fields every generated Function inherits.
type Inputs struct {
	// URL is the funcrepo's source.url, copied verbatim into every
	// generated Function's spec.source.url.
	URL string
	// Commit is the resolved 40-character commit SHA every generated
	// Function is pinned to.
	Commit string
	// Root is the funcrepo's source.root ("" is treated as ".").
	Root string
	// Domain is the funcrepo's spec.domain ("" when unset).
	Domain string
	// DefaultDomain is the operator-wide --default-domain ("" when
	// unset). Derived hostnames resolve their base as Domain, else this.
	DefaultDomain string

	// Namespace and Name are the funcrepo's own: they appear in the
	// generated children's labels and, when the funcrepo left
	// build.imageRepository unset, in the repository path defaulted to
	// "<namespace>/<name>" at generate time.
	Namespace string
	Name      string

	// Registry, ImageRepository and PushSecretRef are the funcrepo build
	// spec's values with the operator-wide fallbacks already resolved by
	// the controller (the pure package does no config lookups).
	Registry        string
	ImageRepository string
	PushSecretRef   string
}

// resolvedFunction is the per-function state Resolve accumulates before it
// can check collisions: the parsed cascade, its effective name, and the
// resolved hostname ("" when the function resolves no hostname at all).
type resolvedFunction struct {
	lf       LayoutFunction
	cascade  Manifest
	name     string
	hostname string
}

// Resolve turns the bundle a listing Job recorded into the complete set of
// generated Function objects — or, when anything in the layout is wrong,
// NOTHING (validate-then-apply is atomic: a broken manifest never produces
// a partial sync) plus the complete, sorted, distinct list of problems the
// controller reports on Synced=False/Invalid. All problems are reported in
// one pass; nothing is fail-fast.
//
// Validation deliberately does not re-check a manifest's internal
// consistency (e.g. triggers missing all of http/events/schedules): the
// Function CRD is the authority for that, and its rejection surfaces on
// the child's apply; only the layout-only checks live here.
func Resolve(entries []BundleEntry, in Inputs) ([]*miurav1alpha1.Function, []string) {
	var problems []string
	layout, scanProblems := Scan(entries, in.Root)
	problems = append(problems, scanProblems...)

	root := normaliseScanRoot(in.Root)

	var resolved []resolvedFunction
	for _, lf := range layout {
		manifest, parseProblems := ParseLayoutFile(KindManifest, lf.ManifestPath, lf.ManifestContent)
		problems = append(problems, parseProblems...)

		var defaults []Manifest
		for i, defaultsPath := range lf.DefaultsPaths {
			defaultsManifest, problemsOne := ParseLayoutFile(KindDefaults, defaultsPath, lf.DefaultsContents[i])
			problems = append(problems, problemsOne...)
			if http := defaultsManifest.Triggers.HTTP; http != nil && http.Hostname != "" {
				if problem := templateProblem(http.Hostname); problem != "" {
					problems = append(problems, defaultsPath+": "+problem)
				}
			}
			defaults = append(defaults, defaultsManifest)
		}

		cascade := Cascade(manifest, defaults)
		name := effectiveName(lf, cascade)
		problems = appendIfSet(problems, nameProblem(name))

		resolved = append(resolved, resolvedFunction{lf: lf, cascade: cascade, name: name})
	}

	// Hostname resolution needs every name (for {name} expansion) but not
	// every hostname, so it runs after the naming pass above.
	for i := range resolved {
		fn := &resolved[i]
		hostname, problem := resolveHostname(fn, root, in)
		fn.hostname = hostname
		problems = appendIfSet(problems, problem)
	}

	problems = append(problems, collisionProblems(resolved)...)
	problems = distinctSorted(problems)
	if len(problems) > 0 {
		return nil, problems
	}

	functions := make([]*miurav1alpha1.Function, 0, len(resolved))
	for _, function := range resolved {
		functions = append(functions, Generate(function.name, function.lf.Dir, function.cascade, function.hostname, in))
	}
	return functions, nil
}

// resolveHostname resolves one function's triggers.http.hostname per the
// precedence order of docs/funcrepo.md's "Hostnames": a literal set in the
// cascade (manifest, then defaults — both already merged into the cascade)
// wins; otherwise the hostname is derived from the directory path and the
// base domain. A function without triggers.http takes no hostname at all
// and is left untouched by hostname logic — its generated Knative Service
// is cluster-local, exactly as a user-authored one would be.
//
// Two base-domain rules, settled in planning (the "optional + derived-host
// error" hybrid, matching docs/funcrepo.md rule 4 as written):
//
//   - a function whose hostname would be DERIVED from directory labels is
//     a validation error when no base resolves — "<labels>.<base>"
//     without a base is meaningless, and a hostname silently dropped
//     would surface only as a Knative Service that receives no host
//     traffic, which is not something to find out in a browser. The error
//     names the missing configuration; it is one Synced=False/Invalid
//     problem in the atomic validation set (docs/funcrepo.md, "Sync
//     mechanics" step 3).
//   - a function directly at the scan root (no directory contribution) has
//     the bare "<name>.<base>" as its host when a base resolves, and NO
//     hostname at all when one does not (spec.domain and the operator-wide
//     --default-domain both empty): its Knative Service simply stays
//     cluster-local, exactly like a user-authored Function in a deployment
//     with an empty --default-domain. Never an error.
//
// Manifest-provided and defaults-template hostnames never need the base
// — they are full hostnames (the {name} template's base is baked in) —
// so base-domain resolution never affects them.
//
// Note the deliberate asymmetry the two resolution rules produce, which the
// plan records explicitly: a function at the scan root (no directory
// contribution) uses the bare "<name>.<base>" with its EFFECTIVE name,
// while a nested function's derivation is purely path-based (the example
// being `user/alice/hello -> hello.alice.user.<base>`), so a manifest
// `name` override changes only the bare case. Hostname derivation is also
// suppressed entirely once the cascade resolves a hostname.
func resolveHostname(function *resolvedFunction, root string, in Inputs) (string, string) {
	http := function.cascade.Triggers.HTTP
	if http == nil {
		return "", ""
	}
	if http.Hostname != "" {
		return expandNameTemplate(http.Hostname, function.name), ""
	}

	base := in.Domain
	source := "spec.domain"
	if base == "" {
		base = in.DefaultDomain
		source = "the operator-wide default domain (--default-domain)"
	}

	rel := relativePath(function.lf.Dir, root)
	if rel == "." {
		// A function directly at the scan root contributes no labels: its
		// host is the bare "<name>.<base>" when a base resolves, and no
		// hostname at all (cluster-local) when one does not — never an
		// error. The base's own validity is checked only when it is
		// actually used (see the note on the two base-domain rules above).
		if base == "" {
			return "", ""
		}
		if problems := validation.IsDNS1123Subdomain(base); len(problems) > 0 {
			return "", fmt.Sprintf("function directory %q: base domain %q (%s) is not a valid DNS name: %s",
				function.lf.Dir, base, source, strings.Join(problems, "; "))
		}
		return function.name + "." + base, ""
	}

	labels := make([]string, 0, 4)
	segments := strings.Split(rel, "/")
	for i := len(segments) - 1; i >= 0; i-- {
		segment := segments[i]
		if problem := dnsLabelProblem(segment); problem != "" {
			return "", fmt.Sprintf("function directory %q: %s", function.lf.Dir, problem)
		}
		labels = append(labels, segment)
	}
	if base == "" {
		// The derived form always needs the base (see the note above): the
		// failure is loud and part of the atomic validation set instead of
		// a silently host-less Knative Service.
		return "", noBaseProblem(function.lf.Dir, source)
	}
	if problems := validation.IsDNS1123Subdomain(base); len(problems) > 0 {
		return "", fmt.Sprintf("function directory %q: base domain %q (%s) is not a valid DNS name: %s",
			function.lf.Dir, base, source, strings.Join(problems, "; "))
	}
	hostname := strings.Join(labels, ".") + "." + base
	if problems := validation.IsDNS1123Subdomain(hostname); len(problems) > 0 {
		return "", fmt.Sprintf("function directory %q: derived hostname %q is not a valid DNS name: %s",
			function.lf.Dir, hostname, strings.Join(problems, "; "))
	}
	return hostname, ""
}

// noBaseProblem is the failure of the derived-labels resolution when the
// funcrepo's domain is unset AND the operator-wide default is empty (the
// bare scan-root case never errors — it goes cluster-local instead, see
// the note on resolveHostname). The message names the missing
// configuration; the fix is setting spec.domain (or --default-domain), or
// an explicit literal hostname in the manifest.
func noBaseProblem(dir, source string) string {
	return fmt.Sprintf("function directory %q: no base domain is configured (%s is empty), so no derived hostname can be formed; set spec.domain, configure a default domain, or set a literal hostname in its %s",
		dir, source, ManifestFileName)
}

// collisionProblems reports every distinct collision in the layout: two
// functions resolving to the same effective name, or to the same final
// hostname. Both are sync errors naming both directories.
func collisionProblems(resolved []resolvedFunction) []string {
	var problems []string
	nameOwners := map[string][]string{} // name -> directories owning it
	hostOwners := map[string][]string{} // hostname -> directories resolving to it
	for _, function := range resolved {
		if function.name != "" {
			nameOwners[function.name] = append(nameOwners[function.name], function.lf.Dir)
		}
		if function.hostname != "" {
			hostOwners[function.hostname] = append(hostOwners[function.hostname], function.lf.Dir)
		}
	}
	names := make([]string, 0, len(nameOwners))
	for name := range nameOwners {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		if dirs := nameOwners[name]; len(dirs) > 1 {
			problems = append(problems, fmt.Sprintf("functions %s all resolve to the effective name %q", strings.Join(dirs, ", "), name))
		}
	}
	hosts := make([]string, 0, len(hostOwners))
	for host := range hostOwners {
		hosts = append(hosts, host)
	}
	sort.Strings(hosts)
	for _, host := range hosts {
		if dirs := hostOwners[host]; len(dirs) > 1 {
			problems = append(problems, fmt.Sprintf("functions %s all resolve to the hostname %q", strings.Join(dirs, ", "), host))
		}
	}
	return problems
}

// appendIfSet appends problem to problems when it is non-empty.
func appendIfSet(problems []string, problem string) []string {
	if problem != "" {
		problems = append(problems, problem)
	}
	return problems
}

// Generate builds the miurav1alpha1.Function the funcrepo manages for one
// validated function directory, per docs/funcrepo.md's "Generated Function
// mapping": the funcrepo's URL, the resolved 40-character commit, the
// repository-root-relative directory, and the cascade's runtime/triggers,
// with the funcrepo build spec overlaid. The owner reference is set by the
// controller (it has the UID), never here.
//
// The spec, metadata and everything else on the returned object is the
// complete desired state: the controller replaces the live object's spec
// wholesale on every sync, so whatever a previous sync (or a drifted edit)
// set is recomputed from today's resolved layout.
func Generate(name, dir string, cascade Manifest, hostname string, in Inputs) *miurav1alpha1.Function {
	mainPackage := cascade.Build.MainPackage
	if mainPackage == "" {
		// The cascade's default; the Function CRD's own kubebuilder default
		// equals it, but the generated Function states it outright so the
		// wholesale spec replace keeps the field stable across syncs.
		mainPackage = "."
	}

	function := &miurav1alpha1.Function{
		ObjectMeta: metav1.ObjectMeta{
			Name:      name,
			Namespace: in.Namespace,
			Labels: map[string]string{
				LabelManaged:           LabelManagedValue,
				LabelFuncrepo:          in.Name,
				LabelFuncrepoNamespace: in.Namespace,
			},
		},
		Spec: miurav1alpha1.FunctionSpec{
			Source: miurav1alpha1.SourceSpec{
				URL:  in.URL,
				Path: dir,
				// The resolved SHA: children never poll; the funcrepo is
				// the sole mover of the pin.
				Ref: in.Commit,
			},
			Build: miurav1alpha1.BuildSpec{
				MainPackage:     mainPackage,
				BaseImage:       cascade.Build.BaseImage,
				Env:             cascade.Build.Env,
				Registry:        in.Registry,
				ImageRepository: in.ImageRepository,
			},
			Runtime:  cascade.Runtime,
			Triggers: cascade.Triggers,
		},
	}
	if in.PushSecretRef != "" {
		function.Spec.Build.PushSecretRef = &corev1.LocalObjectReference{Name: in.PushSecretRef}
	}
	if http := function.Spec.Triggers.HTTP; http != nil && hostname != "" {
		// The expanded literal string is what the child carries; no template
		// machinery survives into the generated spec.
		http.Hostname = hostname
	}
	return function
}
