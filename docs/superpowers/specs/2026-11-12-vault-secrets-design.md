# Secrets in HashiCorp Vault (server overlays)

Date: 2026-11-12. Status: built and rehearsed on a throwaway k3d cluster; not yet on the server (it lands with the cutover, k3s/README.md
"Cutover from compose"). Revised 2026-12-26: the web page and the login `owner`, a `seed` that never overwrites, Vault in the nightly backup
(decisions 6, 9, 10 and 11).

## Why

Until now the stack's secrets lived in plain `.env*` files on the deploy host, turned into Kubernetes Secrets by
`k3s/scripts/env-to-secrets.sh`. There was no single store, no audit trail and no rotation path short of editing a file and re-running the
script. The owner asked for HashiCorp Vault and left the design choices to us ("use sensible defaults"). The choices below are ours, marked
as such so they can be revisited.

## Decisions

1. **Self-hosted Vault in the cluster, one node** (`k3s/components/vault`): Raft storage on a 1Gi claim, TLS from the stack's own CA
   (`Certificate vault` -> `tls-vault`, issuer `oj-ca`), image pinned to an exact release. Our call: a single VPS has no second node and no
   cloud KMS; HCP Vault would add an outside dependency and cost.
2. **The Vault Secrets Operator writes the same Secrets** (`k3s/platform/vault-secrets-operator.yaml`, chart pinned): one
   `VaultStaticSecret` per Secret of `secret_map.py`, same name, same keys (`excludeRaw: true`, so no `_raw` key), `overwrite: true` so it
   takes over a Secret `env-to-secrets.sh` made. Our call: no workload, no service code and no sibling repo changes. The alternatives (the
   Vault Agent injector, Spring Cloud Vault in four Java services plus the Go server) change every consumer.
3. **Server overlays only.** `overlays/vps` adds the component, and `vps-stage1` inherits it. `base` and `overlays/local` (k3d, CI) keep
   `env-to-secrets.sh`. Compose keeps its `.env` files. Our call: CI and every k3s test depend on the script, and compose is being retired.
4. **One table.** `k3s/scripts/secret_map.py` holds the Secret -> `.env` keys mapping that was inside `env-to-secrets.sh`; that script,
   `vault.sh seed` and `gen_vault.py` all read it. `tests/k3s-vault.test.sh` checks that the generated `secrets.yaml` matches it, and that
   `seed --dry-run` lists the same names and keys as `env-to-secrets.sh --dry-run`.
5. **Manual Shamir unseal, three of five shares**, held by the owner offline. The root token is revoked after setup and regenerated with
   `vault operator generate-root` when needed. Our call: auto-unseal needs a cloud KMS or a second Vault. The cost is that Vault is sealed
   after every restart of `vault-0`. While it is sealed, existing Secrets and running pods are unaffected; only changes wait.
6. **Least privilege.** The operator logs in with Kubernetes auth (role `vso`, ServiceAccount `vso` of `oj`, audience `vault`) and its policy is
   `read` on `kv/data/*`, nothing else. The nightly backup logs in the same way (role `backup`, ServiceAccount `vault-backup`, a token only its
   `vault` container mounts) and may only take a Raft snapshot. Vault's own ServiceAccount has `system:auth-delegator` (TokenReview) only.
   NetworkPolicy `allow-to-vault` admits the operator's namespace and the backup pod on 8200; default-deny covers the rest. The audit device writes to Vault's stdout.
7. **Restart on rotation.** Each `VaultStaticSecret` lists, as `rolloutRestartTargets`, exactly the Deployments that read its Secret
   (`RESTART` in `gen_vault.py`; the test derives the readers from the rendered overlay). StatefulSets are never restarted: a changed
   `POSTGRES_PASSWORD` or `MINIO_ROOT_PASSWORD` in the environment does not change the stored password. `vps-stage1` patches the judge
   pods out of the targets because it has no judge pods.
8. **The token and the values never go on a command line.** `vault.sh` runs the Vault CLI through `kubectl exec`, sending the token as the
   first stdin line and each Secret as JSON after it. `init` prints the shares once and writes them nowhere.
9. **Vault is the source after the seed.** `seed` writes with `cas=0`, so it adds the secrets Vault does not have and never changes one it has: a
   value changed in Vault needs no copy in `.env`. (Until 2026-12-26 `seed` rewrote everything and `.env*` was the only backup.)
10. **The owner changes secrets on Vault's web page**, reached by `kubectl port-forward`, never through Traefik: whoever can open it already holds
   the cluster's kubeconfig, and nothing new faces the internet. The login `owner` (userpass, set by `vault.sh owner`) may read, update and patch
   `kv/`, list it and change its own password. No create or delete: the set of Secrets is `secret_map.py`'s, and a deleted one would leave
   its Secret stale without a word.
11. **Vault is in the nightly backup** as a Raft snapshot, taken by a step the component adds to the CronJob, so the base and `overlays/local`, which
   have no Vault, stay as they are. Vault is sealed after a restart until a person unseals it, and that must not cost the databases their backup:
   the step records its failure, restic saves the rest, and the Job then ends with exit 4 so `BackupFailed` fires. The drill checks the
   snapshot's checksums; opening it takes the key shares, which no pod has.

## Not in scope (v1)

- TLS keys: cert-manager keeps issuing `tls-*`, `oj-ca` and `edge-tls`.
- Dynamic database credentials (Vault's database engine).
- The GitHub Actions secrets (`DOCKERHUB_TOKEN`).
- Compose and `overlays/local`, which keep `.env` and `env-to-secrets.sh` (decision 3).
- Encryption at rest of Secrets in etcd (K3s `--secrets-encryption`); Vault does not provide it, since the operator writes ordinary Secrets.

## Failure behaviour (rehearsed on k3d unless noted)

| Situation | What happens |
|---|---|
| Vault sealed (restart, reboot) | `vault-0` is 0/1; the Secrets stay; running pods continue; `seed` stops at the first Secret with "Vault is sealed" and writes none after it |
| A Secret's path missing in Vault (not rehearsed) | The operator does not create it; the pods that need it wait, as they wait today when `env-to-secrets.sh` has not run (rehearsed: pods waiting until `seed` ran) |
| `seed` over a secret Vault has | Vault refuses the write (`cas=0`); `seed` prints "kept" and goes on (rehearsed) |
| Vault sealed or down at 03:00 | The databases and the bucket are saved, the Job fails after a minute of retries, `BackupFailed` fires (rehearsed) |
| Server lost | A new Vault, `vault.sh restore vault.snap`, unseal with the old shares: 13 secrets, the roles and `owner` are back (rehearsed) |
| `seed` without `VAULT_TOKEN` | Stops before any call and names the variable |
| `.env` file or required key missing | `seed` and `env-to-secrets.sh` stop with the same message (shared `secret_map.py`) |
| Another pod of `oj` connects to Vault | Refused by the network policy (rehearsed: a pod in `oj` blocked, a pod in the operator's namespace reached) |
| Value changed in Vault | Secret rewritten within `refreshAfter` (60s); its Deployments restarted (rehearsed: about 15s) |
| Long value (2.3 KB base64 JWT key) | Reaches Vault and the Secret unaltered (rehearsed; also in the test) |
