# Environment variables

Environment variables injected by the chart into the containers it runs. The
chart injects these from `values.yaml` / Kubernetes Secrets; they are not meant to
be set by hand. The `pgvector` chart shares these templates and injects the same
set.

Required/optional is from the consuming process's perspective at runtime. Secrets
(`*_PASSWORD`) come from the chart-managed Secret or `postgresql.existingSecret`.

## postgresql container (always)

| Variable | Type | Required | Default / source | Consumer |
|----------|------|----------|------------------|----------|
| `PGDATA` | string | yes | `/var/lib/postgresql/data/pgdata` | postgres / entrypoint |
| `POSTGRES_USER` | string | yes | secret (`username`) | entrypoint, exporter, pgpool, agent (required: superuser for role provisioning over the local socket) |
| `POSTGRES_PASSWORD` | string | yes | secret (`password`) | entrypoint |
| `POSTGRES_DB` | string | yes | secret (`database`) | entrypoint, agent (required: database for role provisioning; the application role owns it, unless it is `postgres`) |
| `APP_USER` | string | yes | `postgresql.app.username` (`app_user`) | agent (provisions the non-superuser application role on the primary), standalone postStart (same) |
| `APP_PASSWORD` | string | yes | secret (`app-password`, or `postgresql.existingSecret.appPasswordKey`) | agent, standalone postStart |
| `PGPOOL_CHECK_USER` | string | yes | `pgpool.checkUser.username` (`pgpool_check`) | agent (provisions pgpool's check role: `pg_monitor`, `pg_use_reserved_connections`), standalone postStart (same) |
| `PGPOOL_CHECK_PASSWORD` | string | yes | secret (`pgpool-check-password`, or `postgresql.existingSecret.pgpoolCheckPasswordKey`) | agent, standalone postStart |
| `LD_LIBRARY_PATH` | string | no | `/usr/lib/postgresql/<major>/extra-lib` | dynamic linker (`postgresql.extensions.extraLibs`, #309; emitted only when non-empty) |

## repmgr (both failover modes, when `ha.enabled=true`)

| Variable | Type | Required | Default / source | Consumer |
|----------|------|----------|------------------|----------|
| `REPMGR_USER` | string | yes | `ha.username` | entrypoint (creates the role), agent (replication auth) |
| `REPMGR_PASSWORD` | string | yes | secret (`repmgr-password`) | entrypoint (creates the role), agent (replication auth) |
| `REPMGR_DB` | string | yes | `ha.database` | entrypoint (creates the database), agent (`dbname` in `primary_conninfo`) |
| `HEADLESS_SERVICE` | string | yes | `<fullname>-headless.<ns>.svc.cluster.local` | agent (peer FQDNs) |
| `REPMGR_NODE_COUNT` | number | no | not set by the chart since 2.6.0 (#373) | agent: fallback node count only until its first successful read of the StatefulSet's `spec.replicas`, which is where the expected node count comes from (it needs `get` on the StatefulSet, granted by the chart's Role). Rendering it from `replicaCount` rolled every pod on every scale. |
| `NAMESPACE` | string | yes | fieldRef `metadata.namespace` | agent |
| `PRIMARY_MARKER` | string | yes | `<fullname>-primary` | agent (#125 highwater) |

## HA only (`ha.enabled=true`)

The lease-based Go agent (`pg-ha-agent`, PID 1 in the postgresql container) reads
these; `config.Load` fail-fasts at boot if any is missing.

| Variable | Type | Required | Default / source | Consumer |
|----------|------|----------|------------------|----------|
| `POD_NAME` | string | yes | fieldRef `metadata.name` (the Lease holder identity) | agent |
| `POD_REVISION` | string | no | fieldRef `metadata.labels['controller-revision-hash']` | agent (reloads postgres on a `conf.d` change only while it equals the StatefulSet's `status.updateRevision`; unset disables the reload) |
| `LEASE_NAME` | string | yes | `<fullname>-leader` | agent (leadership Lease) |
| `LEASE_DURATION` | duration | yes | `ha.agent.leaseDuration` (15s) | agent (leaderelection) |
| `RENEW_DEADLINE` | duration | yes | `ha.agent.renewDeadline` (10s) | agent |
| `RETRY_PERIOD` | duration | yes | `ha.agent.retryPeriod` (2s) | agent |
| `RECONCILE_INTERVAL` | duration | yes | `ha.agent.reconcileInterval` (5s) | agent (tick) |
| `SATURATION_GRACE` | duration | yes | `ha.agent.saturationGrace` (2m) | agent (how long a local "too many clients" refusal counts as alive for self-health) |
| `MASTER_SERVICE` | string | yes | `<fullname>` (write Service whose selector the agent patches) | agent |
| `POD_SELECTOR` | string | yes | chart selector labels + `component=postgresql` | agent (pg-role labeling) |
| `DCS_BACKEND` | enum | yes | `ha.agent.dcs.backend` (`kubernetes`/`etcd`) | agent (leadership store) |
| `POD_CIDR` | CIDR | yes | `ha.agent.podCidr` (`10.0.0.0/8`) | agent (hardened pg_hba: trusted pod network) |
| `POSTGRESQL_PGHBA` | newline-list | no | `postgresql.pgHba` (joined) | agent (user pg_hba rules, above the catch-alls) |
| `TLS_ENABLED` | boolean | no | `"true"` when `postgresql.tls.enabled` (emitted only then) | agent (#335: verifies from the running postmaster that `SHOW ssl` is actually `on`, and publishes `pg_ha_agent_tls_inactive` when it is not) |
| `TLS_REQUIRE_SSL` | boolean | no | `postgresql.tls.require` (emitted only under `postgresql.tls.enabled`) | agent (pg_hba: `hostssl` instead of `host` on the pod CIDR) |
| `TLS_CLIENT_CERT_AUTH` | boolean | no | `postgresql.tls.clientCertAuth` (emitted only under `postgresql.tls.enabled`) | agent (pg_hba: `clientcert=verify-ca` on the app catch-all, with per-user exemptions for the replication/superuser/monitoring roles) |
| `MONITORING_USER` | string | no | `prometheusExporter.monitoringUser.username` (emitted only when the exporter and its managed user are enabled, under `postgresql.tls.enabled`) | agent (pg_hba: exempts the exporter's role from `clientcert=verify-ca`, which it cannot present) |
| `MIGRATE_LEGACY_MD5_USERS` | boolean | no | `postgresql.migrateLegacyMd5Users` (always emitted) | agent (#199: re-hashes the managed users md5 -> scram-sha-256 once this node is serving read-write, replacing the postStart hook that never ran on an in-process promotion) |
| `CASCADE_REPLICATION` | boolean | no | `ha.agent.cascadingReplication` (`false`) | agent (cascading replication, #29; emitted only when true) |
| `MAX_LAG_ON_FAILOVER_BYTES` | non-negative integer | no | `ha.agent.maximumLagOnFailover` (`0`) | agent (#273 RPO gate: refuses automatic promotion when the standby trails the marker-recorded primary position by more; emitted only when > 0; a value that does not parse fails startup) |
| `PG_HA_RESIZE` | JSON | no | `postgresql.standbyResources` / `pgbackrest.standbyResources` (unset) | agent (#386 in-place resize: per container, the primary and standby `requests`/`limits`; the agent patches its own pod's `pods/resize` subresource to the size its role calls for. Emitted only when a standby size is set; a malformed spec, an unknown container or a size without cpu and memory under both requests and limits fails startup) |
| `SYNC_REPLICATION_SLOTS` | boolean | no | `ha.agent.syncReplicationSlots` (`false`) | agent (logical failover slot sync, #308; emitted only when true) |
| ~~`USE_REPLICATION_SLOTS`~~ | — | — | **removed in 2.0.0 (#290)** | Nothing. It configured the init container's `repmgr standby clone`; the agent owns cloning and always uses a slot |
| `MECHANISM` | enum | no | `ha.agent.mechanism` (`native` only) | agent (HA mechanics, #287). **Always emitted since #294**, not only at a non-default value: `native` is the default, and an agent built before #294 assumes `repmgr` when this is absent, so omitting it would run the removed mechanism during a two-step image-then-chart release. The shell no longer reads it -- the repmgr paths it used to gate are gone (#290). An explicit `repmgr` is rejected at render time |
| `PG_MAJOR` | digits | no | image `ENV` from the Dockerfile's `ARG PG_MAJOR` (`18`) | agent (versioned bindir `/usr/lib/postgresql/<major>/bin`, #269) |
| `PGBACKREST_ENABLED` | boolean | no | `"true"` when `pgbackrest.enabled` | agent (control API backup routes) |
| `PGBACKREST_STANZA` | string | no | `pgbackrest.stanza` | agent (`pgbackrest info`), archive_command |

Lease timings must satisfy `LEASE_DURATION > RENEW_DEADLINE > RETRY_PERIOD`
(validated at boot). The agent also writes a `0600 ~/.pgpass` from `REPMGR_*` so a
passwordless `primary_conninfo` can authenticate streaming replication.

### Not injected by the chart: `KUBECONFIG` (#317)

`KUBECONFIG` is the one variable the agent reads that the chart never sets. When it
is present the agent reaches the
apiserver through that kubeconfig instead of the in-cluster ServiceAccount; when it is
absent — the default — the in-cluster path is used exactly as before. It exists so a
cluster whose egress policy denies pod traffic to the apiserver can route the agent
through an in-cluster proxy, which needs a different **address** while still verifying
the apiserver's own **certificate** (`server:` + `tls-server-name:`).

| Variable | Type | Required | Default / source | Consumer |
|----------|------|----------|------------------|----------|
| `KUBECONFIG` | path(s) | no | operator-supplied via `postgresql.extraEnv` (postgresql container) or `pgbackrest.extraEnv` (#323, every pgbackrest container); unset by default | agent (mutation client **and** the Lease DCS), `kubectl` — including the backup CronJob's |

The two supply routes are separate lists on purpose and a cluster that needs this route
needs it in both. `postgresql.extraEnv` reaches the postgresql container only; the
pgBackRest backup CronJob runs in its own pod and is an apiserver client in its own right
(it resolves the primary from EndpointSlices, then drives pgBackRest with `kubectl exec`),
so it takes `KUBECONFIG` from `pgbackrest.extraEnv` instead — which also carries it to the
`pgbackrest` sidecar, the `pgbackrest-bootstrap` init container, and the restore and
validation workloads. The chart keeps the two `extraEnv` surfaces apart so a KUBECONFIG meant
for pgBackRest cannot silently redirect the agent's own API client.

Set but unreadable/malformed/contextless is a startup failure naming the file, never a
silent fall back to in-cluster. `~/.kube/config` is deliberately not consulted. The boot
log's `apiserver=` field records which route was taken. Note that `kubectl` is *not* as
strict — its deferred loader does fall back to in-cluster on an empty or contextless
kubeconfig — so the backup CronJob's `kubectl exec` may silently take the in-cluster route
while the agent refuses to boot. The entrypoint itself makes no apiserver calls any more
(#290 removed its `kubectl` settle guard). Only the postgresql container is
involved either way; the `repmgr-init` init container makes no apiserver calls. See the
chart README section *Routing the agent's apiserver traffic* for the kubeconfig to mount.

### control API only (`ha.agent.control.enabled=true`)

Emitted only when the control REST API (#276) is on, and validated at boot: enabling it
without all three TLS files, or restore without an allowlist, is a single fail-fast error
(the chart also render-guards both, so the failure normally arrives at `helm upgrade`).

| Variable | Type | Required | Default / source | Consumer |
|----------|------|----------|------------------|----------|
| `CONTROL_ENABLED` | boolean | no | `"true"` when `ha.agent.control.enabled` | agent (control listener) |
| `CONTROL_ADDR` | host:port | no | `:<ha.agent.control.port>` (`:9201`) | agent (never the 9200 metrics port) |
| `CONTROL_TLS_CERT` | path | yes¹ | `/etc/agent-control-tls/tls.crt` | agent (server identity) |
| `CONTROL_TLS_KEY` | path | yes¹ | `/etc/agent-control-tls/tls.key` | agent |
| `CONTROL_TLS_CA` | path | yes¹ | `/etc/agent-control-tls/ca.crt` | agent (verifies CLIENT certificates) |
| `CONTROL_ALLOWED_CNS` | csv | no | `ha.agent.control.allowedClientCNs` | agent (empty = any cert the CA signed) |
| `CONTROL_RESTORE_ENABLED` | boolean | no | `ha.agent.control.restore.enabled` | agent (`POST /v1/restore`) |
| `CONTROL_RESTORE_ALLOWED_CNS` | csv | yes² | `ha.agent.control.restore.allowedClientCNs` | agent (separate authz verb; empty denies everyone) |
| `CONTROL_RESTORE_CRONJOB` | string | yes² | `<fullname>-pgbackrest-restore` | agent (the jobTemplate it clones) |
| `CONTROL_RESTORE_JOB_NAME` | string | yes² | `<fullname>-pgbackrest-restore-api` | agent (deterministic, so RBAC get/delete can be resourceName-scoped) |
| `CONTROL_RESTORE_POD_ORDINAL` | integer | yes² | `pgbackrest.restore.podOrdinal` | agent (confirm-only: the request may echo it, never change it) |
| `CONTROL_RESTORE_READ_POD_LOGS` | boolean | no | `ha.agent.control.restore.readPodLogs` (`false`) | agent (live copy progress; adds namespace-wide `get pods/log`) |

¹ Required when `CONTROL_ENABLED` — mTLS is the only authentication mode, so the agent
refuses to boot rather than open an unauthenticated mutating port.
² Required when `CONTROL_RESTORE_ENABLED`.

The restore outcome record the API reads back as `lastRestore` is not an env var: it is
`<dirname of PGDATA>/pgbackrest-restore.status`, written by the chart's `restore.sh` onto
the data volume so it outlives the Job. The agent **removes** it when the data directory
stops being what it describes — a `POST /v1/reinitialize` wipe, or a clone by the reconcile
loop — so it never reports a backup set as the provenance of data cloned from a peer.

Two runtime behaviours worth knowing before an incident:

- With `CONTROL_RESTORE_ENABLED`, **`POST /v1/resume` reads the restore Job on every call**
  and fails closed: a transient apiserver error answers `502` and the cluster stays paused
  (so no failover) until the read succeeds. That is deliberate — resuming while pgbackrest
  is rewriting the data directory is the worse outcome — but it does make resume depend on
  the apiserver, which it does not when restore is off. Note the check reads **only**
  `CONTROL_RESTORE_JOB_NAME`, the Job the API creates: a restore started by hand
  (`kubectl create job --from=cronjob/<fullname>-pgbackrest-restore`) has a different name
  and is not seen, so keep the cluster paused for the whole of a hand-started restore and
  clear the pause the same way you set it.
- A control listener that **fails at startup is fatal** (the agent will not run with a
  silently missing API), but one that dies *later* is logged and not retried: HA is left
  intact rather than taking the database down with the API. The asymmetry means a healthy
  cluster can be serving with no control surface, so alert on
  `pg_ha_agent_control_requests_total` going flat if you automate against the API.

### etcd backend only (`ha.agent.dcs.backend=etcd`)

Required only when the leadership store is etcd; `config.Load` fail-fasts on a
missing endpoint/prefix in that mode. With the bundled etcd subchart
(`etcd.enabled=true`) the chart fills `ETCD_ENDPOINTS` automatically.

| Variable | Type | Required | Default / source | Consumer |
|----------|------|----------|------------------|----------|
| `ETCD_ENDPOINTS` | csv | yes (etcd) | `ha.agent.dcs.etcd.endpoints`, or the bundled `<release>-etcd:2379` | agent (etcd client) |
| `ETCD_PREFIX` | string | yes (etcd) | `ha.agent.dcs.etcd.prefix` or `/pg-ha/<release>/` | agent (election key prefix) |
| `ETCD_TLS_CERT` | path | no | `/etc/etcd-tls/tls.crt` when `dcs.etcd.tls.secretName` set | agent (mutual TLS) |
| `ETCD_TLS_KEY` | path | no | `/etc/etcd-tls/tls.key` when `dcs.etcd.tls.secretName` set | agent (mutual TLS) |
| `ETCD_TLS_CA` | path | no | `/etc/etcd-tls/ca.crt` when `dcs.etcd.tls.secretName` set | agent (mutual TLS) |

`LEASE_DURATION` must be `>= 5s` in etcd mode (the etcd lease TTL is whole
seconds). TLS env is all-or-none; the secret must carry `tls.crt`, `tls.key`, and
`ca.crt`.

## Removed in 2.0.0 (#286)

The repmgrd failover path and its service-updater sidecar were removed, and with them
these variables. Nothing injects or reads them any more:

| Variable | Was consumed by | Replacement |
|----------|-----------------|-------------|
| `MONITORING_HISTORY_DAYS` | repmgrd sidecar (`repmgr cluster cleanup`) | none — only repmgrd wrote `repmgr.monitoring_history` |
| `PGPOOL_DEPLOYMENT` / `PGPOOL_SERVICE` / `PGPOOL_PORT` | service-updater (pgpool restart on failover) | none — PGPool-II follows the Services the agent re-points |
| `REPMGR_FAILOVER` | `init-repmgr.sh` (`automatic`/`manual`) | none — there is no repmgr and no `repmgr.conf`; the agent is the only failover path (#290) |
| `USE_REPLICATION_SLOTS` | `init-repmgr.sh` (initial `standby clone`) | none — the agent owns cloning and always streams through a slot it pre-created (#289/#290) |
| `SPLIT_BRAIN_ACTION` | service-updater (`handle_split_brain()`) | none — the agent demotes on lease loss unconditionally, so `log`/`fence` selected the same behaviour; the env, its `ha.splitBrainDetection` value, and the agent's dead validation were all removed |

`MASTER_SERVICE` survives and is consumed by the agent (see the HA table above).

## pgbackrest (when `pgbackrest.enabled=true`)

| Variable | Type | Required | Default / source | Consumer |
|----------|------|----------|------------------|----------|
| `PGBACKREST_ENABLED` | bool | yes | `true` | entrypoint (archive/restore commands) |
| `PGBACKREST_STANZA` | string | yes | `pgbackrest.stanza` | entrypoint, pgbackrest sidecar |
| `PGBACKREST_REPO1_S3_*` | string | yes | `pgbackrest.existingSecret` | pgbackrest sidecar |

## pg_dump backup Jobs (when `backup.enabled=true`)

Set on the `backup` container (CronJob) and, except `POSTGRES_*` and `RETENTION_DAYS`, on the
`backup-validation` container. `backup.extraEnv` (#398) is appended to both; names in this
table, the variables the scripts assign, other spellings of the rclone options the scripts set,
and every `PG*` name fail the render. Every entry also reaches the validation Job's throwaway restore, so
locale or timezone settings (`LC_*`, `LANG`, `TZ`) apply to its `initdb` as well.

| Variable | Type | Required | Default / source | Consumer |
|----------|------|----------|------------------|----------|
| `POSTGRES_HOST` | string | yes | `<fullname>.<namespace>.svc.cluster.local` | backup.sh (`pg_dump`) |
| `POSTGRES_USER` / `POSTGRES_PASSWORD` / `POSTGRES_DB` | string | yes | release Secret | backup.sh (`pg_dump`) |
| `S3_ENDPOINT` / `S3_BUCKET` | string | yes | `backup.s3.endpoint` / `.bucket` | backup.sh, validate.sh (rclone remote) |
| `S3_PREFIX` | string | yes | `backup.s3.prefix` (`backups`) | backup.sh, validate.sh |
| `S3_PROVIDER` / `S3_REGION` | string | no | `backup.s3.provider` (`Other`) / `.region` (`""`) | backup.sh, validate.sh (#353) |
| `S3_ACCESS_KEY` / `S3_SECRET_KEY` | string | yes | `backup.existingSecret` | backup.sh, validate.sh (rclone env, never argv) |
| `S3_SERVER_SIDE_ENCRYPTION` | string | no | `backup.s3.serverSideEncryption` (`AES256` or `aws:kms`); emitted only when set | backup.sh, validate.sh (rclone `server_side_encryption`, #398) |
| `S3_SSE_KMS_KEY_ID` | string | no | `backup.s3.sseKmsKeyId`; emitted only when set | backup.sh, validate.sh (rclone `sse_kms_key_id`, #398) |
| `RETENTION_DAYS` | number | yes | `backup.retentionDays` (`7`) | backup.sh |

## pgpool init containers (when `pgpool.enabled=true`)

| Variable | Type | Required | Default / source | Consumer |
|----------|------|----------|------------------|----------|
| `PGPOOL_CHECK_USER` | string | yes | `pgpool.checkUser.username` | init-config (`sr_check_user`/`health_check_user` and its `pool_passwd` entry), wait-check-role (login probe), the pgpool container (password-sync loop, #366) |
| `APP_USER` | string | yes | `postgresql.app.username` | init-config (its `pool_passwd` entry, so pgpool accepts the application role), the pgpool container (password-sync loop) |
| `/etc/pg-secret/{username,password,database,pgpool-check-password,app-password}` | files | yes | the release Secret, mounted as a volume the kubelet keeps current (#366) | init-config renders `pool_passwd` from them at boot; wait-check-role reads `pgpool-check-password` on every login attempt; the pgpool container's password-sync loop re-renders `pool_passwd` in place when they change. No init container and no loop takes a password from env (the metrics sidecar still does, see below) |
| `POSTGRES_DB` | string | yes | secret (`database`) | wait-check-role (database the login probe connects to) |
| `PGSSLMODE` | string | no | `pgpool.tls.backendSslmode`; emitted only when `pgpool.tls.enabled` | wait-check-role and the pgpool container (backend TLS) |
| `PGSSLROOTCERT` | string | no | `/usr/local/etc/tls/ca.crt`; emitted only when `backendSslmode` is `verify-ca`/`verify-full` | wait-check-role and the pgpool container |
| `PGSSLCERT` / `PGSSLKEY` | string | no | `/usr/local/etc/tls/backend.crt` / `backend.key`; emitted only with `pgpool.tls.backendClientCert` | wait-check-role and the pgpool container |
| `POSTGRES_USERNAME` / `POSTGRES_PASSWORD` | string | yes | `pgpool.checkUser.username` / secret (`pgpool-check-password`) | pgpool-exporter sidecar (when `pgpool.metrics.enabled`), which logs in to pgpool as the check role |

## metrics / exporters

The prometheus-exporter and pgpool containers receive credentials via their own
init-rendered config (see `prometheusExporter` / `pgpool` in `values.yaml`); no
additional process-level required variables beyond the secret-sourced credentials.
