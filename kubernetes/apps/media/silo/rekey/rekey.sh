#!/usr/bin/env bash
# Rotates Silo's SECRET_KEY, which Silo cannot do itself yet (#2000).
#
# The old key is the one in the cluster's silo-secret, the new one the one in
# ../app/secret.sops.yaml. rekey.py re-encrypts every secret in Silo's
# database from the first to the second; see there for how.
#
#   new-key  put a fresh key into secret.sops.yaml (commit it, do not merge)
#   check    open every value and find its AAD, read-only, while Silo runs
#   run      stop Silo, re-encrypt, put the new key into silo-secret, start
#            Silo; --yes skips the prompt. Flux's silo Kustomization stays
#            suspended: it would put
#            the old key back until the commit is merged.
#   finish   once main has the new key, resume the Kustomization
#
# What else derives from SECRET_KEY changes with it: the LAN TLS identity
# (SILO_LAN_DISCOVERY is off) and the key of Silo's own backups
# (SILO_BACKUP_ENABLED is off). CNPG backups taken before the run hold values
# only the old key opens.
set -euo pipefail

mode=${1:-check}
[[ $mode =~ ^(new-key|check|run|finish)$ ]] || { echo "usage: rekey.sh new-key|check|run [--yes]|finish" >&2; exit 2; }

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
secret_file=$here/../app/secret.sops.yaml
ns=media
sts=silo

log() { gum log -t rfc3339 -s -l "$1" "$2" "${@:3}"; }
die() { log error "$@"; exit 1; }

cluster_key() { kubectl -n "$ns" get secret silo-secret -o jsonpath='{.data.SECRET_KEY}' | base64 -d; }
# silo-secret is the file's first document, which is what `sops set` edits.
file_key() { sops -d "$secret_file" | yq 'select(.metadata.name == "silo-secret") | .stringData.SECRET_KEY'; }
transcode_keys() { sops -d "$secret_file" | yq 'select(.metadata.name == "silo-transcode-keys")'; }

pf_pid=""
stop_port_forward() { [[ -z $pf_pid ]] || kill "$pf_pid" 2>/dev/null || true; pf_pid=""; }

rekey() {
    local pf_log port
    pf_log=$(mktemp)
    kubectl -n "$ns" port-forward svc/media-postgres-rw :5432 >"$pf_log" 2>&1 &
    pf_pid=$!
    for _ in $(seq 30); do grep -q Forwarding "$pf_log" && break; sleep 0.5; done
    port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$pf_log" | head -1)
    rm -f "$pf_log"
    [[ -n $port ]] || die "Port-forward to media-postgres-rw failed"
    local rc=0
    PGPASSWORD=$(kubectl -n "$ns" get secret silo-db -o jsonpath='{.data.password}' | base64 -d) \
        DATABASE_URL="postgresql://silo@127.0.0.1:$port/silo?sslmode=require" \
        SILO_OLD_SECRET_KEY=$old SILO_NEW_SECRET_KEY=$new \
        uv run --quiet --script "$here/rekey.py" "$1" || rc=$?
    stop_port_forward
    return "$rc"
}

silo_pods() { kubectl -n "$ns" get pods -l "app.kubernetes.io/controller=$sts,app.kubernetes.io/instance=$sts" -o name; }

if [[ $mode == new-key ]]; then
    [[ $(file_key) == "$(cluster_key)" ]] \
        || die "secret.sops.yaml already holds a key the cluster does not; run check or run with it, or revert the file"
    before=$(transcode_keys)
    sops set "$secret_file" '["stringData"]["SECRET_KEY"]' "\"$(openssl rand -base64 48)\""
    [[ $(transcode_keys) == "$before" ]] || die "sops set changed silo-transcode-keys; revert secret.sops.yaml"
    [[ $(file_key) != "$(cluster_key)" ]] || die "The key did not change"
    log info "New key written to secret.sops.yaml. Commit it on a branch, but do not merge before 'run'."
    exit 0
fi

old=$(cluster_key)
new=$(file_key)

if [[ $mode == finish ]]; then
    # Flux does not read git: CI publishes an OCI artifact after the merge,
    # and the media-silo artifact ks/silo applies is cut from that. Resuming
    # on one cut from an older commit puts the old key back.
    sha=$(kubectl -n flux-system get externalartifact media-silo -o json \
        | jq -r '.status.artifact.metadata["org.opencontainers.image.revision"] // "" | sub(".*sha1:"; "")')
    [[ -n $sha ]] || die "Cannot read the commit the media-silo artifact was cut from"
    git -C "$here" fetch --quiet origin main
    artifact_key=$(git -C "$here" show "$sha:kubernetes/apps/media/silo/app/secret.sops.yaml" 2>/dev/null \
        | sops -d --input-type yaml --output-type yaml /dev/stdin \
        | yq 'select(.metadata.name == "silo-secret") | .stringData.SECRET_KEY') || artifact_key=""
    [[ $artifact_key == "$old" ]] \
        || die "media-silo was cut from ${sha:0:8}, which does not hold the key the cluster runs with; merge, wait for Publish, retry"
    # A resume that fails or times out on the health checks has still applied
    # silo-secret, so the key is checked either way.
    resumed=0
    flux -n flux-system resume kustomization silo || resumed=$?
    if [[ $(cluster_key) != "$old" ]]; then
        flux -n flux-system suspend kustomization silo
        jq -n --arg key "$old" '{stringData: {SECRET_KEY: $key}}' \
            | kubectl -n "$ns" patch secret silo-secret --type merge --patch-file /dev/stdin >/dev/null
        die "Flux applied another key; suspended ks/silo again and put the key back"
    fi
    [[ $resumed == 0 ]] || die "ks/silo did not become ready, but silo-secret holds the right key; check: flux -n flux-system get ks silo"
    log info "Kustomization silo resumed"
    exit 0
fi

[[ $old != "$new" ]] || die "secret.sops.yaml holds the cluster's key; run new-key first"

if [[ $mode == check ]]; then
    rekey check
    exit 0
fi

# --- run -----------------------------------------------------------------------

git -C "$here" diff --quiet HEAD -- "$secret_file" \
    || die "Commit secret.sops.yaml first: after the run it is the only copy of the new key outside the cluster"
log info "Dry run while Silo is up"
rekey check || die "Check failed; nothing was changed"
replicas=$(kubectl -n "$ns" get sts "$sts" -o jsonpath='{.spec.replicas}')
[[ $replicas -gt 0 ]] || die "silo is already scaled to 0; bring it up first so its replica count is known"
[[ ${2:-} == --yes ]] || gum confirm "Stop Silo ($replicas replicas) and re-encrypt its database?" || exit 1

phase=stopped
restore_silo() {
    kubectl -n "$ns" scale sts "$sts" --replicas="$replicas" >/dev/null &&
        flux -n "$ns" resume helmrelease "$sts" >/dev/null
}
cleanup() {
    local rc=$?
    stop_port_forward
    case $phase in
        stopped)
            log warn "Aborted before the commit; nothing changed, starting Silo on the old key" rc "$rc"
            restore_silo || log error "Restore failed: scale sts/$sts to $replicas and resume hr/$sts by hand"
            flux -n flux-system resume kustomization silo >/dev/null || log error "Resume ks/silo by hand"
            ;;
        committed)
            log error "The database is on the NEW key, but Silo was not started on it" rc "$rc"
            log error "Put the key from secret.sops.yaml into secret/silo-secret, scale sts/$sts to $replicas, resume hr/$sts"
            log error "Keep ks/silo suspended until the commit is merged"
            ;;
    esac
}
trap cleanup EXIT

flux -n flux-system suspend kustomization silo >/dev/null
flux -n "$ns" suspend helmrelease "$sts" >/dev/null
kubectl -n "$ns" scale sts "$sts" --replicas=0 >/dev/null
for pod in $(silo_pods); do
    kubectl -n "$ns" wait "$pod" --for=delete --timeout=5m >/dev/null
done
log info "Silo stopped"

rekey run || die "Re-encryption failed and was rolled back"
phase=committed

jq -n --arg key "$new" '{stringData: {SECRET_KEY: $key}}' \
    | kubectl -n "$ns" patch secret silo-secret --type merge --patch-file /dev/stdin >/dev/null
[[ $(cluster_key) == "$new" ]] || die "silo-secret does not hold the new key"
log info "silo-secret holds the new key"

restore_silo || die "Starting Silo failed"
phase=finished
log info "Waiting for Silo to start"
kubectl -n "$ns" rollout status sts "$sts" --timeout=25m
failures=0
for pod in $(silo_pods); do
    n=$(kubectl -n "$ns" logs "$pod" -c app | grep -ciE 'authenticate ciphertext|cannot be decrypted' || true)
    failures=$((failures + n))
done
[[ $failures == 0 ]] || log warn "Silo logs name ciphertexts it could not open" lines "$failures"
log info "Silo runs on the new key. Push and merge the commit, then: just kube silo-rekey finish"
