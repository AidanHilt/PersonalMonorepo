# kubernetes/operators — Implementers

A flake that discovers every operator under `operators/` and builds its
binary, CRDs, RBAC, container image and Helm chart — with zero
per-operator Nix code.

See the [root IMPLEMENTERS.md](../../IMPLEMENTERS.md) for the repo-wide
convention and architecture overview.

## Overview

Two files carry all the logic:

- `flake.nix` — the discovery layer. Finds every directory under
  `operators/` containing a `go.mod`, maps `nix/mk-operator.nix` over
  each, and exposes `<name>-binary`, `<name>-crds`, `<name>-rbac`,
  `<name>-image`, `<name>-image-amd64`, `<name>-image-arm64`,
  `<name>-chart` packages per operator plus a `default` `linkFarm`
  aggregate of every operator's image + chart.

  Those packages are also this flake's **publishing surface**: each image
  package additionally carries `imageName` (`ghcr.io/aidanhilt/<name>`),
  `imageTag` (`<version>-<system>`, see "Release flow" below) and
  nix2container's own `copyToRegistry` push wrapper. That is the same
  interface `nix/custom-images` exposes, so one release workflow handles
  both roots — see "Release flow".
- `nix/mk-operator.nix` — the shared builder invoked once per operator.
  Everything under `operators/` is data; adding an operator means adding
  a directory, not writing Nix.

Every one of those packages is exposed for four systems —
`x86_64-linux`, `aarch64-linux`, `x86_64-darwin`, `aarch64-darwin` — via a
single `flake-utils.lib.eachSystem`. Inputs: `nixpkgs`
(`nixos-unstable`), `flake-utils`, `nix2container`
(`inputs.nixpkgs.follows = "nixpkgs"`).

A darwin host carrying the full package set is possible because operator
images are cross-compiled by the Go toolchain instead of
`pkgsCross`/binfmt — see "Image" below. The image packages are therefore
host-independent in *value*: `<name>-image-amd64` is the same Linux image
whether it was built on a Mac or on a Linux box.

`flake.nix` also exposes a `skopeo-nix2container` package — a
host-native build of nix2container's skopeo fork, which understands a
`nix:` transport that reads the image JSON an `n2c.buildImage` output
produces (`nix2container.packages.${system}.skopeo-nix2container`, again
on all four systems). It exists so a non-Linux host (e.g. a macOS dev
machine) can copy a Linux-built operator image out of the Nix store
without executing any Linux-built binary itself. `operator-reconcile`
uses it to copy `nix:$IMAGE_PATH` either to a `docker-archive:` tarball that
it then feeds to `kind load image-archive` (the default delivery path, which
only reaches a node on the same machine) or straight to a disposable LAN
registry it serves from the dev machine with `crane` (`--registry-mode`,
which is what reaches a cluster whose node lives on another host). See
[README.md](README.md)'s "Local dev loop".

`operators/miura/` is the one operator present today. Its Go module path
is `miura`, its CRD kind is `Function` (group `miura.io`, short name
`fn`), and its reconciler is `FunctionReconciler`. The `Function` fold is
implemented end-to-end for the HTTP serving path in both auth modes
(`auth.mode: None` and `Jwt`) and for event/schedule delivery — source
resolution, build `Job`, the Knative
Serving instance the
operator owns (`KnativeServing`, plus a lazily-installed `KnativeEventing`),
the Knative `Service`, one host-scoped `ALLOW` `AuthorizationPolicy` per
HTTP `Function`, for `Jwt` a `RequestAuthentication` plus a host-scoped
`DENY` `AuthorizationPolicy` — the last three written in the edge gateway
workloads' namespace and cleaned
up by a label sweep rather than owner references — and, for
`triggers.events`/`triggers.schedules`, one Knative `Trigger`/`PingSource` per
entry in the `Function`'s namespace. Miura publishes no Istio
`VirtualService` or `Gateway`: routing is net-istio's, generated from the
Knative Serving instance miura configures (retired 2026-12-12).
`FunctionRepository` generates `Function` objects from a repository's
`miura.yaml`/`miura-defaults.yaml` layout; its reconciler is implemented —
see `operators/miura/docs/funcrepo.md` for the field reference, layout
contract and sync mechanics, and `operators/miura/IMPLEMENTERS.md` ("Knative
platform ownership" covers the control plane, "Edge allow policies", "JWT
authentication" and "Eventing" the object layers a generated `Function`
shares with a user-authored one).

## Directory layout

- `flake.nix` — operator discovery + package wiring (see above).
- `nix/mk-operator.nix` — the builder function, called once per
  discovered operator with `{ pkgs, lib, n2c, self, name, src }`.
- `nix/templates/manager.yaml` — the Helm template (ServiceAccount,
  ClusterRoleBinding, Deployment) shared by every operator's chart;
  copied verbatim into `templates/generated/manager.yaml` at build time
  and rendered by Helm, not by Nix.
- `operators/<name>/` — one directory per operator, each its own Go
  module. See the directory contract in [README.md](README.md).

## How it works

### Discovery

`go.mod` presence is the *only* signal `flake.nix` uses to mark a
directory under `operators/` as an operator — there is no separate
marker file that could drift out of sync with reality. The directory
name becomes the operator name used throughout (package attribute
prefixes, image name, chart name, `ClusterRole` name, etc.).

### `vendor-hash.nix` handling

Each operator is its own Go module, so one operator's dependency bump
never forces re-pinning every other operator's `vendorHash`.
`mk-operator.nix` reads `vendor-hash.nix` as plain Nix (`import`), which
must evaluate to a single string. A missing file throws an explicit
message (rather than a confusing failure inside `buildGoModule`)
instructing you to build once with a placeholder, read the hash Nix
reports, and paste it in as a bare string literal. A *wrong* hash gets
no special handling — Nix's normal fixed-output-derivation
hash-mismatch failure already reports the correct value.

### Binary

`buildGoModule { subPackages = [ "cmd" ]; version = "dev"; ... }` — the
binary is always `bin/cmd` inside the derivation regardless of operator
name, and `version` is hardcoded `"dev"` (distinct from the chart
version, which comes from `VERSION`/`shortRev`; see "Chart assembly").

The `binary` derivation also carries `nativeBuildInputs = [
pkgs.kubernetes-controller-tools ]` and a `preBuild` hook that runs `controller-gen
object paths=./api/...` before `buildGoModule` compiles the module. This
generates each operator's `zz_generated.deepcopy.go` (the
`DeepCopyObject` methods required by `runtime.Object`) at build time
rather than it being committed to the source tree — so there is no
generated deepcopy file to keep in sync by hand, but it also means a
plain `go build`/`go vet` run outside this Nix build will fail to
compile `api/v1alpha1` until you run `controller-gen object` yourself.
Operators are expected to `.gitignore` their own
`zz_generated.*.go` files (see `operators/miura/.gitignore`).

`buildGoModule` propagates this derivation's `preBuild` (and `env`) into
its internal `goModules` fixed-output derivation, which runs `go mod
vendor`. On current nixpkgs `env` carries `GOFLAGS=-mod=vendor`, so
without intervention `goModules` would run the `controller-gen object`
preBuild *before* `go mod vendor` has populated `vendor/`, failing with
"inconsistent vendoring". `binary` therefore sets `overrideModAttrs = _: {
preBuild = ""; }` to clear the preBuild just for `goModules`. This doesn't
change the vendored output or require a `vendorHash` bump — deepcopy
generation writes into the source tree, not `vendor/`.

### CRD + RBAC generation

Both run `controller-gen` over hardcoded paths:

- CRDs: `controller-gen object paths=./api/...` (deepcopy, see below) then
  `controller-gen crd paths=./api/... output:crd:dir=$out`.
- RBAC: `controller-gen rbac:roleName=<name> paths=./internal/controller/... output:rbac:dir=$out`,
  producing `role.yaml` with `ClusterRole` name `<name>`.

Both depend entirely on kubebuilder marker discipline in the Go source —
`+kubebuilder:object:root`/validation markers in `api/v1alpha1/*_types.go`
for CRDs, `+kubebuilder:rbac:groups=...,verbs=...` markers directly on
reconciler methods in `internal/controller/*_controller.go` for RBAC. If
a reconciler starts touching a new resource type without a corresponding
marker, the generated role is silently incomplete — this is the one
place generation depends on someone remembering to annotate, not
something Nix catches.

Unlike the `binary` derivation, `crds` and `rbac` are plain
`stdenv.mkDerivation`s, not `buildGoModule` — but controller-gen still
needs to load (`go list`) the operator's packages to inspect types, which
requires a `go` binary *and* resolvable module dependencies, not just the
controller-gen binary itself. So both derivations carry `pkgs.go` in
`nativeBuildInputs` alongside `pkgs.kubernetes-controller-tools`, and their
`buildPhase` copies `binary.goModules` (the vendor directory `buildGoModule`
produces for the `binary` derivation, built from the same `go.sum`/
`vendor-hash.nix`) into `./vendor`, makes it writable (`chmod -R u+w`), and
sets `GOFLAGS=-mod=vendor`, `GOPROXY=off`, and `HOME`/`GOCACHE` under
`$TMPDIR` so `go` resolves dependencies from that vendor copy instead of
trying — and failing, sandboxed — to reach the network or write outside the
build sandbox. This means `crds`/`rbac` depend on `binary` evaluating
successfully (same `go.sum`/`vendor-hash.nix` correctness requirement as
the `binary` derivation itself — see "`vendor-hash.nix` handling" above);
if those are stale or placeholders, `binary.goModules` fails before
`crds`/`rbac` ever reach controller-gen.

The `crds` derivation additionally runs `controller-gen object` (the same
deepcopy generation the `binary` derivation's `preBuild` performs) *before*
`controller-gen crd`: controller-gen loads the full package graph to
resolve CRD schemas, and API types like `Function` only satisfy
`runtime.Object` (and so type-check during package loading) once their
generated `DeepCopyObject` method exists. Without generating that first,
package loading fails before CRD generation gets a chance to run. `rbac`
doesn't need this, since RBAC generation only reads marker comments on
reconciler methods, not the API types' method sets.

### Image

There are three image packages per operator: `<name>-image` (the host's own
architecture — on darwin that is still a *Linux* image for the Mac's
architecture, never a darwin binary), `<name>-image-amd64` and
`<name>-image-arm64`. All three are Linux images; they differ only in the
architecture of the binary inside them. `operator-reconcile` builds one of
the explicit two, chosen by the architecture of the node it deploys to (see
[README.md](README.md)'s "Local dev loop").

`imageTag` is `<version>-<system>`: the `VERSION` literal (see "Release
flow" below) with the system name appended — `0.1.0-x86_64-linux` for the
amd64 image, `0.1.0-aarch64-linux` for the arm64 one. The suffix is derived
from the image's **target architecture**, never from the system the package
was evaluated in: because the binary is cross-compiled (see the next
paragraph), `packages.x86_64-linux.<name>-image-arm64` and
`packages.aarch64-darwin.<name>-image-arm64` are the same arm64 image and
have to resolve to the same tag. That equality is what lets CI push both
arches from a single x86_64 runner. The release workflow strips the known
`-<system>` suffix to get the arch-less `<version>` tag the multi-arch index
is published under.

`imageName` is `ghcr.io/aidanhilt/<name>` — hardcoded to the same namespace
`nix/custom-images` publishes to, with no per-operator override.

What the image contains, and why:

- **The binary inside is cross-compiled for Linux, by the Go toolchain.**
  The same `buildGoModule` invocation as `binary` builds with `GOOS=linux`
  and `GOARCH=amd64|arm64` — but exported from a `preBuild` hook, *not*
  from `env`; see the paragraph after this list for why. Because
  `CGO_ENABLED = "0"` the result is static *and* pure Go, so Go's own
  cross-compilation produces a correct Linux ELF at native speed on any
  host — x86_64 or aarch64, Linux or darwin — with no cross C toolchain,
  no binfmt emulation, no `pkgsCross` instantiation and no Linux builder
  involved. That is why a Mac can build the image its cluster needs.
  (`buildGoModule` only flattens the `$out/bin/<GOOS>_<GOARCH>/` install
  directory by itself for a real cross *stdenv*, which this is not, so
  `nix/mk-operator.nix` flattens whatever single subdirectory `go install`
  actually used in `postInstall` — and then fails the build outright if
  `bin/cmd` is missing — because otherwise the entrypoint path below would
  only be wrong inside the cluster.) Those cross variants set
  `doCheck = false`, since `go test` would have to *exec* a Linux test
  binary; the native
  `binary` keeps its tests. The vendoring fixed-output derivation is shared
  between all targets — `go mod vendor` is platform-independent.
- **The image declares the target architecture** (`arch = "amd64"|"arm64"`)
  instead of n2c's default of the building host's `GOARCH`. Inferring it
  from the caller was a real bug: an aarch64 host emitted an arm64 image
  for an x86_64 node, and the only symptom inside the cluster was
  `exec .../bin/cmd: no such file or directory`.
- **The entrypoint binary ships in an explicit layer.** The pinned
  nix2container's `buildImage` only auto-includes `copyToRoot` paths in a
  layer; store paths that `config` merely *references* (here the
  entrypoint) are never added — its customization layer is literally
  `deps = [ configFile ]`, `ignore = configFile`. So the binary goes in as
  `n2c.buildLayer { deps = [ imageBinary ]; }`: `deps` keeps the full
  `/nix/store/<hash>-...` paths (only `copyToRoot` paths have that prefix
  stripped), which is exactly what
  `config.entrypoint = [ "${imageBinary}/bin/cmd" ]` refers to, and it
  pulls in that binary's whole closure. Without this layer the image builds
  and pushes fine and then fails to exec.
- **`copyToRoot = [ pkgs.cacert ]`**, because controllers do in-process
  HTTPS (e.g. go-git `ls-remote` against github.com), which Go validates
  against the system root pool; a bare n2c image has no CAs at all, so
  every such call fails with `x509: certificate signed by unknown
  authority` while the Kubernetes API client still works (it uses the
  projected service-account `ca.crt` explicitly).
- **`SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt`**, a literal image path
  rather than a `${pkgs.cacert}/...` store path: `copyToRoot` *strips* the
  `/nix/store/<hash>-` prefix, so cacert's content lands at
  `/etc/ssl/certs/ca-bundle.crt` inside the image and the store path itself
  does not exist there. Pointing `SSL_CERT_FILE` at the store path (as this
  did before) breaks trusted-root validation the moment the binary actually
  runs. It is set at all because nixpkgs cacert only ships `ca-bundle.crt`,
  which is not one of the paths Go probes by default on Linux;
  `SSL_CERT_FILE` is honoured first.

`GOOS`/`GOARCH` **cannot** be supplied through `buildGoModule`'s `env`.
`buildGoModule` rebuilds its `env` right-biased on top of the caller's
(`env = args.env or { } // { inherit (go) GOOS GOARCH; ... }`,
`pkgs/build-support/go/module.nix:218-220` in the pinned nixpkgs), and
`go`'s own env carries the *builder's* platform
(`inherit (stdenv.targetPlatform.go) GOOS GOARCH GOARM;`,
`pkgs/development/compilers/go/1.26.nix:69`), so values put in `env` are
silently replaced with the host's. `CGO_ENABLED` survives the same merge
only because it is read back out of the caller's env with
`args.env.CGO_ENABLED or go.CGO_ENABLED` (`module.nix:225`). Getting this
wrong once meant a Mach-O arm64 binary inside an image whose manifest said
amd64: the build was green and the pod died with `exec format error`.
`GOOS`/`GOARCH` are therefore exported in a `preBuild` hook — the last point
that runs in the same shell *before* the `go install` that builds the
subPackages (`module.nix:282` and `:350`) — and any future change to the
target architecture has to go there too, never into `env`.

The entrypoint binary is statically linked (`CGO_ENABLED = "0"`, see
"Binary" above) because the rootfs carries only the CA bundle — no libc and
no ELF interpreter — so a dynamically linked binary would fail to `exec`
there with "no such file or directory". Apart from the entrypoint and that
one environment variable, `config` sets nothing: no `user`, no `labels`, no
`workingDir`, no extra `env`.

### Chart assembly

`mk-operator.nix`'s `chart` derivation (no source archive — `unpackPhase
= "true"`, everything assembled from other derivations plus the
operator's own `chart/`):

- `crds/<file>.yaml` copied verbatim from the `<name>-crds` derivation.
  Helm never runs these through the template engine, and never touches
  them on `upgrade`/`uninstall`.
- `templates/generated/role.yaml` — copy of the generated RBAC role.
- `templates/generated/manager.yaml` — copy of
  `nix/templates/manager.yaml`.
- If `operators/<name>/chart/` exists, its `templates/*` are copied into
  the chart's top-level `templates/` (not `templates/generated/`) —
  kept visually separate so generated and hand-authored templates are
  never confused.
- `Chart.yaml` is always synthesized by `mk-operator.nix`, never read
  from `operators/<name>/chart/` — there is no per-operator `Chart.yaml`
  to maintain. `appVersion` is set to: the first non-empty line of
  `operators/<name>/VERSION` if that file exists; else `self.shortRev`;
  else `self.dirtyShortRev` (uncommitted tree). Reading the first line
  rather than the raw file matters: a committed text file almost always
  ends with a newline, and carrying it into `appVersion` and the image tag
  would produce a tag no registry client can reference.

  `version` is the same value, except that it falls back to `0.0.0` rather
  than to a revision: Helm rejects a `Chart.yaml` whose `version` is not
  valid semver, so the revision-hash fallback that `appVersion` and the
  image tag tolerate cannot be used there. Only scaffolding without a
  `VERSION` file is affected — every releasable operator has one (see
  "Release flow").

  That one `VERSION` literal is therefore the single source of truth for
  the chart `version`, the chart `appVersion`, the per-arch image tags and
  the published OCI chart tag.
- `values.yaml`'s Nix-supplied `image.tag` default is the arch-less
  `<version>` (not the per-arch `imageTag`), because that is the tag the
  multi-arch index is published under — the per-arch `-<system>` tags are
  an implementation detail of how that index is assembled.
- `values.yaml` is a `yq eval-all` merge of two sources: the
  Nix-generated values (`{ image.tag, chart.version }`) and, if
  present, `operators/<name>/chart/values.yaml`. This is structured
  around key **ownership**, not merge precedence. `chart.version` is
  always Nix-owned; `image.tag` is only a Nix-*supplied default* (so the
  chart is installable out of the box) that `--set`/`--set-string` or an
  operator's own `chart/values.yaml` is free to override. Either way,
  `chart/values.yaml` is expected to simply never declare `image.tag` or
  `chart.version` itself, so correctness doesn't depend on which side of
  the `yq` expression wins.
- The assembled chart directory is also `helm package`d into
  `$out/packaged`.

### `manager.yaml`

Shared across every operator, templated by Helm at install time (not by
Nix at build time):

- `ServiceAccount` named `{{ .Chart.Name }}`.
- `ClusterRoleBinding` named `{{ .Chart.Name }}-manager-rolebinding`,
  bound to `ClusterRole` `{{ .Chart.Name }}` — must match the
  `roleName=<name>` passed to `controller-gen` in `mk-operator.nix`, even
  though the role manifest itself lives in a different generated file.
- `Deployment` named `{{ .Chart.Name }}-controller-manager`, `replicas:
  1`, container image
  `"{{ .Values.image.repository | default .Chart.Name }}:{{ .Values.image.tag }}"`,
  `imagePullPolicy: {{ .Values.image.pullPolicy | default "IfNotPresent" }}`,
  resources `requests: {cpu: 10m, memory: 64Mi}` /
  `limits: {memory: 256Mi}`. `image.repository` is optional and defaults
  to the chart name; `image.tag` is the Nix-generated default described
  above (overridable); `chart.version` (used in `Chart.yaml`) is always
  Nix-generated. See "Local dev loop" in [README.md](README.md) for how
  `operator-reconcile` overrides these for its own use.
- Optional `args`/`env` on the manager container, driven by
  `.Values.manager.args` (a plain string list, e.g.
  `["--foo=bar"]`) and `.Values.manager.env` (a list of
  `{name, value}`/`{name, valueFrom}` objects, the standard `corev1.EnvVar`
  shape) — each rendered with `{{- with ... }}`/`toYaml`/`nindent 12` only
  when the corresponding values key is set, so an operator that declares
  neither (every operator except `miura`, today) gets an unchanged
  `Deployment` with no `args`/`env` keys at all. This is the hook an
  operator uses to pass operator-wide flags/config into its manager
  binary without needing its own copy of the Deployment template — see
  `operators/miura/chart/values.yaml` for a real example (one
  `--flag=value` entry in `manager.args` per generic `internal/config`
  flag; the environment-specific ones live in per-cluster
  `configuration-data`, see "GitOps installation" below) and
  `operators/miura/IMPLEMENTERS.md` "Operator-wide flags" for the
  corresponding Go-side flag parsing.

- All names are static (not release-name-prefixed) — an accepted
  trade-off since each operator chart is expected to be installed once
  per cluster. Installing the same chart twice under different release
  names in one cluster will collide on these names.

### GitOps installation

`miura` is installed by ArgoCD from the chart this flake publishes, so the
chain is: merge → `prepare-release.yml` bumps `VERSION` → `miura-v<version>`
tag → `release-versioned-package.yml` pushes image + chart to
`oci://ghcr.io/aidanhilt/miura` → `master-stack` syncs the pinned chart
version. Consequences worth knowing before touching this operator's chart:

- **The consuming entry is in `kubernetes/helm-charts/k8s-resources/master-stack/values.yaml`**
  (`miura:`, `repo: oci://ghcr.io/aidanhilt`, `chart: miura`, a pinned
  `version`, `destinationNamespace: miura`, `syncWave: "6"`), next to a
  top-level `miura-funcrepo:` entry carrying `groupName: miura` — so
  `miura.enabled: true` on a cluster brings the operator and the
  `FunctionRepository` over this repo's `functions/` tree up together. See
  [kubernetes/helm-charts/IMPLEMENTERS.md](../../helm-charts/IMPLEMENTERS.md),
  "Grouped apps and sync waves: the miura pair" for the wave rationale
  (`miura` 6, `miura-funcrepo` 7, `hashi-vault` 8).
- **`chart/values.yaml` is the GENERIC baseline only.** It carries the
  stack-structural wiring (Knative serving instance names, the dedicated
  function gateway and its selector, images, scale/history limits) and
  placeholder infrastructure defaults (registry, push secret). It must not
  carry anything that identifies an environment: no `--default-domain`, no
  `--default-jwt-issuer`/`--default-jwt-jwks-uri`. Left empty, the first
  means "no domain configured" and every Function ingress stays
  cluster-local, and the second means an `auth.mode: Jwt` Function has to
  supply its own pair.
- **Environment-specific args live in `configuration-data/<cluster>/miura.yaml`.**
  ArgoCD merges value files but REPLACES lists, so such a file restates the
  whole `manager.args` list (generic flags verbatim plus that environment's
  domain and IdP pair) and also restates `image.repository`, because
  `master-stack`'s template skips an app's `defaultValues` once its
  `configuration.enabled` is true. Adding a generic flag to
  `chart/values.yaml` therefore means adding it to every environment file too;
  `staging-cluster` is the only environment enabled today.
- **Namespace `miura`, not `miura-dev`.** The GitOps install owns `miura`;
  `miura-dev` remains the local dev loop's scratch namespace
  (`operator-reconcile`, and the `test/api` collection's committed values).
  Nothing operator-side names its own namespace — `manager.yaml`'s
  ServiceAccount/ClusterRole are chart-name-based — so the two coexist.
- **The build push credential comes from Vault, not from this flake.**
  `vault-config` (`kubernetes/helm-charts/k8s-resources/vault-config`) renders
  a `VaultAuth`/`VaultStaticSecret` into namespace `miura` that syncs a
  `dockerconfigjson` into `miura-config-secret`, which is exactly the operator's
  `--default-push-secret`. The Vault side (mount, KV entry, k8s auth role) is
  provisioned by `nix/terraform/modules/vault` from that same values file, which
  expects `miura_username`/`miura_password` (GHCR username + PAT) as terragrunt
  inputs. GHCR packages are public, so that credential matters for *pushing*
  built function images, not for pulling them.
- **Sequencing on a fresh environment:** the pinned chart version and the image
  it references only exist once a release has been cut, so an environment that
  enables `miura` before that stays `OutOfSync` — expected, not a regression.

## Release flow

Publishing is cocogitto-driven, and shares one pipeline with
`nix/custom-images`: one `cog.toml`, one bump flow, one release PR. The flake
itself deploys nothing — publishing an operator's image and chart is the end of
its line (no `helm upgrade`). Consumption is ArgoCD's job and lives in the
`kubernetes/` tree, not here: see "GitOps installation" above for how
`master-stack` installs the published miura chart.

1. **The version lives in `operators/<name>/VERSION`** — one bare semver
   literal (`0.1.0`), nothing else. It is the single source of truth:
   `nix/mk-operator.nix` reads it for the chart `version`/`appVersion`, the
   image tag and the OCI chart tag, so bumping that one line moves every
   artefact together. A missing or non-semver `VERSION` is a hard error in
   `sync-cog-packages`, not a silent fallback.
2. **`sync-cog-packages` registers the operator** (`nix/scripts`). Its
   second discovery root is this flake's `operators/` directory; anything
   with a `go.mod` is an operator, so there is no separate registration
   step. It writes a `[packages.<name>]` table into `cog.toml`'s generated
   section with `path`, `changelog_path` (`<dir>/CHANGELOG.md`),
   `tag_prefix = "<name>-"` and a bump hook that rewrites the `VERSION`
   line. Operator names share one namespace with the image packages under
   `nix/custom-images/images`, and a collision is a hard error — the name
   becomes a cocogitto package key and a `<name>-v<version>` tag.
3. **`prepare-release.yml`** (`.github/workflows`) runs on pushes onto
   `main` touching `kubernetes/operators/**`. It syncs `cog.toml` for both
   roots, then either `cog bump --auto` (scoped to packages with qualifying
   conventional commits) or, when **shared** operators scaffolding changed
   (`flake.nix`, `flake.lock`, `nix/mk-operator.nix`, `nix/templates/**`),
   a force patch-bump of every operator package in this root. That split is
   deliberate: a shared-builder change has no per-package commit scope, so
   it is treated as an unconditional patch release across the fleet, while
   a change to one operator's own source stays scoped to that operator. The
   image packages under `nix/custom-images/images` are force-bumped only by
   their own flake's files, never by ours.
4. **The bump produces a `<name>-v<version>` tag** (`miura-v0.1.0`), which
   triggers `release-versioned-package.yml`. That workflow resolves which
   flake owns the package by probing `packages.x86_64-linux.<pkg>.imageName`
   in each, then for an operator:
   - pushes `packages.x86_64-linux.<name>-image-amd64` and
     `.-image-arm64` via their own `copyToRegistry` attributes — both from
     one x86_64 runner, since the images are cross-compiled;
   - folds those two platform manifests into the arch-less `<version>`
     multi-arch index (and tags it `latest`) with `crane index append`,
     refusing to publish if the two per-arch tags disagree on the base
     version;
   - builds `<name>-chart`, checks its synthesised `version` matches the
     tag, and `helm push`es the packaged tgz to
     `oci://ghcr.io/aidanhilt/<name>`;
   - cuts a GitHub Release from the changelog excerpt for that package.

So a released operator publishes:

| Artefact | Where |
| --- | --- |
| image, amd64 manifest | `ghcr.io/aidanhilt/<name>:<version>-x86_64-linux` |
| image, arm64 manifest | `ghcr.io/aidanhilt/<name>:<version>-aarch64-linux` |
| image, multi-arch index | `ghcr.io/aidanhilt/<name>:<version>` and `:latest` |
| Helm chart | `oci://ghcr.io/aidanhilt/<name>`, chart version `<version>` |
| git tag / GitHub Release | `<name>-v<version>` |

In PR release mode (`RELEASE_MODE=pr`) the bump lands on a `release/auto`
branch first and `release-container-pr-merged.yml` pushes the tags once that
PR merges, so the tag-triggered workflow can never fire before `main` has
the commit.

## Checks

`flake.nix` exposes `checks.<system>` for all four systems — `x86_64-linux`,
`aarch64-linux`, `x86_64-darwin`, `aarch64-darwin` — and it is ONE tier:
every system gets the same attribute set, `perOperatorChecks // { statix;
agent-validate; }`:

- `<name>-vet` — one `go vet ./...` check per discovered operator
  (`operators.<name>.vet`, defined in `nix/mk-operator.nix` section
  "3b. go vet"). It is generated from the same operator list as the packages,
  so a new operator directory is vetted with no change to `flake.nix` or
  `nix/mk-operator.nix`. It follows the `crds`/`rbac` recipe exactly: a plain
  `stdenv.mkDerivation` that copies `binary.goModules` into `./vendor`, sets
  `GOFLAGS=-mod=vendor`, `GOPROXY=off`, and `HOME`/`GOCACHE` under `$TMPDIR`,
  runs `controller-gen object paths=./api/...` (required *first* — the api
  types only type-check once their generated `DeepCopyObject` methods exist,
  and vet loads the whole package graph), and then `go vet ./...`. Its `$out`
  is an empty marker directory: it exists only to fail when an operator does
  not vet cleanly.
- `statix` — `statix check .` over the whole flake source tree, not just the
  files a change touches. Every `.nix` file here is standalone and
  parseable (there are no `templates/`-style placeholders, unlike
  `nix/mono-flake`), so this fixture deliberately has no `--ignore`.
- `agent-validate` — the aggregate. An empty-output marker `runCommand`
  named `aggregate-check` whose `buildInputs` are every per-operator package
  (`binary`, `crds`, `rbac`, `chart`), every per-operator `<name>-vet` check,
  the `operator-images` `linkFarm` (all three images per operator), the
  `statix` fixture and the `operator-publish-interface` fixture — so
  `nix build .#checks.<system>.agent-validate` really builds the operators,
  not just evaluates them. `default` (the image+chart `linkFarm`) is
  deliberately not a build input: it only links outputs already covered.

  The `operator-publish-interface` fixture exists because the release workflow
  consumes attributes the rest of the flake never touches
  (`imageName`/`imageTag`/`copyToRegistry` on the image packages, see "Release
  flow" below). It forces those to evaluate and builds the two
  `copyToRegistry` wrapper scripts — pushing nothing — so breaking the
  publishing interface fails here instead of only at release time.

  The images go in behind a `linkFarm` rather than directly because
  `nix2container.buildImage`'s output is a bare `image-<name>.json` **file**,
  and stdenv treats any build input that is a regular file as a setup hook
  (`generic/setup.sh`: `if [ -f "$pkg" ]; then source "$pkg"`). Feeding that
  JSON in directly makes bash try to execute it and the aggregate fails
  before it proves anything; the `linkFarm` gives stdenv the
  directory-shaped output it expects without dropping the image builds out
  of the check.

The ATTRIBUTE name is fixed by `agent-validate`'s flake contract and must
stay `agent-validate`; the derivation it points at is deliberately named
`aggregate-check` so it is never confused with the `agent-validate` **script**
package from the `nix/scripts` flake (the same convention as
`nix/mono-flake`, `nix/scripts`, and `nix/agentic-ai-stack`). This aggregate
is what replaces the legacy per-file lint/build checks for any change at or
below this flake's root — `agent-validate` still runs its FORMAT phase
(nixfmt) over those files, but skips the per-file `LINT`/`BUILD_TEST` runs.

Because the aggregate really builds every operator package, it needs
`operators/<name>/go.sum` and `vendor-hash.nix` to be correct and in sync
(see "`vendor-hash.nix` handling" above) — a stale vendor hash fails the
whole check.

`checks.<system>.agent-validate` is the attribute `agent-validate` preflights
for every flake it touches, and its absence there is exit 24 — which is why
the same attribute is emitted on all four systems rather than only where the
operator packages used to be buildable.

That one tier can cover a Mac at all is the cross-compilation result
described in "Image" above: `image-amd64`/`image-arm64` are produced by the
Go toolchain itself (`GOOS=linux` plus a forced `GOARCH`, on top of an
already CGO-free build), so they have the same value on a darwin host as on
a Linux one and nothing in the aggregate is Linux-*host*-only any more. There
is consequently no darwin-specific stand-in, no second `eachSystem` block,
and no `recursiveUpdate` precedence question: a Mac really does build the
images it validates, instead of only running statix.

`<name>-vet` is the one check whose content is platform-dependent — it is a
host-native `go vet ./...`, so on a Mac it vets darwin builds of the module.
That is the point: vet checks the operator's Go source, not the image, and
the per-architecture image packages in the aggregate are what cover the Linux
cross-build.

Building *another* system's checks from a Mac (e.g. `nix build
.#checks.aarch64-linux.agent-validate`) still needs a builder for that
system. The four systems are equivalent in what they expose, not in where
they can be realised.

## Making changes

- **Add an operator**: see "Adding a new operator" in
  [README.md](README.md) — no change to `flake.nix` or
  `nix/mk-operator.nix` is needed. The new operator is automatically covered
  by `checks.<system>.<name>-vet` and by the `agent-validate` aggregate (see
  "Checks" above).
- **Change shared chart scaffolding** (ServiceAccount/RBAC
  binding/Deployment shape, resource requests, CRD/RBAC generation
  paths, `Chart.yaml` synthesis, the values merge rule): edit
  `nix/mk-operator.nix` and/or `nix/templates/manager.yaml` — these
  apply to every operator at once.
- **Change one operator's behavior**: edit inside
  `operators/<name>/` (Go source, `api/`/`internal/controller/`
  markers, optional `chart/`) — `flake.nix`/`mk-operator.nix` don't need
  to change.

## API test collection

`operators/miura/test/api/` is a [Bruno](https://www.usebruno.com)
collection with one request per valid `Function` fixture in
`operators/miura/test/fixtures/valid/`. It is a sibling of `fixtures/` on
purpose: `operator-test-reconcile` (`nix/scripts`) `kubectl apply`s every
regular file under `fixtures/valid/`, so a `.bru` file in there would be
applied as YAML and break the loop.

- **Funcrepo fixture.** `fixtures/valid/` also contains a
  `FunctionRepository` fixture (`funcrepo.yaml`, scanning the monorepo-root
  `functions/` layout), so a live run additionally generates/reconciles its
  managed Functions in the target namespace.
- **Manual import only.** Nothing in this repository configures the Bruno
  GUI — open the directory as a collection. The CLI (`bru`, from
  `pkgs.bruno-cli`, installed by the `personal-development` role) runs it
  headless with `bru run --env <name>` from that directory; no CI job calls
  it and none is in scope here.
- **Parameterization contract.** No request file carries a host, path or
  credential: every value is a variable, and every environment file under
  `api/environments/` declares exactly the same variable set — `baseUrl`,
  `internalUrl`, `authentikUrl`, the eight tokens, plus a
  `hostHeader<Fixture>`/`functionPath<Fixture>` pair per fixture.
  `authentikUrl` is the environment's Authentik base URL: no request sends it, it
  is what token minting targets. `internalUrl` is the base URL for the
  cluster-local requests (`schedule`, `events`, `events-and-schedule`,
  `events-sink`, `cron-sink`, whose Knative `Service`s are
  `Visibility: ClusterLocal` and have no external `VirtualService`); empty means
  `bruno-matrix` provisions it with a
  `socat` + `kubectl exec` forward to the `knative-local-gateway`'s pod endpoint,
  which it starts, injects and trap-kills (mechanism: that script's README, "The
  cluster-local fixtures"), and a set value means the user manages that hop
  themselves. The tokens are one per JWT claim variant — the `http-jwt` quartet
  (`authToken`, `authTokenNoScope`, `authTokenNoGroups`,
  `authTokenWrongAudience`) and the same four for the funcrepo-generated
  `jwt-hello` — so the whole collection passes in a single run. Adding an
  environment means copying an env
  file and changing *values only*; request files are never edited to retarget.
  Committed env files hold empty placeholders — real values go in an ignored
  `*-private.bru` or the GUI's own environment.
- **Fixture move.** The former `test/fixtures/valid-but-heavy/` directory
  (the four heavier valid fixtures: `events`, `events-and-schedule`,
  `http-jwt`, `schedule`) is gone; those files now sit beside
  `minimal.yaml` in `test/fixtures/valid/`, so all five valid fixtures are
  reconciled. Nothing referenced the old path.
- **Token minting.** `authentik-test-token` (`nix/scripts`) mints a fixture
  token from the OAuth2 client credentials the `miura-auth` Terraform module
  writes to the `miura-auth` Vault mount (one KV entry per fixture audience,
  read by `--entry`), so the collection itself stays credential-free. Which
  scopes each of the tokens needs is in
  `operators/miura/test/api/README.md`, which is the authoritative contract;
  `operators/miura/IMPLEMENTERS.md` covers how the fixtures are routed.
  `bruno-matrix` (`nix/scripts`) wraps all eight mints plus the `bru run` that
  consumes them into one command. The mint path is unchanged by the mint gate
  `miura-auth` now emits: each audience's application carries a policy binding
  that Authentik evaluates on the `client_credentials` request itself (a
  rejected caller gets `invalid_grant` at issuance rather than a token), and
  layout-declared audiences (`jwt-hello-fixture` included) are derived from the
  funcrepo manifests instead of a hand-written list, while audiences with no
  manifest (`http-jwt-fixture`, `http-jwt-wrong`) stay hand-listed. Under the
  module's default (fail-open) an audience with no effective mint groups is
  bound by nothing and mints exactly as before — which the wrong-audience
  `401` fixture depends on.

## Gotchas

- **`VERSION` is required, not optional, once an operator exists.**
  `sync-cog-packages` hard-errors when a directory with a `go.mod` has no
  `VERSION` file, or one that isn't a bare semver literal — the flake itself
  would quietly fall back to the tree's revision, but then the released
  version would be a commit hash rather than something cocogitto can bump.
  Only the literal matters: no interpolation, no `v` prefix.
- **`zz_generated.deepcopy.go` is generated at build time, not
  committed.** `nix/mk-operator.nix`'s `binary` derivation runs
  `controller-gen object paths=./api/...` in a `preBuild` hook before
  `buildGoModule` compiles the module, and `operators/miura/.gitignore`
  excludes the generated file from the source tree. A plain `go
  build`/`go vet` run outside that Nix build will fail to compile
  `api/v1alpha1` until you generate it yourself.
- **`go.sum` + `vendor-hash.nix` together are what make a build
  hermetic.** Both are real for `operators/miura/` today (populated
  `go.sum`, an actual `sha256-...` in `vendor-hash.nix`), so
  `buildGoModule`'s `goModules` fixed-output derivation pins the whole
  dependency set and `binary`, `crds`, `rbac` and `<name>-vet` all build
  from that vendored tree with `GOPROXY=off` — the only step that can
  touch the network is `goModules` itself, and only on a cold
  store/cache. Bumping a dependency means refreshing `go.sum`
  (`go mod tidy` with network access) and re-pinning `vendorHash` (see
  "`vendor-hash.nix` handling" above); a wrong hash fails that FOD
  first, so `crds`/`rbac`/`<name>-vet` — and the `agent-validate`
  aggregate, see "Checks" above — never run at all.
- **Missing RBAC markers produce a silently incomplete role.** See "CRD
  + RBAC generation" above — there is no Nix-level check that every
  resource a reconciler touches has a corresponding
  `+kubebuilder:rbac` marker. Miura's own build path is the one place
  where a grant is *not* a marker: the build Pod's namespaced `Role`
  (`create` on `configmaps`, `get` on `jobs`) is written by
  `internal/controller/build.go`'s `buildResultWriterRules`, because it
  binds to a Pod's ServiceAccount rather than the operator's
  `ClusterRole`. The operator-side markers for `configmaps`,
  `serviceaccounts`, `roles` and `rolebindings` are in `build.go`
  alongside it.
- **Static resource names mean one install per cluster.** See
  "`manager.yaml`" above — the chart was not designed for multiple
  concurrent releases of the same operator in one cluster.
- **No leader election, metrics, or health-check wiring.**
  `operators/miura/cmd/main.go`'s `ctrl.NewManager(...)` call passes only
  `Scheme`; no `LeaderElection`, `Metrics`, or `HealthProbeBindAddress`
  options are set, so none of controller-runtime's defaults for those
  are overridden or enabled beyond whatever controller-runtime does out
  of the box.

## Areas for improvement

- **No `helm lint`/`helm template` flake `checks`, and no CI
  integration.** The `checks.<system>` aggregate covers the Go side (operator
  package builds plus `go vet`) and statix, but nothing lints or templates
  the assembled charts; validating a chart still means building it and
  inspecting it by hand.
- **The published chart's `image.repository` default is still the bare chart
  name.** `nix/templates/manager.yaml` renders
  `{{ .Values.image.repository | default .Chart.Name }}`, and `image.tag`
  defaults to the released `<version>` — but the image now lives at
  `ghcr.io/aidanhilt/<name>`, so installing the published chart still needs
  an explicit `image.repository`. Left alone here because it is a deployment
  concern, not a publishing one; the GitOps install supplies it from
  `master-stack` (the `miura` entry's `defaultValues`, and, for an environment
  with `configuration.enabled`, its own `configuration-data/<cluster>/miura.yaml`
  — see "GitOps installation" above), and every other consumer has to do the
  same. Moving that value into `chart/values.yaml` would be the real fix, but
  it would hardcode this repository's registry into a generic operator chart.
- **Much of the `Function` spec is accepted by the API but not
  reconciled.** The HTTP serving path is implemented in both auth modes
  (see "Overview" above) and `triggers.events`/`triggers.schedules` are
  delivered as one Knative `Trigger`/`PingSource` per entry;
  `source.secretRef` (private repos) is ignored — for user-authored
  `Function`s and for `FunctionRepository`-generated ones alike: the
  funcrepo's listing Job has no credential wiring either. Worth
  knowing before relying on `miura` as a fully functioning operator — see
  `operators/miura/IMPLEMENTERS.md` "Scope of this round".
