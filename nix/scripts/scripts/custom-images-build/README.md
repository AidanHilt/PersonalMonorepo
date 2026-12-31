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
custom-images-build                     # pick an image first, then the above
custom-images-build --dry-run           # pick an image, report the refs
```

## Choosing the image

With no `IMAGE` argument the script offers the images under
`nix/custom-images/images` in an arrow-key picker: up and down move the
highlight (wrapping at both ends), Enter confirms. Only immediate
subdirectories holding **both** `default.nix` and `values.nix` are offered —
nothing is created and no subdirectory is traversed, so what the picker shows
is exactly what the image flake can build.

The picker needs an interactive terminal. Without one — a pipe, a CI job, a
cron entry — the run fails and names the images it found instead of guessing
one, and nothing is built, pushed or reported. `--help` and an explicit `IMAGE`
never prompt, so scripted use is unaffected.

## What it does

1. Takes the image from `IMAGE`, or picks it from the list above when the
   argument is omitted.
2. Resolves the checkout (`git rev-parse --show-toplevel`), the branch
   (`git rev-parse --abbrev-ref HEAD`) and `HEAD`, and reports all three.
3. Sanitizes the branch name into a registry tag (see below) and refuses
   tags that could collide with a ref CI owns.
4. Reads the push credential from KeePass and stages it in a private temporary
   directory (see "Credentials and permissions" above).
5. Builds `path:<checkout>/nix/custom-images#packages.<system>.<image>` for
   `x86_64-linux` and `aarch64-linux`.
6. Pushes each architecture to its own stable ref — `<branch-tag>-x86_64-linux`
   and `<branch-tag>-aarch64-linux` — and reads it back from the registry
   with `crane`: the digest and the platform are taken from the registry, not
   from the push, and a wrong platform aborts the run.
7. Assembles a fresh multi-arch index **directly at the branch tag** from the
   two digest-pinned manifests, then reads that index back and verifies it
   pins exactly those two digests with `linux/amd64` and `linux/arm64`.
8. Reports the digest of the index it published, and removes the credential.

## The refs

Every run writes the same three refs for its branch tag:

```
ghcr.io/aidanhilt/<image>:<branch-tag>                  # the multi-arch index
ghcr.io/aidanhilt/<image>:<branch-tag>-x86_64-linux
ghcr.io/aidanhilt/<image>:<branch-tag>-aarch64-linux
```

There is no staging prefix, no run nonce and no intermediate index tag: the
index is assembled at its final name, in one step, from the two
architecture digests. Consequences, all deliberate and accepted:

- **All three refs are mutable.** A second run on the same branch replaces
  the two images and the index. Anything consuming them has to pull fresh
  (`imagePullPolicy: Always`) and be restarted to pick a new build up.
- **Tags collide on purpose.** Two branches that sanitize to the same tag
  (`Feature/x` and `feature/x`, two long branches sharing their first 114
  sanitized characters, or a branch name reused after its branch was
  deleted) write the same refs, last writer wins.
- **Concurrent runs of one tag can interleave.** Nothing serialises runs, so
  two runs can leave the index pinning one run's `linux/amd64` image next to
  the other run's `linux/arm64` image. Re-run to converge; each run verifies
  only that the index pins the digests *it* pushed.
- **Nothing is ever deleted.** The script never calls `crane delete`: deleting
  a manifest by digest can invalidate other tags pointing at the same
  manifest. Superseded image manifests stay in the registry, still reachable
  through the digest the run reported.

## Failure behaviour

- A KeePass lookup that fails aborts before anything is built: the message names
  the entry and the field, and nothing is retrieved into a log line.
- A build or push failure aborts before any index is assembled, so the
  branch tag keeps whatever index it had. The per-architecture refs are not
  rolled back: an aborted run can leave one architecture updated and the
  other still holding its previous image.
- A push failure reports the failing tool's own output, and adds a credential
  hint only when that output reads like a registry refusal — see "Credentials
  and permissions". A local failure (a refused connection, a full disk) gets no
  such hint.
- A failure inside the index assembly may leave the branch tag unchanged, or
  replaced by an index the registry accepted partially — a failed network
  request cannot be rolled back. The run reads the tag back and verifies it,
  so a wrong index is reported rather than reported as success; re-run to
  publish a correct one.

## The branch tag

Sanitization: lowercase, every character outside `[a-z0-9._-]` becomes `-`,
runs of `-` collapse to one, leading and trailing `-`, `.` and `_` are
trimmed, and the result is cut to 114 characters (leaving room for the
`-aarch64-linux` suffix inside the 128-character registry tag limit). So
`Feature/My_Thing` publishes as `:feature-my_thing`.

Refused, because CI owns those refs: `latest`; anything shaped like a release
version (`1.2.3`, `v1.2.3`); the cocogitto tag form (`<name>-v1.2.3`); and a
branch name that sanitizes to nothing. A detached `HEAD` is refused as well —
there is no branch name to tag with. No versioned release tag and no `latest`
is ever written.

What is built is the working tree, not the commit: the build uses a `path:`
flake ref, so uncommitted and untracked changes are included and the image is
not reproducible from `HEAD` alone. The run reports the `HEAD` sha and warns
when the tree is dirty. (A `git+file:` ref would restrict the build to tracked
files, but then a change under test could not be published without committing
it first.)

## Credentials and permissions

Publishing logs in to `ghcr.io` with the **Username** and **Password** fields of
the KeePass entry `Server/Miura Dev Push Secret` (the same entry the staging
cluster's Miura push credentials come from), read with
[`keepass-retrieve-secret`](../keepass-retrieve-secret/README.md). Nothing is
asked for on the terminal.

The pair is written as a docker-style auth file into a directory `mktemp -d`
creates for the run (mode `0700`, file `0600`), and only that directory is used:
skopeo is given it as the `copy` subcommand's `--authfile`, crane as
`DOCKER_CONFIG`. `--authfile` is a `copy` option rather than a skopeo global
option, so the push is
`skopeo --insecure-policy copy --authfile <path> nix:<image> docker://<ref>`;
passing it before `copy` makes skopeo exit with `FATA unknown flag: --authfile`
before it reads anything. Your own
`~/.docker/config.json` is neither read nor written, so this run never changes
which registry you are logged into, and a `crane auth login` you did earlier is
left alone. An `EXIT` trap removes the directory, so it goes away on success,
on failure and on `Ctrl-C` alike. The password only ever travels over a pipe
into `base64` and from there into that file: never an argument list, never a log
line, never the Nix store.

**403 after a successful login.** A credential that authenticates can still be
refused, because authentication and authorisation are separate: writing an
image needs a token with the `write:packages` scope for that package, and a
token that can only read it gets `denied: permission_denied` / `403`. The run
reports the tool's own output verbatim, then adds a credential hint **only when
that output actually reads like a refusal** — a 403 (scope too narrow) or a 401
(pair rejected). A non-zero exit on its own proves nothing: a refused
connection or a full disk fails the same way, and saying "403" there would be a
lie. The hint names the KeePass entry to fix and never the credential. If the
entry holds a classic PAT, it needs `write:packages` (and `read:packages`); if
it holds a fine-grained token, it needs *Read and write* package permission for
`aidanhilt/<image>`.

`--dry-run`, `--help`, a failed image selection and invalid arguments read no
credential and authenticate nothing: `--dry-run` on a host with no KeePass
setup still works. Retrieval happens before the first build, so a KeePass
problem costs no build time, and it runs with its logging pinned below `DEBUG`
because `keepass-retrieve-secret` prints its `[DEBUG]` lines to stdout, where
they would otherwise join the captured value.

## Requirements

- A checkout of this monorepo, on a branch (the image flake is evaluated as a
  local `path:` ref, so no fetch of the monorepo itself is involved).
- Builders for both Linux systems. On a Darwin host — e.g. Hyperion — this
  means a configured Linux remote builder: unlike the image's own
  `copyToRegistry` passthru, nothing here executes a Linux binary locally.
- Network access to `ghcr.io`.
- `keepass-retrieve-secret` on `PATH`, with a reachable KeePass database (see
  [its README](../keepass-retrieve-secret/README.md) for the `KEEPASS_*`/
  `ATILS_CONFIG_DIRECTORY` prerequisites), and a `Server/Miura Dev Push Secret`
  entry whose Username/Password pair is a token that can push to this
  repository's packages — see "Credentials and permissions" above for the
  scopes that means.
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

## What the test harness covers

`custom-images-build-test` runs the built script against mocked `git`, `nix`,
`crane` and `keepass-retrieve-secret` (no Nix store, no registry, no KeePass
database, no network): both architectures built from one checkout and pushed to
the stable per-architecture refs, one index assembled directly at the branch tag
from exactly the two pushed digests, repeated runs on an existing tag replacing
it rather than appending, the refusals above, and the build, push, platform,
index-verification and branch-tag-unwritten failure paths. It also covers image
discovery and the prompt's refusal paths: an incomplete image directory and a
plain file in `images/` are never offered, the discovered names are listed in
order, and a run with no `IMAGE` and no terminal fails before anything is built
— including under `--dry-run` — as does a checkout with no image at all.

The credential path is covered through the mocks: the exact KeePass entry and
both field names, both architecture pushes being handed one auth file, the pair
decoding out of it, that file living in the run's own `TMPDIR` directory and
being removed again after success and after a failed build or push, the user's
`HOME/.docker/config.json` coming back byte-identical, and the password
appearing in neither the call log nor the output — including on a run with
`ATILS_LOG_LEVEL=DEBUG`, where the mock emits the debug line
`keepass-retrieve-secret` would. A run whose KeePass lookup fails is asserted to
build nothing, push nothing, contact no registry and leave no directory behind;
`--dry-run`, `--help` and the selection failures are asserted to retrieve
nothing at all.

The `nix` mock parses its `run` arguments as skopeo does — global options, then
the `copy` subcommand, then its options, then source and destination — so a
credential passed in the global position fails the harness the way the real
binary fails it (`FATA unknown flag: --authfile`). A refused push whose output
reads like a 403 or 401 is asserted to produce the credential hint, and one
that fails for a local reason (a refused connection) is asserted not to.

Not covered by it, and therefore unverified until someone tries it against a
real registry: any actual push or login, and `crane index append`'s behaviour
against a tag that already holds an index. The script assumes it writes a fresh
index for `-t <branch-tag>` (a replacement, not an append) and fails
verification if the tag ends up pinning anything other than the two digests it
just pushed. The interactive picker itself is unverified here too — a build
sandbox has no pty — though `arrow-select`'s own harness covers its key
decoding, highlight movement, rendering and failure paths without one.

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
