package funcrepo

import (
	corev1 "k8s.io/api/core/v1"

	miurav1alpha1 "miura/api/v1alpha1"
)

// Cascade chain-merges a function's defaults (scan root first, leaf last)
// under its manifest: deeper files override shallower ones per-field, and
// the manifest overrides everything. A function with no ancestor defaults
// file is simply the manifest.
//
// The merge is deliberately explicit, field by field, rather than a generic
// reflection union, so the shape-of-depth rules docs/funcrepo.md settles
// stay visible in code:
//
//   - scalars: "deeper set overrides shallower"; an unset (zero) value falls
//     through to the shallower one. Nothing can unset a shallower value.
//   - maps (build.env, triggers.events[].filter where an entry survives):
//     merged key-wise, deeper wins per key.
//   - list-shaped fields (triggers.events, triggers.schedules) are atomic,
//     matching the Function API's +listType=atomic for schedules: any layer
//     that sets them replaces them wholesale; unset layers fall through.
//   - runtime.env / runtime.envFrom are lists that REPLACE rather than
//     append (a single source of truth per function; a partial-merge list
//     of environment variables would have two writers for one namespace).
//   - auth is replaced as one block when a deeper layer sets any part of
//     it: the Function API's CEL rule (mode == Jwt iff jwt is set) forbids
//     mixing a deeper mode with a shallower jwt or the reverse, and the CRD
//     would reject the mixed child on apply.
//
// auth.jwt.mintGroups rides that atomic auth block, which is what gives it
// the replacement semantics its consumer needs: a manifest's
// `mintGroups: []` (a non-nil empty list, so "explicitly nobody") overrides
// an inherited defaults list outright rather than merging with it, and a
// manifest list replaces rather than extends the inherited one. The list
// never merges key-wise like build.env does — the miura-auth mint gate
// fails closed on an empty declaration, so an inherited group surviving an
// explicit empty list would silently reopen minting.
//
// Forbidden fields (build.registry/imageRepository/pushSecretRef, source.*,
// paused) are never cascaded: ParseLayoutFile reports them before a
// cascade runs, and Cascade ignores them outright for defence in depth.
func Cascade(manifest Manifest, defaults []Manifest) Manifest {
	var cascade Manifest
	for _, layer := range defaults {
		mergeCascadeLayer(&cascade, layer)
	}
	mergeCascadeLayer(&cascade, manifest)
	return cascade
}

// mergeCascadeLayer folds one deeper layer into dst: fields the layer sets
// (above) win; the rest of dst is untouched.
func mergeCascadeLayer(dst *Manifest, layer Manifest) {
	if layer.Name != "" {
		// Only ever a manifest (a defaults file naming a function is a
		// parse error); kept here so the struct's own field governs.
		dst.Name = layer.Name
	}

	if layer.Build.MainPackage != "" {
		dst.Build.MainPackage = layer.Build.MainPackage
	}
	if layer.Build.BaseImage != "" {
		dst.Build.BaseImage = layer.Build.BaseImage
	}
	if len(layer.Build.Env) > 0 {
		if dst.Build.Env == nil {
			dst.Build.Env = map[string]string{}
		}
		for key, value := range layer.Build.Env {
			dst.Build.Env[key] = value
		}
	}

	if layer.Runtime.ServiceAccountName != "" {
		dst.Runtime.ServiceAccountName = layer.Runtime.ServiceAccountName
	}
	if layer.Runtime.Port != 0 {
		// Zero means unset for cascade purposes: the Function CRD defaults
		// it to 8080, and a deeper layer cannot express "explicitly 0".
		dst.Runtime.Port = layer.Runtime.Port
	}
	if len(layer.Runtime.Env) > 0 {
		// Replacement, not append (see Cascade's doc comment).
		dst.Runtime.Env = layer.Runtime.Env
	}
	if len(layer.Runtime.EnvFrom) > 0 {
		dst.Runtime.EnvFrom = layer.Runtime.EnvFrom
	}
	if !resourcesEmpty(layer.Runtime.Resources) {
		dst.Runtime.Resources = layer.Runtime.Resources
	}
	if layer.Runtime.MinScale != nil {
		dst.Runtime.MinScale = layer.Runtime.MinScale
	}
	if layer.Runtime.MaxScale != nil {
		dst.Runtime.MaxScale = layer.Runtime.MaxScale
	}
	if layer.Runtime.Concurrency != nil {
		dst.Runtime.Concurrency = layer.Runtime.Concurrency
	}
	if layer.Runtime.Timeout != nil {
		dst.Runtime.Timeout = layer.Runtime.Timeout
	}
	if layer.Runtime.Probes != nil {
		dst.Runtime.Probes = layer.Runtime.Probes
	}

	if http := layer.Triggers.HTTP; http != nil {
		if dst.Triggers.HTTP == nil {
			dst.Triggers.HTTP = &miurav1alpha1.HTTPTrigger{}
		}
		if http.Hostname != "" {
			dst.Triggers.HTTP.Hostname = http.Hostname
		}
		if http.PathPrefix != "" {
			dst.Triggers.HTTP.PathPrefix = http.PathPrefix
		}
		if http.Gateway != nil {
			dst.Triggers.HTTP.Gateway = http.Gateway
		}
		if http.Auth.Mode != "" || http.Auth.JWT != nil {
			// Atomic (see Cascade's doc comment).
			dst.Triggers.HTTP.Auth = http.Auth
		}
	}
	if len(layer.Triggers.Events) > 0 {
		dst.Triggers.Events = layer.Triggers.Events
	}
	if len(layer.Triggers.Schedules) > 0 {
		dst.Triggers.Schedules = layer.Triggers.Schedules
	}
}

// resourcesEmpty reports whether a ResourceRequirements block carries
// anything at all — the setness test for runtime.resources, which is a
// struct (not a pointer) in the Function API and can therefore only say
// "something here" or nothing.
func resourcesEmpty(resources corev1.ResourceRequirements) bool {
	return len(resources.Limits) == 0 && len(resources.Requests) == 0 && resources.Claims == nil
}
