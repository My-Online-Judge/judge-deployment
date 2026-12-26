#!/bin/sh
# The Vault step of the nightly backup (container vault, which k3s/components/vault adds after mirror): Vault's Raft snapshot into the staging
# directory, taken as Vault's role `backup`. Vault is sealed after every restart until a person unseals it, and that must not cost the night
# its database dumps: a failure is written to vault.failed, and restic.sh fails the Job once the rest is saved.
set -eu
umask 077
export HOME=/tmp VAULT_ADDR=https://vault:8200 VAULT_CACERT=/etc/oj/tls/ca.crt
staging=/staging
# a minute for the network policy that admits this pod, as in dump.sh; a sealed Vault is not Ready and refuses the connection
token=
for _ in $(seq 1 30); do
  token=$(VAULT_CLIENT_TIMEOUT=5s VAULT_MAX_RETRIES=0 vault write -field=token auth/kubernetes/login role=backup jwt=@/var/run/secrets/vault/token 2> /tmp/login.err) && break
  sleep 2
done
if [ -z "$token" ]; then
  cat /tmp/login.err >&2
  echo "no login to Vault: it is sealed or down, or vault.sh configure has not run since the backup role was added" > "$staging/vault.failed"
elif ! VAULT_TOKEN=$token vault operator raft snapshot save "$staging/vault.snap"; then
  rm -f "$staging/vault.snap"
  echo "Vault did not give a snapshot" > "$staging/vault.failed"
fi
if [ -e "$staging/vault.failed" ]; then cat "$staging/vault.failed" >&2; else echo "Vault snapshot done"; fi
