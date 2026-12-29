# custom-images-build

Builds one `nix/custom-images` image for both `x86_64-linux` and
`aarch64-linux` from the current checkout and publishes the pair as a
single multi-arch image under the current Git branch name.

It exists for manual, pre-release iteration: "put *this* working tree on the
registry under a name I can point a staging deployment at". It deliberately
does not participate in the release flow — [the GitHub
workflows](../../../../.github/workflows) own the versioned release tags,
`latest`, the GitHub Releases and the git tags.

```sh
custom-images-build it-tools            # build, publish, report
custom-images-build --dry-run it-tools  # report the refs, touch nothing
```

## What it does

1. Resolves the checkout (`git rev-parse --show-toplevel`), the branch
   (`git rev-parse --abbrev-ref HEAD`) and `HEAD`, and reports all three.
2. Sanitizes the branch name into a registry tag (see below) and refuses
   tags that could collide with a ref CI owns.
3. Builds `path:<checkout>/nix/custom-images#packages.<system>.<image>` for
   `x86_64-linux` and `aarch64-linux`.
4. Pushes each architecture to its own **staging** tag and reads it back
   from the registry with `crane`: the digest and the platform are taken
   from the registry, not from the push, and a wrong platform aborts the run.
5. Assembles a **fresh** index from the two digest-pinned manifests under a
   staging tag of its own, verifies that the index pins exactly those two
   digests with `linux/amd64` and `linux/arm64`, and only then copies that
   verified index onto the branch tag.
6. Reports the digests of everything it wrote.

A run that fails anywhere before step 5's final copy leaves the branch tag
exactly as it was: the index is assembled and verified under a staging ref,
so an incomplete set of architectures is never visible under the branch tag.
A failed second publish simply overwrites the tag with the new verified
index on the next successful run.

## The branch tag

Sanitization: lowercase, every character outside `[a-z0-9._-]` becomes `-`,
runs of `-` collapse to one, leading and trailing `-`, `.` and `_` are
trimmed, and the result is cut to 72 characters (leaving room for the
staging-tag suffixes inside the 128-character registry tag limit). So
`Feature/My_Thing` publishes as `:feature-my_thing`.

Consequences, all deliberate:

- **Collisions are accepted.** Two branches that sanitize to the same tag
  (`Feature/x` and `feature/x`, or two long branches sharing their first 72
  sanitized characters) publish to the same tag, last writer wins. No hash or
  run id is appended: the tag is meant to read as the branch.
- **The branch tag is mutable.** Every run republishes it, so anything
  consuming it has to pull fresh (`imagePullPolicy: Always`) and be
  restarted to pick up a new build. Never publish to it from a cluster that
  cannot do that.
- **Refused tags.** `latest`; anything shaped like a release version
  (`1.2.3`, `v1.2.3`) or the cocogitto tag form (`<name>-v1.2.3`); anything
  starting with `staging-` (this script's own staging namespace); and a
  branch name that sanitizes to nothing. A detached `HEAD` is refused as
  well — there is no branch name to tag with.
- **What is built is the working tree, not the commit.** The build uses a
  `path:` flake ref, so uncommitted and untracked changes are included and
  the image is not reproducible from `HEAD` alone. The run reports the
  `HEAD` sha and warns when the tree is dirty. (A `git+file:` ref would
  restrict the build to tracked files, but then a change under test could
  not be published without committing it first.)

## Requirements

- A checkout of this monorepo, on a branch (the image flake is evaluated as a
  local `path:` ref, so no fetch of the monorepo itself is involved).
- Builders for both Linux systems. On a Darwin host — e.g. Hyperion — this
  means a configured Linux remote builder: unlike the image's own
  `copyToRegistry` passthru, nothing here executes a Linux binary locally.
- Network access to `ghcr.io`, and a login for both tools it uses. One
  `crane auth login ghcr.io --password-stdin` is enough: `skopeo` reads the
  same docker config as its last-resort auth file. Never pass a secret on the
  command line or into this script — it reads no credentials itself.
- The `skopeo-nix2container` build for the host, used for the push. It is
  resolved as `github:nlewo/nix2container/<rev>`, where `<rev>` is read from
  `nix/custom-images/flake.lock`, so the push tool is pinned to exactly the
  revision the image flake builds with. Override it with
  `--nix2container-flake <flake-ref>` if that github fetch is undesirable (for
  example `path:<monorepo>/kubernetes/operators`, which exposes the same
  package).

Pushes go through skopeo's `nix:` transport, which reads the image straight
out of the Nix store, instead of `nix run .#<image>.copyToRegistry`: that
wrapper is built for the *image's* system, so on a Darwin host it would try
to execute a Linux binary.

## Staging refs are retained

Every run writes three refs besides the branch tag:

```
<registry>/<namespace>/<image>:staging-<branch-tag>-x86_64-linux-<nonce>
<registry>/<namespace>/<image>:staging-<branch-tag>-aarch64-linux-<nonce>
<registry>/<namespace>/<image>:staging-<branch-tag>-index-<nonce>
```

`<nonce>` is a UTC timestamp plus the pid plus a random number, so two runs —
including two concurrent runs, or two branches that collide on the branch
tag — never share a staging ref. They are printed at the end of every run and
are left in place on purpose: the script never calls `crane delete`, because
deleting a manifest by digest can invalidate *other* tags pointing at the
same manifest. They are cheap to leave (they only reference blobs and
manifests that are already there), and they are the audit trail for what a
given branch tag was assembled from. Prune them by hand in the registry UI if
that ever matters; never delete the digest that the current branch tag points
at.

## Pointing a deployment at a branch build

Set the consuming chart's image tag to the sanitized branch name and its pull
policy to `Always`, then restart the workload:

```sh
kubectl -n <namespace> set image deployment/<workload> \
  <container>=ghcr.io/aidanhilt/<image>:<branch-tag>
kubectl -n <namespace> patch deployment/<workload> -p \
  '{"spec":{"template":{"spec":{"containers":[{"name":"<container>","imagePullPolicy":"Always"}]}}}}'
kubectl -n <namespace> rollout restart deployment/<workload>
```

## Out of scope

The release tags, `latest`, the GitHub Release and the `<name>-v<version>` git
tag are `.github/workflows/release-versioned-package.yml`'s and
`release-pkg-versioned-images.yml`'s business. This script exists because
those only ever fire from a tag or from `main`, which is exactly what a
developer wanting to iterate does not have.
