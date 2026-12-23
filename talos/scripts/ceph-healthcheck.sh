#!/usr/bin/env bash
# topf healthcheckProvider, called as: ceph-healthcheck.sh healthcheck <clusterName> <nodeName>
# Holds the rollout until Ceph has fully recovered from the node that was just
# changed, so the next node never takes down a second replica.
#
# Healthy means: every OSD up and in, all mons in quorum and every PG
# active+clean (scrubbing and snapshot trimming are fine). HEALTH_OK isn't
# required on purpose: a warning like RECENT_CRASH would block the rollout
# without any data at risk.
set -euo pipefail

timeout=${TIMEOUT:-1800}  # give up after this many seconds
interval=${INTERVAL:-10}  # seconds between checks
settle=${SETTLE:-3}       # consecutive healthy checks required

# OSDs are only marked down after the heartbeat grace and PGs peer after that,
# so one healthy reading straight after a reboot can be stale
status() {
  kubectl --request-timeout=15s -n rook-ceph exec deploy/rook-ceph-tools -- \
    ceph status --format json 2>/dev/null | jq -r '
      [
        (if .osdmap.num_up_osds != .osdmap.num_osds or .osdmap.num_in_osds != .osdmap.num_osds
          then "OSDs \(.osdmap.num_up_osds) up/\(.osdmap.num_in_osds) in of \(.osdmap.num_osds)" else empty end),
        (if (.quorum_names | length) != .monmap.num_mons
          then "mons \(.quorum_names | length)/\(.monmap.num_mons) in quorum" else empty end),
        (.pgmap.pgs_by_state[] | select(.state_name | test("^active\\+clean(\\+(scrubbing|deep|snaptrim|snaptrim_wait))*$") | not)
          | "\(.count) PGs \(.state_name)")
      ] | join(", ")' 2>/dev/null
}

echo "waiting for Ceph to recover after $3" >&2
deadline=$((SECONDS + timeout))
ok=0
while true; do
  # a failed query (API or toolbox restarting) counts as unhealthy
  if problems=$(status) && [[ -z $problems ]]; then
    ok=$((ok + 1))
    if ((ok >= settle)); then break; fi
  else
    ok=0
    echo "Ceph not healthy: ${problems:-status query failed}" >&2
  fi
  if ((SECONDS >= deadline)); then
    echo "Ceph still not healthy after ${timeout}s" >&2
    exit 1
  fi
  sleep "$interval"
done
echo "Ceph healthy" >&2
