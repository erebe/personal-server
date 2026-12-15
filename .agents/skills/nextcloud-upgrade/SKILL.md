---
name: nextcloud-upgrade
description: Upgrade the self-hosted Nextcloud in services/nextcloud (linuxserver/nextcloud image on k3s) - choose the pinned image tags, step one major version at a time, snapshot its ZFS volume on proxmox first, and verify each step. Use whenever the user wants to upgrade, bump, update or patch Nextcloud, move it to a newer major, pick up a PHP or Nextcloud security fix in its image, or asks which Nextcloud tag or version they should be running - even if they only say "bump nextcloud" or name a CVE.
---

# Upgrading Nextcloud

`services/nextcloud` is one `linuxserver/nextcloud` pod on toybox (`hostNetwork`,
`Recreate`, no probes), with a **SQLite** database in `/data` on
`nextcloud-pv-claim` - a ZFS dataset on proxmox via democratic-csi. The image does
the upgrade itself: on start, `init-nextcloud-config` compares its version with
`config.php` and runs `occ upgrade`. Changing the tag *is* the upgrade.

There is no staging copy. Each major step takes the site down for a few minutes, so
tell the user that before you start.

Commands below assume:

```sh
export KUBECONFIG=/home/erebe/cloud/qovery/kube/erebe-vpn/kubeconfig  # ~/.kube/config points at localhost:8080
P=$(kubectl -n default get pods -l app=nextcloud -o name | head -1)    # re-resolve after every restart
kubectl -n default exec $P -- sh -c 'cd /app/www/public && s6-setuidgid abc php occ status --output=json'
```

Shorthand below: `occ <args>` means that last `exec` line with `<args>`.

## 1. Plan the path

- Current state: the `image:` in `services/nextcloud/deployment.yaml` and `occ status`.
- Run `.claude/skills/nextcloud-upgrade/scripts/tags.sh <current_major>`. It prints
  the newest pinned build of each major, its date and its php-fpm.
- **One major at a time** (31 → 32 → 33 …). The image will not skip: it logs
  `Can't start Nextcloud because ... more than one major version behind` and sleeps
  forever. It also refuses to start older code on newer data.
- Use the last build of each intermediate major and the newest build of the target.
- linuxserver only rebuilds the two newest majors (`<ver>-lsN` and
  `previous-<ver>-lsN`); older majors stay frozen at their last build. So a PHP or
  Alpine fix only exists on those two, and for a PHP CVE the php-fpm column decides
  the target, not the Nextcloud version.
- Pin full `-lsN` tags. Versions are pinned everywhere in this repo, and with
  `imagePullPolicy: IfNotPresent` a re-pushed floating tag would never be pulled.

Show the user the plan (one tag per step, PHP for each) before changing anything.

## 2. Pre-flight

- Repo vs. live:
  `kustomize build --enable-alpha-plugins --enable-exec --load-restrictor LoadRestrictionsNone nextcloud/ | kubectl diff --server-side --force-conflicts -f -`
  from `services/`. Expect only `applyset.kubernetes.io/part-of` and
  `last-applied-configuration` lines: `kubectl diff` drops the applyset label, the
  real apply keeps it. Anything else is drift the first apply would ship too. Stop
  and ask.
- Save `occ setupchecks` and `occ app:list --shipped=false` now. Without them you
  cannot tell new warnings or newly disabled apps from old ones afterwards.

## 3. Snapshot

Stop the pod first so the SQLite file is idle:

```sh
kubectl -n default scale deploy/nextcloud --replicas=0
kubectl -n default wait --for=delete pod -l app=nextcloud --timeout=180s
H=$(kubectl get pv $(kubectl -n default get pvc nextcloud-pv-claim -o jsonpath='{.spec.volumeName}') -o jsonpath='{.spec.csi.volumeHandle}')
S=nvme/k8s/v/$H@pre-nc<target>-upgrade
ssh root@192.168.1.4 "zfs snapshot $S && zfs set democratic-csi:managed_resource=false $S"
```

- **Why the `zfs set`:** a manual snapshot inherits democratic-csi's
  `managed_resource=true`, and a flagged snapshot makes any later PVC delete fail
  with `filesystem has dependent snapshots`. `csi-snapshot-unflag` does the same for
  sanoid's snapshots.
- **No scale back up needed:** the next `just nextcloud` re-applies `replicas: 1`.
- **Photos volume:** `nextcloud-hdd-pv-claim` holds only user files, which upgrades
  don't touch, so it needs no snapshot.

## 4. One step per major

For each tag in the plan:

1. Change `image:` in `services/nextcloud/deployment.yaml`. Keep the comment above it.
2. `cd services && just nextcloud`.
3. **Wait for the image's init to finish.** `rollout status` isn't enough: with no
   probes, the pod counts as available while `occ upgrade` is still running.
   - It can take minutes. Run the wait with `run_in_background`; the user has
     interrupted a foreground `logs -f` before.
   ```sh
   until kubectl -n default logs $P | grep -qE "ls.io-init\] done|Can't start|Exception|Update failed"; do sleep 5; done
   kubectl -n default logs $P | grep -iE "ls.io-init\] done|Can't start|Exception|Update successful|Upgrading nextcloud|incompatible"
   ```
4. **Check before the next tag.**
   - `occ status --output=json` must show the expected `versionstring`,
     `maintenance: false` and `needsDbUpgrade: false`.
   - `occ app:list --shipped=false`: `occ upgrade` disables incompatible third-party
     apps, then updates and re-enables them from the app store. An app still
     disabled has no compatible release yet. Report it, don't force-enable it.

These log lines are expected, not failures:

- `chmod`/`chown ... Read-only file system` on
  `/config/nginx/site-confs/default.conf` and `/config/php/zz-timezone.ini`. Both
  are ConfigMap subPath mounts.
- `active confs have different version dates than the samples` for
  `default.conf`: the repo's nginx override is older than the image's sample.

## 5. After the last step

- `occ db:add-missing-indices`, because majors add indices that `occ upgrade` leaves
  out.
- `occ setupchecks`, and compare with the pre-flight list.
- `php -v` in the pod, if the upgrade was for a PHP fix.
- From outside: `curl -sS https://cloud.erebe.eu/status.php` must return 200 with
  the new `versionstring`.

## 6. Hand back

- Leave the change uncommitted: the diff is the `image:` line, and the user commits
  (messages here are `bump`).
- The snapshot stays until the user destroys it.
  - syncoid copies every snapshot to `backup/nvme-backup` at 00:01, and sanoid never
    prunes names that aren't its `autosnap_*` ones.
  - So give the user both destroy commands:
    `zfs destroy nvme/k8s/v/<H>@<name>`, and after 00:01
    `zfs destroy backup/nvme-backup/k8s/v/<H>@<name>`.

## Rollback (untested)

The image won't start older code on newer data, so the data and the tag must be
restored together:

1. `kubectl -n default scale deploy/nextcloud --replicas=0`, then wait for the pod to go.
2. `ssh root@192.168.1.4 zfs rollback -r nvme/k8s/v/<H>@<name>`.
   - `-r` destroys every newer snapshot of the dataset, sanoid hourlies included.
   - Everything users wrote since the snapshot is lost. Get the user's go-ahead first.
3. Put the original `image:` back in `deployment.yaml`, then `just nextcloud`.
