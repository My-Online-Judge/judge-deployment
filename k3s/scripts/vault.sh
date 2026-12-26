#!/usr/bin/env bash
# Vault on the server (k3s/components/vault): the steps a person runs, through `kubectl exec` into vault-0, so no Vault CLI is needed here.
#   k3s/scripts/vault.sh init               once: split the unseal key 3 of 5 and print the shares and the root token (kept nowhere else)
#   k3s/scripts/vault.sh configure          the audit log, the kv mount, the logins and the three roles: operator, backup, owner (idempotent)
#   k3s/scripts/vault.sh owner              set the password of the web login `owner`, who may read and change secrets (again to reset it)
#   k3s/scripts/vault.sh seed [--dry-run]   write the .env files into kv/<Secret>, by the table in secret_map.py, only where Vault has none: a value
#                                           changed in Vault stays; --dry-run prints each Secret's name and keys, never a value, and calls nothing
#   k3s/scripts/vault.sh restore <file>     put a backup's vault.snap into this Vault, replacing everything in it; the old key shares then unseal it
# Unsealing is by hand, three shares: `kubectl -n oj exec -it vault-0 -- vault operator unseal` asks for one share each time.
# All but init need VAULT_TOKEN (the root token at first); it reaches Vault on stdin, never as an argument, and so does every value.
# OJ_DEPLOY_DIR: the directory of the .env files (default judge-deployment; tests use a copy).
set -euo pipefail
dir=${OJ_DEPLOY_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}
# inside the pod: the token is stdin's first line, the rest of stdin goes on to vault
export VAULT_EXEC_SH='IFS= read -r VAULT_TOKEN; export VAULT_TOKEN; exec vault "$@"'
vexec() { kubectl -n oj exec -i vault-0 -c vault -- sh -c "$VAULT_EXEC_SH" sh "$@"; }
v() { printf '%s\n' "${VAULT_TOKEN:-}" | vexec "$@"; }
once() { local out; out=$(v "$@" 2>&1) || grep -q 'already in use' <<< "$out" || { echo "$out" >&2; exit 1; }; }   # an enable done before is fine
policy() { { printf '%s\n' "$VAULT_TOKEN"; cat; } | vexec policy write "$1" - > /dev/null; }   # policy <name> < rules
role() { v write "auth/kubernetes/role/$1" "bound_service_account_names=$2" bound_service_account_namespaces=oj audience=vault "policies=$1" "token_ttl=$3" > /dev/null; }
need_token() { [[ -n ${VAULT_TOKEN:-} ]] || { echo "vault.sh: $1 needs VAULT_TOKEN (the root token at first: read -rs VAULT_TOKEN && export VAULT_TOKEN)" >&2; exit 2; }; }

case ${1:-} in
  init)
    status=$(v status -format=json 2> /dev/null || true)   # exits 2 while sealed
    if grep -q '"initialized": true' <<< "$status"; then echo "vault.sh: Vault is initialized already"; exit 0; fi
    echo "vault.sh: the five unseal key shares (any three unseal Vault) and the root token follow, once: store them apart, offline." >&2
    v operator init -key-shares=5 -key-threshold=3
    ;;
  configure)
    need_token configure
    once audit enable file file_path=stdout
    once secrets enable -path=kv -version=2 kv
    once auth enable kubernetes
    v write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc:443 > /dev/null
    once auth enable userpass
    policy vso <<< 'path "kv/data/*" { capabilities = ["read"] }'
    role vso vso 1h
    policy backup <<< 'path "sys/storage/raft/snapshot" { capabilities = ["read"] }'
    role backup vault-backup 10m
    # no create and no delete: the Secrets are those of secret_map.py, and an old value stays among a secret's versions
    policy owner <<'HCL'
path "kv/data/*" { capabilities = ["read", "update", "patch"] }
path "kv/metadata/*" { capabilities = ["read", "list"] }
path "auth/userpass/users/owner/password" { capabilities = ["update"] }
HCL
    echo "vault.sh: configured: audit log on Vault's stdout, kv/ (version 2), roles vso (reads kv/), backup (takes snapshots) and owner (reads and changes kv/)"
    ;;
  owner)
    need_token owner
    pw=
    if [[ -t 0 ]]; then read -rsp "New password for the Vault login owner: " pw; echo >&2; else IFS= read -r pw || true; fi
    ((${#pw} >= 12)) || { echo "vault.sh: the password needs at least 12 characters" >&2; exit 2; }
    printf '%s\n%s' "$VAULT_TOKEN" "$pw" | vexec write auth/userpass/users/owner password=- token_policies=owner token_ttl=1h token_max_ttl=8h > /dev/null
    echo "vault.sh: the login owner is ready (k3s/README.md \"Secrets in Vault\")"
    ;;
  seed)
    dry=0
    case ${2:-} in --dry-run) dry=1 ;; '') need_token seed ;; *) echo "usage: $0 seed [--dry-run]" >&2; exit 2 ;; esac
    PYTHONPATH=$(dirname "${BASH_SOURCE[0]}") python3 - "$dir" "$dry" <<'PY'
import json, os, subprocess, sys
import secret_map   # k3s/scripts/secret_map.py: which .env keys make which Secret (env-to-secrets.sh reads the same table)
dir_, dry = sys.argv[1], sys.argv[2] == "1"
try:
    for name, values in secret_map.secrets(dir_):
        if dry:
            print(name, ",".join(sorted(values)))
            continue
        r = subprocess.run(["kubectl", "-n", "oj", "exec", "-i", "vault-0", "-c", "vault", "--", "sh", "-c", os.environ["VAULT_EXEC_SH"], "sh",
                            "kv", "put", "-mount=kv", "-cas=0", name, "-"],   # cas=0: only when Vault has no such secret
                           input=os.environ["VAULT_TOKEN"] + "\n" + json.dumps(values), capture_output=True, text=True)
        if "check-and-set parameter did not match" in r.stderr:
            print(f"kept kv/{name}: Vault has it already")
            continue
        if r.returncode != 0:
            sys.exit(f"vault.sh: Vault did not take kv/{name} (the Secrets after it are not written): {r.stderr.strip()}")
        print(f"seeded kv/{name} ({len(values)} keys)")
except ValueError as e:
    sys.exit(f"vault.sh: {e}")
PY
    ;;
  restore)
    [[ -f ${2:-} ]] || { echo "usage: $0 restore <vault.snap>" >&2; exit 2; }
    need_token restore
    # shellcheck disable=SC2016  # expands inside the pod
    { printf '%s\n' "$VAULT_TOKEN"; cat "$2"; } | kubectl -n oj exec -i vault-0 -c vault -- sh -c '
      IFS= read -r VAULT_TOKEN; export VAULT_TOKEN; f=/tmp/restore.snap; trap "rm -f $f" EXIT
      cat > "$f" && vault operator raft snapshot restore -force "$f"'
    echo "vault.sh: restored: unseal Vault with the key shares of the Vault the snapshot came from"
    ;;
  *) echo "usage: $0 init | configure | owner | seed [--dry-run] | restore <vault.snap>" >&2; exit 2 ;;
esac
