# Garage on the Synology NAS

S3-compatible object storage at `192.168.0.200`, holding the CNPG backups that used to live in the
cluster's own Ceph RGW. It is one of three storage nodes, together with the Unraid server
(`unraid/garage`) and the syn1621 Synology (`syn1621/garage`); every block is kept on all three, so
reads and writes keep working while any one of them is down. Buckets, keys and permissions are
**not** managed here — they are declared
in `kubernetes/apps/garage/` and applied by
[garage-operator](https://github.com/rajsinghtech/garage-operator) through Garage's Admin API.

Cluster clients do not talk to the NAS directly. Two edge gateways run in the cluster
(`GarageCluster` `edge-a` and `edge-b`): Garage nodes with a capacity-less role that store nothing
and forward every request here over RPC. They are reached at
`garage.garage.svc.cluster.local:3900` in-cluster and `s3.${SECRET_DOMAIN}` /
`<bucket>.s3.${SECRET_DOMAIN}` on the LAN. Each advertises its own LAN address for RPC so this node
can dial it back:

| Gateway | RPC address |
| ------- | ----------- |
| edge-a  | `192.168.1.154:3901` |
| edge-b  | `192.168.1.155:3901` |

| Port | What |
| ---- | ---- |
| 3900 | S3 API — only the gateways and ad-hoc LAN tooling use it directly |
| 3901 | RPC — the gateways' and the other storage nodes' link to this node, in both directions |
| 3903 | Admin API — the operator's only channel |

## First-time setup

1. On the NAS, create the directories:

   ```sh
   # DSM has no mountpoint(1), and df on an unmounted /volume2 just reports /
   grep -q ' /volume2 ' /proc/mounts || { echo "volume2 not mounted, run the Synology_HDD_db task first"; exit 1; }
   mkdir -p /volume2/garage-meta/meta /volume1/garage/data
   ```

   Metadata lives on `volume2`, a RAID1 pool on the two M.2 NVMe drives; data stays on `volume1`'s
   HDDs. With sqlite on the HDDs, a large SMB write (an Acronis backup) saturated the array, Garage
   blocked on disk I/O and the cluster lost write quorum. The DS1019+ does not offer M.2 pools by
   itself: [Synology_HDD_db](https://github.com/007revad/Synology_HDD_db) enables them and runs
   at boot from Task Scheduler, so a DSM update cannot switch it off again.

   `garage-meta` is a DSM shared folder (Control Panel → Shared Folder, on Volume 2), not a plain
   directory. DSM treats every top-level directory on a volume as a share, and at boot it renamed
   an unregistered `/volume2/garage` to `garage_1` because `/volume1/garage` already owns that name.

2. doco-cd deploys `compose.yaml` with `garage.toml` from this directory (see
   `synology/README.md`). `secret.sops.env` holds the RPC secret and admin token, which must match
   `kubernetes/apps/garage/garage/app/secret.sops.yaml` byte for byte, or the operator cannot talk
   to Garage and derived GarageKeys break.

3. Apply a layout. **Garage stores nothing until this is done** — a node with no role silently
   rejects writes. This is the original two-node layout; the full sequence is in
   `unraid/garage/README.md`, and syn1621 joined later as a third zone
   (`syn1621/garage/README.md`):

   ```sh
   docker exec garage /garage status                        # note both node ids
   docker exec garage /garage layout assign -z nas -c 4TB <nas-node-id>
   docker exec garage /garage layout assign -z unraid -c 4TB <unraid-node-id>
   docker exec garage /garage layout apply --version 1
   docker exec garage /garage status                        # both nodes now show capacity
   ```

   This assigns the storage roles only. garage-operator adds and removes the gateways'
   capacity-less roles itself, committing further layout versions, so `garage layout show` lists
   versions this README never applied. Always apply `<current version + 1>`.

   `-c` is a byte size, suffixes `B KB MB GB TB PB` (decimal) or `KiB MiB GiB TiB` (binary) —
   a bare `2T` does not parse. It is the weight Garage spreads partitions by, not a quota, and
   Garage keeps accepting writes until a disk is actually full. With three copies over three
   zones every node holds every partition, so `-c` barely matters and usable capacity is the
   smallest node's free space (syn1621, whose volume is shared with other data). Re-run
   `layout assign` plus `layout apply --version <n+1>` to change it.

4. Check the Admin API answers from a cluster node, which is what the operator needs:

   ```sh
   curl -sH "Authorization: Bearer $GARAGE_ADMIN_TOKEN" \
     http://192.168.0.200:3903/v2/GetClusterStatus | jq
   ```

## Day-to-day

`garage.${SECRET_DOMAIN}` (garage-ui, in the `garage` namespace, LAN-only behind envoy-internal)
shows the same cluster, bucket and key state in a browser, with an S3 object browser on top. It
holds the admin token, so it can read every S3 secret key Garage stores — hence its own authentik
login, restricted to the `home-ops` group, and no external route.

Nothing to set up in the UI: the endpoints, the region and the admin token come from
`kubernetes/apps/garage/garage-ui/app/helmrelease.yaml` and the `garage-credentials` Secret.
Cluster layout is not manageable from the browser — that is the CLI below.

```sh
docker exec garage /garage status              # node health and layout
docker exec garage /garage bucket list         # what the operator has created
docker exec garage /garage bucket info cnpg-backup
docker exec garage /garage stats               # object counts, disk usage
```

Do not create or delete buckets and keys by hand: the operator reconciles them from the
`GarageBucket` / `GarageKey` CRs and will undo the change.

## Changing the replication factor

Garage only changes `replication_factor` by rebuilding the layout from scratch, with every node
stopped. Node identities, buckets, keys and blocks survive; only `cluster_layout` is dropped. S3 is
unavailable from step 3 to step 8; CNPG WAL archiving, kopiur and the other clients retry until it
is back. This is how the cluster went from 2 to 3 copies.

1. Wait until the resync queues are empty on all three storage nodes and check there is room for
   the new copies: going from 2 to 3 copies, each node pulls the third of the data it lacks.

   ```sh
   docker exec garage /garage stats -a   # "Total size of objects" vs. DataAvail per node
   ```

2. Take the gateways down and drop their identities. Their metadata PVCs hold only the node key
   and table copies, no blocks:

   ```sh
   flux suspend ks garage-gateway -n flux-system
   kubectl -n garage delete garagecluster edge-a edge-b
   kubectl -n garage delete pvc metadata-edge-a-gateway-0 metadata-edge-b-gateway-0
   ```

3. On each storage node, keep doco-cd out of the way, snapshot and back up the metadata, then stop
   Garage and delete its layout:

   ```sh
   docker stop $(docker ps -aq -f label=com.docker.compose.service=doco-cd)
   docker exec garage /garage meta snapshot
   docker stop garage
   ```

   | Node | Metadata | Backup and delete |
   | ---- | -------- | ----------------- |
   | NAS | `/volume2/garage-meta/meta` | `cp -a /volume2/garage-meta/meta /volume2/garage-meta/meta.old && rm /volume2/garage-meta/meta/cluster_layout` |
   | Unraid | `/mnt/cache/garage-meta` | `docker run --rm -v /mnt/cache:/cache alpine cp -a /cache/garage-meta /cache/garage-meta.old && rm /mnt/cache/garage-meta/cluster_layout` |
   | syn1621 | `/volume1/garage/meta` | `cp -a /volume1/garage/meta /volume1/garage/meta.old && rm /volume1/garage/meta/cluster_layout` |

   Run these with `sudo` from the `sshd` container (`ssh -p 42222 nilsit@<node>`), which mounts the
   paths above. On Unraid it mounts `/mnt/cache/garage-meta` but not `/mnt/cache`, so a plain
   `cp` there would leave the backup inside the container; the helper container writes it to the
   host.

4. Merge the PR that changes `replication_factor` on all three nodes and `replication.factor` on
   the gateways. Start doco-cd on the NAS first, then on Unraid and syn1621; they recreate Garage
   with the new config and the other two dial the NAS through `bootstrap_peers`:

   ```sh
   docker start $(docker ps -aq -f label=com.docker.compose.service=doco-cd)
   docker exec garage /garage status   # all three listed, no roles yet
   ```

5. Assign the three storage roles and apply a fresh layout:

   ```sh
   docker exec garage /garage layout assign -z nas -c 460GiB 6f5f585f1a30d045
   docker exec garage /garage layout assign -z unraid -c 460GiB 549bb04ad43e0d6c
   docker exec garage /garage layout assign -z syn1621 -c 460GiB cca827479b358ef9
   docker exec garage /garage layout show
   docker exec garage /garage layout apply --version 1
   ```

6. Bring the gateways back. The operator recreates them with new identities and adds their
   capacity-less roles. Wait until the `Publish` workflow has pushed the merge commit from step 4
   first: resuming earlier recreates the gateways with the old factor, they shut down on meeting
   the storage nodes, and the operator's webhook then refuses to change the factor in place, so
   they have to be deleted again.

   ```sh
   gh run list --workflow publish.yaml --limit 1   # the step-4 commit, completed
   flux resume ks garage-gateway -n flux-system
   kubectl -n garage get garagecluster
   ```

   If a gateway stays out of `garage layout show`, it answers every request with
   `403 No such key`. Give it its role by hand, with the tags the operator uses (node id and
   `metadata.uid` from `garage status` and the GarageCluster), and apply `<n+1>`:

   ```sh
   docker exec garage /garage layout assign <node-id> -z cluster -g \
     -t cluster:edge-b/garage cluster-uid:<uid> tier:gateway edge-b-gateway-0
   ```

7. Check on the NAS that all five nodes are up and in the layout. The operator's
   `GatewayConnected` condition can read True while the NAS cannot dial a gateway back:

   ```sh
   docker exec garage /garage status
   ```

8. Let every node fetch the blocks it lacks. Follow `block_resync_queue_length` in the Garage
   dashboard and `docker exec garage /garage worker list`. If the queues stay empty but
   `garage stats -a` shows a node with far fewer blocks than the others:

   ```sh
   docker exec garage /garage repair --all-nodes --yes tables
   docker exec garage /garage repair --all-nodes --yes blocks
   ```

Once the resync is done and backups have run, delete the `.old` metadata copies.

## Upgrades

Renovate bumps the `dxflrs/garage` tag in `compose.yaml`, `unraid/garage/compose.yaml` and
`kubernetes/apps/garage/garage-gateway/app/gateway.yaml` in one PR (the `garage` group). Once it is
merged, the doco-cd on each storage node rolls its own container within a few minutes.

Keep it at Garage 2.x: garage-operator's Admin API client targets v2.
