set quiet
set shell := ['bash', '-euo', 'pipefail', '-c']
set script-interpreter := ['bash', '-euo', 'pipefail']

# Register schematics with the Image Factory instead of only hashing them
# locally, so a changed schematic-*.yaml never points at a missing installer
export TOPF_SUBMIT_TO_FACTORY := "true"

[private]
default:
    just talos -l

[doc('Apply Talos config to all nodes (shows a diff and asks first)')]
[group('talos')]
apply:
    topf apply

[arg('mode', pattern='auto|reboot|no-reboot|staged|try')]
[doc('Apply Talos config to a node (shows a diff and asks first)')]
[group('talos')]
apply-node node mode='auto':
    topf apply --nodes-filter "^{{ node }}$" --mode "{{ mode }}"

[doc('Show pending config changes without applying them')]
[group('talos')]
diff:
    topf apply --dry-run

[doc('List all nodes and their current state')]
[group('talos')]
nodes:
    topf nodes

[doc('Render Talos machine configs to ./rendered')]
[group('talos')]
render:
    topf render --output ./rendered

[confirm("This will destroy your cluster and reset all nodes to maintenance mode — continue? [y/N]")]
[doc('Reset all nodes back to maintenance mode (DESTRUCTIVE)')]
[group('talos')]
reset:
    topf reset --reboot=true --confirm=false

[confirm("This will reset the specified node to maintenance mode — continue? [y/N]")]
[doc('Reset a single node back to maintenance mode (DESTRUCTIVE)')]
[group('talos')]
reset-node node:
    topf reset --nodes-filter "^{{ node }}$" --reboot=true --confirm=false

# topf intentionally does not manage Kubernetes upgrades
[doc('Upgrade Kubernetes')]
[group('talos')]
upgrade-k8s:
    talosctl --nodes "$(yq '[.nodes[] | select(.role == "control-plane")][0].ip' topf.yaml)" \
        upgrade-k8s --to "$(yq '.kubernetesVersion' topf.yaml)"

[doc('Upgrade Talos on a single node (asks first)')]
[group('talos')]
upgrade-node node:
    topf upgrade --nodes-filter "^{{ node }}$"

# tuppr only bumps versions: it refuses any node whose install image names a
# schematic other than the one it runs. Run this after every schematic change.
[doc('Upgrade every node whose running schematic differs from its schematic-*.yaml')]
[group('talos')]
[script]
sync-schematics:
    # A dry-run exits 2 when it finds changes; anything else non-zero is a failure
    rc=0
    log=$(topf upgrade --dry-run --json-log 2>&1) || rc=$?
    if (( rc != 0 && rc != 2 )); then
        printf '%s\n' "$log" >&2
        echo "topf upgrade --dry-run failed (exit $rc)" >&2
        exit "$rc"
    fi
    drifted=$(jq -rR 'fromjson? | select(.msg == "upgrade required" and .schematic_actual != .schematic_desired) | .node' <<<"$log")
    if [[ -z "$drifted" ]]; then
        echo "All nodes run their configured schematic"
        exit 0
    fi
    for node in $drifted; do
        topf upgrade --nodes-filter "^${node}$" --reboot-mode powercycle
    done
