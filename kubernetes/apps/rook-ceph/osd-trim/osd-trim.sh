#!/usr/bin/env bash
# Offline TRIM of one BlueStore OSD whose USB-SATA bridge cannot pass discard.
#
# Written for srv-01's old dock, whose ASMedia "2115" bridges reject SCSI UNMAP
# (lbpme=0), so neither the kernel nor BlueStore (bdev_enable_discard) could
# discard. Its replacement (VIA VL715 on uas) discards natively, so this is only
# needed for a bridge like that. ATA DATA SET MANAGEMENT sent through SAT pass-through
# (hdparm --trim-sector-ranges) does reach the drive. A running OSD's free list
# is useless for that - it keeps allocating while we trim - so the OSD is
# stopped, its free extents are read with ceph-bluestore-tool, and exactly those
# are trimmed.
#
# Flow: preflight -> noout + do-not-reconcile + scale to 0 -> pod on the OSD's
# node that mounts the OSD's own PVCs (so /dev/sdX renames can't matter) ->
# fsck -> free-dump -> ranges -> hdparm TRIM -> zero-read spot check -> fsck ->
# scale up -> wait active+clean -> deep-scrub.
#
# Failure before the first TRIM restores the OSD automatically. Failure after
# it leaves the OSD down (noout stays set) and the pod in place for inspection:
# starting an OSD that failed fsck would only make things worse.
#
# Usage: osd-trim.sh <osd-id> [run|dry-run]
#   dry-run stops the OSD, runs fsck and builds the range list, then restores
#   it without trimming.
set -euo pipefail

osd=${1:?usage: osd-trim.sh <osd-id> [run|dry-run]}
mode=${2:-run}
[[ $osd =~ ^[0-9]+$ ]] || { echo "osd id must be numeric" >&2; exit 2; }
[[ $mode == run || $mode == dry-run ]] || { echo "mode must be run or dry-run" >&2; exit 2; }

ns=rook-ceph
deploy=rook-ceph-osd-$osd
pod=osd-trim-$osd
tools_image=mirror.gcr.io/library/alpine:3.22
# Ranges per hdparm invocation. hdparm packs them 512 to a command itself; the
# split only gives progress output and keeps a single failure localised.
chunk_lines=5000

log() { gum log -t rfc3339 -s -l "$1" "$2" "${@:3}"; }
die() { log error "$@"; exit 1; }
ceph() { kubectl -n "$ns" exec deploy/rook-ceph-tools -- ceph "$@"; }
in_ceph() { kubectl -n "$ns" exec -i "$pod" -c ceph -- "$@"; }
in_tools() { kubectl -n "$ns" exec -i "$pod" -c tools -- "$@"; }

pgs_clean() {
    ceph pg stat -f json | jq -e '.pg_summary
        | ([.num_pg_by_state[] | select(.name | test("^active\\+clean(\\+|$)")) | .num] | add) == .num_pgs' >/dev/null
}

osd_up() {
    ceph osd dump -f json | jq -e --argjson id "$osd" '.osds[] | select(.osd == $id) | .up == 1' >/dev/null
}

# --- preflight --------------------------------------------------------------

deploy_json=$(kubectl -n "$ns" get deploy "$deploy" -o json) || die "OSD deployment not found" deploy "$deploy"
meta=$(ceph osd metadata "$osd" -f json)

node=$(jq -r '.spec.template.spec.nodeSelector["kubernetes.io/hostname"] // empty' <<<"$deploy_json")
[[ -n $node && $node == "$(jq -r .hostname <<<"$meta")" ]] || die "Cannot pin the OSD's node" deploy_node "$node"
image=$(jq -r '.spec.template.spec.containers[0].image' <<<"$deploy_json")

[[ $(jq -r .bluefs_dedicated_wal <<<"$meta") != 1 ]] || die "Separate WAL device is not supported"
has_db=$(jq -r .bluefs_dedicated_db <<<"$meta")

# Rook's blkdevmapper init containers copy each PVC's device node to its place
# in the OSD dir; their last two command words are "/<volume> <target>".
claim_for() {
    jq -r --arg t "/var/lib/ceph/osd/ceph-$osd/$1" '
        (.spec.template.spec.volumes | map({key: .name, value: .persistentVolumeClaim.claimName}) | from_entries) as $v
        | .spec.template.spec.initContainers[]
        | select(.name | startswith("blkdevmapper")) | .command[-2:]
        | select(.[1] == $t) | $v[.[0] | ltrimstr("/")] // empty' <<<"$deploy_json"
}
block_claim=$(claim_for block)
[[ -n $block_claim ]] || die "OSD is not PVC-backed; no block claim found"
db_claim=""
if [[ $has_db == 1 ]]; then
    db_claim=$(claim_for block.db)
    [[ -n $db_claim ]] || die "OSD has a dedicated DB but no block.db claim found"
fi

# Serial the OSD itself reported for its data disk, e.g. "sdf=MODEL_SERIAL".
data_disk=$(jq -r .bluestore_bdev_dev_node <<<"$meta" | sed -E 's|^/dev/||; s|p?[0-9]+$||')
want_serial=$(jq -r .device_ids <<<"$meta" | tr ',' '\n' | sed -n "s/^${data_disk}=//p" | sed 's/.*_//')
[[ -n $want_serial ]] || die "No serial for the data disk in osd metadata" disk "$data_disk"

[[ $(ceph health -f json | jq -r .status) == HEALTH_OK ]] || die "Cluster is not HEALTH_OK"
pgs_clean || die "Not all PGs are active+clean"
ceph osd ok-to-stop "$osd" >/dev/null 2>&1 || die "ceph osd ok-to-stop refuses" osd "$osd"
kubectl -n "$ns" get pod "$pod" >/dev/null 2>&1 && die "Leftover pod exists; inspect and delete it first" pod "$pod"

log info "Preflight ok" osd "$osd" node "$node" block "$block_claim" db "${db_claim:-none}" serial "$want_serial" mode "$mode"

# --- stop the OSD -----------------------------------------------------------

phase=preflight
# Chained explicitly: callers use `restore_osd || ...`, which disables set -e
# inside the function, so a failed scale would otherwise go unnoticed.
restore_osd() {
    kubectl -n "$ns" scale deploy "$deploy" --replicas=1 >/dev/null &&
        kubectl -n "$ns" label deploy "$deploy" ceph.rook.io/do-not-reconcile- >/dev/null 2>&1 &&
        ceph osd rm-noout "osd.$osd" >/dev/null
}
cleanup() {
    local rc=$?
    case $phase in
        preflight | finished) ;;
        restoring)
            log error "Failed while bringing osd.$osd back" rc "$rc"
            log error "Check by hand: $deploy scaled to 1, ceph.rook.io/do-not-reconcile label gone, 'ceph osd rm-noout osd.$osd' done"
            ;;
        stopped)
            log warn "Aborted before any TRIM; restoring the OSD" rc "$rc"
            kubectl -n "$ns" delete pod "$pod" --ignore-not-found --wait=true --timeout=10m >/dev/null || true
            restore_osd || log error "Restore failed; check the OSD by hand"
            ;;
        trimmed)
            log error "Failed after TRIM started; osd.$osd is left DOWN with noout set" rc "$rc"
            log error "Inspect with: kubectl -n $ns exec -it $pod -c ceph -- ceph-bluestore-tool fsck --path /tmp/osd"
            log error "If it cannot be repaired, purge and recreate osd.$osd; ceph will backfill it"
            ;;
    esac
}
trap cleanup EXIT

# The OSD pod only schedules once the kubelet has released the block PVCs from
# the maintenance pod, which takes a minute or two.
bring_up() {
    kubectl -n "$ns" delete pod "$pod" --ignore-not-found --wait=true --timeout=10m >/dev/null \
        || die "Timed out deleting the maintenance pod" pod "$pod"
    phase=restoring
    restore_osd || die "Restore failed"
    for _ in $(seq 150); do osd_up && break; sleep 2; done
    osd_up || die "OSD did not come back up within 5 min; check its pod"
    log info "OSD up; waiting for active+clean"
    for _ in $(seq 180); do pgs_clean && break; sleep 10; done
    pgs_clean || log warn "PGs not all active+clean after 30 min; check ceph -s"
}

ceph osd add-noout "osd.$osd" >/dev/null
phase=stopped
kubectl -n "$ns" label deploy "$deploy" ceph.rook.io/do-not-reconcile=true --overwrite >/dev/null
kubectl -n "$ns" scale deploy "$deploy" --replicas=0 >/dev/null
kubectl -n "$ns" wait pod -l "ceph-osd-id=$osd" --for=delete --timeout=5m >/dev/null
for _ in $(seq 60); do osd_up || break; sleep 2; done
! osd_up || die "OSD still marked up after its pod is gone"
log info "OSD stopped" osd "$osd"

# --- maintenance pod --------------------------------------------------------

db_device=""
db_volume=""
if [[ -n $db_claim ]]; then
    db_device="
        - {name: db, devicePath: /dev/osd-db}"
    db_volume="
    - {name: db, persistentVolumeClaim: {claimName: $db_claim}}"
fi

kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: $ns
  labels: {app.kubernetes.io/name: osd-trim}
spec:
  nodeName: $node
  restartPolicy: Never
  tolerations: [{operator: Exists}]
  containers:
    - name: ceph
      image: $image
      command: [sleep, "14400"]
      securityContext: {privileged: true}
      volumeMounts: [{name: work, mountPath: /work}]
      volumeDevices:
        - {name: block, devicePath: /dev/osd-block}$db_device
    - name: tools
      image: $tools_image
      command: [sh, -c, "apk add --no-cache hdparm coreutils >/dev/null && touch /work/.tools-ready && exec sleep 14400"]
      securityContext: {privileged: true}
      volumeMounts: [{name: work, mountPath: /work}]
      volumeDevices:
        - {name: block, devicePath: /dev/osd-block}
  volumes:
    - {name: work, emptyDir: {}}
    - {name: block, persistentVolumeClaim: {claimName: $block_claim}}$db_volume
EOF
kubectl -n "$ns" wait pod "$pod" --for=condition=Ready --timeout=5m >/dev/null
for _ in $(seq 60); do in_tools test -f /work/.tools-ready 2>/dev/null && break; sleep 2; done
in_tools test -f /work/.tools-ready 2>/dev/null || die "hdparm install in the tools container did not finish"

# --- identify the whole disk behind the partition PVC -----------------------

# hdparm TRIM takes absolute disk LBAs and must go to the whole disk, so
# resolve the partition's parent through sysfs and mknod it inside the pod.
# shellcheck disable=SC2016
disk_info=$(in_tools sh -euc '
    maj=$((0x$(stat -L -c %t /dev/osd-block))); min=$((0x$(stat -L -c %T /dev/osd-block)))
    sys=/sys/dev/block/$maj:$min
    test -f $sys/partition || { echo "not a partition" >&2; exit 1; }
    parent=$(readlink -f $sys/..)
    dev=$(cat $parent/dev)
    rm -f /dev/osd-disk && mknod /dev/osd-disk b ${dev%:*} ${dev#*:}
    echo "$(cat $sys/start) $(cat $sys/size) $(basename $parent) $(cat $parent/queue/discard_max_bytes)"
')
read -r part_start part_sectors disk_name native_discard <<<"$disk_info"

ident=$(in_tools hdparm -I /dev/osd-disk)
serial=$(sed -n 's/^[[:space:]]*Serial Number:[[:space:]]*//p' <<<"$ident" | tr -d ' ')
[[ $serial == "$want_serial" ]] || die "Disk serial mismatch" got "$serial" want "$want_serial"
grep -q 'Data Set Management TRIM supported' <<<"$ident" || die "Drive does not support ATA TRIM"
grep -q 'Solid State Device' <<<"$ident" || die "Drive does not report itself as an SSD"
deterministic=0
grep -q 'Deterministic read ZEROs after TRIM' <<<"$ident" && deterministic=1
if [[ $native_discard != 0 ]]; then
    log warn "Kernel discard works on this disk; consider bdev_enable_discard instead of this script" disk "$disk_name"
fi
log info "Disk verified" disk "$disk_name" serial "$serial" part_start "$part_start" part_sectors "$part_sectors"

# --- free list ---------------------------------------------------------------

# shellcheck disable=SC2016
in_ceph sh -euc '
    mkdir -p /tmp/osd
    ceph-bluestore-tool prime-osd-dir --dev /dev/osd-block --path /tmp/osd --no-mon-config >/dev/null
    ln -sf /dev/osd-block /tmp/osd/block
    if [ -b /dev/osd-db ]; then ln -sf /dev/osd-db /tmp/osd/block.db; fi
    [ "$(cat /tmp/osd/whoami)" = "$1" ] || { echo "whoami mismatch: $(cat /tmp/osd/whoami)" >&2; exit 1; }
' _ "$osd"
log info "fsck (before)"
in_ceph ceph-bluestore-tool fsck --path /tmp/osd >/dev/null 2>&1 || die "fsck failed BEFORE trimming; nothing was changed"
in_ceph sh -c 'ceph-bluestore-tool free-dump --path /tmp/osd >/work/free.txt 2>/dev/null; test -s /work/free.txt' \
    || die "free-dump failed"

# Offsets are bytes from the partition start. Skip extents under 1 MiB (little
# gain, many commands), the first 1 MiB (label, superblock) and the 4 KiB
# label copies BlueStore keeps at 1/10/100/1000 GiB.
stats=$(in_ceph python3 - "$part_start" "$part_sectors" <<'EOF'
import json, sys
pstart, psect = int(sys.argv[1]), int(sys.argv[2])
t = open("/work/free.txt").read()
s = t.index("{", t.index("block:"))
d, _ = json.JSONDecoder().raw_decode(t[s:])
cap = d["capacity"]
assert cap == psect * 512, f"capacity {cap} != partition {psect * 512}"
excl = sorted([(0, 1 << 20)] + [(x, x + 4096) for x in (0x40000000, 0x280000000, 0x1900000000, 0xFA00000000)])
ex = sorted((int(e["offset"], 16), int(e["length"], 16)) for e in d["extents"])
ex = [(o, o + l) for o, l in ex if l >= 1 << 20]
for a, b in zip(ex, ex[1:]):
    assert a[1] <= b[0], "overlapping free extents"
segs = []
for a, b in ex:
    cur = [(a, b)]
    for x, y in excl:
        nxt = []
        for s_, e_ in cur:
            if e_ <= x or s_ >= y:
                nxt.append((s_, e_))
            else:
                if s_ < x: nxt.append((s_, x))
                if e_ > y: nxt.append((y, e_))
        cur = nxt
    segs += cur
lines, tot = [], 0
for a, b in segs:
    assert a % 4096 == 0 and b % 4096 == 0 and 0 < a < b <= cap
    sa, sb = a // 512, b // 512
    while sa < sb:
        n = min(65528, sb - sa)
        lba = pstart + sa
        assert pstart <= lba and lba + n <= pstart + psect
        lines.append(f"{lba}:{n}")
        tot += n
        sa += n
open("/work/ranges.txt", "w").write("\n".join(lines) + "\n")
free = sum(l for o, l in ((int(e["offset"], 16), int(e["length"], 16)) for e in d["extents"]))
print(len(lines), round(tot * 512 / 2**30, 1), round(free / 2**30, 1))
EOF
) || die "Building the range list failed"
read -r n_ranges trim_gib free_gib <<<"$stats"
log info "Range list built" ranges "$n_ranges" trim_gib "$trim_gib" free_gib "$free_gib"
[[ $n_ranges -gt 0 ]] || { log info "Nothing to trim"; mode=dry-run; }

if [[ $mode == dry-run ]]; then
    log info "Dry run: restoring the OSD without trimming"
    bring_up
    phase=finished
    exit 0
fi

# --- TRIM --------------------------------------------------------------------

phase=trimmed
log info "Trimming" ranges "$n_ranges" gib "$trim_gib"
# shellcheck disable=SC2016
in_tools sh -euc '
    cd /work && rm -f chunk.* && split -l "$1" -a 3 ranges.txt chunk.
    for f in chunk.*; do
        hdparm --please-destroy-my-drive --trim-sector-ranges-stdin /dev/osd-disk <"$f" >"$f.log" 2>&1 || { cat "$f.log" >&2; exit 1; }
        if grep -q succeeded "$f.log"; then :; else cat "$f.log" >&2; exit 1; fi
    done
    want=$(wc -l <ranges.txt)
    got=$(cat chunk.*.log | awk "/^trimming/ {r += \$5} END {print r}")
    [ "$want" = "$got" ] || { echo "trimmed $got of $want ranges" >&2; exit 1; }
' _ "$chunk_lines" || die "TRIM failed part-way"
log info "TRIM done"

if [[ $deterministic == 1 ]]; then
    # shellcheck disable=SC2016
    nonzero=$(in_tools sh -euc '
        z=$(head -c 4096 /dev/zero | md5sum)
        n=0
        for l in $(shuf -n 64 /work/ranges.txt); do
            lba=${l%:*}; cnt=${l#*:}
            m=$(dd if=/dev/osd-disk bs=512 skip=$((lba + (cnt / 16) * 8)) count=8 iflag=direct 2>/dev/null | md5sum)
            [ "$m" = "$z" ] || n=$((n + 1))
        done
        echo $n
    ')
    [[ $nonzero == 0 ]] || die "TRIM spot check found non-zero sectors" samples 64 nonzero "$nonzero"
    log info "Spot check ok" samples 64
fi

log info "fsck (after)"
in_ceph ceph-bluestore-tool fsck --path /tmp/osd >/dev/null 2>&1 || die "fsck failed AFTER trimming"

# --- bring it back -------------------------------------------------------------

bring_up
phase=finished
ceph osd deep-scrub "osd.$osd" >/dev/null || log warn "deep-scrub request failed; run 'ceph osd deep-scrub osd.$osd' by hand"
log info "Done; deep scrub requested to verify data" osd "$osd" trimmed_gib "$trim_gib"
