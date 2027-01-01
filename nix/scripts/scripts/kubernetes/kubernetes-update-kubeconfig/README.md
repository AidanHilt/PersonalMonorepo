# kubernetes-update-kubeconfig

Encrypt a local kubeconfig to `nix/mono-flake/secrets/kubeconfig.age`, which the
mono-flake decrypts on every host that imports
`modules/roles/universal/kubernetes-admin.nix`, and hand it to `sync-kubeconfig`
so the host's `~/.kube/config` carries it.

It replaces the `update-kubeconfig` bash string that used to live inside that
module. That string said it stripped `current-context` and did not, ran
`nix-commit --no-push` and `update` unconditionally, and wrote the ciphertext
with a plain shell redirect, so a failing `age` truncated the file it was
replacing.

## Usage

```sh
# Encrypt $KUBECONFIG (or ~/.kube/config when unset) to secrets/kubeconfig.age
kubernetes-update-kubeconfig

# Encrypt only, and never run update
kubernetes-update-kubeconfig --no-update

# Encrypt some other local kubeconfig
KUBECONFIG=/etc/rancher/rke2/rke2.yaml kubernetes-update-kubeconfig
```

Environment:

- `KUBECONFIG` — the local kubeconfig to encrypt. Defaults to
  `~/.kube/config`. It must name **one** file: a `:`-separated list is
  rejected rather than guessing which of them to encrypt.
- `PERSONAL_MONOREPO_LOCATION` — root of this repository; the destination is
  `$PERSONAL_MONOREPO_LOCATION/nix/mono-flake/secrets/kubeconfig.age`.

Flags:

- `--no-update` — skip the post-encryption question and never run `update`.
- `-h, --help` — usage, including the two defaults above.

## What it does

1. Reads `secrets.nix` with `nix eval --json` and takes the `publicKeys` of its
   `"kubeconfig.age"` entry. Those are the recipients; no other entry is read.
   An entry with no keys is a hard error, not an empty encryption.
2. Strips `current-context` from the kubeconfig with `yq` and pipes the result
   straight into `age`. No plaintext copy is written to disk and the plaintext
   is never printed; the source kubeconfig is only read.
3. Writes the ciphertext to a temporary file in `secrets/` and renames it over
   `kubeconfig.age` only after `age` and the strip both succeeded. A failure
   anywhere leaves the previous ciphertext untouched, and every temporary file
   is removed on the way out.
4. Asks `Run update now? [y/N]` and runs `update` only on an explicit `y`/`yes`.
   No answer (EOF, or a non-interactive stdin) is a no. A `y` with no `update` on
   `PATH` is reported as an error rather than silently skipped.

Nothing is committed. The ciphertext is a normal repository file: commit it and
rebuild the hosts yourself, which is what makes the new context reach them.

## Limits

- `yq` re-serializes the kubeconfig, so the stored file is semantically the
  input rather than byte-for-byte it: comments and quoting style can change,
  every cluster, context, user and extension survives.
- One kubeconfig per run. Merging several contexts into one file is a `kubecm`
  concern, not this command's.

## Wiring

This leaf is **not yet installed anywhere**. Moving the mono-flake module over
to it is separate work: add
`inputs.scripts.packages.${pkgs.system}.kubernetes-update-kubeconfig` to
`environment.systemPackages` in
`nix/mono-flake/modules/roles/universal/kubernetes-admin.nix`, drop that
module's embedded `update-kubeconfig`, and bump the `scripts` input pin (a pin
predating this leaf evaluates clean and fails only on a real host build).

## Tests

`test.sh` runs the assembled script against a throwaway monorepo tree and
kubeconfig. `nix` and `age` cannot run in a build sandbox, so the harness runs
the build-time stub variant (`flake.nix`'s
`kubernetesUpdateKubeconfigHarnessStubs`, selected by `harnessStubsFor`) and
drives them through `FAKE_NIX_JSON`/`FAKE_NIX_STATUS`/`FAKE_AGE_STATUS`; the
`age` stub echoes its stdin, so the produced "ciphertext" is the stripped
kubeconfig and is asserted on with the real `yq`. It covers the strip, recipient
extraction, a failed encryption preserving the existing ciphertext, temporary
file cleanup, the update question answered yes/no/unanswered, `--no-update`, a
missing `update`, ambiguous and missing inputs, and `--help`:

```sh
nix build .#checks.<system>.kubernetes-update-kubeconfig-test
```
