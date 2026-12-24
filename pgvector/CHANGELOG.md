# pgvector chart changelog

## 2.12.0 - 2026-12-23

### Changed

- **pg-ha image 2.9.0.** `ha.image.tag` (and `etcd.rbac.bootstrapImage.tag`) default to
  `2.9.0-pg18`, which carries the standby memory limit hold below.
- **The pg-ha image builds the agent with Go 1.26.12 and golang.org/x/net 0.64.0**, fixing
  GO-2026-7037, 7039, 7049, 7051 and 7052 (net/http, mime/multipart).
- **A standby whose memory use is above its lower memory limit still gets the standby CPU and
  requests.** With `standbyResources` set, the kubelet refuses to lower a memory limit below the
  memory in use, page cache included, and then applies nothing of the resize. When the refusal
  has lasted 3 minutes, the pg-ha agent keeps the memory limits in effect and lowers the CPU
  limit and the requests. It retries the lower limit after 30 minutes, then at doubling intervals
  up to 8 hours. A promotion ends the hold and raises the pod on the same tick. The new gauge
  `pg_ha_agent_pod_resize_memory_held` is 1 while a limit is held. `PGHAPodResizeStuck` keeps its
  expression and fires for a refused lower limit only if the hold cannot be applied. Needs
  `ha.image.tag` at pg-ha 2.9.0 or later.

### Fixed

- **Agent alerts of different releases are separate alerts in Alertmanager.** The rules that
  aggregate the agent's metrics with `sum()` or `max()` dropped every label, so the same alert
  from two releases had identical labels: Alertmanager merged them into one page, which named
  one of the releases, and no route or inhibit rule could match on the namespace. Every
  alert in the agent `PrometheusRule` now carries `namespace` and `service`, and its summary
  names them. `PGHAPodResizeInfeasible`, `PGHAPodResizeStuck` and `PGHAServerTLSInactive` also
  carry `pod`: they fire once per affected pod, and each pod has its own hold. Thresholds and
  `for` durations are unchanged. An alert whose labels change and that is firing during the
  upgrade resolves and fires again under its new labels, after its hold.

## 2.11.0 - 2026-12-06

### Changed

- **pg-ha image 2.8.0.** `ha.image.tag` (and `etcd.rbac.bootstrapImage.tag`) default to
  `2.8.0-pg18`, which carries the agent's conf.d reload from #410.
- **A chart change to its own `archive_command` reaches PostgreSQL without restarting the pods.**
  The pg-ha agent now reloads PostgreSQL when the mounted `conf.d` changes, and the chart's
  pgBackRest `archive_command` line is left out of the `checksum/postgresql-config` pod
  annotation. A pod roll terminates the primary; a primary whose WAL archiving had stalled then
  lost its unarchived backlog, because the standby that promoted in its place had marked the
  streamed segments as done without archiving them. Changing `pgbackrest.stanza` still rolls
  the pods (it also changes the pgBackRest config and env), as do `archive_mode`, every other
  `conf.d` setting and an `archive_command` set in `postgresql.configuration`. The line leaves
  the checksum only with `ha.image.tag` at pg-ha 2.8.0 or later (or a custom tag); an older
  image has no reload, so with it the line still rolls the pods. The agent reloads only while
  its pod runs the StatefulSet's current template (the new `POD_REVISION` env, the pod's
  `controller-revision-hash`, equals `status.updateRevision`): the kubelet updates `conf.d` on
  pods the roll has not reached yet, and a change that comes with a template change, such as a
  new `pgbackrest.stanza` or `postgresql.tls.enabled=false`, waits for the roll instead of
  stalling archiving or turning `ssl` off on the old primary. The env changes the pod template,
  which falls inside the one-time roll below.
- **A chart release alone no longer restarts PostgreSQL.** `checksum/postgresql-config` and
  `checksum/pgbackrest-config` hash the ConfigMap data only. They hashed the whole rendered
  ConfigMap, whose labels carry the chart version, so every chart upgrade rolled the pods, the
  primary included, even when nothing in the configuration changed. A changed image tag or pod
  setting still rolls them. Upgrading to this release rolls the pods once, because both
  annotation values change.

### Fixed

- **WAL archiving no longer stalls on a duplicate `.partial`.** After a failover, the promoted
  node archives the old timeline's last segment as `<segment>.partial`. If the repository
  already held that name with different content (an earlier push from a node whose volume
  then went read-only), pgBackRest refused it with error 45 on every retry, and nothing after
  it was archived: point-in-time recovery stopped, backups timed out waiting for WAL, and
  `pg_wal` grew until the volume filled. `archive_command` now counts a duplicate `.partial` as
  archived and logs it; recovery never reads a `.partial`. A duplicate full segment still
  fails archiving. With the reload above, this reaches running pods without a roll.

## 2.10.0 - 2026-12-05

### Upgrade note

- **The upgrade rolls every PostgreSQL pod (#401).** The new probe defaults change the
  StatefulSet pod template, so `helm upgrade` restarts all pods, the primary included (a
  failover or switchover), even with no values changed. Schedule it like any rolling restart.
- **Probe overrides must be rescaled (#401).** The probe budget is
  `periodSeconds x failureThreshold`, and this release lowers the default periods:
  `postgresql.startupProbe.periodSeconds` 10 -> 2 and `postgresql.readinessProbe.periodSeconds`
  10 -> 5. If you override either `failureThreshold` without also setting `periodSeconds`, your
  budget shrinks by the same factor on upgrade: multiply a startup override by 5 and a
  readiness override by 2, or pin `periodSeconds: 10`. The startup budget bounds a standby's
  first clone, so an unrescaled override kills a long clone and restarts it in a loop.
  The reverse also applies: `startupProbe.failureThreshold` went 180 -> 900, so an override of
  `startupProbe.periodSeconds` alone (e.g. `10`) now gives five times the budget (9000s instead
  of 1800s); pin `failureThreshold: 180` with it, or drop the override.

### Changed

- **pg-ha image 2.7.0.** `ha.image.tag` (and `etcd.rbac.bootstrapImage.tag`) default to
  `2.7.0-pg18`, which carries the agent changes from #401, #404 and #406.
- **Faster first install and scale-up (#401).** A fresh 3-pod install measured 79s on KinD, mostly
  waiting rather than working:
  - The pg-ha image's `initdb` flushes with one `syncfs` instead of an fsync per file
    (`--sync-method=syncfs`; 10.1s -> 0.8s measured), and so do the agent's `pg_basebackup`
    clones and `pg_rewind`. Durability is unchanged: on a node kernel older than Linux 5.8
    (where `syncfs` does not report write errors), with `pg_wal` on its own mount, on a data filesystem other than ext2/3/4, xfs, btrfs or tmpfs (overlay from Linux 5.15; FUSE volumes may not flush on `syncfs`), behind a dangling tablespace link, when a clone's source has user tablespaces, or on a
    PostgreSQL major before 17 (no `--sync-method`), they keep the per-file fsync. `syncfs`
    flushes the whole filesystem: on storage that shares the node's root filesystem
    (local-path, hostPath, KinD/k3s) it also waits for other pods' writes, so the speedup is
    largest on dedicated block-device volumes. Takes effect with the next pg-ha image.
  - The agent reconciles as soon as it boots and its first lease election attempt has
    settled (at most one `reconcileInterval`), and re-checks 1s after a successful `initdb`, the
    start that follows it, or a clone, instead of waiting a full `reconcileInterval`. Start, promote, rejoin and restart keep
    the `reconcileInterval` cadence, so failover timing and the old primary's fencing margin are
    unchanged. Takes effect with the next pg-ha image.
  - `postgresql.startupProbe.periodSeconds` 10 -> 2, `timeoutSeconds` 5 -> 2 and
    `failureThreshold` 180 -> 900 (the same 1800s budget); `postgresql.readinessProbe.periodSeconds` 10 -> 5 and
    `failureThreshold` 6 -> 12 (the same 60s). Overrides: see the upgrade note above.
  - A forced single-node restart no longer kills crash recovery that outlasts
    `leaseDuration`. A restarted primary is never killed again while it has not answered (a second
    kill would discard its replay progress, and a postmaster blocked on hung storage ignores
    SIGKILL); the agent logs a warning every grace instead. A standby appearing meanwhile does not
    trigger a failover either: no standby can be proven to hold the WAL the primary is still
    replaying, so the warning leaves that choice to the operator. Takes effect with the next pg-ha image.

### Added

- **`ha.agent.monitoring.prometheusRule.leaderSampleMaxAgeSeconds` (#408).** The window and
  hold of `PGHAAgentMultipleLeaders`, default `0`: derived as max(60, 2 x `interval` +
  `scrapeTimeout` + 1) from the agent ServiceMonitor when it is enabled with an explicit
  interval (71s for the 30s/10s defaults), otherwise the rule stays as in 2.9.0. An explicit
  value must be 60-299, needs the agent ServiceMonitor enabled with an explicit `interval`, and
  must be more than 2 x `interval` + `scrapeTimeout`; an unset `scrapeTimeout` counts as the
  interval. The bundled agent rules select on the `service` label the Prometheus Operator adds to
  ServiceMonitor targets, so a PodMonitor or custom scrape config must set
  `service=<fullname>-headless` (e.g. by relabeling) for any of them to match; the window then
  stays `0` (unfiltered), because the chart cannot check it against that scrape interval.

### Fixed

- **A PITR restore's recovery target no longer makes clones promote themselves (#406).**
  pgBackRest leaves `recovery_target*` in `postgresql.auto.conf` after the restore promotes,
  pg_basebackup copied it to every clone, and standby mode honours it: a clone of a restored
  primary stopped at its first newer commit and, with `recovery_target_action = 'promote'`,
  became a second writer; the restored primary did the same once demoted. The agent now keeps
  the target only for the restore's own start (`recovery.signal` without `standby.signal`) and
  removes the `recovery_target*` settings before every other start, standby or primary.
  `recovery_target_timeline` goes too: a restore's timeline pin would keep a standby off every
  timeline a later failover creates. A restore that has not promoted yet keeps its target in
  standby mode too while its volume's restore record is unadopted (a PITR on a pod that does
  not hold the lease, or one interrupted mid-replay). Only chart-driven restores (the restore
  Job or `POST /v1/restore`, which write that record) get this exception; a manual restore must
  start with `recovery.signal` alone. A clone or rewind strips the copied `recovery_target*`
  settings directly (the copied `recovery.signal` and the record are removed best-effort), and a
  clone whose settings cannot be stripped is wiped and cloned again, so clones never inherit the
  target. `recovery_target*` settings made with
  `ALTER SYSTEM` are removed too. Takes effect with the pg-ha image that carries it
  (`ha.image.tag`).

- **`PGHAAgentMultipleLeaders` no longer pages on a failover across a Prometheus restart (#408).**
  Prometheus writes no staleness marker for a target it lost while it was itself down, so the
  old leader's last `is_leader=1` stayed visible for the 5m lookback beside the new leader's
  `1`, and the rule read two leaders. With a window (above) the rule counts each agent by its
  newest sample inside it (`last_over_time`), so the stale sample drops out, and one failed
  scrape of a live agent no longer drops it for an evaluation; an agent whose scrape target is
  gone (a deleted pod) still drops out at once (`and on(instance, job, pod) up`), so a rolling update
  that moves leadership twice does not page. The alert holds for the window
  instead of 1m, because the old leader's last sample keeps counting for up to that long after
  a failover; a real split-brain still fires, after the window.

  **Upgrade note.** With the agent ServiceMonitor enabled, these renders that worked on 2.9.0
  now fail, each with a message naming the fix:
  - `helm upgrade --reuse-values` from 2.9.0 with `ha.agent.monitoring.prometheusRule.enabled`:
    the new key is missing from the reused values. Use `--reset-then-reuse-values`, or set
    `leaderSampleMaxAgeSeconds: 0`. Without the agent ServiceMonitor the rule is unchanged and
    the missing key is not an error.
  - A `scrapeTimeout` longer than the `interval` (Prometheus rejects that scrape config, so the
    agent was never scraped), an `interval` or `scrapeTimeout` that is not a Prometheus duration
    (the ServiceMonitor CRD rejected it at apply time anyway; the schema now checks the pattern),
    or one longer than 24h.
  - An explicit `leaderSampleMaxAgeSeconds` with the agent ServiceMonitor off, or with its
    `interval` unset or zero: the chart cannot check the window against the scrape interval.
    Enable the agent ServiceMonitor with an explicit `interval`, or set it to `0`.
  - Not a failure: with the agent ServiceMonitor `interval` unset or zero, `scrapeTimeout` is now
    omitted from it too, so Prometheus's global timeout (capped at the interval) applies; a
    timeout longer than the global interval made Prometheus reject the scrape config.

- **A standby whose starts keep failing on its data is re-cloned once (#404).** Data that
  diverged on the same timeline number (two nodes promoted from one timeline) cannot start:
  recovery PANICs with `could not locate a valid checkpoint record`, and pg_rewind finds nothing
  to rewind, so the node crash-looped forever. After three starts in recovery die with a
  recovery-specific PANIC in the postmaster's stderr, the agent moves the standby's data
  directory aside to `<PGDATA>.unstartable-<timestamp>` and re-clones from the lease holder. The
  old copy is **kept**, whether or not the clone succeeds: it may hold WAL the leader never had,
  so check it and remove it by hand. Without free space for a second copy the re-clone is
  refused and pages, and while a kept copy exists no further automatic re-clone runs. An old
  primary that lost a dual promotion is re-cloned the same way, its data kept. A bad setting, an OOM kill, a full or failing volume, or a start while the agent
  is paused never counts. Whenever such a node keeps failing and is not being re-cloned, the
  agent sets `pg_ha_agent_standby_unstartable`, which the new `PGHAStandbyUnstartable` rule pages
  on. Every kept copy also sets `pg_ha_agent_unstartable_copies_kept`, paged by the new
  `PGHAUnstartableCopyKept` rule, so each automatic re-clone is reviewed. Needs a pg-ha image with
  the fix.

## 2.9.0 - 2026-11-29

### Added

- **SSE-KMS buckets for the `pg_dump` backup (#398).** `backup.s3.serverSideEncryption`
  (`""`, `AES256`, `aws:kms`) and `backup.s3.sseKmsKeyId` reach rclone in both the backup and
  the backup-validation Job. On a bucket that encrypts with KMS, by default or on request, an
  object's ETag is not its MD5, and rclone failed every run with `corrupted on transfer: md5
  hash differ`; `aws:kms` tells it to skip that comparison. On AWS an empty key id means
  `aws/s3`, so a bucket whose default is a customer-managed key sets that key's id too. A key
  id without `aws:kms` fails the render.
- **`backup.extraEnv` (#398)**, rendered on the backup and backup-validation containers, for
  rclone options the chart does not model. Names the chart or the scripts set, the libpq
  variables (every `PG*` name: one list reaches the validation Job's throwaway restore too),
  duplicates, unquoted non-string values, and a non-empty list with `backup.enabled=false`
  fail the render.

## 2.8.0 - 2026-11-24

### Changed

- **Agent-mode readiness is served by the agent over HTTP (#395).** The `postgresql`
  container's readiness probe is now `httpGet /readyz` on `agent-metrics` instead of an exec
  script that ran bash, `pg_isready` and up to three `psql` every 10s -- about 22m CPU per idle
  pod, more than the agent itself. The agent answers from the state its reconcile loop already
  observes: a primary is Ready; a standby only while its walreceiver is streaming (#186);
  NotReady while postgres does not answer on `127.0.0.1` (#350), while `max_connections`
  refuses the agent's own redial (clients exhausting it alone no longer make the pod NotReady:
  the agent holds a persistent session, where the exec probe dialled fresh), and while `postgresql.tls.enabled` is set and the server
  reports `ssl = off` (#335). `/readyz` also fails once the agent's last verdict is older than
  three reconcile intervals. Standalone mode keeps the exec probe.
- **The pg-ha image moves to 2.6.0** (`ha.image.tag` and `etcd.rbac.bootstrapImage.tag`:
  `2.6.0-pg18`). An agent-mode release with an older chart-scheme `ha.image.tag` now fails the
  render, since an older agent's `/readyz` answers 200 whenever its process is up.

## 2.7.2 - 2026-11-22

### Fixed

- **A controlled switchover lands on the pod you named, on any number of members (#389).**
  Before, the primary cleared `pg-ha/switchover-target` and released the lease, and every
  standby then contended for it, so with three or more members the switchover often promoted
  a standby other than the one requested. Now the primary first writes
  `pg-ha/switchover-handoff=<target>@<time>` on the marker and keeps serving. Every other member
  stops contending, and three reconcile intervals later (15s on defaults) the primary steps down
  as before. The write outage is unchanged. The stamp expires on its own (60s on defaults), so
  a target that dies mid-handoff delays the next failover by at most that, and the new primary
  removes it once it serves. While the stamp names it, a target that won the lease waits for a
  peer reporting more WAL to settle rather than releasing to a peer that cannot take the lease.
- **The pg-ha image moves to 2.5.1** (`ha.image.tag` and `etcd.rbac.bootstrapImage.tag`:
  `2.5.1-pg18`), which carries the fix.

## 2.7.1 - 2026-11-20

### Fixed

- **The pg-ha image pins the `postgres` user to uid 101 / gid 103.** The chart runs as
  `runAsUser: 101` with `fsGroup: 103` and chowns PGDATA to `101:103`, but the image left the
  account to the Debian `postgresql-common` package. That package now creates it through
  `systemd-sysusers`, which allocated uid/gid 994, so a fresh build failed in every pod with
  `initdb: could not look up effective user ID 101: user does not exist`. The Dockerfile now
  creates the group and user explicitly before installing PostgreSQL, and the build fails if
  the install leaves them anywhere else. Images already published are not affected; the fix
  matters for the next image build.
- **The pgBackRest restore drill starts its throwaway PostgreSQL with a 0700 data directory.**
  `pgbackrest restore` sets the restored directory to the mode the backup manifest recorded for
  the live PGDATA. A backup taken while that directory carried group-write (the kubelet's
  `fsGroup` bits) restored a directory PostgreSQL refuses ("data directory ... has invalid
  permissions"), and the validation Job failed. The script now logs the restored mode and sets
  the directory to 0700 before `pg_ctl start`. A postmaster that exits during startup is now
  reported as an exit; the message no longer claims it waited out `recoveryTimeout`.

### Changed

- **The pg-ha image builds the agent with Go 1.26.11**, fixing GO-2026-6859 (net/http
  MaxBytesReader header race), which `govulncheck` reports in the agent's dependency graph.
  No behaviour change.

## 2.7.0 - 2026-11-07

### Added

- **Standby sizing with in-place resize on a role change (#386).** New
  `postgresql.standbyResources` and `pgbackrest.standbyResources`, both empty by default. Empty
  means one size and a render identical to before. When set:
  - The StatefulSet template carries the standby size.
  - The pg-ha agent resizes its own pod in place through `pods/resize`, without a restart. It
    raises the pod to `resources` on the tick it promotes, and whenever it serves read-write
    with the lease. It lowers the pod once it runs as a standby again.
  - postgresql and the pgbackrest sidecar move together. The backup CronJob only execs into the
    primary's sidecar, so standbys can run it small.
  - A raise the node cannot fit never blocks a promotion. It is reported by an Error log line,
    `pg_ha_agent_pod_resize_pending` / `pg_ha_agent_pod_resize_infeasible`, and the new
    `PGHAPodResizeInfeasible` alert. Any other resize left pending for 15m (`Deferred` on a full
    node, a lowered memory limit the kubelet will not apply) fires `PGHAPodResizeStuck`.
  - The render fails without agent mode, below Kubernetes 1.34 (1.33 cannot lower a memory limit
    in place, so a demoted primary would never shrink), on a pg-ha image older than 2.5.0, or on
    a size without cpu and memory under both requests and limits.
  - The agent's Role gains `patch` on `pods/resize`, scoped to the StatefulSet's pods, only with
    the feature on.
  - Opt in only when standbys serve no reads. pgpool load-balances reads to the standbys, so
    `standbyResources` with `pgpool.enabled` fails the render unless
    `postgresql.standbyResourcesAcknowledgeReads: true` (every standby tagged
    `pg-ha/noloadbalance`, or reads at the standby size intended).
- **The pg-ha image moves to 2.5.0** (`ha.image.tag` and `etcd.rbac.bootstrapImage.tag`:
  `2.5.0-pg18`). It carries the #386 resize and puts the #275 member tags into effect.

- **Per-member tags: `pg-ha/nofailover` and `pg-ha/noloadbalance` (#275).** These are
  Patroni's `nofailover` and `noloadbalance` tags, as comma-separated pod-name lists on the
  `<fullname>-primary` marker ConfigMap. They take one node out of the election, or out of read
  routing, without pausing the cluster:
  - A `nofailover` standby stops contending for the leader lease and releases it instead of
    promoting if it holds it. Peers do not rank it as a handoff target, and a switchover to it
    is refused.
  - A tagged node that is already the primary keeps the role, and the node the marker records
    as primary still resumes it after a restart.
  - A `noloadbalance` standby is labeled `pg-role=standby-noloadbalance`, so it leaves the
    `-readonly` Service and pgpool's read backend. It still replicates and can still be failed
    over to.

  The tags live on the marker, which the agent owns, so they survive pod restarts and chart
  upgrades. `GET /v1/cluster` lists them. They need the pg-ha image at 2.5.0 or later, which
  this release pins. Older agents ignore them.

### Fixed

- **A missing `ha.agent` duration fails the render instead of running on a hidden default
  (#367).** `leaseDuration`, `renewDeadline`, `retryPeriod`, `reconcileInterval` and
  `saturationGrace` reached the agent through a helper that substituted a default written into
  the template when the key was absent, a second copy of `values.yaml`'s that had to agree by
  hand. A key removed with `--set ha.agent.<key>=null` (Helm deletes a nulled key), or nulled in a
  values file, rendered silently on that copy. Now an absent key fails the render with a message
  naming it, and `values.yaml` holds the only default. An explicit empty value fails as before
  ("not a Go duration"), the deprecated `repmgr.agent.*` spelling still works, and standalone
  (`ha.enabled: false`) is unaffected. **Upgrade note:** a release that nulls one of these keys
  must set it or drop the override, and `helm upgrade --reuse-values` from a release older than
  2.5.0 now fails on `saturationGrace` (Helm renders on the old chart's `values.yaml`, which lacks
  it): use `--reset-then-reuse-values` or set the key.

- **pgpool's check-role reserve counts the pod a rollout surges (#368).** The
  `pgpool.reservedConnections` minimum was sized on `pgpool.replicaCount` alone, but the pgpool
  Deployment rolls with `maxSurge: 1, maxUnavailable: 0`, so every rollout (an image bump, a
  config change, the roll a chart upgrade brings) briefly runs one pod more, and that pod logs in
  as the check role too. On a node at `max_connections` its health or streaming check could get
  `53300` from the exhausted reserve and pgpool would detach the backend, the failure the reserve
  exists to prevent. The minimum is now `2 x (replicaCount + 1) + 1`, or `3 x (replicaCount + 1)
  + 1` with `pgpool.metrics.enabled`. The default stays `7`: it covers 2 pgpool replicas, or 1
  with metrics, so the default install (1 replica) renders the same and restarts nothing. **An
  install at `7` with 3 pgpool replicas, or 2 with metrics, now fails to render** with a message
  naming the value it needs; raise `pgpool.reservedConnections` (it needs a PostgreSQL restart,
  so the database pods roll once).

## 2.6.0 - 2026-10-20

### Changed

- **pg-ha image 2.4.0 builds the agent with Go 1.26.10**, fixing GO-2026-6809 (crypto/x509
  certificate verification), which `govulncheck` reports as reachable from the agent's TLS
  paths. No behaviour change.
- **pg-ha image 2.3.0: the agent's writes run on a connection of their own (#371).** The
  transport introduced in 2.5.0 kept one session per node and ran every statement on it,
  serialised. Statements that change state -- `CHECKPOINT` for the durable-timeline repair,
  `ALTER SYSTEM` + `pg_reload_conf()` for synchronized standby slots, slot create/drop -- now
  run on a connection dialled for the statement and closed after it, shown as
  `application_name = pg-ha-agent-write` while it runs. Reads keep the cached session
  (`pg-ha-agent`), so a probe can only ever queue behind another read, never behind a
  restartpoint flushing dirty buffers; a deadline-cut `CHECKPOINT` no longer takes the cached
  session down with it (one redial per overrun before); and a write is never re-sent after a
  lost reply by construction. On today's agent every statement already runs on the reconcile
  goroutine, so no probe was actually starved -- this makes the transport correct for the next
  caller on another goroutine and removes the redial. The persistent session count, and so the
  `superuser_reserved_connections` formula (one per node + 3), is unchanged; the write draws
  briefly from the +3 headroom and a 53300 there is logged and retried, never read as a node
  state. `ha.image.tag` and the etcd bootstrap image move to `2.3.0-pg18`. **The pods roll once.**

### Fixed

- **pgpool follows a password rotated in the release Secret (#366).** `pool_passwd` was rendered
  once, at pod start, from an env snapshot of the Secret, and nothing tied the pod template to
  that Secret: a rotated `password`, `pgpool-check-password` or `app-password` (edited in place
  when chart-generated, which is the only way to rotate one, or changed in
  `postgresql.existingSecret`) reached pgpool only through a restart nobody announced, and since
  the PCP probes of 2.5.0 (#365) the pod stayed Ready while every login through it failed. The
  Secret is now mounted into the pgpool pod as files, which the kubelet keeps current, and a loop
  in the pgpool container (`pgpool.passwordSync`, on by default, part of the default
  `pgpool.command`) rewrites `pool_passwd` in place when they change and tells pgpool to
  reload (`pcp_reload_config`), after which every pgpool process reopens the file (a process
  that already read it keeps serving its buffered copy until then), so the new value is live
  on the next login with no restart. A changed value is switched in only once it authenticates against
  backend 0 as that role, so the Secret and the database can be rotated in either order and
  pgpool keeps the working password in between; the wait and the switch are `[pool_passwd]`
  lines in the pgpool container log. `pool_passwd` is no longer a key of the pgpool ConfigMap,
  and the init container reads the Secret as files instead of taking the three passwords as
  env. **The pgpool pods roll once.** A custom `pgpool.command` now fails the render unless
  `pgpool.passwordSync.enabled=false` is set alongside it, as `pgpool.reattach.enabled` already
  does. The metrics sidecar (`pgpool.metrics`) is unaffected by a rotation: `pool_hba.conf`
  trusts localhost, so the password it holds in env is never checked, and its sessions reach
  the backends through `pool_passwd` like any other.
- **pgaudit no longer sees chart-managed passwords (#369).** The agent's managed-role SQL and
  its md5→scram re-hash hoisted the SCRAM verifier into a session GUC (`SET myvars.role_secret
  = ...`) so `log_statement` could not see it; pgaudit logs a `SET` verbatim under `misc`,
  `misc_set` and `all`, verifier included. pgaudit redacts the password of `CREATE ROLE` /
  `ALTER ROLE` in every class, so that is now the only statement a secret travels in: the DO
  block provisions the role without a password and one top-level `ALTER ROLE ... WITH PASSWORD`
  follows it (pg-ha image 2.4.0); the re-hash moves its md5 gate client-side (`\gset` + `\if`)
  and does the same. The standalone postStart hook, which sends the plaintext, is restructured
  identically. Statement logging, error echo and `pg_stat_statements` tracking are still
  lowered first, as before.
- **One managed-role DO block for the agent and the standalone hook (#372).** The hook ran its
  own two-role copy of the agent's SQL, held in step only by a list of `format()` needles.
  With the password out of the block it is now byte-identical in both places (`managedRoleDO`
  in the agent, `pg.managedRoleDO` in the chart, included once per role), and the render tests
  compare the whole block in both directions, so nothing inside it can drift.
- **A PCP credential fault no longer restarts pgpool in a loop (#375).** Since 2.5.0 the pgpool
  probes authenticate over PCP, with the user parsed out of `pcp.conf` by `cut -d: -f1`. A PCP
  admin username containing `:` (which `pcp.conf`, `user:md5` per line and split at the first
  `:`, can never carry), or any other `pcp.conf`/`.pcppass` disagreement, therefore failed
  liveness on every check and the kubelet restarted every replica in a loop, taking the pooled
  endpoint down -- a fault that before 2.5.0 only stalled the re-attach loop. Now: a `:` or
  newline in the admin username is refused at render time (`pgpool.admin.username`, schema and
  template guard) and at boot by the init container for an existing Secret; the username is
  written to its own file instead of being parsed back out of `pcp.conf`; and the probes tell
  "PCP is not answering" (still a failure, still a restart after ~60 s) from "pgpool answered
  and refused the credentials" (pgpool's `authentication failed for user ...`), which
  leaves both probes passing -- pgpool is alive, and a restart cannot mint a credential -- and
  is logged once per episode as `[probe] PCP authentication failed ...` in the pgpool
  container log, with a `[probe] PCP authentication works again` line when it clears. The
  re-attach loop and both probes now share one PCP prelude (`pg.pgpoolPcpPrelude`). pgpool
  rolls once on upgrade (Deployment template change).
- **pgpool readiness now sees an unreachable primary (#374).** The 2.5.0 readiness clause
  "node 0 is up or waiting" could never be false: node 0 is
  `ALWAYS_PRIMARY|DISALLOW_TO_FAILOVER`, so pgpool never marks it down, and with the primary
  gone pgpool stayed Ready and in the Service while every session failed. Readiness now asks
  backend 0 directly with `pg_isready` (a startup packet: no session, no auth, no reserve slot;
  rc 0 only, so a primary in crash recovery counts as unavailable), reading its host and port
  from the rendered `pgpool.conf` (the RW Service in HA, pod 0 in standalone). With the probe's
  6 failures 10 s apart, an ordinary failover (the agent re-points the RW Service in ~20-40 s)
  never empties the pgpool endpoints; a primary unreachable for ~60 s does, which is what the
  README has described since 2.5.0 and is now true.
- **The standalone postStart hook no longer kills a node whose crash recovery outlasts 300 s
  (#370, #358).** Kubernetes starts no probe until postStart returns and puts no timeout on an
  exec hook, so the hook's fixed 300-iteration wait was the only bound on a standalone start: a
  crash recovery longer than ~5 min was killed mid-replay, replayed from the same point and was
  killed again. The hook now waits the startup probe's own budget on the wall clock
  (`postgresql.startupProbe.periodSeconds x failureThreshold`, 1800 s by default, never below
  300 s so a first boot cannot be cut mid-initdb) -- a server it gives up on is one the startup
  probe would have killed at the same moment, and `failureThreshold`, already the documented
  crash-recovery knob, tunes both. It writes a progress line every 30 s and its outcome (how
  long it waited, what it applied) to the container log through PID 1's stderr, so `kubectl
  logs` shows it; the pre-#365 silent `exit 0` that left `postgresql.pgHba` rules unapplied
  (#358) is not reinstated, and exhausting the budget still fails the hook with a message that
  names the knob. A failed `pg_reload_conf()` is now reported (not fatal).
- **Scaling `postgresql.replicaCount` no longer restarts any PostgreSQL pod (#373).** Two
  things in the pod spec moved with the node count, and each one rolled every pod, the primary
  included, on every scale. `superuser_reserved_connections` was derived from
  `replicaCount + 1 + 3` and rendered into the checksummed PostgreSQL ConfigMap; it is now its
  own value, `ha.superuserReservedConnections` (default 8, at least `replicaCount + 1 + 3`,
  render-enforced), exactly as `pgpool.reservedConnections` already works and for the same
  reason: the setting needs a PostgreSQL restart. Scaling within the value changes nothing in
  the config; scaling past it fails the render with a message naming the knob. And the agent's
  `REPMGR_NODE_COUNT` env was `replicaCount + 1`; **pg-ha image 2.4.0** reads `spec.replicas`
  of its own StatefulSet each tick instead (the Role gains `get` on that one object), so the
  pod spec no longer mentions the node count at all and a scale is just the StatefulSet adding
  or trimming the top ordinal -- no revision change, no restart. That also removes the
  stale-count window the old env had: every agent, the primary first, sees the new count on
  the tick after the scale, instead of the primary learning it last when the rollout reached
  it. The env is still honoured as a fallback until the first successful read, and a chart
  paired with an older image tag (which requires the env to boot) fails the render.
  **Upgrade notes:** the upgrade to 2.6.0 itself rolls the PostgreSQL pods once -- the rendered
  reserve moves from `replicaCount + 4` to 8 (5 to 8 at the default `replicaCount: 1`), the
  env leaves the pod spec, and the image tag moves -- and at the default `max_connections` of
  100 the reserves leave 85 application slots with pgpool instead of 88. After it, scaling
  `postgresql.replicaCount` up to 4 rolls nothing; past 4 raise `ha.superuserReservedConnections`
  first (that one is a restart, which is why it is a value and not a derivation).

## 2.5.0 - 2026-10-13

### Upgrade notes

- **With `postgresql.existingSecret`, add two keys to that Secret before upgrading**:
  `app-password` and `pgpool-check-password` (or point `postgresql.existingSecret.appPasswordKey`
  / `pgpoolCheckPasswordKey` at existing keys). Helm cannot see that Secret, so the render passes
  without them. The first PostgreSQL pod the rollout replaces then stays in
  `CreateContainerConfigError` (`couldn't find key app-password in Secret ...`) and the rollout
  stalls; in HA the other pods keep serving. The new pgpool pod fails the same way while the old
  ones keep serving. Generated Secrets get both keys automatically.
- **pg-ha image 2.2.0 requires chart 2.5.0 or newer.** The agent now requires `APP_USER`,
  `APP_PASSWORD`, `PGPOOL_CHECK_USER`, `PGPOOL_CHECK_PASSWORD`, `POSTGRES_USER` and `POSTGRES_DB`,
  which only this chart supplies. Setting `ha.image.tag` to 2.2.0 on an older chart crash-loops
  every pod; upgrade the chart instead, which pins the tag.
- **Two new roles are created on upgrade: `app_user` (`postgresql.app.username`) and
  `pgpool_check` (`pgpool.checkUser.username`).** Both are plain `LOGIN` roles, marked with
  `COMMENT ON ROLE ... IS 'managed by the pg chart'`, and the chart re-asserts their definition on
  every primary start: no superuser or other elevated attribute, the password from the release
  Secret. **A role that already exists under one of these names without that mark is left
  untouched, and provisioning stops**: in HA the agent logs the error once and new pgpool pods
  wait; in standalone the postStart hook fails, so the PostgreSQL container restarts until it is
  resolved. Rename the chart value, or hand the role over with
  `COMMENT ON ROLE <name> IS 'managed by the pg chart'` (it is then converted). A name that
  collides with `postgresql.username`, `ha.username`, the monitoring user or a
  `postgresql.roles[]` entry is refused at render time, and so are `all`, `public`, `none` and
  names starting with `pg_` (PostgreSQL refuses them as role names, and pg_hba reads `all` as
  every user). In HA the agent provisions them once the
  node is observed as a primary (not on the promotion tick itself, while it may still be in
  recovery). Provisioning turns `pg_stat_statements` tracking off for its own session before any
  password or verifier is sent, so neither is recorded even with `track = all`. A marked role
  moved from one kind to the other loses the other kind's privileges (`pg_monitor` and the
  reserved slots, or `CREATE` on `public` in the `postgres` database).
- **`app_user` becomes the owner of `postgresql.database`, unless that is `postgres` (the
  default).** The maintenance database keeps its owner: whoever owns it could drop it or set
  per-database settings that every superuser session there inherits. On `postgres`, `app_user`
  gets `CONNECT` and `USAGE, CREATE` on schema `public` instead. Either way, objects already
  in the database keep their current owner, so give `app_user` access to them (`GRANT`, or
  `REASSIGN OWNED BY` the superuser when it owns the database) before you point applications at
  it. Until you do, applications keep working as `postgresql.username`. Nothing forces them to
  switch. A `postgresql.databases[]` entry that gives a non-`postgres` `postgresql.database`
  another owner is refused at render time.
- **PostgreSQL 16 or newer is required** when `postgresql.majorVersion` is set (both images ship
  18). `postgresql.configuration.superuser_reserved_connections` and `reserved_connections` are
  now refused. The chart owns both, and `max_connections` must exceed their sum. With pgpool,
  `pgpool.reservedConnections` (default 7) must be at least `2 x pgpool.replicaCount + 1`, or
  `3 x pgpool.replicaCount + 1` with `pgpool.metrics.enabled`, so more than 3 pgpool replicas (2
  with metrics) need it raised.
- **Non-superuser roles get fewer slots.** The reserves grow from PostgreSQL's 3 to one per node
  plus 3, plus `pgpool.reservedConnections` (7) with pgpool: 13 on a 3-node cluster with pgpool,
  so non-superuser logins get 87 of the default 100 `max_connections` instead of 97. Raise
  `max_connections` if a cluster already runs near the limit.
- **HA: a fresh native initialisation refuses a missing or empty `/etc/postgresql/conf.d`.** The
  chart mounts it on every install now (it carries `reserved-connections.conf`), so this only
  affects a hand-edited StatefulSet or a broken ConfigMap mount; before, the agent initialised the
  cluster without the include and the connection reserves were silently absent on every node.
- **The pods roll once** (new configuration, environment and image), and so does pgpool. Each new
  pgpool pod waits in its `wait-check-role` init container until the agent on the primary (or the
  standalone postStart hook) has created `pgpool_check`. The old pgpool pods keep serving until
  then.

### Added

- **Connection reserves, so a full node stays observable.** A chart-owned
  `reserved-connections.conf` sets `superuser_reserved_connections` to one slot per node plus 3
  (every agent holds one session to every node; standalone keeps PostgreSQL's 3), and
  `reserved_connections` to `pgpool.reservedConnections` (default 7, at least
  `2 x pgpool.replicaCount + 1`, `3 x` with metrics), for pgpool's checks and exporter. That is a
  value of its own because the
  setting needs a PostgreSQL restart: deriving it from `pgpool.replicaCount` would roll every
  database pod on a pgpool scale. Applications get the rest. The postgresql ConfigMap therefore
  renders on every install.
- **`postgresql.app`: a non-superuser application role** that owns `postgresql.database` (on
  `postgres`, the default, it gets `CONNECT` and `USAGE, CREATE` on schema `public` instead). All
  superusers share one emergency pool (`superuser_reserved_connections`), so an application
  logged in as the superuser can use up the slots the agent needs. Point applications at
  `app_user` through pgpool, which now accepts it, or directly. The password is in the release
  Secret under `app-password`.
- **`pgpool.checkUser`: pgpool's health and streaming checks no longer log in as the superuser.**
  The check role has `pg_monitor` and `pg_use_reserved_connections`, so the checks draw from
  `reserved_connections`. When application sessions fill a node, its health check still passes
  and pgpool does not detach it. With `postgresql.tls.clientCertAuth`, the check role is exempt
  from the client-certificate requirement like the other internal users (password over TLS),
  since pgpool's backend connections present no client certificate.
- **The agent treats `too many clients` (SQLSTATE 53300) as proof that a node is alive.** A full
  primary is not stepped down by self-health for up to `ha.agent.saturationGrace` (default 2m):
  before, a primary whose connections ran out for `LeaseDuration` was SIGQUIT'd and failed over as
  if wedged. The grace is bounded because a primary whose slots are all held by sessions stuck on
  hung storage refuses connections the same way; past it, the node counts as not running again
  and the ordinary self-health step-down applies. The grace runs from the FIRST refusal of an
  episode, and the episode ends only on positive evidence: a successful probe, or a restart (the
  local postmaster no longer running; for a peer, every TCP connection attempt refused). Timeouts between
  refusals neither count as alive nor restart the clock, so a node alternating between refusals
  and timeouts cannot renew it forever. A lease-holding standby that stays full past the grace
  releases the Lease instead of waiting for a free slot. A lease-holding standby waits up to
  `ha.agent.saturationGrace` before promoting past a full peer whose position it cannot read, including
  on ticks where that peer times out instead of refusing, unless that peer's fresh gossip shows it
  is not ahead (only when both positions are known). A full node gossips neither its last-checkpoint LSN nor its
  checkpoint timeline, which can lag a promotion, for the whole episode, including the ticks where
  its own probe times out instead of being refused. New gauges: `pg_ha_agent_local_saturated`,
  `pg_ha_agent_peers_saturated`.

### Changed

- **pg-ha image 2.2.0 builds the agent with Go 1.26.9 and golang.org/x/net v0.60.0**, fixing
  the standard-library and x/net vulnerabilities GO-2026-6599 through GO-2026-6617 (net/http,
  net/textproto, crypto/tls, html/template) that Go 1.25 has no release for.
- **Fresh standalone installs load conf.d settings at the first server start.** On a new volume
  `postgresql.conf` does not exist yet when the `setup-config` init container runs, so
  `include_dir` used to be appended by the postStart hook after PostgreSQL had started. Settings
  that only apply at server start -- `max_connections`, `shared_buffers`, `wal_level`,
  `reserved_connections` and every other postmaster-level key in `postgresql.configuration` or a
  chart-owned conf.d file -- then stayed at PostgreSQL's defaults until the pod's next restart.
  A script mounted into `/docker-entrypoint-initdb.d` now adds `include_dir` after `initdb` and
  before that first start; `setup-config` keeps covering every later start. HA installs are
  unaffected (the agent wires `include_dir` before starting PostgreSQL).

- **The standalone postStart hook runs against the real server only.** On first boot the official
  image starts a temporary server, socket-only, before it creates `postgresql.database`, and the
  hook's socket `pg_isready` gate answered for it. The `postgresql.pgHba` step's `SHOW hba_file`
  then failed (database not there yet) and the rules were silently skipped -- a fresh install could
  come up without its declared pg_hba entries. The whole hook (pgHba, reload, managed roles) now
  waits for loopback TCP and `postgresql.database` accepting a session, up to 300s, and fails
  loudly if the server never gets there.

- **pgpool's liveness and readiness probes ask pgpool over PCP instead of running `SELECT 1`
  through it.** A session through pgpool leaves a cached backend connection in one of its
  children, whatever the role. On a node at `max_connections` that connection came out of a
  reserve and stayed there: the probes logged in as the superuser and so took
  `superuser_reserved_connections` slots from the agent. Now readiness requires node 0 (the
  primary, the write path) to be up or waiting and at least one pgpool child to be free
  (`pcp_proc_info`, still no session), so a pgpool whose children are all busy or hung leaves the
  Service as before; liveness fails only when PCP stops answering or every backend is marked down
  (the #122 wedge), and never restarts a pgpool that is merely saturated. A detached read backend still never makes
  pgpool unready (#361). The pgpool metrics exporter logs in as `pgpool_check` instead of the
  superuser for the same reason: its one session (pgpool2_exporter caps its pool at one
  connection) makes pgpool connect to every backend, and those connections now come from
  `reserved_connections`, so pgpool metrics keep working on a full node. Unlike before, an unreachable primary that pgpool still lists as up no
  longer makes pgpool unready: sessions fail with pgpool's error instead of being refused by an
  empty Service.

- **pg-ha image 2.2.0: the agent probes over persistent connections (#364).** Every probe used to
  be a fresh `psql` process, and `psql` on the image's PATH is Debian's Perl wrapper, so each of
  the six to nine probes per tick paid a Perl start, a psql start, a TCP connect, authentication
  and a backend fork -- measured at ~0.6 CPU core per *idle* pod on slow vCPUs, an idle tax that
  scales with tenant count. The agent now keeps one connection per node across ticks (every query
  under the per-probe deadline; re-dialled on a connection failure, kept on an ordinary SQL error;
  one in-call retry on a fresh dial when a reused socket fails, with `TCP_USER_TIMEOUT` failing a
  socket to a vanished peer within 5s so that retry still fits the deadline; connections idle for
  5 minutes, such as to a scaled-down ordinal, are closed; sessions are terminated cleanly on
  shutdown). An open session is not affected when the node reaches `max_connections`. Failover
  and fencing timings are unchanged; the sessions appear as `application_name = pg-ha-agent` in
  `pg_stat_activity`, one from each agent on every node. `ha.image.tag` and the etcd bootstrap
  image move to `2.2.0-pg18`.

### Fixed

- **A standby that has just followed a new timeline can be promoted right away.** The agent
  forces a restartpoint so the standby's control file records the timeline it streams; the check
  ran at most every 15s, so a primary lost within that window after the standby began streaming
  its timeline left a caught-up standby refusing to promote on the timeline highwater guard, with
  no walreceiver left to trigger the repair later. The timeline is now read on every reconcile tick
  and the restartpoint forced on the first tick that sees it lag; only repeated restartpoints are
  backed off.

## 2.4.1 - 2026-10-08

### Changed

- **Vendored etcd subchart 0.1.15 (#271 follow-up).** No behaviour change: etcd 0.1.14's
  `values.schema.json` was changed in place (it now validates `etcd.resources` and
  `etcd.rbac.resources` like every other chart), and a subchart whose content moves must move
  its version, so the vendored package is `etcd-0.1.15.tgz` and `dependencies[].version` says so.

## 2.4.0 - 2026-10-08

### Fixed

- **PgPool no longer goes down with the only standby (#361).** The RO backend
  (`<fullname>-readonly`) is now detachable: every new PgPool session first connects to every
  attached backend, so an RO Service with no ready endpoint (one unready standby, a `Parallel`
  rollout) stalled every session on that connect, and on a CNI that drops rather than rejects
  the stall outlived the probes and the kubelet restarted PgPool in a loop -- writes down for
  75 minutes with a healthy primary. The health check now detaches the backend (a session's own
  connect failure does not; pgpool only marks the node down for that child) and reads fall
  through to the primary. Health-check defaults shrink to `period: 5`, `timeout: 5`,
  `maxRetries: 2`, `retryDelay: 1`: detach in ~22 s worst case instead of ~5.5 min, inside the
  60 s liveness budget. The detach kills the children holding a connection to that backend, so
  in-flight sessions see one `server closed the connection unexpectedly` and reconnect -- the
  trade for not stalling every session until the standby returns. The RW backend keeps
  `DISALLOW_TO_FAILOVER`, and the standalone primary gains it (detaching the only primary never
  helped; now the first session after its restart simply works). The probes pin their
  `SELECT 1` to the primary. **The pgpool pods roll once.**

### Added

- **`pgpool.reattach` (#361).** PgPool never health-checks a backend it has detached, and its
  `auto_failback` matches `backend_application_name` against `pg_stat_replication`, where the
  agent names standbys by pod, so a Service backend never comes back on its own. The pgpool
  container runs a sibling loop (every `pgpool.reattach.interval` seconds, default 10) that
  re-attaches with `pcp_attach_node` any backend reported `down` once it answers `pg_isready`,
  using a 0600 `.pcppass` the init container writes beside `pcp.conf`. It is part of the default
  `pgpool.command`; setting `pgpool.command` with it enabled fails the render. PCP failures are
  logged once per episode rather than swallowed. It re-attaches a node detached by hand with
  `pcp_detach_node` too (membership is the agent's; disable the loop for PgPool-level manual
  control). The admin password is normalised once for `pcp.conf` and `.pcppass` (a trailing
  newline from an `echo`-written Secret no longer breaks PCP auth); a newline inside it fails
  the init container with the fix named.

### Changed

- **Every `resources` block is validated by `values.schema.json` (#271).** The 13 blocks the
  templates read are declared through one shared definition: `requests`/`limits` only (a typo'd
  `reqests:` is rejected instead of rendering a silently resource-less container), a scalar fails
  the render naming the path instead of reaching the API server, and quantities stay string or
  number with the key set open, so `cpu: 1`, `cpu: "100m"`, `memory: 1Gi` and extended resources
  (`nvidia.com/gpu`, `hugepages-2Mi`) all render as before. No default or template changed.



## 2.3.0 - 2026-10-05

### Added

- **RPO gate on automatic failover: `ha.agent.maximumLagOnFailover` (#273).** The election
  promotes the most-advanced reachable standby; without a bound that standby can still be far
  behind the lost primary, so an asymmetric outage accepted unbounded data loss. With the gate
  set (bytes; Patroni's `maximum_lag_on_failover`), the lease holder records its write position
  on the `<fullname>-primary` marker on every tick it serves (paused or not; dropped on a
  timeline advance), and a lease-holding standby that trails it by more refuses to promote and
  releases the lease -- the cluster waits for a closer standby or the returning primary.
  `pg_ha_agent_promotions_refused_lag_total` counts refusals and `PGHAAgentPromotionRefusedLag`
  fires on them (with the PrometheusRule enabled and the agent scraped). The explicit acceptance of the loss is a new annotation,
  `pg-ha/accept-failover-lag=<pod>` on the marker (one-shot; names the refusing, most-advanced
  standby, which then promotes); a pending `pg-ha/switchover-target` is never read as one. Default `0`
  (off): no behaviour or marker-traffic change unless set. Ships in the pg-ha image at 2.1.0,
  which this release pins; setting the knob against an older `ha.image.tag` fails the render.
  The agent's Role gains `patch` on the one marker ConfigMap (the position is recorded by an
  RFC 6902 JSON patch fenced to the recorded primary and timeline, the acceptance cleared by a
  merge patch; neither races an operator's annotation edit); a BYO Role must grant it too.
  A recorded position that does not parse makes the gate refuse (fail closed), like every
  other malformed marker field.

## 2.2.1 - 2026-09-26

### Fixed

- **The startup and readiness probes no longer count the bootstrap's transient postmaster
  (#350).** `pg_isready` now asks loopback TCP (`-h 127.0.0.1`), which the socket-only
  postmaster `entrypoint.sh` runs while creating the cluster -- and the stock image's init-time
  server in standalone mode -- never open. Before, a fresh install reported Ready mid-bootstrap
  with the bootstrap-only `pg_hba.conf` still on disk (the `config` suite's
  `pg_hba contains custom entry` flake), blipped NotReady when that postmaster was stopped, and
  had its startup grace retired -- liveness armed -- while the agent was still inside the
  bootstrap exec. The readiness probe's `psql` role and TLS checks stay on the unix socket. A
  `postgresql.configuration.listen_addresses` without IPv4 loopback (`*`, `0.0.0.0`,
  `localhost` or `127.0.0.1`; an IPv6-only `::`/`::1` does not count, PostgreSQL binds it
  `IPV6_V6ONLY`) now fails the render: the probes and the HA agent's self-connection both
  need it. Pods roll once for the probe change.

## 2.2.0 - 2026-09-25

### Changed

- **The pg_dump backup path uses rclone instead of the MinIO client (#353).** MinIO withdrew
  its images from Docker Hub and then quay.io and took dl.min.io down, so no `backup.mc.image`
  could pull (2.1.1's quay move lasted a week). The backup and validation Jobs now copy the
  `rclone` binary and its CA bundle out of `backup.rclone.image` (default `rclone/rclone`)
  and drive S3 through rclone's environment-defined remote: credentials never in argv (#167),
  never percent-encoded (#221). `backup.mc.*` is removed and any value under it fails the
  render naming the new key. Behaviour is unchanged -- staged upload, streamed integrity
  check, atomic publish, release-scoped retention -- except that retention and the stale-stage
  sweep now stop at the release directory (`--max-depth 1`) instead of recursing into it, and
  the installer init container no longer runs as root. New `backup.s3.provider` (default
  `Other`) and `backup.s3.region`: Amazon S3 needs `provider: AWS` plus the bucket's region,
  which rclone does not auto-detect the way mc did. The KinD suites' S3 server moved to
  `bitnamilegacy/minio`.

### Fixed

- **A stale `postmaster.pid` no longer blocks `StartLocal` forever after a hard power-off
  (#346).** PostgreSQL's own stale-lock check is `kill(pid, 0)`, and on Linux that also
  succeeds for a bare thread ID -- after a node power-off the container restarts with the
  agent as PID 1, and one of its Go runtime threads can land on the very TID the previous
  incarnation's postmaster recorded, so postgres refused to start ("lock file
  \"postmaster.pid\" already exists") on every reconcile tick, leaving the lease holder
  down and its standbys unable to follow. Before a fresh start the agent now removes the
  file when it is provably stale: the agent spawned no postmaster in this incarnation and
  no process named `postgres` exists in the PID namespace (thread IDs do not appear in a
  `/proc` scan, and any surviving backend of a killed postmaster does -- and keeps the
  file). The clear also runs before pg_rewind on the rejoin path, whose `postgres
  --single` crash-recovery step applies the same defeated stale-lock check -- without it a
  hard-powered-off ex-primary paid three failed rewinds and a full re-clone for a provably
  stale file. Unreaped postgres zombies (this PID-1 agent has no reaper) do not count as
  alive, so one SIGKILL fence cannot disarm the clear for the rest of the incarnation. The
  same thread/process confusion is fixed in the reinitialize wipe's liveness guard, which
  could refuse a legitimate replica rebuild with "PID N is still running" when N was an
  agent thread -- and that guard now also refuses while any live postgres process survives
  in the namespace, even when the recorded PID is dead. Ships in the pg-ha image at
  2.0.2.

## 2.1.1 - 2026-09-18

### Fixed

- **`backup.mc.image.repository` defaults to `quay.io/minio/mc` (#348).** Docker Hub no longer
  serves the `minio/*` repositories, so a `backup.enabled` release whose nodes had not cached
  the tag went ImagePullBackOff on the mc-installer init container. The tag is unchanged; set
  the old value back if you mirror Docker Hub. The KinD suites' MinIO moved with it.

## 2.1.0 - 2026-09-08

### Added

- **The backup CronJob records the repository state (#343).** After every successful backup it
  patches `pgbackrest info --output=json` verbatim into `configmap/<fullname>-pgbackrest-info`
  (data key `info.json`, plus `pg-ha/recorded-at`, `pg-ha/backup-type`, `pg-ha/stanza`,
  `pg-ha/primary` and `pg-ha/status-code` annotations), so a controller can read backup sets,
  sizes and the PITR floor with no pgBackRest credentials, exec grant or control-API
  certificate. The verdict is the JSON's `status.code`, not the exit status — `pgbackrest info`
  exits 0 on a repository it cannot read — and a non-zero code now fails the backup Job, where
  the old trailing human-format `info` passed silently. The ConfigMap is rendered empty so the
  pgbackrest ServiceAccount needs only `get`/`patch` on that one name; `helm upgrade --force`
  empties the record until the next backup. Opt out with `pgbackrest.info.enabled=false`.
  `INFO_CONFIGMAP` joins the names `pgbackrest.extraEnv` may not reuse.

## 2.0.2 - 2026-09-06

### Changed

- **Two values that rendered on 2.0.1 now fail the render (#283).** `pgbackrest.extraEnv` may
  not name `PGBACKREST_LOG_LEVEL_CONSOLE` (the agent sets it on the API-driven restore Job, and
  the admission policy now pins every declared literal by value). And while the restore
  admission policy is enabled, a `pgbackrest.extraVolumeMounts` path at or under
  `/etc/pgbackrest/conf.d` is refused: the pods' ServiceAccount can create a ConfigMap that
  does not exist yet, which would be pgbackrest option injection into the pinned Job. Remove
  the env entry; move fragments out of `conf.d`. Both messages name the fix.

### Fixed

- **The restore admission policy now bounds the restore Job's parameters, not only its shape
  (#283).** The #279 policy left every env value free, on the reasoning that choosing the
  recovery point is the feature. That is right for `TARGET_TYPE`/`TARGET`/`BACKUP_SET` and wrong
  for `FORCE` -- `pgbackrest restore --force`, the bypass of the `postmaster.pid` interlock the
  1.10.0 notes relied on for "still needs the StatefulSet scaled to 0". Now pinned, following
  the values like every other pin: `FORCE` present, literal, on every occurrence, equal to
  `pgbackrest.restore.force`; env names an allowlist of what the jobTemplate renders (pgbackrest
  reads any `PGBACKREST_<OPTION>` from the environment, so `PGBACKREST_FORCE` was `--force`
  under another name), literals by value, `valueFrom` entries by their rendered source and
  Secret key; every mount by path, subPath and source, `/scripts` projecting exactly
  `restore.sh` (the same ConfigMap carries `validate.sh`, which `rm -rf`s PGDATA); no probes,
  finalizers, `hostAliases`/`dnsConfig`, extra pod annotations, `volumeDevices` or `ports`;
  the full rendered security context including AppArmor, SELinux, `procMount`,
  `capabilities.drop` and `supplementalGroups`. Operator values are emitted as JSON CEL
  literals, so no charset applies to them. This raises `--force` to a reviewable values change;
  it is not a proof the interlock is unreachable -- the modeled attacker owns `postmaster.pid`
  and the README says so.

## 2.0.1 - 2026-09-02

### Fixed

- **`POST /v1/restore` no longer intermittently returns 500 on a just-paused cluster (#339).**
  Before stopping the postmaster, the agent re-asserts the pause a second time inside the
  reconcile goroutine (a restore intent deliberately outlives its caller, so a resumed cluster
  must not be stopped hours later). That re-assert read the loop's CACHED marker
  (`a.lastMarker`, refreshed only once per reconcile tick) instead of a fresh one -- but the
  break-glass runbook, and the KinD suite, pause and then IMMEDIATELY request the restore. With
  no tick in between, the cached marker still read unpaused, so the stop was refused with "the
  cluster is no longer paused", surfacing to the operator as a 500 with no restore Job created.
  It now re-reads the marker fresh, exactly as the HTTP handler already does before submitting
  the intent, so the guard still catches a genuinely lifted pause without rejecting a correctly
  paused one. Ships in the pg-ha image at 2.0.1.

## 2.0.0 - 2026-09-02

The failover agent is now the only HA mechanism. repmgrd, the repmgr CLI mechanism and their
sidecars are gone; the agent drives PostgreSQL directly, and a live 1.x cluster migrates in place.

### Changed (breaking)

- **`native` is the only replication mechanism, and the default** (#294, #288, #289). The agent
  drives PostgreSQL directly -- `pg_ctl promote`, `pg_basebackup`, `pg_rewind`, and
  `primary_conninfo` + `standby.signal` -- reads topology from `pg_stat_replication` instead of
  `repmgr.nodes`, and owns physical replication slot lifecycle (`pg_ha_slot_<ordinal>`, created on
  the upstream before the clone, orphans reclaimed, an active slot never dropped). A native cluster
  has no repmgr extension and no `repmgr.nodes`; the `repmgr` role and database remain (the agent
  authenticates as that role) and renaming them is deferred. The Lease is still the sole authority
  for who is primary -- election, fencing and Service routing are unchanged.
- **`repmgr.failoverMode: repmgrd` and the repmgrd + service-updater sidecars are removed** (#286).
  The lease-based agent has been the default since 1.0.0. Removed with them: the `repmgrd` and
  `service-updater` containers, kubectl and `shareProcessNamespace` from the pod, the `pods delete`
  and pgpool `deployments` RBAC grants, the `PrimaryChanged` core Events (failover history is now
  the agent audit log and the `pg_ha_agent_*` metrics), and the postgresql->pgpool:9999 egress
  rule. `podManagementPolicy` moves `OrderedReady` -> `Parallel`, which is immutable -- repmgrd
  users recreate the StatefulSet once; see Migrating.
- **The `repmgr:` values block is now `ha:`** (#291). Only the block name changed; every `repmgr.*`
  key still works for the whole 2.0.0 line (merged over `ha:` key by key, with a deprecation notice
  on upgrade) and is removed in the next major. `repmgr.*` wins over `ha.*` from any source
  including `--set`, so MOVE a key rather than duplicate it. `ha.username`, `ha.database` and the
  `repmgr-password` Secret key keep the word -- they name live PostgreSQL objects, not the tool.
- **The HA image is versioned with the chart** (#290). Tags are now
  `cagriekin/pg-ha:<chart-version>-pg<major>` (e.g. `2.0.0-pg18`, `2.0.0-pg17`), published from git
  tag `pg-ha-<version>`, replacing `cagriekin/repmgr:trixie-<repmgr>-<n>`. The old `cagriekin/repmgr`
  tags stay published and frozen, so existing pins keep resolving. A pin must name its major
  (`ha.image.majorVersion` cross-checks it at render time); there is no default-major alias. The
  helper `pg.repmgrImage` is renamed `pg.haImage` to match.
- **An unquoted numeric `image.tag` / `image.digest` is refused at render time** (#298). YAML parses
  `tag: 18` to a float, so `18`/`18.0` and `2.10`/`2.1` arrive indistinguishable and a chart could
  deploy an image the values file never named. Quote every tag (`tag: "18"`); on the command line
  use `--set-string`. Affects `pg`, `pgvector` and `etcd`.

### Removed (breaking)

Each removed key is rejected at render time with a message naming the fix, so a stale values file
fails the upgrade instead of silently deploying something else.

- **`ha.splitBrainDetection`** (and the `repmgr.splitBrainDetection` alias). Its `log`/`fence`
  choice selected between behaviours that became identical once repmgrd was removed; the agent
  always demotes when it is read-write without holding the lease. The protection is unchanged.
- **`repmgr.failoverMode`, `repmgr.serviceUpdater.*`, `repmgr.monitoringHistoryDays` and
  `pgpool.autoFailback`** -- each tied to repmgrd or the service-updater.

### Added

- **In-place migration of a live 1.x repmgr cluster to native** (#292). `helm upgrade` migrates
  without a re-clone -- timeline and system identifier preserved, no switchover. The agent strips
  `shared_preload_libraries = 'repmgr'` from PGDATA before the postmaster starts (#293; the 2.0.0
  image has no `repmgr.so`), clears repmgr's `primary_conninfo`/`primary_slot_name` from
  `postgresql.auto.conf`, and drops a legacy `repmgr_slot_*` only once its standby is on the
  replacement slot. The repmgr database, role and extension are left in place -- dropping them ends
  rollback, so it is an opt-in operator step. Full runbook in `pg/README.md`, verified end to end on
  a real cluster. `helm rollback` on any agent-mode release needs `--force-conflicts` (the agent
  owns `Service.spec.selector`).
- **Slot-retention and replica alerting.** New gauges (`pg_ha_agent_replication_slots*`,
  `pg_ha_agent_replicas_*`) and `PrometheusRule` alerts turn a silent WAL-pinning slot, an
  invalidated slot, a tampered primary marker and a missing streaming standby into pages -- several
  were previously exported but never thresholded. Slot observation runs under the repmgr mechanism
  too; ownership is native-only.

### Security

Hardening from a security review of the 2.0.0 line (#298). The highest-impact items require an
attacker who already holds the agent's ServiceAccount token (a compromised pg pod).

- A forged peer `RestoredAt` annotation can no longer promote a stale node (must be RFC3339, no more
  than an hour ahead of now).
- The Lease `holderIdentity` and every follow/clone/rejoin target must match this cluster's
  `<name>-<ordinal>` pod grammar, closing a libpq-keyword injection into the replication conninfo.
- Bootstrap passwords go in on stdin, not a `psql -c` command line; child processes (psql,
  pg_basebackup, pg_rewind, pgbackrest) no longer inherit `*PASSWORD` env.
- Role names, `PGBACKREST_STANZA` and `postgresql.pgHba` entries are validated before they reach
  pg_hba.conf, the archive_command GUC or the postStart hook.
- Security-relevant keys (`ha.agent.podCidr`, the control-API `allowedClientCNs`, the restore
  admission policy) can no longer be set via the deprecated `repmgr.*` alias.
- Image supply chain: the PGDG apt fetch is pinned to HTTPS, the publish-workflow actions are pinned
  to commit SHAs, and the etcd RBAC-bootstrap Job drops its ServiceAccount token.

### Migrating from 1.x

**On the default (agent):** delete `repmgr.failoverMode: agent` if you set it explicitly, then
`helm upgrade` normally. Your StatefulSet is already `Parallel`; there is no recreate.

**Pinned `repmgr.failoverMode: repmgrd`:** `podManagementPolicy` (`OrderedReady` -> `Parallel`) is
immutable, so the StatefulSet must be recreated once (no data loss -- pods and PVCs are kept):

```bash
# Healthy cluster + a fresh backup first. GitOps: disable auto-sync for these steps.
kubectl delete statefulset <release>-pg -n <ns> --cascade=orphan
# Remove every removed key from your values (see Removed above), then upgrade -- this recreates
# the StatefulSet as Parallel and adopts the orphaned pods:
helm upgrade <release> cagriekin/pg -n <ns>   # + your -f values, minus the removed keys
kubectl get lease <release>-pg-leader -n <ns> -o jsonpath='{.spec.holderIdentity}'
```

Rollback is chart `1.x` with `failoverMode: repmgrd` restored and the same `--cascade=orphan`
recreate. repmgrd users also move to a pod-CIDR + SCRAM `pg_hba.conf` with no implicit
`0.0.0.0/0 md5` catch-all -- add explicit `postgresql.pgHba` rules first if you relied on it.

## 1.17.0 - 2026-08-26

Ships repmgr image `trixie-5.5.0-34`. Two HA-availability fixes, both of which could
leave a cluster with no serving primary and no automatic way back.

### Fixed

- **The etcd DCS no longer produces zombie candidates or phantom leadership (#326, #327).**
  `EtcdDCS.runElection` called `Election.Campaign` unguarded. etcd's `Campaign` puts a
  lease-bound candidate key and then blocks in `waitDeletes()` watching only lower-revision
  keys; session expiry is not one of its exits (documented upstream, unchanged between
  v3.5.12 and the vendored v3.5.31, so there is nothing upstream to adopt).

  Two failures followed. If the lease lapsed mid-campaign, etcd deleted the node's candidate
  key while `Campaign` stayed blocked forever: the node held no lease and no key, was absent
  from the election, and the `Run` loop never re-contended. A standby in that state cannot
  take over, so the cluster silently has **no failover**. And when the leader's key was
  eventually deleted, `waitDeletes` returned nil, so `Campaign` returned "you are leader"
  while the node held nothing — the agent then acted as leader concurrently with the peer
  holding the real lease.

  Observed in the field: a two-node cluster whose primary self-fenced on a transient etcd
  blip, with the standby already a zombie candidate. No peer took over for two hours, and
  the eventual double-leadership drove a rejoin that emptied the standby's data directory.

  The campaign is now bound to the session: it is cancelled when the lease lapses, so the
  `Run` loop starts a fresh iteration, and liveness is re-checked before leadership is
  reported. The lapse path deliberately does not wait for `Campaign` to unwind — its cancel
  path calls `Resign` on the client context, which carries no deadline and defaults to
  `WaitForReady(true)`, so it can block for the whole outage.

  `k8sdcs` is unaffected: client-go `leaderelection` owns renewal and cannot reach this state.

- **An empty data directory on ordinal 0 now clones instead of crash-looping (#325).** The
  init container derived its role from the pod ordinal, so a pod-0 that lost or recreated its
  PVC declared "First boot" and skipped the clone; the entrypoint guard then correctly refused
  to `initdb` next to an active primary, leaving the pod in CrashLoopBackOff with no automatic
  way out. An ordinal > 0 recovered from the identical failure, purely because of its name.
  The role is now decided from the cluster — probe for a primary, then for any live peer —
  and reuses the existing standby clone path.

- **Data carrying `standby.signal` is treated as standby-state whatever the ordinal (#325).**
  Otherwise ordinal 0 fell through to the master block, which `rm -rf`s PGDATA and takes a full
  base backup — on every restart of a healthy pod-0 standby, and unrecoverable if every clone
  attempt failed, since it deletes before it clones.

- **A standby that cannot reach a primary defers instead of failing (#325).** With `set -e`, a
  bare `wait_for_primary` returning 1 exits the init container. Now that ordinal 0 can reach
  that path, hard-failing would deadlock a cold boot: under `OrderedReady` pod-0 is recreated
  alone and blocks pod-1, so it waits ~240s for a primary that cannot exist, exits, and repeats
  while the real primary is never created. Existing data now defers to the entrypoint guard and
  starts in recovery, as the master block did. Only an empty directory still fails.

### Known gaps

- `Leader()` can still name a node that has already gone, and the `observe` loop does not
  restart after a watch disruption. `Election.Observe` never reports a deletion, so clearing
  the cache needs a prefix watch for DELETE events or `el.Leader()` polling. Tracked on #326.
- A repeatedly failing etcd session is not logged and the client is not redialled, so a wedged
  etcd client is invisible. Tracked on #326.

## 1.16.0 - 2026-08-25

Inherited from pg: same templates. `pgbackrest` gains `extraEnv`, `extraVolumes` and
`extraVolumeMounts` (#323), reaching every pgBackRest container -- the sidecar and
`pgbackrest-bootstrap` init container in the postgresql pod, the backup CronJobs, the restore
workload and the validation CronJob -- and deliberately not the postgresql container, which has
`postgresql.extraEnv` of its own. The case it exists for: the backup CronJob is an apiserver
client (EndpointSlice lookup + `kubectl exec`), so on a cluster whose egress policy denies pod
traffic to the apiserver it takes no backup -- and, being the chart's only caller of
`stanza-create`, leaves the repository uninitialised so `archive_command` fails on every WAL
segment from the start. `KUBECONFIG` plus a mounted kubeconfig now escapes that here the way
`postgresql.extraEnv` already did for the agent (#317). Validated at render time; no render
change with the values unset. See the pg chart README.

## 1.15.0 - 2026-08-23

Inherited from pg: same templates, same extension init containers. `postgresql.extensions`
gains `env`, `envFrom`, `extraVolumes` and `extraVolumeMounts` (#320), so the `apt-get` steps
in `copy-ext`/`copy-base-ext` can be pointed at an in-cell apt mirror or proxy -- under a
default-deny egress policy the cost of the install is the external HOSTS it forces into the
platform's baseline allow (`apt.postgresql.org`, `repo.pigsty.io`, and `deb.debian.org` for a
single transitive `libsodium23`), and one `http_proxy` replaces all three. All four apply to
both init containers and to neither the postgresql container, render only while `packages` is
non-empty, and are rejected at render time when they would be silently inert or would shadow
the chart's own volumes and install paths. A `pgdg` entry in `aptSources` is now refused too:
both images already configure PGDG under their own keyring, so a second entry made apt reject
the whole source list.

`postgresql.extensions.image` goes further and takes the install off the pod-start path
entirely: the packages are resolved once at build time (recipe in `images/pg-extensions/`) and
a third init container does a plain `cp`, so there is no egress at pod start at all and no
root -- which means it works in a PSA-`restricted` namespace, where the apt path cannot run.
Mutually exclusive with `packages`/`aptSources`; `extraLibs` still applies, reading from the
prebuilt image. See the [pg 1.15.0 changelog](../pg/CHANGELOG.md) and the
[pg chart README](../pg/README.md#pointing-the-extension-install-at-an-apt-mirror-or-proxy-320).

**Migrating from 1.14.1:** for almost everyone, nothing to do; the default render is
byte-identical. Two inherited changes can fail an upgrade that previously succeeded, both
turning a runtime failure into a render-time one: every image block now requires a tag or a
digest and a non-empty repository (so a values file that clears a tag without setting a digest
fails at `helm upgrade` instead of producing an `InvalidImageName` pod), and a `pgdg` entry in
`aptSources` is rejected. A digest-only pin, which previously rendered the unparseable
`repo:@sha256:...`, now works.

## 1.14.1 - 2026-08-22

Inherited from pg: same agent and image. See the [pg 1.14.1 changelog](../pg/CHANGELOG.md)
for the full detail.

### Changed

- **`repmgr.image.tag` -> `trixie-5.5.0-33` (#317).** The agent now honours `KUBECONFIG`,
  so its apiserver traffic can be routed through an in-cluster proxy -- for clusters whose
  egress policy denies pod traffic to the apiserver outright, where the agent otherwise
  never elects a leader and the cluster never gets a serving primary. Reaching a proxy
  needs a different **address** while still verifying the apiserver's own **certificate**,
  which only a kubeconfig can express (`server:` + `tls-server-name:`); overriding
  `KUBERNETES_SERVICE_HOST` breaks verification instead. **No new value**: set it with
  `postgresql.extraEnv` and mount the file with `postgresql.extraVolumes`/
  `extraVolumeMounts`. Both apiserver clients take the route -- the mutation client and the
  Lease-backed leader election. A set-but-unusable `KUBECONFIG` is a startup failure naming
  the file, never a silent fall back to in-cluster; `~/.kube/config` is not consulted. The
  boot log's new `apiserver=` field records the route. See the
  [pg chart README](../pg/README.md#routing-the-agents-apiserver-traffic--kubeconfig-317).

**Migrating from 1.14.0:** nothing to do. With `KUBECONFIG` unset -- the default -- the
in-cluster path is used exactly as before; `helm upgrade` rolls the pods once for the new
image.

## 1.14.0 - 2026-08-21

Inherited from pg's symlinked templates (`_helpers.tpl`, `statefulset.yaml`) and mirrored
`values.yaml`/`values.schema.json`. See the [pg 1.14.0 changelog](../pg/CHANGELOG.md) for
the full detail.

### Added

- **`postgresql.extensions.aptSources` (#310).** Adds a non-PGDG apt source (e.g. Pigsty)
  inside `copy-ext`/`copy-base-ext` before the `packages` apt-get install, for extensions
  PGDG doesn't package (`pgsodium`, `supabase_vault`, ...). Keyring/list files get a
  `pgchart-` prefix so they can't collide with a source the image already owns. Requires
  `packages` to be non-empty. See the [pg chart README](../pg/README.md#installing-packages-from-a-non-pgdg-apt-source-310).
- **`postgresql.extensions.extraLibs` + automatic `LD_LIBRARY_PATH` (#309).** Copies an
  exact, explicit path (e.g. `/usr/lib/x86_64-linux-gnu/libsodium.so.23`) into a new,
  dedicated `ext-extra-lib` volume -- kept separate from `ext-lib`, which is also populated by the unvalidated
  `*.so*` glob copy -- for a package's own shared-library dependency Debian installs
  outside the Postgres extension dir. The `postgresql` container gets
  `LD_LIBRARY_PATH=/usr/lib/postgresql/<major>/extra-lib` automatically whenever
  `extraLibs` is non-empty (not just `extensions.enabled`, to avoid widening the
  search path for releases that don't need it) so the copied file is actually found.
  Requires `packages` to be non-empty; every library the postmaster itself links is
  refused (the full `ldd postgres` NEEDED set, not just `libc`), the path must name a
  real shared library, and duplicate destination basenames are rejected too.
  `aptSources`' `curl` is now pinned to `https` (`--proto`/`--proto-redir`),
  `keyUrl`/`aptLine` allow `&`/`,` respectively, and `aptLine` must include
  `signed-by=` matching its own entry's keyring (`trusted=` is rejected outright).
  `LD_LIBRARY_PATH` is now a chart-reserved `postgresql.extraEnv` name. See the
  [pg chart README](../pg/README.md#copying-a-packages-own-shared-library-dependencies-309).

### Fixed

- **The extension-file copy glob (`*.so`) missed versioned shared libraries a package
  places directly alongside its own extension modules (#309).** Now `*.so*`. This does
  not, by itself, reach a dependency Debian installs elsewhere (the `libsodium.so.23`
  case) -- that needs `extraLibs`, above.

## 1.13.1 - 2026-08-21

### Fixed

- **`repmgr.image.tag` default (`trixie-5.5.0-31`) predated the #311 agent changes
  (#314).** Bumped to `trixie-5.5.0-32`, built from current `master`. See the
  [pg 1.13.1 changelog](../pg/CHANGELOG.md) for the full detail.

## 1.13.0 - 2026-08-21

Inherited from pg's symlinked templates (`postgresql-configmap.yaml`, `statefulset.yaml`,
`_helpers.tpl`) and mirrored `values.yaml`/`values.schema.json`. See the
[pg 1.13.0 changelog](../pg/CHANGELOG.md) for the full detail.

### Added

- **First-class logical replication support and failover slot sync (#308).**
  `postgresql.walLevel` (enum `replica`|`logical`, default `replica`) is now the one
  authoritative source for `wal_level`; the agent patches `dbname` into
  `primary_conninfo` after clone/follow/rejoin (and deterministically at every cold
  start of a standby); `repmgr.agent.syncReplicationSlots` (default `false`, agent-mode
  + PostgreSQL 17+, requires `postgresql.walLevel: logical`) reconciles
  `synchronized_standby_slots` to the live standby set (repmgr's own node registry, not
  momentary replication-slot activity) on every primary tick. See the
  [pg chart README](../pg/README.md#logical-replication-308) for the full detail.

### Changed

- `pgbackrest-archive.conf` no longer hardcodes `max_wal_senders = 10` (#308).
- **Compatibility note:** `postgresql.configuration.wal_level` is no longer accepted;
  use `postgresql.walLevel` instead (#308). See the pg chart changelog for the
  migration note.

## 1.12.0 - 2026-08-18

Inherited from pg's symlinked `prometheus-exporter-configmap.yaml` and new
`prometheus-exporter-prometheusrule.yaml`. See the
[pg 1.12.0 changelog](../pg/CHANGELOG.md) for the full detail.

### Added

- **`prometheusExporter.prometheusRule`: alert on stuck WAL archiving and pg_wal disk
  usage (#305).** Observability only -- no automatic write-throttle. An opt-in
  `PrometheusRule` wiring the exporter's own built-in `pg_wal_size_bytes` metric and the
  existing (previously unused) `pg_wal_archive` failure/staleness metrics to alerts. No
  new query or grant -- a chart-defined `pg_wal_size` query group was tried and reverted
  after live-testing caught it colliding with the exporter's built-in metric of the same
  name, which broke the entire scrape. See the
  [pg chart README](../pg/README.md#wal-disk-usage-305) for the full detail.

## 1.11.0 - 2026-08-17

Inherited from pg's symlinked `statefulset.yaml`. See the
[pg 1.11.0 changelog](../pg/CHANGELOG.md) for the full detail.

### Added

- **`postgresql.extensions.packages`: install PGDG/Debian extension packages without a
  custom image (#303).** `copy-ext` can now `apt-get install` a package list
  (`{major}`-substituted, optionally version-pinned) before its existing `cp -n` copy, so
  an extension beyond `vector` that this chart's donor image never shipped (e.g.
  `postgresql-<major>-cron`) reaches the server without a custom image. Off by default;
  a default render is byte-identical to 1.10.2. See the
  [pg chart README](../pg/README.md#installing-extensions-without-a-custom-image) for a
  complete example.

### Fixed

- **`shared_preload_libraries` never actually applied before the post-install hook Jobs
  ran on a fresh install.** Pre-existing, not introduced by this release's change above.
  See the [pg 1.11.0 changelog](../pg/CHANGELOG.md) for the full root-cause detail.
  `repmgr.image.tag` bumped to `trixie-5.5.0-31` (`etcd.rbac.bootstrapImage.tag`
  alongside it); no chart-side change needed since the fix lives entirely in the image's
  `initdb`-time config.

## 1.10.2 - 2026-08-14

Inherited from pg's symlinked `statefulset.yaml`. See the
[pg 1.10.2 changelog](../pg/CHANGELOG.md) for the full detail.

### Fixed

- **`copy-ext` could silently overwrite `copy-base-ext`'s libs with a mismatched build
  (#302).** Hit in production: this chart's `postgresql.image` (previously the floating
  `pg18-trixie` tag) had drifted to a newer PostgreSQL point release than the pinned
  `repmgr.image`, and `copy-ext`'s unconditional `cp` replaced the running server's
  `libpqwalreceiver.so`, breaking replication on every freshly-created pod. `copy-ext`
  now uses `cp -n` (no-clobber).

### Changed

- **`postgresql.image.tag` default pinned from the floating `pg18-trixie` to
  `0.8.5-pg18-trixie` (#302),** matching `repmgr.image`'s default point release (18.4).
  `cp -n` above means this image can no longer clobber the running server's libs
  regardless, but a matching point release is still required for `CREATE EXTENSION
  vector` (built against 18.4 headers) to load safely. Bump only in lockstep with
  `repmgr.image`.

## 1.10.1 - 2026-08-11

### Fixed

- **Backport (#297): a scale-up could leave the cluster without a serving primary, or with a
  standby that never replicates.** Both affect agent mode -- the default since `1.0.0` -- from
  that release onward. Fixed on the 2.0.0 line first; backported here because they are
  data-availability bugs in a shipped release.

  Adding a replica (`postgresql.replicaCount` N -> N+1) also changes `REPMGR_NODE_COUNT`, which
  rolls every pod, so the new pod is created while the others restart. Two things could go wrong:

  1. **No serving primary.** The new pod could win the Lease before registering in
     `repmgr.nodes`. Once it promoted, no survivor held a record for it, so none could
     `repmgr standby follow` it -- it failed `unable to find record for intended upstream node`
     on every reconcile tick, and nothing served writes. *Fix:* a promote candidate now reads
     `repmgr.nodes` and, if it has no row of its own while a registered and reachable peer
     exists, releases the Lease instead of promoting. Conservative by design -- an unreadable
     registry, a cluster where nobody is registered, or an unreachable peer all still promote,
     because serving with degraded metadata beats refusing to serve.
  2. **A standby that never replicates.** The new pod's own `repmgr.nodes` copy is a snapshot of
     the primary taken *before* it registered, so it holds no row for itself and cannot obtain
     one -- receiving it requires replicating, and repointing replication is what needs it. It
     failed `unable to retrieve record for local node` forever, `Running` but never `Ready`.
     *Fix:* that specific error now triggers a re-clone from the current primary, replacing data
     and metadata together.

  The re-clone is scoped by error string, not by state, and the distinction matters: a missing
  **upstream** record is the ordinary post-failover case where the target has simply not promoted
  yet, and escalating there would demote and re-clone a healthy standby. A unit test asserts the
  upstream variant does not escalate.

  **Image:** the fix is in the agent binary, so this release republishes the repmgr image as
  `trixie-5.5.0-30` and pins `repmgr.image.tag` to it (along with `etcd.rbac.bootstrapImage.tag`,
  which runs the same image and must move in lockstep). A 1.10.1 left pointing at `-29` would
  have carried the chart change without the fix.

  Verification: reproduced and fixed on a live KinD cluster on the 2.0.0 line, whose `upgrade`
  suite scales an agent-mode cluster up. **1.x's own `upgrade` suite pins `failoverMode: repmgrd`**
  (whose `OrderedReady` serialises pod creation and closes the window), so the 1.x suites prove
  no regression rather than proving the fix. The agent binary is identical to the verified one.

## 1.10.0 - 2026-08-02

Inherited from pg's symlinked templates and the shared repmgr image. See the
[pg 1.10.0 changelog](../pg/CHANGELOG.md) for the full detail.

### Added

- **A `ValidatingAdmissionPolicy` bounding `repmgr.agent.control.restore`'s job-create
  grant** (#279), rendered by default when that feature is enabled. `create` on `jobs`
  cannot be scoped by `resourceName`, so 1.9.0's grant was a namespace-wide
  privilege-escalation primitive on a token that sits beside user-supplied SQL. The policy
  restricts by **content** instead — one permitted Job name, this release's ServiceAccount
  with no mounted token, no host namespaces, no `nodeName` and only this release's
  `priorityClassName` (a higher-priority class would let the scheduler preempt this release's
  own pods), the pod's own labels (so the restore pod cannot join this release's Service
  endpoints), one container on this release's image running this release's restore command with
  no args and no lifecycle hooks, this release's pod and container
  security contexts (no privileged / root / added-capability container), requests and limits,
  a single pod, and only this release's volumes and Secrets — and polices only this release's
  ServiceAccount, leaving every other Job creator untouched. `failurePolicy: Fail`, and
  rendering the grant without the policy fails the render unless
  `admissionPolicy.acknowledgeUnbounded: true` says so deliberately.

  What it does **not** bound, stated plainly: the restore *parameters*. Anything holding the
  token can still run this release's own restore over the live PGDATA without presenting a
  certificate to the control API — that is the operation being exposed. Where untrusted SQL
  runs and an unscheduled restore would itself be an incident, leaving `control.restore` off
  remains the right answer.
- The restore CronJob's `jobTemplate` now carries `pg-ha/restore=<fullname>`, so a cloned
  restore Job is selectable where before it carried no labels.

### Upgrading

- Enabling `repmgr.agent.control.restore` now requires **Kubernetes ≥ 1.30** and
  cluster-scoped `create` on `admissionregistration.k8s.io`. A default install renders no
  cluster-scoped objects, so nothing else changes. Without the API the **render** fails,
  rather than the apply aborting halfway; the precondition checked is the presence of
  `admissionregistration.k8s.io/v1`, not the reported version, because with no cluster to
  query `.Capabilities.KubeVersion` is the helm client's own. To keep 1.9.0's behaviour, set
  `admissionPolicy.enabled: false` **and** `acknowledgeUnbounded: true`.
- Secret names and image references interpolated into the policy's CEL expressions are now
  charset-validated at render time, so a name containing a quote fails the render with the
  value named instead of producing a policy the API server rejects — or one whose validation
  is a tautology.

## 1.9.0 - 2026-08-01

Inherited from pg's symlinked templates and the shared repmgr image. See the
[pg 1.9.0 changelog](../pg/CHANGELOG.md) for the full detail.

### Added

- Authenticated control REST API for the agent (`repmgr.agent.control`, #276), off by
  default and agent mode only: mTLS-only on its own port (9201, never the 9200 metrics
  port), deny-by-default under `networkPolicy.enabled`, with pause / switchover / restart /
  reload plus reads that expose per-member position and the reconcile loop's latest
  decision. A facade over the same marker annotations `kubectl annotate` writes.
- API-driven PITR restore (`repmgr.agent.control.restore`, #276) as a separate opt-in — it
  grants the pods `create` on `jobs`, which RBAC cannot scope by name. Off by default.
- `restore.sh` records each restore attempt's outcome beside PGDATA, so it survives the Job
  and doubles as provenance for the data directory.

## 1.8.1 - 2026-07-31

Inherited from pg's symlinked templates and the shared repmgr image. See the
[pg 1.8.1 changelog](../pg/CHANGELOG.md) for the full detail.

### Added

- **PostgreSQL 17 is selectable; 18 remains the default** (#269). The repmgr image — which
  supplies the server binaries in repmgr mode — now takes the major as a build argument, and
  each release publishes `trixie-5.5.0-29` (18, the default and what unsuffixed pins
  resolve to) plus `-pg18` / `-pg17`.

  For this chart the pgvector image must move too: `postgresql.extensions` copies the
  `vector` extension out of `postgresql.image` into the server container, so a PG17 cluster
  needs `postgresql.image.tag: pg17-trixie` alongside the two `majorVersion` values and the
  `-pg17` repmgr tag. See
  [Choosing the PostgreSQL major](README.md#choosing-the-postgresql-major).

  **Create-time choice, not an upgrade path** — a new-major server refuses to start on an
  old-major `PGDATA`.

### Changed

- `repmgr.image.tag` → `trixie-5.5.0-29`. **An unchanged values file produces an unchanged
  result**: the unsuffixed tag is still PostgreSQL 18.

### Fixed

- The render now fails when a `-pgNN` image tag disagrees with `repmgr.image.majorVersion`,
  and `PG_MAJOR` is passed to every container running the repmgr image, so a mismatch the
  tag cannot express (majors moved to 17 against the unsuffixed PG18 tag) is refused at
  startup with both majors named instead of running the wrong major silently.

- The bundled etcd's RBAC-bootstrap Job never picked up the chart's tag override: the
  subchart reads it at `rbac.bootstrapImage`, so a top-level `etcd.bootstrapImage` was
  ignored and the Job stayed on `trixie-5.5.0-24`.

## 1.8.0 - 2026-07-31

Inherited from pg's symlinked templates (`statefulset.yaml`, `pgbackrest-configmap.yaml`). See
the [pg 1.8.0 changelog](../pg/CHANGELOG.md) for the full detail.

### Added

- **`pgbackrest.bootstrap.*` — automatic recovery from a lost PVC** (#266). Previously, losing
  replica 0's volume meant the pod came back and `initdb`'d a brand new **empty** cluster while
  the backups sat intact in S3 — silent, with nothing failing loudly. With
  `pgbackrest.bootstrap.enabled=true` an init container seeds the empty data directory from this
  release's own pgBackRest repository and PostgreSQL replays the archived WAL on startup.

  Safe to leave enabled: it only ever writes into an *empty* PGDATA and refuses to touch an
  initialized one, so a restart or rollout can never re-restore over a running cluster. An empty
  repository is a no-op (a normal first install proceeds), while an *unreachable* repository
  fails loudly rather than silently initializing an empty cluster. Only replica 0 bootstraps;
  standbys are cloned from it by repmgr. Supports `bootstrap.targetType`/`target` and
  `bootstrap.backupSet`.

## 1.7.0 - 2026-07-31

Inherited from pg's symlinked templates (`pgbackrest-restore-job.yaml`,
`pgbackrest-configmap.yaml`). See the [pg 1.7.0 changelog](../pg/CHANGELOG.md) for the full
detail.

### Added

- **`pgbackrest.restore.*` — a first-class PITR restore resource** (#226). Replaces the
  hand-built `kubectl run --overrides='{…}'` restore pod (~30 lines of inline JSON) with a
  chart-rendered one: scale to 0 →
  `kubectl create job --from=cronjob/<fullname>-pgbackrest-restore` → wait for the Job to
  complete → scale back up. It
  carries the `-repmgr` ServiceAccount (so `s3.keyType: auto` works, API token unmounted),
  the postgresql security contexts, the `data-<fullname>-0` PVC and pgbackrest ConfigMap
  mounts, the S3 / repo-encryption credentials, and `pgbackrest restore --delta`.

  Enabling it restores nothing: it renders an inert resource (by default a suspended
  CronJob that can never fire), so it can be left on and cloned when needed. It never
  starts PostgreSQL — WAL replay and promotion happen on scale-up. `restore.mode: job`
  renders a bare Job instead, for passing a point-in-time target inline via
  `helm template -s`. Supports `restore.targetType`/`target`, `restore.backupSet` and
  `restore.force`, with fail-fast guards for the target/targetType pair and for the
  `pgbackrest.enabled` + `postgresql.persistence.enabled` prerequisites.

  Standbys need no extra step: the restored primary returns on a new timeline, and each
  standby's init container detects the mismatch and re-clones itself from it (verified in
  the pg chart's `test-pgbackrest-restore-ha` suite, which covers these shared templates).

### Changed

- The README's Point-in-Time Recovery runbook is now that four-command flow; the
  `kubectl run --overrides` pod spec is gone.

## 1.6.0 - 2026-07-30

Inherited from pg's symlinked templates (`statefulset.yaml`, `postgresql-configmap.yaml`,
`_helpers.tpl`). See the [pg 1.6.0 changelog](../pg/CHANGELOG.md) for the full detail.

### Added

- **`postgresql.extraVolumes` / `postgresql.extraVolumeMounts` / `postgresql.extraEnv`**
  (#262) — generic pod-spec passthrough for the postgresql container, for mounting a file
  that must be byte-identical on the primary and every standby (e.g. the pgsodium server
  root key behind Supabase Vault, which a promoted standby needs to decrypt
  `supabase_vault` after a failover). All default to `[]`, so rendered output is unchanged
  when unset, and all three are validated at render time (list shape, no chart-managed
  volume-name collision, every mount must reference a declared volume, no reuse of a
  chart-set env name).

### Fixed

- **An operator-set `postgresql.configuration.shared_preload_libraries` silently dropped
  `repmgr` whenever `postgresql.audit.enabled` was false**, disabling failover. The merge
  preserving `repmgr` now runs unconditionally in repmgr mode. This matters more here than
  in pg: pgvector operators commonly set `shared_preload_libraries` to load extensions.

## 1.5.0 - 2026-07-12

Inherited from pg's symlinked templates. Requires the new repmgr image
(`trixie-5.5.0-28`), which bundles the `pgaudit` extension; the default
`repmgr.image.tag` is bumped accordingly. pgaudit is inert until
`postgresql.audit.enabled` is set.

### Added

- **pgaudit-based audit logging (`postgresql.audit.*`)** for compliance regimes
  (SOC 2, HIPAA, PCI-DSS, ISO 27001) — opt-in, default-off. See the pg CHANGELOG for
  full detail (#219).

## 1.4.3 - 2026-07-11

Chart-only fix inherited from pg's symlinked templates. No image change
(`trixie-5.5.0-27`). pgpool now reaps orphaned SysV shmem (`ipcrm -a`) before
starting, preventing a crash loop after repeated container OOM kills, and adds a
`pgpool.command` override. See the pg CHANGELOG for full detail (#234).

## 1.4.2 - 2026-07-05

Chart-only fix inherited from pg's symlinked templates. No image change
(`trixie-5.5.0-27`). See the pg CHANGELOG for full detail.

### Fixed

- **pgBackRest PITR restore-validation no longer fails when the primary raises a
  recovery-relevant GUC (e.g. `max_connections`).** The throwaway recovery instance started
  with initdb defaults (`max_connections=100`) after `validate.sh` strips the `conf.d`
  overlay, so archive recovery aborted with *"recovery aborted because of insufficient
  parameter settings"* whenever the primary's value was higher — failing the validation Job
  despite a fully restorable backup. The script now reads the required minimums from
  `pg_controldata` and passes them as `pg_ctl` startup overrides.

## 1.4.1 - 2026-06-30

Chart-only fix inherited from pg's symlinked templates. No image change. See the pg
CHANGELOG for full detail.

### Fixed

- **Backup integrity check no longer aborts on dumps larger than the pipe buffer (#230).**
  The `backup.enabled` (pg_dump → S3) integrity step (`mc cat … | pg_restore --list`) was
  SIGPIPE-killed and aborted by `pipefail` on any dump exceeding the ~64 KB pipe buffer
  (any real database), before the staged `.tmp` object was promoted — so no backup was ever
  published. The check now inspects both ends of the pipe via `PIPESTATUS`: `pg_restore`
  must succeed and `mc cat` may only exit `141` (SIGPIPE), so a real read error stays fatal.

## 1.4.0 - 2026-06-26

Chart-only feature inherited from pg's symlinked templates. No image change
(`trixie-5.5.0-27`). See the pg CHANGELOG for full detail.

### Added

- **Declarative databases, roles & grants (#218).** `postgresql.roles[]` /
  `postgresql.databases[]` idempotently create roles, databases (with `owner` +
  per-database `extensions`), and grants via a post-install/upgrade hook Job on the
  primary. Default-empty; passwords sourced from Secrets (never the ConfigMap); identifiers
  and privileges are guard-validated. See the pg chart README "Databases & roles".

## 1.3.0 - 2026-06-26

Chart-only feature inherited from pg's symlinked templates. No image change
(`trixie-5.5.0-27`). See the pg CHANGELOG for full detail.

### Added

- **Automated pgBackRest PITR restore-validation (#38).** Opt-in CronJob
  (`pgbackrest.validation.enabled`) that restores the pgBackRest repository into a
  throwaway PostgreSQL, replays archived WAL, validates, and exits — proving the backups
  are restorable without touching the live cluster. Supports an optional PITR target;
  defaults to restoring the latest backup + all WAL.

## 1.2.7 - 2026-06-26

Chart-only fix inherited from pg's symlinked templates, for the legacy `backup.enabled`
(pg_dump → S3) path. No image change (`trixie-5.5.0-27`). See the pg CHANGELOG for full
detail.

### Fixed

- **Backup to AWS S3 failed when the secret access key contained `/` or `+` (#221).**
  Credentials are now loaded via `mc alias import` from a `0600` JSON document (feeding the
  raw secret to the SigV4 signer) instead of a percent-encoded `MC_HOST` URL, which `mc`
  signed with the encoded secret and rejected. Credentials still never appear in the process
  argv.

## 1.2.6 - 2026-06-26

Image security refresh: repmgr image `trixie-5.5.0-26` → `trixie-5.5.0-27`. No chart
template or behavior change. See the pg CHANGELOG for full detail.

### Fixed

- **Bundled `kubectl` upgraded `v1.31.3` → `v1.36.2`**, clearing its image-scan CVEs
  (1 Critical + ~24 High in the old Go 1.22 / `x/net` 0.26 build).
- **Debian security updates applied at build time (`apt-get upgrade`)**, picking up fixes
  such as `libssh2` `1.11.1-1+deb13u1` (`CVE-2026-7598`, `CVE-2026-55200`).

## 1.2.5 - 2026-06-25

Chart-only correctness fixes inherited from pg's symlinked templates (#211, #212, #213,
#214). No image change (`trixie-5.5.0-26`). See the pg CHANGELOG for full detail.

### Fixed

- **md5→scram rehash broke on passwords containing a single quote (#211).** `fix_user_auth`
  now reads credentials from the environment via psql `\getenv` instead of `-v`, so any
  password value is handled.
- **pgBackRest backup could target a standby and silently skip it (#212).** The cronjob now
  validates the read-write primary with `pg_is_in_recovery()` (timeout-bounded, retried,
  deterministic selection), with a single-endpoint fallback so a lone primary is never
  skipped on a transient probe failure.
- **Inconsistent `required` guard on the pgBackRest S3 secret name (#213).** Now applied
  consistently across all references via a shared helper.
- **Unbounded ephemeral PGDATA emptyDir when `persistence.enabled=false` (#214).** The cap
  now falls back to `persistence.size`, then a 10Gi floor, so it is never null.

## 1.2.4 - 2026-06-24

Chart-only fix for agent-mode pgpool instability at `postgresql.replicaCount: 0` (#207).
No image change (`trixie-5.5.0-26`). Shares pg's pgpool template (symlinked); see the pg
CHANGELOG for detail.

### Fixed

- **Agent-mode pgpool churned `restarting myself` and dropped live primary connections
  when `postgresql.replicaCount: 0` (#207).** The pgpool ConfigMap unconditionally
  configured a second backend at the `-readonly` Service, which has zero endpoints with no
  standbys, so pgpool health-checked an unreachable backend and repeatedly restarted. The
  RO backend is now emitted only when `replicaCount > 0`; primary-only agent mode renders a
  single, stable RW backend.

## 1.2.3 - 2026-06-23

Chart-only fix for a postgres-exporter TLS regression (#204). No image change
(`trixie-5.5.0-26`). Shares pg's exporter template; see the pg CHANGELOG for detail.

### Fixed

- **Exporter could not read the TLS CA under `sslmode=verify-ca`/`verify-full`
  (`permission denied`, `pg_up=0`) (#204).** The CA secret was mounted whole at
  `defaultMode: 0400`, unreadable by the exporter's non-root UID (no `fsGroup`). The TLS
  volume now projects only the public `ca.crt` at `0444`; `tls.crt`/`tls.key` are no
  longer mounted. Regression from the #110 mTLS work.

## 1.2.2 - 2026-06-22

Fixes the agent-mode `pg_hba.conf` dual-authorship bug (#199); image moves to
`trixie-5.5.0-26`. Shares pg's agent + templates; see the pg CHANGELOG for detail.

### Fixed

- **Agent-mode standbys could end up SCRAM-only, breaking md5-password auth (#199).**
  The agent is now the single author of `pg_hba.conf` (md5-first compat on every node, so
  primary and standby match); the postStart md5-fallback + re-hash run only in repmgrd
  mode. The md5->scram managed-user re-hash moved into the agent and runs on
  promotion/boot-primary, gated by `postgresql.migrateLegacyMd5Users` (default true).

## 1.2.1 - 2026-06-22

Chart-only bug fixes from a full-chart review. No image change (`trixie-5.5.0-25`);
no rendered change at defaults. Shares pg's templates; see the pg CHANGELOG for detail.

### Fixed

- **pgBackRest silently disabled S3 TLS verification (pgvector-specific).** `values.yaml`
  was missing `pgbackrest.s3.uriStyle` and `pgbackrest.s3.verifyTls`, which the shared
  template dereferences. With pgBackRest + S3 enabled, pgvector rendered
  `repo1-storage-verify-tls=n` (cert verification off) and an empty `repo1-s3-uri-style=`.
  Added both keys (`uriStyle: host`, `verifyTls: true`) to match pg.
- **NetworkPolicy never matched the metrics exporter** (shared template; selected
  `prometheus-exporter` instead of the pods' `postgres-exporter` label). Fixed.
- **`helm install/upgrade` failed under NetworkPolicy with the monitoring user enabled**
  (the `monitoring-user` hook Job was not admitted to PostgreSQL). Fixed.

### Added

- **`values.schema.json` enum guards** for `prometheusExporter.sslmode`,
  `pgpool.tls.backendSslmode`, `pgbackrest.s3.uriStyle`, and
  `pgbackrest.repoEncryption.cipherType`.
- **`.helmignore`** (the chart had none), excluding `tests/`, `Makefile`,
  `kind-config.yaml`, and a stray `test.yaml` from the released `.tgz`.

### Changed

- **Bundled etcd RBAC-bootstrap Job image tag** pinned to `trixie-5.5.0-25` via the
  `etcd.bootstrapImage.tag` override, in lockstep with the repmgr image.
- **Agent ServiceMonitor selector scoped** to the postgresql component (matches only the
  headless Service). kube-linter probe waivers added to the one-shot Jobs/CronJobs.
  Shared with pg; see the pg CHANGELOG.
- Corrected misleading values.yaml comments: `pgpool.tls.clientCertAuth` validates a
  client cert only if the frontend presents one (it does not require one), and
  `monitoringHistoryDays` pruning applies only in repmgrd mode.

## 1.2.0 - 2026-06-21

Optional client-connection TLS for PostgreSQL, PGPool, and the metrics exporter (#110),
plus optional cascading replication (#29). Both off by default — no rendered change at
defaults. Image moves to `trixie-5.5.0-25`.
pgvector shares pg's templates and agent; see the pg CHANGELOG for the full detail.

### Added

- **Optional cascading replication (#29, `repmgr.agent.cascadingReplication`, agent mode,
  default off).** A standby may stream from another standby (a pod-ordinal chain toward the
  primary) to offload the primary's WAL senders; the agent only follows a verifiably-safe
  same-timeline upstream and re-homes to the leader on failure, never stranding a standby.
  Byte-stable when off. Shares pg's agent; see the pg CHANGELOG.
- **PostgreSQL server TLS** (`postgresql.tls.enabled`, BYO `existingSecret`), **enforced
  TLS** (`postgresql.tls.require`) and **mutual TLS** (`postgresql.tls.clientCertAuth`,
  agent mode only, with internal service users exempted from the client-cert requirement).
- **PGPool TLS** (`pgpool.tls.*`: frontend + backend, with a backend client cert for
  PostgreSQL mTLS) and a configurable exporter **`prometheusExporter.sslmode`**.
- Fail-fast guards for every TLS combination.

### Notes

- Replication stays plaintext on the pod network (documented non-goal). repmgrd mode
  supports only optional server TLS; `require`/`clientCertAuth` are agent-mode only.
- Reload `ssl_*` with `kubectl rollout restart` after rotating the cert Secret.

## 1.1.8 - 2026-06-21

Quiets the etcd RBAC health-probe noise (#187). Bundles `etcd` 0.1.5; image moves to
`trixie-5.5.0-24`. Only affects the opt-in shared-etcd TLS+RBAC path; no rendered change
at defaults. See the pg CHANGELOG for detail.

### Fixed

- **etcd RBAC health probe no longer spams `cannot find a user for permission check`
  (#187):** the probe presents the server cert, whose CN mapped to no etcd user, so etcd
  logged this ERROR every probe interval (the probe still passed — `etcdctl endpoint
  health` treats permission-denied as healthy — so it was log noise, not a broken check).
  The `rbac-bootstrap` Job now provisions a read-only health user (read on the `health`
  key) and the etcd server cert's CN is set to it (`etcd.rbac.healthCheckCN`, default
  `etcd-healthcheck`), so the probe authenticates cleanly and the log clears. Existing
  shared-etcd TLS+RBAC users must reissue the etcd server cert with `CN=etcd-healthcheck`.

## 1.1.7 - 2026-06-20

Fixes an agent-mode rolling-restart deadlock (#186). Image moves to
`trixie-5.5.0-23`. pgvector shares pg's templates and image; see the pg CHANGELOG for
detail.

### Fixed

- **A rolling restart of a 2-node agent-mode cluster could deadlock with no writable
  primary (#186):** two fixes — (1) **replication-aware standby readiness**, so a
  standby is Ready only once its walreceiver is `streaming`, stopping `RollingUpdate`
  from rolling the primary/clone-source mid-clone (primary readiness and repmgrd mode
  unchanged); and (2) an empty-data lease holder whose durable marker names a
  *different* primary now **releases the lease** so the data-bearing primary promotes,
  turning the deadlock into a few-second self-heal. Covered by a new live
  `test-agent-rolling` suite.

## 1.1.6 - 2026-06-20

Restores efficient stale-primary recovery (#178) and auto-cleans ghost
`repmgr.nodes` rows on scale-down (#139). Image moves to `trixie-5.5.0-22`; bundles
`etcd` 0.1.4 (bootstrap-image tag lockstep only). No rendered change in agent mode
(the default). pgvector shares pg's templates and image; see the pg CHANGELOG for
detail.

### Fixed

- **Stale-primary recovery now rewinds with `pg_rewind` instead of always falling
  back to a full re-clone (#178):** the container-restart guard's `repmgr node
  rejoin --force-rewind` now supplies the repmgr password via `PGPASSWORD` so
  repmgr can open the replication connection the rewind needs, instead of an inline
  conninfo password that did not reach it. Data safety is unchanged (the re-clone
  fallback remains); this restores the efficient O(diverged-WAL) path over an
  O(database-size) base backup on large databases. Working rewind also exposed a
  latent agent-failover bug: the agent read a standby's timeline from the laggy
  control file, so a streaming-caught-up standby was wrongly rejected by the `#125`
  highwater guard on failover; it now reads
  `GREATEST(checkpoint timeline, pg_control_recovery.min_recovery_end_timeline)`. See
  the pg CHANGELOG for detail.
- **Scaling `postgresql.replicaCount` down no longer leaves permanent ghost rows in
  `repmgr.nodes` (#139):** the primary now reconciles `repmgr.nodes` against the live
  ordinal range each tick and unregisters records for pods the StatefulSet no longer
  runs (agent mode: the lease-holding primary; repmgrd mode: the master's
  service-updater). Keyed on the ordinal, never reachability, so a momentarily-down
  live node is never touched. The manual `repmgr standby unregister` cleanup is no
  longer required.
- **Image shell scripts share the timeline helpers (#177):** `entrypoint.sh` and
  `init-repmgr.sh` now source a single `repmgr-common.sh` (`tl_to_int` + the timeline
  reads), so a fix can't land in only some copies. `init-repmgr.sh` keeps its symmetric
  control-file timeline comparison, avoiding a needless re-clone of a streaming-caught-up
  standby.

## 1.1.5 - 2026-06-19

A monitoring-exporter `/probe` fix (#185). Chart-only; no image change. See the pg
CHANGELOG for detail; pgvector shares pg's templates.

### Fixed

- **Monitoring user (#28) multi-target `/probe` scrape returned `pg_up=0` on every
  target.** The exporter `auth_modules` probe DSN had no database, so libpq used the
  username `monitoring` as the dbname (`database "monitoring" does not exist`). The
  probe now pins `dbname` to the configured database. Shared fix with the pg chart
  (templates are symlinked); see the pg CHANGELOG for detail.

## 1.1.4 - 2026-06-19

Bundled-etcd security (#184). Bundles `etcd` 0.1.3; image moves to
`trixie-5.5.0-21` (adds the `pg-ha-agent rbac-bootstrap` subcommand). No rendered
behavior change at defaults. See the pg CHANGELOG for detail; pgvector shares pg's
templates and the bundled etcd.

### Added

- **Bundled etcd transport TLS (`etcd.tls.*`) + per-tenant RBAC (`etcd.rbac.*`) for a
  shared etcd (#184):** mutual TLS + a CN-keyed bootstrap Job (running
  `pg-ha-agent rbac-bootstrap`) granting each tenant readwrite only on its key prefix.
  Flag-gated (default off, render byte-stable); a consuming release's agent
  authenticates by client-cert CN with no change.

## 1.1.3 - 2026-06-19

Multi-pillar-review remediation of the 1.1.2 etcd changes. Refreshes the bundled
`etcd` subchart to 0.1.2. Docs/test-quality only; no image change (stays
`trixie-5.5.0-20`) and no rendered behavior change at defaults. See the pg
CHANGELOG for the full list; pgvector shares pg's templates and the bundled etcd.

### Fixed

- Standalone-etcd guide endpoint corrected (Service is `<release>-etcd-etcd`;
  install now sets `fullnameOverride`); stale etcd `image.tag` pin comment fixed.

### Security

- Hardened `etcd.networkPolicy.allowedClients` guidance (plaintext/no-auth etcd;
  recommend an instance-pinned podSelector + client TLS, #184).

## 1.1.2 - 2026-06-19

Refreshes the bundled `etcd` subchart to 0.1.1. Chart-only; no image change
(stays `trixie-5.5.0-20`) and no behavior change at defaults.

### Added

- **`etcd.networkPolicy.allowedClients` for the bundled etcd (#183).** Declarative
  cross-namespace client allow-list (`[{namespace, podSelector?}]`) on the etcd
  client port, replacing hand-written `extraIngress` selectors for a shared etcd.
  Default `[]` (render byte-stable). The `etcd` chart is now also published
  standalone (0.1.1) so several releases can share one etcd; see its README.

## 1.1.1 - 2026-06-19

Security: bump the HA agent's vendored Go dependencies off two CVE-flagged
versions. Image moves to `trixie-5.5.0-20`. No chart-template or values changes
beyond the image tag; a `helm upgrade` rolls the pods once. (Shares pg's agent and
image; see the pg CHANGELOG for the dependency-level detail.)

### Security

- **Bumped `google.golang.org/grpc` 1.59.0 -> 1.79.3 (CVE-2026-33186, critical)
  and `golang.org/x/oauth2` 0.21.0 -> 0.34.0 (CVE-2025-22868, high)** in the
  `pg-ha-agent` module (both transitive; etcd client bumped 3.5.16 -> 3.5.31 to keep
  the grpc jump source-compatible). `govulncheck` reported both as unreachable, so
  there was no exploit path in the running binary; the bump clears the advisories.

## 1.1.0 - 2026-06-19

### Added

- **WAL-archiving health metrics for the Prometheus exporter (#30).** When
  pgBackRest is enabled the exporter now serves a `pg_wal_archive` query group from
  `pg_stat_archiver` (scraped on the primary): `pg_wal_archive_failed_count`
  (archive_command failures), `pg_wal_archive_archived_count`,
  `pg_wal_archive_seconds_since_last_archived`, and
  `pg_wal_archive_seconds_since_last_failed`. Previously a stalled `archive_command`
  surfaced no metric and fired no alert. The query reads only `pg_stat_archiver`, so
  it needs no filesystem/superuser access (compatible with a future read-only
  monitoring user, #28).
- **Opt-in automated backup-validation CronJob (#31).** A new weekly CronJob
  (`backup.validation.enabled`, default off) downloads the latest `pg_dump` backup
  and restores it into a throwaway PostgreSQL inside the Job pod -- never the live
  database -- failing the Job (so it alerts) if `pg_restore --exit-on-error` trips (a
  restored database with no table-like relations is only a warning, since a
  schema/extension-only database restores cleanly). Nothing previously verified that backups were
  actually restorable beyond a TOC `pg_restore --list` check. Configurable
  `schedule`, `resources`, and `workdirSizeLimit` (the throwaway PGDATA emptyDir
  cap, default unbounded). It reuses the postgresql securityContext (runs
  initdb/postgres as the postgres uid) and the release-scoped S3 path.

### Security

- **The Prometheus exporter connects as a least-privilege `pg_monitor` user, not the
  postgres superuser (#28).** A post-install/post-upgrade hook Job creates a read-only
  monitoring role on the primary (it replicates to standbys) and the exporter
  authenticates as it. Chart-only -- works in both repmgr and standalone modes with no
  image change. Enabled by default (`prometheusExporter.monitoringUser.enabled`);
  disable to revert to the superuser. **Migration (existingSecret users):** because
  this is on by default, before upgrading add a `monitoring-password` key to your
  existing secret (key name overridable via
  `postgresql.existingSecret.monitoringPasswordKey`), or set
  `prometheusExporter.monitoringUser.enabled=false`. The chart references that key name
  (validated at render); a key missing from the secret itself surfaces at runtime as
  the exporter + hook Job failing to authenticate, not as a render error.
- **The backup and backup-validation Jobs run under a dedicated ServiceAccount, not
  the namespace default (#27).** A new no-RBAC `<fullname>-backup` ServiceAccount
  (its token is never mounted, #166) backs both Jobs, which talk only to PostgreSQL
  and S3. Previously they ran as the namespace default SA.
- **pgBackRest repository encryption is now an option (#120).** `repo1-cipher-type`
  was hardcoded to `none`. Set `pgbackrest.repoEncryption.enabled=true` (cipher
  `aes-256-cbc` by default) to encrypt the repository at rest in S3; the passphrase is
  read from `pgbackrest.repoEncryption.existingSecret` and supplied to pgbackrest via
  the `PGBACKREST_REPO1_CIPHER_PASS` env (postgresql container + sidecar), never
  written into the ConfigMap. Default stays unencrypted. A PITR restore pod must set
  the same env when restoring an encrypted repository.
- **All container images are digest-pinnable (#26).** Every image -- postgres, repmgr,
  pgpool, pgpool-exporter, prometheus-exporter, busybox, `mc`, and the pgBackRest
  CronJob runner -- now takes an optional `image.digest` (the repmgr image already
  did). When set it renders `repository:tag@digest`, so a mutable-tag repush cannot
  silently change the deployed image. Empty by default (pull by tag; render is
  byte-stable). Routed through a shared `pg.image` template helper.
- **`readOnlyRootFilesystem` on the auxiliary containers (#117).** The Prometheus
  exporter, the backup and backup-validation Jobs, and the pgBackRest CronJob runner
  now run with a read-only root filesystem, each paired with a writable `/tmp`
  emptyDir (and `HOME=/tmp` for the runner's kubectl cache). The service-updater and
  the pgpool metrics exporter share the postgresql/pgpool securityContext (whose main
  containers need a writable root), so hardening those needs a dedicated context --
  left as a follow-up.
- **The PgPool-II PCP admin port (9898) is no longer exposed on the Service by default
  (#118).** The pgpool Service published the PCP admin/control port cluster-wide while
  the pgpool NetworkPolicy only admits 9999. It is now gated behind
  `pgpool.service.exposePcp` (default `false`); enable it only if you run `pcp_*`
  commands against the Service (and add a `pgpool.extraIngress` rule for 9898 under
  NetworkPolicy).
- **The `fix-permissions` init container drops its excess capabilities (#162).** The
  chown init container needs root but inherited the full default capability set; it now
  drops ALL and adds back only `CHOWN`, `DAC_OVERRIDE`, `FOWNER`, matching the chart's
  other root init container.
- **The pgBackRest backup CronJob is now security-hardened (#155).** It was the one
  pod with zero hardening (ran as root, full caps, no seccomp) yet carries the
  exec-capable pgBackRest SA token, and failed admission in Pod-Security-`restricted`
  namespaces. It now applies `pgbackrest.cronjob.podSecurityContext` /
  `containerSecurityContext` (defaults: `runAsNonRoot`, `runAsUser: 65534`,
  `seccompProfile: RuntimeDefault`, `allowPrivilegeEscalation: false`, drop ALL),
  matching the chart's other pods.
- **Pods that make no Kubernetes API calls no longer mount a ServiceAccount token
  (#166).** The pgpool Deployment, the prometheus-exporter Deployment, the backup
  CronJob, and the StatefulSet in standalone (`repmgr.enabled=false`) mode now set
  `automountServiceAccountToken: false` (they ran as the default SA with its token
  projected in, an unnecessary credential). The repmgr StatefulSet keeps its token (the
  agent / service-updater call the API).
- **S3 credentials no longer passed on the `mc` command line (#167).** The backup
  job ran `mc alias set s3 <endpoint> <access-key> <secret-key>`, exposing both keys
  in the process argv (`/proc/<pid>/cmdline`, readable via `ps`) on every scheduled
  run. Credentials are now supplied to `mc` via the `MC_HOST_s3` environment variable
  (percent-encoded), so they never appear in argv. Requires `backup.s3.endpoint` to
  include a scheme (`http://`/`https://`), which `mc` already required.

### Documentation

- **Documented scale-down ghost nodes in `repmgr.nodes` (#139).** Scaling
  `postgresql.replicaCount` down removes the highest-ordinal pods but does not
  unregister them from `repmgr.nodes`, so they linger as `active` ghosts (`repmgr
  cluster show` shows them failed; in repmgrd mode survivors keep retrying the gone DNS
  names). After scaling down, manually unregister each removed ordinal from the primary:
  `repmgr -f /etc/repmgr/repmgr.conf standby unregister --node-id=<ordinal+1000>`.
  (Automatic deregistration is not yet implemented — tracked in #139.)
- **Clarified that `networkPolicy.postgresql.allowExternal=false` blocks the read-only
  Service (#148).** `allowExternal` gates direct client access to PostgreSQL on 5432 —
  the path the `<fullname>-readonly` Service (direct standby reads) uses — so with
  `allowExternal: false` those read connections silently time out while endpoints look
  healthy (PGPool on 9999 stays reachable, so read-write clients via PGPool are
  unaffected). Documented in `values.yaml` with a scoped `extraIngress` recipe to
  re-allow direct-5432 clients. No default behavior change.
- **The pgBackRest PITR restore runbook could not work as written (#149).** The
  documented restore pod mounted only the data PVC and set the S3 key env vars, but
  not the `<fullname>-pgbackrest` ConfigMap — the only place `pg1-path` and the
  `repo1-*` S3 settings live — so `pgbackrest restore` failed with `requires option:
  pg1-path` and would default to a local posix repo. The runbook now mounts the
  ConfigMap at `/etc/pgbackrest/pgbackrest.conf`, sources the keys from the existing
  pgBackRest secret, sets the chart's `securityContext` (101:103), adds the required
  `--type=time` to the `restore --target` command, corrects the `keyType: auto`
  guidance (bind to the `<fullname>-repmgr` SA, not the default), and uses the current
  image tag.
- **Brought the pgvector README into parity with the pg README (#152).** The pgvector
  README is an independent copy that had fallen behind: the entire NetworkPolicy section
  and ~32 parameter rows backed by `values.yaml` — security contexts (postgresql / pgpool /
  exporter), `repmgr.splitBrainDetection.action`, pgpool clear-text auth / topology spread /
  node placement / metrics probes / `logMinMessages`, postgresql md5→scram migration / node
  placement / SA annotations, and backup `mc` image / security contexts / `activeDeadlineSeconds`
  / `backoffLimit` — were undocumented, some referenced by the README's own prose. Ported
  the missing section and rows verbatim from pg (defaults are identical).
- **Fixed pgBackRest docs that described the removed scheduler-sidecar architecture
  (#151).** "How It Works" still credited a `pgbackrest-scheduler` sidecar and the parameter
  table labeled `pgbackrest.resources` as "Scheduler sidecar" while omitting every
  `pgbackrest.cronjob.*` tunable. Updated the prose to the CronJob-exec architecture and
  added the `pgbackrest.cronjob.*` rows.
- **Corrected the documented `pgpool.image.tag` default (#150).** The README listed `4.7.0`;
  the chart ships `cagriekin/pgpool:4.7.1` (the pg README was already correct). Also synced
  the `repmgr.image.tag` row to the shipped `trixie-5.5.0-18`.
- **Fixed five CHANGELOG migration commands that named the wrong chart (#163).** Five
  "Migrating from" notes were copy-pasted from pg and read `helm upgrade my-release
  cagriekin/pg`; running that against a pgvector release would swap the chart. Corrected to
  `cagriekin/pgvector`.
- **Relaxed the `appVersion`/README PostgreSQL-version claim from `18.1` to `18` (#164).**
  The default image tag `pg18-trixie` floats with upstream pgvector publishing and pins only
  the PostgreSQL major (no upstream tag pins the minor), so the `18.1` appVersion (stamped
  into `app.kubernetes.io/version`) and the README claim could silently diverge from the
  deployed minor. Both now state `18`, matching what the tag guarantees.

### Fixed

- **repmgr SCRAM startup deadlock eliminated (image `trixie-5.5.0-19`).** `initdb
  --auth-host=md5` makes the image write `password_encryption=md5`, so the bootstrap
  created the `repmgr`/`postgres` users with MD5 secrets -- but `pg_hba.conf` requires
  `scram-sha-256` for the `10.0.0.0/8` pod network. When a standby's `repmgr-init`
  clone or `repmgrd` connected over that network before the chart's postStart
  md5->scram migration had run, PostgreSQL rejected it with "does not have a valid
  SCRAM secret", crash-looping repmgrd / wedging the standby clone until
  `helm install --wait` timed out -- an intermittent CI/install failure. The image now
  creates the managed users with a SCRAM secret directly (the same end state the
  migration drives them to), so replication auth works from first boot regardless of
  migration timing. The global default stays `md5` for legacy/app users; the migration
  and the md5-above-scram `pg_hba` patch remain as a safety net.
- **Helper init images are now a single configurable value (#116).** The four
  busybox init containers (the StatefulSet `fix-permissions`/`setup-config`, and the
  pgpool and exporter config inits) hardcoded the busybox image -- inconsistently
  (`1.35` vs `1.37`) and with no override, blocking air-gapped/private-registry
  deployments. They now share a `busyboxImage` value (`repository`/`tag`/`pullPolicy`,
  default `busybox:1.37`). The pgBackRest CronJob (`pgbackrest.cronjob.image`) and the
  backup `mc` image (`backup.mc.image`) were already configurable.
- **Primary lookup uses EndpointSlice instead of the deprecated Endpoints API
  (#121).** The pgBackRest backup CronJob resolved the current primary with
  `kubectl get endpoints`; the core Endpoints API is deprecated in favor of
  EndpointSlice. The CronJob now lists the write Service's EndpointSlices
  (`discovery.k8s.io`, filtered to the Ready endpoint) and the Role grants
  `endpointslices` instead of `endpoints`. EndpointSlice names are auto-generated,
  so this is a namespace-scoped read of EndpointSlice metadata (list) rather than a
  resourceName-scoped get; the security-critical pods/exec scoping (#134) is
  unchanged.
- **Removed the dead `REPMGR_NODE_COUNT` env from the service-updater container
  (#177).** The service-updater script derives its peer-scan range from
  `replicaCount` at template time and never read the env, so it was dead config on
  that container. It stays on the `repmgr-init`/`postgresql`/`repmgrd` containers,
  which the image scripts do consume. (The image-side de-duplication of the
  triplicated peer-scan/timeline logic noted in #177 is a separate follow-up.)
- **Backup integrity check no longer buffers the whole dump to `/tmp` (#119).** The
  verify step wrote the entire dump to the container's unbounded writable layer before
  `pg_restore --list`; a large DB could hit node-disk eviction. It now streams
  (`mc cat … | pg_restore --list`).
- **Init containers now declare resource requests/limits (#153).** No init container set
  resources, so in a namespace with a `ResourceQuota` every pod was rejected at admission
  unless a `LimitRange` injected defaults, and the `repmgr-init` clone ran unbounded. The
  lightweight inits now use a small shared default; `repmgr-init` uses an overridable
  `repmgr.initContainerResources`.
- **emptyDir volumes are now size-capped (#165).** No emptyDir set a `sizeLimit`, so a
  runaway volume — especially PGDATA when `persistence.enabled=false` — could fill the
  node and evict unrelated pods. Fixed caps are set on the config/tool/extension volumes
  (16Mi/128Mi/1Gi), and the non-persistent data volume gets a configurable
  `postgresql.persistence.emptyDir.sizeLimit` (default empty = unbounded).
- **pgBackRest `stanza-create` no longer masks real failures (#160).** The backup
  CronJob ran `stanza-create || true`, which swallowed not just the benign "stanza
  already exists" case (`stanza-create` is idempotent and exits 0 then) but also genuine
  failures (S3 permissions, repo lock, `kubectl exec` errors, a needed `stanza-upgrade`),
  so the job failed later at the backup step with a misleading error. Dropped `|| true`;
  under `set -eu -o pipefail` a real failure now aborts at the right step.
- **The postgres-exporter NetworkPolicy now has a cross-namespace scrape escape hatch
  (#147).** The exporter's 9116 metrics ingress admitted same-namespace pods only and,
  unlike the postgresql/pgpool policies, had no `extraIngress` value, so a Prometheus in
  a separate monitoring namespace could not scrape it. Added
  `networkPolicy.prometheusExporter.extraIngress` / `extraEgress` so a `namespaceSelector`
  rule can allow the scraper. No default behavior change.
- **postgres-exporter probes now detect a broken scrape pipeline (#146).** Both probes
  hit the always-200 landing page `/`, so a `queries.yaml`/collector regression that
  makes every scrape return HTTP 500 left the exporter pods Ready and never restarted
  while DB metrics went dark. The liveness and readiness probes now hit `/metrics`
  (matching the pgpool exporter): 500 on genuine exporter/registry breakage, but 200 +
  `pg_up 0` on a database outage, so it catches config breakage without flapping when
  the DB is merely down.
- **pgpool PDB no longer wedges node drains on a single-replica install (#161).** The
  pgpool PodDisruptionBudget used `minAvailable: 1` with the default `pgpool.replicaCount:
  1`, so allowed disruptions were permanently 0 and `kubectl drain` / node upgrades /
  autoscaler scale-down hung on the pgpool node. It now uses `maxUnavailable: 1` +
  `unhealthyPodEvictionPolicy: AlwaysAllow` (mirroring the postgresql PDB): a
  single-replica pgpool can be evicted (stateless, reschedules), while a multi-replica
  pgpool keeps rolling protection. The shared `common.podDisruptionBudget` helper now
  renders exactly one of `minAvailable`/`maxUnavailable`, so a partial override can no
  longer emit both (which the API rejects).
- **Numeric/boolean-looking env values no longer fail at apply (#156).** Several
  container env values (`REPMGR_USER`, `REPMGR_DB`, `PGBACKREST_STANZA`, `STANZA`,
  `SPLIT_BRAIN_ACTION`, the Service/marker/Lease names, FQDNs) were interpolated into
  `value:` without `| quote`, so a value YAML-typed as a number/bool (e.g.
  `repmgr.database=12345`, `pgbackrest.stanza=123`) rendered as a bare scalar the API
  server rejects (`cannot unmarshal number into field of type string`) — passing
  `helm template`/`lint` but failing at apply. All user-facing env values are now
  `| quote`d (composite names via `printf … | quote`).
- **Single quotes in `postgresql.configuration` / `pgpool.resetQueryList` no longer
  produce an invalid config (#157).** Both were interpolated naively into single-quoted
  conf lines, so a value containing a `'` rendered a syntactically-invalid `custom.conf`
  (postgres CrashLoopBackOff after the config roll) or a broken `reset_query_list`
  (pgpool fails to start). Embedded single quotes are now doubled (`''`, the
  PostgreSQL/pgpool conf-lexer escape) in `postgresql.configuration` values,
  `pgpool.resetQueryList`, and the `archive_command` stanza. Values without quotes
  render unchanged. (Newline-bearing conf values remain unsupported — they fail the
  render rather than injecting a directive.)
- **Long release/fullname now fails fast instead of rendering invalid resource names
  (#158).** `pg.fullname` is capped at 63 but per-resource suffixes are appended after
  it, so a long `fullnameOverride` could render a Service name over 63 chars or a
  CronJob name over ~52 chars with no render-time hint. The chart now validates
  composed Service (≤63), Deployment-backed (≤47, for pgpool/exporter Pod names) and
  CronJob (≤52) names at render time and fails with a clear message. Truncation was rejected as unsafe on a stateful chart (collision risk).
  Normal names are unaffected.
- **A failed `pg_dump` left a truncated dump masquerading as the newest backup
  (#159).** If `pg_dump` exited non-zero mid-stream, `mc pipe` finalized the truncated
  object at the canonical `backup_<ts>.dump` name and it stayed the newest backup until
  the next successful run, so an operator restoring "the latest" could pick a corrupt
  dump. The dump is now streamed to a `.tmp` staging object and published with `mc mv`
  only after the `pg_restore --list` integrity check passes; an EXIT trap removes the
  staging object on failure and retention sweeps stale `.tmp` objects.
- **pgBackRest config changes (S3 endpoint/bucket/retention) didn't roll the pods
  (#145).** `pgbackrest.conf` is a subPath mount (never live-updated by the kubelet)
  and the StatefulSet pod template did not checksum the pgBackRest ConfigMap, so after
  a `helm upgrade` that repointed the repository the pods kept archiving WAL + running
  backups against the OLD location until manually restarted. The pod template now
  carries a `checksum/pgbackrest-config` annotation, so any pgBackRest config change
  rolls the StatefulSet and the new config takes effect. Operator note: changing
  `pgbackrest.s3.*`/`pgbackrest.retention.*` now restarts the pods (previously a
  no-op); rolling the current primary triggers a controlled failover, the same as any
  rolling upgrade.
- **Backup retention could delete another release's dumps under a shared
  bucket/prefix (#143).** `pg_dump` backups were written to a flat
  `<bucket>/<prefix>/backup_<ts>.dump` with no release identity, and the retention
  `mc find ... --older-than --exec mc rm` ran recursively over the whole prefix with
  no name filter — so two releases sharing one bucket/prefix each deleted the other's
  dumps older than their own `retentionDays`. Dumps are now namespaced per release
  under `<prefix>/<release-fullname>/` (mirroring the pgBackRest repo layout), and
  both the recent-backup guard and the retention delete are scoped to that subpath
  with a `--name 'backup_*.dump'` filter. Existing dumps under the old flat path are
  left in place (not migrated, not deleted); see the README restore section for the
  new path layout.

## 1.0.2

Bugfix for agent mode (the 1.0.0 default), in lockstep with pg 1.0.2. Image moves
to `trixie-5.5.0-18`. No chart-template or values changes beyond the image tag; a
`helm upgrade` rolls the pods once.

### Fixed

- **Agent re-ran `repmgr standby follow` every reconcile tick on a healthy,
  already-streaming standby and logged an ERROR each time (#182).** The `Follow`
  executor latched its idempotency guard (`followUpstream`) only after
  `repmgr standby follow` returned success. On a standby already correctly streaming
  from the lease holder -- the steady state right after a repmgrd->agent migration
  (`primary_conninfo` persists across the roll) or a post-failover rejoin -- the
  command exits non-zero (`slot "..." already exists as an active slot` / `this
  server is not ahead`), so the guard never latched and the agent re-forked the
  failing command every ~5s. Replication was unaffected, but the ERROR spam buried
  genuine errors and tripped log-based alerting. The agent now (1) skips
  `repmgr standby follow` when it observes via `pg_stat_wal_receiver` that the
  standby is already streaming from the target, and (2) treats the benign "already
  following" repmgr exit as a successful no-op. Repointing to a genuinely new
  upstream (after a leader change) still runs `follow`. (Issue reported against
  pgvector 1.0.1 / `trixie-5.5.0-17`.)

## 1.0.1

Bugfix for agent mode (the 1.0.0 default), in lockstep with pg 1.0.1. Image moves
to `trixie-5.5.0-17`.

### Fixed

- **Agent standby never re-established streaming after a failover / repmgrd->agent
  migration (#181).** A freshly-cloned, still-recovering standby was misclassified
  as a stopped primary (SQL unreachable + `pg_controldata` still showing the source's
  `in production` state), so the agent issued `RejoinForward` and killed the
  standby's walreceiver, then looped `StartLocal`; the cluster was left single-node.
  The agent now tracks process liveness separately from SQL readiness and waits for a
  starting node to become ready instead of acting on its transient on-disk role. See
  the pg 1.0.1 entry for full detail; the charts share the agent.

First major release, in lockstep with pg 1.0.0 (the two charts now share a single
1.0.0 version line). The lease-based Go agent (`pg-ha-agent`) is now the
**default** failover mode. The repmgr image is `trixie-5.5.0-16`.

### BREAKING

- **`repmgr.failoverMode` defaults to `agent`** (was `repmgrd`). The legacy
  repmgrd path remains available via `repmgr.failoverMode: repmgrd` (deprecated,
  one major cycle).
- Agent mode uses `podManagementPolicy: Parallel` (immutable), so switching an
  existing repmgrd release needs a one-time `--cascade=orphan` StatefulSet recreate.
- Agent mode ships a hardened `pg_hba.conf` (pod-CIDR + SCRAM, no `0.0.0.0/0 md5`);
  add explicit `postgresql.pgHba` rules if you relied on the broad md5 rule.
- postgresql PDB default is `maxUnavailable: 1` + `unhealthyPodEvictionPolicy:
  AlwaysAllow` (was `minAvailable: 1`; k8s >= 1.27).

### Migrating to 1.0.0

- **Stay on repmgrd:** set `repmgr.failoverMode: repmgrd` and `helm upgrade` (pods
  roll once for image `trixie-5.5.0-16`; no other change).
- **Adopt agent mode (default):** fresh backup, then
  `kubectl delete statefulset <release>-pgvector --cascade=orphan -n <ns>` followed
  by `helm upgrade` (recreates the StatefulSet as `Parallel`, adopts the orphaned
  pods). Verify the `<release>-pgvector-leader` Lease holder is the primary. See
  the pg chart README for the full agent-mode runbook (it applies identically).

The sections below describe the agent machinery now shipping as the 1.0.0 default;
the repmgrd rendering is byte-stable.

### Added

- `repmgr.failoverMode: agent` — a Go agent (`pg-ha-agent`) running as PID 1 in
  the postgresql container holds a Kubernetes `coordination.k8s.io/v1` Lease as
  the sole authority for which node is primary and drives repmgr as a pure
  mechanism (no repmgrd). See the pg 0.5.89 changelog for the full agent-mode
  wiring (this chart's templates are shared with pg). It becomes the default at
  chart `1.0.0`.
- `repmgr.agent.*` tunables (`leaseDuration`, `renewDeadline`, `retryPeriod`,
  `reconcileInterval`, `podCidr`) and `repmgr.agent.monitoring.*` (opt-in
  ServiceMonitor + example PrometheusRule for the agent metrics).
- Agent operability (shared with pg): cluster-identity safety
  (`system_identifier` check before clone/follow/rewind), maintenance mode
  (`pg-ha/pause` annotation), controlled switchover (`pg-ha/switchover-target`
  annotation), and a `schemaVersion` on the on-DCS data for safe mixed-version
  agent upgrades. See the pg 0.5.89 changelog for details.
- etcd leadership backend (opt-in): `repmgr.agent.dcs.backend: etcd` (BYO/shared
  via `dcs.etcd.endpoints`, or a bundled 3-node etcd subchart via `etcd.enabled=true`)
  decouples leadership from the Kubernetes control plane. Default stays `kubernetes`.
  See the pg 0.5.89 changelog for details.

### Notes

- Opt-in; repmgrd installs need no action. **Migrating to agent mode** needs a
  one-time `kubectl delete statefulset <release>-pgvector --cascade=orphan` then
  `helm upgrade --set repmgr.failoverMode=agent` (`podManagementPolicy` is
  immutable). Runbook + GitOps caveats: README "Failover modes"; injected env:
  `ENVIRONMENT.md`.

## 0.6.90

Bundles the stale-primary/HA hardening, operational fixes, fail-fast
validation, and RBAC scoping accumulated since 0.6.89. The repmgr image is
now `trixie-5.5.0-15`.

### Fixed

- WAL-filename timeline is decoded as hexadecimal, not a decimal `::int`
  cast that errored at timeline `0x0A` and was wrong from `0x10` — this had
  silently broken the whole stale-primary family past ~10 failovers (#168).
- Split-brain handling in the default `log` mode re-asserts the write
  selector toward the highest-timeline primary every tick, restoring the
  ArgoCD self-heal during a split-brain window (#169).
- A failed `pg_rewind` rejoin preserves the diverged data (moved aside)
  before re-cloning, instead of wiping PGDATA ahead of the clone (#175).
- The empty-data stale-primary guard only settles/retries the peer scan on a
  PVC-loss recreate (gated on the durable primary marker), adding no latency
  on a genuine first install; the settle breaks only on a confirmed active
  primary and the marker lookup is time-bounded (#170).
- The lone-primary marker guard fails closed: an equal-timeline different-node
  split-brain is refused rather than overwriting the marker (#171); an
  unreadable timeline holds the current selector even before the marker
  exists (#173); a corrupt non-numeric marker timeline is treated as an error,
  not as "no marker" (#174).
- Readonly-Service pods are labeled `pg-role=standby` only when actually in
  recovery; a reachable non-master that is not in recovery (a stale/divergent
  primary) is labeled `orphan` and kept out of read traffic (#140).
- `postStart` `additionalCommands` reach the discovered primary in repmgr mode
  (`PGPASSWORD` exported for the cross-pod connection; `PGHOST` exported as its
  own statement), fixing the automatic `CREATE EXTENSION vector` and any user
  DDL that was a silent no-op (#127).
- Disabling pgbackrest after install neutralizes the persisted `archive_mode` /
  `archive_command`, preventing a permanently failing `archive_command` from
  blocking WAL recycling and filling the data PVC (#132).
- The service-updater seeds `LAST_MASTER` from the live write-Service selector,
  so it no longer rollout-restarts PGPool (severing pooled connections) on
  every install/upgrade/sidecar restart with no actual failover (#138).
- repmgr-mode `postgresql.pgHba` entries are inserted above the image's network
  catch-all rules (first-match-wins), not appended at EOF where they were
  unreachable (#144).
- The PGPool NetworkPolicy opens the metrics scrape port 9719 when
  `pgpool.metrics.enabled`, and `networkPolicy.*.extraIngress` entries are full
  ingress rules so they can open ports other than 5432 (#135, #136).
- `postgresql` egress to PGPool's backend port 9999 is allowed so the
  service-updater health check no longer perpetually rollout-restarts PGPool
  (#129).
- Backups render with `pgbackrest`/scheduled `pg_dump` enabled: the missing
  `backup.mc` image and the backup container securityContexts no longer produce
  a nil-pointer at template time (#126).

### Added

- A `startupProbe` on the PostgreSQL container suspends liveness/readiness until
  PostgreSQL first accepts connections, so the stale-primary guard settle and
  crash-recovery WAL replay cannot be killed mid-startup into a CrashLoopBackOff
  (`postgresql.startupProbe.*`, #172, #141).
- `repmgr.image.majorVersion` declares the PostgreSQL major bundled in the
  repmgr image; a `postgresql.majorVersion` mismatch now fails at render in
  repmgr mode rather than crash-looping or silently running the wrong major
  (#133).

### Security

- The repmgr Role's `pods` `get`/`patch` are scoped to the StatefulSet pod
  names and `delete` is granted only in fence mode (`list` stays unscoped), so a
  leaked ServiceAccount token cannot manipulate arbitrary namespace pods (#154).
- The pgbackrest Role's `pods`/`pods/exec` are scoped to the StatefulSet pod
  names instead of namespace-wide (#134).
- `global.annotations` render under `metadata.annotations`, not `labels`, so
  non-label-safe values no longer break apply and reach annotation consumers
  (#128).

### Fail-fast validation

- `postgresql.existingSecret.enabled=true` with an empty name fails at render
  instead of producing an empty `secretKeyRef.name` (#137).
- `pgbackrest.enabled` with `repmgr.enabled=false` fails at render: the
  pgbackrest binary and `archive_command` run in the postgresql container, which
  is the plain postgres image in standalone mode (#142).

## Migrating from 0.6.89

`helm upgrade my-release cagriekin/pgvector` with image
`cagriekin/repmgr:trixie-5.5.0-15` is the migration; PostgreSQL pods roll once
for the new image tag, the new `startupProbe`, and the RBAC scoping. Note that
the new fail-fast guards (#133, #137, #142) reject previously-accepted but
broken configurations at render time — if an upgrade now fails to template,
the error message names the offending value.

## 0.6.89

### Fixed

- repmgr image bumped to `trixie-5.5.0-10`: the primary node is now
  registered with a retry loop (matching the standby path) and the
  role probe retries until definitive. Previously `repmgrd-entrypoint`
  ran a single `repmgr primary register` under `set -e`; on a slow or
  contended host that register could race the postgresql container's
  init SQL (`CREATE EXTENSION repmgr`, repmgr user) and fail,
  crash-looping repmgrd into a backoff that outlived the install wait
  and failed the deploy. No chart behavior change beyond the image tag.

## Migrating from 0.6.88

`helm upgrade my-release cagriekin/pgvector` with image
`cagriekin/repmgr:trixie-5.5.0-10` is the migration; PostgreSQL pods
roll once for the new image tag.

## 0.6.88

### Fixed

- A full-cluster restart after a failover no longer rolls the database
  back to the failover point and destroys the surviving newer data
  (#125). Under the default `OrderedReady`, the lowest-ordinal pod is
  recreated first and alone, so the stale ex-primary (older timeline)
  came up read-write and the real primary (newer timeline) then
  re-cloned from it. Three layers fix it:
  1. The repmgr image (tag `trixie-5.5.0-9`) no longer re-clones a
     primary-state data directory by ordinal in `init-repmgr.sh`; it
     defers to the entrypoint guard, which only ever rewinds FORWARD to
     a newer-timeline peer. This stops the backward clone that destroyed
     data and makes role follow data state, not pod ordinal.
  2. A node whose timeline is at least as high as every reachable
     primary stays a primary instead of cloning down to a stale one.
  3. The service-updater records the highest-timeline primary in a
     durable, runtime-owned ConfigMap (`<fullname>-primary`) and refuses
     to route writes to a lone primary below that highwater -- so the
     stale pod that boots first under OrderedReady is never selected,
     while a legitimate new failover (always a higher timeline) is not
     blocked. The marker is written via kubectl at runtime, not as a
     helm template, so `helm upgrade` / ArgoCD sync cannot reset it.

## Migrating from 0.6.87

`helm upgrade my-release cagriekin/pgvector` plus the new image tag
`cagriekin/repmgr:trixie-5.5.0-9` is the migration; PostgreSQL pods roll
once (new image, new `PRIMARY_MARKER` env). The repmgr Role gains
`configmaps` get/create/patch for the marker. Running repmgr on
`postgresql.persistence.enabled=false` remains unsupported for the
full-restart case (the data dir must survive). If the recorded
highest-timeline primary is ever permanently lost, the service-updater
logs the exact `kubectl delete configmap <fullname>-primary` command to
accept its data loss and resume.

## 0.6.87

### Fixed

- The service-updater no longer repoints the write Service to a
  resurrected stale primary (#124). `get_current_master` trusted each
  node's self-reported `repmgr.nodes` metadata and returned the first
  responder in ordinal order, so a stale ex-primary still claiming
  `type=primary` in its own metadata would win and the selector would
  flip to it (with the readonly Service then serving the other
  timeline) -- silent data divergence. Master determination now
  classifies nodes by actual role (`pg_is_in_recovery()`), and the
  selector moves only when exactly one live primary exists; two or more
  is treated as a split-brain and never used to repoint.
- Split-brain fence now selects the survivor by timeline then numeric
  LSN, not a lexicographic string compare (#131). `pg_current_wal_lsn()`
  returns unpadded hex, so `[[ a > b ]]` mis-ordered LSNs across
  digit-width boundaries (`9/..` vs `10/..`) and could keep the behind
  node while wiping the ahead one. Timeline now dominates the choice (a
  stale primary can hold a higher LSN on the old timeline than the
  promoted primary on the new one), LSN segments are compared with
  `16#` arithmetic, and every stale primary is fenced and deleted (not
  just the last one seen) so 3+ way split-brains fully resolve; each
  deleted pod rejoins as a standby via the image's pg_rewind guard.

## Migrating from 0.6.86

`helm upgrade my-release cagriekin/pgvector` is the entire migration. No
pods roll: the service-updater ConfigMap is not checksummed into the
StatefulSet pod template, so running sidecars pick up the new logic on
their next restart (or restart the StatefulSet to apply immediately).
The fixes are behavioral and only change what happens during a
stale-primary resurrection or a split-brain.

## 0.6.86

### Changed

- The stale-primary protection for issue #123 moved from a chart-side
  bash wrapper into the repmgr image entrypoint (image tag
  `trixie-5.5.0-8`), so it runs on every container start, including
  container-only restarts (CrashLoopBackOff, OOM, liveness kill) that
  never re-run the init container -- the exact gap that let a crashed
  primary resume read-write on a stale timeline after a standby was
  promoted. Detection now reads the peer's timeline from
  `pg_walfile_name(pg_current_wal_lsn())` (which reflects a fast
  promotion immediately, unlike `pg_control_checkpoint()` which lags by
  minutes under load), settles only while no peer is reachable so a
  healthy primary restart adds no latency, and fails closed when the
  local timeline is unreadable while a peer is primary. Repair is an
  in-place `repmgr node rejoin --force-rewind` (pg_rewind works because
  PostgreSQL 18 initdb enables data checksums by default), falling back
  to a full re-clone only if rewind fails; a node whose data is empty
  while the cluster already has a primary refuses to initialize a
  divergent database. The chart now invokes the image entrypoint
  directly, passes `REPMGR_NODE_COUNT` so the peer scan matches the
  cluster size, and the obsolete `repmgr.stalePrimary.action` value
  was removed.

## Migrating from 0.6.85

`helm upgrade my-release cagriekin/pgvector` is the entire migration; the
StatefulSet pod template changes (new image tag, clean entrypoint
command), so PostgreSQL pods roll once. Running repmgr on
`postgresql.persistence.enabled=false` (emptyDir) is not recommended:
a container restart still rejoins correctly, but a pod recreation loses
the data dir, and if a standby was promoted in the meantime the node
refuses to initialize rather than fork a divergent cluster -- use
persistent volumes so pg_rewind/clone can repair it.

## 0.6.85

### Fixed

- A crashed primary no longer resurrects as a stale read-write primary
  when only its container restarts (#123). Re-clone logic lives in the
  repmgr-init initContainer, which does not re-run on container-only
  restarts (CrashLoopBackOff, OOM kills), so after a standby promotion
  the old primary would come back read-write on the stale timeline —
  a split-brain under default values. The postgresql container start
  is now wrapped by a guard: before starting read-write with existing
  data, it scans peers for an active primary on a NEWER timeline
  (promotion always bumps the timeline, so newer-elsewhere is proof of
  staleness) and refuses to start. `repmgr.stalePrimary.action`
  controls recovery: `reclone` (default) deletes the own pod so the
  existing repmgr-init re-clone and repmgrd re-register pipeline
  repairs the node; `halt` crash-loops with the data directory left
  untouched for inspection. pg_rewind-based repair is not possible on
  these clusters (initdb runs without data checksums or
  wal_log_hints), so re-clone via pod recreation is the repair path.
  The guard also refuses to initialize a fresh database when the data
  directory is empty but a peer is already an active primary
  (reachable on ordinal 0 without persistent storage, whose init path
  assumes first-boot), which previously bootstrapped a brand-new
  divergent primary next to the live cluster. Automatic re-clone of
  ordinal 0 therefore requires persistent storage; without it the pod
  halts with a clear error instead of silently splitting the cluster.

## Migrating from 0.6.84

`helm upgrade my-release cagriekin/pgvector` is the entire migration.
The StatefulSet pod template changes (wrapped container command), so
PostgreSQL pods roll once. Behavior changes only in the stale-primary
scenario, which previously produced a silent split-brain.

## 0.6.84

### Fixed

- The prometheus exporter `/metrics` endpoint returned HTTP 500 on
  every scrape in the unpublished 0.6.75-0.6.83 versions: the #22
  custom query group was named `pg_replication`, colliding with the
  built-in replication collector's `pg_replication_lag_seconds`
  (the Prometheus registry rejects two metrics with the same name
  and different help text, failing the whole scrape). The group is
  now `pg_wal_replication` and no longer duplicates the built-in
  lag metric; the 0.6.75 notes were corrected in place.

## Migrating from 0.6.83

`helm upgrade my-release cagriekin/pgvector` is the entire migration.
With the exporter enabled the configmap change rolls only the
exporter Deployment; database pods do not roll.

## 0.6.83

### Added

- PGPool troubleshooting guide at the end of the README (mirrored in
  pgvector): isolating connectivity failures between PGPool-II and the
  backends, checking backend status via `SHOW pool_nodes` and the pcp
  commands authenticated from the pgpool admin Secret, post-failover
  recovery including the `PrimaryChanged` Kubernetes Events emitted by
  the service-updater, readonly Service endpoint checks, and log
  locations with common messages (#25).

## Migrating from 0.6.82

Documentation only; no rendered resources change and no pods roll.

## 0.6.82

### Added

- Multi-Zone Deployment section in the README (#24): the built-in
  hostname and zone anti-affinity defaults, enforcing a hard zone
  requirement via `postgresql.affinity` (which replaces the built-in
  rules wholesale), spreading PGPool-II with
  `pgpool.topologySpreadConstraints`, `WaitForFirstConsumer` storage
  classes and the zonal volume pinning trade-off, and routing reads
  across zones through the `<fullname>-readonly` Service.

## Migrating from 0.6.81

Documentation only; no rendered resources change and no pods roll.

## 0.6.81

### Added

- The service-updater sidecar now records a core/v1 Kubernetes Event
  (reason `PrimaryChanged`, type Normal) on the primary Service every
  time it actually changes the selector to a new primary (#23), with
  the old and new pod names in the message, so failover history is
  visible via `kubectl describe service` and `kubectl get events`.
  The Event is created strictly after a successful selector patch and
  is best-effort: creation failures are logged as warnings and never
  fail or delay failover. The repmgr Role additionally grants
  `create` on core `events`.

## Migrating from 0.6.80

`helm upgrade my-release` is the entire migration. No pods roll with default values: the service-updater ConfigMap is not checksummed into the StatefulSet pod template and the Role is patched in place. Running sidecars keep executing the already-loaded script, so PrimaryChanged events start appearing after each pod's next restart. No new values.

## 0.6.80

### Added

- Read-only replica Service `<fullname>-readonly` for routing read traffic to standbys (#17), rendered whenever repmgr is enabled. Service selectors are equality-only and cannot express "not the primary", so the service selects a new `pg-role: standby` pod label that the service-updater sidecar now converges on every postgresql pod each reconciliation tick (the resolved primary gets `pg-role: primary`, everything else `standby`; pods recreated or added by scale-up are picked up on the next tick). Pods without the label are never selected, so the primary can never leak into the readonly endpoints. The repmgr Role's pods rule gains `get`/`list`/`patch` alongside the existing `delete`.

## Migrating from 0.6.79

`helm upgrade my-release cagriekin/pgvector` is the entire migration; no pods roll with default values (the StatefulSet pod template is unchanged and the service-updater configmap is not checksummed into it). Because the running service-updater process does not re-read its script, pg-role labeling -- and therefore readonly endpoints -- only activates once the service-updater containers restart (next pod roll or container restart); until then, and with `postgresql.replicaCount: 0` permanently, the `<fullname>-readonly` Service exists but has no endpoints, which is the safe default (unlabeled pods are never selected, so reads can never hit the primary by accident). The RBAC change applies immediately.

## 0.6.79

### Changed

- PGPool admin (PCP) credentials moved out of the pgpool ConfigMap and
  into a Secret (#15). `pgpool.admin.username` / `pgpool.admin.password`
  (defaults `admin`/`admin`) render into a chart-managed Secret, or
  bring your own via
  `pgpool.admin.existingSecret.{enabled,name,usernameKey,passwordKey}`.
  The init container now generates `pcp.conf` from the Secret at pod
  startup, so the plaintext password no longer lands in a ConfigMap.
  The old `pgpool.adminUsername` / `pgpool.adminPassword` values were
  removed and fail rendering when still set, instead of being silently
  ignored.

## Migrating from 0.6.78

With default values (pgpool.enabled=false) nothing changes and no pods roll. With PGPool enabled, the pgpool Deployment rolls once on upgrade (pcp.conf left the ConfigMap, so the config checksum changes); PostgreSQL pods do not roll. pgpool.adminUsername/pgpool.adminPassword were renamed: anyone setting them must move to pgpool.admin.username/pgpool.admin.password or pgpool.admin.existingSecret — rendering fails fast with a pointer to the new keys until they do. PCP credentials themselves are unchanged for default installs (admin/admin, now stored in a Secret).

## 0.6.78

### Changed

- Extension paths are no longer hardcoded to PostgreSQL 18 (#18). The
  copy-base-ext/copy-ext init-container `cp` commands and the
  ext-lib/ext-share volumeMounts now derive
  `/usr/lib/postgresql/<major>/lib` and
  `/usr/share/postgresql/<major>/extension` from the new
  `postgresql.majorVersion` value (default `"18"`), validated via
  `required` when `postgresql.extensions.enabled=true`. Keep it in
  sync with `postgresql.image.tag` when running a different major.

## Migrating from 0.6.77

`helm upgrade my-release cagriekin/pgvector` is the entire migration. With default values nothing rolls: `postgresql.majorVersion` defaults to "18", so every rendered manifest is byte-identical to the previous release (the affected paths only render when `postgresql.extensions.enabled=true`, and even then they resolve to the same /18/ paths). Users running a non-18 image with extensions enabled should set `postgresql.majorVersion` to match their image's major version; leaving it empty now fails the render with a clear error.

## 0.6.77

### Added

- `repmgr.monitoringHistoryDays` (default `7`) bounds the
  `repmgr.monitoring_history` table (#19). repmgrd runs with
  `monitoring_history=true` but repmgr 5.x has no conf-based retention
  (the image's `monitoring_history_keep` line is silently ignored as an
  unknown parameter), so the table grew forever. The repmgrd sidecar now
  spawns a resilient background loop that once per day, on the primary
  only, runs `repmgr cluster cleanup --keep-history=<days>`; cleanup
  failures log a warning and never take down repmgrd.

## Migrating from 0.6.76

`helm upgrade my-release cagriekin/pgvector` is the entire migration. With repmgr enabled (the default) the StatefulSet pod template changes (new env var and startup script in the repmgrd sidecar), so the postgresql pods roll once via the normal rolling update; repmgr handles the failover as on any upgrade. The first prune of an existing oversized monitoring_history table happens within 24h of the new pods starting. With repmgr disabled nothing changes and no pods roll.

## 0.6.76

### Added

- Zone-aware pod anti-affinity on the postgresql StatefulSet (#16). The
  default affinity block now includes a preferred (soft) podAntiAffinity
  term on `topology.kubernetes.io/zone` (weight 100) alongside the
  existing required hostname term, so pods spread across availability
  zones when possible while hostname spreading stays mandatory.
  Single-zone clusters are unaffected (the zone rule is best-effort),
  and a user-supplied `postgresql.affinity` still replaces the default
  block wholesale.

## Migrating from 0.6.75

With default values the StatefulSet pod template changes (a new preferred zone anti-affinity term), so postgresql pods roll once on upgrade following the chart's update strategy. The new rule is preferred (soft): scheduling behavior only changes on multi-zone clusters where the scheduler will now favor spreading pods across zones; single-zone clusters schedule exactly as before. Releases that set postgresql.affinity are unaffected — their custom affinity still replaces the default block entirely. No values changes or manual action required.

## 0.6.75

### Added

- Replication recovery-state and WAL-apply metrics in the prometheus
  exporter (#22): a `pg_wal_replication` custom query group exposes
  `pg_wal_replication_in_recovery` (`pg_is_in_recovery()` as a gauge
  — summing `in_recovery == 0` across the release's instances detects
  split-brain) and `pg_wal_replication_receive_replay_lag_bytes`
  (receive/replay LSN diff, `0` on the primary), alongside the
  exporter's built-in `pg_replication_lag_seconds` and
  `pg_replication_is_replica`. The queries run on every instance via
  the exporter's multi-DSN `/metrics` and the per-pod `/probe`
  ServiceMonitor targets, so standby lag is directly visible. The
  custom group deliberately avoids the `pg_replication` namespace:
  registering a metric name the built-in replication collector
  already serves makes the registry reject every scrape with HTTP
  500.

## Migrating from 0.6.74

`helm upgrade my-release cagriekin/pgvector` is the entire migration. With the default `prometheusExporter.enabled=false` nothing is rendered and no pods roll. With the exporter enabled, the configmap change rolls only the exporter Deployment (via its checksum/config annotation); database pods do not roll and no values changes are required — the new metrics appear on the next scrape.

## 0.6.74

### Fixed

- The backup script now verifies at least one backup newer than
  `RETENTION_DAYS` exists under the S3 prefix before running retention
  cleanup (#21). Previously `mc find --older-than --exec rm` ran
  unconditionally, so if uploads had been broken (or landing under a
  different prefix) for longer than `backup.retentionDays`, cleanup
  deleted every remaining backup. When no recent backup is visible the
  job now exits 1 without deleting anything. In the normal flow the
  just-uploaded dump satisfies the check, so the guard only fires when
  something is genuinely wrong.

## Migrating from 0.6.73

`helm upgrade my-release cagriekin/pgvector` is the entire migration. No pods roll with default values; with `backup.enabled=true` only the backup ConfigMap changes, which the next CronJob run picks up. No values changes are required. The backup job now fails (exit 1) instead of deleting when no backup newer than retentionDays is visible under the configured prefix — a condition that previously resulted in silent total deletion.

## 0.6.73

### Changed

- Default `postgresql.livenessProbe.failureThreshold` raised from 6
  to 10 (#20). With the default `periodSeconds: 10` the kubelet now
  waits 100s of failed `pg_isready` checks before restarting
  PostgreSQL instead of 60s, so sustained heavy load no longer
  triggers false liveness restarts. The readiness probe defaults are
  unchanged.

## Migrating from 0.6.72

With default values the StatefulSet pod template changes (livenessProbe.failureThreshold 6 -> 10), so PostgreSQL pods WILL roll once on upgrade. No action is required; releases that already override postgresql.livenessProbe.failureThreshold in their own values are unaffected and do not roll because of this change.

## 0.6.72

### Added

- Complete Chart.yaml metadata (#114): `home`, `icon`, `sources` and
  `maintainers` alongside the existing `keywords`, shown by Artifact
  Hub and `helm show chart`.

## Migrating from 0.6.71

`helm upgrade my-release cagriekin/pgvector` is the entire migration.
Metadata only; no rendered resources change and no pods roll.

## 0.6.71

### Fixed

- NetworkPolicy egress no longer hardcodes port 443 as the only
  external port (#113). The postgresql policy now also allows 6443
  (API servers on kubeadm-style clusters, used by the service-updater
  sidecar and lifecycle-hook kubectl) and, when pgBackRest is enabled,
  the port derived from `pgbackrest.s3.endpoint` (explicit port wins;
  otherwise `http://` maps to 80 and anything else to 443). Previously
  WAL archiving to S3 endpoints on non-443 ports (e.g. MinIO `:9000`)
  and kubectl against 6443 API servers were silently dropped.

### Added

- `networkPolicy.postgresql.extraEgress` and
  `networkPolicy.pgpool.extraEgress` (both default `[]`) for
  additional egress rules, mirroring the existing `extraIngress`.

## Migrating from 0.6.70

`helm upgrade my-release cagriekin/pgvector` is the entire migration.
No pods roll. With `networkPolicy.enabled=false` (the default) nothing
changes; with it enabled the postgresql policy additionally allows
egress to 6443 and the pgBackRest S3 endpoint port.

## 0.6.70

### Added

- Per-component `priorityClassName` support (#112, shared templates
  with the pg chart): `postgresql.priorityClassName`,
  `pgpool.priorityClassName`, `prometheusExporter.priorityClassName`,
  `backup.priorityClassName` and
  `pgbackrest.cronjob.priorityClassName` (all default `""`).

## Migrating from 0.6.69

`helm upgrade my-release cagriekin/pgvector` is the entire migration.
With the default empty values nothing is rendered and no pods roll.

## 0.6.69

### Added

- `imagePullSecrets` (top-level value, default `[]`) now propagates to
  every pod template (#111, shared templates with the pg chart): the
  PostgreSQL StatefulSet, the pgpool and prometheus exporter
  Deployments, and the backup and pgBackRest CronJobs.

## Migrating from 0.6.68

`helm upgrade my-release cagriekin/pgvector` is the entire migration.
With the default `imagePullSecrets: []` nothing is rendered and no
pods roll.

## 0.6.68

### Fixed

- Credentials containing special characters no longer corrupt pgpool
  and exporter configuration (#108, shared templates with the pg
  chart): placeholder substitution is now a byte-safe awk splice with
  context-appropriate escaping, pgpool check passwords come from a
  `TEXT`-prefixed pool_passwd instead of pgpool.conf strings, and the
  exporter DSN is assembled with percent-encoded credentials in an
  init container instead of raw `$(VAR)` expansion.
- pgpool probes now run a query through pgpool instead of a TCP
  connect (#122), so a backends-down wedge fails liveness and
  self-heals, and the pgpool pod template carries a configmap
  checksum so config changes roll the pods. See the pg chart 0.5.66
  notes for details.

## Migrating from 0.6.67

`helm upgrade my-release cagriekin/pgvector` is the entire migration.
The pgpool and exporter pod templates change, so those deployments
roll once; the PostgreSQL StatefulSet is untouched.

## 0.6.67

### Fixed

- Disabling `postgresql.configuration` and `pgbackrest` after they had
  been enabled bricked the cluster on the next pod restart (#107,
  shared template with the pg chart): the persisted `include_dir` line
  pointed at the removed conf.d mount. The setup-config init container
  now always runs and strips the stale line when both features are
  disabled.

## Migrating from 0.6.66

`helm upgrade my-release cagriekin/pgvector` is the entire migration.
The StatefulSet pod template changes, so pods roll once. Clusters
already crash-looping from this defect are repaired by the upgrade.

## 0.6.66

### Fixed

- The postgresql preStop hook no longer attempts to promote a standby
  (#102, shared template with the pg chart); it only stops PostgreSQL
  cleanly and leaves promotion to repmgrd. The old remote
  `pg_promote()` never executed (silent auth failure), and making it
  work bypasses repmgr metadata and crash-loops every repmgrd; see the
  pg chart 0.5.64 notes.

## Migrating from 0.6.65

`helm upgrade my-release cagriekin/pgvector` is the entire migration.
The StatefulSet pod template changes, so pods roll once. Primary
shutdown during the roll is now ~30s faster; failover behavior is
unchanged because the removed promotion never executed.

## 0.6.65

### Fixed

- Primary discovery and repmgrd pre-register fixes shared with the pg
  chart (#103, #104, #105): the postStart discovery loop now scans all
  `replicaCount + 1` ordinals instead of stopping one short, repmgrd
  role detection uses repmgr credentials instead of a hardcoded
  `psql -U postgres`, the peer scan bound derives from `replicaCount`
  instead of a hardcoded `seq 0 9`, and the type-backfill node id is
  read from the generated `repmgr.conf` instead of re-deriving the
  `ordinal + 1000` convention.

## Migrating from 0.6.64

`helm upgrade my-release cagriekin/pgvector` is the entire migration.
The StatefulSet pod template changes, so pods roll once.

## 0.6.64

### Fixed

- `helm upgrade` no longer repoints the primary Service selector back
  to pod-0 (#109, shared template with the pg chart). The rendered
  Service preserves the live `statefulset.kubernetes.io/pod-name`
  selector via `lookup`, falling back to pod-0 only at bootstrap.
  Previously every upgrade after a failover routed writes at a
  read-only standby until the service-updater's next tick, and helm v4
  upgrades failed outright with a field-manager conflict on
  `.spec.selector`.

## Migrating from 0.6.63

`helm upgrade my-release cagriekin/pgvector` is the entire migration;
see the pg chart 0.5.62 notes for the helm v4 conflict details.

## 0.6.63

### Fixed

- Rendering now fails fast when `repmgr.enabled=false` is combined with
  `postgresql.replicaCount > 0` (#106, shared template with the pg
  chart). Without repmgr the extra StatefulSet pods were independent
  PostgreSQL instances with no replication, silently serving empty or
  diverged data through PGPool. Standalone mode requires
  `postgresql.replicaCount=0`.

## Migrating from 0.6.62

`helm upgrade my-release cagriekin/pgvector` is the entire migration
for repmgr deployments and single-instance standalone deployments.
Values combining `repmgr.enabled=false` with
`postgresql.replicaCount > 0` are now rejected at template time; see
the pg chart 0.5.61 migration notes for recovery guidance.

## 0.6.62

### Fixed

- 0.6.61 dropped the image entrypoint's `Waiting for local PostgreSQL`
  and `primary register --force` steps along with the broken standby
  verify, so primary pods crashed at boot. Restore both in the chart
  wrapper: wait for local PG via `pg_isready`, then branch on
  `pg_is_in_recovery()` — `f` runs `primary register --force`, `t`
  runs the existing standby pre-register block. Standby gate changed
  from `ORDINAL != 0` to `IN_RECOVERY = t` so a failed-over pod-0
  rejoining as standby also takes the standby path.

## Migrating from 0.6.61

`helm upgrade my-release cagriekin/pgvector` is the entire migration.
No PVC recreate, no StatefulSet recreate, no password rotation, no
forced failover.

## 0.6.61

### Fixed

- Bypass the repmgr image's `repmgrd-entrypoint.sh` and exec `repmgrd`
  directly from the StatefulSet's repmgrd container command. The image
  entrypoint re-runs `standby register --force` (which on PG18 +
  repmgr 5.5.0-7 lands `type=''` again) and then verifies via
  `psql -h <primary> -U repmgr -d repmgr` without `PGPASSWORD`. Internal
  cluster traffic hits `scram-sha-256` in pg_hba, the verify query
  comes back empty, and the loop exits 1 with
  `Primary does not show node N as standby (current type: )`. The
  pre-register block in this chart already registers the standby and
  backfills `type='standby'`, so the image's register+verify is
  redundant.

## Migrating from 0.6.60

`helm upgrade my-release cagriekin/pgvector` is the entire migration.
No PVC recreate, no StatefulSet recreate, no password rotation, no
forced failover. Standby pods that were CrashLooping on repmgrd
converge on their next restart; unaffected clusters see no behaviour
change.

## 0.6.60

### Fixed

- Defensive `UPDATE repmgr.nodes SET type='standby' WHERE node_id=<local>
  AND (type IS NULL OR type='')` after pre-register on the primary.
  Some PG18 + repmgr image combos report `standby registration complete`
  but leave the row's `type` empty, breaking the image's verify-loop
  with `Primary does not show node N as standby (current type: )`.
  WHERE clause makes the UPDATE a no-op on already-correctly-typed
  rows.
- Test: new `pg/tests/test-repmgr-chaos.sh` deletes the standby pod
  3 times and re-asserts `type='standby'` after each replacement —
  the post-restart re-occurrence shape that manual SQL fixes cannot
  cover. Wired into `Makefile` and CI.

## Migrating from 0.6.59

`helm upgrade my-release cagriekin/pgvector` is the entire migration.
No PVC recreate, no StatefulSet recreate, no password rotation, no
forced failover. Affected clusters converge `type='standby'` on the
next standby restart; unaffected clusters see no behaviour change.

## 0.6.59

### Fixed

- `fix_user_auth` postStart hook (0.6.58) used
  `psql -c "DO $$ ... :'u' ... $$;"`. `psql -c` does **not** perform
  `:'var'` substitution — per docs, the command must contain "no
  psql-specific features". The server received `:'u'` literally and
  rejected every call with `ERROR: syntax error at or near ":"`; the
  MD5→SCRAM rehash silently never ran. Connectivity kept working because
  the md5-fallback line in `pg_hba.conf` accepted the legacy hashes,
  masking the failure on noisy clusters.
  Fix: build the SQL into a bash variable and feed it to psql via
  here-string (`<<<`), which goes through the MainLoop reader where
  `:'var'` IS substituted. Values flow through per-session GUCs
  (`myvars.tgt_user` / `myvars.tgt_pass` — `user` would clash with the
  reserved keyword) read back inside the DO block via `current_setting()`.
  PG<14 skip, `format('%I/%L')` quoting, idempotent `rolpassword LIKE
  'md5%'` gate preserved. Failure now logs a loud line to pod stdout
  instead of being swallowed by `>/dev/null`.
- Standby `repmgr.nodes` row landed with `type=''` on the primary because
  `cagriekin/repmgr:trixie-5.5.0-7`'s entrypoint runs `repmgr standby
  register --force` without `--upstream-node-id`, crashing the standby
  with `Primary does not show node N as standby`. The chart's `repmgrd`
  container now pre-registers with an explicit upstream node_id and
  delegates to the image entrypoint. Workaround until the image ships
  the fix.

## Migrating from 0.6.58

`helm upgrade my-release cagriekin/pgvector` is the entire migration:
no PVC recreate, no StatefulSet recreate, no password rotation, no
forced failover, no new required `values.yaml` field, PG13 still
skipped. The MD5→SCRAM rehash completes on the first 0.6.59 pod start
(idempotent on re-run).
