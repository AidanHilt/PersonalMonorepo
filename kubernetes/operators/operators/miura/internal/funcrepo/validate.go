package funcrepo

import (
	"fmt"
	"strings"

	"k8s.io/apimachinery/pkg/util/validation"
)

// maxNameLength is the effective name limit the Function API itself sets
// (its root-level CEL rule caps metadata.name at 40 characters); the same
// bound applies to the names a layout generates so a rename of a
// repository directory cannot grow an existing child's name past it.
const maxNameLength = 40

// effectiveName returns the generated Function's metadata.name for a
// layout function: the manifest's name field when set, else the directory's
// basename.
func effectiveName(lf LayoutFunction, cascade Manifest) string {
	if cascade.Name != "" {
		return cascade.Name
	}
	return DirBasename(lf.Dir)
}

// nameProblem reports why name is not a valid generated Function name (""
// when it is): the same DNS-1123subdomain rule the Function API's object
// names follow (lowercase alphanumerics, '-', '.'), plus the 40-character
// bound the Function API's own root-level rule imposes. The fix for an
// unsafe basename is a `name` field in the directory's miura.yaml.
func nameProblem(name string) string {
	if problems := validation.IsDNS1123Subdomain(name); len(problems) > 0 {
		return fmt.Sprintf("effective name %q is not a valid Kubernetes object name (DNS-1123): %s; set a name field in its %s",
			name, strings.Join(problems, "; "), ManifestFileName)
	}
	if len(name) > maxNameLength {
		return fmt.Sprintf("effective name %q is longer than the %d-character bound the Function API sets; set a name field in its %s",
			name, maxNameLength, ManifestFileName)
	}
	return ""
}

// dnsLabelProblem reports why segment is not a valid DNS label — the rule
// an intermediate directory's basename must satisfy for its hostname
// contribution (docs/funcrepo.md, "Hostnames"). The fix is renaming the
// directory, or setting hostname explicitly in its functions' manifests.
func dnsLabelProblem(segment string) string {
	if problems := validation.IsDNS1123Label(segment); len(problems) > 0 {
		return fmt.Sprintf("directory name %q is not a valid DNS label: %s; rename the directory or set hostname explicitly in its functions' manifests",
			segment, strings.Join(problems, "; "))
	}
	return ""
}

// templateProblem reports why a defaults-file hostname does not satisfy the
// documented template rule ("" when it does): a defaults hostname is a
// template and MUST contain {name} exactly once — one literal host for a
// whole subtree could only ever be a collision.
func templateProblem(hostname string) string {
	count := strings.Count(hostname, NameTemplateKey)
	if count != 1 {
		return fmt.Sprintf("defaults-file hostname %q must contain %q exactly once (found %d): one literal host for a whole subtree could only ever be a collision",
			hostname, NameTemplateKey, count)
	}
	return ""
}

// expandNameTemplate renders a hostname template: every {name} becomes the
// generated function's effective name. Manifest hostnames are literals but
// may carry {name} too ("it names that one function"), so both go through
// this.
func expandNameTemplate(hostname, name string) string {
	return strings.ReplaceAll(hostname, NameTemplateKey, name)
}
