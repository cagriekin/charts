#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# #310: the curl https-pin needle (--proto '=https' --proto-redir '=https') is built
# once here since it mixes a literal single quote with fixed-string assertions used
# across several test blocks below.
proto_pin_needle='curl -fsSL --proto '
proto_pin_needle="${proto_pin_needle}'=https' --proto-redir '=https'"
source "${SCRIPT_DIR}/helpers.sh"

begin_suite "Helm Template Rendering"

# Test: helm lint with default values
lint_output=$(helm lint "${CHART_DIR}" 2>&1) && lint_rc=0 || lint_rc=$?
assert_eq "helm lint with default values passes" "0" "${lint_rc}"

# Test: helm lint with minimal values
lint_output=$(helm lint "${CHART_DIR}" -f "${SCRIPT_DIR}/values-minimal.yaml" 2>&1) && lint_rc=0 || lint_rc=$?
assert_eq "helm lint with minimal values passes" "0" "${lint_rc}"

# Test: helm lint with repmgr values
lint_output=$(helm lint "${CHART_DIR}" -f "${SCRIPT_DIR}/values-repmgr.yaml" 2>&1) && lint_rc=0 || lint_rc=$?
assert_eq "helm lint with repmgr values passes" "0" "${lint_rc}"

# Test: helm lint with full values
lint_output=$(helm lint "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" 2>&1) && lint_rc=0 || lint_rc=$?
assert_eq "helm lint with full values passes" "0" "${lint_rc}"

# Render minimal template
minimal=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-minimal.yaml" 2>&1)

# Minimal: should have statefulset with 1 replica (replicaCount 0 + 1)
assert_contains "minimal: statefulset has replicas: 1" "${minimal}" "replicas: 1"

# Minimal: should NOT have repmgr containers
assert_not_contains "minimal: no repmgrd sidecar" "${minimal}" "name: repmgrd"
assert_not_contains "minimal: no service-updater sidecar" "${minimal}" "name: service-updater"

# Minimal: should NOT have pod annotations on statefulset
assert_not_contains "minimal: no pod annotations on statefulset" "${minimal}" "karpenter.sh/do-not-disrupt"

# Minimal: should NOT have pgpool
assert_not_contains "minimal: no pgpool deployment" "${minimal}" "app.kubernetes.io/component: pgpool"

# Minimal: should NOT have prometheus exporter
assert_not_contains "minimal: no prometheus exporter" "${minimal}" "postgres-exporter"

# Minimal: should create a secret
assert_contains "minimal: secret is created" "${minimal}" "kind: Secret"

# Minimal: should have service
assert_contains "minimal: service exists" "${minimal}" "kind: Service"

# Render repmgr template
repmgr=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-repmgr.yaml" 2>&1)

# Repmgr: should have statefulset with 2 replicas (replicaCount 1 + 1)
assert_contains "repmgr: statefulset has replicas: 2" "${repmgr}" "replicas: 2"

# #286: repmgrd and its service-updater are gone; HA runs the agent as PID 1 in the
# postgresql container, so neither sidecar may appear in any render.
assert_not_contains "#286: no repmgrd sidecar" "${repmgr}" "name: repmgrd"
assert_not_contains "#286: no service-updater sidecar" "${repmgr}" "name: service-updater"
assert_contains "#286: HA runs the agent entrypoint" "${repmgr}" '"/usr/local/bin/entrypoint.sh", "agent"'

# Repmgr: should have RBAC resources
assert_contains "repmgr: serviceaccount created" "${repmgr}" "kind: ServiceAccount"
assert_contains "repmgr: role created" "${repmgr}" "kind: Role"
assert_contains "repmgr: rolebinding created" "${repmgr}" "kind: RoleBinding"

# Repmgr: RBAC role restricts to specific resource names
repmgr_role=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-repmgr.yaml" --show-only templates/rbac.yaml 2>&1)
assert_contains "repmgr: role has resourceNames for services" "${repmgr_role}" "resourceNames:"
assert_contains "repmgr: role restricts service to release name" "${repmgr_role}" "test-pg"

# #154: the repmgr Role's pods access must be least-privilege -- list unscoped
# (cannot be name-scoped), get/patch scoped to the StatefulSet pod names, and
# delete granted only in fence mode (the sole path that deletes pods).
pods_rules_fmt='
import sys,yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind")=="Role" and d["metadata"]["name"].endswith("-repmgr"):
        for r in d["rules"]:
            if r.get("resources")==["pods"]:
                print("pods verbs=%s scoped=%s names=%s" % (",".join(sorted(r["verbs"])), "yes" if "resourceNames" in r else "no", ";".join(r.get("resourceNames") or [])))
        break
'
pods_rules_log=$(printf '%s' "${repmgr_role}" | python3 -c "${pods_rules_fmt}")
assert_contains "#154: pods list rule is unscoped" "${pods_rules_log}" "pods verbs=list scoped=no"
assert_contains "#154: pods get/patch scoped to pod names" "${pods_rules_log}" "pods verbs=get,patch scoped=yes"
assert_contains "#154: scoped rule names the StatefulSet pods" "${pods_rules_log}" "test-pg-0"
assert_not_contains "#154: no pods delete in default (log) mode" "${pods_rules_log}" "delete"
# splitBrainDetection was removed outright: its log/fence choice selected between
# identical behaviours (the agent always demotes when read-write without the lease),
# so a values file still setting it fails the render with the delete-the-key message
# rather than implying a fencing mode that never existed.
sbd_removed=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-repmgr.yaml" \
  --set repmgr.splitBrainDetection.action=fence 2>&1 || true)
assert_contains "splitBrainDetection: removed key is rejected at render" \
  "${sbd_removed}" "splitBrainDetection (ha.splitBrainDetection / repmgr.splitBrainDetection) was removed in chart 2.0.0"

# #286: the pgpool Deployment get/patch grant existed so the service-updater could
# restart pgpool after a repmgrd failover. The agent re-points the Services instead.
full_role=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" --show-only templates/rbac.yaml 2>&1)
assert_not_contains "#286: no pgpool Deployment grant in the Role" "${full_role}" "test-pg-pgpool"

# Repmgr: should have headless service
assert_contains "repmgr: headless service present" "${repmgr}" "clusterIP: None"

# #286: the service-updater ConfigMap (its rendered script) is gone with the sidecar.
assert_not_contains "#286: no service-updater ConfigMap" "${repmgr}" "service-updater"

# Render full template
full=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" 2>&1)

# Full: should have statefulset with 3 replicas (replicaCount 2 + 1)
assert_contains "full: statefulset has replicas: 3" "${full}" "replicas: 3"

# Full: should have pgpool deployment
assert_contains "full: pgpool deployment present" "${full}" "test-pg-pgpool"

# Full: pgpool should have rolling update strategy with maxUnavailable 0
assert_contains "full: pgpool has maxUnavailable: 0" "${full}" "maxUnavailable: 0"
assert_contains "full: pgpool has maxSurge: 1" "${full}" "maxSurge: 1"

# Full: pgpool should have pod anti-affinity by default
assert_contains "full: pgpool has podAntiAffinity" "${full}" "podAntiAffinity"
assert_contains "full: pgpool anti-affinity uses hostname topology" "${full}" "topologyKey: kubernetes.io/hostname"

# Full: should have pgpool service
pgpool_svc=$(echo "${full}" | grep -c "port: 9999" || echo "0")
assert_gt "full: pgpool service port 9999 present" "${pgpool_svc}" "0"

# #118: the PCP admin port (9898) must not be exposed on the Service by default; it is
# opt-in via pgpool.service.exposePcp.
pgpool_svc_default=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --show-only templates/pgpool-service.yaml 2>&1)
assert_not_contains "#118: pgpool Service does not expose PCP 9898 by default" "${pgpool_svc_default}" "9898"
pgpool_svc_pcp=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set pgpool.service.exposePcp=true --show-only templates/pgpool-service.yaml 2>&1)
assert_contains "#118: pgpool Service exposes PCP 9898 when opted in" "${pgpool_svc_pcp}" "9898"

# Full: should have pgpool configmap
assert_contains "full: pgpool configmap present" "${full}" "pgpool.conf"

# Full: pgpool should disable clear-text frontend auth by default
assert_contains "full: pgpool disables clear-text auth" "${full}" "allow_clear_text_frontend_auth = off"

# Test: pgpool clear-text auth can be explicitly enabled
pgpool_cleartext=$(helm template test-pg "${CHART_DIR}" \
  --set pgpool.enabled=true \
  --set pgpool.allowClearTextFrontendAuth=true \
  --show-only templates/pgpool-configmap.yaml 2>&1)
assert_contains "pgpool clear-text auth: enabled when set to true" "${pgpool_cleartext}" "allow_clear_text_frontend_auth = on"

# #157: single quotes in conf values must be doubled or the postmaster/pgpool fails to
# start (PostgreSQL/pgpool conf lexer requires '' to embed a literal single quote).
pgconf_quote=$(helm template test-pg "${CHART_DIR}" --set-string "postgresql.configuration.log_line_prefix=it's" --show-only templates/postgresql-configmap.yaml 2>&1)
assert_contains "#157: postgresql.conf doubles embedded single quotes" "${pgconf_quote}" "log_line_prefix = 'it''s'"
pgpool_quote=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set-string "pgpool.resetQueryList=SET x='y'" --show-only templates/pgpool-configmap.yaml 2>&1)
assert_contains "#157: pgpool reset_query_list doubles embedded single quotes" "${pgpool_quote}" "reset_query_list = 'SET x=''y'''"
stanza_quote=$(helm template test-pg "${CHART_DIR}" --set pgbackrest.enabled=true --set pgbackrest.s3.endpoint=https://s --set pgbackrest.s3.bucket=b --set pgbackrest.existingSecret.name=sec --set-string "pgbackrest.stanza=x'y" --show-only templates/postgresql-configmap.yaml 2>&1)
assert_contains "#157: archive_command doubles single quotes in the stanza" "${stanza_quote}" "stanza=x''y archive-push"

# #207: agent-mode pgpool must only configure the RO (-readonly) backend when standbys
# exist. With replicaCount=0 the -readonly Service has zero endpoints, so a backend1
# there fails every health check and churns pgpool into "restarting myself" cycles,
# killing live connections to the healthy primary.
pgpool_agent_ro=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set repmgr.enabled=true --set postgresql.replicaCount=2 --show-only templates/pgpool-configmap.yaml 2>&1)
assert_contains "#207: agent mode with standbys configures RO backend1" "${pgpool_agent_ro}" "backend_hostname1 = 'test-pg-readonly"
assert_contains "#207: agent mode with standbys weights primary 0" "${pgpool_agent_ro}" "backend_weight0 = 0"
pgpool_agent_primary=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set repmgr.enabled=true --set postgresql.replicaCount=0 --show-only templates/pgpool-configmap.yaml 2>&1)
assert_not_contains "#207: agent mode primary-only omits RO backend1" "${pgpool_agent_primary}" "backend_hostname1"
assert_contains "#207: agent mode primary-only weights the sole primary 1" "${pgpool_agent_primary}" "backend_weight0 = 1"

# #298 review: HA pgpool has exactly TWO backends, and never the per-pod headless list.
# A dead `{{ else if .Values.ha.enabled }}` arm used to render backend_hostname{0..N} against
# <fullname>-<i>.<fullname>-headless -- the repmgrd layout, where pgpool tracked every node
# because repmgrd moved the primary role between them. It could not be reached (pg.agentMode IS
# .Values.ha.enabled, so the agent arm above consumed every ha.enabled render), which is exactly
# why it survived: it read as the HA layout to anyone editing this file. Pin the real one.
assert_not_contains "#298: HA pgpool has no third backend" "${pgpool_agent_ro}" "backend_hostname2"
assert_not_contains "#298: HA pgpool never points at the per-pod headless DNS" "${pgpool_agent_ro}" "-headless"
assert_contains "#298: HA pgpool backend0 is the RW Service" "${pgpool_agent_ro}" "backend_hostname0 = 'test-pg.default.svc"
# ...while STANDALONE is the layout that legitimately names a pod through the headless Service:
# there is no RW Service to front, so pgpool talks to pg-0 directly.
pgpool_standalone=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set ha.enabled=false --set postgresql.replicaCount=0 --show-only templates/pgpool-configmap.yaml 2>&1)
assert_contains "#298: standalone pgpool still addresses pg-0 via the headless Service" "${pgpool_standalone}" "backend_hostname0 = 'test-pg-0.test-pg-headless"

# #298 review: ha.agent.cascadingReplication is TYPED in values.schema.json. It is read as plain
# Go-template truthiness, so a quoted "false" is a non-empty string and therefore ON -- which
# both renders the cascading branch in the StatefulSet and drops the PGHAReplicasNotStreaming
# alert (omitted under cascading because replicas_expected is 0 there). Its sibling
# syncReplicationSlots was typed and this was not.
casc_str_rc=0
helm template test-pg "${CHART_DIR}" --set-string ha.agent.cascadingReplication=false >/dev/null 2>&1 || casc_str_rc=$?
assert_gt "#298: a quoted cascadingReplication is refused by the schema" "${casc_str_rc}" 0
casc_str_alias_rc=0
helm template test-pg "${CHART_DIR}" --set-string repmgr.agent.cascadingReplication=false >/dev/null 2>&1 || casc_str_alias_rc=$?
assert_gt "#298: ...under the repmgr.* alias too" "${casc_str_alias_rc}" 0
casc_bool_rc=0
helm template test-pg "${CHART_DIR}" --set ha.agent.cascadingReplication=true >/dev/null 2>&1 || casc_bool_rc=$?
assert_eq "#298: a real boolean cascadingReplication renders" "0" "${casc_bool_rc}"

# #273: the RPO gate. Off by default (no env, so the agent's environment is byte-identical);
# an integer renders quoted (k8s env values are strings); a string or a negative is refused by
# the schema -- a quoted value would read as 0 through int64 and silently disable the guard.
lag_default=$(helm template test-pg "${CHART_DIR}" --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "#273: no MAX_LAG_ON_FAILOVER_BYTES at the default (gate off)" "${lag_default}" "MAX_LAG_ON_FAILOVER_BYTES"
lag_on=$(helm template test-pg "${CHART_DIR}" --set ha.agent.maximumLagOnFailover=1048576 --show-only templates/statefulset.yaml 2>&1)
assert_contains "#273: the knob renders the agent env" "${lag_on}" "name: MAX_LAG_ON_FAILOVER_BYTES"
assert_contains "#273: ... quoted, as an integer" "${lag_on}" 'value: "1048576"'
lag_str_rc=0; helm template test-pg "${CHART_DIR}" --set-string ha.agent.maximumLagOnFailover=1MB >/dev/null 2>&1 || lag_str_rc=$?
assert_gt "#273: a string value is refused by the schema" "${lag_str_rc}" 0
lag_neg_rc=0; helm template test-pg "${CHART_DIR}" --set ha.agent.maximumLagOnFailover=-1 >/dev/null 2>&1 || lag_neg_rc=$?
assert_gt "#273: a negative value is refused by the schema" "${lag_neg_rc}" 0
# Past int64 the value wraps negative through int64, the env is omitted and the gate is silently
# off; past 2^53 it is already rounded by float64. The schema caps it at the exact-integer limit.
lag_big_rc=0; helm template test-pg "${CHART_DIR}" --set ha.agent.maximumLagOnFailover=9007199254740992 >/dev/null 2>&1 || lag_big_rc=$?
assert_gt "#273: a value above 2^53-1 is refused by the schema" "${lag_big_rc}" 0
lag_dir=$(mktemp -d)
printf 'ha:\n  agent:\n    maximumLagOnFailover: 9223372036854775808\n' > "${lag_dir}/lag-overflow.yaml"
lag_wrap_rc=0; helm template test-pg "${CHART_DIR}" -f "${lag_dir}/lag-overflow.yaml" >/dev/null 2>&1 || lag_wrap_rc=$?
assert_gt "#273: a value past int64 in a values file is refused rather than wrapping the gate off" "${lag_wrap_rc}" 0
rm -rf "${lag_dir}"
lag_rule=$(helm template test-pg "${CHART_DIR}" --set prometheusExporter.enabled=true --set ha.agent.monitoring.prometheusRule.enabled=true --show-only templates/agent-prometheusrule.yaml 2>&1)
assert_contains "#273: the refused-promotion alert is shipped" "${lag_rule}" "alert: PGHAAgentPromotionRefusedLag"
assert_contains "#273: ... on the refusal counter" "${lag_rule}" "pg_ha_agent_promotions_refused_lag_total"
# The knob is read by the agent from image 2.1.0 on; pairing it with an older chart-scheme tag
# must fail the render (the gate would be silently inactive), a custom tag is not second-guessed,
# and standalone mode runs no agent so the guard stays out of the way there (nil-safe, #298).
lag_old_img=$(helm template test-pg "${CHART_DIR}" --set ha.agent.maximumLagOnFailover=1048576 --set ha.image.tag=2.0.2-pg18 2>&1 || true)
assert_contains "#273: the knob with a pre-2.1.0 chart-scheme image tag fails the render" "${lag_old_img}" "needs the pg-ha image at 2.1.0 or later"
assert_contains "#273: ... naming the offending tag" "${lag_old_img}" "2.0.2-pg18"
lag_pin_rc=0; helm template test-pg "${CHART_DIR}" --set ha.agent.maximumLagOnFailover=1048576 >/dev/null 2>&1 || lag_pin_rc=$?
assert_eq "#273: the knob renders with the chart's pinned image" "0" "${lag_pin_rc}"
# #373: the chart no longer renders REPMGR_NODE_COUNT, and an agent before image 2.4.0 refuses to
# boot without it, so an older chart-scheme tag is a crash-loop of every pod: fail the render.
# A custom tag is the operator's business; standalone runs no agent.
floor_old=$(helm template test-pg "${CHART_DIR}" --set ha.image.tag=2.3.0-pg18 --set etcd.rbac.bootstrapImage.tag=2.3.0-pg18 2>&1 || true)
assert_contains "#373: a pre-2.4.0 chart-scheme image tag fails the render" "${floor_old}" "needs the pg-ha image at 2.4.0 or later"
assert_contains "#373: ... naming the env the old agent requires" "${floor_old}" "REPMGR_NODE_COUNT"
floor_custom=0; helm template test-pg "${CHART_DIR}" --set ha.image.tag=mirror-build-7 --set etcd.rbac.bootstrapImage.tag=mirror-build-7 >/dev/null 2>&1 || floor_custom=$?
assert_eq "#373: a custom tag is not second-guessed" "0" "${floor_custom}"
floor_sa=0; helm template test-pg "${CHART_DIR}" --set ha.enabled=false --set postgresql.replicaCount=0 --set ha.image.tag=2.3.0-pg18 >/dev/null 2>&1 || floor_sa=$?
assert_eq "#373: standalone ignores the floor (no agent runs)" "0" "${floor_sa}"
# #395: agent-mode readiness is httpGet /readyz, which an agent before image 2.6.0 answers with
# 200 whenever its process is up: every pod would report Ready unconditionally.
floor_readyz=$(helm template test-pg "${CHART_DIR}" --set ha.image.tag=2.5.1-pg18 --set etcd.rbac.bootstrapImage.tag=2.5.1-pg18 2>&1 || true)
assert_contains "#395: a pre-2.6.0 chart-scheme image tag fails the render" "${floor_readyz}" "needs the pg-ha image at 2.6.0 or later"
assert_contains "#395: ... naming /readyz" "${floor_readyz}" "/readyz"
assert_contains "#395: ... and the offending tag" "${floor_readyz}" "2.5.1-pg18"
floor_readyz_sa=0; helm template test-pg "${CHART_DIR}" --set ha.enabled=false --set postgresql.replicaCount=0 --set ha.image.tag=2.5.1-pg18 >/dev/null 2>&1 || floor_readyz_sa=$?
assert_eq "#395: standalone ignores the floor (exec readiness, no agent)" "0" "${floor_readyz_sa}"
floor_readyz_ok=0; helm template test-pg "${CHART_DIR}" --set ha.image.tag=2.6.0-pg18 --set etcd.rbac.bootstrapImage.tag=2.6.0-pg18 >/dev/null 2>&1 || floor_readyz_ok=$?
assert_eq "#395: 2.6.0 renders" "0" "${floor_readyz_ok}"
lag_custom_rc=0; helm template test-pg "${CHART_DIR}" --set ha.agent.maximumLagOnFailover=1048576 --set ha.image.tag=internal-build-42 --set etcd.rbac.bootstrapImage.tag=internal-build-42 >/dev/null 2>&1 || lag_custom_rc=$?
assert_eq "#273: a custom image tag is not checked" "0" "${lag_custom_rc}"
lag_sa_rc=0; helm template test-pg "${CHART_DIR}" --set ha.enabled=false --set postgresql.replicaCount=0 --set ha.agent.maximumLagOnFailover=1048576 --set ha.image.tag=2.0.2-pg18 >/dev/null 2>&1 || lag_sa_rc=$?
assert_eq "#273: standalone mode skips the image guard" "0" "${lag_sa_rc}"

# #271: every resources block the templates read is declared through one shared schema
# definition. Before, not one was: a scalar (easy with --set or a templated values file) rendered
# an invalid container spec that only the API server rejected, and a typo'd reqests: a silently
# resource-less container. The error must name the path; both quantity spellings and extended
# resources must keep rendering, or a working values file would break.
# Two wordings: Helm 4 (local) says "at '/a/b': got string, want object"; Helm 3.14 (CI) says
# "a.b: Invalid type. Expected: object, given: string". Each needle accepts both (BRE alternation).
res_scalar=$(helm template test-pg "${CHART_DIR}" --set-string postgresql.resources=oops 2>&1 || true)
assert_contains "#271: a scalar resources block fails the render, naming the path" "${res_scalar}" "at '/postgresql/resources': got string, want object\|postgresql.resources: Invalid type. Expected: object, given: string"
res_bool=$(helm template test-pg "${CHART_DIR}" --set postgresql.resources.requests.cpu=true 2>&1 || true)
assert_contains "#271: a boolean quantity fails, naming the leaf" "${res_bool}" "at '/postgresql/resources/requests/cpu': got boolean, want number or string\|postgresql.resources.requests.cpu: Invalid type. Expected: \[string,number\], given: boolean"
res_typo=$(helm template test-pg "${CHART_DIR}" --set postgresql.resources.reqests.cpu=1 2>&1 || true)
assert_contains "#271: a typo'd reqests: is rejected rather than silently dropped" "${res_typo}" "additional properties 'reqests' not allowed\|Additional property reqests is not allowed"
# Parents the schema had never declared (created for this) and the two blocks with non-standard names.
for res_path in pgpool.metrics.resources backup.validation.resources pgbackrest.cronjob.resources ha.initContainerResources postgresql.extensions.installResources; do
  res_out=$(helm template test-pg "${CHART_DIR}" --set-string "${res_path}=oops" 2>&1 || true)
  assert_contains "#271: ${res_path} is validated" "${res_out}" "at '/${res_path//./\/}': got string, want object\|${res_path}: Invalid type. Expected: object, given: string"
done
res_ok_rc=0; helm template test-pg "${CHART_DIR}" --set postgresql.resources.requests.cpu=1 --set-string postgresql.resources.limits.cpu=100m --set postgresql.resources.limits.memory=1Gi >/dev/null 2>&1 || res_ok_rc=$?
assert_eq "#271: numeric and string quantities both render" "0" "${res_ok_rc}"
res_dir=$(mktemp -d)
printf 'postgresql:\n  resources:\n    requests:\n      cpu: 1\n      memory: 1Gi\n    limits:\n      nvidia.com/gpu: 1\n      hugepages-2Mi: 128Mi\n' > "${res_dir}/ext.yaml"
res_ext_rc=0; helm template test-pg "${CHART_DIR}" -f "${res_dir}/ext.yaml" >/dev/null 2>&1 || res_ext_rc=$?
assert_eq "#271: extended resources (nvidia.com/gpu, hugepages-2Mi) render" "0" "${res_ext_rc}"
rm -rf "${res_dir}"

# #156: env values must be quoted (k8s EnvVar.value is a string; a numeric/bool-looking
# value renders as a YAML scalar the API server rejects with an unmarshal error).
numericenv=$(helm template test-pg "${CHART_DIR}" --set repmgr.database=12345 --show-only templates/statefulset.yaml 2>&1)
assert_contains "#156: numeric REPMGR_DB renders as a quoted string" "${numericenv}" 'value: "12345"'
assert_not_contains "#156: numeric REPMGR_DB not a bare YAML scalar" "${numericenv}" 'value: 12345'
# boolean coercion (the other half of #156): YAML types unquoted true/false as a bool,
# which the API server also rejects for the string EnvVar.value.
boolenv=$(helm template test-pg "${CHART_DIR}" --set repmgr.database=true --show-only templates/statefulset.yaml 2>&1)
assert_contains "#156: boolean REPMGR_DB renders as a quoted string" "${boolenv}" 'value: "true"'
assert_not_contains "#156: boolean REPMGR_DB not a bare YAML bool" "${boolenv}" 'value: true'
# a second quoted field (the env-var path the agent/sidecars also consume)
stanzaenv=$(helm template test-pg "${CHART_DIR}" --set pgbackrest.enabled=true --set pgbackrest.s3.endpoint=https://s --set pgbackrest.s3.bucket=b --set pgbackrest.existingSecret.name=sec --set pgbackrest.stanza=123 --show-only templates/statefulset.yaml 2>&1)
assert_contains "#156: numeric PGBACKREST_STANZA renders as a quoted string" "${stanzaenv}" 'value: "123"'

# Full: should have prometheus exporter deployment
assert_contains "full: prometheus exporter present" "${full}" "postgres-exporter"

# #146: exporter probes hit /metrics (not the always-200 landing page /) so a broken
# scrape pipeline (queries.yaml/collector regression -> 500) is detected.
exporter_deploy=$(helm template test-pg "${CHART_DIR}" --set prometheusExporter.enabled=true --show-only templates/prometheus-exporter-deployment.yaml 2>&1)
# anchor to the probe path lines ("<indent>path: /metrics$") so the prometheus.io/path
# annotation is not miscounted; || true keeps a 0-match grep from aborting under set -e.
exporter_metrics_probes=$(printf '%s\n' "${exporter_deploy}" | grep -cE '^ +path: /metrics$' || true)
assert_eq "#146: both exporter probes target /metrics" "2" "${exporter_metrics_probes}"
exporter_root_probes=$(printf '%s\n' "${exporter_deploy}" | grep -cE '^ +path: /$' || true)
assert_eq "#146: no exporter probe targets the bare landing page /" "0" "${exporter_root_probes}"

# Full: should have prometheus exporter service
exporter_svc=$(echo "${full}" | grep -c "port: 9116" || echo "0")
assert_gt "full: exporter service port 9116 present" "${exporter_svc}" "0"

# Full: should have pgpool metrics exporter
assert_contains "full: pgpool metrics sidecar present" "${full}" "pgpool2_exporter"

# Special-character credential safety (#108): no sed placeholder
# substitution, byte-safe splice in both init containers, DSN built with
# percent-encoded credentials in a file instead of a raw env URI
assert_not_contains "full: no sed placeholder substitution remains" "${full}" 'sed -i "s/__POSTGRES'
assert_contains "full: init containers use byte-safe splice" "${full}" "function splice"
assert_contains "full: exporter DSN credentials percent-encoded" "${full}" "od -An -v -tx1"
assert_contains "full: exporter reads DSN from init-built file" "${full}" 'DATA_SOURCE_NAME="$(cat /etc/postgres_exporter/dsn)"'
assert_not_contains "full: no raw unencoded DSN env" "${full}" 'postgresql://$(POSTGRES_USER)'
assert_contains "full: exporter yml placeholders single-quoted" "${full}" "username: '__POSTGRES_USER__'"

# Full: postgresql podAnnotations should be rendered
assert_contains "full: postgresql pod has karpenter do-not-disrupt annotation" "${full}" "karpenter.sh/do-not-disrupt"
assert_contains "full: postgresql pod has custom annotation" "${full}" "custom-annotation: pg-value"

# Full: pgpool podAnnotations should be rendered alongside metrics annotations
assert_contains "full: pgpool pod has prometheus scrape annotation" "${full}" "prometheus.io/scrape"
assert_contains "full: pgpool pod has prometheus port annotation" "${full}" "prometheus.io/port"

# Render template with podAnnotations but no metrics on pgpool
no_metrics=$(helm template test-pg "${CHART_DIR}" \
  --set pgpool.enabled=true \
  --set pgpool.metrics.enabled=false \
  --set pgpool.podAnnotations."karpenter\.sh/do-not-disrupt"=true \
  --show-only templates/pgpool-deployment.yaml 2>&1)

assert_contains "pgpool no-metrics: pod has karpenter annotation" "${no_metrics}" "karpenter.sh/do-not-disrupt"
assert_not_contains "pgpool no-metrics: no prometheus scrape annotation" "${no_metrics}" "prometheus.io/scrape"

# Render template with metrics but no podAnnotations on pgpool
metrics_only=$(helm template test-pg "${CHART_DIR}" \
  --set pgpool.enabled=true \
  --set pgpool.metrics.enabled=true \
  --show-only templates/pgpool-deployment.yaml 2>&1)

assert_contains "pgpool metrics-only: has prometheus scrape" "${metrics_only}" "prometheus.io/scrape"
assert_not_contains "pgpool metrics-only: no karpenter annotation" "${metrics_only}" "karpenter.sh/do-not-disrupt"

# Render template with neither metrics nor podAnnotations on pgpool
no_annotations=$(helm template test-pg "${CHART_DIR}" \
  --set pgpool.enabled=true \
  --set pgpool.metrics.enabled=false \
  --show-only templates/pgpool-deployment.yaml 2>&1)

# The config checksum annotation is unconditional: pgpool.conf and
# pool_passwd live in an emptyDir written by the init container, so
# configmap changes only reach pods through a template-hash roll
assert_contains "pgpool no-annotations: checksum annotation still present" "${no_annotations}" "checksum/pgpool-config"
assert_not_contains "pgpool no-annotations: no prometheus annotations" "${no_annotations}" "prometheus.io/scrape"

# --- SecurityContext Tests ---

# Test: statefulset pod securityContext
assert_contains "repmgr: pod has runAsNonRoot" "${repmgr}" "runAsNonRoot: true"
assert_contains "repmgr: pod has fsGroup" "${repmgr}" "fsGroup: 103"
assert_contains "repmgr: pod has seccompProfile" "${repmgr}" "type: RuntimeDefault"

# Test: postgresql container securityContext
assert_contains "repmgr: postgresql has allowPrivilegeEscalation false" "${repmgr}" "allowPrivilegeEscalation: false"
assert_contains "repmgr: postgresql drops ALL capabilities" "${repmgr}" "drop:"

# Test: fix-permissions init container keeps runAsUser 0 but has allowPrivilegeEscalation false (requires persistence)
default_sts=$(helm template test-pg "${CHART_DIR}" --show-only templates/statefulset.yaml 2>&1)
fix_perms=$(echo "${default_sts}" | sed -n '/name: fix-permissions/,/name: repmgr-init\|name: copy-base-ext\|name: copy-ext\|name: setup-config\|containers:/p')
assert_contains "fix-permissions: runs as root" "${fix_perms}" "runAsUser: 0"
assert_contains "fix-permissions: has allowPrivilegeEscalation false" "${fix_perms}" "allowPrivilegeEscalation: false"
# #162: drop the default capability set, keeping only what chown/chmod need.
assert_contains "#162: fix-permissions drops capabilities" "${fix_perms}" "capabilities:"
assert_contains "#162: fix-permissions keeps CHOWN" "${fix_perms}" "CHOWN"
assert_contains "#162: fix-permissions keeps DAC_OVERRIDE" "${fix_perms}" "DAC_OVERRIDE"
assert_not_contains "#162: fix-permissions does not keep SETUID" "${fix_perms}" "SETUID"

# #165: emptyDir volumes are size-capped so a runaway volume evicts its own pod
# instead of filling the node. A full render (persistence on -> PVC, no data emptyDir)
# must have no uncapped emptyDir.
sized_full=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" 2>&1)
assert_not_contains "#165: no uncapped emptyDir in a full render" "${sized_full}" "emptyDir: {}"
data_capped=$(helm template test-pg "${CHART_DIR}" --set postgresql.persistence.enabled=false --set postgresql.persistence.emptyDir.sizeLimit=8Gi --show-only templates/statefulset.yaml 2>&1)
assert_contains "#165: non-persistent data emptyDir honors the sizeLimit" "${data_capped}" "sizeLimit: 8Gi"
# #214: sizeLimit unset -> fall back to persistence.size (never the old unbounded
# emptyDir: {}), so the ephemeral PGDATA volume can never fill the node.
data_default=$(helm template test-pg "${CHART_DIR}" --set postgresql.persistence.enabled=false --set postgresql.persistence.size=10Gi --show-only templates/statefulset.yaml 2>&1)
assert_contains "#214: non-persistent data emptyDir falls back to persistence.size" "${data_default}" "sizeLimit: 10Gi"
assert_not_contains "#214: non-persistent data emptyDir is never unbounded" "${data_default}" "emptyDir: {}"
# cover the feature-gated caps the full render omits (ext trees 1Gi; pgbackrest pg-run 16Mi)
sized_feature=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --set postgresql.extensions.enabled=true --set postgresql.majorVersion=18 2>&1)
assert_contains "#165: extension-tree emptyDir capped at 1Gi" "${sized_feature}" "sizeLimit: 1Gi"

# #153: init containers must declare resources (else pods are Forbidden under a
# ResourceQuota). Lightweight inits use the small shared block (cpu: 10m); repmgr-init
# (the clone) uses its own heavier, overridable resources.
init_res=$(helm template test-pg "${CHART_DIR}" --set postgresql.extensions.enabled=true --set postgresql.majorVersion=18 --show-only templates/statefulset.yaml 2>&1)
assert_contains "#153: lightweight init containers declare resources" "${init_res}" "cpu: 10m"
# scope to the repmgr-init block and assert its distinctive clone CPU limit (cpu: "1"),
# which no other container uses -- a plain "memory: 1Gi" needle would also match the
# main postgresql container and so would not prove repmgr-init has resources.
repmgr_init_res=$(printf '%s\n' "${init_res}" | sed -n '/name: repmgr-init/,/name: setup-config/p')
assert_contains "#153: repmgr-init declares its (heavier) clone resources" "${repmgr_init_res}" 'cpu: "1"'

# #302: copy-ext must never clobber copy-base-ext's libs. copy-base-ext (repmgr
# image, runs first) populates ext-lib/ext-share; copy-ext (postgresql.image) only
# adds what copy-base-ext didn't provide, so its cp must stay no-clobber -- a plain
# cp would silently overwrite the HA image's core libs (e.g. libpqwalreceiver.so)
# if postgresql.image and repmgr.image drift to different postgres point releases.
copy_base_ext=$(printf '%s\n' "${init_res}" | sed -n '/name: copy-base-ext/,/name: copy-ext/p')
assert_contains "#302: copy-base-ext copies plainly (it runs first, nothing to preserve yet)" "${copy_base_ext}" "cp /usr/lib/postgresql/18/lib/\*.so\* /ext-lib/"
copy_ext=$(printf '%s\n' "${init_res}" | sed -n '/name: copy-ext/,/securityContext/p')
assert_contains "#302: copy-ext uses cp -n for the lib copy" "${copy_ext}" "cp -n /usr/lib/postgresql/18/lib/\*.so\* /ext-lib/"
assert_contains "#302: copy-ext uses cp -n for the extension-share copy" "${copy_ext}" "cp -n /usr/share/postgresql/18/extension/\* /ext-share/"

# #309: the copy glob is *.so*, not just *.so -- a strict superset that also matches
# a versioned SONAME (e.g. libsodium.so.23) a package pulls in as a transitive
# runtime dependency, which is not itself named like a Postgres extension module.
assert_contains "#309: copy-base-ext glob also matches versioned SONAMEs" "${copy_base_ext}" "lib/\*.so\* /ext-lib/"
assert_contains "#309: copy-ext glob also matches versioned SONAMEs" "${copy_ext}" "lib/\*.so\* /ext-lib/"

# #303: with no packages declared, neither init container should carry an apt-get
# step or the root-transient securityContext it needs -- the default/existing-user
# path (containerSecurityContext, uid 101) must be completely unaffected.
assert_not_contains "#303: no apt-get in copy-base-ext when packages unset" "${copy_base_ext}" "apt-get"
assert_not_contains "#303: no apt-get in copy-ext when packages unset" "${copy_ext}" "apt-get"
assert_not_contains "#303: copy-ext keeps the unprivileged user when packages unset" "${copy_ext}" "runAsUser: 0"

# #303: postgresql.extensions.packages installs a PGDG/Debian package into BOTH
# copy-base-ext and copy-ext before their existing copy step, so an extension the
# donor image never shipped (e.g. pg_cron) reaches the server without a custom
# image. {major} is substituted with postgresql.majorVersion at render time.
pkg_res=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-cron' \
  --show-only templates/statefulset.yaml 2>&1)
pkg_base_ext=$(printf '%s\n' "${pkg_res}" | sed -n '/name: copy-base-ext/,/name: copy-ext/p')
pkg_ext=$(printf '%s\n' "${pkg_res}" | sed -n '/name: copy-ext/,/name: repmgr-init/p')
assert_contains "#303: copy-base-ext installs the {major}-substituted package" "${pkg_base_ext}" "postgresql-18-cron"
assert_contains "#303: copy-ext installs the {major}-substituted package too" "${pkg_ext}" "postgresql-18-cron"
# the copy step must still follow the apt-get in the same command, and copy-ext
# must still be -n (#302) even with packages set -- installing a package is not a
# license to start clobbering the HA image's core libs.
assert_contains "#303: copy-base-ext still copies plainly after apt-get" "${pkg_base_ext}" 'apt-get install -y --no-install-recommends ${PGVER:+\\"postgresql-18=$PGVER\\"} postgresql-18-cron && cp /usr/lib/postgresql/18/lib/\*.so\* /ext-lib/'
assert_contains "#303: copy-ext still uses cp -n after apt-get" "${pkg_ext}" 'apt-get install -y --no-install-recommends ${PGVER:+\\"postgresql-18=$PGVER\\"} postgresql-18-cron && cp -n /usr/lib/postgresql/18/lib/\*.so\* /ext-lib/'

# review (#303): apt-get install could otherwise upgrade the already-installed
# postgresql-{major} as a side effect of satisfying some extension package's
# dependency, silently swapping the libs this cp is about to copy for a build from
# a different point release than the postmaster this chart starts -- the #302
# failure mode one layer up. Detect the installed version with dpkg-query (no `-f`
# format string, so no shell-quoting-inside-quoting) and pin it on the same
# apt-get install line, so apt either leaves it alone (confirmed live: "postgresql-18
# is already the newest version") or fails the install outright, never a silent
# swap.
assert_contains "#303: copy-base-ext detects the installed postgresql-18 version via dpkg-query" "${pkg_base_ext}" 'PGVER=$(dpkg-query -W postgresql-18 2>/dev/null | cut -f2)'
assert_contains "#303: copy-base-ext pins postgresql-18 on the same apt-get install line" "${pkg_base_ext}" 'apt-get install -y --no-install-recommends ${PGVER:+\\"postgresql-18=$PGVER\\"}'
assert_contains "#303: copy-ext also detects and pins postgresql-18 (best-effort for a custom image)" "${pkg_ext}" 'PGVER=$(dpkg-query -W postgresql-18 2>/dev/null | cut -f2)'

# #303: a version pin (apt's `=` syntax) passes through verbatim -- no chart-side
# parsing or reformatting of the pin.
pkg_pin=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set 'postgresql.extensions.packages[0]=postgresql-18-cron=1.6.4-1' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#303: a pinned version renders verbatim" "${pkg_pin}" "postgresql-18-cron=1.6.4-1"

# #303: {major} tracks an overridden majorVersion -- no stale "18" string anywhere
# once a different major is selected (agent mode's repmgr-image major pin, #133,
# requires repmgr.image.majorVersion to match).
pkg_major19=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=19 \
  --set repmgr.image.majorVersion=19 \
  --set repmgr.image.tag=2.6.0-pg19 \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-cron' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#303: {major}=19 substitutes into the package name" "${pkg_major19}" "postgresql-19-cron"
assert_not_contains "#303: no stale postgresql-18-cron once majorVersion=19" "${pkg_major19}" "postgresql-18-cron"

# #303: the apt-get step runs root-transiently (dpkg needs it), but ONLY while
# packages is set -- narrowed capabilities, not unrestricted root, and confined to
# this throwaway init container (its only output is two file trees copied into
# emptyDirs; nothing here is ever mounted onto the main postgresql container).
assert_contains "#303: copy-base-ext runs the apt-get step as root" "${pkg_base_ext}" "runAsUser: 0"
assert_contains "#303: copy-base-ext narrows capabilities rather than running unrestricted" "${pkg_base_ext}" "SETFCAP"
assert_contains "#303: copy-ext also runs the apt-get step as root" "${pkg_ext}" "runAsUser: 0"

# #303: the apt-get step gets its own, heavier, values-overridable resources
# (installResources) instead of the shared lightweight pg.initResources (cpu: 10m)
# -- apt-get update + install is a real package-manager run, not a bare cp.
assert_contains "#303: copy-base-ext uses installResources when packages is set" "${pkg_base_ext}" 'cpu: "1"'
assert_not_contains "#303: copy-base-ext does NOT use the shared lightweight init resources" "${pkg_base_ext}" "cpu: 10m"

# #303: no new uncapped volume was introduced -- ext-lib/ext-share stay capped at
# 1Gi (#165) even with the apt-get step enabled.
pkg_sized=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-cron' 2>&1)
assert_contains "#303: extension-tree emptyDir still capped at 1Gi with packages set" "${pkg_sized}" "sizeLimit: 1Gi"

# #303: standalone mode (no repmgr) has only copy-ext, so it alone must be able to
# carry the apt-get step for the mechanism to help there at all.
pkg_standalone=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false \
  --set postgresql.replicaCount=0 \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-cron' \
  --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "#303: standalone has no copy-base-ext" "${pkg_standalone}" "name: copy-base-ext"
assert_contains "#303: standalone copy-ext installs the package" "${pkg_standalone}" "postgresql-18-cron"

# #310: standalone mode has only copy-ext, so aptSources must work there too -- it's
# the only extension source in that mode, same reasoning as #303 above.
apt_src_standalone=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false \
  --set postgresql.replicaCount=0 \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-pgsodium' \
  --set 'postgresql.extensions.aptSources[0].name=pigsty' \
  --set 'postgresql.extensions.aptSources[0].keyUrl=https://repo.pigsty.io/key' \
  --set 'postgresql.extensions.aptSources[0].aptLine=deb [signed-by=/usr/share/keyrings/pgchart-pigsty-keyring.gpg] https://repo.pigsty.io/apt/pgsql/trixie trixie main' \
  --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "#310: standalone has no copy-base-ext" "${apt_src_standalone}" "name: copy-base-ext"
assert_contains "#310: standalone copy-ext pins curl to https" "${apt_src_standalone}" "${proto_pin_needle}"
assert_contains "#310: standalone copy-ext adds the apt source" "${apt_src_standalone}" 'gpg --dearmor -o /usr/share/keyrings/pgchart-pigsty-keyring.gpg'
assert_contains "#310: standalone copy-ext installs the pigsty-sourced package" "${apt_src_standalone}" "postgresql-18-pgsodium"

# #303: postgresql.extensions.packages without extensions.enabled fails the render --
# a stale/typo'd `enabled: false` must not silently install nothing.
helm template test-pg "${CHART_DIR}" \
  --set 'postgresql.extensions.packages[0]=postgresql-18-cron' \
  >/dev/null 2>&1 && pkg_noenable_rc=0 || pkg_noenable_rc=$?
assert_eq "#303: packages without extensions.enabled fails the render" "1" "${pkg_noenable_rc}"
pkg_noenable_err=$(helm template test-pg "${CHART_DIR}" \
  --set 'postgresql.extensions.packages[0]=postgresql-18-cron' 2>&1) || true
assert_contains "#303: error explains extensions.enabled must be true" "${pkg_noenable_err}" "postgresql.extensions.enabled"

# #303: a package entry with a shell metacharacter fails the render -- the list is
# interpolated into an apt-get install shell command, so this is a command-injection
# guard. Caught by values.schema.json's pattern (same regex as
# pg.validateExtensionPackages, matching this chart's existing double-validation
# convention for postgresql.databases[].extensions).
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set 'postgresql.extensions.packages[0]=postgresql-18-cron; rm -rf /' \
  >/dev/null 2>&1 && pkg_inject_semi_rc=0 || pkg_inject_semi_rc=$?
assert_eq "#303: a semicolon-injected package entry fails the render" "1" "${pkg_inject_semi_rc}"

# #303: at least one other metacharacter class beyond the semicolon case above.
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set 'postgresql.extensions.packages[0]=`id`' \
  >/dev/null 2>&1 && pkg_inject_backtick_rc=0 || pkg_inject_backtick_rc=$?
assert_eq "#303: a backtick-injected package entry fails the render" "1" "${pkg_inject_backtick_rc}"

# #310: postgresql.extensions.aptSources adds a non-PGDG apt source (e.g. Pigsty)
# inside copy-ext/copy-base-ext before the apt-get install, for extensions PGDG
# doesn't package. Rendered as curl | gpg --dearmor + a sources.list.d write, then a
# second apt-get update, ahead of the existing PGVER-pinned install.
apt_src_res=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-pgsodium' \
  --set 'postgresql.extensions.aptSources[0].name=pigsty' \
  --set 'postgresql.extensions.aptSources[0].keyUrl=https://repo.pigsty.io/key' \
  --set 'postgresql.extensions.aptSources[0].aptLine=deb [signed-by=/usr/share/keyrings/pgchart-pigsty-keyring.gpg] https://repo.pigsty.io/apt/pgsql/{major}/trixie trixie main' \
  --show-only templates/statefulset.yaml 2>&1)
apt_src_base_ext=$(printf '%s\n' "${apt_src_res}" | sed -n '/name: copy-base-ext/,/name: copy-ext/p')
apt_src_ext=$(printf '%s\n' "${apt_src_res}" | sed -n '/name: copy-ext/,/name: repmgr-init/p')
assert_contains "#310: copy-base-ext installs curl/gnupg before adding the source" "${apt_src_base_ext}" "apt-get install -y --no-install-recommends curl ca-certificates gnupg"
# the proto pin (review) and the dearmor step are checked as separate substrings to
# avoid a needle with both a literal single quote (--proto '=https') and the \" YAML
# double-quote escaping in the same fixed string.
assert_contains "#310: copy-base-ext pins curl to https (no cross-protocol redirect)" "${apt_src_base_ext}" "${proto_pin_needle}"
assert_contains "#310: copy-base-ext dearmors the key to a per-source keyring" "${apt_src_base_ext}" 'gpg --dearmor -o /usr/share/keyrings/pgchart-pigsty-keyring.gpg'
assert_contains "#310: copy-base-ext writes the sources.list.d entry" "${apt_src_base_ext}" 'echo \\"deb \[signed-by=/usr/share/keyrings/pgchart-pigsty-keyring.gpg\] https://repo.pigsty.io/apt/pgsql/18/trixie trixie main\\" > /etc/apt/sources.list.d/pgchart-pigsty.list'
assert_contains "#310: copy-ext pins curl to https too (custom postgresql.image case)" "${apt_src_ext}" "${proto_pin_needle}"
assert_contains "#310: copy-ext also gets the apt source (custom postgresql.image case)" "${apt_src_ext}" 'gpg --dearmor -o /usr/share/keyrings/pgchart-pigsty-keyring.gpg'
# the source must be added and a second apt-get update run BEFORE the pinned package
# install -- otherwise the just-added source's packages aren't visible to apt yet.
assert_contains "#310: source is added, then apt-get updated again, before the pinned install" "${apt_src_base_ext}" 'sources.list.d/pgchart-pigsty.list && apt-get update && apt-get install -y --no-install-recommends ${PGVER:+\\"postgresql-18=$PGVER\\"} postgresql-18-pgsodium'

# #310: {major} substitutes into aptLine exactly like it does into packages.
assert_contains "#310: {major} substitutes into aptLine" "${apt_src_base_ext}" "pgsql/18/trixie"
assert_not_contains "#310: no stale {major} placeholder left in aptLine" "${apt_src_base_ext}" "pgsql/{major}/trixie"

# #310: with no aptSources set, neither container pays for the curl/gnupg install --
# the default packages-only path must be byte-identical to before this feature existed.
assert_not_contains "#310: no curl/gnupg install in copy-base-ext without aptSources" "${pkg_base_ext}" "curl ca-certificates gnupg"
assert_not_contains "#310: no curl/gnupg install in copy-ext without aptSources" "${pkg_ext}" "curl ca-certificates gnupg"

# #310: aptSources without packages fails the render -- it would have nothing to do.
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set 'postgresql.extensions.aptSources[0].name=pigsty' \
  --set 'postgresql.extensions.aptSources[0].keyUrl=https://repo.pigsty.io/key' \
  --set 'postgresql.extensions.aptSources[0].aptLine=deb https://repo.pigsty.io/apt/pgsql/trixie trixie main' \
  >/dev/null 2>&1 && apt_src_nopkg_rc=0 || apt_src_nopkg_rc=$?
assert_eq "#310: aptSources without packages fails the render" "1" "${apt_src_nopkg_rc}"

# #310: aptSources without extensions.enabled fails the render -- packages is left
# empty here so this actually exercises pg.validateExtensionAptSources's own enabled
# check, not the pre-existing pg.validateExtensionPackages guard (which would fire
# first, with its own message, if packages were also set).
helm template test-pg "${CHART_DIR}" \
  --set 'postgresql.extensions.aptSources[0].name=pigsty' \
  --set 'postgresql.extensions.aptSources[0].keyUrl=https://repo.pigsty.io/key' \
  --set 'postgresql.extensions.aptSources[0].aptLine=deb https://repo.pigsty.io/apt/pgsql/trixie trixie main' \
  >/dev/null 2>&1 && apt_src_noenable_rc=0 || apt_src_noenable_rc=$?
assert_eq "#310: aptSources without extensions.enabled fails the render" "1" "${apt_src_noenable_rc}"
apt_src_noenable_err=$(helm template test-pg "${CHART_DIR}" \
  --set 'postgresql.extensions.aptSources[0].name=pigsty' \
  --set 'postgresql.extensions.aptSources[0].keyUrl=https://repo.pigsty.io/key' \
  --set 'postgresql.extensions.aptSources[0].aptLine=deb https://repo.pigsty.io/apt/pgsql/trixie trixie main' \
  2>&1) || true
assert_contains "#310: error is aptSources' own enabled guard, not the packages guard" "${apt_src_noenable_err}" "postgresql.extensions.aptSources is set but postgresql.extensions.enabled is false"

# #310: an invalid name (not a safe filename component) fails the render.
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-pgsodium' \
  --set 'postgresql.extensions.aptSources[0].name=pig/sty' \
  --set 'postgresql.extensions.aptSources[0].keyUrl=https://repo.pigsty.io/key' \
  --set 'postgresql.extensions.aptSources[0].aptLine=deb https://repo.pigsty.io/apt/pgsql/trixie trixie main' \
  >/dev/null 2>&1 && apt_src_badname_rc=0 || apt_src_badname_rc=$?
assert_eq "#310: an invalid aptSources name fails the render" "1" "${apt_src_badname_rc}"

# #310: duplicate names fail the render -- a second entry would silently overwrite
# the first's /etc/apt/sources.list.d/<name>.list.
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-pgsodium' \
  --set 'postgresql.extensions.aptSources[0].name=pigsty' \
  --set 'postgresql.extensions.aptSources[0].keyUrl=https://repo.pigsty.io/key' \
  --set 'postgresql.extensions.aptSources[0].aptLine=deb [signed-by=/usr/share/keyrings/pgchart-pigsty-keyring.gpg] https://a.example/x trixie main' \
  --set 'postgresql.extensions.aptSources[1].name=pigsty' \
  --set 'postgresql.extensions.aptSources[1].keyUrl=https://repo.pigsty.io/key2' \
  --set 'postgresql.extensions.aptSources[1].aptLine=deb https://b.example/y trixie main' \
  >/dev/null 2>&1 && apt_src_dupname_rc=0 || apt_src_dupname_rc=$?
assert_eq "#310: a duplicate aptSources name fails the render" "1" "${apt_src_dupname_rc}"

# #310: a shell-metacharacter injection via keyUrl fails the render -- keyUrl is
# interpolated into a `curl ... | gpg ...` shell command.
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-pgsodium' \
  --set 'postgresql.extensions.aptSources[0].name=pigsty' \
  --set 'postgresql.extensions.aptSources[0].keyUrl=https://repo.pigsty.io/key;rm -rf /' \
  --set 'postgresql.extensions.aptSources[0].aptLine=deb https://repo.pigsty.io/apt/pgsql/trixie trixie main' \
  >/dev/null 2>&1 && apt_src_inject_keyurl_rc=0 || apt_src_inject_keyurl_rc=$?
assert_eq "#310: a semicolon-injected keyUrl fails the render" "1" "${apt_src_inject_keyurl_rc}"

# #310: a shell-metacharacter injection via aptLine fails the render -- aptLine is
# interpolated into an `echo "..." > ...` shell command.
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-pgsodium' \
  --set 'postgresql.extensions.aptSources[0].name=pigsty' \
  --set 'postgresql.extensions.aptSources[0].keyUrl=https://repo.pigsty.io/key' \
  --set 'postgresql.extensions.aptSources[0].aptLine=deb `id` main' \
  >/dev/null 2>&1 && apt_src_inject_aptline_rc=0 || apt_src_inject_aptline_rc=$?
assert_eq "#310: a backtick-injected aptLine fails the render" "1" "${apt_src_inject_aptline_rc}"

# #310: aptLine allows a comma -- needed for the standard multi-arch option syntax
# (e.g. `[arch=amd64,arm64]`), and shell-inert inside the double-quoted echo. A
# values file is used (not --set) since --set itself treats a bare comma as a
# key=value separator, unrelated to the render-time allowlist under test here.
apt_line_comma_res=$(helm template test-pg "${CHART_DIR}" --set postgresql.majorVersion=18 \
  -f "${SCRIPT_DIR}/values-aptline-comma.yaml" \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#310: aptLine with a comma (multi-arch syntax) renders" "${apt_line_comma_res}" 'arch=amd64,arm64'

# #320: extensions.env/envFrom/extraVolumes/extraVolumeMounts point the apt steps at an
# in-cell mirror or proxy, so an install under a default-deny egress policy needs no
# external host opened at all. Rendered on BOTH init containers -- occurrence counts, not
# just presence: getting it onto only one leaves half the install still going direct.
ext_proxy_res=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-ext-proxy.yaml" \
  --show-only templates/statefulset.yaml 2>&1)
assert_eq "#320: http_proxy env on both extension init containers" "2" \
  "$(printf '%s\n' "${ext_proxy_res}" | grep -c 'value: http://apt-proxy.infra.svc:3142')"
assert_eq "#320: envFrom on both extension init containers" "2" \
  "$(printf '%s\n' "${ext_proxy_res}" | grep -c 'name: apt-proxy-env')"
assert_eq "#320: extraVolumeMounts on both extension init containers" "2" \
  "$(printf '%s\n' "${ext_proxy_res}" | grep -c 'mountPath: /etc/apt/apt.conf.d/01proxy')"
# The volume itself must reach the POD, exactly once -- a mount naming a volume the pod
# does not declare is rejected by the kubelet at apply time, not by helm.
assert_eq "#320: extraVolumes reaches the pod exactly once" "1" \
  "$(printf '%s\n' "${ext_proxy_res}" | grep -c '^        - configMap:')"
# The postgresql container must NOT inherit any of it: an http_proxy in the postmaster's
# own environment silently redirects anything else that reads it, and an apt.conf mount
# there is meaningless. Asserted by counting the whole render -- 2 is both init
# containers and nothing else.
assert_not_contains "#320: no apt proxy volume on the postgresql container" \
  "$(printf '%s\n' "${ext_proxy_res}" | sed -n '/name: postgresql$/,/^        - name: /p')" \
  "01proxy"

# #320: the prebuilt-image path -- the one that takes the install off the pod-start path
# entirely rather than just redirecting where it fetches from.
ext_prebuilt_res=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-ext-prebuilt.yaml" \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#320: prebuilt path renders the copy-prebuilt-ext init container" "${ext_prebuilt_res}" "name: copy-prebuilt-ext"
# {major} in the tag substitutes postgresql.majorVersion, same as in packages/aptLine -- an
# extension .so built for the wrong major does not load at all, so the major must not have
# to be repeated by hand in two places.
assert_contains "#320: {major} substitutes in the prebuilt image tag" "${ext_prebuilt_res}" "registry.internal/pg-extensions:18-supabase"
# The whole point: NO apt-get anywhere in the render. If this ever regresses, the feature
# has silently stopped delivering the thing it exists for.
assert_not_contains "#320: the prebuilt path runs no apt-get at all" "${ext_prebuilt_res}" "apt-get"
# And no root: the apt path must REPLACE containerSecurityContext with runAsUser: 0 (dpkg
# needs it), which a PSA-restricted namespace rejects outright. A plain cp does not, so this
# path works where the apt path cannot run -- asserted by confining runAsUser: 0 to
# fix-permissions (#162), which is present on the default render too.
ext_prebuilt_root_containers=$(printf '%s\n' "${ext_prebuilt_res}" \
  | awk '/^        - name: /{c=$NF} /runAsUser: 0/{print c}' | sort -u | tr '\n' ' ')
assert_eq "#320: the prebuilt path adds no root container" "fix-permissions " "${ext_prebuilt_root_containers}"
# -n (no-clobber) and LAST of the three: copy-base-ext populated ext-lib from the image that
# actually RUNS the server, and this is an independent build that can sit on a different
# point release -- an unconditional copy would overwrite a core lib (libpqwalreceiver.so)
# with one the running postmaster never linked against (#302).
# Substring chosen to avoid the glob: assert_contains uses shell pattern matching, so a
# literal *.so* in the needle would match anything.
assert_contains "#320: the prebuilt copy is no-clobber" "${ext_prebuilt_res}" "cp -n /usr/lib/postgresql/18/lib/"
assert_contains "#320: the prebuilt copy also no-clobbers the extension control files" "${ext_prebuilt_res}" "cp -n /usr/share/postgresql/18/extension/"
ext_prebuilt_order=$(printf '%s\n' "${ext_prebuilt_res}" | grep -n 'name: copy-' | tr '\n' ' ')
assert_contains "#320: copy-prebuilt-ext runs after copy-base-ext" "${ext_prebuilt_order}" "copy-base-ext"
ext_prebuilt_last=$(printf '%s\n' "${ext_prebuilt_res}" | grep 'name: copy-' | tail -1)
assert_contains "#320: copy-prebuilt-ext is the last extension init container" "${ext_prebuilt_last}" "copy-prebuilt-ext"
# extraLibs must work on this path too -- it names paths inside whichever container copies,
# and that equivalence is what lets a values file move from packages to image unchanged.
assert_contains "#320: extraLibs is copied from the prebuilt image" "${ext_prebuilt_res}" "cp -n /usr/lib/x86_64-linux-gnu/libsodium.so.23 /ext-extra-lib/"

# #320: image and packages both populate the same volumes with a no-clobber copy, so which
# build wins would be decided by init-container ORDER rather than by the values file -- a
# version-pinned package could silently lose to whatever the image contains.
ext_img_pkgs_rc=0
helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-ext-prebuilt.yaml" \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-cron' \
  --show-only templates/statefulset.yaml >/dev/null 2>&1 || ext_img_pkgs_rc=$?
assert_eq "#320: image plus packages fails the render" "1" "${ext_img_pkgs_rc}"

# #320: an untagged reference resolves to :latest, which for an extension image means the
# .so files can change under a pod restart with nothing in the release changing.
ext_img_untagged_rc=0
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set postgresql.extensions.image.repository=registry.internal/pg-extensions \
  --show-only templates/statefulset.yaml >/dev/null 2>&1 || ext_img_untagged_rc=$?
assert_eq "#320: a prebuilt image with neither tag nor digest fails the render" "1" "${ext_img_untagged_rc}"

# #320: a digest alone is a complete pin, so it must satisfy the same guard -- AND render a
# valid reference. The whole rendered line is asserted, not just the @sha256 substring: the
# original bug was `repo:@sha256:...` (an empty tag still emitting the colon), which containerd
# rejects as unparseable -- InvalidImageName, the init container never starts, the pod never
# comes up. A substring assertion passed on that broken output, which is exactly why this one
# pins the full string.
ext_img_digest_res=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set postgresql.extensions.image.repository=registry.internal/pg-extensions \
  --set postgresql.extensions.image.digest=sha256:0000000000000000000000000000000000000000000000000000000000000000 \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#320: a digest alone renders a valid reference (no empty-tag colon)" "${ext_img_digest_res}" \
  'image: "registry.internal/pg-extensions@sha256:0000000000000000000000000000000000000000000000000000000000000000"'
assert_not_contains "#320: no empty-tag colon before the digest" "${ext_img_digest_res}" "pg-extensions:@sha256:"
# Tag and digest together is legal and means "resolve this digest"; both must appear.
ext_img_both_res=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set postgresql.extensions.image.repository=registry.internal/pg-extensions \
  --set postgresql.extensions.image.tag=18-v1 \
  --set postgresql.extensions.image.digest=sha256:0000000000000000000000000000000000000000000000000000000000000000 \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#320: tag and digest together render tag@digest" "${ext_img_both_res}" \
  'image: "registry.internal/pg-extensions:18-v1@sha256:0000000000000000000000000000000000000000000000000000000000000000"'

# #320 review: a tag or digest with no repository renders NOTHING -- no prebuilt container and
# no error -- so an operator who typoed the repository key believes the prebuilt path is live
# while the pods still take the plain-copy one.
ext_img_no_repo_rc=0
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set postgresql.extensions.image.tag=18-v1 \
  --show-only templates/statefulset.yaml >/dev/null 2>&1 || ext_img_no_repo_rc=$?
assert_eq "#320: an image tag with no repository fails the render" "1" "${ext_img_no_repo_rc}"

# #320 review: nulling the image map (what a values-file merge does when someone clears it)
# must not produce a bare nil-pointer naming no value.
ext_img_null_res=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set postgresql.extensions.image=null \
  --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "#320: a nulled image map does not nil-pointer" "${ext_img_null_res}" "nil pointer"

# #320 review: the PGDG guard must key on the URL AUTHORITY. A mirror whose PATH merely
# contains the upstream name is the internal-mirror case this whole change exists to enable,
# and rejecting it would tell the operator to rely on the image's own configuration -- which
# points at the public host they cannot reach.
ext_pgdg_mirror_res=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-cron' \
  --set 'postgresql.extensions.aptSources[0].name=mirror' \
  --set 'postgresql.extensions.aptSources[0].keyUrl=https://mirror.corp/key' \
  --set 'postgresql.extensions.aptSources[0].aptLine=deb [signed-by=/usr/share/keyrings/pgchart-mirror-keyring.gpg] https://mirror.corp/apt.postgresql.org/pub/repos/apt trixie-pgdg main' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#320: a mirror with apt.postgresql.org in its PATH is allowed" "${ext_pgdg_mirror_res}" "mirror.corp/apt.postgresql.org"

# #320 review: an image with neither tag nor digest must FAIL, not quietly mean :latest. The
# first fix for the digest-only bug dropped the colon whenever tag was falsy, which turned a
# cleared tag (`tag:` with no value -- what a values-file merge produces) from a fast, visible
# `repo:` failure into an implicit :latest. On a StatefulSet with existing PGDATA a future
# :latest is a different PostgreSQL major that refuses to start on it. Every image in the chart
# routes through pg.image, so this is asserted on postgresql.image, not the extension one.
img_untagged_rc=0
helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false \
  --set postgresql.replicaCount=0 \
  --set postgresql.image.tag="" \
  --show-only templates/statefulset.yaml >/dev/null 2>&1 || img_untagged_rc=$?
assert_eq "#320: an image with no tag and no digest fails the render" "1" "${img_untagged_rc}"
# || true: the render is EXPECTED to fail here, and an unguarded command substitution that
# exits non-zero aborts the whole suite under set -e.
img_untagged_out=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false --set postgresql.replicaCount=0 --set postgresql.image.tag="" 2>&1 || true)
assert_contains "#320: the untagged-image failure names the implicit latest" "${img_untagged_out}" "implicit :latest"

# #298 review: pg.haImage must go through pg.image, not carry its own `printf "%s:%s"` copy.
# It is the helper EVERY HA workload's `image:` resolves through -- the postgresql container,
# repmgr-init, the pgbackrest sidecar and bootstrap init container, the restore Job, the
# pgbackrest validation CronJob, and the CEL image pin in the restore admission policy -- so
# the duplicated printf was the worst place in the chart to carry the exact defect pg.image's
# own comment documents. A cleared `ha.image.tag` (`tag:` with no value, which is what a
# values-file merge produces) rendered `cagriekin/pg-ha:%!s(<nil>)`, and clearing it while
# keeping the documented ha.image.digest supply-chain pin rendered `cagriekin/pg-ha:@sha256:...`
# -- both unparseable, so every pod of the release goes InvalidImageName and never starts.
ha_img_nil_out=$(helm template test-pg "${CHART_DIR}" --set ha.image.tag=null --set ha.image.digest=sha256:aaa 2>&1 || true)
assert_not_contains "#298: a cleared ha.image.tag never renders a Go format error into the image ref" \
  "${ha_img_nil_out}" "%!s("
assert_not_contains "#298: a cleared ha.image.tag never renders an empty tag before the digest" \
  "${ha_img_nil_out}" ":@sha256:"
assert_contains "#298: ha.image with a digest and no tag renders repository@digest" \
  "${ha_img_nil_out}" "cagriekin/pg-ha@sha256:aaa"
# ...and with neither, it must FAIL the same way every other image in the chart does, rather
# than deploying an implicit :latest onto a StatefulSet that already holds a PostgreSQL major.
ha_img_untagged_rc=0
helm template test-pg "${CHART_DIR}" --set ha.image.tag="" >/dev/null 2>&1 || ha_img_untagged_rc=$?
assert_eq "#298: ha.image with no tag and no digest fails the render" "1" "${ha_img_untagged_rc}"
ha_img_untagged_out=$(helm template test-pg "${CHART_DIR}" --set ha.image.tag="" 2>&1 || true)
assert_contains "#298: the untagged ha.image failure names the implicit latest" \
  "${ha_img_untagged_out}" "implicit :latest"
# The default render is unchanged -- this is a pure delegation, not a new reference shape.
ha_img_default_out=$(helm template test-pg "${CHART_DIR}" --show-only templates/statefulset.yaml 2>&1)
assert_contains "#298: the default HA image reference is unchanged by the delegation" \
  "${ha_img_default_out}" "cagriekin/pg-ha:"

# #298 review: a NON-STRING tag must render as the tag, not as Go's %!s error verb. The printf
# that replaced `{{ with .tag }}:{{ . }}{{ end }}` prints the value for a string and the error
# verb for anything else, and values.schema.json types no image.tag -- so an unquoted YAML
# scalar, which is how an operator writes `busyboxImage.tag: 1.37` or `pgpool.image.tag: 4.6`,
# reached pg.image as a float64 and rendered `busybox:%!s(float64=1.37)`: a render-CLEAN
# manifest that ImagePullBackOffs at the kubelet, which is precisely what the guards in
# pg.image exist to pull forward to render time.
#
# --set-json, NOT --set: helm's strvals parser converts integers but leaves `1.37` a STRING, so
# a plain `--set busyboxImage.tag=1.37` renders correctly even with the bug present -- the
# assertion would read as coverage while proving nothing. --set-json types the value exactly as
# a values FILE does, which is where an operator actually writes an unquoted tag.
img_float_tag_out=$(helm template test-pg "${CHART_DIR}" \
  --set-json 'busyboxImage={"repository":"busybox","tag":1.37,"digest":"","pullPolicy":"IfNotPresent"}' 2>&1 || true)
assert_not_contains "#298: a non-string image tag never renders a Go format error" \
  "${img_float_tag_out}" "%!s("
# REFUSED, not coerced (#298 review, round 3). `| toString` was the first attempt and it made
# the failure silent and wrong: Go renders a float in canonical form, so `tag: 18.0` becomes
# `:18` and `tag: 2.10` becomes `:2.1` -- a render-clean manifest deploying an image the values
# file never named. A tag is text; the fix is to refuse a non-string and say so.
assert_contains "#298: a non-string image tag is refused at render time" \
  "${img_float_tag_out}" "is a float64, not a string"
assert_contains "#298: ...and the refusal says to quote it" "${img_float_tag_out}" "Quote the tag you actually meant"
# `--set` types the value, so shell quotes do not help: the remedy has to name --set-string.
img_int_tag_out=$(helm template test-pg "${CHART_DIR}" --set busyboxImage.tag=18 2>&1 || true)
assert_contains "#298: an int tag from --set is refused too" "${img_int_tag_out}" "not a string"
assert_contains "#298: ...and the refusal names --set-string, which is the only fix there" \
  "${img_int_tag_out}" "--set-string"
assert_contains "#298: ...and --set-string renders the tag verbatim" \
  "$(helm template test-pg "${CHART_DIR}" --set-string busyboxImage.tag=18 2>&1 || true)" 'image: "busybox:18"'
# The canonical-form trap itself: 18.0 must never silently become the 18 tag.
img_float_trunc_out=$(helm template test-pg "${CHART_DIR}" \
  --set-json 'busyboxImage={"repository":"busybox","tag":18.0,"digest":"","pullPolicy":"IfNotPresent"}' 2>&1 || true)
assert_not_contains "#298: a trailing-zero tag never renders as the truncated image" \
  "${img_float_trunc_out}" "busybox:18\""
# ...and the refusal must not hand the truncation back as the REMEDY (#298 review). The value
# has already lost digits by the time the helper sees it, so echoing it -- `Quote it: tag: "18"`
# -- told an operator who wrote `tag: 18.0` to pin `"18"`, i.e. instructed exactly the wrong
# image the refusal exists to prevent. The message names the shape, never the coerced value.
assert_not_contains "#298: ...and the refusal never echoes the truncated value as the fix" \
  "${img_float_trunc_out}" 'tag: "18"'

# #320 review: postgresql.extraVolumes lands in the SAME pod volumes list, so a shared name is
# a duplicate the API server rejects -- the same apply-time-only class as the chart-volume
# collision, just from the other operator-controlled list.
ext_vol_userdup_rc=0
helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-ext-proxy.yaml" \
  --set 'postgresql.extraVolumes[0].name=apt-proxy-conf' \
  --set 'postgresql.extraVolumes[0].emptyDir.sizeLimit=1Mi' \
  --show-only templates/statefulset.yaml >/dev/null 2>&1 || ext_vol_userdup_rc=$?
assert_eq "#320: an extraVolume colliding with postgresql.extraVolumes fails the render" "1" "${ext_vol_userdup_rc}"

# #320 review: the guard must also protect the paths the copy READS FROM. Mounting over
# /usr/share/postgresql/<major>/extension makes copy-ext copy the ConfigMap's contents into
# ext-share instead of the installed extensions -- a silently extension-less cluster, visible
# only at CREATE EXTENSION.
for src in /usr/share/postgresql/18/extension /usr/lib/postgresql/18/lib; do
  ext_mount_src_rc=0
  helm template test-pg "${CHART_DIR}" \
    -f "${SCRIPT_DIR}/values-ext-proxy.yaml" \
    --set "postgresql.extensions.extraVolumeMounts[0].mountPath=${src}" \
    --show-only templates/statefulset.yaml >/dev/null 2>&1 || ext_mount_src_rc=$?
  assert_eq "#320: an extraVolumeMount over ${src} fails the render" "1" "${ext_mount_src_rc}"
done

# #320 review: a mount at or ABOVE an install path shadows it as completely as one at it --
# /usr/share/postgresql/18 is the parent of the extension dir, and the copy then fails with
# `cannot stat`, crash-looping the init container.
for anc in /usr/share/postgresql/18 /usr/lib/postgresql/18; do
  ext_mount_anc_rc=0
  helm template test-pg "${CHART_DIR}" \
    -f "${SCRIPT_DIR}/values-ext-proxy.yaml" \
    --set "postgresql.extensions.extraVolumeMounts[0].mountPath=${anc}" \
    --show-only templates/statefulset.yaml >/dev/null 2>&1 || ext_mount_anc_rc=$?
  assert_eq "#320: an extraVolumeMount over ${anc} (an install path's parent) fails" "1" "${ext_mount_anc_rc}"
done

# #320 review: with aptSources set, the install step WRITES its own source list and keyring, so
# a read-only ConfigMap over either directory gets EROFS and aborts the && chain. The README
# invites that mount, so the combination is likely rather than exotic -- and it must still be
# allowed when aptSources is empty, which is exactly when replacing sources.list is the point.
for apt_dir in /etc/apt/sources.list.d /usr/share/keyrings; do
  ext_mount_apt_rc=0
  helm template test-pg "${CHART_DIR}" \
    --set postgresql.extensions.enabled=true \
    --set postgresql.majorVersion=18 \
    --set 'postgresql.extensions.packages[0]=postgresql-{major}-cron' \
    --set 'postgresql.extensions.aptSources[0].name=pigsty' \
    --set 'postgresql.extensions.aptSources[0].keyUrl=https://repo.pigsty.io/key' \
    --set 'postgresql.extensions.aptSources[0].aptLine=deb [signed-by=/usr/share/keyrings/pgchart-pigsty-keyring.gpg] https://repo.pigsty.io/apt/pgsql/trixie trixie main' \
    --set 'postgresql.extensions.extraVolumes[0].name=srcs' \
    --set 'postgresql.extensions.extraVolumes[0].configMap.name=srcs' \
    --set 'postgresql.extensions.extraVolumeMounts[0].name=srcs' \
    --set "postgresql.extensions.extraVolumeMounts[0].mountPath=${apt_dir}" \
    --show-only templates/statefulset.yaml >/dev/null 2>&1 || ext_mount_apt_rc=$?
  assert_eq "#320: mounting over ${apt_dir} alongside aptSources fails the render" "1" "${ext_mount_apt_rc}"
done
ext_mount_apt_ok=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-cron' \
  --set 'postgresql.extensions.extraVolumes[0].name=srcs' \
  --set 'postgresql.extensions.extraVolumes[0].configMap.name=srcs' \
  --set 'postgresql.extensions.extraVolumeMounts[0].name=srcs' \
  --set 'postgresql.extensions.extraVolumeMounts[0].mountPath=/etc/apt/sources.list.d' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#320: replacing sources.list.d is allowed when aptSources is empty" "${ext_mount_apt_ok}" "mountPath: /etc/apt/sources.list.d"

# #320 review: an empty repository renders ":tag", the same unparseable reference as the
# empty-tag case.
img_norepo_rc=0
helm template test-pg "${CHART_DIR}" --set busyboxImage.repository="" >/dev/null 2>&1 || img_norepo_rc=$?
assert_eq "#320: an image with an empty repository fails the render" "1" "${img_norepo_rc}"

# #320 review: APT keys the Signed-By conflict on URI *and dist*, and the images configure only
# <codename>-pgdg -- so a -pgdg-testing suite does not conflict and is a legitimate way to get a
# newer extension build. Rejecting it left the operator with no route at all.
ext_pgdg_testing_res=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-cron' \
  --set 'postgresql.extensions.aptSources[0].name=pgdgtest' \
  --set 'postgresql.extensions.aptSources[0].keyUrl=https://apt.postgresql.org/pub/repos/apt/ACCC4CF8.asc' \
  --set 'postgresql.extensions.aptSources[0].aptLine=deb [signed-by=/usr/share/keyrings/pgchart-pgdgtest-keyring.gpg] http://apt.postgresql.org/pub/repos/apt trixie-pgdg-testing main' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#320: a -pgdg-testing suite on the PGDG host is allowed" "${ext_pgdg_testing_res}" "trixie-pgdg-testing"

# #320 review: mounting INSIDE an install path shadows the tree as completely as mounting on
# it, and Kubernetes rejects duplicate mountPaths at apply time -- both were render-clean.
ext_mount_inside_rc=0
helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-ext-proxy.yaml" \
  --set 'postgresql.extensions.extraVolumeMounts[0].mountPath=/ext-share/extension' \
  --show-only templates/statefulset.yaml >/dev/null 2>&1 || ext_mount_inside_rc=$?
assert_eq "#320: an extraVolumeMount inside /ext-share fails the render" "1" "${ext_mount_inside_rc}"
ext_mount_dup_rc=0
helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-ext-proxy.yaml" \
  --set 'postgresql.extensions.extraVolumes[1].name=second' \
  --set 'postgresql.extensions.extraVolumes[1].configMap.name=second' \
  --set 'postgresql.extensions.extraVolumeMounts[1].name=second' \
  --set 'postgresql.extensions.extraVolumeMounts[1].mountPath=/etc/apt/apt.conf.d/01proxy' \
  --show-only templates/statefulset.yaml >/dev/null 2>&1 || ext_mount_dup_rc=$?
assert_eq "#320: a duplicate extraVolumeMount mountPath fails the render" "1" "${ext_mount_dup_rc}"

# #320: with no packages there is no apt-get step at all, so a proxy/mount would be
# silently ignored -- rejected at render time rather than leaving the operator to conclude
# the proxy is in effect when it is not.
ext_proxy_nopkg_rc=0
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set 'postgresql.extensions.env[0].name=http_proxy' \
  --set 'postgresql.extensions.env[0].value=http://p:3142' \
  --show-only templates/statefulset.yaml >/dev/null 2>&1 || ext_proxy_nopkg_rc=$?
assert_eq "#320: env without packages fails the render" "1" "${ext_proxy_nopkg_rc}"

# #320: volume names are not merged -- the later entry in the pod's volumes list wins, so
# reusing a chart volume name would REPLACE the data PVC or the extension tree with a
# ConfigMap and nothing would report it until the pod was running.
ext_vol_reserved_rc=0
helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-ext-proxy.yaml" \
  --set 'postgresql.extensions.extraVolumes[0].name=data' \
  --show-only templates/statefulset.yaml >/dev/null 2>&1 || ext_vol_reserved_rc=$?
assert_eq "#320: an extraVolume reusing a chart volume name fails the render" "1" "${ext_vol_reserved_rc}"

# #320: mounting over a path the install step copies INTO shadows the tree this whole
# feature exists to populate.
ext_mount_shadow_rc=0
helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-ext-proxy.yaml" \
  --set 'postgresql.extensions.extraVolumeMounts[0].mountPath=/ext-lib' \
  --show-only templates/statefulset.yaml >/dev/null 2>&1 || ext_mount_shadow_rc=$?
assert_eq "#320: an extraVolumeMount over /ext-lib fails the render" "1" "${ext_mount_shadow_rc}"

# #320: a mount naming a volume that is not declared fails at APPLY time (the kubelet
# rejects the pod), so it has to fail at render time instead.
ext_mount_undeclared_rc=0
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-cron' \
  --set 'postgresql.extensions.extraVolumeMounts[0].name=nope' \
  --set 'postgresql.extensions.extraVolumeMounts[0].mountPath=/etc/apt/apt.conf.d/01proxy' \
  --show-only templates/statefulset.yaml >/dev/null 2>&1 || ext_mount_undeclared_rc=$?
assert_eq "#320: an extraVolumeMount naming an undeclared volume fails the render" "1" "${ext_mount_undeclared_rc}"

# #320: a pgdg aptSources entry is always fatal at apply time (apt rejects the whole
# source list on a conflicting Signed-By, since both images already configure PGDG under
# their own keyring path) and the apt error names no values key -- so reject it at render
# time, where the message can say what to do.
ext_pgdg_rc=0
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-cron' \
  --set 'postgresql.extensions.aptSources[0].name=pgdg' \
  --set 'postgresql.extensions.aptSources[0].keyUrl=https://apt.postgresql.org/pub/repos/apt/ACCC4CF8.asc' \
  --set 'postgresql.extensions.aptSources[0].aptLine=deb [signed-by=/usr/share/keyrings/pgchart-pgdg-keyring.gpg] http://apt.postgresql.org/pub/repos/apt/ trixie-pgdg main' \
  --show-only templates/statefulset.yaml >/dev/null 2>&1 || ext_pgdg_rc=$?
assert_eq "#320: a pgdg aptSources entry fails the render" "1" "${ext_pgdg_rc}"

# #320: a non-PGDG source is of course still allowed -- the guard must key on the PGDG
# host, not on the entry name.
ext_pigsty_ok=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-pgsodium' \
  --set 'postgresql.extensions.aptSources[0].name=pgdg' \
  --set 'postgresql.extensions.aptSources[0].keyUrl=https://repo.pigsty.io/key' \
  --set 'postgresql.extensions.aptSources[0].aptLine=deb [signed-by=/usr/share/keyrings/pgchart-pgdg-keyring.gpg] https://repo.pigsty.io/apt/pgsql/trixie trixie main' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#320: the PGDG guard keys on the host, not the entry name" "${ext_pigsty_ok}" 'repo.pigsty.io/apt/pgsql/trixie'

# #309: postgresql.extensions.extraLibs copies an exact path into the dedicated
# ext-extra-lib volume (NOT ext-lib, review -- see below), for a package's own
# shared-library dependency Debian installs outside the Postgres extension dir (e.g.
# libsodium.so.23, which the extension-copy glob -- however broad -- never reaches,
# since it never lives under /usr/lib/postgresql/<major>/lib).
extralibs_res=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=18 \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-pgsodium' \
  --set 'postgresql.extensions.extraLibs[0]=/usr/lib/x86_64-linux-gnu/libsodium.so.23' \
  --show-only templates/statefulset.yaml 2>&1)
extralibs_base_ext=$(printf '%s\n' "${extralibs_res}" | sed -n '/name: copy-base-ext/,/name: copy-ext/p')
extralibs_ext=$(printf '%s\n' "${extralibs_res}" | sed -n '/name: copy-ext/,/name: repmgr-init/p')
assert_contains "#309: copy-base-ext copies the extraLibs path plainly" "${extralibs_base_ext}" 'cp /usr/lib/x86_64-linux-gnu/libsodium.so.23 /ext-extra-lib/'
assert_contains "#309: copy-ext copies the extraLibs path with -n (no-clobber, #302)" "${extralibs_ext}" 'cp -n /usr/lib/x86_64-linux-gnu/libsodium.so.23 /ext-extra-lib/'
assert_contains "#309: copy-base-ext mounts the ext-extra-lib volume" "${extralibs_base_ext}" $'name: ext-extra-lib\n              mountPath: /ext-extra-lib'
assert_contains "#309: copy-ext mounts the ext-extra-lib volume" "${extralibs_ext}" $'name: ext-extra-lib\n              mountPath: /ext-extra-lib'

# #309: the extraLibs copy runs AFTER the normal extension-file copy, in the same
# apt-get-installed command.
assert_contains "#309: extraLibs copy follows the normal ext-lib/ext-share copy" "${extralibs_base_ext}" 'cp /usr/share/postgresql/18/extension/\* /ext-share/ && cp /usr/lib/x86_64-linux-gnu/libsodium.so.23 /ext-extra-lib/'

# #309: LD_LIBRARY_PATH is set on the postgresql container whenever extraLibs is
# non-empty, pointing at ext-extra-lib (NOT ext-lib) -- this is what actually makes a
# copied extraLibs dependency resolvable, since the extension .so itself has no
# RUNPATH/RPATH (verified live).
ldlp_line=$(printf '%s' "${extralibs_res}" | grep -A1 "name: LD_LIBRARY_PATH" | tail -1)
assert_contains "#309: LD_LIBRARY_PATH points at the dedicated extra-lib dir when extraLibs is set" "${ldlp_line}" "value: /usr/lib/postgresql/18/extra-lib"
# the init containers mount ext-extra-lib at the generic /ext-extra-lib path; only the
# main postgresql container mounts it at the real, LD_LIBRARY_PATH-matching location,
# so this exact string is a reliable, container-specific needle.
assert_contains "#309: the postgresql container mounts ext-extra-lib at the LD_LIBRARY_PATH location" "${extralibs_res}" "mountPath: /usr/lib/postgresql/18/extra-lib"

# #309: LD_LIBRARY_PATH is gated on extraLibs specifically, NOT bare extensions.enabled,
# and points at a volume SEPARATE from ext-lib -- ext-lib is also populated by the
# unvalidated plain *.so* glob copy from either image (#302), so pointing the search
# path there (or widening it for every extensions-enabled release regardless of
# extraLibs) risks a same-named file from one image's build shadowing a system library
# for the other image's process -- an ABI hazard pg.validateExtraLibs cannot catch,
# since those files never go through extraLibs' own validation. ext-extra-lib is
# written ONLY by the extraLibs copy step, so LD_LIBRARY_PATH only ever searches paths
# this chart validated.
ext_enabled_no_extralibs=$(helm template test-pg "${CHART_DIR}" --set postgresql.extensions.enabled=true --set postgresql.majorVersion=18 --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "#309: no LD_LIBRARY_PATH when extensions.enabled but extraLibs is empty" "${ext_enabled_no_extralibs}" "LD_LIBRARY_PATH"
assert_not_contains "#309: no ext-extra-lib volume when extraLibs is empty" "${ext_enabled_no_extralibs}" "ext-extra-lib"
assert_not_contains "#309: no LD_LIBRARY_PATH when extensions are disabled" "${minimal}" "LD_LIBRARY_PATH"

# #309: extraLibs without packages fails the render -- its copy step only runs
# alongside the packages apt-get install.
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set 'postgresql.extensions.extraLibs[0]=/usr/lib/x86_64-linux-gnu/libsodium.so.23' \
  >/dev/null 2>&1 && extralibs_nopkg_rc=0 || extralibs_nopkg_rc=$?
assert_eq "#309: extraLibs without packages fails the render" "1" "${extralibs_nopkg_rc}"

# #309: extraLibs without extensions.enabled fails the render.
helm template test-pg "${CHART_DIR}" \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-pgsodium' \
  --set 'postgresql.extensions.extraLibs[0]=/usr/lib/x86_64-linux-gnu/libsodium.so.23' \
  >/dev/null 2>&1 && extralibs_noenable_rc=0 || extralibs_noenable_rc=$?
assert_eq "#309: extraLibs without extensions.enabled fails the render" "1" "${extralibs_noenable_rc}"

# #309: a relative or malformed path fails the render.
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-pgsodium' \
  --set 'postgresql.extensions.extraLibs[0]=usr/lib/x86_64-linux-gnu/libsodium.so.23' \
  >/dev/null 2>&1 && extralibs_relpath_rc=0 || extralibs_relpath_rc=$?
assert_eq "#309: a relative extraLibs path fails the render" "1" "${extralibs_relpath_rc}"

# #309: a path-traversal segment fails the render.
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-pgsodium' \
  --set 'postgresql.extensions.extraLibs[0]=/usr/lib/../../../etc/passwd' \
  >/dev/null 2>&1 && extralibs_traversal_rc=0 || extralibs_traversal_rc=$?
assert_eq "#309: a path-traversal extraLibs entry fails the render" "1" "${extralibs_traversal_rc}"

# #309: a trailing / (a directory, not a file) fails the render -- cp would fail at
# init time and crashloop the pod instead of failing fast at render time.
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-pgsodium' \
  --set 'postgresql.extensions.extraLibs[0]=/usr/lib/x86_64-linux-gnu/' \
  >/dev/null 2>&1 && extralibs_trailingslash_rc=0 || extralibs_trailingslash_rc=$?
assert_eq "#309: a trailing-slash (directory) extraLibs entry fails the render" "1" "${extralibs_trailingslash_rc}"

# #309: a shell-metacharacter injection fails the render.
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-pgsodium' \
  --set 'postgresql.extensions.extraLibs[0]=/tmp/x; rm -rf /' \
  >/dev/null 2>&1 && extralibs_inject_rc=0 || extralibs_inject_rc=$?
assert_eq "#309: a shell-metacharacter extraLibs entry fails the render" "1" "${extralibs_inject_rc}"

# #309: a core runtime library is refused, to avoid ABI-shadowing the running
# container's own runtime with a build from a different image (copy-base-ext and
# copy-ext can be different images). Denylist is the full `ldd postgres` NEEDED set
# (verified live against postgres:18.1-trixie, review) plus libpq (the #302 hazard for
# libpqwalreceiver.so specifically), not just the original libc-family subset -- an
# earlier, narrower list missed all of these, and the test suite itself once used
# libzstd as a "safe" example when it is in fact a real postgres dependency.
for denied_lib in libc.so.6 libstdc++.so.6 libpthread.so.0 libssl.so.3 libcrypto.so.3 libz.so.1 \
  libicuuc.so.74 ld-linux-x86-64.so.2 libzstd.so.1 liblz4.so.1 libxml2.so.2 libpam.so.0 \
  libgssapi_krb5.so.2 libnuma.so.1 libldap.so.2 liburing.so.2 libsystemd.so.0 libxxhash.so.0 \
  liblzma.so.5 libaudit.so.1 libkrb5.so.3 libk5crypto.so.3 libcom_err.so.2 libkrb5support.so.0 \
  liblber.so.2 libsasl2.so.2 libcap.so.2 libcap-ng.so.0 libkeyutils.so.1 libpq.so.5; do
  helm template test-pg "${CHART_DIR}" \
    --set postgresql.extensions.enabled=true \
    --set 'postgresql.extensions.packages[0]=postgresql-{major}-pgsodium' \
    --set "postgresql.extensions.extraLibs[0]=/usr/lib/x86_64-linux-gnu/${denied_lib}" \
    >/dev/null 2>&1 && denylib_rc=0 || denylib_rc=$?
  assert_eq "#309: extraLibs refuses core runtime library ${denied_lib}" "1" "${denylib_rc}"
done

# #309: a library that merely SHARES A PREFIX with a denied name (not the same
# library) is not false-positived -- boundary-aware matching, not substring matching.
for safe_lib in libsodium.so.23 libcairo.so.2 libmagic.so.1 libzip.so.4; do
  helm template test-pg "${CHART_DIR}" \
    --set postgresql.extensions.enabled=true \
    --set 'postgresql.extensions.packages[0]=postgresql-{major}-pgsodium' \
    --set "postgresql.extensions.extraLibs[0]=/usr/lib/x86_64-linux-gnu/${safe_lib}" \
    >/dev/null 2>&1 && safelib_rc=0 || safelib_rc=$?
  assert_eq "#309: extraLibs allows unrelated library ${safe_lib}" "0" "${safelib_rc}"
done

# #309: a path whose basename doesn't look like a shared library (no .so / .so.N
# suffix) fails the render -- a directory or unrelated file would otherwise pass the
# character-class check and only fail at cp time, crash-looping the pod.
for bad_path in /usr/lib/x86_64-linux-gnu /etc/passwd /usr/lib/x86_64-linux-gnu/README; do
  helm template test-pg "${CHART_DIR}" \
    --set postgresql.extensions.enabled=true \
    --set 'postgresql.extensions.packages[0]=postgresql-{major}-pgsodium' \
    --set "postgresql.extensions.extraLibs[0]=${bad_path}" \
    >/dev/null 2>&1 && nonso_rc=0 || nonso_rc=$?
  assert_eq "#309: extraLibs rejects a non-.so path (${bad_path})" "1" "${nonso_rc}"
done

# #309: two extraLibs entries copying to the same destination basename fail the
# render -- which source wins would otherwise depend on copy-base-ext/copy-ext
# ordering (undefined behavior from the values file's perspective).
helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set 'postgresql.extensions.packages[0]=postgresql-{major}-pgsodium' \
  --set 'postgresql.extensions.extraLibs[0]=/usr/lib/x86_64-linux-gnu/libsodium.so.23' \
  --set 'postgresql.extensions.extraLibs[1]=/opt/vendor/libsodium.so.23' \
  >/dev/null 2>&1 && extralibs_dupbase_rc=0 || extralibs_dupbase_rc=$?
assert_eq "#309: extraLibs rejects duplicate destination basenames" "1" "${extralibs_dupbase_rc}"

# #309: the ext-extra-lib volume is written ONLY by the validated extraLibs copy step,
# never by the general *.so* glob -- the whole point of keeping it physically separate
# from ext-lib (review). Confirm the glob's own cp command never targets it.
assert_not_contains "#309: the *.so* glob never copies into ext-extra-lib" "${extralibs_base_ext}" '*.so* /ext-extra-lib/'
assert_not_contains "#309: the *.so* glob never copies into ext-extra-lib (copy-ext)" "${extralibs_ext}" '*.so* /ext-extra-lib/'

# #116: the busybox helper init image is a single shared value (default 1.37 for all
# four init containers, no more 1.35/1.37 split) and is overridable for air-gapped
# registries. Default render must carry no hardcoded busybox tag.
busybox_full=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set prometheusExporter.enabled=true --set postgresql.persistence.enabled=true 2>&1)
assert_not_contains "#116: no hardcoded busybox:1.35 left" "${busybox_full}" 'image: busybox:1.35'
assert_eq "#116: all four busybox inits use the shared default 1.37" "4" "$(printf '%s\n' "${busybox_full}" | grep -c 'image: "busybox:1.37"')"
busybox_override=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set prometheusExporter.enabled=true --set busyboxImage.repository=mirror.local/busybox --set busyboxImage.tag=1.36 --set busyboxImage.pullPolicy=Always 2>&1)
assert_contains "#116: busyboxImage override applies" "${busybox_override}" 'image: "mirror.local/busybox:1.36"'
assert_contains "#116: busyboxImage pullPolicy override applies" "${busybox_override}" "imagePullPolicy: Always"

# #26: every image is digest-pinnable via the shared pg.image helper. Empty digest
# (default) renders repository:tag; a set digest appends @<digest>.
img_pin=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set pgpool.metrics.enabled=true --set prometheusExporter.enabled=true \
  --set busyboxImage.digest=sha256:bbb --set postgresql.image.digest=sha256:ppp \
  --set pgpool.image.digest=sha256:ggg --set pgpool.metrics.image.digest=sha256:mmm \
  --set prometheusExporter.image.digest=sha256:eee 2>&1)
assert_contains "#26: busybox image digest-pinnable" "${img_pin}" 'image: "busybox:1.37@sha256:bbb"'
assert_contains "#26: postgresql image digest-pinnable" "${img_pin}" '@sha256:ppp"'
assert_contains "#26: pgpool image digest-pinnable" "${img_pin}" '@sha256:ggg"'
assert_contains "#26: pgpool-exporter image digest-pinnable" "${img_pin}" '@sha256:mmm"'
assert_contains "#26: prometheus-exporter image digest-pinnable" "${img_pin}" '@sha256:eee"'
img_pin_bk=$(helm template test-pg "${CHART_DIR}" --set backup.enabled=true --set backup.s3.endpoint=https://e --set backup.s3.bucket=b --set backup.existingSecret.name=s --set backup.rclone.image.digest=sha256:ccc --set pgbackrest.enabled=true --set pgbackrest.s3.endpoint=https://e --set pgbackrest.s3.bucket=b --set pgbackrest.existingSecret.name=s3 --set pgbackrest.cronjob.image.digest=sha256:kkk 2>&1)
assert_contains "#26: backup rclone image digest-pinnable" "${img_pin_bk}" '@sha256:ccc"'
assert_contains "#26: pgbackrest cronjob image digest-pinnable" "${img_pin_bk}" '@sha256:kkk"'
# default: no @sha256 in any image ref
assert_not_contains "#26: no digest in image refs by default" "$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set prometheusExporter.enabled=true 2>&1 | grep '          image:')" "@sha256"

# #353: the pg_dump backup path drives S3 through rclone (MinIO withdrew mc from every public
# registry). Render-level: the installer, the environment-defined remote, and the guard.
bk_args=(--set backup.enabled=true --set backup.s3.endpoint=https://s3.example --set backup.s3.bucket=b --set backup.existingSecret.name=s --set backup.validation.enabled=true)
bk_all=$(helm template test-pg "${CHART_DIR}" "${bk_args[@]}" 2>&1)
assert_contains "#353: both Jobs install rclone" "${bk_all}" "name: rclone-installer"
assert_eq "#353: ... one installer per Job" "2" "$(grep -c "name: rclone-installer" <<< "${bk_all}")"
assert_contains "#353: installer copies the binary and the CA bundle" "${bk_all}" 'cp /usr/local/bin/rclone /tools/rclone && chmod 0755 /tools/rclone && cp /etc/ssl/certs/ca-certificates.crt /tools/ca-bundle.crt'
bk_jobs=$(helm template test-pg "${CHART_DIR}" "${bk_args[@]}" --show-only templates/backup-cronjob.yaml --show-only templates/backup-validation-cronjob.yaml 2>&1)
assert_not_contains "#353: no backup container runs as root any more" "${bk_jobs}" "runAsUser: 0"
assert_not_contains "#353: no mc left in the rendered Jobs" "${bk_all}" 'mc alias\|mc pipe\|mc ls\|mc cat\|mc mv\|mc rm\|mc find\|/usr/bin/mc\|MC_CONFIG_DIR\|mc-installer'
assert_contains_literal "#353: credentials reach rclone through its environment, not argv" "${bk_all}" 'export RCLONE_CONFIG_S3_SECRET_ACCESS_KEY="$S3_SECRET_KEY"'
assert_contains_literal "#353: the Job never needs CreateBucket" "${bk_all}" 'export RCLONE_CONFIG_S3_NO_CHECK_BUCKET=true'
assert_contains_literal "#353: no rclone config file is read or written" "${bk_all}" 'export RCLONE_CONFIG=/dev/null'
assert_contains_literal "#353: upload streams into the stage" "${bk_all}" '| rclone rcat "s3:${S3_TMP}"'
assert_contains_literal "#353: publish is a server-side moveto" "${bk_all}" 'rclone moveto "s3:${S3_TMP}" "s3:${S3_PATH}"'
assert_contains_literal "#353: the EXIT trap removes the stage" "${bk_all}" "trap 'rclone deletefile \"s3:\${S3_TMP}\" >/dev/null 2>&1 || true' EXIT"
bk_cm=$(helm template test-pg "${CHART_DIR}" "${bk_args[@]}" --show-only templates/backup-configmap.yaml 2>&1)
assert_eq "#353: the guard count, retention and the sweep all stop at the release directory" "3" "$(sed -n '/backup.sh: |/,/validate.sh: |/p' <<< "${bk_cm}" | grep -c 'rclone .*--max-depth 1')"
assert_contains_literal "#353: validation downloads with copyto" "${bk_all}" 'rclone copyto "s3:${S3_DIR}/${LATEST}" "${WORK}/latest.dump"'
assert_contains "#353: provider defaults to Other" "${bk_all}" 'value: "Other"'
bk_aws=$(helm template test-pg "${CHART_DIR}" "${bk_args[@]}" --set backup.s3.provider=AWS --set backup.s3.region=eu-central-1 2>&1)
assert_contains "#353: provider/region flow into the Jobs" "${bk_aws}" 'value: "eu-central-1"'
bk_mc=$(helm template test-pg "${CHART_DIR}" --set backup.mc.image.tag=x 2>&1) && bk_mc_rc=0 || bk_mc_rc=$?
assert_eq "#353: backup.mc fails the render" "1" "${bk_mc_rc}"
assert_contains "#353: ... naming backup.rclone.image" "${bk_mc}" "backup.mc was removed in chart 2.2.0.*backup.rclone.image"

# backup.sh behaviour against shims (pg_dump, pg_restore, rclone replaced by scripts that
# record their argv and keep an object "store" on disk). The only layer that can drive the
# stage -> verify -> publish -> retention sequence and its failure arms without S3.
bk_dir=$(mktemp -d); TMP_SCRATCH+=("${bk_dir}")
helm template test-pg "${CHART_DIR}" "${bk_args[@]}" --show-only templates/backup-configmap.yaml 2>&1 \
  | awk '/^  backup.sh: \|$/{f=1;next} /^  validate.sh: \|$/{f=0} f{sub(/^    /,""); print}' > "${bk_dir}/backup.sh"
mkdir -p "${bk_dir}/bin" "${bk_dir}/store"
cat > "${bk_dir}/bin/pg_dump" <<'SHIM'
#!/bin/bash
[ -n "${SHIM_DUMP_FAIL:-}" ] && { echo "pg_dump: boom" >&2; exit 1; }
head -c 200000 /dev/zero
SHIM
cat > "${bk_dir}/bin/pg_restore" <<'SHIM'
#!/bin/bash
# --list reads the header only: stop after 10 bytes so the producer sees SIGPIPE (#230).
head -c 10 >/dev/null; exit 0
SHIM
cat > "${bk_dir}/bin/rclone" <<'SHIM'
#!/bin/bash
# argv is logged verbatim: an assertion below proves the secret never appears in it.
printf '%s\n' "$*" >> "${SHIM_LOG}"
printf '%s\n' "${RCLONE_CONFIG_S3_SECRET_ACCESS_KEY:-unset}" > "${SHIM_ENVSEEN}"
printf '%s|%s\n' "${RCLONE_CONFIG_S3_SERVER_SIDE_ENCRYPTION-unset}" "${RCLONE_CONFIG_S3_SSE_KMS_KEY_ID-unset}" > "${SHIM_ENVSEEN}.sse"
obj() { printf '%s' "${SHIM_STORE}/$(printf '%s' "${1#s3:}" | tr '/' '_')"; }
case "$1" in
  rcat)       cat > "$(obj "$2")" ;;
  lsjson)     f=$(obj "$2"); if [ -f "$f" ]; then printf '[\n{"Path":"x","Name":"x","Size":%s}\n]\n' "$(stat -c %s "$f")"; else echo '[]'; fi ;;
  cat)        cat "$(obj "$2")" ;;
  moveto)     if [ -n "${SHIM_MOVETO_FAIL:-}" ]; then cp "$(obj "$2")" "$(obj "$3")"; exit 1; fi; mv "$(obj "$2")" "$(obj "$3")" ;;
  deletefile) rm -f "$(obj "$2")" ;;
  lsf)        ls "${SHIM_STORE}" | sed 's/.*_backup_/backup_/' ;;
  delete)     ;;
  *) echo "shim: unexpected rclone $*" >&2; exit 99 ;;
esac
SHIM
printf '#!/bin/bash\necho pod-0\n' > "${bk_dir}/bin/hostname"   # not on every dev box; the postgres image has it
chmod +x "${bk_dir}"/bin/*
# The script is exec'd through a one-line python wrapper that restores SIGPIPE's DEFAULT
# disposition: the GitHub Actions runner ignores SIGPIPE and every child inherits that
# (bash cannot re-enable a signal it started with ignored), so under CI the producer of
# the #230 integrity pipe dies with EPIPE (exit 1) instead of the 141 the script tolerates.
# A Job pod starts with the default disposition, which is what this run has to model.
bk_run() { # bk_run [ENV=val ...] -> bk_rc, bk_out; store + log reset
  rm -rf "${bk_dir}/store" "${bk_dir}/log"; mkdir -p "${bk_dir}/store"
  bk_out=$(env "$@" PATH="${bk_dir}/bin:${PATH}" SHIM_LOG="${bk_dir}/log" SHIM_STORE="${bk_dir}/store" SHIM_ENVSEEN="${bk_dir}/envseen" \
    POSTGRES_HOST=h POSTGRES_USER=u POSTGRES_PASSWORD=p POSTGRES_DB=d S3_ENDPOINT=https://s3.example S3_BUCKET=b S3_PREFIX=backups/ \
    S3_ACCESS_KEY=AKIA 'S3_SECRET_KEY=se/cr+et' RETENTION_DAYS=7 \
    python3 -c 'import os,signal,sys; signal.signal(signal.SIGPIPE, signal.SIG_DFL); os.execvp("bash", ["bash", sys.argv[1]])' \
    "${bk_dir}/backup.sh" 2>&1) && bk_rc=0 || bk_rc=$?
}
bk_run
assert_eq "#353 shim: the happy path exits 0" "0" "${bk_rc}"
assert_eq "#353 shim: rclone verbs run in order: stage, verify, read, publish, guard, retention, sweep" \
  "rcat lsjson cat moveto lsf delete delete deletefile" "$(awk '{print $1}' "${bk_dir}/log" | tr '\n' ' ' | sed 's/ $//')"
assert_eq "#353 shim: exactly one object remains, the canonical dump" "1" "$(ls "${bk_dir}/store" | grep -c '^b_backups_test-pg_backup_[0-9_]*\.dump$')"
assert_eq "#353 shim: no stage object survives" "0" "$(ls "${bk_dir}/store" | grep -c '\.tmp$')"
assert_contains "#353 shim: the trailing-slash prefix does not produce an empty path segment" "$(cat "${bk_dir}/log")" 'rcat s3:b/backups/test-pg/backup_'
assert_eq "#353 shim: the secret reached rclone through the environment" "se/cr+et" "$(cat "${bk_dir}/envseen")"
assert_not_contains "#353 shim: ... and never through argv" "$(cat "${bk_dir}/log")" "se/cr+et"
assert_contains "#353 shim: the SIGPIPE-killed producer is tolerated (#230)" "${bk_out}" "Backup integrity verified"
assert_contains "#353 shim: retention runs only after a recent dump is seen" "${bk_out}" "Found 1 recent backup(s)"
bk_run SHIM_DUMP_FAIL=1
assert_not_eq "#353 shim: a failed pg_dump fails the Job" "0" "${bk_rc}"
assert_eq "#353 shim: ... and nothing is published" "0" "$(ls "${bk_dir}/store" | grep -c '\.dump$')"
assert_contains "#353 shim: ... the EXIT trap removed the stage" "$(tail -1 "${bk_dir}/log")" "^deletefile s3:b/backups/test-pg/backup_.*\.tmp$"
bk_run SHIM_MOVETO_FAIL=1
assert_eq "#353 shim: a moveto error with the canonical present is a warning, not a failure" "0" "${bk_rc}"
assert_contains "#353 shim: ... and says so" "${bk_out}" "WARN: rclone moveto reported an error but the canonical dump is present"
assert_eq "#398 shim: no SSE option reaches rclone unless set" "unset|unset" "$(cat "${bk_dir}/envseen.sse")"
bk_run S3_SERVER_SIDE_ENCRYPTION=aws:kms S3_SSE_KMS_KEY_ID=0b2c-key
assert_eq "#398 shim: an SSE-KMS run exits 0" "0" "${bk_rc}"
assert_eq "#398 shim: ... with aws:kms and the key id in rclone's environment" "aws:kms|0b2c-key" "$(cat "${bk_dir}/envseen.sse")"

# #398: SSE settings and backup.extraEnv reach BOTH the writer and the validation container,
# and the validation script exports the same SSE options as the writer.
bk_sse=$(helm template test-pg "${CHART_DIR}" "${bk_args[@]}" --set backup.s3.serverSideEncryption=aws:kms --set backup.s3.sseKmsKeyId=0b2c-key \
  --set 'backup.extraEnv[0].name=RCLONE_IGNORE_CHECKSUM' --set-string 'backup.extraEnv[0].value=true' 2>&1)
assert_eq "#398: S3_SERVER_SIDE_ENCRYPTION on both Jobs" "2" "$(grep -c 'name: S3_SERVER_SIDE_ENCRYPTION$' <<< "${bk_sse}")"
assert_eq "#398: S3_SSE_KMS_KEY_ID on both Jobs" "2" "$(grep -c 'name: S3_SSE_KMS_KEY_ID$' <<< "${bk_sse}")"
assert_eq "#398: backup.extraEnv on both Jobs" "2" "$(grep -c 'name: RCLONE_IGNORE_CHECKSUM$' <<< "${bk_sse}")"
assert_eq "#398: both scripts export the SSE options" "2" "$(grep -c 'export RCLONE_CONFIG_S3_SERVER_SIDE_ENCRYPTION="$S3_SERVER_SIDE_ENCRYPTION"' <<< "${bk_sse}")"
assert_not_contains "#398: no SSE env in the default render" "${bk_all}" 'name: S3_SERVER_SIDE_ENCRYPTION\|name: S3_SSE_KMS_KEY_ID'
bk_kms=$(helm template test-pg "${CHART_DIR}" "${bk_args[@]}" --set backup.s3.sseKmsKeyId=k 2>&1) && bk_kms_rc=0 || bk_kms_rc=$?
assert_eq "#398: a KMS key id without aws:kms fails the render" "1" "${bk_kms_rc}"
assert_contains "#398: ... naming the fix" "${bk_kms}" "Set backup.s3.serverSideEncryption=aws:kms"

# Test: pgpool deployment has pod securityContext
assert_contains "full: pgpool has runAsNonRoot" "${full}" "runAsNonRoot: true"

# Test: pgpool container has securityContext
assert_contains "full: pgpool has allowPrivilegeEscalation false" "${full}" "allowPrivilegeEscalation: false"

# --- NetworkPolicy Tests ---

# Test: NetworkPolicy not rendered by default
assert_not_contains "default: no NetworkPolicy" "${repmgr}" "kind: NetworkPolicy"

# Test: NetworkPolicy renders when enabled
netpol=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --set networkPolicy.enabled=true \
  --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "netpol: postgresql policy rendered" "${netpol}" "test-pg-postgresql"
assert_contains "netpol: has NetworkPolicy kind" "${netpol}" "kind: NetworkPolicy"
assert_contains "netpol: postgresql allows port 5432" "${netpol}" "port: 5432"
assert_contains "netpol: pgpool policy rendered" "${netpol}" "test-pg-pgpool"
assert_contains "netpol: pgpool allows port 9999" "${netpol}" "port: 9999"
assert_contains "netpol: exporter policy rendered" "${netpol}" "test-pg-postgres-exporter"
assert_contains "netpol: exporter allows port 9116" "${netpol}" "port: 9116"

# #148: under allowExternal=false the documented extraIngress recipe re-allows scoped
# direct-5432 clients (the read-only Service path), proving the documented workaround.
netpol_extra=$(helm template test-pg "${CHART_DIR}" \
  --set networkPolicy.enabled=true \
  --set networkPolicy.postgresql.allowExternal=false \
  --set "networkPolicy.postgresql.extraIngress[0].ports[0].port=5432" \
  --set "networkPolicy.postgresql.extraIngress[0].from[0].podSelector.matchLabels.app=my-read-client" \
  --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "#148: extraIngress recipe re-allows scoped direct-5432 clients" "${netpol_extra}" "app: my-read-client"

# #298 review: every hook Job that psql's to 5432 needs its own ingress rule, because the
# default allowExternal=true masks their absence behind a `podSelector: {}` that matches
# everything. Under allowExternal=false a default-deny CNI drops the Job, it burns its 60x5s
# pg_isready wait, exits non-zero, and helm install/upgrade FAILS on the hook -- leaving the
# release `failed` with no declared role, database, or pgaudit extension.
netpol_hooks=$(helm template test-pg "${CHART_DIR}" \
  --set networkPolicy.enabled=true \
  --set networkPolicy.postgresql.allowExternal=false \
  --set postgresql.audit.enabled=true \
  --set prometheusExporter.enabled=true \
  --set "postgresql.databases[0].name=app" \
  --set "postgresql.roles[0].name=app_rw" \
  --set "postgresql.roles[0].password=pw" \
  --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "#298: the databases-roles hook Job is allowed to reach 5432" "${netpol_hooks}" "app.kubernetes.io/component: databases-roles"
assert_contains "#298: the audit-extension hook Job is allowed to reach 5432" "${netpol_hooks}" "app.kubernetes.io/component: audit-extension"
assert_contains "#298: ...alongside the monitoring-user Job rule that already existed" "${netpol_hooks}" "app.kubernetes.io/component: monitoring-user"
# Counted, not searched for anywhere in the document (#298 review). The first version of this
# assertion looked for `- podSelector: {}` in the whole NetworkPolicy and was WRONG: the agent
# metrics rule (port 9200) carries a deliberate namespace-open selector that
# networkPolicy.postgresql.allowExternal has no bearing on. It only ever passed because a needle
# starting with a dash silently defeated grep -- see the helper. What the flag actually controls
# is the blanket rule on the 5432 ingress, so compare the two renders: turning it off must remove
# exactly one.
netpol_hooks_open=$(helm template test-pg "${CHART_DIR}" \
  --set networkPolicy.enabled=true \
  --set networkPolicy.postgresql.allowExternal=true \
  --set postgresql.audit.enabled=true \
  --set prometheusExporter.enabled=true \
  --set "postgresql.databases[0].name=app" \
  --set "postgresql.roles[0].name=app_rw" \
  --set "postgresql.roles[0].password=pw" \
  --show-only templates/networkpolicy.yaml 2>&1)
netpol_blanket_off=$(grep -cF -- "- podSelector: {}" <<< "${netpol_hooks}" || true)
netpol_blanket_on=$(grep -cF -- "- podSelector: {}" <<< "${netpol_hooks_open}" || true)
assert_eq "#298: allowExternal=false drops exactly the 5432 blanket rule" "$((netpol_blanket_on - 1))" "${netpol_blanket_off}"
assert_gt "#298: ...and allowExternal=true really does add one" "${netpol_blanket_on}" "${netpol_blanket_off}"
# The rules are conditional on the feature that creates the Job: no declared databases/roles
# and no audit means no Job to allow, and a rule for a pod that never exists is noise.
netpol_no_hooks=$(helm template test-pg "${CHART_DIR}" \
  --set networkPolicy.enabled=true --set networkPolicy.postgresql.allowExternal=false \
  --show-only templates/networkpolicy.yaml 2>&1)
assert_not_contains "#298: no databases-roles rule when nothing declares one" "${netpol_no_hooks}" "component: databases-roles"
assert_not_contains "#298: no audit-extension rule when audit is off" "${netpol_no_hooks}" "component: audit-extension"

# #298 review: nulling the agent block must fail with the guard's own message, not a raw
# nil-pointer from whichever validator dereferences it first (the guard used to sit ~800 lines
# into the file, below pg.validateSyncReplicationSlotsMajor's read of the same map).
agent_null_out=$(helm template test-pg "${CHART_DIR}" --set ha.agent=null 2>&1 || true)
assert_contains "#298: a nulled ha.agent fails with the guard message" "${agent_null_out}" "ha.agent is required when ha.enabled=true"
assert_not_contains "#298: ...not with a raw nil-pointer" "${agent_null_out}" "nil pointer evaluating"
# ...and the OTHER half of the mode axis: standalone runs no agent, so nulling the block must
# RENDER, not fail. The guard above is agentMode-scoped by design, which is why every
# ha.agent.* dereference outside an agentMode gate has to be nil-safe (#298 review). Nulling one
# level deeper is the same class and must equally never surface a raw nil-pointer.
for _null_path in "ha.agent" "ha.agent.control" "ha.agent.control.restore" "ha.agent.dcs" "ha.agent.monitoring"; do
  _null_out=$(helm template test-pg "${CHART_DIR}" --set ha.enabled=false --set postgresql.replicaCount=0 \
    --set "${_null_path}=null" 2>&1 || true)
  assert_not_contains "#298: standalone with ${_null_path}=null renders (no raw nil-pointer)" \
    "${_null_out}" "nil pointer evaluating"
done
# ...and in AGENT mode a nulled sub-block is "feature off", never a nil-pointer from whichever
# template evaluates it first (rbac.yaml's pg.controlRestoreEnabled got there before
# statefulset.yaml's named guards).
for _null_path in "ha.agent.control" "ha.agent.control.restore"; do
  _null_out=$(helm template test-pg "${CHART_DIR}" --set "${_null_path}=null" 2>&1 || true)
  assert_not_contains "#298: agent mode with ${_null_path}=null renders (no raw nil-pointer)" \
    "${_null_out}" "nil pointer evaluating"
done

# #147: the exporter NetworkPolicy now has an extraIngress escape hatch so a Prometheus
# in another namespace can scrape 9116 (the default 9116 ingress is same-namespace only).
netpol_exporter_extra=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --set networkPolicy.enabled=true \
  --set "networkPolicy.prometheusExporter.extraIngress[0].ports[0].port=9116" \
  --set "networkPolicy.prometheusExporter.extraIngress[0].from[0].namespaceSelector.matchLabels.team=monitoring" \
  --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "#147: exporter NetworkPolicy honors extraIngress (cross-namespace scrape)" "${netpol_exporter_extra}" "team: monitoring"

# Test: NetworkPolicy without pgpool/exporter only renders postgresql policy
netpol_minimal=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-repmgr.yaml" \
  --set networkPolicy.enabled=true \
  --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "netpol minimal: postgresql policy rendered" "${netpol_minimal}" "test-pg-postgresql"
assert_not_contains "netpol minimal: no pgpool policy" "${netpol_minimal}" "test-pg-pgpool"
assert_not_contains "netpol minimal: no exporter policy" "${netpol_minimal}" "test-pg-postgres-exporter"

# Test: postgresql egress allows API server ports
assert_contains "netpol: egress allows 443" "${netpol}" "port: 443"
assert_contains "netpol: egress allows 6443" "${netpol}" "port: 6443"

# #129/#286: nothing in the postgresql pods connects to pgpool, so the policy carries no
# egress rule for its backend port (9999) -- traffic only flows pgpool ->
# postgresql. The pgpool policy's own ingress still allows 9999, so isolate the postgresql
# policy's egress block to prove the removal is on the egress side specifically.
pg_egress=$(printf '%s\n' "${netpol}" | awk '
  /^---/ { inpg=0; eg=0 }
  /name: test-pg-postgresql$/ { inpg=1 }
  inpg && /^  egress:/ { eg=1 }
  eg && /^---/ { eg=0 }
  eg { print }
')
assert_not_contains "#286: postgresql egress no longer opens pgpool port 9999" "${pg_egress}" "port: 9999"
assert_not_contains "#286: postgresql egress does not target the pgpool component" "${pg_egress}" "app.kubernetes.io/component: pgpool"
assert_not_contains "netpol minimal: no pgpool egress when pgpool disabled" "${netpol_minimal}" "app.kubernetes.io/component: pgpool"

# Test: egress derives S3 port from pgbackrest endpoint with explicit port
netpol_pgbackrest=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set networkPolicy.enabled=true \
  --set pgbackrest.s3.endpoint=http://minio.minio.svc.cluster.local:9000 \
  --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "netpol pgbackrest: egress allows S3 port 9000" "${netpol_pgbackrest}" "port: 9000"

# Test: https endpoint without explicit port adds no duplicate 443
netpol_pgbackrest_https=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set networkPolicy.enabled=true \
  --show-only templates/networkpolicy.yaml 2>&1)
https_443_count=$(printf '%s' "${netpol_pgbackrest_https}" | grep -c "port: 443" || true)
assert_eq "netpol pgbackrest: https endpoint adds no duplicate 443" "1" "${https_443_count}"

# Test: http endpoint without explicit port maps to 80
netpol_pgbackrest_http=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set networkPolicy.enabled=true \
  --set pgbackrest.s3.endpoint=http://minio.svc \
  --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "netpol pgbackrest: http endpoint maps to port 80" "${netpol_pgbackrest_http}" "port: 80"

# Test: extraEgress rules render for postgresql and pgpool
netpol_extra=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --set networkPolicy.enabled=true \
  --set 'networkPolicy.postgresql.extraEgress[0].ports[0].port=8080' \
  --set 'networkPolicy.pgpool.extraEgress[0].ports[0].port=8081' \
  --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "netpol extraEgress: postgresql rule rendered" "${netpol_extra}" "port: 8080"
assert_contains "netpol extraEgress: pgpool rule rendered" "${netpol_extra}" "port: 8081"

# #135: the pgpool NetworkPolicy must open the metrics scrape port (9719) when
# pgpool.metrics.enabled, mirroring the scrape annotations the chart emits; else
# the CNI silently drops all pgpool2_exporter scrapes. 9719 only appears in the
# netpol render via this rule (the Deployment is a separate template).
netpol_metrics=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --set networkPolicy.enabled=true --set pgpool.metrics.enabled=true \
  --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "#135: pgpool netpol opens metrics port 9719 when metrics enabled" "${netpol_metrics}" "port: 9719"
netpol_nometrics=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --set networkPolicy.enabled=true --set pgpool.metrics.enabled=false \
  --show-only templates/networkpolicy.yaml 2>&1)
assert_not_contains "#135: pgpool netpol omits 9719 when metrics disabled" "${netpol_nometrics}" "port: 9719"

# #136: extraIngress must render as a full ingress rule (its own from+ports) at
# the rules level so it can open a non-5432 port -- not be spliced into the 5432
# rule's from: list (which rejected rule-shaped input and limited peers to 5432).
# Parse the postgresql policy: a correct splice yields 2 ingress rules, one with
# the extra port; the old from:-nesting yielded a single rule.
# Standalone pins the base ingress-rule count (HA mode adds an agent-metrics rule);
# this test isolates the extraIngress splice shape.
netpol_xi=$(helm template test-pg "${CHART_DIR}" --set networkPolicy.enabled=true \
  --set repmgr.enabled=false --set postgresql.replicaCount=0 \
  --set 'networkPolicy.postgresql.extraIngress[0].from[0].namespaceSelector.matchLabels.name=monitoring' \
  --set 'networkPolicy.postgresql.extraIngress[0].ports[0].port=9116' \
  --show-only templates/networkpolicy.yaml 2>&1)
xi_shape=$(printf '%s' "${netpol_xi}" | python3 -c "
import sys,yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get('kind')=='NetworkPolicy' and d['metadata']['name'].endswith('-postgresql'):
        ing=d['spec']['ingress']
        ports=[p.get('port') for r in ing for p in r.get('ports',[])]
        print('rules=%d has9116=%s' % (len(ing), 9116 in ports)); break
")
assert_contains "#136: postgresql extraIngress renders as its own ingress rule" "${xi_shape}" "rules=2"
assert_contains "#136: postgresql extraIngress can open a non-5432 port" "${xi_shape}" "has9116=True"

# --- PostgreSQL Configuration Tests ---

# Test: helm lint with config values (standalone)
lint_output=$(helm lint "${CHART_DIR}" -f "${SCRIPT_DIR}/values-config.yaml" 2>&1) && lint_rc=0 || lint_rc=$?
assert_eq "helm lint with config values passes" "0" "${lint_rc}"

# Test: helm lint with config+repmgr values
lint_output=$(helm lint "${CHART_DIR}" -f "${SCRIPT_DIR}/values-config-ha.yaml" 2>&1) && lint_rc=0 || lint_rc=$?
assert_eq "helm lint with config+repmgr values passes" "0" "${lint_rc}"

# Render standalone config template
config_standalone=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-config.yaml" 2>&1)

# Config standalone: ConfigMap is created with custom.conf
assert_contains "config standalone: postgresql-config configmap created" "${config_standalone}" "test-pg-postgresql-config"
assert_contains "config standalone: custom.conf present in configmap" "${config_standalone}" "custom.conf"
assert_contains "config standalone: work_mem in configmap" "${config_standalone}" "work_mem = '64MB'"
assert_contains "config standalone: maintenance_work_mem in configmap" "${config_standalone}" "maintenance_work_mem = '128MB'"
assert_contains "config standalone: log_statement in configmap" "${config_standalone}" "log_statement = 'all'"

# Config standalone: setup-config init container present
assert_contains "config standalone: setup-config init container present" "${config_standalone}" "name: setup-config"
assert_contains "config standalone: include_dir in setup-config" "${config_standalone}" "include_dir = '/etc/postgresql/conf.d'"

# Config standalone: volume mount present
assert_contains "config standalone: conf.d volume mount present" "${config_standalone}" "/etc/postgresql/conf.d"

# Config standalone: checksum annotation present
assert_contains "config standalone: checksum annotation present" "${config_standalone}" "checksum/postgresql-config"

# Config standalone: pgHba entries injected in postStart
assert_contains "config standalone: pgHba entry in postStart" "${config_standalone}" "host all all 10.244.0.0/16 md5"

# Config standalone: no 10.0.0.0/8 trust line is injected (security: issue #14)
assert_not_contains "config standalone: no 10.0.0.0/8 trust injection" "${config_standalone}" "10.0.0.0/8 trust"
assert_not_contains "minimal: no 10.0.0.0/8 trust injection" "${minimal}" "10.0.0.0/8 trust"

# Render repmgr config template
config_ha=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-config-ha.yaml" 2>&1)

# Config repmgr: ConfigMap is created
assert_contains "config HA: postgresql-config configmap created" "${config_ha}" "test-pg-postgresql-config"
assert_contains "config HA: work_mem in configmap" "${config_ha}" "work_mem = '64MB'"

# Config repmgr: setup-config init container present
assert_contains "config HA: setup-config init container present" "${config_ha}" "name: setup-config"
assert_contains "config HA: include_dir in setup-config" "${config_ha}" "include_dir = '/etc/postgresql/conf.d'"

# Config repmgr: volume mount present
assert_contains "config HA: conf.d volume mount present" "${config_ha}" "/etc/postgresql/conf.d"

# Config repmgr: checksum annotation present
assert_contains "config HA: checksum annotation present" "${config_ha}" "checksum/postgresql-config"

# Config repmgr: pgHba entries in postStart
assert_contains "config HA: pgHba entry in postStart" "${config_ha}" "host all all 10.244.0.0/16 md5"

# #144: in HA the agent is the single author of pg_hba and receives user entries via
# POSTGRESQL_PGHBA -- asserted in the "#199 + #144" block further down. Standalone uses its own
# --- #298 review: the pgHba insert must actually LAND, not merely be interpolated ---
# The two assertions above (and this line's former claim to cover the insert) only proved the
# entry appears in the rendered postStart script. That is true whether or not the insert can
# fire, and it could not: the old form was
# `sed -i '/host all all all scram-sha-256/i ...'`, and no pg_hba this chart produces has ever
# contained that line -- the entrypoint writes column-aligned rules. So a documented value was a
# silent no-op in standalone mode and the test suite reported it covered.
#
# Behavioural, against the REAL bootstrap pg_hba: extract the awk program from the render and run
# it on the file a standalone pod actually has, then assert the rule landed ABOVE the network
# catch-all (pg_hba is first-match-wins, so below it would never be consulted).
hba_render=$(helm template t "${CHART_DIR}" --set ha.enabled=false --set postgresql.replicaCount=0 \
  --set 'postgresql.pgHba[0]=host all admin 10.1.0.0/16 scram-sha-256' \
  --set 'postgresql.pgHba[1]=host all all 10.1.0.0/16 reject' \
  --show-only templates/statefulset.yaml 2>/dev/null)
# Needles kept free of regex metacharacters on purpose: assert_contains greps, it does not
# match literally, so an anchor pattern containing `^` or `[[:space:]]` can never match its own
# text and the assertion silently inverts. That is the #279/CodeRabbit trap this file already
# carries warnings about, and this assertion walked into it on the first try.
assert_contains "#298: the pgHba insert uses awk, not the unmatchable sed anchor" \
  "${hba_render}" "awk -v insfile="
assert_contains "#298: the insert fires once, at the first non-loopback host rule" \
  "${hba_render}" "done=1"
# The ANCHOR excludes the loopback rules (#298): above `127.0.0.1/32 trust`, a catch-all that
# also matches loopback beats it, and standalone would order the same values differently from
# agent mode.
assert_contains "#298: the anchor skips the IPv4 loopback rule" \
  "${hba_render}" '$4 != "127.0.0.1/32"'
assert_contains "#298: the anchor skips the IPv6 loopback rule" \
  "${hba_render}" '$4 != "::1/128"'
assert_not_contains "#298: the unmatchable sed anchor is gone" \
  "${hba_render}" "host all all all scram-sha-256"
# ONE awk pass for the whole list (#298): a pass per entry re-anchors on the previous insert
# and reverses the list. Exactly one awk invocation, however many entries there are.
assert_eq "#298: one awk pass regardless of how many pgHba entries there are" "1" \
  "$(printf '%s\n' "${hba_render}" | grep -c 'awk -v insfile=')"


_hba_tmp=$(mktemp -d)
sed -n '/cat > "$PGDATA\/pg_hba.conf"/,/^EOF$/p' "${CHART_DIR}/../images/pg-ha/entrypoint.sh" \
  | grep -vE '^cat |^EOF$' > "${_hba_tmp}/pg_hba.conf"
printf '%s\n' 'host all admin 10.1.0.0/16 scram-sha-256' 'host all all 10.1.0.0/16 reject' > "${_hba_tmp}/ins"
awk -v insfile="${_hba_tmp}/ins" '
      !done && $1 ~ /^host(ssl|nossl)?$/ && $4 != "127.0.0.1/32" && $4 != "::1/128" {
        while ((getline l < insfile) > 0) print l
        close(insfile); done=1
      }
      { print }
      END { if (!done) exit 3 }' "${_hba_tmp}/pg_hba.conf" > "${_hba_tmp}/out" \
  && mv "${_hba_tmp}/out" "${_hba_tmp}/pg_hba.conf"
_ins_line=$(grep -n "host all admin 10.1.0.0/16" "${_hba_tmp}/pg_hba.conf" | head -1 | cut -d: -f1)
# ORDER IS PRESERVED: the operator's first entry must stay above the second. Reversal is the
# whole bug -- ["... admin ... scram-sha-256", "... all ... reject"] with the reject on top
# locks the admin role out of a first-match-wins file.
_reject_line=$(grep -n "host all all 10.1.0.0/16 reject" "${_hba_tmp}/pg_hba.conf" | head -1 | cut -d: -f1)
assert_eq "#298: the pgHba entries keep the operator's declared order" "yes" \
  "$([ -n "${_ins_line}" ] && [ -n "${_reject_line}" ] && [ "${_ins_line}" -lt "${_reject_line}" ] && echo yes || echo no)"
_catchall_line=$(grep -n "0.0.0.0/0" "${_hba_tmp}/pg_hba.conf" | head -1 | cut -d: -f1)
assert_eq "#298: the pgHba entry is inserted into the real bootstrap pg_hba" "yes" \
  "$([ -n "${_ins_line}" ] && echo yes || echo no)"
assert_eq "#298: it lands ABOVE the network catch-all (first-match-wins)" "yes" \
  "$([ -n "${_ins_line}" ] && [ -n "${_catchall_line}" ] && [ "${_ins_line}" -lt "${_catchall_line}" ] && echo yes || echo no)"
# ...and the local trust lines stay first, which local psql (the agent, the entrypoint) needs.
_first_local=$(grep -n "^local" "${_hba_tmp}/pg_hba.conf" | head -1 | cut -d: -f1)
assert_eq "#298: the local trust rules stay above the inserted entry" "yes" \
  "$([ -n "${_first_local}" ] && [ "${_first_local}" -lt "${_ins_line}" ] && echo yes || echo no)"
# ...and so do the LOOPBACK host rules (#298). Without this assertion every other check here
# still passes with the operator's rules sitting above `127.0.0.1/32 trust`, so a
# catch-all entry silently outranked loopback and broke in-pod TCP clients (port-forward + psql).
_lo4_line=$(grep -n "127.0.0.1/32" "${_hba_tmp}/pg_hba.conf" | head -1 | cut -d: -f1)
_lo6_line=$(grep -n "::1/128" "${_hba_tmp}/pg_hba.conf" | head -1 | cut -d: -f1)
assert_eq "#298: the loopback host rules stay above the inserted entry" "yes" \
  "$([ -n "${_lo4_line}" ] && [ -n "${_lo6_line}" ] && [ "${_lo4_line}" -lt "${_ins_line}" ] \
     && [ "${_lo6_line}" -lt "${_ins_line}" ] && echo yes || echo no)"
rm -rf "${_hba_tmp}"

# --- #298 review: the insert must keep the declared order ACROSS pod starts, not only within
# one batch. A rule this hook inserted earlier IS a non-loopback host rule sitting above the
# original anchor, so it becomes the anchor -- and a top-up insert (only the entries `grep -qF`
# found missing) then put a rule appended in a later `helm upgrade` ABOVE the ones declared
# before it. pg_hba is first-match-wins, so the newest entry silently outranked every earlier
# one: declaring [trust /16, reject /24] and later appending the reject left the /24 range
# REJECTED, the exact inversion the one-pass design exists to prevent.
#
# Behavioural, and it runs the RENDERED script rather than a copy of its logic (#298 review).
# An earlier version of this test reimplemented the two awk passes inline, which meant editing
# the template could not fail it -- the same "reads as coverage while proving nothing" shape the
# grep-anchoring and helper fixes above were about. Extracting the hook from `helm template` and
# executing it is what actually ties the assertion to what ships.
_hba2=$(mktemp -d)
# The hook block as the chart renders it, made runnable: HBA_FILE comes from the first argument
# instead of a `psql -c "SHOW hba_file"` this test cannot perform.
_hba_hook() {
  local out="$1"; shift
  local sets=() i=0 r
  for r in "$@"; do sets+=(--set "postgresql.pgHba[${i}]=${r}"); i=$((i + 1)); done
  {
    echo 'HBA_FILE="$1"'
    helm template test-pg "${CHART_DIR}" --set ha.enabled=false --set postgresql.replicaCount=0 \
      "${sets[@]}" --show-only templates/statefulset.yaml 2>/dev/null \
      | sed -n '/^ *PGCHART_INS=/,/^ *rm -f "\$PGCHART_INS"/p' | sed 's/^ *//'
  } > "${out}"
  # A silent extraction failure would make every assertion below vacuous -- and the guard has to
  # register a FAILURE, not merely return non-zero (#298 review). It called `bad`, which this
  # suite does not define (helpers.sh has `fail`): bash printed "bad: command not found", the
  # caller's `if _hba_hook && _hba_hook` swallowed the status, FAIL_COUNT stayed 0 and every
  # assertion below was skipped with the suite still reporting green -- exactly the vacuous shape
  # this guard was added to prevent. Same for a syntax error in the extracted block: `bash -n`'s
  # bare status was the function's return value, so that too skipped silently.
  if ! grep -q 'pgchart.ins' "${out}"; then
    fail "#298: could not extract the rendered pgHba hook" "the assertions below would prove nothing"
    return 1
  fi
  if ! bash -n "${out}"; then
    fail "#298: the extracted pgHba hook is not valid bash" "the assertions below would prove nothing"
    return 1
  fi
}
sed -n '/cat > "$PGDATA\/pg_hba.conf"/,/^EOF$/p' "${CHART_DIR}/../images/pg-ha/entrypoint.sh" \
  | grep -vE '^cat |^EOF$|^[[:space:]]*cat ' > "${_hba2}/pg_hba.conf"
if _hba_hook "${_hba2}/hook1.sh" 'host all all 10.1.0.0/16 trust' \
   && _hba_hook "${_hba2}/hook2.sh" 'host all all 10.1.0.0/16 trust' 'host all all 10.1.0.0/24 reject'; then
  bash "${_hba2}/hook1.sh" "${_hba2}/pg_hba.conf"
  _hba_snap=$(cat "${_hba2}/pg_hba.conf")
  # A restart with an unchanged list must be a no-op -- not "insert nothing", but "produce the
  # same file": that is what makes re-emitting the whole block safe to do on every start.
  bash "${_hba2}/hook1.sh" "${_hba2}/pg_hba.conf"
  assert_eq "#298: re-running the pgHba insert with an unchanged list is idempotent" "yes" \
    "$([ "${_hba_snap}" = "$(cat "${_hba2}/pg_hba.conf")" ] && echo yes || echo no)"
  # Now the upgrade: the operator APPENDS a second rule after the first.
  bash "${_hba2}/hook2.sh" "${_hba2}/pg_hba.conf"
  _up_trust=$(grep -n "10.1.0.0/16 trust" "${_hba2}/pg_hba.conf" | head -1 | cut -d: -f1)
  _up_reject=$(grep -n "10.1.0.0/24 reject" "${_hba2}/pg_hba.conf" | head -1 | cut -d: -f1)
  assert_eq "#298: a rule appended in a later upgrade stays BELOW the earlier ones" "yes" \
    "$([ -n "${_up_trust}" ] && [ -n "${_up_reject}" ] && [ "${_up_trust}" -lt "${_up_reject}" ] && echo yes || echo no)"
  # ...and exactly once each: the strip pass must remove the previous copy, not leave a duplicate.
  assert_eq "#298: the re-emitted block carries no duplicate of the earlier rule" "1" \
    "$(grep -c "10.1.0.0/16 trust" "${_hba2}/pg_hba.conf")"
  # ...still above the network catch-all, which the strip pass must not have moved.
  _up_catchall=$(grep -n "0.0.0.0/0" "${_hba2}/pg_hba.conf" | head -1 | cut -d: -f1)
  assert_eq "#298: the re-emitted block is still above the network catch-all" "yes" \
    "$([ -n "${_up_catchall}" ] && [ "${_up_reject}" -lt "${_up_catchall}" ] && echo yes || echo no)"
fi
# ...and a declared rule that COLLIDES with the file's only non-loopback host rule must not
# delete the anchor (#298 review). Standalone runs the OFFICIAL postgres image, whose
# docker-entrypoint appends `host all all all <method>` single-spaced -- the same shape an
# operator writes -- so a strip pass that ran before the anchor was chosen removed it, the
# insert then found nothing to anchor on, and NOT ONE of the entries was applied. The single
# pass must land the whole list where the colliding rule was, still exactly once, and stay
# idempotent across a restart.
printf '%s\n' \
  'local   all             all                                     trust' \
  'host    all             all             127.0.0.1/32            scram-sha-256' \
  'host    all             all             ::1/128                 scram-sha-256' \
  'host all all all scram-sha-256' > "${_hba2}/pg_hba_official.conf"
if _hba_hook "${_hba2}/hook3.sh" 'host all all 10.1.0.0/16 trust' 'host all all all scram-sha-256'; then
  bash "${_hba2}/hook3.sh" "${_hba2}/pg_hba_official.conf" 2>/dev/null
  assert_eq "#298: a declared rule colliding with the anchor still applies the whole list" "1" \
    "$(grep -c "10.1.0.0/16 trust" "${_hba2}/pg_hba_official.conf")"
  assert_eq "#298: ...and the colliding rule is not duplicated" "1" \
    "$(grep -c "^host all all all scram-sha-256$" "${_hba2}/pg_hba_official.conf")"
  _coll_trust=$(grep -n "10.1.0.0/16 trust" "${_hba2}/pg_hba_official.conf" | head -1 | cut -d: -f1)
  _coll_all=$(grep -n "^host all all all scram-sha-256$" "${_hba2}/pg_hba_official.conf" | head -1 | cut -d: -f1)
  assert_eq "#298: ...in the declared order, above the catch-all" "yes" \
    "$([ -n "${_coll_trust}" ] && [ -n "${_coll_all}" ] && [ "${_coll_trust}" -lt "${_coll_all}" ] && echo yes || echo no)"
  _coll_snap=$(cat "${_hba2}/pg_hba_official.conf")
  bash "${_hba2}/hook3.sh" "${_hba2}/pg_hba_official.conf" 2>/dev/null
  assert_eq "#298: ...and the collision case is idempotent too" "yes" \
    "$([ "${_coll_snap}" = "$(cat "${_hba2}/pg_hba_official.conf")" ] && echo yes || echo no)"
fi
rm -rf "${_hba2}"

# The render must no longer top up with `grep -qF` (that filter is what made the top-up
# order-dependent), and the strip must happen in the SAME awk pass as the insert -- a separate
# pre-pass could delete the anchor itself (#298 review).
assert_not_contains "#298: the pgHba insert no longer tops up only the missing entries" \
  "${hba_render}" 'grep -qF'
assert_contains "#298: the pgHba insert strips the previously-inserted copies" \
  "${hba_render}" "NR==FNR"
assert_not_contains "#298: ...in the same awk pass, not a pre-pass that can drop the anchor" \
  "${hba_render}" "pgchart.base"

# postStart sed insert, covered by the "config standalone: pgHba entry in postStart" case.

# The standalone postStart hook provisions the managed roles with the SAME DO block the agent
# runs in HA mode (#372): pg.managedRoleDO in _helpers.tpl is byte-identical to managedRoleDO in
# images/pg-ha/agent/internal/pg/roles.go (the image and the chart cannot share one file). The
# whole block is compared, indentation stripped, in both directions -- not a list of needles --
# so nothing inside it can drift: a new privilege, a new guard, a changed message.
roles_go="$(cd "${SCRIPT_DIR}/../.." && pwd)/images/pg-ha/agent/internal/pg/roles.go"
standalone_hook=$(helm template test-pg "${CHART_DIR}" --set ha.enabled=false --set postgresql.replicaCount=0 \
  --show-only templates/statefulset.yaml 2>&1)
# do_block <text> -> the first `DO $$` ... `$$;` block, leading whitespace stripped.
# In roles.go the block is a Go raw string: the `const ... = \`` prefix and the closing backtick
# are stripped first so the same extraction reads both texts.
do_block() { sed -e 's/^const managedRoleDO = `//' -e 's/`$//' -e 's/^[[:space:]]*//' | sed -n '/^DO \$\$$/,/^\$\$;$/p' | sed -n '1,/^\$\$;$/p'; }
agent_do=$(do_block < "${roles_go}")
hook_do=$(do_block <<< "${standalone_hook}")
assert_gt "managed roles: roles.go has a DO block to compare" "$(grep -c . <<< "${agent_do}")" "20"
assert_eq "managed roles (#372): the standalone hook runs byte-for-byte the agent's DO block" "${agent_do}" "${hook_do}"
assert_eq "managed roles (#372): the hook includes the block once per role (2)" "2" "$(grep -c "v_marker TEXT := 'managed by the pg chart';" <<< "${standalone_hook}")"
assert_eq "managed roles (#372): roles.go holds the block once" "1" "$(grep -c "v_marker TEXT := 'managed by the pg chart';" "${roles_go}")"
# The format('...') statement set is a cheaper second signal of the same invariant.
agent_formats=$(grep -o "format('[^']*'" "${roles_go}" | sort -u)
hook_formats=$(grep -o "format('[^']*'" <<< "${standalone_hook}" | sort -u)
assert_eq "managed roles: the standalone hook runs exactly the agent's role statements" "${agent_formats}" "${hook_formats}"
# #369: no SET carries a secret in either copy -- pgaudit logs a SET verbatim under misc, misc_set
# and all -- and the password appears only in a top-level ALTER ROLE after the block, which
# pgaudit redacts in every class. One such statement per role.
assert_eq "managed roles (#369): roles.go hoists no secret into a session GUC" "0" "$(grep -cE "^SET myvars\.[a-z_]*(secret|pw|pass)" "${roles_go}" || true)"
assert_eq "managed roles (#369): the hook hoists no secret into a session GUC" "0" "$(grep -cE "^[[:space:]]*SET myvars\.[a-z_]*(secret|pw|pass)" <<< "${standalone_hook}" || true)"
assert_not_contains "managed roles (#369): the shared DO block carries no password" "${agent_do}" "PASSWORD"
assert_eq "managed roles (#369): roles.go sets the password with one top-level ALTER ROLE" "1" "$(grep -c "^ALTER ROLE :\"r\" WITH PASSWORD :'role_secret';" "${roles_go}")"
assert_eq "managed roles (#369): the hook sets each password with one top-level ALTER ROLE" "2" "$(grep -cE "^[[:space:]]*ALTER ROLE :\"r_(app|check)\" WITH PASSWORD :'(app|check)_pw';" <<< "${standalone_hook}")"
hook_sql=$(sed -n "/<<'SQL'$/,/^[[:space:]]*SQL$/p" <<< "${standalone_hook}")
assert_eq "managed roles (#369): the hook lowers statement logging before any password travels" "1" "$(awk '/SET log_statement = .none./{l=NR} /WITH PASSWORD :/{if(!l||NR<l) bad=1} END{print bad?0:1}' <<< "${hook_sql}")"
# The agent's md5->scram rehash (#298) is held to the same rule.
rehash_go="$(cd "${SCRIPT_DIR}/../.." && pwd)/images/pg-ha/agent/internal/pg/rehash.go"
assert_eq "rehash (#369): rehash.go hoists no secret into a session GUC" "0" "$(grep -cE "^SET myvars\." "${rehash_go}" || true)"
assert_contains "rehash (#369): the verifier travels in one top-level ALTER USER" "$(cat "${rehash_go}")" "ALTER USER :\"u\" WITH PASSWORD :'tgt_secret';"

# reserved_connections needs a PostgreSQL restart, so it is pgpool.reservedConnections, not a
# function of pgpool.replicaCount: scaling pgpool within it must not change the PostgreSQL
# pods' config checksum (and so must not roll the database).
cks_pgpool1=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set pgpool.replicaCount=1 --show-only templates/statefulset.yaml 2>&1 | grep "checksum/postgresql-config")
cks_pgpool2=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set pgpool.replicaCount=2 --show-only templates/statefulset.yaml 2>&1 | grep "checksum/postgresql-config")
assert_contains "reserves: pgpool.replicaCount=2 renders within the default reserve (#368)" "${cks_pgpool2}" "checksum/postgresql-config"
assert_eq "reserves: scaling pgpool 1 -> 2 leaves the PostgreSQL config checksum unchanged" "${cks_pgpool1}" "${cks_pgpool2}"
# #368: the minimum counts the pod a rollout surges (maxSurge 1, maxUnavailable 0), so the
# default 7 covers 2 pgpool replicas, not 3.
assert_contains "#368: the reserve minimum counts the rollout surge pod" "$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set pgpool.replicaCount=3 2>&1)" "needs at least 9 (4 pods during a rollout"
assert_contains "#368: the surge count rests on the pgpool Deployment rolling with maxSurge 1" "$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --show-only templates/pgpool-deployment.yaml 2>&1)" "maxSurge: 1"
# #373: the same for the database itself. superuser_reserved_connections used to be derived from
# the node count, so adding a standby rolled every pod, the primary included.
cks_rc1=$(helm template test-pg "${CHART_DIR}" --set postgresql.replicaCount=1 --show-only templates/statefulset.yaml 2>&1 | grep "checksum/postgresql-config")
cks_rc4=$(helm template test-pg "${CHART_DIR}" --set postgresql.replicaCount=4 --show-only templates/statefulset.yaml 2>&1 | grep "checksum/postgresql-config")
assert_eq "#373: scaling postgresql.replicaCount 1 -> 4 leaves the PostgreSQL config checksum unchanged" "${cks_rc1}" "${cks_rc4}"
# ... and more than the checksum: NOTHING in the pod template may depend on replicaCount, or the
# StatefulSet controller creates a new revision and rolls every pod. Only `replicas:` and the
# Role's per-ordinal resourceNames legitimately differ, and the Role is not in the pod template.
sts_rc1=$(helm template test-pg "${CHART_DIR}" --set postgresql.replicaCount=1 --show-only templates/statefulset.yaml 2>&1 | grep -v '^  replicas: ')
sts_rc4=$(helm template test-pg "${CHART_DIR}" --set postgresql.replicaCount=4 --show-only templates/statefulset.yaml 2>&1 | grep -v '^  replicas: ')
assert_eq "#373: scaling postgresql.replicaCount 1 -> 4 leaves the StatefulSet byte-identical apart from replicas (no roll)" "${sts_rc1}" "${sts_rc4}"
assert_contains "#373: ... because the superuser reserve is a value, not the node count" "$(helm template test-pg "${CHART_DIR}" --set postgresql.replicaCount=4 --show-only templates/postgresql-configmap.yaml 2>&1)" "superuser_reserved_connections = 8"
rc5=$(helm template test-pg "${CHART_DIR}" --set postgresql.replicaCount=5 2>&1 || true)
assert_contains "#373: a cluster the reserve cannot cover fails the render naming the knob" "${rc5}" "ha.superuserReservedConnections is 8, but postgresql.replicaCount=5"
rc5_ok=0; helm template test-pg "${CHART_DIR}" --set postgresql.replicaCount=5 --set ha.superuserReservedConnections=9 >/dev/null 2>&1 || rc5_ok=$?
assert_eq "#373: ... and renders once raised" "0" "${rc5_ok}"

# Test: with no postgresql.configuration the ConfigMap still renders and is wired in, since it
# carries reserved-connections.conf. The include_dir strip that #107 needed when conf.d could
# disappear is gone with that possibility: setup-config only ever appends.
no_config=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-minimal.yaml" 2>&1)
assert_contains "no config: postgresql-config configmap renders (connection reserves)" "${no_config}" "reserved-connections.conf"
assert_contains "no config: setup-config init container still present" "${no_config}" "name: setup-config"
assert_not_contains "no config: setup-config never strips include_dir" "${no_config}" 'grep -v "include_dir'
assert_contains "no config: setup-config appends include_dir" "${no_config}" 'echo "include_dir'
assert_contains "no config: checksum annotation" "${no_config}" "checksum/postgresql-config"
assert_contains "no config: conf.d volume mount" "${no_config}" "mountPath: /etc/postgresql/conf.d"

no_config_ha=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-repmgr.yaml" 2>&1)
assert_contains "no config HA: postgresql-config configmap renders (connection reserves)" "${no_config_ha}" "reserved-connections.conf"
assert_not_contains "no config HA: setup-config never strips include_dir" "${no_config_ha}" 'grep -v "include_dir'

# Test: enabled render appends and never strips
assert_not_contains "config standalone: no include_dir strip when enabled" "${config_standalone}" 'grep -v "include_dir'

# The chart's own pgbackrest archive_command line is sighup-level, and the pg-ha agent reloads
# postgres when the mounted conf.d changes, so that line is kept out of checksum/postgresql-config:
# a template edit to it must not roll the pods. A roll terminates the primary, and a primary whose
# archiving has stalled loses its unarchived backlog when a standby (which marks streamed segments
# .done) promotes in its place. Edits the line in a copy of the chart and compares the whole
# StatefulSet render. archive_mode, other conf.d settings and a user archive_command in custom.conf
# (standalone runs no agent) still roll.
arch_pgbr=(--set ha.image.tag=2.8.0-pg18 --set pgbackrest.enabled=true --set pgbackrest.s3.endpoint=https://s --set pgbackrest.s3.bucket=b --set pgbackrest.existingSecret.name=sec)
arch_chart=$(mktemp -d)
cp -R "${CHART_DIR}/." "${arch_chart}/"
sed -i.bak "/^archive_command = /s|archive-push %p|archive-push %p --log-level-console=warn|" "${arch_chart}/templates/_postgresql-config.tpl"
arch_cm_old=$(helm template test-pg "${CHART_DIR}" "${arch_pgbr[@]}" --show-only templates/postgresql-configmap.yaml 2>&1)
arch_cm_new=$(helm template test-pg "${arch_chart}" "${arch_pgbr[@]}" --show-only templates/postgresql-configmap.yaml 2>&1)
assert_not_eq "archive reload: the copied chart really renders a different archive_command" "${arch_cm_old}" "${arch_cm_new}"
arch_sts_old=$(helm template test-pg "${CHART_DIR}" "${arch_pgbr[@]}" --show-only templates/statefulset.yaml 2>&1)
arch_sts_new=$(helm template test-pg "${arch_chart}" "${arch_pgbr[@]}" --show-only templates/statefulset.yaml 2>&1)
assert_contains "archive reload: StatefulSet renders" "${arch_sts_old}" "checksum/postgresql-config"
assert_contains "archive reload: the agent gets its pod revision to gate the reload on the roll" "${arch_sts_old}" "controller-revision-hash"
assert_eq "archive reload: editing the chart's archive_command leaves the StatefulSet byte-identical (no roll)" "${arch_sts_old}" "${arch_sts_new}"
sed -i.bak 's/^version: .*/version: 99.0.0/' "${arch_chart}/Chart.yaml"
arch_sts_ver=$(helm template test-pg "${arch_chart}" "${arch_pgbr[@]}" --show-only templates/statefulset.yaml 2>&1)
assert_contains "archive reload: ... the copy really carries the new chart version" "${arch_sts_ver}" "helm.sh/chart: pg-99.0.0"
assert_eq "archive reload: ... and a chart release with nothing else changed leaves the pod template identical (checksums hash data, not the version label)" "$(printf '%s\n' "${arch_sts_old}" | sed -n '/^  template:/,$p')" "$(printf '%s\n' "${arch_sts_ver}" | sed -n '/^  template:/,$p')"
arch_old_img=(--set ha.image.tag=2.7.0-pg18 "${arch_pgbr[@]:2}")
arch_old_a=$(helm template test-pg "${CHART_DIR}" "${arch_old_img[@]}" --show-only templates/statefulset.yaml 2>&1 | grep "checksum/postgresql-config")
arch_old_b=$(helm template test-pg "${arch_chart}" "${arch_old_img[@]}" --show-only templates/statefulset.yaml 2>&1 | grep "checksum/postgresql-config")
assert_not_eq "archive reload: an image before 2.8.0 (no conf.d reload) still rolls on an archive_command edit" "${arch_old_a}" "${arch_old_b}"
rm -rf "${arch_chart}"
arch_cks() { grep "checksum/postgresql-config" | awk '{print $2}'; }
arch_on=$(printf '%s\n' "${arch_sts_old}" | arch_cks)
arch_off=$(helm template test-pg "${CHART_DIR}" --show-only templates/statefulset.yaml 2>&1 | arch_cks)
assert_not_eq "archive reload: turning archive_mode on still rolls the pods" "${arch_off}" "${arch_on}"
arch_cfg=$(helm template test-pg "${CHART_DIR}" "${arch_pgbr[@]}" --set postgresql.configuration.work_mem=64MB --show-only templates/statefulset.yaml 2>&1 | arch_cks)
assert_not_eq "archive reload: other conf.d changes still roll the pods" "${arch_on}" "${arch_cfg}"
arch_sa=(--set ha.enabled=false --set postgresql.replicaCount=0 --set-string postgresql.configuration.archive_mode=on)
arch_sa_a=$(helm template test-pg "${CHART_DIR}" "${arch_sa[@]}" --set-string "postgresql.configuration.archive_command=cp %p /x/a" --show-only templates/statefulset.yaml 2>&1 | arch_cks)
arch_sa_b=$(helm template test-pg "${CHART_DIR}" "${arch_sa[@]}" --set-string "postgresql.configuration.archive_command=cp %p /x/b" --show-only templates/statefulset.yaml 2>&1 | arch_cks)
assert_not_eq "archive reload: standalone: a user archive_command change still rolls (no agent to reload)" "${arch_sa_a}" "${arch_sa_b}"

# Test: checksum changes when configuration changes
config_v1=$(helm template test-pg "${CHART_DIR}" \
  --set 'postgresql.configuration.work_mem=32MB' \
  --show-only templates/statefulset.yaml 2>&1)
config_v2=$(helm template test-pg "${CHART_DIR}" \
  --set 'postgresql.configuration.work_mem=64MB' \
  --show-only templates/statefulset.yaml 2>&1)
checksum_v1=$(echo "${config_v1}" | grep "checksum/postgresql-config" | awk '{print $2}')
checksum_v2=$(echo "${config_v2}" | grep "checksum/postgresql-config" | awk '{print $2}')
if [[ -n "${checksum_v1}" && -n "${checksum_v2}" && "${checksum_v1}" != "${checksum_v2}" ]]; then
  pass "config checksum changes when configuration changes"
else
  fail "config checksum changes when configuration changes" "v1='${checksum_v1}' v2='${checksum_v2}'"
fi

# --- postStart additionalCommands Tests ---

# Test: repmgr + additionalCommands renders primary discovery logic
repmgr_addcmd=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-repmgr.yaml" \
  --set 'postgresql.lifecycle.postStart.additionalCommands=echo test-command' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "repmgr additionalCommands: discovers primary via pg_is_in_recovery" "${repmgr_addcmd}" "pg_is_in_recovery"
assert_contains "repmgr additionalCommands: sets PGHOST to primary" "${repmgr_addcmd}" "PGHOST"
assert_contains "repmgr additionalCommands: scans headless service pods" "${repmgr_addcmd}" "headless"
assert_contains "repmgr additionalCommands: renders the command" "${repmgr_addcmd}" "test-command"

# #127: the discovery psql and the user commands connect over TCP to a remote
# pod; the image's pg_hba requires md5/scram for every non-loopback connection,
# so PGPASSWORD must be exported or both fail auth and silently no-op. PGHOST
# must be exported as its own statement -- a bare `PGHOST=... <cmd>` prefix is
# split onto its own line by nindent, so the child psql never sees it and runs
# against the local socket of whatever pod fired the hook.
assert_contains "repmgr additionalCommands: exports PGPASSWORD for TCP auth (#127)" "${repmgr_addcmd}" 'export PGPASSWORD="\$POSTGRES_PASSWORD"'
assert_contains "repmgr additionalCommands: exports PGHOST as its own statement (#127)" "${repmgr_addcmd}" 'export PGHOST="\$PRIMARY_HOST"'
# the PGHOST export must precede the user command (else it runs locally)
pghost_ln=$(printf '%s\n' "${repmgr_addcmd}" | grep -n 'export PGHOST="\$PRIMARY_HOST"' | awk -F: 'NR==1{print $1}') || pghost_ln=""
usercmd_ln=$(printf '%s\n' "${repmgr_addcmd}" | grep -n 'echo test-command' | awk -F: 'NR==1{print $1}') || usercmd_ln=""
if [ -n "${pghost_ln}" ] && [ -n "${usercmd_ln}" ] && [ "${pghost_ln}" -lt "${usercmd_ln}" ]; then ord127=ok; else ord127="pghost=${pghost_ln:-none} usercmd=${usercmd_ln:-none}"; fi
assert_eq "repmgr additionalCommands: PGHOST export precedes user command (#127)" "ok" "${ord127}"

# Test: standalone + additionalCommands runs directly without primary discovery
standalone_addcmd=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-minimal.yaml" \
  --set 'postgresql.lifecycle.postStart.additionalCommands=echo test-command' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "standalone additionalCommands: renders the command" "${standalone_addcmd}" "test-command"
assert_not_contains "standalone additionalCommands: no primary discovery" "${standalone_addcmd}" "pg_is_in_recovery"

# Test: repmgr without additionalCommands does not render primary discovery
repmgr_no_addcmd=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-repmgr.yaml" \
  --show-only templates/statefulset.yaml 2>&1)
# Extract exactly the postStart block: from `postStart:` until the next key at the same
# or shallower indentation. The old `/postStart:/,/preStop:|resources:/` range broke when
# #286 removed the preStop hook -- it then ran on into the readinessProbe, which legitimately
# calls pg_is_in_recovery, and the "no primary discovery" assertion failed on the probe.
repmgr_no_addcmd_poststart=$(echo "${repmgr_no_addcmd}" | awk '
  /postStart:/ && !f { f=1; ind=match($0, /[^ ]/); print; next }
  f { if (match($0, /[^ ]/) <= ind && $0 ~ /[^ ]/) exit; print }
')
assert_not_contains "repmgr no additionalCommands: no primary discovery in postStart" "${repmgr_no_addcmd_poststart:-empty}" "pg_is_in_recovery"
assert_not_contains "repmgr no additionalCommands: no PGHOST in postStart" "${repmgr_no_addcmd_poststart:-empty}" "PGHOST"

# --- #370 / #358: the standalone hook waits the startup-probe budget, on the wall clock, and
# says what it did. A fixed 300 iterations killed a node whose crash recovery took longer; a
# silent exit 0 (pre-#365) left the operator's pg_hba rules unapplied with no trace.
assert_contains "#370: default standalone budget is the startup-probe budget" "${standalone_hook}" "hook_budget=1800"
assert_not_contains "#370: the 300-iteration counter is gone" "${standalone_hook}" "seq 1 300"
assert_contains_literal "#370: the wall clock ends the wait, not an iteration count" "${standalone_hook}" 'if [ "$SECONDS" -ge "$hook_budget" ]; then'
assert_contains "#370: progress names crash recovery (pg_isready=1)" "${standalone_hook}" "starting up or in crash recovery"
assert_contains "#370: progress names not-listening (pg_isready=2)" "${standalone_hook}" "nothing listening on 127.0.0.1"
assert_contains "#370: the accepting-but-no-session state names both causes (interrupted first boot, local pg_hba rule)" "${standalone_hook}" "database not created yet -- an interrupted first boot -- or a local pg_hba rule rejects it"
assert_contains "#370: the failure names the knob to raise" "${standalone_hook}" "Raise postgresql.startupProbe.failureThreshold"
assert_contains_literal "#370: the success line names the wait and what was applied" "${standalone_hook}" 'real server up on 127.0.0.1 after ${waited}s; applied: $applied'
assert_contains "#370: messages reach the container log through PID 1's stderr" "${standalone_hook}" "/proc/1/fd/2"
assert_contains "#370: a failed reload is loud" "${standalone_hook}" "pg_reload_conf() did not succeed"
assert_contains_literal "#370: ... and not fatal (its result is captured, not exited on)" "${standalone_hook}" 'reload=$(psql'
sa_b600=$(helm template test-pg "${CHART_DIR}" --set ha.enabled=false --set postgresql.replicaCount=0 --set postgresql.startupProbe.periodSeconds=10 --set postgresql.startupProbe.failureThreshold=60 --show-only templates/statefulset.yaml 2>&1)
assert_contains "#370: periodSeconds x failureThreshold is the budget" "${sa_b600}" "hook_budget=600"
sa_floor=$(helm template test-pg "${CHART_DIR}" --set ha.enabled=false --set postgresql.replicaCount=0 --set postgresql.startupProbe.periodSeconds=5 --set postgresql.startupProbe.failureThreshold=30 --show-only templates/statefulset.yaml 2>&1)
assert_contains "#370: the budget never drops under 300s (a first boot must be able to finish)" "${sa_floor}" "hook_budget=300"
sa_nosp=$(helm template test-pg "${CHART_DIR}" --set ha.enabled=false --set postgresql.replicaCount=0 --set postgresql.startupProbe.enabled=false --show-only templates/statefulset.yaml 2>&1)
assert_contains "#370: no startup probe -> the default 1800s budget" "${sa_nosp}" "hook_budget=1800"
assert_not_contains "#370: ... with no startup probe rendered in that case" "${sa_nosp}" "startupProbe:"
assert_contains "#370: with the probe disabled the failure names the real remedy, not a knob that is not consulted" "${sa_nosp}" "Enable postgresql.startupProbe and raise its failureThreshold"
assert_not_contains "#370: ... and the enabled-probe hint is not shown" "${sa_nosp}" "were not applied. Raise postgresql.startupProbe.failureThreshold"
assert_contains_literal "#370: the reload reply is read without a psqlrc in the way" "${standalone_hook}" 'reload=$(psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-psqlrc -q -tAc "SELECT pg_reload_conf()"'
assert_contains "#370: the agent-mode hook keeps its own best-effort wait" "${repmgr_no_addcmd_poststart:-empty}" "for i in {1..90}; do"
assert_not_contains "#370: the agent-mode hook carries no standalone budget" "${repmgr_no_addcmd_poststart:-empty}" "hook_budget"

# --- Graceful Shutdown Tests ---

# #286: the HA arm renders NO preStop hook. The agent is PID 1 and owns SIGTERM
# (release the Lease, then stop its postgres child); a preStop `pg_ctl stop` would race
# the supervisor and stop postgres before the Lease was released, so no preStop is rendered.
assert_not_contains "#286: HA renders no preStop hook" "${repmgr_no_addcmd}" "preStop:"
assert_contains "repmgr: terminationGracePeriodSeconds present" "${repmgr_no_addcmd}" "terminationGracePeriodSeconds: 120"

# A hook must never promote out-of-band: a raw pg_promote() bypasses the agent's
# lease/timeline election and strands the cluster on stale state (#102).
assert_not_contains "repmgr: no out-of-band pg_promote" "${repmgr_no_addcmd}" "pg_promote"
assert_not_contains "repmgr: nothing targets a standby on shutdown" "${repmgr_no_addcmd}" "STANDBY_HOST"

# Test: repmgr with configuration still renders postStart
repmgr_config=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-config-ha.yaml" \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "repmgr+config: postStart hook present" "${repmgr_config}" "postStart:"

# Test: custom terminationGracePeriodSeconds
repmgr_custom_tgp=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-repmgr.yaml" \
  --set repmgr.terminationGracePeriodSeconds=300 \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "repmgr: custom terminationGracePeriodSeconds" "${repmgr_custom_tgp}" "terminationGracePeriodSeconds: 300"

# #286: the repmgrd and service-updater containers, and the service-updater ConfigMap
# that carried their script, are all gone. The behaviour that script implemented lives in
# the agent and is asserted where the code now is:
#   - split-brain handling / fencing  -> internal/reconcile (Go tests)
#   - ghost repmgr.nodes cleanup (#139) -> cmd/agent ghostNodeIDs + the scaledown suite
#   - stale-primary selector (#124), LSN/timeline ordering (#131, #168), split-brain
#     re-assert (#169), durable marker (#125) -> internal/pg + internal/k8s (Go tests)
assert_not_contains "#286: no repmgrd container" "${repmgr_no_addcmd}" "name: repmgrd"
assert_not_contains "#286: no service-updater container" "${repmgr_no_addcmd}" "name: service-updater"
assert_not_contains "#286: no service-updater heartbeat file" "${repmgr_no_addcmd}" "service-updater-alive"
assert_not_contains "#286: no split-brain shell handler" "${repmgr}" "handle_split_brain"
assert_not_contains "#286: no shell ghost-node cleanup" "${repmgr}" "cleanup_ghost_nodes"

# SPLIT_BRAIN_ACTION belongs to the removed ha.splitBrainDetection key: nothing reads it, and
# the agent's demote-on-lease-loss is unconditional (#286).
assert_not_contains "no SPLIT_BRAIN_ACTION env var (removed with ha.splitBrainDetection)" "${repmgr_no_addcmd}" "SPLIT_BRAIN_ACTION"

# Test: split-brain handling not present when repmgr disabled
assert_not_contains "minimal: no split-brain handling" "${minimal}" "handle_split_brain"

# --- Durable primary marker (#125) ---
# The highest-timeline primary is recorded in a ConfigMap so a node booting first can
# tell it is stale even when the real primary is not up yet. The read/write of that
# marker moved into the agent with #286 (internal/k8s/marker.go, covered by Go tests);
# what the chart still owns is propagating the marker's NAME to the containers.
sts_repmgr=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-repmgr.yaml" \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#125: PRIMARY_MARKER env propagated" "${sts_repmgr}" "name: PRIMARY_MARKER"
assert_contains "#125: marker name is <fullname>-primary" "${sts_repmgr}" "test-pg-primary"
# #170: the entrypoint stale-primary guard (postgresql container) reads the
# marker to gate its empty-data settle, so the marker env must reach the
# postgresql container itself.
pg_cont=$(printf '%s\n' "${sts_repmgr}" | awk '/^        - name: postgresql$/{f=1; next} f && /^        - name: /{exit} f{print}')
assert_contains "#170: postgresql container gets PRIMARY_MARKER (guard reads marker)" "${pg_cont}" "name: PRIMARY_MARKER"
assert_contains "#170: postgresql container gets NAMESPACE" "${pg_cont}" "name: NAMESPACE"

# --- #172: startupProbe absorbs the stale-primary guard's startup latency ---
# The guard runs before postgres opens (up to ~147s with the REPMGR_NODE_COUNT
# fallback) plus crash-recovery WAL replay, which can exceed the ~130s liveness
# budget and crash-loop the pod. A startupProbe suspends liveness/readiness until
# the first success, so a slow start is not killed mid-guard.
assert_contains "#172: postgresql container has a startupProbe" "${pg_cont}" "startupProbe:"
startup_block=$(printf '%s\n' "${pg_cont}" | awk '/startupProbe:/{f=1; next} f && /Probe:/{exit} f{print}')
assert_contains "#172: startupProbe probes pg_isready" "${startup_block}" "pg_isready"
assert_contains "#350: startupProbe asks loopback TCP, which the bootstrap's transient postmaster never opens" "${startup_block}" 'pg_isready -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
# the startup budget (periodSeconds x failureThreshold) must comfortably cover
# the worst-case guard latency plus crash recovery
startup_period=$(printf '%s\n' "${startup_block}" | awk '/periodSeconds:/{print $2; exit}')
startup_threshold=$(printf '%s\n' "${startup_block}" | awk '/failureThreshold:/{print $2; exit}')
startup_budget=$(( ${startup_period:-0} * ${startup_threshold:-0} ))
[ "$startup_budget" -ge 300 ] && budget172=ok || budget172="budget=${startup_budget}s (period=${startup_period:-?} threshold=${startup_threshold:-?})"
assert_eq "#172: startup budget covers guard + crash-recovery worst case (>=300s)" "ok" "${budget172}"
# gated on enabled: disabling removes the startupProbe but keeps liveness
startup_off=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-repmgr.yaml" \
  --set postgresql.startupProbe.enabled=false --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "#172: startupProbe omitted when disabled" "${startup_off}" "startupProbe:"
assert_contains "#172: livenessProbe still present when startupProbe disabled" "${startup_off}" "livenessProbe:"

# #176/#286: the HA render pins Parallel -- all pods are present at a cold boot so the
# lease winner compares timelines across the complete candidate set. OrderedReady now
# renders only for standalone. Pinned so a silent flip fails the suite.
assert_contains "#286: HA statefulset pins podManagementPolicy Parallel" "${sts_repmgr}" "podManagementPolicy: Parallel"
sts_standalone_pmp=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false --set postgresql.replicaCount=0 \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#286: standalone statefulset keeps OrderedReady" "${sts_standalone_pmp}" "podManagementPolicy: OrderedReady"

# --- agent HA arm ---
# The lease-based Go agent is the only failover path since #286.
agent_sts=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --show-only templates/statefulset.yaml 2>&1)
# #176: HA uses podManagementPolicy Parallel (complete-candidate survivor selection at
# cold boot); only standalone renders OrderedReady (asserted above).
assert_contains "agent #176: podManagementPolicy Parallel" "${agent_sts}" "podManagementPolicy: Parallel"
assert_not_contains "agent #176: HA is never OrderedReady" "${agent_sts}" "podManagementPolicy: OrderedReady"
# postgresql container runs the entrypoint 'agent' arm
assert_contains "agent: postgresql runs the agent arm" "${agent_sts}" '"/usr/local/bin/entrypoint.sh", "agent"'
# repmgrd + service-updater sidecars are gone
assert_not_contains "agent: no repmgrd sidecar" "${agent_sts}" "name: repmgrd"
assert_not_contains "agent: no service-updater sidecar" "${agent_sts}" "name: service-updater"
# shareProcessNamespace dropped (the agent is PID 1 in the postgresql container)
assert_not_contains "agent: no shareProcessNamespace" "${agent_sts}" "shareProcessNamespace"
# agent env + metrics port + liveness wiring (scoped to the postgresql container)
agent_pg_cont=$(printf '%s\n' "${agent_sts}" | awk '/^        - name: postgresql$/{f=1; next} f && /^        - name: /{exit} f{print}')
assert_contains "agent: LEASE_NAME env present" "${agent_pg_cont}" "name: LEASE_NAME"
assert_contains "agent: lease name is <fullname>-leader" "${agent_pg_cont}" "test-pg-leader"
assert_contains "agent: POD_NAME env present" "${agent_pg_cont}" "name: POD_NAME"
assert_contains "agent: DCS_BACKEND env present" "${agent_pg_cont}" "name: DCS_BACKEND"
# agent owns pg_hba: POD_CIDR feeds the hardened SCRAM-only pg_hba (no 0.0.0.0/0 md5)
assert_contains "agent: POD_CIDR env present (hardened pg_hba)" "${agent_pg_cont}" "name: POD_CIDR"
agent_hba=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set 'postgresql.pgHba[0]=host all admin 10.1.0.0/16 scram-sha-256' --show-only templates/statefulset.yaml 2>&1)
assert_contains "agent: postgresql.pgHba flows to POSTGRESQL_PGHBA" "${agent_hba}" "name: POSTGRESQL_PGHBA"
# standalone has no agent, so it gets none of this (the agent owns pg_hba)
standalone_sts_hba=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false --set postgresql.replicaCount=0 --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "standalone: no POD_CIDR env (agent-only pg_hba ownership)" "${standalone_sts_hba}" "name: POD_CIDR"
# config completeness: the agent's Load() fail-fasts on any missing var, so a
# dropped env here is a boot crash-loop the other asserts would not catch.
agent_env_missing=""
for v in POD_NAME NAMESPACE LEASE_NAME LEASE_DURATION RENEW_DEADLINE RETRY_PERIOD \
  RECONCILE_INTERVAL HEADLESS_SERVICE MASTER_SERVICE PRIMARY_MARKER \
  POD_SELECTOR REPMGR_USER REPMGR_DB REPMGR_PASSWORD PGDATA DCS_BACKEND; do
  grep -q "name: ${v}$" <<< "${agent_pg_cont}" || agent_env_missing="${agent_env_missing} ${v}"
done
assert_eq "agent: all required agent env vars present (Load fail-fast)" "" "${agent_env_missing}"
assert_contains "agent: metrics port 9200 exposed" "${agent_pg_cont}" "containerPort: 9200"
assert_contains "agent: liveness probes the agent /healthz" "${agent_pg_cont}" "path: /healthz"
# #395: agent-mode readiness is the agent's /readyz, which carries the #186 (standby ready only
# while streaming), #350 (loopback) and #335 (ssl=off) semantics in the agent itself
# (readinessVerdict, unit-tested there). No psql or pg_isready runs per probe.
agent_readiness=$(printf '%s\n' "${agent_pg_cont}" | awk '/readinessProbe:/{f=1; next} f && /^          [a-z]+:$/{exit} f' | grep -v '^ *#')
assert_contains "agent #395: readiness probes the agent /readyz" "${agent_readiness}" "path: /readyz"
assert_contains "agent #395: ... on the agent metrics port" "${agent_readiness}" "port: agent-metrics"
assert_not_contains "agent #395: no exec readiness probe" "${agent_readiness}" "exec:"
assert_not_contains "agent #395: no psql per readiness probe" "${agent_readiness}" "psql"
assert_not_contains "agent #395: no pg_isready per readiness probe" "${agent_readiness}" "pg_isready"
# standalone keeps the bare pg_isready readiness probe -- there is no replication.
assert_not_contains "standalone #186: readiness stays bare pg_isready (no wal_receiver check)" "${standalone_sts_hba}" "SELECT status FROM pg_stat_wal_receiver"
# startupProbe (#172) kept in agent mode
assert_contains "agent #172: startupProbe kept" "${agent_pg_cont}" "startupProbe:"

# #350: the bootstrap's transient postmaster listens on no TCP address, so loopback is the one
# thing a probe can ask that only the real postmaster answers. Every pg_isready inside the
# startup and readiness probes carries it; the readiness psql checks stay on the socket (local
# trust, no password); liveness and the postStart wait loop are unchanged.
probe_pg_isready() { # probe_pg_isready <container render> <probe key> -> the pg_isready lines of that probe
  printf '%s\n' "$1" | awk -v k="$2" '$0 ~ k"Probe:"{f=1; next} f && /Probe:|^          [a-z]+:$/{exit} f' | grep -E '^ *(- )?pg_isready '
}
for mode_name in agent standalone; do
  if [ "${mode_name}" = agent ]; then cont="${agent_pg_cont}"; else cont="${standalone_sts_hba}"; fi
  assert_eq "#350 ${mode_name}: every startupProbe pg_isready asks 127.0.0.1" \
    "$(probe_pg_isready "${cont}" startup | grep -c .)" "$(probe_pg_isready "${cont}" startup | grep -c -- '-h 127.0.0.1')"
  assert_not_eq "#350 ${mode_name}: ... and there is at least one startup pg_isready" "0" "$(probe_pg_isready "${cont}" startup | grep -c .)"
done
# Agent-mode readiness is /readyz (#395), whose loopback check is the agent's own 127.0.0.1
# connection; standalone keeps the exec probe and its loopback pg_isready.
assert_eq "#350 standalone: every readinessProbe pg_isready asks 127.0.0.1" \
  "$(probe_pg_isready "${standalone_sts_hba}" readiness | grep -c .)" "$(probe_pg_isready "${standalone_sts_hba}" readiness | grep -c -- '-h 127.0.0.1')"
assert_not_eq "#350 standalone: ... and at least one readiness pg_isready" "0" "$(probe_pg_isready "${standalone_sts_hba}" readiness | grep -c .)"
assert_contains "#350: standalone liveness pg_isready is unchanged (it only runs after startup succeeded)" "$(probe_pg_isready "${standalone_sts_hba}" liveness)" '^ *- pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB"$'
assert_contains "#350: the postStart wait loop still waits on the socket (it must see the transient too)" "${agent_pg_cont}" 'if pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB" > /dev/null 2>&1; then'
# The guard: a listen_addresses without loopback would render a pod that is never Ready.
la_bad=$(helm template test-pg "${CHART_DIR}" --set-string postgresql.configuration.listen_addresses=10.0.0.5 2>&1) && la_bad_rc=0 || la_bad_rc=$?
assert_eq "#350: listen_addresses without loopback fails the render" "1" "${la_bad_rc}"
assert_contains "#350: ... naming the probes and the fix" "${la_bad}" "does not include IPv4 loopback.*127.0.0.1"
la_dir=$(mktemp -d)  # rm'd below: TMP_SCRATCH and its EXIT trap are only declared further down
for la in '*' 'localhost' 'LOCALHOST' '0.0.0.0' '127.0.0.1, 10.0.0.5'; do
  printf 'postgresql:\n  configuration:\n    listen_addresses: "%s"\n' "${la}" > "${la_dir}/la.yaml"
  la_ok=$(helm template test-pg "${CHART_DIR}" -f "${la_dir}/la.yaml" --show-only templates/postgresql-configmap.yaml 2>&1) && la_ok_rc=0 || la_ok_rc=$?
  assert_eq "#350: listen_addresses \"${la}\" keeps loopback and renders" "0" "${la_ok_rc}"
done
# PostgreSQL binds AF_INET6 with IPV6_V6ONLY: an IPv6-only list never answers 127.0.0.1.
for la in '::1' '::, 10.0.0.5'; do
  printf 'postgresql:\n  configuration:\n    listen_addresses: "%s"\n' "${la}" > "${la_dir}/la.yaml"
  la_v6=$(helm template test-pg "${CHART_DIR}" -f "${la_dir}/la.yaml" --show-only templates/postgresql-configmap.yaml 2>&1) && la_v6_rc=0 || la_v6_rc=$?
  assert_eq "#350: IPv6-only listen_addresses \"${la}\" fails the render" "1" "${la_v6_rc}"
  assert_contains "#350: ... naming the IPv6 trap" "${la_v6}" "does not include IPv4 loopback"
done
rm -rf "${la_dir}"
# the agent owns SIGTERM shutdown, so the repmgrd-tuned preStop pg_ctl stop is
# gated off in agent mode (a competing stop would race the supervisor)
assert_not_contains "agent: no preStop pg_ctl stop (agent owns SIGTERM)" "${agent_pg_cont}" "pg_ctl stop"
assert_contains "agent: postStart config hook kept" "${agent_pg_cont}" "postStart:"

# service-updater configmap is not rendered in agent mode
agent_all=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" 2>&1)
assert_not_contains "agent: no service-updater configmap" "${agent_all}" "name: test-pg-service-updater"

# agent RBAC: leases + scoped marker, no pods delete in the default log mode
agent_rbac=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --show-only templates/rbac.yaml 2>&1)
assert_contains "agent rbac: coordination.k8s.io leases granted" "${agent_rbac}" "coordination.k8s.io"
assert_contains "agent rbac: lease scoped to <fullname>-leader" "${agent_rbac}" "test-pg-leader"
assert_contains "agent rbac: configmaps scoped to <fullname>-primary marker" "${agent_rbac}" "test-pg-primary"
# marker.go does Get -> Create-if-absent -> Update, so the scoped rule must grant
# update (not patch) or every marker advance would be Forbidden once wired
assert_contains "agent rbac: marker configmaps grant get+update+patch (marker.go uses Update; #273 records the position by JSON patch)" "${agent_rbac}" '"get", "update", "patch"'
assert_not_contains "agent rbac: no pods delete in log mode" "${agent_rbac}" '"delete"'
# #373: the expected node count comes from the agent's own StatefulSet, read-only and scoped
agent_sts_rule=$(printf '%s\n' "${agent_rbac}" | grep -A3 'resources: \["statefulsets"\]')
assert_contains "#373 rbac: statefulsets get granted (spec.replicas is the node count)" "${agent_sts_rule}" 'verbs: \["get"\]'
assert_contains "#373 rbac: ... scoped to the chart's own StatefulSet" "${agent_sts_rule}" 'resourceNames: \["test-pg"\]'
assert_eq "#373 rbac: ... and only get" "0" "$(printf '%s' "${agent_sts_rule}" | grep -c 'patch\|update\|delete\|list' || true)"
# agent mode records decisions in a structured audit log, not core/v1 Events, so
# the events:create grant (service-updater only) must be dropped (least privilege)
assert_not_contains "agent rbac: no events grant (agent emits no Events)" "${agent_rbac}" 'resources: ["events"]'
# There is no fence "mode" to re-check here: ha.splitBrainDetection was removed
# (see the rejection assert near the #154 RBAC checks), and no remaining mode grants
# pods delete -- the repmgrd service-updater was the only consumer of that verb (#286).

# agent pgpool backends front the RW/RO Services, failover off, health checks on
agent_pgpool=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent-pgpool.yaml" \
  --show-only templates/pgpool-configmap.yaml 2>&1)
assert_contains "agent pgpool: backend0 RW Service ALWAYS_PRIMARY" "${agent_pgpool}" "backend_flag0 = 'ALWAYS_PRIMARY|DISALLOW_TO_FAILOVER'"
# #361: the RO backend is detachable so an unreachable standby cannot stall every session (and,
# through the probes, restart the proxy); the RW backend stays the agent's to move.
assert_contains "#361: agent pgpool: RO backend is detachable" "${agent_pgpool}" "backend_flag1 = 'ALLOW_TO_FAILOVER'"
assert_not_contains "#361: ... and no longer DISALLOW_TO_FAILOVER" "${agent_pgpool}" "backend_flag1 = 'DISALLOW_TO_FAILOVER'"
pgpool_dep_361=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --show-only templates/pgpool-deployment.yaml 2>&1)
assert_eq "#361: the re-attach loop runs beside pgpool (pcp_attach_node once)" "1" "$(printf '%s\n' "${pgpool_dep_361}" | grep -c 'pcp_attach_node -h 127.0.0.1')"
assert_eq "#361: both probes ask pgpool over PCP, not through a PostgreSQL session" "2" "$(printf '%s\n' "${pgpool_dep_361}" | grep -c 'pcp_info; rc=$?')"
assert_not_contains "#361: no probe opens a session through pgpool" "${pgpool_dep_361}" 'psql -h 127.0.0.1 -p 9999'
# #375: one PCP prelude feeds the re-attach loop and both probes; the user comes from its own
# file; an authentication fault (the client's exact wording) is fail-open and logged once;
# PCP not answering still fails. #374: readiness asks backend 0 itself with pg_isready (the
# loop also uses pg_isready, on detached backends), liveness never does.
assert_eq "#375: the PCP prelude is shared by both loops and both probes (4 copies, the password-sync loop since #366)" "4" "$(printf '%s\n' "${pgpool_dep_361}" | grep -c 'PCP_USER=$(cat /usr/local/etc/pcp_user)')"
assert_not_contains "#375: nothing parses the PCP user out of pcp.conf" "${pgpool_dep_361}" 'cut -d: -f1 /usr/local/etc/pcp.conf'
assert_eq "#375: both probes pass fail-open on a PCP authentication fault" "2" "$(printf '%s\n' "${pgpool_dep_361}" | grep -c '\[ "$rc" = 2 \] && { pcp_auth_note fail; exit 0; }')"
assert_eq "#375: ... and fail when PCP does not answer" "2" "$(printf '%s\n' "${pgpool_dep_361}" | grep -c '\[ "$rc" = 0 \] || exit 1')"
assert_contains "#375: the authentication episode is logged to the container log once" "${pgpool_dep_361}" '\[probe\] PCP authentication failed'
assert_contains "#375: ... and its end" "${pgpool_dep_361}" '\[probe\] PCP authentication works again'
assert_contains "#375: the init container refuses a PCP user with a colon" "${pgpool_dep_361}" 'case "$PCP_USER" in \*:\*|\*"$nl"\*)'
assert_contains "#375: ... and writes the user to its own file" "${pgpool_dep_361}" '> /usr/local/etc/pcp_user'
assert_eq "#374: readiness asks backend 0 with pg_isready (plus the loop's detached-backend check)" "2" "$(printf '%s\n' "${pgpool_dep_361}" | grep -c 'pg_isready -h')"
assert_contains "#374: ... reading backend 0 from the rendered pgpool.conf" "${pgpool_dep_361}" "backend_hostname0 = "
assert_not_contains "#374: the never-false node-0 clause is gone" "${pgpool_dep_361}" 'NR == 1 { exit !($5 == "up"'
pgpool_375_colon=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set pgpool.admin.username='ops:admin' 2>&1 || true)
assert_contains "#375: a ':' in pgpool.admin.username fails the render naming the knob" "${pgpool_375_colon}" "pgpool.admin.username"
# The schema pattern speaks first (helm validates values before rendering); the template
# guard is the second layer for a chart consumer that skips schema validation.
assert_contains "#375: ... from the schema (Helm 3.14 and Helm 4 wordings)" "${pgpool_375_colon}" "[Dd]oes not match pattern"
pgpool_375_byo_rc=0; helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set pgpool.admin.existingSecret.enabled=true --set pgpool.admin.existingSecret.name=x >/dev/null 2>&1 || pgpool_375_byo_rc=$?
assert_eq "#375: an existing admin Secret renders; its username is checked by the init container at boot" "0" "${pgpool_375_byo_rc}"
pgpool_dep_361_off=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set pgpool.reattach.enabled=false --show-only templates/pgpool-deployment.yaml 2>&1)
assert_not_contains "#361: pgpool.reattach.enabled=false drops the loop" "${pgpool_dep_361_off}" "pcp_attach_node"
assert_contains "#361: ... and still execs pgpool" "${pgpool_dep_361_off}" "exec pgpool -D -n"
pgpool_361_cmd=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set 'pgpool.command={/bin/sh,-c,exec pgpool -n}' 2>&1 || true)
assert_contains "#361: pgpool.command with the re-attach loop enabled fails the render" "${pgpool_361_cmd}" "pgpool.reattach.enabled=true but pgpool.command is set"
pgpool_361_cmd_rc=0; helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set 'pgpool.command={/bin/sh,-c,exec pgpool -n}' --set pgpool.reattach.enabled=false --set pgpool.passwordSync.enabled=false >/dev/null 2>&1 || pgpool_361_cmd_rc=$?
assert_eq "#361: ... and renders once the loops are disabled (the password-sync loop too, #366)" "0" "${pgpool_361_cmd_rc}"
pgpool_361_sa=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set ha.enabled=false --set postgresql.replicaCount=0 --show-only templates/pgpool-configmap.yaml 2>&1)
assert_contains "#361: the standalone primary is not detachable either" "${pgpool_361_sa}" "backend_flag0 = 'ALWAYS_PRIMARY|DISALLOW_TO_FAILOVER'"
pgpool_361_bad_rc=0; helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set pgpool.reattach.interval=0 >/dev/null 2>&1 || pgpool_361_bad_rc=$?
assert_gt "#361: a zero re-attach interval is refused by the schema" "${pgpool_361_bad_rc}" 0
pgpool_361_str_rc=0; helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set-string pgpool.healthCheck.maxRetries=many >/dev/null 2>&1 || pgpool_361_str_rc=$?
assert_gt "#361: a non-integer health-check knob is refused by the schema" "${pgpool_361_str_rc}" 0
# #366: pool_passwd follows the release Secret. The Secret is a volume (kept current by the
# kubelet) in both the init container and the pgpool container; one function block renders the
# file from those files, identical in both copies; the loop gates a changed value on a login to
# backend 0; no password is env anywhere in the pod any more (the exporter sidecar is off here).
assert_eq "#366: the release Secret is mounted as files in both init containers and the pgpool container" "3" "$(printf '%s\n' "${pgpool_dep_361}" | grep -c 'mountPath: /etc/pg-secret')"
assert_contains "#366: ... projecting the five pool_passwd keys under fixed names" "${pgpool_dep_361}" "path: pgpool-check-password"
assert_eq "#366: the pool_passwd functions appear twice (init-config and the loop)" "2" "$(printf '%s\n' "${pgpool_dep_361}" | grep -c '^ *pool_passwd_esc() {')"
pgpool_366_fns=$(printf '%s\n' "${pgpool_dep_361}" | sed 's/^ *//' | awk '/^pool_passwd_esc\(\) \{/ { on = 1 } on { print } /^rm -f "\$2.new"; return \$rc$/ { getline; print; print "---"; on = 0 }')
pgpool_366_a=$(printf '%s\n' "${pgpool_366_fns}" | awk '/^---$/ { n++; next } n == 0')
pgpool_366_b=$(printf '%s\n' "${pgpool_366_fns}" | awk '/^---$/ { n++; next } n == 1')
assert_contains "#366: the function block ends with the in-place writer" "${pgpool_366_a}" 'truncate -s "$(wc -c < "$2.new")" "$2"'
assert_eq "#366: ... and both copies are byte-identical (indentation aside)" "${pgpool_366_a}" "${pgpool_366_b}"
assert_contains "#366: the writer never renames over pool_passwd (pgpool keeps the inode open)" "${pgpool_366_a}" 'cat "$2.new" 1<> "$2"'
assert_not_contains "#366: ... no mv onto the file" "${pgpool_366_a}" 'mv '
assert_eq "#366: init-config seeds the applied copy and renders pool_passwd from it" "1" "$(printf '%s\n' "${pgpool_dep_361}" | grep -c 'pool_passwd_write /usr/local/etc/.pool_passwd.d /usr/local/etc/pool_passwd')"
assert_not_contains "#366: pool_passwd is no longer a ConfigMap key" "${agent_pgpool}" "pool_passwd: |"
assert_not_contains "#366: ... nor a placeholder splice" "${pgpool_dep_361}" "__APP_PASSWORD__"
assert_not_contains "#366: neither init-config nor the loop takes a password from env" "${pgpool_dep_361}" "name: APP_PASSWORD"
assert_not_contains "#366: ... (check role)" "${pgpool_dep_361}" "name: PGPOOL_CHECK_PASSWORD"
assert_not_contains "#366: ... (superuser)" "${pgpool_dep_361}" "name: POSTGRES_PASSWORD"
assert_contains "#366: wait-check-role reads the check password from the mount on every attempt" "${pgpool_dep_361}" 'PGPASSWORD="$(cat /etc/pg-secret/pgpool-check-password)" PGCONNECT_TIMEOUT=5 psql'
assert_not_contains "#366: ... not from an env snapshot" "${pgpool_dep_361}" "name: PGPASSWORD"
assert_eq "#366: the loop gates each changed value on a login to backend 0 as that role" "1" "$(printf '%s\n' "${pgpool_dep_361}" | grep -c 'PGPASSWORD="$(cat "$new")" PGCONNECT_TIMEOUT=5 psql -h "$host" -p "$port" -U "$u"')"
assert_contains "#366: ... reading backend 0 from pgpool.conf like the readiness probe" "${pgpool_dep_361}" 'src=/etc/pg-secret; applied=/usr/local/etc/.pool_passwd.d'
assert_contains "#366: a refused value is logged once per episode" "${pgpool_dep_361}" '\[pool_passwd\] $u: the Secret carries a new password that backend 0 does not accept yet'
assert_contains "#366: ... and the switch" "${pgpool_dep_361}" '\[pool_passwd\] $u: the password rotated in the Secret authenticates against backend 0'
assert_eq "#366: the loop runs at the configured interval (one sleep per loop: re-attach and password-sync)" "2" "$(printf '%s\n' "${pgpool_dep_361}" | grep -c '^ *sleep 10$')"
assert_contains "#366: a different refused value opens a new episode (the marker holds the refused value)" "${pgpool_dep_361}" 'elif cmp -s "$new" "$applied/.pending-$f"'
assert_contains "#366: the Secret file is read once per pass (the gated value is the applied one)" "${pgpool_dep_361}" 'new="$applied/.new-$f"; cat "$src/$f" > "$new"'
assert_contains "#366: a failed rewrite is retried on the next pass" "${pgpool_dep_361}" '[ -e "$applied/.dirty" ] && changed=1'
assert_contains "#366: the rewrite is followed by a PCP reload (a process serves its buffered pool_passwd until it reopens it)" "${pgpool_dep_361}" 'if out=$(pcp_reload_config -h 127.0.0.1 -p 9898 -U "$PCP_USER" -w 2>&1); then'
assert_contains "#366: ... and a failed reload is retried too" "${pgpool_dep_361}" 'pool_passwd rewritten but pgpool could not be told to reload over PCP'
assert_contains "#366: the loop keeps the probe's empty-backend guard" "${pgpool_dep_361}" '\[ -n "$host" \] && \[ -n "$port" \] || echo "\[pool_passwd\] backend 0 not found'
assert_contains "#366: init-config tolerates a restart (the applied dir may already exist)" "${pgpool_dep_361}" 'mkdir -p -m 0700 /usr/local/etc/.pool_passwd.d'
pgpool_366_off=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set pgpool.passwordSync.enabled=false --show-only templates/pgpool-deployment.yaml 2>&1)
assert_not_contains "#366: pgpool.passwordSync.enabled=false drops the loop" "${pgpool_366_off}" '\[pool_passwd\]'
assert_eq "#366: ... but init-config still renders pool_passwd from the Secret files" "1" "$(printf '%s\n' "${pgpool_366_off}" | grep -c '^ *pool_passwd_esc() {')"
assert_contains "#366: ... and still execs pgpool" "${pgpool_366_off}" "exec pgpool -D -n"
pgpool_366_cmd=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set pgpool.reattach.enabled=false --set 'pgpool.command={/bin/sh,-c,exec pgpool -n}' 2>&1 || true)
assert_contains "#366: pgpool.command with the loop enabled fails the render" "${pgpool_366_cmd}" "pgpool.passwordSync.enabled=true but pgpool.command is set"
pgpool_366_cmd_rc=0; helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set pgpool.reattach.enabled=false --set pgpool.passwordSync.enabled=false --set 'pgpool.command={/bin/sh,-c,exec pgpool -n}' >/dev/null 2>&1 || pgpool_366_cmd_rc=$?
assert_eq "#366: ... and renders once both loops are disabled" "0" "${pgpool_366_cmd_rc}"
pgpool_366_bad_rc=0; helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set pgpool.passwordSync.interval=0 >/dev/null 2>&1 || pgpool_366_bad_rc=$?
assert_gt "#366: a zero sync interval is refused by the schema" "${pgpool_366_bad_rc}" 0
pgpool_366_byo=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set postgresql.existingSecret.enabled=true --set postgresql.existingSecret.name=byo --set postgresql.existingSecret.appPasswordKey=APP_PW --set postgresql.existingSecret.pgpoolCheckPasswordKey=CHK_PW --show-only templates/pgpool-deployment.yaml 2>&1)
assert_contains "#366: an existing Secret is the mounted one" "${pgpool_366_byo}" "secretName: byo"
assert_contains "#366: ... with its key names mapped to the fixed paths (app)" "${pgpool_366_byo}" "key: APP_PW"
assert_contains "#366: ... (check)" "${pgpool_366_byo}" "key: CHK_PW"
assert_contains "agent pgpool: backend1 is the RO Service" "${agent_pgpool}" "test-pg-readonly"
assert_contains "agent pgpool: failover disabled" "${agent_pgpool}" "failover_command = ''"
assert_contains "agent pgpool: fail_over_on_backend_error off" "${agent_pgpool}" "fail_over_on_backend_error = off"
assert_contains "agent pgpool: sr_check stays on" "${agent_pgpool}" "sr_check_period = 10"
agent_hc=$(printf '%s\n' "${agent_pgpool}" | awk '/health_check_period =/{print $3; exit}')
[ "${agent_hc:-0}" -gt 0 ] && agent_hc_ok=ok || agent_hc_ok="period=${agent_hc:-0}"
assert_eq "agent pgpool: health_check_period non-zero" "ok" "${agent_hc_ok}"

# agent NetworkPolicy opens the 9200 metrics ingress; apiserver egress present
agent_np=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set networkPolicy.enabled=true --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "agent netpol: 9200 metrics ingress present" "${agent_np}" "port: 9200"
assert_contains "agent netpol: apiserver egress present" "${agent_np}" "port: 6443"

# agent monitoring (Part H6): headless Service exposes the metrics port; the
# ServiceMonitor + PrometheusRule render only in agent mode AND when enabled.
agent_headless=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --show-only templates/service-headless.yaml 2>&1)
assert_contains "agent headless: exposes agent-metrics port" "${agent_headless}" "name: agent-metrics"
# standalone has no agent, so the headless Service exposes no metrics port
standalone_headless=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false --set postgresql.replicaCount=0 \
  --show-only templates/service-headless.yaml 2>&1)
assert_not_contains "standalone headless: no agent-metrics port" "${standalone_headless}" "agent-metrics"
agent_sm=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.monitoring.serviceMonitor.enabled=true --show-only templates/agent-servicemonitor.yaml 2>&1)
assert_contains "agent monitoring: ServiceMonitor scrapes agent-metrics" "${agent_sm}" "port: agent-metrics"
assert_contains "agent monitoring: ServiceMonitor is the operator CRD" "${agent_sm}" "kind: ServiceMonitor"
agent_pr=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.monitoring.prometheusRule.enabled=true --show-only templates/agent-prometheusrule.yaml 2>&1)
assert_contains "agent monitoring: PrometheusRule has the no-leader alert" "${agent_pr}" "PGHAAgentNoLeader"
assert_contains "agent monitoring: PrometheusRule has the split-brain alert" "${agent_pr}" "PGHAAgentMultipleLeaders"
assert_contains "agent monitoring: rules scoped to this release's headless Service" "${agent_pr}" "test-pg-headless"
# #408: the schema's 0..299 range hides the template guard, so check the guard against a copy of
# the chart without values.schema.json -- it is what holds for a render that bypasses the schema.
# (A copy, not --skip-schema-validation: that flag needs Helm 3.16 and CI pins 3.14.)
noschema_dir=$(mktemp -d)
trap 'rm -rf "${noschema_dir}"' EXIT
cp -rL "${CHART_DIR}" "${noschema_dir}/chart"
rm -f "${noschema_dir}/chart/values.schema.json"
agent_pr_300=$(helm template test-pg "${noschema_dir}/chart" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set ha.agent.monitoring.prometheusRule.enabled=true \
  --set ha.agent.monitoring.prometheusRule.leaderSampleMaxAgeSeconds=600 \
  --show-only templates/agent-prometheusrule.yaml 2>&1 || true)
assert_contains "#408: a 600s leader window fails in the template, not only the schema" "${agent_pr_300}" "an explicit cutoff must be from 60 to 299 seconds"
agent_pr_neg=$(helm template test-pg "${noschema_dir}/chart" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set ha.agent.monitoring.prometheusRule.enabled=true \
  --set ha.agent.monitoring.prometheusRule.leaderSampleMaxAgeSeconds=-1 \
  --show-only templates/agent-prometheusrule.yaml 2>&1 || true)
assert_contains "#408: a negative leader window fails in the template, not only the schema" "${agent_pr_neg}" "must be a whole number of seconds, 0 or more"
agent_sm_dur=$(helm template test-pg "${noschema_dir}/chart" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set ha.agent.monitoring.serviceMonitor.enabled=true \
  --set ha.agent.monitoring.serviceMonitor.interval=30sec \
  --show-only templates/agent-servicemonitor.yaml 2>&1 || true)
assert_contains "#408: a malformed agent scrape interval fails in the template, not only the schema" "${agent_sm_dur}" 'interval "30sec" is not a Prometheus duration'
rm -rf "${noschema_dir}"
trap - EXIT
# disabled by default: neither monitoring template renders
agent_sm_off=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --show-only templates/agent-servicemonitor.yaml 2>&1 || true)
assert_not_contains "agent monitoring: ServiceMonitor off by default" "${agent_sm_off}" "kind: ServiceMonitor"
# agent-gated: not rendered in standalone mode even if enabled (there is no agent)
agent_pr_standalone=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false --set postgresql.replicaCount=0 \
  --set repmgr.agent.monitoring.prometheusRule.enabled=true --show-only templates/agent-prometheusrule.yaml 2>&1 || true)
assert_not_contains "agent monitoring: PrometheusRule not in standalone mode" "${agent_pr_standalone}" "kind: PrometheusRule"
# Every pg_ha_agent_* series an alert rates or thresholds must actually be PUBLISHED by
# the agent. An alert on a metric no code path exports is not a weak alert, it is a dead
# one: the rule evaluates to an empty vector forever, Prometheus reports no error, and
# the scrape stays green. This branch shipped that twice -- #289's slot alert had no
# gauge behind it, and #298's review found pg_ha_agent_renew_failures_total with nothing
# incrementing it. The agent's exposition list is the authority, so diff against it.
agent_pr_all=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.monitoring.prometheusRule.enabled=true \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --show-only templates/agent-prometheusrule.yaml 2>&1)
metrics_go="${CHART_DIR}/../images/pg-ha/agent/internal/observe/metrics.go"
pr_metrics=$(printf '%s\n' "${agent_pr_all}" | grep -o 'pg_ha_agent_[a-z_]*' | sort -u)
missing_metrics=""
for m in ${pr_metrics}; do
  grep -q "\"${m}\"" "${metrics_go}" || missing_metrics="${missing_metrics} ${m}"
done
assert_eq "agent monitoring: every alerted metric is published by the agent" "" "${missing_metrics}"
agent_pr_scope='namespace="default",service="test-pg-headless"'

# #298: the two alerts added for metrics the agent published but nothing watched. Both cover
# states that are otherwise entirely silent -- the cluster keeps serving and every probe stays
# green -- so the rules ARE the detection, and a rule that quietly stops rendering is the whole
# failure.
assert_contains "#298: PrometheusRule has the marker-tamper alert" "${agent_pr}" "PGHAAgentMarkerTamperSuspected"
assert_contains "#298: marker-tamper alert rates the tamper counter" "${agent_pr}" "pg_ha_agent_marker_tamper_suspected_total"
assert_contains "#298: PrometheusRule has the replicas-not-streaming alert" "${agent_pr}" "PGHAReplicasNotStreaming"
# unidentified must be SUBTRACTED from streaming, not ignored: replicas_streaming INCLUDES the
# rows that resolve to no pod, so a bare `streaming < expected` lets one unidentified connection
# mask one genuinely missing replica -- silencing the alert exactly when the topology view has
# stopped being trustworthy.
assert_contains "#298: replicas alert discounts the unidentified rows" "${agent_pr}" \
  "max by (namespace, service) (pg_ha_agent_replicas_streaming{ ${agent_pr_scope} }) - max by (namespace, service) (pg_ha_agent_replicas_unidentified{ ${agent_pr_scope} })"
assert_contains "#298: replicas alert compares against the expected count" "${agent_pr}" \
  "< max by (namespace, service) (pg_ha_agent_replicas_expected{ ${agent_pr_scope} })"
# max() on both sides, never min(): only the PRIMARY publishes non-zero topology gauges (a
# demoted node calls ClearTopology), so a min() would take a standby's 0 and fire forever.
assert_not_contains "#298: replicas alert does not aggregate with min()" "${agent_pr}" "min[^{]*(pg_ha_agent_replicas"
# Under cascadingReplication the agent deliberately leaves replicas_expected unmeasured (0),
# because a cascaded child streams from a PEER and never appears in this primary's
# pg_stat_replication. The comparison would then read `N < 0` -- never true. An alert that
# cannot fire reads as coverage while providing none (#289's 16Gi threshold was exactly that),
# so the rule must be ABSENT from the file rather than present and inert.
agent_pr_cascade=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set ha.agent.monitoring.prometheusRule.enabled=true \
  --set ha.agent.cascadingReplication=true \
  --show-only templates/agent-prometheusrule.yaml 2>&1)
# #298 review: the recycle alert exists BECAUSE the invalidated gauge cannot catch a slot the
# agent repairs -- slotsTick observes wal_status='lost' and recycles in the same tick, so the
# gauge is 1 for at most one scrape and PGHAReplicationSlotInvalidated's `for: 5m` never elapses.
# A counter plus rate() is the shape that survives that, same as the marker-tamper rule.
assert_contains "#298: the slot-recycle alert is rendered" "${agent_pr}" "- alert: PGHAReplicationSlotRecycled"
# #404: once the one automatic re-clone is spent the agent escalates no further; this gauge is
# the only signal that a node keeps failing to start on its data.
assert_contains "#404: the unstartable-standby alert is rendered" "${agent_pr}" "- alert: PGHAStandbyUnstartable"
assert_contains_literal "#404: the unstartable-standby alert reads the agent gauge over a window (no flap reset)" "${agent_pr}" "max by (namespace, service, pod) (max_over_time(pg_ha_agent_standby_unstartable{ ${agent_pr_scope} }[10m])) > 0"
assert_contains "#404: the kept-copy alert is rendered" "${agent_pr}" "- alert: PGHAUnstartableCopyKept"
assert_contains_literal "#404: the kept-copy alert reads the agent gauge" "${agent_pr}" "max by (namespace, service, pod) (abs(pg_ha_agent_unstartable_copies_kept{ ${agent_pr_scope} })) > 0"
assert_contains_literal "#298: the recycle alert rates the recycle counter" "${agent_pr}" "rate(pg_ha_agent_replication_slots_recycled_total{ ${agent_pr_scope} }[15m]) > 0"
# The gauge rule stays: an ACTIVE invalidated slot, or one whose ordinal has no live pod, is
# never recycled, so both rules have a case only they can catch.
assert_contains "#298: the invalidated-gauge alert is still rendered alongside it" "${agent_pr}" "- alert: PGHAReplicationSlotInvalidated"
# ...and the recycle alert must say the standby still needs a re-clone: recycling restores the
# SLOT, not the STANDBY, and an operator who reads "recycled" as "repaired" stops looking.
assert_contains "#298: the recycle alert names the re-clone the standby still needs" "${agent_pr}" "STILL NEEDS A FULL RE-CLONE"

# Matched on the rule DEFINITION, not the bare name (#298 review): another alert's description
# legitimately cross-references this one by name, and a substring test on the name alone made
# that prose fail the gate. `- alert: <name>` is what "the rule is not rendered" actually means,
# and it still catches the regression this guards -- the companion assertion below (no
# pg_ha_agent_replicas_expected series) independently pins the expression's absence.
assert_not_contains "#298: replicas alert omitted under cascadingReplication" "${agent_pr_cascade}" "- alert: PGHAReplicasNotStreaming"
assert_not_contains "#298: no expected-count series under cascadingReplication" "${agent_pr_cascade}" "pg_ha_agent_replicas_expected"
# The rest of the file is unaffected by that gate -- it removes one rule, not the group.
assert_contains "#298: cascading render keeps the marker-tamper alert" "${agent_pr_cascade}" "PGHAAgentMarkerTamperSuspected"
assert_contains "#298: cascading render keeps the no-leader alert" "${agent_pr_cascade}" "PGHAAgentNoLeader"

# #289: the replication-slot alerts. An orphaned slot pins WAL and fills the volume with
# no error until the disk is full, so these two rules are the only thing that turns that
# silent failure into a page -- assert both the rules and the threshold plumbing.
assert_contains "#289: PrometheusRule has the retained-WAL alert" "${agent_pr}" "PGHAReplicationSlotRetainingWAL"
assert_contains "#289: PrometheusRule has the inactive-slot alert" "${agent_pr}" "PGHAReplicationSlotInactive"
assert_contains "#289: retained-WAL alert reads the max-retained gauge" "${agent_pr}" "pg_ha_agent_replication_slot_max_retained_wal_bytes"
assert_contains "#289: inactive-slot alert reads the inactive gauge" "${agent_pr}" "pg_ha_agent_replication_slots_inactive"
# The default threshold must render as a bare integer, not 1.7179869184e+10: Prometheus
# rejects scientific notation in a comparison, so a float-rendered default would ship an
# alert that never evaluates.
assert_contains "#289: default retained-WAL threshold renders as an integer (3Gi)" "${agent_pr}" "> 3221225472"
# The default MUST stay below the image's max_slot_wal_keep_size = 4GB (4294967296). Past
# that cap PostgreSQL invalidates the slot rather than letting it fill the volume, and
# invalidation nulls restart_lsn so this gauge collapses to zero -- a threshold at or above
# the cap renders an alert no slot can ever trip. The earlier 16Gi default did exactly that.
threshold=$(printf '%s\n' "${agent_pr}" | sed -n 's/.*replication_slot_max_retained_wal_bytes.*> \([0-9][0-9]*\).*/\1/p' | head -1 || true)
if [ -z "${threshold}" ] || [ "${threshold}" -ge 4294967296 ]; then
  fail "#289: default threshold is reachable below max_slot_wal_keep_size" \
    "rendered threshold '${threshold}' is not below the image's 4GB max_slot_wal_keep_size, so the alert can never fire"
else
  pass "#289: default threshold is reachable below max_slot_wal_keep_size"
fi
# The invalidated-slot alert is the one that catches the outcome the retained-WAL gauge
# cannot see, so its absence is a silent hole rather than a missing nicety.
assert_contains "#289: PrometheusRule has the invalidated-slot alert" "${agent_pr}" "PGHAReplicationSlotInvalidated"
assert_contains "#289: invalidated-slot alert reads the invalidated gauge" "${agent_pr}" "pg_ha_agent_replication_slots_invalidated"
assert_not_contains "#289: threshold is not rendered in scientific notation" "${agent_pr}" "e+"
# The threshold is operator-tunable, and the override must reach the expression.
agent_pr_thresh=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.monitoring.prometheusRule.enabled=true \
  --set repmgr.agent.monitoring.prometheusRule.slotRetainedWALBytes=1073741824 \
  --show-only templates/agent-prometheusrule.yaml 2>&1)
assert_contains "#289: slotRetainedWALBytes override reaches the alert expression" "${agent_pr_thresh}" "> 1073741824"
assert_not_contains "#289: overridden threshold replaces the default" "${agent_pr_thresh}" "> 3221225472"
# A non-integer or zero threshold would render an alert that never fires -- rejected by
# the schema at render time rather than shipping a silently-dead rule.
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.monitoring.prometheusRule.enabled=true \
  --set repmgr.agent.monitoring.prometheusRule.slotRetainedWALBytes=lots \
  >/dev/null 2>&1 && slot_thresh_str_rc=0 || slot_thresh_str_rc=$?
assert_eq "#289: a non-integer slotRetainedWALBytes fails the render" "1" "${slot_thresh_str_rc}"
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.monitoring.prometheusRule.enabled=true \
  --set repmgr.agent.monitoring.prometheusRule.slotRetainedWALBytes=0 \
  >/dev/null 2>&1 && slot_thresh_zero_rc=0 || slot_thresh_zero_rc=$?
assert_eq "#289: a zero slotRetainedWALBytes fails the render" "1" "${slot_thresh_zero_rc}"

# agent etcd DCS (BYO/shared): backend selectable; etcd env + TLS mount, the leases
# RBAC dropped, NetworkPolicy egress to 2379; the default kubernetes backend is
# unaffected; missing endpoints fails fast.
agent_etcd=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set 'repmgr.agent.dcs.backend=etcd' \
  --set 'repmgr.agent.dcs.etcd.endpoints={https://e1:2379,https://e2:2379}' \
  --set 'repmgr.agent.dcs.etcd.tls.secretName=etcd-tls' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "agent etcd: DCS_BACKEND=etcd" "${agent_etcd}" 'value: "etcd"'
assert_contains "agent etcd: endpoints joined into ETCD_ENDPOINTS" "${agent_etcd}" "https://e1:2379,https://e2:2379"
assert_contains "agent etcd: ETCD_PREFIX defaulted to /pg-ha/<release>/" "${agent_etcd}" "/pg-ha/test-pg/"
assert_contains "agent etcd: TLS cert path env" "${agent_etcd}" "/etc/etcd-tls/tls.crt"
assert_contains "agent etcd: TLS secret mounted" "${agent_etcd}" 'secretName: "etcd-tls"'
agent_k8s_sts=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "agent k8s: DCS_BACKEND=kubernetes (default)" "${agent_k8s_sts}" 'value: "kubernetes"'
assert_not_contains "agent k8s: no etcd env in kubernetes mode" "${agent_k8s_sts}" "ETCD_ENDPOINTS"
agent_etcd_rbac=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set 'repmgr.agent.dcs.backend=etcd' --set 'repmgr.agent.dcs.etcd.endpoints={https://e1:2379}' \
  --show-only templates/rbac.yaml 2>&1)
assert_not_contains "agent etcd: leases RBAC dropped (leadership not in apiserver)" "${agent_etcd_rbac}" "coordination.k8s.io"
assert_contains "agent k8s: leases RBAC present (default backend)" "${agent_rbac}" "coordination.k8s.io"
agent_etcd_np=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set 'repmgr.agent.dcs.backend=etcd' --set 'repmgr.agent.dcs.etcd.endpoints={https://e1:2379}' \
  --set networkPolicy.enabled=true --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "agent etcd: NetworkPolicy egress to etcd 2379" "${agent_etcd_np}" "port: 2379"
# #298 review: the egress port is DERIVED from the same two sources ETCD_ENDPOINTS is
# built from, not the literal 2379 it used to be. A non-default port left every agent's
# etcd dial dropped by the CNI -- no node wins the lease, the release comes up with no
# primary and no write-Service endpoint, and the only symptom is a connection timeout.
# BYO endpoint on a non-default port.
etcd_np_byo_port=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set 'ha.agent.dcs.backend=etcd' --set 'ha.agent.dcs.etcd.endpoints={https://e1:2382}' \
  --set networkPolicy.enabled=true --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "agent etcd NP: BYO endpoint port is opened" "${etcd_np_byo_port}" "port: 2382"
assert_not_contains "agent etcd NP: no stale 2379 when the endpoint says otherwise" "${etcd_np_byo_port}" "port: 2379"
# Bundled etcd on a non-default clientPort: the StatefulSet dials it, so the policy must
# open it. Asserted against the rendered ETCD_ENDPOINTS so the two cannot drift apart.
etcd_np_bundled_port=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set 'ha.agent.dcs.backend=etcd' --set 'etcd.enabled=true' --set 'etcd.clientPort=2384' \
  --set networkPolicy.enabled=true --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "agent etcd NP: bundled etcd.clientPort is opened" "${etcd_np_bundled_port}" "port: 2384"
assert_not_contains "agent etcd NP: bundled custom port does not also open 2379" "${etcd_np_bundled_port}" "port: 2379"
etcd_sts_bundled_port=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set 'ha.agent.dcs.backend=etcd' --set 'etcd.enabled=true' --set 'etcd.clientPort=2384' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "agent etcd NP: the dialed endpoint carries the same port" "${etcd_sts_bundled_port}" "test-pg-etcd:2384"
# Several endpoints on several ports: every one is opened, and duplicates collapse.
etcd_np_multi=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set 'ha.agent.dcs.backend=etcd' \
  --set 'ha.agent.dcs.etcd.endpoints={https://e1:2379,https://e2:2379,https://e3:2400}' \
  --set networkPolicy.enabled=true --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "agent etcd NP: multi-port endpoints open the first port" "${etcd_np_multi}" "port: 2379"
assert_contains "agent etcd NP: multi-port endpoints open the second port" "${etcd_np_multi}" "port: 2400"
etcd_np_dupes=$(printf '%s\n' "${etcd_np_multi}" | grep -c "port: 2379")
assert_eq "agent etcd NP: duplicate endpoint ports are deduplicated" "1" "${etcd_np_dupes}"
# A portless endpoint falls back to etcd's own default rather than rendering an empty port.
etcd_np_noport=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set 'ha.agent.dcs.backend=etcd' --set 'ha.agent.dcs.etcd.endpoints={https://e1}' \
  --set networkPolicy.enabled=true --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "agent etcd NP: a portless endpoint defaults to 2379" "${etcd_np_noport}" "port: 2379"
# #298 review: the bundled-etcd TLS guard is gated on tls.enabled ALONE. It used to also
# require clientCertAuth, so an encrypt-only bundled etcd rendered clean with no ETCD_TLS_CA --
# and clientv3 then verified the etcd server cert against the container's system root store,
# which holds neither the chart's nor cert-manager's CA. Every dial failed with
# `certificate signed by unknown authority`, no node won the lease, and the release came up
# with no primary and no write-Service endpoint.
etcd_tls_nocca_rc=0
etcd_tls_nocca_out=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set 'ha.agent.dcs.backend=etcd' --set 'etcd.enabled=true' \
  --set 'etcd.tls.enabled=true' --set 'etcd.tls.clientCertAuth=false' \
  --set 'etcd.tls.existingSecret=byo-etcd-tls' \
  --show-only templates/statefulset.yaml 2>&1) || etcd_tls_nocca_rc=$?
assert_eq "agent etcd: bundled TLS without clientCertAuth still needs the agent's CA" \
  "1" "$([ "${etcd_tls_nocca_rc}" -ne 0 ] && echo 1 || echo 0)"
assert_contains "agent etcd: the CA-only failure names the value to set" \
  "${etcd_tls_nocca_out}" "ha.agent.dcs.etcd.tls.secretName"
# ...and it renders once that Secret is named.
etcd_tls_nocca_ok=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set 'ha.agent.dcs.backend=etcd' --set 'etcd.enabled=true' \
  --set 'etcd.tls.enabled=true' --set 'etcd.tls.clientCertAuth=false' \
  --set 'etcd.tls.existingSecret=byo-etcd-tls' \
  --set 'ha.agent.dcs.etcd.tls.secretName=agent-etcd-tls' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "agent etcd: encrypt-only bundled etcd renders with the agent CA mounted" \
  "${etcd_tls_nocca_ok}" "ETCD_TLS_CA"

etcd_noeps_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set 'repmgr.agent.dcs.backend=etcd' --show-only templates/statefulset.yaml >/dev/null 2>&1 || etcd_noeps_rc=$?
assert_eq "agent etcd: missing endpoints fails fast" "1" "$([ "${etcd_noeps_rc}" -ne 0 ] && echo 1 || echo 0)"

# bundled etcd subchart (conditional dependency): enabling it deploys the 3-node
# cluster and the agent auto-targets the bundled client Service; disabled by default.
agent_bundled=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set 'repmgr.agent.dcs.backend=etcd' --set 'etcd.enabled=true' 2>&1)
assert_contains "bundled etcd: subchart StatefulSet renders" "${agent_bundled}" "name: test-pg-etcd"
assert_contains "bundled etcd: 3-member static initial-cluster" "${agent_bundled}" "test-pg-etcd-2=http://test-pg-etcd-2"
assert_contains "bundled etcd: Parallel pod management for static bootstrap" "${agent_bundled}" "podManagementPolicy: Parallel"
assert_contains "bundled etcd: agent auto-targets the bundled client Service" "${agent_bundled}" 'value: "http://test-pg-etcd:2379"'
assert_contains "bundled etcd: image is digest-pinned" "${agent_bundled}" "quay.io/coreos/etcd:v3.5.16@sha256:"
agent_byo_nobundle=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set 'repmgr.agent.dcs.backend=etcd' --set 'repmgr.agent.dcs.etcd.endpoints={https://e:2379}' 2>&1)
assert_not_contains "bundled etcd: not rendered when etcd.enabled=false (BYO)" "${agent_byo_nobundle}" "test-pg-etcd-headless"
# bundled etcd ships an ingress NetworkPolicy (plaintext etcd must not be open
# namespace-wide): agent (postgresql) on the client port + the peer mesh, default on.
agent_etcd_np2=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set 'repmgr.agent.dcs.backend=etcd' --set 'etcd.enabled=true' \
  --show-only charts/etcd/templates/networkpolicy.yaml 2>&1)
assert_contains "bundled etcd: ships an ingress NetworkPolicy" "${agent_etcd_np2}" "kind: NetworkPolicy"
assert_contains "bundled etcd: NP admits the agent (postgresql) on the client port" "${agent_etcd_np2}" "app.kubernetes.io/component: postgresql"
assert_not_contains "bundled etcd: no namespaceSelector without allowedClients" "${agent_etcd_np2}" "namespaceSelector"
# allowedClients: cross-namespace client allow-list for a shared/standalone etcd
# (#183); the bundled subchart and the standalone chart share the template. Render
# two entries via the bundled path (proves the re-vendored subchart carries it):
# [0] default podSelector, [1] an explicit custom podSelector.
etcd_allow=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set 'repmgr.agent.dcs.backend=etcd' --set 'etcd.enabled=true' \
  --set 'etcd.networkPolicy.allowedClients[0].namespace=backend' \
  --set 'etcd.networkPolicy.allowedClients[1].namespace=sentry' \
  --set 'etcd.networkPolicy.allowedClients[1].podSelector.app\.kubernetes\.io/instance=sentry-pg' \
  --show-only charts/etcd/templates/networkpolicy.yaml 2>&1)
# both entries render (the range loop) -- exactly two namespaceSelectors
assert_contains "bundled etcd: allowedClients first namespace renders" "${etcd_allow}" "kubernetes.io/metadata.name: backend"
assert_contains "bundled etcd: allowedClients second namespace renders" "${etcd_allow}" "kubernetes.io/metadata.name: sentry"
ac_ns_count=$(printf '%s\n' "${etcd_allow}" | grep -c "kubernetes.io/metadata.name:")
assert_eq "bundled etcd: exactly two allowedClients namespaceSelectors" "2" "${ac_ns_count}"
# default podSelector branch -- scoped to the FIRST entry (not a doc-wide grep that
# would also match the built-in same-release rule and the peer mesh)
ac_default=$(printf '%s\n' "${etcd_allow}" | grep -A5 "kubernetes.io/metadata.name: backend")
assert_contains "bundled etcd: entry without podSelector defaults to the postgresql component" "${ac_default}" "app.kubernetes.io/component: postgresql"
# custom podSelector branch -- scoped to the SECOND entry; the default must NOT fire there
ac_custom=$(printf '%s\n' "${etcd_allow}" | grep -A5 "kubernetes.io/metadata.name: sentry")
assert_contains "bundled etcd: custom podSelector is used verbatim" "${ac_custom}" "app.kubernetes.io/instance: sentry-pg"
assert_not_contains "bundled etcd: custom entry does not also get the default component label" "${ac_custom}" "component: postgresql"
# standalone etcd chart (now published on its own): allowedClients renders, and a
# missing namespace fails fast with the required-guard message (not just any error).
etcd_standalone=$(helm template platform-etcd "${SCRIPT_DIR}/../../etcd" \
  --set 'networkPolicy.allowedClients[0].namespace=backend' \
  --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "standalone etcd: allowedClients namespaceSelector renders" "${etcd_standalone}" "kubernetes.io/metadata.name: backend"
etcd_allow_err=$(helm template platform-etcd "${SCRIPT_DIR}/../../etcd" \
  --set 'networkPolicy.allowedClients[0].podSelector.foo=bar' 2>&1 || true)
assert_contains "standalone etcd: missing namespace fails with the required-guard message" "${etcd_allow_err}" "allowedClients\[\].namespace is required"

# etcd transport TLS (#184): client + peer TLS from a BYO Secret, mutual auth, and
# exec health probes. Default (off) must stay byte-stable; on must flip every URL to
# https, mount the cert Secret, and require existingSecret.
etcd_tls=$(helm template e "${SCRIPT_DIR}/../../etcd" \
  --set tls.enabled=true --set tls.existingSecret=etcd-server-tls \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "etcd TLS: client URLs are https" "${etcd_tls}" "value: https://0.0.0.0:2379"
assert_contains "etcd TLS: peer mesh URLs are https in initial-cluster" "${etcd_tls}" "https://e-etcd-0.e-etcd-headless"
assert_contains "etcd TLS: client cert-file env" "${etcd_tls}" "value: /etc/etcd/tls/tls.crt"
# assert the VALUE (true), not just the env name -- the name renders regardless of the setting
cca_on=$(printf '%s\n' "${etcd_tls}" | grep -A1 "name: ETCD_CLIENT_CERT_AUTH" | grep "value:")
assert_contains "etcd TLS: client-cert-auth (mutual TLS) on by default" "${cca_on}" 'value: "true"'
assert_contains "etcd TLS: peer cert-file env" "${etcd_tls}" "name: ETCD_PEER_CERT_FILE"
# clientCertAuth=false (encrypt-only): the value flips to false
etcd_tls_nocca=$(helm template e "${SCRIPT_DIR}/../../etcd" \
  --set tls.enabled=true --set tls.existingSecret=s --set tls.clientCertAuth=false \
  --show-only templates/statefulset.yaml 2>&1)
cca_off=$(printf '%s\n' "${etcd_tls_nocca}" | grep -A1 "name: ETCD_CLIENT_CERT_AUTH" | grep "value:")
assert_contains "etcd TLS: client-cert-auth can be disabled (encrypt-only)" "${cca_off}" 'value: "false"'
# peer.enabled=false: client URLs stay https but the peer mesh stays http (mixed scheme)
etcd_tls_nopeer=$(helm template e "${SCRIPT_DIR}/../../etcd" \
  --set tls.enabled=true --set tls.existingSecret=s --set tls.peer.enabled=false \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "etcd TLS: client URLs https with peer TLS off" "${etcd_tls_nopeer}" "value: https://0.0.0.0:2379"
assert_contains "etcd TLS: peer mesh stays http with peer TLS off" "${etcd_tls_nopeer}" "e-etcd-0=http://e-etcd-0.e-etcd-headless"
assert_not_contains "etcd TLS: no peer cert env with peer TLS off" "${etcd_tls_nopeer}" "ETCD_PEER_CERT_FILE"
assert_contains "etcd TLS: health probe uses etcdctl with the certs" "${etcd_tls}" "/usr/local/bin/etcdctl"
assert_contains "etcd TLS: cert Secret mounted" "${etcd_tls}" 'secretName: "etcd-server-tls"'
# peer secret defaults to the server secret -- one mount, no separate peer volume
assert_not_contains "etcd TLS: no separate peer volume when peer reuses the server secret" "${etcd_tls}" "etcd-peer-tls"
# a distinct peer secret mounts separately
etcd_tls_peer=$(helm template e "${SCRIPT_DIR}/../../etcd" \
  --set tls.enabled=true --set tls.existingSecret=etcd-server-tls \
  --set tls.peer.existingSecret=etcd-peer-tls --show-only templates/statefulset.yaml 2>&1)
assert_contains "etcd TLS: distinct peer Secret mounts separately" "${etcd_tls_peer}" 'secretName: "etcd-peer-tls"'
# default render (TLS off) is byte-stable: no https, no cert env, no etcdctl probe
etcd_plain=$(helm template e "${SCRIPT_DIR}/../../etcd" --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "etcd TLS off: no https URLs" "${etcd_plain}" "https://"
assert_not_contains "etcd TLS off: no cert env" "${etcd_plain}" "ETCD_CERT_FILE"
# fail-fast: tls.enabled without a Secret
etcd_tls_nosecret_rc=0
helm template e "${SCRIPT_DIR}/../../etcd" --set tls.enabled=true >/dev/null 2>&1 || etcd_tls_nosecret_rc=$?
assert_eq "etcd TLS: tls.enabled without existingSecret fails fast" "1" "$([ "${etcd_tls_nosecret_rc}" -ne 0 ] && echo 1 || echo 0)"
# parent wiring: bundled etcd with TLS -> agent connects over https; missing the
# agent client cert under client-cert-auth fails fast.
agent_etcd_tls=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.dcs.backend=etcd --set etcd.enabled=true \
  --set etcd.tls.enabled=true --set etcd.tls.existingSecret=etcd-server-tls \
  --set repmgr.agent.dcs.etcd.tls.secretName=etcd-client-tls \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "bundled etcd TLS: agent endpoint is https" "${agent_etcd_tls}" 'value: "https://test-pg-etcd:2379"'
agent_etcd_tls_nocert_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.dcs.backend=etcd --set etcd.enabled=true \
  --set etcd.tls.enabled=true --set etcd.tls.existingSecret=etcd-server-tls \
  --show-only templates/statefulset.yaml >/dev/null 2>&1 || agent_etcd_tls_nocert_rc=$?
assert_eq "bundled etcd TLS: missing agent client cert fails fast" "1" "$([ "${agent_etcd_tls_nocert_rc}" -ne 0 ] && echo 1 || echo 0)"

# etcd RBAC (#184): per-tenant key-prefix isolation via a CN-keyed bootstrap Job.
etcd_rbac=$(helm template platform-etcd "${SCRIPT_DIR}/../../etcd" \
  --set tls.enabled=true --set tls.existingSecret=etcd-server-tls \
  --set rbac.enabled=true --set rbac.adminSecret=etcd-admin-tls \
  --set 'rbac.tenants[0].commonName=backend-pg' --set 'rbac.tenants[0].prefix=/pg-ha/backend/' \
  --set 'rbac.tenants[1].commonName=sentry-pg' --set 'rbac.tenants[1].prefix=/pg-ha/sentry/' \
  --show-only templates/rbac-bootstrap-job.yaml 2>&1)
assert_contains "etcd RBAC: bootstrap Job renders" "${etcd_rbac}" "kind: Job"
assert_contains "etcd RBAC: runs as a post-install/upgrade hook" "${etcd_rbac}" "post-install,post-upgrade"
# the etcd image is distroless, so the Job runs the agent subcommand, not a shell/etcdctl
assert_contains "etcd RBAC: runs pg-ha-agent rbac-bootstrap" "${etcd_rbac}" "rbac-bootstrap"
assert_contains "etcd RBAC: uses the agent (HA) image, not the etcd image" "${etcd_rbac}" "cagriekin/pg-ha:"
# tenants travel as a JSON env (commonName/prefix); the value is YAML-quoted, so
# match on the unescaped tokens rather than the escaped-quote punctuation.
assert_contains "etcd RBAC: tenants env is JSON" "${etcd_rbac}" "ETCD_RBAC_TENANTS"
assert_contains "etcd RBAC: JSON carries commonName/prefix keys" "${etcd_rbac}" "commonName"
assert_contains "etcd RBAC: first tenant CN + prefix present" "${etcd_rbac}" "backend-pg"
assert_contains "etcd RBAC: first tenant prefix present" "${etcd_rbac}" "/pg-ha/backend/"
assert_contains "etcd RBAC: second tenant present" "${etcd_rbac}" "sentry-pg"
assert_contains "etcd RBAC: root CN env" "${etcd_rbac}" "ETCD_RBAC_ROOT_CN"
assert_contains "etcd RBAC: connects to etcd over https" "${etcd_rbac}" 'value: "https://platform-etcd-etcd:2379"'
assert_contains "etcd RBAC: admin cert mounted" "${etcd_rbac}" 'secretName: "etcd-admin-tls"'
# the etcd image (distroless) is NOT used for the Job (no shell there)
assert_not_contains "etcd RBAC: Job does not use the distroless etcd image" "${etcd_rbac}" "quay.io/coreos/etcd"
# default off: the bootstrap Job is absent from the full render (--show-only would
# error on an empty template and leak the filename, so render the whole chart).
etcd_norbac=$(helm template platform-etcd "${SCRIPT_DIR}/../../etcd" 2>&1)
assert_not_contains "etcd RBAC: no Job when disabled" "${etcd_norbac}" "rbac-bootstrap"
# fail-fast: rbac without tls, and rbac+tls without adminSecret
etcd_rbac_notls_rc=0
helm template e "${SCRIPT_DIR}/../../etcd" --set rbac.enabled=true --set rbac.adminSecret=a >/dev/null 2>&1 || etcd_rbac_notls_rc=$?
assert_eq "etcd RBAC: rbac.enabled without tls fails fast" "1" "$([ "${etcd_rbac_notls_rc}" -ne 0 ] && echo 1 || echo 0)"
etcd_rbac_noadmin_rc=0
helm template e "${SCRIPT_DIR}/../../etcd" --set tls.enabled=true --set tls.existingSecret=s --set rbac.enabled=true >/dev/null 2>&1 || etcd_rbac_noadmin_rc=$?
assert_eq "etcd RBAC: rbac.enabled without adminSecret fails fast" "1" "$([ "${etcd_rbac_noadmin_rc}" -ne 0 ] && echo 1 || echo 0)"
# empty tenants must fail fast: enabling auth with only root would lock every
# CN-authenticated agent out of the keyspace (review #1).
etcd_rbac_notenants_rc=0
helm template e "${SCRIPT_DIR}/../../etcd" --set tls.enabled=true --set tls.existingSecret=s \
  --set rbac.enabled=true --set rbac.adminSecret=a >/dev/null 2>&1 || etcd_rbac_notenants_rc=$?
assert_eq "etcd RBAC: rbac.enabled with no tenants fails fast (avoids agent lockout)" "1" "$([ "${etcd_rbac_notenants_rc}" -ne 0 ] && echo 1 || echo 0)"
# fail-fast on contradictory etcd config (bundled deployed but unused)
etcd_orphan_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" --set 'etcd.enabled=true' >/dev/null 2>&1 || etcd_orphan_rc=$?
assert_eq "bundled etcd: enabled without the etcd backend fails fast" "1" "$([ "${etcd_orphan_rc}" -ne 0 ] && echo 1 || echo 0)"
etcd_both_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set 'repmgr.agent.dcs.backend=etcd' --set 'etcd.enabled=true' --set 'repmgr.agent.dcs.etcd.endpoints={https://e:2379}' >/dev/null 2>&1 || etcd_both_rc=$?
assert_eq "bundled etcd: enabled + external endpoints fails fast" "1" "$([ "${etcd_both_rc}" -ne 0 ] && echo 1 || echo 0)"

# postgresql PDB: maxUnavailable + unhealthyPodEvictionPolicy (the 1.0.0 default
# change), NOT minAvailable. Applies in both modes (base values).
pdb=$(helm template test-pg "${CHART_DIR}" --show-only templates/pdb-postgresql.yaml 2>&1)
assert_contains "pdb: postgresql uses maxUnavailable: 1" "${pdb}" "maxUnavailable: 1"
assert_contains "pdb: postgresql sets unhealthyPodEvictionPolicy: AlwaysAllow" "${pdb}" "unhealthyPodEvictionPolicy: AlwaysAllow"
assert_not_contains "pdb: postgresql no longer uses minAvailable" "${pdb}" "minAvailable"

# #161: pgpool PDB uses maxUnavailable (not minAvailable: 1) so a single-replica
# pgpool can still be evicted on a node drain instead of wedging it forever.
pdb_pgpool=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --show-only templates/pdb-pgpool.yaml 2>&1)
assert_contains "#161: pgpool PDB uses maxUnavailable: 1" "${pdb_pgpool}" "maxUnavailable: 1"
assert_contains "#161: pgpool PDB sets unhealthyPodEvictionPolicy: AlwaysAllow" "${pdb_pgpool}" "unhealthyPodEvictionPolicy: AlwaysAllow"
assert_not_contains "#161: pgpool PDB no longer uses minAvailable" "${pdb_pgpool}" "minAvailable"
# #161: an explicit minAvailable override must render ONE field, never both (the API
# rejects a PDB with both min+maxUnavailable). minAvailable wins over the default maxUnavailable.
pdb_override=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --set pgpool.podDisruptionBudget.minAvailable=1 --show-only templates/pdb-pgpool.yaml 2>&1)
assert_contains "#161: explicit minAvailable override is honored" "${pdb_override}" "minAvailable: 1"
assert_not_contains "#161: PDB never renders both minAvailable and maxUnavailable" "${pdb_override}" "maxUnavailable"

# values-cloud.yaml preset: 3-node, hard zone spread, managed-cloud lease timings.
# Off by default (base renders no DoNotSchedule spread).
cloud=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/../values-cloud.yaml" --show-only templates/statefulset.yaml 2>&1)
assert_contains "cloud preset: 3-node cluster (replicas: 3)" "${cloud}" "replicas: 3"
assert_contains "cloud preset: hard zone topologySpread" "${cloud}" "whenUnsatisfiable: DoNotSchedule"
assert_contains "cloud preset: managed-cloud lease timing (30s)" "${cloud}" 'value: "30s"'
base_sts_spread=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "cloud preset: hard zone spread off by default" "${base_sts_spread}" "whenUnsatisfiable: DoNotSchedule"

# #286: repmgrd is gone -- the HA render must carry neither sidecar, in any mode.
default_sts=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-repmgr.yaml" \
  --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "#286: no repmgrd container in any render" "${default_sts}" "name: repmgrd"
assert_not_contains "#286: no service-updater container in any render" "${default_sts}" "name: service-updater"
assert_contains "#286: the HA arm runs the agent entrypoint" "${default_sts}" '"/usr/local/bin/entrypoint.sh", "agent"'

# #286: the removed repmgrd keys fail the render rather than being silently ignored --
# a values file still pinning failoverMode: repmgrd must not quietly deploy an agent.
for removed in repmgr.failoverMode=repmgrd repmgr.failoverMode=agent \
               repmgr.serviceUpdater.resources.requests.cpu=50m \
               repmgr.monitoringHistoryDays=7 pgpool.autoFailback=true; do
  removed_rc=0
  removed_out=$(helm template test-pg "${CHART_DIR}" --set "${removed}" 2>&1) || removed_rc=$?
  assert_eq "#286: ${removed%%=*} is rejected at render time" "1" "$([ "${removed_rc}" -ne 0 ] && echo 1 || echo 0)"
  assert_contains "#286: ${removed%%=*} rejection names the 2.0.0 removal" "${removed_out}" "removed in chart 2.0.0"
done
# The repmgrd rejection must point at the immutable-field consequence, since deleting the
# key silently flips podManagementPolicy on an existing StatefulSet.
repmgrd_msg=$(helm template test-pg "${CHART_DIR}" --set repmgr.failoverMode=repmgrd 2>&1 || true)
assert_contains "#286: repmgrd rejection warns about podManagementPolicy" "${repmgrd_msg}" "IMMUTABLE"

# values.schema.json: enum guards reject typos at template/install time.
schema_bad_dcs_rc=0
helm template test-pg "${CHART_DIR}" --set repmgr.agent.dcs.backend=zookeeper >/dev/null 2>&1 || schema_bad_dcs_rc=$?
assert_eq "schema: invalid dcs.backend rejected" "1" "$([ "${schema_bad_dcs_rc}" -ne 0 ] && echo 1 || echo 0)"

# rbac grants configmap access for the marker
rbac_repmgr=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-repmgr.yaml" \
  --show-only templates/rbac.yaml 2>&1)
assert_contains "su #125: rbac grants configmaps verbs" "${rbac_repmgr}" "configmaps"
# The marker stays runtime-owned (the agent creates/updates it through the API), not a
# helm template, so a helm upgrade / ArgoCD sync cannot reset the highwater. The write
# path is Go now -- internal/k8s/marker.go, covered by its own tests.
# Anchored with $, not a literal \n (#298 review fix): grep's BRE treats \n as the letter n,
# so the old needle "test-pg-primary\n" could never match anything and the guard was dead --
# a template regression rendering the runtime-owned marker (letting a helm upgrade / ArgoCD
# sync reset the timeline highwater, the #125/#286 hazard) would have passed unnoticed.
assert_not_contains "#286: no marker ConfigMap rendered by helm" "${repmgr}" "name: test-pg-primary$"

# --- #171/#173/#174/#138/#140: behaviour that moved into the agent with #286 ---
# These were behavioural unit tests of shell functions extracted from the rendered
# service-updater ConfigMap. That ConfigMap and its script are gone; the same logic now
# lives in Go and is tested there:
#   - read_marker / evaluate_lone_primary corrupt-vs-absent marker, fail-closed on an
#     unreadable timeline, equal-timeline split-brain (#174/#173/#171)
#       -> internal/k8s/marker.go, internal/reconcile
#   - LAST_MASTER seeding from the live write-Service selector (#138)
#       -> the agent reconciles Service selectors from the Lease every tick, so there is
#          no cross-restart process state to seed
#   - pg-role labeling of non-master pods: standby only when actually in recovery,
#     orphan when not, untouched when unreachable (#140)
#       -> internal/k8s (role labeling), covered by its own tests
# What the chart still owns -- that the marker is runtime-owned rather than templated,
# and that the RBAC verbs exist for it -- is asserted above.

# Test: repmgr disabled does not render preStop or terminationGracePeriodSeconds
assert_not_contains "minimal: no preStop hook" "${minimal}" "preStop:"
assert_not_contains "minimal: no terminationGracePeriodSeconds" "${minimal}" "terminationGracePeriodSeconds"

# Test: helm lint with backup test values
lint_output=$(helm lint "${CHART_DIR}" -f "${SCRIPT_DIR}/values-backup-test.yaml" 2>&1) && lint_rc=0 || lint_rc=$?
assert_eq "helm lint with backup test values passes" "0" "${lint_rc}"

# --- Backup CronJob Tests ---

# Test: backup cronjob renders with activeDeadlineSeconds and backoffLimit
backup_cronjob=$(helm template test-pg "${CHART_DIR}" \
  --set backup.enabled=true \
  --set backup.s3.endpoint=https://s3.test \
  --set backup.s3.bucket=test \
  --set backup.existingSecret.name=test-secret \
  --show-only templates/backup-cronjob.yaml 2>&1)
assert_contains "backup: activeDeadlineSeconds present" "${backup_cronjob}" "activeDeadlineSeconds: 3600"
assert_contains "backup: backoffLimit present" "${backup_cronjob}" "backoffLimit: 1"
# Test: backup configmap has pg_restore verification
backup_configmap=$(helm template test-pg "${CHART_DIR}" \
  --set backup.enabled=true \
  --set backup.s3.endpoint=https://s3.test \
  --set backup.s3.bucket=test \
  --set backup.existingSecret.name=test-secret \
  --show-only templates/backup-configmap.yaml 2>&1)
assert_contains "backup: pg_restore verification present" "${backup_configmap}" "pg_restore --list"
# #119: the verify streams the dump to pg_restore (no unbounded /tmp buffer that could
# fill the node on a large DB).
assert_contains "#119: backup verify is streamed to pg_restore" "${backup_configmap}" "| pg_restore --list"
assert_not_contains "#119: backup verify does not buffer the dump to /tmp" "${backup_configmap}" "verify_backup.dump"
# #230: the integrity check must inspect BOTH ends of the pipe via PIPESTATUS, not rely
# on pipefail. pg_restore --list closes the stream after the TOC, so on any dump > the
# ~64 KB pipe buffer rclone cat is SIGPIPE-killed (141) and bare pipefail would abort the Job
# before publishing. The fix disables errexit+pipefail around the pipe so it can require
# pg_restore success while tolerating ONLY rclone cat's SIGPIPE -- a real rclone cat read error
# stays fatal -- and so the diagnostics run instead of being skipped by set -e at the pipe.
# Needles are regex-safe (assert_contains greps as BRE): escaped brackets, no ${ }.
assert_contains "#230: integrity check snapshots both pipe statuses via PIPESTATUS" "${backup_configmap}" 'PIPESTATUS\[@\]'
assert_contains "#230: errexit+pipefail disabled around the integrity pipe" "${backup_configmap}" "set +o pipefail +e"
# ...and both are restored afterward, so the rest of backup.sh keeps its fail-fast
# behavior (the disable is scoped to the integrity pipe only).
assert_contains "#230: errexit+pipefail restored after the integrity pipe" "${backup_configmap}" "set -e -o pipefail"
# The consumer (pg_restore) must succeed...
assert_contains "#230: pg_restore (consumer) failure is fatal" "${backup_configmap}" "rc_restore"
# ...and a non-SIGPIPE rclone cat (producer) failure stays fatal -- only 141 is tolerated.
assert_contains "#230: only rclone cat SIGPIPE (141) is tolerated, other producer failures fatal" "${backup_configmap}" "ne 141"
# #143: dumps are namespaced per release and retention is scoped to this release's
# own dump objects, so a shared bucket/prefix can never delete another release's backups.
# needles are regex-safe (assert_contains greps as a regex): avoid the *. in backup_*.dump
assert_contains "backup #143: dump path namespaced per release (fullname)" "${backup_configmap}" 'S3_DIR="${S3_BUCKET}/${S3_PREFIX%/}/test-pg"'
assert_contains "backup #143: listing/deletion scoped to the release subpath + name filter" "${backup_configmap}" 'rclone delete "s3:${S3_DIR}/" --max-depth 1 --include '"'"'backup_'
assert_not_contains "backup #143: retention not run over the bare shared prefix" "${backup_configmap}" 'rclone delete "s3:${S3_BUCKET}/${S3_PREFIX}/"'
# #167 + #221 + #353: S3 credentials must not appear in argv (/proc/<pid>/cmdline) and
# must reach the SigV4 signer RAW -- a percent-encoded secret (the #221 bug for keys with
# '/' or '+') fails every upload with a signature mismatch. rclone takes the remote from
# RCLONE_CONFIG_S3_* environment variables, exported straight from the Secret-backed env.
assert_contains_literal "backup #221: the secret is exported raw into rclone's environment" "${backup_configmap}" 'export RCLONE_CONFIG_S3_SECRET_ACCESS_KEY="$S3_SECRET_KEY"'
assert_contains_literal "backup #221: ... and the access key with it" "${backup_configmap}" 'export RCLONE_CONFIG_S3_ACCESS_KEY_ID="$S3_ACCESS_KEY"'
assert_not_contains "backup #167: the secret never appears in an rclone argv" "${backup_configmap}" 'rclone .*S3_SECRET_KEY'
assert_not_contains "backup #221: the secret is never percent-encoded" "${backup_configmap}" 'urlencode\|json_escape\|MC_HOST'
assert_contains_literal "backup #353: no rclone config file is read or written" "${backup_configmap}" 'export RCLONE_CONFIG=/dev/null'
# The block above renders validation disabled, so it only exercises backup.sh.
# validate.sh shares the credential path and must not silently regress to the
# MC_HOST URL -- render it and assert the same contract over just that script.
backup_val_configmap=$(helm template test-pg "${CHART_DIR}" \
  --set backup.enabled=true \
  --set backup.validation.enabled=true \
  --set backup.s3.endpoint=https://s3.test \
  --set backup.s3.bucket=test \
  --set backup.existingSecret.name=test-secret \
  --show-only templates/backup-configmap.yaml 2>&1)
validate_sh=$(printf '%s\n' "${backup_val_configmap}" | sed -n '/validate.sh: |/,$p')
assert_contains_literal "validate #221: the secret is exported raw into rclone's environment" "${validate_sh}" 'export RCLONE_CONFIG_S3_SECRET_ACCESS_KEY="$S3_SECRET_KEY"'
assert_not_contains "validate #167: the secret never appears in an rclone argv" "${validate_sh}" 'rclone .*S3_SECRET_KEY'
assert_not_contains "validate #221: the secret is never percent-encoded" "${validate_sh}" 'urlencode\|json_escape\|MC_HOST'
# #159: stage the dump to a .tmp object and publish (rclone moveto) to the canonical name only
# after integrity verification, so a truncated dump never sits at backup_<ts>.dump.
assert_contains "backup #159: pg_dump streams to the staging object" "${backup_configmap}" 'rclone rcat "s3:${S3_TMP}"'
assert_contains "backup #159: verified dump published with rclone moveto" "${backup_configmap}" 'rclone moveto "s3:${S3_TMP}" "s3:${S3_PATH}"'
assert_contains "backup #159: staging removed on failure (EXIT trap)" "${backup_configmap}" 'rclone deletefile "s3:${S3_TMP}"'
assert_not_contains "backup #159: pg_dump no longer streams directly to the canonical name" "${backup_configmap}" 'pg_dump -Fc -h "$POSTGRES_HOST" -U "$POSTGRES_USER" -d "$POSTGRES_DB" | rclone rcat "s3:${S3_PATH}"'

assert_contains "backup: pod has runAsNonRoot" "${backup_cronjob}" "runAsNonRoot: true"
assert_contains "backup: container has allowPrivilegeEscalation false" "${backup_cronjob}" "allowPrivilegeEscalation: false"

# #166: pods that make no Kubernetes API calls must not mount an SA token; the repmgr
# StatefulSet (agent/service-updater DO call the API) must keep its token.
assert_contains "#166: backup pod disables SA token automount" "${backup_cronjob}" "automountServiceAccountToken: false"
pgpool_deploy166=$(helm template test-pg "${CHART_DIR}" --set pgpool.enabled=true --show-only templates/pgpool-deployment.yaml 2>&1)
assert_contains "#166: pgpool pod disables SA token automount" "${pgpool_deploy166}" "automountServiceAccountToken: false"
exporter_deploy166=$(helm template test-pg "${CHART_DIR}" --set prometheusExporter.enabled=true --show-only templates/prometheus-exporter-deployment.yaml 2>&1)
assert_contains "#166: exporter pod disables SA token automount" "${exporter_deploy166}" "automountServiceAccountToken: false"
sts_agent166=$(helm template test-pg "${CHART_DIR}" --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "#166: repmgr StatefulSet keeps its SA token (agent needs the API)" "${sts_agent166}" "automountServiceAccountToken"
sts_standalone166=$(helm template test-pg "${CHART_DIR}" --set repmgr.enabled=false --set postgresql.replicaCount=0 --show-only templates/statefulset.yaml 2>&1)
assert_contains "#166: standalone StatefulSet disables SA token automount" "${sts_standalone166}" "automountServiceAccountToken: false"

# #199: the agent is the SINGLE author of pg_hba.conf -- the md5-first compat layer and the
# md5->scram re-hash live there. A postStart md5 block doing the same thing would race the
# agent and leave rejoined standbys SCRAM-only, so none may appear in any render (#286).
assert_not_contains "#199: no postStart md5-fallback awk" "${sts_agent166}" "md5 fallback applied"
assert_not_contains "#199: no postStart md5->scram re-hash" "${sts_agent166}" "fix_user_auth"
assert_contains "#199: MIGRATE_LEGACY_MD5_USERS reaches the agent" "${sts_agent166}" "MIGRATE_LEGACY_MD5_USERS"
# #199 + #144: user pgHba in agent mode flows through the agent (POSTGRESQL_PGHBA env),
# not the postStart insert (which now runs only in repmgrd mode).
sts_agent_hba=$(helm template test-pg "${CHART_DIR}" --set 'postgresql.pgHba[0]=host all custom 10.1.2.3/32 reject' --show-only templates/statefulset.yaml 2>&1)
assert_contains "#199: agent receives user pgHba via POSTGRESQL_PGHBA env" "${sts_agent_hba}" "host all custom 10.1.2.3/32 reject"
assert_not_contains "#199: agent mode drops the postStart user-pgHba insert" "${sts_agent_hba}" "user pgHba entries"

# Test: backup cronjob respects custom activeDeadlineSeconds
backup_custom=$(helm template test-pg "${CHART_DIR}" \
  --set backup.enabled=true \
  --set backup.s3.endpoint=https://s3.test \
  --set backup.s3.bucket=test \
  --set backup.existingSecret.name=test-secret \
  --set backup.activeDeadlineSeconds=7200 \
  --set backup.backoffLimit=3 \
  --show-only templates/backup-cronjob.yaml 2>&1)
assert_contains "backup: custom activeDeadlineSeconds" "${backup_custom}" "activeDeadlineSeconds: 7200"
assert_contains "backup: custom backoffLimit" "${backup_custom}" "backoffLimit: 3"

# #31: opt-in backup-validation CronJob (restore the latest dump into a throwaway
# PostgreSQL in the Job pod and fail on a bad restore).
backup_val_args="--set backup.enabled=true --set backup.s3.endpoint=https://s3.test --set backup.s3.bucket=test --set backup.existingSecret.name=test-secret"
# default: validation off -> no CronJob, no validate.sh
backup_noval_cm=$(helm template test-pg "${CHART_DIR}" ${backup_val_args} --show-only templates/backup-configmap.yaml 2>&1)
assert_not_contains "#31: validate.sh absent when validation disabled" "${backup_noval_cm}" "validate.sh:"
backup_noval_cj=$(helm template test-pg "${CHART_DIR}" ${backup_val_args} 2>&1)
assert_not_contains "#31: no backup-validation CronJob when disabled" "${backup_noval_cj}" "backup-validation"
# enabled: CronJob + script render
backup_val_cj=$(helm template test-pg "${CHART_DIR}" ${backup_val_args} --set backup.validation.enabled=true --show-only templates/backup-validation-cronjob.yaml 2>&1)
assert_contains "#31: backup-validation CronJob present when enabled" "${backup_val_cj}" "name: test-pg-backup-validation"
assert_contains "#31: validation runs validate.sh" "${backup_val_cj}" "/scripts/validate.sh"
assert_contains "#31: validation makes no API calls (no SA token)" "${backup_val_cj}" "automountServiceAccountToken: false"
# runs initdb/postgres on the OFFICIAL postgres image (uid 999), so it must use the
# backup securityContext (999), not the repmgr-image uid 101 (which has no passwd
# entry in the official image -> initdb aborts). #shell-1 from the multi-pillar review.
assert_contains "#31: validation container runs as the official-postgres uid 999" "${backup_val_cj}" "runAsUser: 999"
assert_contains "#31: validation pod sets fsGroup 999 so initdb can write the emptyDir PGDATA" "${backup_val_cj}" "fsGroup: 999"
assert_contains "#31: validation schedule wired" "${backup_val_cj}" 'schedule: "0 3 \* \* 0"'
backup_val_cm=$(helm template test-pg "${CHART_DIR}" ${backup_val_args} --set backup.validation.enabled=true --show-only templates/backup-configmap.yaml 2>&1)
assert_contains "#31: validate.sh present when enabled" "${backup_val_cm}" "validate.sh:"
# Scope to the validate.sh stanza so these assert what validate.sh carries, not
# what backup.sh (in the same ConfigMap, with the identical S3_DIR line) carries.
validate_sh=$(printf '%s\n' "${backup_val_cm}" | sed -n '/validate.sh: |/,$p')
assert_contains "#31: validate.sh fails the Job on a bad restore (--exit-on-error)" "${validate_sh}" "pg_restore -h"
assert_contains "#31: validate.sh uses --exit-on-error" "${validate_sh}" "exit-on-error"
assert_contains "#31: validate.sh reads this release's scoped backup path" "${validate_sh}" 'S3_DIR="${S3_BUCKET}/${S3_PREFIX%/}/test-pg"'
# workdir emptyDir cap is configurable; default unbounded (emptyDir: {})
assert_contains "#31: workdir cap configurable" "$(helm template test-pg "${CHART_DIR}" ${backup_val_args} --set backup.validation.enabled=true --set backup.validation.workdirSizeLimit=10Gi --show-only templates/backup-validation-cronjob.yaml 2>&1)" "sizeLimit: 10Gi"

# #38: opt-in pgBackRest PITR restore-validation CronJob -- restores the repo into a
# throwaway PostgreSQL, replays WAL, validates, exits. Distinct from the #31 pg_dump
# validation (this exercises the pgbackrest repo + WAL archive, the real DR mechanism).
pgbr_args="--set pgbackrest.enabled=true --set repmgr.enabled=true --set pgbackrest.s3.endpoint=https://s3.test --set pgbackrest.s3.bucket=b --set pgbackrest.existingSecret.name=s3sec"
pgbr_noval=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} 2>&1)
assert_not_contains "#38: no pgbackrest-validation CronJob when disabled" "${pgbr_noval}" "component: pgbackrest-validation"
pgbr_val=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.validation.enabled=true --show-only templates/pgbackrest-validation-cronjob.yaml 2>&1)
assert_contains "#38: pgbackrest-validation CronJob present when enabled" "${pgbr_val}" "name: test-pg-pgbackrest-validation"
# Must restore into a THROWAWAY path, never the live data dir -- the whole safety premise.
assert_contains "#38: restores into a throwaway PGDATA (pg1-path override)" "${pgbr_val}" "name: PGBACKREST_PG1_PATH"
assert_contains "#38: throwaway path is /work, not the live /var/lib/postgresql/data" "${pgbr_val}" "value: /work/pgdata"
assert_not_contains "#38: never restores onto the live data directory" "${pgbr_val}" "/var/lib/postgresql/data/pgdata"
# The restore/validate program lives in the pgbackrest ConfigMap (mirrors #31), mounted
# and invoked by the CronJob -- assert the CronJob wires it...
assert_contains "#38: CronJob invokes the mounted validate.sh" "${pgbr_val}" "/scripts/validate.sh"
assert_contains "#38: CronJob mounts validate.sh from the configmap" "${pgbr_val}" "key: validate.sh"
# ...and assert the script content lives in the ConfigMap (gated on validation.enabled).
pgbr_script=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.validation.enabled=true --show-only templates/pgbackrest-configmap.yaml 2>&1)
pgbr_noscript=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --show-only templates/pgbackrest-configmap.yaml 2>&1)
assert_not_contains "#38: validate.sh absent from the configmap when validation disabled" "${pgbr_noscript}" "validate.sh:"
assert_contains "#38: validate.sh present in the configmap when enabled" "${pgbr_script}" "validate.sh:"
assert_contains "#38: script runs pgbackrest restore" "${pgbr_script}" "pgbackrest --stanza="
assert_contains "#38: script starts a socket-only throwaway postgres (no network listener)" "${pgbr_script}" "listen_addresses=''"
# Safety: the promoted throwaway must NOT push its WAL into the production repo.
assert_contains "#38: script disables archive_mode so the throwaway never pollutes the prod repo" "${pgbr_script}" "archive_mode=off"
assert_contains "#38: script polls until recovery promotes to read-write" "${pgbr_script}" "pg_is_in_recovery()"
assert_contains "#38: script strips the unmountable include_dir to avoid a startup FATAL" "${pgbr_script}" "include_dir = '/etc/postgresql/conf.d'"
assert_contains "#38: script puts the PG bin dir on PATH (pg_ctl/psql are not on the default PATH)" "${pgbr_script}" "/usr/lib/postgresql"
# Runs from the HA image (has pgbackrest + matching PG major), as the repmgr SA
# (workload identity for keyType=auto), with no API token.
assert_contains "#38: uses the HA image" "${pgbr_val}" "cagriekin/pg-ha"
assert_contains "#38: reuses the postgresql/repmgr ServiceAccount (workload identity)" "${pgbr_val}" "serviceAccountName: test-pg-repmgr"
assert_contains "#38: makes no API calls (no SA token)" "${pgbr_val}" "automountServiceAccountToken: false"
assert_contains "#38: keyType=shared wires the static S3 key from the secret" "${pgbr_val}" "name: PGBACKREST_REPO1_S3_KEY"
assert_contains "#38: schedule wired" "${pgbr_val}" 'schedule: "0 4 \* \* 0"'
assert_contains "#38: concurrencyPolicy inherited from pgbackrest.cronjob" "${pgbr_val}" "concurrencyPolicy: Forbid"
assert_contains "#38: workdir cap configurable" "$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.validation.enabled=true --set pgbackrest.validation.workdirSizeLimit=20Gi --show-only templates/pgbackrest-validation-cronjob.yaml 2>&1)" "sizeLimit: 20Gi"
pgbr_val_limits=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.validation.enabled=true --set pgbackrest.validation.activeDeadlineSeconds=7200 --set pgbackrest.validation.backoffLimit=3 --show-only templates/pgbackrest-validation-cronjob.yaml 2>&1)
assert_contains "#38: activeDeadlineSeconds override wired" "${pgbr_val_limits}" "activeDeadlineSeconds: 7200"
assert_contains "#38: backoffLimit override wired" "${pgbr_val_limits}" "backoffLimit: 3"
# keyType=auto must NOT emit static keys (relies on the SA's workload identity).
pgbr_val_auto=$(helm template test-pg "${CHART_DIR}" --set pgbackrest.enabled=true --set repmgr.enabled=true --set pgbackrest.s3.endpoint=https://s3.test --set pgbackrest.s3.bucket=b --set pgbackrest.s3.keyType=auto --set pgbackrest.validation.enabled=true --show-only templates/pgbackrest-validation-cronjob.yaml 2>&1)
assert_not_contains "#38: keyType=auto emits no static S3 key env" "${pgbr_val_auto}" "PGBACKREST_REPO1_S3_KEY"
# PITR target wiring + the guard that target is required once a targetType is set.
pgbr_val_pitr=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.validation.enabled=true --set pgbackrest.validation.targetType=time --set-string 'pgbackrest.validation.target=2026-06-26 03:00:00+00' --show-only templates/pgbackrest-validation-cronjob.yaml 2>&1)
assert_contains "#38: PITR target value wired into the env" "${pgbr_val_pitr}" "2026-06-26 03:00:00+00"
# A targeted restore must promote, not pause: default recovery_target_action is `pause`.
assert_contains "#38: targeted restore promotes (not pause)" "${pgbr_script}" "target-action=promote"

# Run the rendered validate.sh against shims. pgBackRest's restore chmods the existing target
# directory to the mode recorded in the backup manifest (restoreCleanMode, clean.c.inc), so
# the throwaway PGDATA is whatever mode the live one had when the backup was taken. The
# pgbackrest shim models that. The pg_ctl shim refuses to start like checkDataDir() does
# (miscinit.c: FATAL when the mode has group-write or any other-bits) and models
# `pg_ctl status` as "not running" once it has refused.
# The script prepends the newest /usr/lib/postgresql/*/bin to PATH, which would put a host
# PostgreSQL (GitHub's ubuntu runners ship one there) ahead of the shims, so that glob is
# redirected to a shim bin dir laid out the same way.
val_shim_dir=$(mktemp -d)
val_pg_bin="${val_shim_dir}/postgresql/16/bin"
mkdir -p "${val_pg_bin}"
awk '/^  validate.sh: \|$/{f=1;next} f && /^  [^ ]/{exit} f{sub(/^    /,""); print}' <<< "${pgbr_script}" \
  | sed -e "s#^WORK=/work\$#WORK=${val_shim_dir}/work#" \
        -e "s#/usr/lib/postgresql/\*/bin/#${val_shim_dir}/postgresql/*/bin/#" > "${val_shim_dir}/validate.sh"
assert_contains_literal "pgdata mode shim: the work dir is redirected to the scratch dir" "$(cat "${val_shim_dir}/validate.sh")" "WORK=${val_shim_dir}/work"
assert_not_contains "pgdata mode shim: the host PostgreSQL bin glob is redirected to the shims" "$(cat "${val_shim_dir}/validate.sh")" '/usr/lib/postgresql/\*/bin/'
cat > "${val_shim_dir}/pgbackrest" <<'SHIM'
#!/bin/bash
case "$*" in
  *" restore")
    printf "port = 5432\ninclude_dir = '/etc/postgresql/conf.d'\n" > "${PGDATA}/postgresql.conf"
    printf 'host all all all scram-sha-256\n' > "${PGDATA}/pg_hba.conf"
    chmod "${SHIM_MANIFEST_MODE}" "${PGDATA}" ;;
  *) echo "shim: unexpected pgbackrest $*" >&2; exit 99 ;;
esac
SHIM
cat > "${val_pg_bin}/pg_ctl" <<'SHIM'
#!/bin/bash
case "$*" in
  *" start")
    perms=$(ls -ld "${PGDATA}" | cut -c1-10)
    if [ -n "${SHIM_START_FAIL}" ] || [ "${perms:5:1}" != "-" ] || [ "${perms:7:3}" != "---" ]; then
      echo "FATAL:  data directory \"${PGDATA}\" has invalid permissions (${perms})" >> "${PGDATA}/startup.log"
      exit 1
    fi
    touch "${SHIM_STATE}/running" ;;
  *" status") [ -e "${SHIM_STATE}/running" ] || exit 3 ;;
  *" stop") rm -f "${SHIM_STATE}/running" ;;
  *) echo "shim: unexpected pg_ctl $*" >&2; exit 99 ;;
esac
SHIM
printf '#!/bin/bash\nexit 1\n' > "${val_pg_bin}/pg_controldata"
cat > "${val_pg_bin}/psql" <<'SHIM'
#!/bin/bash
case "$*" in
  *"pg_is_in_recovery"*) echo "f" ;;
  *"FROM pg_class"*) echo "3|10" ;;
  *) echo "shim: unexpected psql $*" >&2; exit 99 ;;
esac
SHIM
chmod +x "${val_shim_dir}/pgbackrest" "${val_pg_bin}/pg_ctl" "${val_pg_bin}/pg_controldata" "${val_pg_bin}/psql"
val_run() { # val_run <manifest-mode> [start-fail] -> sets val_rc, val_out
  rm -rf "${val_shim_dir}/work" "${val_shim_dir}/state"; mkdir -p "${val_shim_dir}/state"
  val_out=$(PATH="${val_shim_dir}:${PATH}" SHIM_MANIFEST_MODE="$1" SHIM_START_FAIL="${2:-}" SHIM_STATE="${val_shim_dir}/state" \
    PGBACKREST_STANZA=db POSTGRES_USER=postgres POSTGRES_DB=postgres \
    PGDATA="${val_shim_dir}/work/pgdata" PGBACKREST_PG1_PATH="${val_shim_dir}/work/pgdata" \
    PGBACKREST_LOG_PATH="${val_shim_dir}/work/log" PGBACKREST_LOCK_PATH="${val_shim_dir}/work/lock" \
    RECOVERY_TIMEOUT=1800 TARGET_TYPE="" TARGET="" \
    bash "${val_shim_dir}/validate.sh" 2>&1) && val_rc=0 || val_rc=$?
}
# A manifest recording a group-writable PGDATA (what the kubelet's fsGroup pass leaves on a
# directory: g+rwx plus setgid) must still start: the script owns the data directory mode.
val_run 2770
assert_eq "pgdata mode shim: a group-writable restored PGDATA is reset and the drill passes" "0" "${val_rc}"
assert_contains "pgdata mode shim: ... and reaches the validation query" "${val_out}" "Restore OK"
assert_eq "pgdata mode shim: ... with PGDATA at 0700 when postgres starts" "drwx------" "$(ls -ld "${val_shim_dir}/work/pgdata" | cut -c1-10)"
val_run 0755
assert_eq "pgdata mode shim: a world-readable restored PGDATA is reset too" "0" "${val_rc}"
val_run 0700
assert_eq "pgdata mode shim: a 0700 restored PGDATA still passes" "0" "${val_rc}"
# A postmaster that exits during startup fails the Job at once, saying so, not claiming a
# recoveryTimeout it never waited (the shim exits 3 from status; the loop must not sleep).
SECONDS=0
val_run 0700 yes
assert_eq "pgdata mode shim: a postmaster that exits during startup fails the drill" "1" "${val_rc}"
assert_contains "pgdata mode shim: ... reporting that it exited" "${val_out}" "exited before it promoted"
assert_not_contains "pgdata mode shim: ... not a recoveryTimeout it never waited" "${val_out}" "did not promote within"
assert_contains "pgdata mode shim: ... and printing the server log" "${val_out}" "has invalid permissions"
assert_eq "pgdata mode shim: ... without sleeping out the poll" "1" "$(( SECONDS < 5 ? 1 : 0 ))"
rm -rf "${val_shim_dir}"

# targetType set without target is rejected by the template fail guard (a schema if/then
# is not portable to helm 3.x). bogus targetType is rejected by the values.schema.json enum.
pgbr_val_badtarget=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.validation.enabled=true --set pgbackrest.validation.targetType=time 2>&1 || true)
assert_contains "#38: targetType without target fails fast" "${pgbr_val_badtarget}" "validation.target is required"
pgbr_val_badtype=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.validation.enabled=true --set pgbackrest.validation.targetType=bogus 2>&1 || true)
assert_contains "#38: invalid targetType rejected" "${pgbr_val_badtype}" "must be one of"

# #226: first-class PITR restore resource -- replaces the hand-built `kubectl run
# --overrides` runbook. Restores over the LIVE data PVC (contrast #38, which restores into a
# throwaway) and never starts postgres: scaling the StatefulSet back up performs recovery.
assert_not_contains "#226: nothing rendered when restore is disabled (default)" "${pgbr_noval}" "component: pgbackrest-restore"
assert_not_contains "#226: restore.sh absent from the configmap when restore disabled" "${pgbr_noscript}" "restore.sh:"
pgbr_res=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.restore.enabled=true --show-only templates/pgbackrest-restore-job.yaml 2>&1)
# Default mode is the suspended CronJob: `kubectl create job --from` clones it on demand.
assert_contains "#226: default mode renders a CronJob" "${pgbr_res}" "kind: CronJob"
assert_contains "#226: restore CronJob name is stable for kubectl create job --from" "${pgbr_res}" "name: test-pg-pgbackrest-restore"
# Load-bearing safety: enabling the feature must never restore anything by itself.
assert_contains "#226: restore CronJob is suspended" "${pgbr_res}" "suspend: true"
assert_contains "#226: restore CronJob schedule can never fire (Feb 31)" "${pgbr_res}" 'schedule: "0 0 31 2 \*"'
# The whole point: the live PVC + the repo config, mounted by the chart rather than by hand.
assert_contains "#226: mounts the live data PVC of replica 0" "${pgbr_res}" "claimName: data-test-pg-0"
assert_contains "#226: mounts the pgbackrest ConfigMap (repo settings + pg1-path)" "${pgbr_res}" "mountPath: /etc/pgbackrest/pgbackrest.conf"
# pg1-path in the mounted conf is ALREADY the live PGDATA, so (unlike #38) there must be no
# pg1-path override redirecting the restore somewhere else.
assert_not_contains "#226: no pg1-path override (the mounted conf already targets live PGDATA)" "${pgbr_res}" "PGBACKREST_PG1_PATH"
assert_contains "#226: PGDATA is the live data directory" "${pgbr_res}" "value: /var/lib/postgresql/data/pgdata"
assert_contains "#226: runs the mounted restore.sh" "${pgbr_res}" "/scripts/restore.sh"
assert_contains "#226: mounts restore.sh from the configmap" "${pgbr_res}" "key: restore.sh"
# Identity + security context inherited from the chart (the #38 plumbing).
assert_contains "#226: uses the HA image" "${pgbr_res}" "cagriekin/pg-ha"
assert_contains "#226: reuses the postgresql/repmgr ServiceAccount (workload identity)" "${pgbr_res}" "serviceAccountName: test-pg-repmgr"
assert_contains "#226: makes no API calls (no SA token)" "${pgbr_res}" "automountServiceAccountToken: false"
assert_contains "#226: postgresql pod securityContext (fsGroup 103)" "${pgbr_res}" "fsGroup: 103"
assert_contains "#226: postgresql container securityContext (uid 101)" "${pgbr_res}" "runAsUser: 101"
assert_contains "#226: keyType=shared wires the static S3 key from the secret" "${pgbr_res}" "name: PGBACKREST_REPO1_S3_KEY"
assert_contains "#226: one pod attempt by default (no auto-retry over a half-written PGDATA)" "${pgbr_res}" "backoffLimit: 0"
# The restore script itself lives in the pgbackrest ConfigMap, gated on restore.enabled.
pgbr_res_script=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.restore.enabled=true --show-only templates/pgbackrest-configmap.yaml 2>&1)
assert_contains "#226: restore.sh present in the configmap when enabled" "${pgbr_res_script}" "restore.sh:"
assert_contains "#226: script restores with --delta" "${pgbr_res_script}" "\-\-delta"
assert_contains "#226: script refuses to restore over a running postmaster" "${pgbr_res_script}" "postmaster.pid"
# It must NOT start postgres -- recovery happens on scale-up, under the chart entrypoint.
assert_not_contains "#226: script never starts postgres (pg_ctl start)" "${pgbr_res_script}" "pg_ctl -D"
assert_contains "#226: script puts the PG bin dir on PATH (pg_controldata is not on the default PATH)" "${pgbr_res_script}" "/usr/lib/postgresql"
# mode: job renders a bare Job (for `helm template -s ... | kubectl apply`), with a
# nameSuffix escape hatch because Jobs are immutable.
pgbr_res_job=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.restore.enabled=true --set pgbackrest.restore.mode=job --show-only templates/pgbackrest-restore-job.yaml 2>&1)
assert_contains "#226: mode=job renders a Job" "${pgbr_res_job}" "kind: Job"
assert_not_contains "#226: mode=job renders no CronJob wrapper" "${pgbr_res_job}" "kind: CronJob"
assert_not_contains "#226: mode=job has no suspend field" "${pgbr_res_job}" "suspend:"
pgbr_res_suffix=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.restore.enabled=true --set pgbackrest.restore.mode=job --set pgbackrest.restore.nameSuffix=attempt2 --show-only templates/pgbackrest-restore-job.yaml 2>&1)
assert_contains "#226: nameSuffix makes a rerun a distinct Job" "${pgbr_res_suffix}" "name: test-pg-pgbackrest-restore-attempt2"
# ...but the CronJob name must stay stable so the runbook command never changes.
pgbr_res_cj_suffix=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.restore.enabled=true --set pgbackrest.restore.nameSuffix=attempt2 --show-only templates/pgbackrest-restore-job.yaml 2>&1)
assert_contains "#226: nameSuffix is ignored in cronjob mode (stable --from target)" "${pgbr_res_cj_suffix}" "name: test-pg-pgbackrest-restore"
assert_not_contains "#226: cronjob name carries no suffix" "${pgbr_res_cj_suffix}" "restore-attempt2"
# PITR target / backup-set / force / podOrdinal wiring.
pgbr_res_pitr=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.restore.enabled=true --set pgbackrest.restore.targetType=time --set-string 'pgbackrest.restore.target=2026-03-22 12:00:00+00' --set pgbackrest.restore.backupSet=20260322-010002F --set pgbackrest.restore.force=true --set pgbackrest.restore.podOrdinal=1 --show-only templates/pgbackrest-restore-job.yaml 2>&1)
assert_contains "#226: PITR target value wired into the env" "${pgbr_res_pitr}" "2026-03-22 12:00:00+00"
assert_contains "#226: backupSet wired into the env" "${pgbr_res_pitr}" "20260322-010002F"
assert_contains "#226: force wired into the env" "${pgbr_res_pitr}" 'name: FORCE'
assert_contains "#226: podOrdinal selects that replica's PVC" "${pgbr_res_pitr}" "claimName: data-test-pg-1"
# A targeted restore must promote, not pause (default recovery_target_action is `pause`).
assert_contains "#226: targeted restore promotes (not pause)" "${pgbr_res_script}" "target-action=promote"
# Guards: target required with targetType (template fail; a schema if/then is not portable
# to helm 3.x), enum-checked targetType/mode, and the two prerequisites for restoring at all.
pgbr_res_badtarget=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.restore.enabled=true --set pgbackrest.restore.targetType=time 2>&1 || true)
assert_contains "#226: targetType without target fails fast" "${pgbr_res_badtarget}" "restore.target is required"
pgbr_res_badtype=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.restore.enabled=true --set pgbackrest.restore.targetType=bogus 2>&1 || true)
assert_contains "#226: invalid targetType rejected" "${pgbr_res_badtype}" "must be one of"
pgbr_res_badmode=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.restore.enabled=true --set pgbackrest.restore.mode=bogus 2>&1 || true)
assert_contains "#226: invalid mode rejected" "${pgbr_res_badmode}" "must be one of"
# nameSuffix lands in metadata.name, so a non-DNS-1123 value must be rejected at render
# time rather than by the API server mid-incident. The pattern also permits "" (the
# default): helm validates values.yaml against the schema on every render.
pgbr_res_badsuffix=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.restore.enabled=true --set pgbackrest.restore.mode=job --set pgbackrest.restore.nameSuffix=Attempt_2 2>&1 || true)
# Match only "match pattern": helm 3.x (gojsonschema) reports "Does not match pattern" while
# helm 4 (santhosh-tekuri) reports "'Attempt_2' does not match pattern" -- CI pins helm 3.14,
# so a case-sensitive "does not match pattern" passes locally on helm 4 and fails there.
assert_contains "#226: non-DNS-1123 nameSuffix rejected" "${pgbr_res_badsuffix}" "match pattern"
assert_contains "#226: nameSuffix rejection names the offending value" "${pgbr_res_badsuffix}" "nameSuffix"
pgbr_res_nopersist=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.restore.enabled=true --set postgresql.persistence.enabled=false 2>&1 || true)
assert_contains "#226: restore without persistence fails fast (no PVC to restore into)" "${pgbr_res_nopersist}" "requires postgresql.persistence.enabled"
pgbr_res_nopgbr=$(helm template test-pg "${CHART_DIR}" --set pgbackrest.restore.enabled=true 2>&1 || true)
assert_contains "#226: restore without pgbackrest fails fast" "${pgbr_res_nopgbr}" "requires pgbackrest.enabled"
# keyType=auto must NOT emit static keys (relies on the SA's workload identity).
pgbr_res_auto=$(helm template test-pg "${CHART_DIR}" --set pgbackrest.enabled=true --set repmgr.enabled=true --set pgbackrest.s3.endpoint=https://s3.test --set pgbackrest.s3.bucket=b --set pgbackrest.s3.keyType=auto --set pgbackrest.restore.enabled=true --show-only templates/pgbackrest-restore-job.yaml 2>&1)
assert_not_contains "#226: keyType=auto emits no static S3 key env" "${pgbr_res_auto}" "PGBACKREST_REPO1_S3_KEY"
# The restore has to land where the data PVC can attach: a tainted/labelled database node
# pool the postgresql pods tolerate must be tolerated here too, or the restore sits Pending
# mid-incident. postgresql.affinity is deliberately not inherited (it spreads replicas).
pgbr_res_sched=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.restore.enabled=true --set postgresql.nodeSelector.workload=db --set 'postgresql.tolerations[0].key=db' --set 'postgresql.tolerations[0].operator=Exists' --set 'postgresql.tolerations[0].effect=NoSchedule' --show-only templates/pgbackrest-restore-job.yaml 2>&1)
assert_contains "#226: inherits postgresql.nodeSelector" "${pgbr_res_sched}" "workload: db"
assert_contains "#226: inherits postgresql.tolerations" "${pgbr_res_sched}" "effect: NoSchedule"
assert_not_contains "#226: does not inherit postgresql.affinity (replica spreading is meaningless here)" "${pgbr_res_sched}" "affinity:"
# Repo encryption passphrase reaches the restore (an encrypted repo is undecryptable without it).
pgbr_res_enc=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.restore.enabled=true --set pgbackrest.repoEncryption.enabled=true --set pgbackrest.repoEncryption.existingSecret.name=cipher --show-only templates/pgbackrest-restore-job.yaml 2>&1)
assert_contains "#226: repo-encryption passphrase wired into the restore" "${pgbr_res_enc}" "PGBACKREST_REPO1_CIPHER_PASS"

# #266: bootstrap-from-backup -- an init container that seeds an EMPTY PGDATA on replica 0 from
# the repo, so a lost PVC recovers instead of silently initdb-ing an empty cluster. Contrast
# #226, which restores OVER live data under explicit operator control.
assert_not_contains "#266: nothing rendered when bootstrap is disabled (default)" "${pgbr_noval}" "pgbackrest-bootstrap"
assert_not_contains "#266: bootstrap.sh absent from the configmap when disabled" "${pgbr_noscript}" "bootstrap.sh:"
pgbr_boot=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.bootstrap.enabled=true --show-only templates/statefulset.yaml 2>&1)
assert_contains "#266: bootstrap init container renders when enabled" "${pgbr_boot}" "name: pgbackrest-bootstrap"
assert_contains "#266: bootstrap runs the mounted bootstrap.sh" "${pgbr_boot}" "/scripts/bootstrap.sh"
assert_contains "#266: bootstrap mounts the pgbackrest ConfigMap (repo settings + pg1-path)" "${pgbr_boot}" "mountPath: /etc/pgbackrest/pgbackrest.conf"
assert_contains "#266: bootstrap mounts bootstrap.sh from the configmap" "${pgbr_boot}" "key: bootstrap.sh"
assert_contains "#266: bootstrap targets the live PGDATA" "${pgbr_boot}" "value: /var/lib/postgresql/data/pgdata"
assert_contains "#266: keyType=shared wires the static S3 key into the bootstrap" "${pgbr_boot}" "name: PGBACKREST_REPO1_S3_KEY"
# Ordering is load-bearing: the bootstrap must populate PGDATA BEFORE repmgr-init inspects it
# (init-repmgr.sh defers when PG_VERSION exists) and AFTER fix-permissions has chowned the
# volume, or the restore cannot write. Compare line numbers in the rendered output.
boot_init_order=$(printf '%s\n' "${pgbr_boot}" | grep -nE "^        - name: (fix-permissions|pgbackrest-bootstrap|repmgr-init)$" | tr '\n' ' ')
assert_contains "#266: init order is fix-permissions -> pgbackrest-bootstrap -> repmgr-init" "${boot_init_order}" "fix-permissions.*pgbackrest-bootstrap.*repmgr-init"
# The script body carries the safety state machine; assert each branch exists so a future
# edit cannot quietly drop one.
pgbr_boot_script=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.bootstrap.enabled=true --show-only templates/pgbackrest-configmap.yaml 2>&1)
assert_contains "#266: bootstrap.sh present in the configmap when enabled" "${pgbr_boot_script}" "bootstrap.sh:"
assert_contains "#266: only replica 0 bootstraps (standbys clone from it)" "${pgbr_boot_script}" 'ORDINAL" != "0"'
assert_contains "#266: refuses to touch an initialized cluster" "${pgbr_boot_script}" "already holds an initialized cluster"
assert_contains "#266: skips when the completion marker is present" "${pgbr_boot_script}" "Bootstrap already completed"
assert_contains "#266: resumes an aborted bootstrap (unreadable pg_control)" "${pgbr_boot_script}" "resuming an aborted bootstrap"
assert_contains "#266: writes a completion marker inside PGDATA" "${pgbr_boot_script}" ".pgbackrest-bootstrap-complete"
# jq parses `pgbackrest info`; repmgr.image is values-configurable, so a missing jq must name
# itself rather than surface as "repository unreachable" during a healthy first install. The
# check must sit AFTER the early exits: a pod with an intact data directory needs no jq.
assert_contains "#266: names jq explicitly when it is missing" "${pgbr_boot_script}" "jq is required"
# EVERY early exit must precede the jq check, not just one of them: each returns before any JSON
# is parsed, so a pod that needs no repository lookup must still start on an image without jq.
# Checking only one boundary would let a regression slide the check up between the others.
jq_line=$(printf '%s\n' "${pgbr_boot_script}" | grep -n "jq is required" | cut -d: -f1)
boot_exit_ok=1
boot_exit_detail=""
for early in "standbys clone from the primary" "Bootstrap already completed" "already holds an initialized cluster"; do
  eline=$(printf '%s\n' "${pgbr_boot_script}" | grep -n "${early}" | head -1 | cut -d: -f1)
  if [ -z "${eline}" ] || [ -z "${jq_line}" ] || [ "${jq_line}" -le "${eline}" ]; then
    boot_exit_ok=0
    boot_exit_detail="${boot_exit_detail} [\"${early}\" at ${eline:-missing} vs jq at ${jq_line:-missing}]"
  fi
done
if [ "${boot_exit_ok}" = "1" ]; then
  pass "#266: jq check comes after every early exit (a pod needing no repo lookup starts without jq)"
else
  fail "#266: jq check comes after every early exit (a pod needing no repo lookup starts without jq)" "${boot_exit_detail}"
fi
assert_contains "#266: restores with --delta so a retry can resume" "${pgbr_boot_script}" "\-\-delta"
# It must NOT start postgres -- the entrypoint does that, and recovery follows on startup.
assert_not_contains "#266: bootstrap never starts postgres" "${pgbr_boot_script}" "pg_ctl -D"
# PITR/backup-set wiring + guards.
pgbr_boot_pitr=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.bootstrap.enabled=true --set pgbackrest.bootstrap.targetType=time --set-string 'pgbackrest.bootstrap.target=2026-03-22 12:00:00+00' --set pgbackrest.bootstrap.backupSet=20260322-010002F --show-only templates/statefulset.yaml 2>&1)
assert_contains "#266: bootstrap PITR target wired into the env" "${pgbr_boot_pitr}" "2026-03-22 12:00:00+00"
assert_contains "#266: bootstrap backupSet wired into the env" "${pgbr_boot_pitr}" "20260322-010002F"
pgbr_boot_badtarget=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.bootstrap.enabled=true --set pgbackrest.bootstrap.targetType=time 2>&1 || true)
assert_contains "#266: bootstrap targetType without target fails fast" "${pgbr_boot_badtarget}" "bootstrap.target is required"
pgbr_boot_badtype=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.bootstrap.enabled=true --set pgbackrest.bootstrap.targetType=bogus 2>&1 || true)
assert_contains "#266: invalid bootstrap targetType rejected" "${pgbr_boot_badtype}" "must be one of"
pgbr_boot_nopersist=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.bootstrap.enabled=true --set postgresql.persistence.enabled=false 2>&1 || true)
assert_contains "#266: bootstrap without persistence fails fast (would re-restore every restart)" "${pgbr_boot_nopersist}" "requires postgresql.persistence.enabled"
pgbr_boot_nopgbr=$(helm template test-pg "${CHART_DIR}" --set pgbackrest.bootstrap.enabled=true 2>&1 || true)
assert_contains "#266: bootstrap without pgbackrest fails fast" "${pgbr_boot_nopgbr}" "requires pgbackrest.enabled"
# keyType=auto relies on the pod SA's workload identity -- no static keys anywhere.
pgbr_boot_auto=$(helm template test-pg "${CHART_DIR}" --set pgbackrest.enabled=true --set repmgr.enabled=true --set pgbackrest.s3.endpoint=https://s3.test --set pgbackrest.s3.bucket=b --set pgbackrest.s3.keyType=auto --set pgbackrest.bootstrap.enabled=true --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "#266: keyType=auto emits no static S3 key env on the bootstrap" "${pgbr_boot_auto}" "PGBACKREST_REPO1_S3_KEY"
pgbr_boot_enc=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.bootstrap.enabled=true --set pgbackrest.repoEncryption.enabled=true --set pgbackrest.repoEncryption.existingSecret.name=cipher --show-only templates/statefulset.yaml 2>&1)
assert_contains "#266: repo-encryption passphrase wired into the bootstrap" "${pgbr_boot_enc}" "PGBACKREST_REPO1_CIPHER_PASS"
# bootstrap and restore are orthogonal features and must be able to coexist.
pgbr_both=$(helm template test-pg "${CHART_DIR}" ${pgbr_args} --set pgbackrest.bootstrap.enabled=true --set pgbackrest.restore.enabled=true 2>&1)
assert_contains "#266: bootstrap + restore coexist (init container)" "${pgbr_both}" "name: pgbackrest-bootstrap"
assert_contains "#266: bootstrap + restore coexist (restore CronJob)" "${pgbr_both}" "component: pgbackrest-restore"

# #27: the backup + backup-validation Jobs run under a dedicated no-RBAC SA, not
# the namespace default.
backup_sa=$(helm template test-pg "${CHART_DIR}" ${backup_val_args} --show-only templates/backup-serviceaccount.yaml 2>&1)
assert_contains "#27: dedicated backup ServiceAccount renders" "${backup_sa}" "name: test-pg-backup"
assert_contains "#27: backup SA token is not automounted" "${backup_sa}" "automountServiceAccountToken: false"
backup_sa_refs=$(helm template test-pg "${CHART_DIR}" ${backup_val_args} --set backup.validation.enabled=true 2>&1 | grep -c "serviceAccountName: test-pg-backup")
assert_eq "#27: both backup Jobs reference the dedicated SA" "2" "${backup_sa_refs}"
assert_not_contains "#27: no backup SA when backup disabled" "$(helm template test-pg "${CHART_DIR}" --show-only templates/backup-serviceaccount.yaml 2>&1)" "kind: ServiceAccount"

# --- pgBackRest Tests ---

# Test: helm lint with pgbackrest values
lint_output=$(helm lint "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" 2>&1) && lint_rc=0 || lint_rc=$?
assert_eq "helm lint with pgbackrest values passes" "0" "${lint_rc}"

# Render pgbackrest template
pgbackrest=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" 2>&1)

# pgBackRest: configmap renders
assert_contains "pgbackrest: configmap renders" "${pgbackrest}" "test-pg-pgbackrest"
assert_contains "pgbackrest: configmap has stanza" "${pgbackrest}" "[db]"
assert_contains "pgbackrest: configmap has s3 endpoint" "${pgbackrest}" "repo1-s3-endpoint=https://s3.amazonaws.com"
assert_contains "pgbackrest: configmap has s3 bucket" "${pgbackrest}" "repo1-s3-bucket=test-backups"
# #34: non-AWS S3 knobs (uriStyle/verifyTls) are off at defaults (byte-stable for AWS),
# emitted only when set -- enables MinIO/Ceph-style endpoints for a CI-testable repo.
assert_not_contains "pgbackrest #34: no uri-style line at default (host)" "${pgbackrest}" "repo1-s3-uri-style"
assert_not_contains "pgbackrest #34: no verify-tls line at default" "${pgbackrest}" "repo1-storage-verify-tls"
pgbackrest_minio=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set pgbackrest.s3.uriStyle=path --set pgbackrest.s3.verifyTls=false \
  --show-only templates/pgbackrest-configmap.yaml 2>&1)
assert_contains "pgbackrest #34: uriStyle=path renders repo1-s3-uri-style=path" "${pgbackrest_minio}" "repo1-s3-uri-style=path"
assert_contains "pgbackrest #34: verifyTls=false renders repo1-storage-verify-tls=n" "${pgbackrest_minio}" "repo1-storage-verify-tls=n"

# #120: repository encryption is off by default and opt-in via repoEncryption.
assert_contains "pgbackrest #120: cipher-type none by default" "${pgbackrest}" "repo1-cipher-type=none"
assert_not_contains "pgbackrest #120: no cipher passphrase env by default" "${pgbackrest}" "PGBACKREST_REPO1_CIPHER_PASS"
pgbackrest_enc=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set pgbackrest.repoEncryption.enabled=true --set pgbackrest.repoEncryption.existingSecret.name=cipher-sec 2>&1)
assert_contains "pgbackrest #120: cipher-type set when enabled" "${pgbackrest_enc}" "repo1-cipher-type=aes-256-cbc"
assert_not_contains "pgbackrest #120: passphrase never written into the ConfigMap" "${pgbackrest_enc}" "repo1-cipher-pass="
enc_env_count=$(printf '%s\n' "${pgbackrest_enc}" | grep -c "name: PGBACKREST_REPO1_CIPHER_PASS")
assert_eq "pgbackrest #120: passphrase env injected into postgresql + sidecar" "2" "${enc_env_count}"
assert_contains "pgbackrest #120: passphrase from the configured secret key" "${pgbackrest_enc}" "key: cipher-pass"
enc_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --set pgbackrest.repoEncryption.enabled=true >/dev/null 2>&1 || enc_rc=$?
assert_eq "pgbackrest #120: enabled without a passphrase secret fails fast" "1" "$([ "${enc_rc}" -ne 0 ] && echo 1 || echo 0)"

# #117: readOnlyRootFilesystem on the auxiliary containers with dedicated
# securityContexts (exporter, backup, validation, pgbackrest runner), each paired
# with a writable /tmp emptyDir. (service-updater/pgpool-exporter share the
# postgresql/pgpool securityContext and are intentionally left for a follow-up.)
ro_exp=$(helm template test-pg "${CHART_DIR}" --set prometheusExporter.enabled=true --show-only templates/prometheus-exporter-deployment.yaml 2>&1)
assert_contains "#117: exporter readOnlyRootFilesystem" "${ro_exp}" "readOnlyRootFilesystem: true"
assert_contains "#117: exporter has a writable /tmp" "${ro_exp}" "mountPath: /tmp"

# #204: under sslmode=verify-*, the exporter's CA volume must project only the (public)
# ca.crt at a world-readable mode (0444), not the whole secret at 0400 -- the exporter
# runs as a non-root UID with no fsGroup, so root-owned 0400 files were unreadable
# (pg_up=0). The server private key tls.key must not be mounted into the exporter.
tls_exp=$(helm template test-pg "${CHART_DIR}" --set prometheusExporter.enabled=true --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls --set prometheusExporter.sslmode=verify-ca --show-only templates/prometheus-exporter-deployment.yaml 2>&1)
assert_contains "#204: exporter CA volume world-readable (0444)" "${tls_exp}" "defaultMode: 0444"
assert_contains "#204: exporter CA volume projects ca.crt" "${tls_exp}" "key: ca.crt"
assert_not_contains "#204: exporter CA volume does not mount server private key" "${tls_exp}" "key: tls.key"

# scope each per-container so the assert proves THAT container is read-only with a
# writable /tmp (a whole-render grep would let one container's /tmp satisfy the other).
ro_bk_cj=$(helm template test-pg "${CHART_DIR}" --set backup.enabled=true --set backup.s3.endpoint=https://e --set backup.s3.bucket=b --set backup.existingSecret.name=s --show-only templates/backup-cronjob.yaml 2>&1)
assert_contains "#117: backup container readOnlyRootFilesystem" "${ro_bk_cj}" "readOnlyRootFilesystem: true"
assert_contains "#117: backup container has a writable /tmp" "${ro_bk_cj}" "mountPath: /tmp"
ro_val_cj=$(helm template test-pg "${CHART_DIR}" --set backup.enabled=true --set backup.s3.endpoint=https://e --set backup.s3.bucket=b --set backup.existingSecret.name=s --set backup.validation.enabled=true --show-only templates/backup-validation-cronjob.yaml 2>&1)
assert_contains "#117: validation container readOnlyRootFilesystem" "${ro_val_cj}" "readOnlyRootFilesystem: true"
assert_contains "#117: validation container has a writable /tmp" "${ro_val_cj}" "mountPath: /tmp"
ro_pb=$(helm template test-pg "${CHART_DIR}" --set pgbackrest.enabled=true --set pgbackrest.s3.endpoint=https://e --set pgbackrest.s3.bucket=b --set pgbackrest.existingSecret.name=s --show-only templates/pgbackrest-cronjob.yaml 2>&1)
assert_contains "#117: pgbackrest runner readOnlyRootFilesystem" "${ro_pb}" "readOnlyRootFilesystem: true"
assert_contains "#117: pgbackrest runner HOME points at the writable /tmp" "${ro_pb}" "value: /tmp"

# pgBackRest: idle sidecar present in statefulset (exec target for CronJobs)
pgbackrest_sts=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --show-only templates/statefulset.yaml 2>&1)
assert_contains "pgbackrest: sidecar present" "${pgbackrest_sts}" "name: pgbackrest"
assert_contains "pgbackrest: PGBACKREST_STANZA env var" "${pgbackrest_sts}" "PGBACKREST_STANZA"
assert_contains "pgbackrest: S3 key env var" "${pgbackrest_sts}" "PGBACKREST_REPO1_S3_KEY"
assert_contains "pgbackrest: config volume mount" "${pgbackrest_sts}" "pgbackrest-config"
# #145: pgbackrest.conf is a subPath mount (never live-updated), so the pod template
# must checksum it to roll the pod when the S3/retention config changes.
assert_contains "pgbackrest #145: pod template checksums the pgbackrest config" "${pgbackrest_sts}" "checksum/pgbackrest-config:"
pgbackrest_sts_changed=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --set pgbackrest.s3.bucket=other-bucket --show-only templates/statefulset.yaml 2>&1)
csum_base=$(printf '%s\n' "${pgbackrest_sts}" | grep "checksum/pgbackrest-config:")
csum_changed=$(printf '%s\n' "${pgbackrest_sts_changed}" | grep "checksum/pgbackrest-config:")
if [ -n "${csum_base}" ] && [ "${csum_base}" != "${csum_changed}" ]; then
  pass "pgbackrest #145: checksum changes when the pgbackrest config changes (pod rolls)"
else
  fail "pgbackrest #145: checksum changes when the pgbackrest config changes (pod rolls)" "base='${csum_base}' changed='${csum_changed}'"
fi
# default (pgbackrest disabled) must not emit the checksum
pgbackrest_off=$(helm template test-pg "${CHART_DIR}" --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "pgbackrest #145: no checksum when pgbackrest disabled" "${pgbackrest_off}" "checksum/pgbackrest-config:"

# #121: the primary lookup uses EndpointSlices (discovery.k8s.io), not the
# deprecated core Endpoints API, in both the CronJob script and the RBAC Role.
pgbackrest_cj=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --show-only templates/pgbackrest-cronjob.yaml 2>&1)
assert_contains "pgbackrest #121: CronJob resolves primary via endpointslices" "${pgbackrest_cj}" "get endpointslices"
assert_not_contains "pgbackrest #121: CronJob no longer uses the Endpoints API" "${pgbackrest_cj}" 'get endpoints "'
pgbackrest_rbac=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --show-only templates/pgbackrest-rbac.yaml 2>&1)
assert_contains "pgbackrest #121: RBAC grants discovery.k8s.io endpointslices" "${pgbackrest_rbac}" "discovery.k8s.io"
assert_not_contains "pgbackrest #121: RBAC drops the deprecated endpoints resource" "${pgbackrest_rbac}" 'resources: \["endpoints"\]'

# pgBackRest S3 key-type: default (shared) keeps static-key env + emits key-type.
assert_contains "pgbackrest: default key-type is shared" "${pgbackrest}" "repo1-s3-key-type=shared"

# keyType=auto (cloud workload identity): no static-key env, no existingSecret
# required, SA annotation flows to the postgresql pods' ServiceAccount.
pgb_auto=$(helm template test-pg "${CHART_DIR}" \
  --set pgbackrest.enabled=true \
  --set pgbackrest.s3.endpoint=https://s3.amazonaws.com \
  --set pgbackrest.s3.bucket=test-backups \
  --set pgbackrest.s3.keyType=auto \
  --set 'postgresql.serviceAccount.annotations.eks\.amazonaws\.com/role-arn=arn:aws:iam::1:role/r' 2>&1)
assert_contains "pgbackrest auto: key-type is auto" "${pgb_auto}" "repo1-s3-key-type=auto"
assert_not_contains "pgbackrest auto: no static S3 key env" "${pgb_auto}" "PGBACKREST_REPO1_S3_KEY"
assert_contains "pgbackrest auto: pod SA carries IRSA annotation" "${pgb_auto}" "eks.amazonaws.com/role-arn: arn:aws:iam::1:role/r"

# keyType=auto renders without existingSecret.name (the required() is shared-only).
pgb_auto_noexsec_rc=0
helm template test-pg "${CHART_DIR}" \
  --set pgbackrest.enabled=true \
  --set pgbackrest.s3.endpoint=https://s3.amazonaws.com \
  --set pgbackrest.s3.bucket=test-backups \
  --set pgbackrest.s3.keyType=auto >/dev/null 2>&1 || pgb_auto_noexsec_rc=$?
assert_eq "pgbackrest auto: no existingSecret required" "0" "${pgb_auto_noexsec_rc}"

# Invalid keyType fails fast.
pgb_bad_rc=0
helm template test-pg "${CHART_DIR}" \
  --set pgbackrest.enabled=true \
  --set pgbackrest.s3.endpoint=https://s3.amazonaws.com \
  --set pgbackrest.s3.bucket=test-backups \
  --set pgbackrest.s3.keyType=bogus >/dev/null 2>&1 || pgb_bad_rc=$?
assert_eq "pgbackrest: invalid keyType fails fast" "1" "$([ "${pgb_bad_rc}" -ne 0 ] && echo 1 || echo 0)"
assert_contains "pgbackrest: sidecar runs sleep infinity" "${pgbackrest_sts}" "exec sleep infinity"

# pgBackRest: sidecar must NOT carry per-fire schedule envs (scheduling lives
# in CronJobs now, not in the sidecar).
assert_not_contains "pgbackrest: sidecar has no FULL_SCHEDULE env" "${pgbackrest_sts}" "FULL_SCHEDULE"
assert_not_contains "pgbackrest: sidecar has no DIFF_SCHEDULE env" "${pgbackrest_sts}" "DIFF_SCHEDULE"
assert_not_contains "pgbackrest: scripts ConfigMap is gone" "${pgbackrest}" "pgbackrest-scheduler.sh"
assert_not_contains "pgbackrest: scripts volume mount removed" "${pgbackrest_sts}" "pgbackrest-scripts"

# pgBackRest: configmap retention values
assert_contains "pgbackrest: retention full in configmap" "${pgbackrest}" "repo1-retention-full=4"
assert_contains "pgbackrest: retention diff in configmap" "${pgbackrest}" "repo1-retention-diff=14"

# pgBackRest: configmap s3 region and prefix
assert_contains "pgbackrest: s3 region in configmap" "${pgbackrest}" "repo1-s3-region=eu-central-1"
assert_contains "pgbackrest: s3 path prefix in configmap" "${pgbackrest}" "/pgbackrest/"

# pgBackRest: S3 secret references on sidecar
assert_contains "pgbackrest: sidecar S3 key secret ref" "${pgbackrest_sts}" "s3-backup-creds"
assert_contains "pgbackrest: sidecar S3 key ref key" "${pgbackrest_sts}" "access-key-id"
assert_contains "pgbackrest: sidecar S3 secret key ref key" "${pgbackrest_sts}" "secret-access-key"

# pgBackRest: resource limits on sidecar
pgbackrest_sidecar=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --show-only templates/statefulset.yaml 2>&1 | sed -n '/^        - name: pgbackrest$/,/^        - name:/p')
assert_contains "pgbackrest: sidecar cpu limit" "${pgbackrest_sidecar}" "cpu: 1000m"
assert_contains "pgbackrest: sidecar memory limit" "${pgbackrest_sidecar}" "memory: 1Gi"
assert_contains "pgbackrest: sidecar cpu request" "${pgbackrest_sidecar}" "cpu: 100m"
assert_contains "pgbackrest: sidecar memory request" "${pgbackrest_sidecar}" "memory: 256Mi"

# pgBackRest: shared unix socket volume (pg-run emptyDir)
assert_contains "pgbackrest: pg-run emptyDir volume" "${pgbackrest_sts}" "name: pg-run"
pgbackrest_pg_container=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --show-only templates/statefulset.yaml 2>&1 | sed -n '/name: postgresql$/,/^        - name:/p')
assert_contains "pgbackrest: postgresql mounts pg-run" "${pgbackrest_pg_container}" "pg-run"
assert_contains "pgbackrest: sidecar mounts pg-run" "${pgbackrest_sidecar}" "pg-run"

# #142: pgbackrest requires repmgr -- the pgbackrest binary and archive_command
# run in the postgresql container, which is the plain postgres image (no
# pgbackrest) in standalone mode, so WAL archiving would fail every segment and
# backups time out. Previously the chart rendered a standalone pgbackrest
# sidecar that could never archive; it now fails fast at render time.
pgbackrest_standalone=$(helm template test-pg "${CHART_DIR}" \
  --set pgbackrest.enabled=true \
  --set pgbackrest.s3.endpoint=https://s3.test \
  --set pgbackrest.s3.bucket=test \
  --set pgbackrest.existingSecret.name=test-secret \
  --set repmgr.enabled=false \
  --set postgresql.replicaCount=0 \
  --show-only templates/statefulset.yaml 2>&1) && pgbr_sa_rc=0 || pgbr_sa_rc=$?
assert_eq "#142: pgbackrest without repmgr fails fast" "1" "${pgbr_sa_rc}"
assert_contains "#142: error names the ha.enabled requirement" "${pgbackrest_standalone}" "pgbackrest.enabled requires ha.enabled=true"

# pgBackRest: coexists with the HA agent
assert_contains "pgbackrest+repmgr: sidecar present" "${pgbackrest_sts}" "name: pgbackrest"
assert_contains "pgbackrest+repmgr: runs alongside the agent" "${pgbackrest_sts}" '"/usr/local/bin/entrypoint.sh", "agent"'
assert_not_contains "#286: pgbackrest render has no repmgrd sidecar" "${pgbackrest_sts}" "name: repmgrd"

# pgBackRest: CronJobs (one per backup type) drive scheduling.
pgbackrest_cron=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --show-only templates/pgbackrest-cronjob.yaml 2>&1)
assert_contains "pgbackrest: full CronJob renders" "${pgbackrest_cron}" "name: test-pg-pgbackrest-full"
assert_contains "pgbackrest: diff CronJob renders" "${pgbackrest_cron}" "name: test-pg-pgbackrest-diff"
assert_contains "pgbackrest: CronJob uses kubectl image" "${pgbackrest_cron}" "alpine/k8s"
assert_contains "pgbackrest: CronJob runs as service account" "${pgbackrest_cron}" "serviceAccountName: test-pg-pgbackrest"
assert_contains "pgbackrest: CronJob resolves primary via endpoints" "${pgbackrest_cron}" "endpoints"
assert_contains "pgbackrest: CronJob execs into sidecar" "${pgbackrest_cron}" "exec \"\$PRIMARY\" -c pgbackrest"
assert_contains "pgbackrest: CronJob ensures stanza" "${pgbackrest_cron}" "stanza-create"
# #160: stanza-create must NOT be masked -- a real failure (S3 perms, kubectl exec
# error, needed stanza-upgrade) must surface, not be swallowed. Reject the common
# error-suppression idioms, not just the exact original token.
assert_not_contains "#160: stanza-create not masked with || true" "${pgbackrest_cron}" "stanza-create || true"
assert_not_contains "#160: stanza-create not masked with || :" "${pgbackrest_cron}" "stanza-create || :"
assert_not_contains "#160: stanza-create stderr not silenced" "${pgbackrest_cron}" "stanza-create 2>/dev/null"
assert_contains "pgbackrest: CronJob runs backup" "${pgbackrest_cron}" "type=\"\$BACKUP_TYPE\" backup"
assert_contains "pgbackrest: CronJob concurrency Forbid" "${pgbackrest_cron}" "concurrencyPolicy: Forbid"
# #155: the pgbackrest CronJob (which holds the exec-capable SA token) must be hardened
# like the chart's other pods (runAsNonRoot + drop ALL), not run as root.
assert_contains "#155: pgbackrest CronJob pod runs as non-root" "${pgbackrest_cron}" "runAsNonRoot: true"
assert_contains "#155: pgbackrest CronJob seccompProfile RuntimeDefault" "${pgbackrest_cron}" "type: RuntimeDefault"
assert_contains "#155: pgbackrest CronJob container drops capabilities" "${pgbackrest_cron}" "capabilities:"
assert_contains "#155: pgbackrest CronJob no privilege escalation" "${pgbackrest_cron}" "allowPrivilegeEscalation: false"
# assert_contains uses `grep` (regex), so escape the cron-spec stars.
assert_contains "pgbackrest: full CronJob carries full schedule" "${pgbackrest_cron}" 'schedule: "0 1 \* \* 0"'
assert_contains "pgbackrest: diff CronJob carries diff schedule" "${pgbackrest_cron}" 'schedule: "0 1 \* \* 1-6"'

# #343: after a successful backup the CronJob records `pgbackrest info --output=json` in
# configmap/<fullname>-pgbackrest-info, keyed on the JSON's status.code (the exit status
# lies: `info` exits 0 on a repository it cannot read). Render-level assertions first.
assert_contains "#343: CronJob names the info ConfigMap" "${pgbackrest_cron}" 'name: INFO_CONFIGMAP'
assert_contains "#343: CronJob env points at <fullname>-pgbackrest-info" "${pgbackrest_cron}" 'value: "test-pg-pgbackrest-info"'
assert_contains_literal "#343: info is read as JSON with console logging off" "${pgbackrest_cron}" '--output=json --log-level-console=off info'
assert_contains_literal "#343: verdict is the JSON status.code of OUR stanza" "${pgbackrest_cron}" "INFO_STANZA='first(.[] | select(.name == \$s))'"
assert_contains_literal "#343: ... read with jq" "${pgbackrest_cron}" 'INFO_CODE=$(jq -r --arg s "$STANZA" "($INFO_STANZA | .status.code) // \"absent\"" "$HOME/info.json")'
assert_contains_literal "#343: jq is checked before the backup runs" "${pgbackrest_cron}" 'command -v jq >/dev/null 2>&1 || {'
assert_not_contains "#343: the record never touches a hard-coded /tmp (the test redirects HOME)" "${pgbackrest_cron}" "/tmp/info"
assert_contains_literal "#343: record is written with a scoped patch" "${pgbackrest_cron}" 'patch configmap "$INFO_CONFIGMAP" --type merge'
assert_not_contains "#343: info capture is not masked" "${pgbackrest_cron}" "info || true"
assert_not_contains "#343: patch is not masked" "${pgbackrest_cron}" 'patch-file "$HOME/info-patch.json" || true'
pgbackrest_info_cm=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --show-only templates/pgbackrest-info-configmap.yaml 2>&1)
assert_contains "#343: info ConfigMap renders" "${pgbackrest_info_cm}" "name: test-pg-pgbackrest-info"
assert_not_contains "#343: info ConfigMap renders without data (the CronJob owns it)" "${pgbackrest_info_cm}" "^data:"
pgbackrest_rbac=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --show-only templates/pgbackrest-rbac.yaml 2>&1)
assert_contains "#343: pgbackrest Role may patch the info ConfigMap" "${pgbackrest_rbac}" 'resourceNames: \["test-pg-pgbackrest-info"\]'
assert_contains_literal "#343: ... with get/patch only" "${pgbackrest_rbac}" 'verbs: ["get", "patch"]'
pgbackrest_cm_rules=$(grep -A2 'resources: \["configmaps"\]' <<< "${pgbackrest_rbac}")
assert_not_contains "#343: pgbackrest Role never gets create on configmaps (unscopable)" "${pgbackrest_cm_rules}" "create"
assert_not_contains "#343: pgbackrest Role never gets update on configmaps" "${pgbackrest_cm_rules}" "update"
pgbackrest_noinfo=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --set pgbackrest.info.enabled=false 2>&1)
assert_not_contains "#343: info.enabled=false drops the ConfigMap" "${pgbackrest_noinfo}" "pgbackrest-info"
assert_not_contains "#343: info.enabled=false drops the JSON capture" "${pgbackrest_noinfo}" "output=json"
assert_contains "#343: info.enabled=false keeps the human info print" "${pgbackrest_noinfo}" 'pgbackrest --stanza="\$STANZA" info$'
pgbackrest_infoenv=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set 'pgbackrest.extraEnv[0].name=INFO_CONFIGMAP' --set 'pgbackrest.extraEnv[0].value=x' 2>&1) && infoenv_rc=0 || infoenv_rc=$?
assert_eq "#343: extraEnv may not shadow INFO_CONFIGMAP" "1" "${infoenv_rc}"
assert_contains "#343: ... and the error names it" "${pgbackrest_infoenv}" "INFO_CONFIGMAP"

# Run the rendered script against a kubectl shim: the only layer that can reach the
# "backup exited 0 but the repository is unreadable" path (a MinIO repository broken enough
# for status.code 3 fails stanza-create first, so KinD never gets there). The shim answers
# the EndpointSlice lookup, the pg_is_in_recovery probe, stanza-create, backup and info from
# canned output and captures the patch body.
pgbr_shim_dir=$(mktemp -d)
awk '/^                - \|$/{f=1;next} /^              env:$/{exit} f{sub(/^                  /,""); print}' \
  <<< "${pgbackrest_cron}" > "${pgbr_shim_dir}/backup.sh"
cat > "${pgbr_shim_dir}/kubectl" <<'SHIM'
#!/bin/bash
printf '%s\n' "$*" >> "${SHIM_LOG}"
case "$*" in
  *"get endpointslices"*) echo "test-pg-0" ;;
  *"pg_is_in_recovery"*)  echo "f" ;;
  *"stanza-create")       ;;
  *"--output=json"*)      cat "${SHIM_INFO}" ;;
  *" backup")             echo "backup ok" ;;
  *"patch configmap"*)    a="$*"; cp "${a##*--patch-file }" "${SHIM_PATCH}" ;;
  *) echo "shim: unexpected kubectl $*" >&2; exit 99 ;;
esac
SHIM
chmod +x "${pgbr_shim_dir}/kubectl"
pgbr_run() { # pgbr_run <info-file> -> sets pgbr_rc, pgbr_out; leaves the patch in $pgbr_shim_dir/patch.json
  rm -f "${pgbr_shim_dir}/patch.json" "${pgbr_shim_dir}/log"
  pgbr_out=$(PATH="${pgbr_shim_dir}:${PATH}" SHIM_LOG="${pgbr_shim_dir}/log" SHIM_INFO="$1" SHIM_PATCH="${pgbr_shim_dir}/patch.json" \
    NAMESPACE=ns PRIMARY_SVC=test-pg STANZA=db BACKUP_TYPE=full INFO_CONFIGMAP=test-pg-pgbackrest-info HOME="${pgbr_shim_dir}" \
    bash -eu -o pipefail "${pgbr_shim_dir}/backup.sh" 2>&1) && pgbr_rc=0 || pgbr_rc=$?
}
# Shape as pgBackRest 2.59 emits it: an ARRAY of stanzas (the issue's paste dropped the wrapper).
pgbr_ok='[{"name":"db","backup":[{"label":"20260908-143406F","type":"full","error":false,"prior":null,"timestamp":{"start":1788878046,"stop":1788878049},"info":{"size":23200780,"repository":{"size":2996380,"delta":2996380}},"archive":{"start":"000000010000000000000002","stop":"000000010000000000000002"},"lsn":{"start":"0/2000028","stop":"0/2000120"}}],"archive":[{"id":"17-1","min":"000000010000000000000001","max":"000000010000000000000002"}],"status":{"code":0,"message":"ok"}}]'
# A pre-logging WARN (an unknown PGBACKREST_* option from pgbackrest.extraEnv) lands on stdout
# ahead of the document; the script must skip it.
printf 'P00   WARN: environment contains invalid option '"'"'foo'"'"'\n%s\n' "${pgbr_ok}" > "${pgbr_shim_dir}/info-ok.json"
pgbr_run "${pgbr_shim_dir}/info-ok.json"
assert_eq "#343 shim: healthy repository -> Job exits 0" "0" "${pgbr_rc}"
assert_eq "#343 shim: the pre-logging WARN line is stripped and the document recorded verbatim" \
  "$(jq -c . <<< "${pgbr_ok}")" "$(jq -r '.data["info.json"]' "${pgbr_shim_dir}/patch.json" | jq -c .)"
assert_eq "#343 shim: status-code annotation" "0" "$(jq -r '.metadata.annotations["pg-ha/status-code"]' "${pgbr_shim_dir}/patch.json")"
assert_eq "#343 shim: backup-type annotation" "full" "$(jq -r '.metadata.annotations["pg-ha/backup-type"]' "${pgbr_shim_dir}/patch.json")"
assert_eq "#343 shim: primary annotation" "test-pg-0" "$(jq -r '.metadata.annotations["pg-ha/primary"]' "${pgbr_shim_dir}/patch.json")"
assert_contains "#343 shim: recorded-at is RFC3339 UTC" "$(jq -r '.metadata.annotations["pg-ha/recorded-at"]' "${pgbr_shim_dir}/patch.json")" '^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z$'
assert_contains "#343 shim: log carries the one-line summary" "${pgbr_out}" "status=0 (ok) backups=1 latest=20260908-143406F repo-size=2996380"
assert_eq "#343 shim: info is read exactly once (one S3 round-trip)" "1" "$(grep -c -- '--output=json' "${pgbr_shim_dir}/log")"
# No jq in the image: fail before the backup, naming the fix, with no kubectl call made.
mkdir -p "${pgbr_shim_dir}/nojq"; for b in bash sed date grep tr sort sleep cat cp; do ln -sf "$(command -v $b)" "${pgbr_shim_dir}/nojq/$b"; done
ln -sf "${pgbr_shim_dir}/kubectl" "${pgbr_shim_dir}/nojq/kubectl"; rm -f "${pgbr_shim_dir}/log"
pgbr_nojq_out=$(PATH="${pgbr_shim_dir}/nojq" SHIM_LOG="${pgbr_shim_dir}/log" NAMESPACE=ns PRIMARY_SVC=test-pg STANZA=db BACKUP_TYPE=full \
  INFO_CONFIGMAP=test-pg-pgbackrest-info HOME="${pgbr_shim_dir}" bash -eu -o pipefail "${pgbr_shim_dir}/backup.sh" 2>&1) && pgbr_nojq_rc=0 || pgbr_nojq_rc=$?
assert_eq "#343 shim: an image without jq fails the Job" "1" "${pgbr_nojq_rc}"
assert_contains "#343 shim: ... naming the fix" "${pgbr_nojq_out}" "set pgbackrest.info.enabled=false"
assert_eq "#343 shim: ... before any kubectl call (no backup was taken)" "absent" "$([ -f "${pgbr_shim_dir}/log" ] && echo present || echo absent)"
# The issue's measured case: objects behind delete markers -> `info` exits 0, JSON says code 3.
printf '%s\n' '[{"name":"db","backup":[],"archive":[],"status":{"code":3,"message":"missing stanza data"}}]' > "${pgbr_shim_dir}/info-bad.json"
pgbr_run "${pgbr_shim_dir}/info-bad.json"
assert_eq "#343 shim: unreadable repository -> Job FAILS despite info exiting 0" "1" "${pgbr_rc}"
assert_eq "#343 shim: ... but the record is written first (unreadable != empty)" "3" "$(jq -r '.metadata.annotations["pg-ha/status-code"]' "${pgbr_shim_dir}/patch.json")"
assert_contains "#343 shim: ... and the error names the code and message" "${pgbr_out}" "status.code=3 (missing stanza data)"
# Our stanza missing from the document: the code is unknowable, so fail -- but record it.
printf '%s\n' '[{"name":"other","backup":[],"archive":[],"status":{"code":0,"message":"ok"}}]' > "${pgbr_shim_dir}/info-other.json"
pgbr_run "${pgbr_shim_dir}/info-other.json"
assert_eq "#343 shim: a document without our stanza fails the Job" "1" "${pgbr_rc}"
assert_eq "#343 shim: ... recording status-code=absent" "absent" "$(jq -r '.metadata.annotations["pg-ha/status-code"]' "${pgbr_shim_dir}/patch.json")"
assert_contains "#343 shim: ... and saying so" "${pgbr_out}" "stanza not in the document"
# No JSON at all (pgbackrest died before printing): fail, and record nothing.
printf 'P00  ERROR: [041]: unable to connect\n' > "${pgbr_shim_dir}/info-none.json"
pgbr_run "${pgbr_shim_dir}/info-none.json"
assert_not_eq "#343 shim: non-JSON info output fails the Job" "0" "${pgbr_rc}"
assert_eq "#343 shim: ... without writing a record" "absent" "$([ -f "${pgbr_shim_dir}/patch.json" ] && echo present || echo absent)"
rm -rf "${pgbr_shim_dir}"

# pgBackRest: RBAC for CronJob exec access.
pgbackrest_rbac=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --show-only templates/pgbackrest-rbac.yaml 2>&1)
assert_contains "pgbackrest rbac: ServiceAccount renders" "${pgbackrest_rbac}" "kind: ServiceAccount"
assert_contains "pgbackrest rbac: Role renders" "${pgbackrest_rbac}" "kind: Role"
assert_contains "pgbackrest rbac: RoleBinding renders" "${pgbackrest_rbac}" "kind: RoleBinding"
assert_contains "pgbackrest rbac: pods/exec verb create" "${pgbackrest_rbac}" "pods/exec"
assert_contains "pgbackrest rbac: endpointslices list verb (#121)" "${pgbackrest_rbac}" "endpointslices"
# #134: pods get and pods/exec create must be scoped by resourceNames to the
# StatefulSet's deterministic pod names, not left namespace-wide (an unscoped
# Role lets a leaked SA token exec into every pod in the namespace). Both pod
# rules (pods, pods/exec) carry resourceNames. The EndpointSlice list (#121)
# cannot be resourceName-scoped (slice names are auto-generated) and reads only
# EndpointSlice metadata, so it is excluded from this count. The third is the #343 info
# ConfigMap rule, scoped to its one name for the same reason.
pgbackrest_rn_count=$(printf '%s\n' "${pgbackrest_rbac}" | grep -c 'resourceNames:')
assert_eq "pgbackrest rbac: pods+pods/exec+info configmap resourceName-scoped (#134, #343)" "3" "${pgbackrest_rn_count}"
assert_contains "pgbackrest rbac: scoped to pod test-pg-0 (#134)" "${pgbackrest_rbac}" "\"test-pg-0\""
assert_contains "pgbackrest rbac: scoped to pod test-pg-1 (#134)" "${pgbackrest_rbac}" "\"test-pg-1\""
pgbackrest_rbac_n=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --set postgresql.replicaCount=2 --show-only templates/pgbackrest-rbac.yaml 2>&1)
assert_contains "pgbackrest rbac: replicaCount widens scope to test-pg-2 (#134)" "${pgbackrest_rbac_n}" "\"test-pg-2\""

# pgBackRest: enabling pgbackrest must auto-inject WAL archive settings into
# postgresql.conf. Without these, postgres rejects backups with
# "archive_mode must be enabled".
pgbackrest_pgconf=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --show-only templates/postgresql-configmap.yaml 2>&1)
assert_contains "pgbackrest: postgresql configmap renders" "${pgbackrest_pgconf}" "test-pg-postgresql-config"
assert_contains "pgbackrest: archive_mode = on" "${pgbackrest_pgconf}" "archive_mode = on"
assert_contains "pgbackrest: archive_command uses stanza" "${pgbackrest_pgconf}" "archive_command = 'pgbackrest --stanza=db archive-push %p"

# A promoted standby archives the old timeline's last segment as <seg>.partial. When the repo
# already holds a .partial of that name with other bytes (an earlier push from a node whose
# volume then went read-only, so the on-disk copy differs), archive-push exits 45
# (ArchiveDuplicateError) on every retry and nothing after it is ever archived: no PITR, failing
# backups, pg_wal growing until the PVC fills. Recovery never requests a .partial, so a
# duplicate .partial is treated as archived. A duplicate full segment still fails: that is
# the split-brain signal (pgBackRest runs its duplicate check on segments and .partial only).
# Runs the rendered GUC the way the postmaster does: '' unescaped, %p substituted, through sh -c.
arch_cmd=$(printf '%s\n' "${pgbackrest_pgconf}" | sed -n "s/^ *archive_command = '\(.*\)'$/\1/p" | sed "s/''/'/g")
assert_contains "archive .partial: archive_command extracted from the render" "${arch_cmd}" "archive-push %p"
arch_shim=$(mktemp -d)
printf '#!/bin/sh\necho "pgbackrest $*" >> "%s/calls"\nexit "${SHIM_RC}"\n' "${arch_shim}" > "${arch_shim}/pgbackrest"
chmod +x "${arch_shim}/pgbackrest"
arch_run() {
  local wal="$1" rc="$2"
  arch_out=$(PATH="${arch_shim}:${PATH}" SHIM_RC="${rc}" sh -c "${arch_cmd//%p/${wal}}" 2>&1) && arch_rc=0 || arch_rc=$?
}
arch_run pg_wal/0000000E00000002000000FA.partial 45
assert_eq "archive .partial: a duplicate .partial (45) counts as archived" "0" "${arch_rc}"
assert_contains "archive .partial: ... and says so in the server log" "${arch_out}" "0000000E00000002000000FA.partial"
assert_contains "archive .partial: ... after really invoking pgbackrest with the path" "$(cat "${arch_shim}/calls")" "--stanza=db archive-push pg_wal/0000000E00000002000000FA.partial"
arch_run pg_wal/0000000E00000002000000FA.partial 1
assert_eq "archive .partial: any other .partial failure still fails" "1" "${arch_rc}"
arch_run pg_wal/0000000E00000002000000FA.partial 0
assert_eq "archive .partial: a .partial pushed cleanly still succeeds" "0" "${arch_rc}"
arch_run pg_wal/0000000F00000002000000FA 45
assert_eq "archive .partial: a duplicate segment still fails with 45 (split brain)" "45" "${arch_rc}"
arch_run pg_wal/0000000F00000002000000FA 0
assert_eq "archive .partial: success is success" "0" "${arch_rc}"
arch_run pg_wal/0000000F00000002000000FB 82
assert_eq "archive .partial: other segment failures keep their code" "82" "${arch_rc}"
rm -rf "${arch_shim}"
assert_not_contains "pgbackrest: wal_level not set here at default (#308)" "${pgbackrest_pgconf}" "wal_level ="
assert_not_contains "pgbackrest: no hardcoded max_wal_senders (#308)" "${pgbackrest_pgconf}" "max_wal_senders = 10"

# ======================================================================
# #308: postgresql.walLevel is the one authoritative source for wal_level, and it
# must work regardless of pgbackrest.enabled -- wal_level and archive_mode are
# unrelated concerns. (A prior revision of this PR coupled them: wal_level only
# rendered inside the pgbackrest.enabled block, so postgresql.walLevel: logical was
# a silent no-op with pgbackrest off. Regression-tested explicitly below.)
# ======================================================================
walevel_logical=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set postgresql.walLevel=logical --show-only templates/postgresql-configmap.yaml 2>&1)
assert_contains "#308: walLevel=logical renders wal_level = logical (pgbackrest on)" "${walevel_logical}" "wal_level = logical"
assert_not_contains "#308: walLevel=logical no longer shows replica" "${walevel_logical}" "wal_level = replica"

walevel_logical_no_pgbackrest=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.walLevel=logical --show-only templates/postgresql-configmap.yaml 2>&1)
assert_contains "#308: walLevel=logical renders wal_level = logical (pgbackrest OFF)" "${walevel_logical_no_pgbackrest}" "wal_level = logical"

# Regression: standalone mode (no repmgr) + walLevel=logical must render a matching
# `volumes:` entry, not just the volumeMount -- an earlier revision left the mount
# referencing a volume that was never declared (the outer `volumes:` list only opened
# on postgresql.configuration/extensions/repmgr/pgbackrest/tls/extraVolumes/
# !persistence.enabled, none of which walLevel alone trips), which the API server
# rejects at apply time ("volumeMounts[x].name: postgresql-config: not found") even
# though this renders cleanly.
walevel_standalone_sts=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false --set postgresql.replicaCount=0 --set postgresql.walLevel=logical \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#308: standalone + walLevel=logical mounts postgresql-config" "${walevel_standalone_sts}" "mountPath: /etc/postgresql/conf.d"
walevel_standalone_volumes=$(grep -A1 "^      volumes:" <<< "${walevel_standalone_sts}")
assert_contains "#308: standalone + walLevel=logical declares the matching volume" "${walevel_standalone_volumes}" "name: postgresql-config"

# The default walLevel ("replica") must not emit wal-level.conf. The ConfigMap itself always
# renders now (reserved-connections.conf), so the check is on the file, not the document.
walevel_default_cm=$(helm template test-pg "${CHART_DIR}" --show-only templates/postgresql-configmap.yaml 2>&1)
assert_not_contains "#308: default walLevel renders no wal-level.conf" "${walevel_default_cm}" "wal-level.conf"

# Custom max_wal_senders must survive: pgbackrest-archive.conf does not re-assert its own.
maxsenders_custom=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set-string postgresql.configuration.max_wal_senders=20 --show-only templates/postgresql-configmap.yaml 2>&1)
assert_contains "#308: custom max_wal_senders survives with pgbackrest on" "${maxsenders_custom}" "max_wal_senders = '20'"

# The guard: wal_level must not be settable via postgresql.configuration, regardless of
# pgbackrest.enabled -- there is exactly one way to set this GUC.
schema_rc=0; helm template test-pg "${CHART_DIR}" --set-string postgresql.configuration.wal_level=logical >/dev/null 2>&1 || schema_rc=$?
assert_gt "#308: postgresql.configuration.wal_level rejected at render time" "${schema_rc}" "0"
guard_msg=$(helm template test-pg "${CHART_DIR}" --set-string postgresql.configuration.wal_level=logical 2>&1 || true)
assert_contains "#308: guard message points at postgresql.walLevel" "${guard_msg}" "postgresql.walLevel"
# Case-insensitive key match (PostgreSQL GUC names are case-insensitive) and unaffected by
# pgbackrest.enabled -- fires even when pgbackrest is off.
schema_rc=0; helm template test-pg "${CHART_DIR}" --set-string postgresql.configuration.WAL_LEVEL=logical >/dev/null 2>&1 || schema_rc=$?
assert_gt "#308: guard matches wal_level case-insensitively" "${schema_rc}" "0"
schema_rc=0; helm template test-pg "${CHART_DIR}" --set pgbackrest.enabled=false --set-string postgresql.configuration.wal_level=logical >/dev/null 2>&1 || schema_rc=$?
assert_gt "#308: guard fires even with pgbackrest disabled" "${schema_rc}" "0"

# ======================================================================
# #308: repmgr.agent.syncReplicationSlots -- off by default (byte-stable); on,
# it emits the SYNC_REPLICATION_SLOTS env (agent-only) and the
# sync_replication_slots = on config snippet. The configmap render is gated on
# an `or`-ed condition that values-agent.yaml alone never trips, so the "off"
# configmap check layers values-pgbackrest.yaml on top (forcing failoverMode
# back to agent) purely to get the configmap to render at all.
sync_slots_off_sts=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "#308 off: no SYNC_REPLICATION_SLOTS env by default" "${sync_slots_off_sts}" "SYNC_REPLICATION_SLOTS"
sync_slots_off_cm=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --show-only templates/postgresql-configmap.yaml 2>&1)
assert_not_contains "#308 off: no sync_replication_slots config by default" "${sync_slots_off_cm}" "sync_replication_slots"

sync_slots_on_sts=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.syncReplicationSlots=true --set postgresql.walLevel=logical --show-only templates/statefulset.yaml 2>&1)
assert_contains "#308 on: agent gets SYNC_REPLICATION_SLOTS env" "${sync_slots_on_sts}" "name: SYNC_REPLICATION_SLOTS"
sync_slots_on_env=$(grep -A1 "name: SYNC_REPLICATION_SLOTS" <<< "${sync_slots_on_sts}")
assert_contains "#308 on: SYNC_REPLICATION_SLOTS value is true" "${sync_slots_on_env}" 'value: "true"'
sync_slots_on_cm=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.syncReplicationSlots=true --set postgresql.walLevel=logical --show-only templates/postgresql-configmap.yaml 2>&1)
assert_contains "#308 on: sync_replication_slots = on renders" "${sync_slots_on_cm}" "sync_replication_slots = on"

# The pg.validateSyncReplicationSlotsWalLevel guard: the sync_replication_slots worker
# this enables on every standby is NOT a harmless no-op below wal_level=logical -- it
# fails its own startup validation and PostgreSQL respawns it forever.
sync_slots_replica_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.syncReplicationSlots=true >/dev/null 2>&1 || sync_slots_replica_rc=$?
assert_gt "#308: syncReplicationSlots without walLevel=logical rejected at render time" "${sync_slots_replica_rc}" "0"

# #294: syncReplicationSlots consumes the slot set reconcileSlots already owns
# (pg_ha_slot_<ordinal>), so the creator and the waiter are the same authority.
sync_slots_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.syncReplicationSlots=true --set postgresql.walLevel=logical >/dev/null 2>&1 || sync_slots_rc=$?
assert_eq "#294: syncReplicationSlots renders (native is the default)" "0" "${sync_slots_rc}"
# The standbys must still be TOLD to use it -- the GUC is what makes a standby wait, and
# reconciling the primary's list without it would be the silent half-feature #308 warned about.
sync_slots_render=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.syncReplicationSlots=true --set postgresql.walLevel=logical 2>&1)
assert_contains "#294: sync_replication_slots is enabled on the standbys" "${sync_slots_render}" "sync_replication_slots = on"

# failoverMode is a REMOVED key on 2.0.0, rejected at render time -- guards_test.yaml pins it.

# The pg.validateSyncReplicationSlotsMajor guard: synchronized_standby_slots and the
# sync_replication_slots worker do not exist before PostgreSQL 17 -- an unrecognized
# GUC in a conf.d file crash-loops every pod, so this must fail at render time.
sync_slots_pg16_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.syncReplicationSlots=true --set postgresql.walLevel=logical \
  --set postgresql.majorVersion=16 --set repmgr.image.majorVersion=16 \
  --set repmgr.image.tag=2.6.0-pg16 >/dev/null 2>&1 || sync_slots_pg16_rc=$?
assert_gt "#308: syncReplicationSlots on PG16 rejected at render time (agent mode)" "${sync_slots_pg16_rc}" "0"
# walLevel=logical isolates this to the MAJOR-version guard specifically (both guards
# would otherwise fire on the default walLevel, and a bare non-zero rc cannot tell which).
sync_slots_pg16_msg=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.syncReplicationSlots=true --set postgresql.walLevel=logical \
  --set postgresql.majorVersion=16 --set repmgr.image.majorVersion=16 \
  --set repmgr.image.tag=2.6.0-pg16 2>&1 || true)
assert_contains "#308: PG16 guard message names the version requirement" "${sync_slots_pg16_msg}" "requires PostgreSQL 17+"
# Statefulset must mount the postgresql-config volume even when
# postgresql.configuration is empty, so the archive snippet is delivered.
assert_contains "pgbackrest: postgresql-config volume mounted" "${pgbackrest_sts}" "mountPath: /etc/postgresql/conf.d"
assert_contains "pgbackrest: postgresql-config volume present" "${pgbackrest_sts}" "name: postgresql-config"
assert_contains "pgbackrest: include_dir wired in postStart" "${pgbackrest_sts}" "include_dir = '/etc/postgresql/conf.d'"

# #132: disabling pgbackrest after it was enabled at install must neutralize the
# archive settings the HA image entrypoint persisted into PGDATA's
# postgresql.conf. Otherwise archive_mode stays on with a now-failing
# archive_command (pgbackrest config + S3 creds gone), pg_wal is never recycled,
# and the data PVC fills until the postmaster PANICs. The strip lives in
# setup-config and must be independent of the include_dir branch.
pgbr_disable_setup=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --set pgbackrest.enabled=false --show-only templates/statefulset.yaml 2>&1 | sed -n '/name: setup-config/,/volumeMounts:/p')
assert_contains "pgbackrest disable: setup-config strips entrypoint archive config (#132)" "${pgbr_disable_setup}" "archive-push %p"
assert_contains "pgbackrest disable: setup-config neutralizes archive_mode (#132)" "${pgbr_disable_setup}" "grep -v -e '^archive_mode = on"
# enabled: setup-config must NOT strip the live archive config
pgbr_enabled_setup=$(printf '%s\n' "${pgbackrest_sts}" | sed -n '/name: setup-config/,/volumeMounts:/p')
assert_not_contains "pgbackrest enabled: setup-config keeps archive config (#132)" "${pgbr_enabled_setup}" "archive-push %p"
# disable while postgresql.configuration is still set: include_dir is kept (conf.d
# still active) AND the archive strip still runs -- the two must be independent
pgbr_disable_cfg_setup=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --set pgbackrest.enabled=false --set postgresql.configuration.max_connections=200 --show-only templates/statefulset.yaml 2>&1 | sed -n '/name: setup-config/,/volumeMounts:/p')
assert_contains "pgbackrest disable + config: include_dir kept (#132)" "${pgbr_disable_cfg_setup}" 'echo "include_dir'
assert_contains "pgbackrest disable + config: archive strip still runs (#132)" "${pgbr_disable_cfg_setup}" "archive-push %p"

# pgBackRest: not rendered when disabled (default). Matches the rendered
# resource name prefix (test-pg-pgbackrest) rather than the bare "pgbackrest"
# substring so it targets actual resources, not explanatory comments (#132).
pgbackrest_disabled=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-repmgr.yaml" 2>&1)
assert_not_contains "pgbackrest disabled: no configmap" "${pgbackrest_disabled}" "test-pg-pgbackrest"
assert_not_contains "pgbackrest disabled: no sidecar" "${pgbackrest_disabled}" "name: pgbackrest"
assert_not_contains "pgbackrest disabled: no CronJob" "${pgbackrest_disabled}" "kind: CronJob"

# --- Resource name length guard (#158) ---

# Test: a fullnameOverride that pushes a Service name past 63 fails fast at render.
longname_svc=$(helm template test-pg "${CHART_DIR}" \
  --set fullnameOverride=averyveryverylongfullnameoverridethatreachessixtythreecharsabc 2>&1) && longname_svc_rc=0 || longname_svc_rc=$?
assert_eq "#158: render fails when a Service name exceeds 63 chars" "1" "${longname_svc_rc}"
assert_contains "#158: Service-length error names the 63 limit" "${longname_svc}" "limited to 63"

# Test: a name short enough for Services but too long for a CronJob (+pgbackrest) fails.
longname_cron=$(helm template test-pg "${CHART_DIR}" \
  --set fullnameOverride=shorterbutstilltoolongforcronjobxxxxxxx \
  --set pgbackrest.enabled=true --set pgbackrest.s3.endpoint=https://s --set pgbackrest.s3.bucket=b \
  --set pgbackrest.existingSecret.name=sec 2>&1) && longname_cron_rc=0 || longname_cron_rc=$?
assert_eq "#158: render fails when a CronJob name exceeds 52 chars" "1" "${longname_cron_rc}"
assert_contains "#158: CronJob-length error names the 52 limit" "${longname_cron}" "<= 52"

# Test: a name short enough for a Service (<=63) but too long for a Deployment-backed
# resource (pgpool/exporter, <=47 for the generated Pod name) fails.
longname_deploy=$(helm template test-pg "${CHART_DIR}" \
  --set fullnameOverride=fiftycharfullnameoverrideforpgpooldeploycheck00000 \
  --set pgpool.enabled=true 2>&1) && longname_deploy_rc=0 || longname_deploy_rc=$?
assert_eq "#158: render fails when a Deployment name exceeds 47 chars" "1" "${longname_deploy_rc}"
assert_contains "#158: Deployment-length error names the 47 limit" "${longname_deploy}" "<= 47"

# Test: a normal release name renders fine (guard is a no-op).
normalname=$(helm template test-pg "${CHART_DIR}" 2>&1) && normalname_rc=0 || normalname_rc=$?
assert_eq "#158: normal release name renders (guard no-op)" "0" "${normalname_rc}"
assert_not_contains "#158: no length error for a normal name" "${normalname}" "limited to 63"

# --- Standalone replica validation Tests ---

# Test: rendering fails fast when repmgr is disabled with replicaCount > 0
standalone_replicas=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false \
  --set postgresql.replicaCount=1 2>&1) && standalone_replicas_rc=0 || standalone_replicas_rc=$?
assert_eq "standalone replicas: render fails when repmgr disabled with replicaCount > 0" "1" "${standalone_replicas_rc}"
assert_contains "standalone replicas: error names the constraint" "${standalone_replicas}" "requires ha.enabled=true"

# Test: rendering fails with default replicaCount (1) when only repmgr is disabled
standalone_default=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false 2>&1) && standalone_default_rc=0 || standalone_default_rc=$?
assert_eq "standalone replicas: render fails with default replicaCount when repmgr disabled" "1" "${standalone_default_rc}"

# Test: standalone with replicaCount=0 still renders
standalone_ok=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false \
  --set postgresql.replicaCount=0 2>&1) && standalone_ok_rc=0 || standalone_ok_rc=$?
assert_eq "standalone replicas: render passes with replicaCount=0" "0" "${standalone_ok_rc}"

# --- #133: repmgr-mode PostgreSQL major pinning Tests ---

# In repmgr mode the server runs from the HA image, which bundles exactly
# one PG major; postgresql.majorVersion/image.tag overrides cannot change it.
# The chart must fail fast on a mismatch instead of crash-looping the extension
# init container (extensions on) or silently running the wrong major (off).
major_mismatch=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.majorVersion=17 \
  --set postgresql.image.tag=pg17 2>&1) && major_mismatch_rc=0 || major_mismatch_rc=$?
assert_eq "major pin: render fails when postgresql.majorVersion != HA image major (#133)" "1" "${major_mismatch_rc}"
assert_contains "major pin: error names both values (#133)" "${major_mismatch}" "does not match ha.image.majorVersion"

# default (18 == 18) renders
major_default=$(helm template test-pg "${CHART_DIR}" --show-only templates/statefulset.yaml 2>&1) && major_default_rc=0 || major_default_rc=$?
assert_eq "major pin: default 18==18 renders (#133)" "0" "${major_default_rc}"

# a matched rebump to a PG17 HA image renders (a supported selection since #269)
major_rebump=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.majorVersion=17 \
  --set repmgr.image.majorVersion=17 \
  --set repmgr.image.tag=2.6.0-pg17 \
  --show-only templates/statefulset.yaml 2>&1) && major_rebump_rc=0 || major_rebump_rc=$?
assert_eq "major pin: matched repmgr.image.majorVersion rebump renders (#133)" "0" "${major_rebump_rc}"

# The OTHER direction of the mismatch. #133 only ever tested moving
# postgresql.majorVersion; the guard has to be symmetric, or parameterising the image
# (#269) could leave "HA image says 17, chart still thinks 18" -- which silently runs
# a PG17 server while every extension path the chart builds points at /18/.
major_mismatch_rev=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.image.majorVersion=17 \
  --set repmgr.image.tag=2.6.0-pg17 2>&1) && major_mismatch_rev_rc=0 || major_mismatch_rev_rc=$?
assert_eq "major pin: render fails when repmgr.image.majorVersion moves alone (#269)" "1" "${major_mismatch_rev_rc}"
assert_contains "major pin: reverse mismatch names both values (#269)" "${major_mismatch_rev}" "does not match ha.image.majorVersion"

# --- #269: PG17 is a first-class selection, not just a render that does not fail ---

# The values triple that selects PG17 (majors on both sides + the -pg17 image tag) must
# produce a StatefulSet that actually runs that image.
pg17_full=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.majorVersion=17 \
  --set postgresql.image.tag=17.10-trixie \
  --set repmgr.image.majorVersion=17 \
  --set repmgr.image.tag=2.6.0-pg17 \
  --show-only templates/statefulset.yaml 2>&1) && pg17_full_rc=0 || pg17_full_rc=$?
assert_eq "#269: PG17 selection renders" "0" "${pg17_full_rc}"
assert_contains "#269: PG17 selection uses the -pg17 HA image" "${pg17_full}" "cagriekin/pg-ha:2.6.0-pg17"

# Extensions are where a wrong major becomes a crash-looping init container: the copy
# paths are built from postgresql.majorVersion, so they must follow the selection with no
# /18/ path left behind.
pg17_ext=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=17 \
  --set postgresql.image.tag=17.10-trixie \
  --set repmgr.image.majorVersion=17 \
  --set repmgr.image.tag=2.6.0-pg17 \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#269: PG17 extension lib path" "${pg17_ext}" "/usr/lib/postgresql/17/lib"
assert_contains "#269: PG17 extension share path" "${pg17_ext}" "/usr/share/postgresql/17/extension"
assert_not_contains "#269: no PG18 paths remain under a PG17 selection" "${pg17_ext}" "postgresql/18/"

# audit.enabled=true on PG17 must preload pgaudit exactly as on 18 -- the image asserts
# postgresql-17-pgaudit at build time (see images/pg-ha/Dockerfile), so the chart side
# must not gate the preload on a major.
pg17_audit=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.audit.enabled=true \
  --set postgresql.majorVersion=17 \
  --set repmgr.image.majorVersion=17 \
  --set repmgr.image.tag=2.6.0-pg17 \
  --show-only templates/postgresql-configmap.yaml 2>&1)
# pgaudit alone: #294 made native the only mechanism, and native has no repmgr extension to
# preserve, so the chart merges nothing into the operator's list.
assert_contains "#269: audit on PG17 preloads pgaudit" "${pg17_audit}" "shared_preload_libraries = 'pgaudit'"

# --- #269 review: the TAG is what actually selects the major, so check it too ---

# The two majorVersion values are hand-typed claims; the -pgNN suffix is the artifact. A
# values file that moves one and not the other must fail at render, not run the wrong major.
tag_mismatch=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.image.tag=2.6.0-pg17 2>&1) && tag_mismatch_rc=0 || tag_mismatch_rc=$?
assert_eq "#269: render fails when the -pg17 tag disagrees with majorVersion" "1" "${tag_mismatch_rc}"
assert_contains "#269: tag mismatch names the tag and the major" "${tag_mismatch}" "is built for PostgreSQL 17"

# The reverse: majors moved to 17 but the tag left on the unsuffixed (PG18) default. No
# suffix means nothing to compare, which is why PG_MAJOR is passed to the container -- the
# entrypoint's require_pg_bindir and the agent then refuse to start the wrong image.
pgmajor_env=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.majorVersion=17 --set repmgr.image.majorVersion=17 \
  --set repmgr.image.tag=2.6.0-pg17 \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#269: PG_MAJOR env follows repmgr.image.majorVersion" "${pgmajor_env}" "value: \"17\""
pgmajor_count=$(grep -c "name: PG_MAJOR" <<< "${pgmajor_env}")
assert_eq "#269: PG_MAJOR set on both repmgr-image containers (init + postgresql)" "2" "${pgmajor_count}"

# Standalone runs the official postgres image, which knows nothing of PG_MAJOR; setting it
# there would be misleading noise.
pgmajor_standalone=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false --set postgresql.replicaCount=0 \
  --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "#269: standalone does not set PG_MAJOR" "${pgmajor_standalone}" "name: PG_MAJOR"

# the pin only applies in repmgr mode: standalone may run any major
major_standalone=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false \
  --set postgresql.replicaCount=0 \
  --set postgresql.majorVersion=17 \
  --set postgresql.image.tag=pg17 \
  --show-only templates/statefulset.yaml 2>&1) && major_standalone_rc=0 || major_standalone_rc=$?
assert_eq "major pin: standalone is unconstrained by HA image major (#133)" "0" "${major_standalone_rc}"

# --- Primary Service selector Tests ---

# Test: selector bootstraps to pod-0 when no live Service exists (lookup is
# empty under helm template; in-cluster preservation is covered by the
# upgrade-after-failover assertions in test-failover.sh)
svc_selector=$(helm template test-pg "${CHART_DIR}" --show-only templates/service.yaml 2>&1)
assert_contains "service selector: bootstraps to pod-0 with repmgr" "${svc_selector}" "statefulset.kubernetes.io/pod-name: test-pg-0"

svc_selector_standalone=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false \
  --set postgresql.replicaCount=0 \
  --show-only templates/service.yaml 2>&1)
assert_contains "service selector: pod-0 in standalone mode" "${svc_selector_standalone}" "statefulset.kubernetes.io/pod-name: test-pg-0"

# --- Primary discovery and repmgrd pre-register Tests ---

# The StatefulSet runs replicaCount + 1 pods (ordinals 0..replicaCount), so the postStart
# discovery loop must reach ordinal replicaCount; replicaCount=2 disambiguates from the
# old off-by-one bound (#177).
discovery_sts=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.replicaCount=2 \
  --set postgresql.lifecycle.postStart.additionalCommands="echo noop" \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "discovery loops: scan ordinals 0..replicaCount" "${discovery_sts}" "seq 0 2"
assert_not_contains "postStart discovery: off-by-one bound is gone" "${discovery_sts}" "seq 0 1)"
assert_not_contains "peer scan: hardcoded seq 0 9 is gone" "${discovery_sts}" "seq 0 9"

# --- nodeSelector and tolerations Tests ---

# Test: nodeSelector/tolerations not rendered by default on statefulset
assert_not_contains "default: no nodeSelector on statefulset" "${minimal}" "nodeSelector:"
assert_not_contains "default: no tolerations on statefulset" "${minimal}" "tolerations:"

# Test: nodeSelector/tolerations not rendered by default on pgpool
assert_not_contains "default pgpool: no nodeSelector" "${full}" "nodeSelector:"
assert_not_contains "default pgpool: no tolerations on pgpool" "${full}" "tolerations:"

# Test: postgresql nodeSelector renders on statefulset
sts_nodeselector=$(helm template test-pg "${CHART_DIR}" \
  --set 'postgresql.nodeSelector.node\.kubernetes\.io/workload-type=stateful' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "postgresql nodeSelector: renders on statefulset" "${sts_nodeselector}" "node.kubernetes.io/workload-type: stateful"

# Test: postgresql tolerations render on statefulset
sts_tolerations=$(helm template test-pg "${CHART_DIR}" \
  --set 'postgresql.tolerations[0].key=workload-type' \
  --set 'postgresql.tolerations[0].operator=Equal' \
  --set 'postgresql.tolerations[0].value=stateful' \
  --set 'postgresql.tolerations[0].effect=NoSchedule' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "postgresql tolerations: key renders" "${sts_tolerations}" "key: workload-type"
assert_contains "postgresql tolerations: value renders" "${sts_tolerations}" "value: stateful"
assert_contains "postgresql tolerations: effect renders" "${sts_tolerations}" "effect: NoSchedule"

# Test: pgpool nodeSelector renders on deployment
pgpool_nodeselector=$(helm template test-pg "${CHART_DIR}" \
  --set pgpool.enabled=true \
  --set 'pgpool.nodeSelector.node\.kubernetes\.io/workload-type=stateful' \
  --show-only templates/pgpool-deployment.yaml 2>&1)
assert_contains "pgpool nodeSelector: renders on deployment" "${pgpool_nodeselector}" "node.kubernetes.io/workload-type: stateful"

# Test: pgpool tolerations render on deployment
pgpool_tolerations=$(helm template test-pg "${CHART_DIR}" \
  --set pgpool.enabled=true \
  --set 'pgpool.tolerations[0].key=workload-type' \
  --set 'pgpool.tolerations[0].operator=Equal' \
  --set 'pgpool.tolerations[0].value=stateful' \
  --set 'pgpool.tolerations[0].effect=NoSchedule' \
  --show-only templates/pgpool-deployment.yaml 2>&1)
assert_contains "pgpool tolerations: key renders" "${pgpool_tolerations}" "key: workload-type"
assert_contains "pgpool tolerations: value renders" "${pgpool_tolerations}" "value: stateful"
assert_contains "pgpool tolerations: effect renders" "${pgpool_tolerations}" "effect: NoSchedule"

# Test: nodeSelector coexists with affinity on statefulset
sts_both=$(helm template test-pg "${CHART_DIR}" \
  --set 'postgresql.nodeSelector.node\.kubernetes\.io/workload-type=stateful' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "nodeSelector+affinity: nodeSelector present" "${sts_both}" "nodeSelector:"
assert_contains "nodeSelector+affinity: default anti-affinity still present" "${sts_both}" "podAntiAffinity"

# Test: helm lint passes with nodeSelector and tolerations
lint_output=$(helm lint "${CHART_DIR}" \
  --set 'postgresql.nodeSelector.node\.kubernetes\.io/workload-type=stateful' \
  --set 'postgresql.tolerations[0].key=workload-type' \
  --set 'postgresql.tolerations[0].operator=Equal' \
  --set 'postgresql.tolerations[0].value=stateful' \
  --set 'postgresql.tolerations[0].effect=NoSchedule' \
  --set pgpool.enabled=true \
  --set 'pgpool.nodeSelector.node\.kubernetes\.io/workload-type=stateful' \
  --set 'pgpool.tolerations[0].key=workload-type' \
  --set 'pgpool.tolerations[0].operator=Equal' \
  --set 'pgpool.tolerations[0].value=stateful' \
  --set 'pgpool.tolerations[0].effect=NoSchedule' \
  2>&1) && lint_rc=0 || lint_rc=$?
assert_eq "helm lint with nodeSelector and tolerations passes" "0" "${lint_rc}"

# --- imagePullSecrets Tests ---

# Test: no imagePullSecrets rendered by default
assert_not_contains "default: no imagePullSecrets in minimal render" "${minimal}" "imagePullSecrets"
assert_not_contains "default: no imagePullSecrets in full render" "${full}" "imagePullSecrets"

# Test: imagePullSecrets propagates to statefulset, pgpool, exporter, backup
# cronjob, and the monitoring-user hook Job pod templates (one occurrence each)
ips_full=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --set 'imagePullSecrets[0].name=registry-cred' \
  --set backup.enabled=true \
  --set backup.s3.endpoint=https://s3.example.com \
  --set backup.s3.bucket=test-backups \
  --set backup.existingSecret.name=s3-backup-creds \
  2>&1)
ips_count=$(printf '%s' "${ips_full}" | grep -c "name: registry-cred" || true)
assert_eq "imagePullSecrets: statefulset, pgpool, exporter, backup, monitoring-user all carry the secret" "5" "${ips_count}"

# Test: imagePullSecrets propagates to both pgbackrest cronjob pod templates
ips_pgbackrest=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set 'imagePullSecrets[0].name=registry-cred' \
  --show-only templates/pgbackrest-cronjob.yaml 2>&1)
ips_pgb_count=$(printf '%s' "${ips_pgbackrest}" | grep -c "name: registry-cred" || true)
assert_eq "imagePullSecrets: both pgbackrest cronjobs carry the secret" "2" "${ips_pgb_count}"

# --- priorityClassName Tests ---

# Test: no priorityClassName rendered by default
assert_not_contains "default: no priorityClassName in minimal render" "${minimal}" "priorityClassName"
assert_not_contains "default: no priorityClassName in full render" "${full}" "priorityClassName"

# Test: per-component priorityClassName renders on each pod template
prio=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --set postgresql.priorityClassName=db-critical \
  --set pgpool.priorityClassName=pool-prio \
  --set prometheusExporter.priorityClassName=exp-prio \
  --set backup.enabled=true \
  --set backup.priorityClassName=backup-prio \
  --set backup.s3.endpoint=https://s3.example.com \
  --set backup.s3.bucket=test-backups \
  --set backup.existingSecret.name=s3-backup-creds \
  2>&1)
assert_contains "priorityClassName: statefulset carries db-critical" "${prio}" "priorityClassName: db-critical"
assert_contains "priorityClassName: pgpool carries pool-prio" "${prio}" "priorityClassName: pool-prio"
assert_contains "priorityClassName: exporter carries exp-prio" "${prio}" "priorityClassName: exp-prio"
assert_contains "priorityClassName: backup cronjob carries backup-prio" "${prio}" "priorityClassName: backup-prio"

# Test: pgbackrest cronjob priorityClassName renders on both cronjobs
prio_pgbackrest=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set pgbackrest.cronjob.priorityClassName=pgb-prio \
  --show-only templates/pgbackrest-cronjob.yaml 2>&1)
prio_pgb_count=$(printf '%s' "${prio_pgbackrest}" | grep -c "priorityClassName: pgb-prio" || true)
assert_eq "priorityClassName: both pgbackrest cronjobs carry pgb-prio" "2" "${prio_pgb_count}"

# --- PostgreSQL Liveness Probe failureThreshold Tests ---

# Test: with default values the postgresql container liveness probe uses
# failureThreshold 10 while readiness stays at 6
probes_default=$(helm template test-pg "${CHART_DIR}" \
  --show-only templates/statefulset.yaml 2>&1)
# the manifest contains a second livenessProbe (service-updater sidecar);
# the postgresql container's block renders first, so keep only that one
pg_liveness=$(printf '%s' "${probes_default}" \
  | sed -n '/livenessProbe:/,/failureThreshold:/p' \
  | sed -n '1,/failureThreshold:/p')
assert_contains "liveness probe: default failureThreshold is 10" "${pg_liveness}" "failureThreshold: 10"
pg_readiness=$(printf '%s' "${probes_default}" \
  | sed -n '/readinessProbe:/,/failureThreshold:/p')
assert_contains "readiness probe: default failureThreshold is 12 (60s at the 5s period)" "${pg_readiness}" "failureThreshold: 12"
assert_contains "readiness probe: default period is 5s" "${pg_readiness}" "periodSeconds: 5"
pg_startup=$(helm template test-pg "${CHART_DIR}" --show-only templates/statefulset.yaml 2>&1 \
  | sed -n '/startupProbe:/,/failureThreshold:/p')
assert_contains "startup probe: default period is 2s" "${pg_startup}" "periodSeconds: 2"
assert_contains "startup probe: ... and the budget stays 1800s (2 x 900)" "${pg_startup}" "failureThreshold: 900"

# --- Backup Retention Guard Tests (issue #21) ---

# Test: backup script verifies a recent backup exists before retention cleanup
guard_configmap=$(helm template test-pg "${CHART_DIR}" \
  --set backup.enabled=true \
  --set backup.s3.endpoint=https://s3.test \
  --set backup.s3.bucket=test \
  --set backup.existingSecret.name=test-secret \
  --show-only templates/backup-configmap.yaml 2>&1)
assert_contains "backup guard: --max-age check present (scoped to the release subpath, #143)" "${guard_configmap}" 'rclone lsf "s3:${S3_DIR}/" --files-only --max-depth 1 --include '"'"'backup_'
assert_contains "backup guard: aborts when no recent backup found" "${guard_configmap}" "aborting retention cleanup"
assert_contains "backup guard: error message goes to stderr" "${guard_configmap}" 'ERROR: No backup newer than ${RETENTION_DAYS} days'

# Test: the guard runs before the retention deletion in the script
guard_line=$(printf '%s\n' "${guard_configmap}" | grep -n -- '--max-age' | head -1 | cut -d: -f1)
delete_line=$(printf '%s\n' "${guard_configmap}" | grep -n -- 'rclone delete "s3' | head -1 | cut -d: -f1)
guard_before_delete="false"
if [ -n "${guard_line}" ] && [ -n "${delete_line}" ] && [ "${guard_line}" -lt "${delete_line}" ]; then
  guard_before_delete="true"
fi
assert_eq "backup guard: recent-backup check precedes retention deletion" "true" "${guard_before_delete}"

# --- Prometheus exporter replication lag metrics Tests ---

# Test: exporter configmap carries the pg_wal_replication custom query group.
# The group must NOT be named pg_replication: the exporter's built-in
# replication collector already registers pg_replication_lag_seconds, and a
# custom metric under the same name 500s every scrape (help-text mismatch).
exporter_cm=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --show-only templates/prometheus-exporter-configmap.yaml 2>&1)
assert_contains "exporter cm: queries.yaml key present" "${exporter_cm}" "queries.yaml: |"
assert_contains "exporter cm: pg_wal_replication query group present" "${exporter_cm}" "pg_wal_replication:"
assert_not_contains "exporter cm: no collision with built-in pg_replication group" "${exporter_cm}" "^    pg_replication:"
assert_contains "exporter cm: in_recovery gauge present" "${exporter_cm}" "pg_is_in_recovery()::int AS in_recovery"
assert_contains "exporter cm: receive/replay byte lag NULL-safe on primaries" "${exporter_cm}" "COALESCE(pg_wal_lsn_diff(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn()), 0)"
assert_contains "exporter cm: byte lag metric declared" "${exporter_cm}" "receive_replay_lag_bytes:"
replication_block=$(printf '%s\n' "${exporter_cm}" | sed -n '/pg_wal_replication:/,$p')
gauge_count=$(printf '%s' "${replication_block}" | grep -c 'usage: "GAUGE"' || true)
assert_eq "exporter cm: two GAUGE metrics in pg_wal_replication" "2" "${gauge_count}"

# #305: regression guard -- pg_wal_size_bytes/pg_wal_segments come from the
# exporter's built-in `wal` collector; a chart-defined group of the same name
# collides and breaks the whole scrape.
assert_not_contains "exporter cm #305: no chart-defined pg_wal_size group (collides with the exporter's built-in wal collector)" "${exporter_cm}" "pg_wal_size:"

# #30: WAL-archiving health metrics from pg_stat_archiver, gated on pgbackrest
# (archive_mode is on only then) and scraped on the primary.
exporter_cm_arch=$(helm template test-pg "${CHART_DIR}" --set prometheusExporter.enabled=true \
  --set pgbackrest.enabled=true --set pgbackrest.s3.endpoint=https://e --set pgbackrest.s3.bucket=b \
  --set pgbackrest.existingSecret.name=s --show-only templates/prometheus-exporter-configmap.yaml 2>&1)
assert_contains "exporter cm #30: pg_wal_archive group present when pgbackrest enabled" "${exporter_cm_arch}" "pg_wal_archive:"
assert_contains "exporter cm #30: failed_count metric declared" "${exporter_cm_arch}" "failed_count:"
assert_contains "exporter cm #30: seconds_since_last_archived metric declared" "${exporter_cm_arch}" "seconds_since_last_archived:"
assert_contains "exporter cm #30: archiver query reads pg_stat_archiver" "${exporter_cm_arch}" "FROM pg_stat_archiver"
# absent when pgbackrest disabled (no archiving); exporter_cm above is full-test (pgbackrest off)
assert_not_contains "exporter cm #30: no pg_wal_archive group when pgbackrest disabled" "${exporter_cm}" "pg_wal_archive:"

# #305: exporter PrometheusRule -- ships only when both prometheusExporter.enabled
# and prometheusExporter.prometheusRule.enabled are set; the two archive-specific
# alerts additionally require pgbackrest.enabled (pg_wal_archive_* doesn't exist
# otherwise), while PGWALSizeHigh is unconditional.
rule_off=$(helm template test-pg "${CHART_DIR}" --set prometheusExporter.enabled=true \
  --show-only templates/prometheus-exporter-prometheusrule.yaml 2>&1 || true)
assert_contains "exporter rule #305: absent when prometheusRule.enabled is false" "${rule_off}" "could not find template"

rule_no_pgbackrest=$(helm template test-pg "${CHART_DIR}" --set prometheusExporter.enabled=true \
  --set prometheusExporter.prometheusRule.enabled=true --show-only templates/prometheus-exporter-prometheusrule.yaml 2>&1)
assert_contains "exporter rule #305: PGWALSizeHigh present without pgbackrest" "${rule_no_pgbackrest}" "alert: PGWALSizeHigh"
assert_not_contains "exporter rule #305: no PGWALArchiveFailing without pgbackrest" "${rule_no_pgbackrest}" "alert: PGWALArchiveFailing"
assert_not_contains "exporter rule #305: no PGWALArchiveStale without pgbackrest" "${rule_no_pgbackrest}" "alert: PGWALArchiveStale"

rule_full=$(helm template test-pg "${CHART_DIR}" --set prometheusExporter.enabled=true \
  --set prometheusExporter.prometheusRule.enabled=true --set pgbackrest.enabled=true \
  --set pgbackrest.s3.endpoint=https://e --set pgbackrest.s3.bucket=b \
  --set pgbackrest.existingSecret.name=s --show-only templates/prometheus-exporter-prometheusrule.yaml 2>&1)
assert_contains "exporter rule #305: PGWALArchiveFailing present with pgbackrest" "${rule_full}" "alert: PGWALArchiveFailing"
assert_contains "exporter rule #305: PGWALArchiveStale present with pgbackrest" "${rule_full}" "alert: PGWALArchiveStale"
assert_contains "exporter rule #305: PGWALSizeHigh present with pgbackrest" "${rule_full}" "alert: PGWALSizeHigh"
assert_contains "exporter rule #305: threshold rendered as plain integer, not scientific notation" "${rule_full}" "> 5368709120"
assert_not_contains "exporter rule #305: no scientific-notation threshold" "${rule_full}" "e+09"
assert_contains "exporter rule #305: kind is PrometheusRule" "${rule_full}" "kind: PrometheusRule"

# #28: least-privilege monitoring user. A post-install/upgrade hook Job creates a
# pg_monitor role; the exporter connects as it, not the postgres superuser.
exp_on="--set prometheusExporter.enabled=true"
mon_secret=$(helm template test-pg "${CHART_DIR}" ${exp_on} --show-only templates/secret.yaml 2>&1)
assert_contains "#28: secret carries monitoring-password when exporter enabled" "${mon_secret}" "monitoring-password:"
mon_job=$(helm template test-pg "${CHART_DIR}" ${exp_on} --show-only templates/monitoring-user-job.yaml 2>&1)
assert_contains "#28: monitoring-user hook Job present" "${mon_job}" "name: test-pg-monitoring-user"
assert_contains "#28: hook runs post-install,post-upgrade" "${mon_job}" "post-install,post-upgrade"
assert_contains "#28: hook grants pg_monitor (read-only)" "${mon_job}" "GRANT pg_monitor"
assert_contains "#28: hook role creation is idempotent (gexec guard)" "${mon_job}" "WHERE NOT EXISTS (SELECT FROM pg_roles"
assert_contains "#28: hook makes no API calls (no SA token)" "${mon_job}" "automountServiceAccountToken: false"
mon_exp=$(helm template test-pg "${CHART_DIR}" ${exp_on} --show-only templates/prometheus-exporter-deployment.yaml 2>&1)
mon_user_block=$(printf '%s\n' "${mon_exp}" | sed -n '/name: POSTGRES_USER/,/POSTGRES_DATABASE/p')
assert_contains "#28: exporter connects as the monitoring user, not the superuser" "${mon_user_block}" 'value: "monitoring"'
assert_contains "#28: exporter password from the monitoring-password secret key" "${mon_user_block}" "key: monitoring-password"
# disabled -> no hook Job, no monitoring-password, exporter falls back to the superuser secret
mon_off_all=$(helm template test-pg "${CHART_DIR}" ${exp_on} --set prometheusExporter.monitoringUser.enabled=false 2>&1)
assert_not_contains "#28: no hook Job when monitoringUser disabled" "${mon_off_all}" "monitoring-user"
mon_off_exp=$(helm template test-pg "${CHART_DIR}" ${exp_on} --set prometheusExporter.monitoringUser.enabled=false --show-only templates/prometheus-exporter-deployment.yaml 2>&1)
mon_off_block=$(printf '%s\n' "${mon_off_exp}" | sed -n '/name: POSTGRES_USER/,/POSTGRES_DATABASE/p')
assert_contains "#28: disabled falls back to the superuser username key" "${mon_off_block}" "key: username"

# #218: declarative databases/roles/grants.
# default-empty -> no hook Job (byte-identical install).
assert_not_contains "#218: no databases-roles Job by default" "${minimal}" "component: databases-roles"
dr_args=(
  --set-json 'postgresql.roles=[{"name":"app","grants":[{"database":"appdb","privileges":["CONNECT"]},{"database":"appdb","schema":"public","objects":"ALL_TABLES","privileges":["SELECT","INSERT"]}]},{"name":"readers","login":false}]'
  --set-json 'postgresql.databases=[{"name":"appdb","owner":"app","extensions":["pg_stat_statements"]}]'
)
dr_job=$(helm template test-pg "${CHART_DIR}" "${dr_args[@]}" --show-only templates/databases-roles-job.yaml 2>&1)
assert_contains "#218: databases-roles hook Job present when set" "${dr_job}" "name: test-pg-databases-roles"
assert_contains "#218: is a post-install/upgrade hook" "${dr_job}" "post-install,post-upgrade"
assert_contains "#218: makes no API calls (no SA token)" "${dr_job}" "automountServiceAccountToken: false"
# roles: idempotent create + password via \getenv (never argv), login flags honored.
assert_contains "#218: CREATE ROLE is conditional/idempotent" "${dr_job}" "WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'app')"
assert_contains "#218: login role gets LOGIN + password from env via getenv" "${dr_job}" "ALTER ROLE \"app\" WITH LOGIN PASSWORD :'p0'"
assert_contains "#218: password read from the environment with getenv (not argv)" "${dr_job}" "getenv p0 ACL_PASS_0"
assert_contains "#218: login:false yields a NOLOGIN role" "${dr_job}" "CREATE ROLE %I NOLOGIN', 'readers'"
# databases: idempotent create + owner, extensions, grants (incl. default privileges).
assert_contains "#218: CREATE DATABASE conditional with owner" "${dr_job}" "format('CREATE DATABASE %I OWNER %I', 'appdb', 'app')"
assert_contains "#218: per-database extension created idempotently" "${dr_job}" 'CREATE EXTENSION IF NOT EXISTS "pg_stat_statements"'
assert_contains "#218: database-level grant" "${dr_job}" 'GRANT CONNECT ON DATABASE "appdb" TO "app"'
assert_contains "#218: ALL TABLES grant + default privileges for future objects" "${dr_job}" 'GRANT SELECT, INSERT ON ALL TABLES IN SCHEMA "public" TO "app"; ALTER DEFAULT PRIVILEGES IN SCHEMA "public" GRANT SELECT, INSERT ON TABLES TO "app"'
# password plumbing: chart-generated key in the chart Secret, secretKeyRef env, none in a ConfigMap.
dr_secret=$(helm template test-pg "${CHART_DIR}" "${dr_args[@]}" --show-only templates/secret.yaml 2>&1)
assert_contains "#218: chart-generated role password persisted in the Secret" "${dr_secret}" "app-acl-password:"
assert_not_contains "#218: NOLOGIN role gets no generated password" "${dr_secret}" "readers-acl-password:"
assert_contains "#218: role password wired via secretKeyRef (not the ConfigMap)" "${dr_job}" "key: \"app-acl-password\""
# render guards (token denylist / identifiers / reserved / owner) -- enforced by fail, not schema.
g() { helm template test-pg "${CHART_DIR}" "$@" --show-only templates/databases-roles-job.yaml 2>&1; }
# database "postgres" is the default primary db -> passes the grant-db guard, reaching the privilege check.
assert_contains "#218 guard: privilege allowlist rejects arbitrary SQL keywords" "$(g --set-json 'postgresql.roles=[{"name":"app","grants":[{"database":"postgres","privileges":["DROP"]}]}]')" "allowlist"
assert_contains "#218 guard: reserved role name rejected (unconditional)" "$(g --set repmgr.enabled=false --set postgresql.replicaCount=0 --set-json 'postgresql.roles=[{"name":"repmgr"}]')" "reserved/internal"
assert_contains "#218 guard: duplicate role rejected" "$(g --set-json 'postgresql.roles=[{"name":"a"},{"name":"a"}]')" "duplicate"
assert_contains "#218 guard: owner must be a declared role or the primary user" "$(g --set-json 'postgresql.databases=[{"name":"d","owner":"ghost"}]')" "must be declared"
# new guards from the high-effort review: objects-needs-schema, grant-db existence, memberOf existence.
assert_contains "#218 guard: objects without schema rejected (no silent DB-level downgrade)" "$(g --set-json 'postgresql.databases=[{"name":"d"}]' --set-json 'postgresql.roles=[{"name":"app","grants":[{"database":"d","objects":"ALL_TABLES","privileges":["SELECT"]}]}]')" "requires a schema"
assert_contains "#218 guard: grant target database must be declared or primary" "$(g --set-json 'postgresql.roles=[{"name":"app","grants":[{"database":"ghostdb","privileges":["CONNECT"]}]}]')" "must be declared in postgresql.databases"
assert_contains "#218 guard: memberOf must be a declared or pg_* role" "$(g --set-json 'postgresql.roles=[{"name":"app","memberOf":["typo"]}]')" "must be a role declared"
assert_contains "#218: built-in pg_* role allowed in memberOf" "$(g --set-json 'postgresql.roles=[{"name":"app","memberOf":["pg_read_all_data"]}]')" "GRANT \"pg_read_all_data\" TO \"app\""
# "pattern" substring is stable across helm 3.x/4.x schema-error phrasings (the full
# message wording differs by version, as the enum message does).
assert_contains "#218 guard: invalid identifier rejected (schema pattern)" "$(g --set-json 'postgresql.databases=[{"name":"bad-name"}]')" "pattern"

# Test: exporter container loads the custom queries file from the configmap mount
assert_contains "exporter: extend.query-path flag wired" "${full}" "extend.query-path=/config/queries.yaml"
exporter_deploy=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --show-only templates/prometheus-exporter-deployment.yaml 2>&1)
config_mounts=$(printf '%s' "${exporter_deploy}" | grep -c "mountPath: /config" || true)
assert_eq "exporter: configmap mounted in init and exporter containers" "2" "${config_mounts}"

# Test: minimal values still render no exporter queries
assert_not_contains "minimal: no replication query group" "${minimal}" "pg_wal_replication:"

# --- Zone-Aware Pod Anti-Affinity Tests ---

# Test: default statefulset affinity keeps the required hostname term and
# adds a preferred zone term
sts_zone=$(helm template test-pg "${CHART_DIR}" \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "zone affinity: required hostname term present" "${sts_zone}" "topologyKey: kubernetes.io/hostname"
assert_contains "zone affinity: hostname term is required" "${sts_zone}" "requiredDuringSchedulingIgnoredDuringExecution"
assert_contains "zone affinity: preferred zone term present" "${sts_zone}" "topologyKey: topology.kubernetes.io/zone"
assert_contains "zone affinity: zone term is preferred" "${sts_zone}" "preferredDuringSchedulingIgnoredDuringExecution"
assert_contains "zone affinity: zone term weight is 100" "${sts_zone}" "weight: 100"

# Test: user-supplied postgresql.affinity replaces the default block
# wholesale (no default hostname or zone terms remain)
sts_custom_aff=$(helm template test-pg "${CHART_DIR}" \
  --set 'postgresql.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].key=custom-affinity-key' \
  --set 'postgresql.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].operator=Exists' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "zone affinity: custom affinity renders" "${sts_custom_aff}" "custom-affinity-key"
assert_not_contains "zone affinity: custom affinity drops default zone term" "${sts_custom_aff}" "topology.kubernetes.io/zone"
assert_not_contains "zone affinity: custom affinity drops default hostname term" "${sts_custom_aff}" "topologyKey: kubernetes.io/hostname"

# Test: pgpool default affinity is unchanged (no zone term)
pgpool_aff=$(helm template test-pg "${CHART_DIR}" \
  --set pgpool.enabled=true \
  --show-only templates/pgpool-deployment.yaml 2>&1)
assert_contains "zone affinity: pgpool keeps hostname anti-affinity" "${pgpool_aff}" "topologyKey: kubernetes.io/hostname"
assert_not_contains "zone affinity: pgpool has no zone term" "${pgpool_aff}" "topology.kubernetes.io/zone"

# --- repmgr monitoring history (#286: removed with repmgrd) ---

# repmgr.monitoring_history was only ever written by repmgrd, and the daily
# `repmgr cluster cleanup --keep-history` prune ran in the repmgrd sidecar. Both are
# gone, so no render may carry either the loop or the retention env.
mhd_sts=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-repmgr.yaml" \
  --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "#286: no monitoring-history cleanup loop" "${mhd_sts}" "cluster cleanup"
assert_not_contains "#286: no MONITORING_HISTORY_DAYS env" "${mhd_sts}" "MONITORING_HISTORY_DAYS"
assert_not_contains "minimal: no monitoring history cleanup" "${minimal}" "cluster cleanup"
assert_not_contains "minimal: no MONITORING_HISTORY_DAYS env" "${minimal}" "MONITORING_HISTORY_DAYS"

# --- postgresql.majorVersion Extension Path Tests ---

# Test: default majorVersion (18) renders /18/ extension paths in both init
# containers and the postgresql container volumeMounts
extpaths_default=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-repmgr.yaml" \
  --set postgresql.extensions.enabled=true \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "majorVersion default: ext-lib mountPath uses /usr/lib/postgresql/18/lib" "${extpaths_default}" "mountPath: /usr/lib/postgresql/18/lib"
assert_contains "majorVersion default: ext-share mountPath uses /usr/share/postgresql/18/extension" "${extpaths_default}" "mountPath: /usr/share/postgresql/18/extension"
ext_lib_count=$(printf '%s' "${extpaths_default}" | grep -c "/usr/lib/postgresql/18/lib" || true)
ext_share_count=$(printf '%s' "${extpaths_default}" | grep -c "/usr/share/postgresql/18/extension" || true)
# copy-base-ext cp + copy-ext cp + postgresql volumeMount = 3 each (LD_LIBRARY_PATH,
# #309, only renders when extraLibs is also set -- not exercised by this fixture)
assert_eq "majorVersion default: three /usr/lib/postgresql/18/lib occurrences" "3" "${ext_lib_count}"
assert_eq "majorVersion default: three /usr/share/postgresql/18/extension occurrences" "3" "${ext_share_count}"

# Test: overriding majorVersion swaps every extension path, leaving no /18/.
# In repmgr mode the major pin (#133) requires repmgr.image.majorVersion to move
# in lockstep, so set both to model a HA image rebuilt for the new major.
extpaths_19=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-repmgr.yaml" \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion=19 \
  --set repmgr.image.majorVersion=19 \
  --set repmgr.image.tag=2.6.0-pg19 \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "majorVersion=19: ext-lib mountPath uses /usr/lib/postgresql/19/lib" "${extpaths_19}" "mountPath: /usr/lib/postgresql/19/lib"
assert_contains "majorVersion=19: ext-share mountPath uses /usr/share/postgresql/19/extension" "${extpaths_19}" "mountPath: /usr/share/postgresql/19/extension"
ext19_lib_count=$(printf '%s' "${extpaths_19}" | grep -c "/usr/lib/postgresql/19/lib" || true)
ext19_share_count=$(printf '%s' "${extpaths_19}" | grep -c "/usr/share/postgresql/19/extension" || true)
assert_eq "majorVersion=19: three /usr/lib/postgresql/19/lib occurrences" "3" "${ext19_lib_count}"
assert_eq "majorVersion=19: three /usr/share/postgresql/19/extension occurrences" "3" "${ext19_share_count}"
assert_not_contains "majorVersion=19: no /18/ paths remain in statefulset" "${extpaths_19}" "postgresql/18/"

# Test: empty majorVersion fails fast when extensions are enabled. Run standalone
# so this exercises the extensions `required` guard; the repmgr-major pin (#133)
# would otherwise fire first in repmgr mode (covered by the major-pin tests).
extpaths_empty=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false \
  --set postgresql.replicaCount=0 \
  --set postgresql.extensions.enabled=true \
  --set postgresql.majorVersion= \
  --show-only templates/statefulset.yaml 2>&1) && extpaths_empty_rc=0 || extpaths_empty_rc=$?
assert_eq "majorVersion empty: render fails when extensions enabled" "1" "${extpaths_empty_rc}"
assert_contains "majorVersion empty: error names postgresql.majorVersion" "${extpaths_empty}" "postgresql.majorVersion is required"

# Test: empty majorVersion is ignored while extensions stay disabled (standalone;
# in repmgr mode the major pin requires it to match the HA image major)
helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false \
  --set postgresql.replicaCount=0 \
  --set postgresql.majorVersion= \
  --show-only templates/statefulset.yaml >/dev/null 2>&1 && extpaths_off_rc=0 || extpaths_off_rc=$?
assert_eq "majorVersion empty: render succeeds with extensions disabled" "0" "${extpaths_off_rc}"

# --- PGPool admin credentials Tests ---

# Test: chart-managed admin Secret renders the values from pgpool.admin
pcp_secret=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --show-only templates/pgpool-secret.yaml 2>&1)
assert_contains "pgpool admin: chart-managed secret rendered" "${pcp_secret}" "name: test-pg-pgpool-admin"
# "admin" base64-encoded
assert_contains "pgpool admin: secret carries username" "${pcp_secret}" "username: \"YWRtaW4=\""
assert_contains "pgpool admin: secret carries password" "${pcp_secret}" "password: \"YWRtaW4=\""

# Test: admin Secret is gated on pgpool.enabled
assert_not_contains "pgpool admin: no admin secret when pgpool disabled" "${minimal}" "pgpool-admin"

# Test: plaintext admin password never lands in a ConfigMap
pcp_full=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --set pgpool.admin.password=pcp-sup3r-secret 2>&1)
pcp_configmaps=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --set pgpool.admin.password=pcp-sup3r-secret \
  --show-only templates/pgpool-configmap.yaml 2>&1)
assert_not_contains "pgpool admin: plaintext password absent from pgpool configmap" "${pcp_configmaps}" "pcp-sup3r-secret"
assert_not_contains "pgpool admin: pcp.conf no longer shipped via configmap" "${pcp_configmaps}" "pcp.conf"
assert_not_contains "pgpool admin: plaintext password absent from full render" "${pcp_full}" "pcp-sup3r-secret"
# "pcp-sup3r-secret" base64-encoded
assert_contains "pgpool admin: full render carries password only base64-encoded" "${pcp_full}" "cGNwLXN1cDNyLXNlY3JldA=="

# Test: deployment wires admin credentials from the chart-managed Secret
pcp_deploy=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --show-only templates/pgpool-deployment.yaml 2>&1)
assert_contains "pgpool admin: deployment has PCP_ADMIN_USER env" "${pcp_deploy}" "name: PCP_ADMIN_USER"
assert_contains "pgpool admin: deployment has PCP_ADMIN_PASSWORD env" "${pcp_deploy}" "name: PCP_ADMIN_PASSWORD"
pcp_ref_count=$(printf '%s' "${pcp_deploy}" | grep -c "name: test-pg-pgpool-admin" || true)
assert_eq "pgpool admin: deployment references chart-managed secret twice" "2" "${pcp_ref_count}"
# #130: pcp.conf must be md5(password) -- pgpool PCP auth rejects sha256, which
# made every pcp_* admin command fail. md5sum of the raw password equals pg_md5.
assert_contains "pgpool admin: pcp.conf hashed with md5 (#130)" "${pcp_deploy}" "md5sum"
assert_not_contains "pgpool admin: pcp.conf not hashed with sha256 (#130)" "${pcp_deploy}" "sha256sum"

# Test: existingSecret mode omits the chart-managed Secret and uses the named one
pcp_ext=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --set pgpool.admin.existingSecret.enabled=true \
  --set pgpool.admin.existingSecret.name=my-pcp-secret \
  --set pgpool.admin.existingSecret.usernameKey=pcp-user \
  --set pgpool.admin.existingSecret.passwordKey=pcp-pass 2>&1)
assert_not_contains "pgpool admin existingSecret: chart-managed secret omitted" "${pcp_ext}" "test-pg-pgpool-admin"
assert_contains "pgpool admin existingSecret: named secret referenced" "${pcp_ext}" "name: my-pcp-secret"
assert_contains "pgpool admin existingSecret: username key referenced" "${pcp_ext}" "key: pcp-user"
assert_contains "pgpool admin existingSecret: password key referenced" "${pcp_ext}" "key: pcp-pass"

# Test: existingSecret mode without a name fails fast
pcp_noname=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --set pgpool.admin.existingSecret.enabled=true 2>&1) && pcp_noname_rc=0 || pcp_noname_rc=$?
assert_eq "pgpool admin existingSecret: missing name fails" "1" "${pcp_noname_rc}"
assert_contains "pgpool admin existingSecret: missing name error names the value" "${pcp_noname}" "pgpool.admin.existingSecret.name is required"

# #137: postgresql.existingSecret.enabled=true with no name must fail fast, not
# render an empty secretKeyRef.name across the StatefulSet/pgpool/exporter/backup
pg_secret_noname=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.existingSecret.enabled=true 2>&1) && pg_secret_noname_rc=0 || pg_secret_noname_rc=$?
assert_eq "#137: postgresql.existingSecret missing name fails" "1" "${pg_secret_noname_rc}"
assert_contains "#137: postgresql.existingSecret missing name error names the value" "${pg_secret_noname}" "postgresql.existingSecret.name is required"
# with a name it renders and references the named secret
pg_secret_named=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.existingSecret.enabled=true \
  --set postgresql.existingSecret.name=my-pg-secret \
  --show-only templates/statefulset.yaml 2>&1) && pg_secret_named_rc=0 || pg_secret_named_rc=$?
assert_eq "#137: postgresql.existingSecret with a name renders" "0" "${pg_secret_named_rc}"
assert_contains "#137: postgresql.existingSecret named secret referenced" "${pg_secret_named}" "name: my-pg-secret"

# Test: removed pgpool.adminUsername/adminPassword values fail fast
pcp_legacy=$(helm template test-pg "${CHART_DIR}" \
  --set pgpool.enabled=true \
  --set pgpool.adminPassword=admin 2>&1) && pcp_legacy_rc=0 || pcp_legacy_rc=$?
assert_eq "pgpool admin: legacy adminPassword fails" "1" "${pcp_legacy_rc}"
assert_contains "pgpool admin: legacy value error points at pgpool.admin" "${pcp_legacy}" "pgpool.adminUsername and pgpool.adminPassword were removed"

# --- Read-Only Replica Service Tests ---

# Test: readonly service renders with repmgr values and selects the standby
# role label maintained by the service-updater
ro_svc=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-repmgr.yaml" \
  --show-only templates/service-readonly.yaml 2>&1)
assert_contains "readonly: service named with -readonly suffix" "${ro_svc}" "name: test-pg-readonly"
assert_contains "readonly: selector targets standby role" "${ro_svc}" "pg-role: standby"
assert_contains "readonly: selector keeps postgresql component" "${ro_svc}" "app.kubernetes.io/component: postgresql"
assert_contains "readonly: service port wired like primary service" "${ro_svc}" "port: 5432"
assert_contains "readonly: targetPort is postgresql" "${ro_svc}" "targetPort: postgresql"
assert_not_contains "readonly: selector never pins a pod-name" "${ro_svc}" "statefulset.kubernetes.io/pod-name"

# Test: readonly service is not rendered in standalone (minimal) mode
assert_not_contains "minimal: no readonly service" "${minimal}" "test-pg-readonly"

# Test: rbac grants pods list (unscoped) for role labeling; get/patch are scoped
# to the StatefulSet pods and delete is gated on fence mode (detailed in the
# #154 least-privilege tests above)
ro_role=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-repmgr.yaml" \
  --show-only templates/rbac.yaml 2>&1)
assert_contains "readonly: rbac grants pods list for role labeling" "${ro_role}" 'verbs: \["list"\]'

# #286: the convergent pg-role labeling and the core/v1 PrimaryChanged audit Event were
# both service-updater shell. The agent does the labeling through the API (internal/k8s,
# Go tests) and records failover decisions in a structured audit log rather than Events --
# so the Role carries no `events` create grant at all.
ro_role_events=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-repmgr.yaml" \
  --show-only templates/rbac.yaml 2>&1)
assert_not_contains "#286: Role grants no events create (agent uses an audit log)" "${ro_role_events}" 'resources: \["events"\]'
assert_not_contains "#286: Role has no unscoped configmaps get/create/patch rule" "${ro_role_events}" 'verbs: \["get", "create", "patch"\]'

# --- Stale-Primary Guard Wiring Tests (issue #123) ---
# The guard itself lives in the HA image entrypoint (so it runs on every
# container start, including container-only restarts the init container
# misses). The chart's job is only to invoke the entrypoint cleanly and pass
# the cluster size the peer scan needs.

guard_sts=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-repmgr.yaml" \
  --show-only templates/statefulset.yaml 2>&1)
# repmgr mode runs the image entrypoint directly (no chart-side wrapper)
assert_contains "stale guard: postgresql container runs the image entrypoint" "${guard_sts}" '"/usr/local/bin/entrypoint.sh"'
assert_not_contains "stale guard: no chart-side wrapper script" "${guard_sts}" "refusing to start read-write"
# #373: the chart no longer passes a node count. REPMGR_NODE_COUNT was replicaCount + 1 rendered
# into the pod template, which made every scale roll every pod; the agent reads spec.replicas of
# its StatefulSet instead, so the env must be gone from BOTH modes and the Role must grant the read.
assert_not_contains "#373: no REPMGR_NODE_COUNT in the HA pod template" "${guard_sts}" "REPMGR_NODE_COUNT"
assert_not_contains "#373: no REPMGR_NODE_COUNT in the standalone pod template" "${minimal}" "REPMGR_NODE_COUNT"

# --- pgvector parity (#126) ---
# pgvector/templates/ are symlinks to pg/templates/ but pgvector/values.yaml is
# an independent copy, so a value the shared template dereferences can be
# missing in pgvector and silently break rendering. The shared backup-cronjob
# reads backup.mc.image.* and the backup securityContexts; render the pgvector
# chart with backups enabled (the case that previously nil-pointered) and
# confirm both the mc image and a non-null securityContext appear.
PGVECTOR_DIR="$(cd "${CHART_DIR}/../pgvector" && pwd)"
pgv_backup_rc=0
pgv_backup=$(helm template test-pgv "${PGVECTOR_DIR}" \
  --set backup.enabled=true \
  --set backup.s3.endpoint=https://s3.example.com \
  --set backup.s3.bucket=b \
  --set backup.existingSecret.name=creds \
  --show-only templates/backup-cronjob.yaml 2>&1) || pgv_backup_rc=$?
assert_eq "pgvector #126: renders with backup enabled" "0" "${pgv_backup_rc}"
assert_contains "pgvector #126: backup rclone image present" "${pgv_backup}" "rclone/rclone:"
assert_contains "pgvector #126: backup container securityContext populated" "${pgv_backup}" "runAsUser: 999"
assert_not_contains "pgvector #126: no null securityContext" "${pgv_backup}" "securityContext: null"
# #31 parity: the backup-validation CronJob is a separate template; without the
# pgvector symlink the feature renders nothing despite the values claiming it runs.
pgv_val=$(helm template test-pgv "${PGVECTOR_DIR}" \
  --set backup.enabled=true --set backup.s3.endpoint=https://s3.example.com \
  --set backup.s3.bucket=b --set backup.existingSecret.name=creds \
  --set backup.validation.enabled=true --show-only templates/backup-validation-cronjob.yaml 2>&1)
assert_contains "pgvector #31: backup-validation CronJob renders (symlink present)" "${pgv_val}" "app.kubernetes.io/component: backup-validation"
assert_contains "pgvector #31: validation runs as the official-postgres uid 999" "${pgv_val}" "runAsUser: 999"
# #38 parity: the pgbackrest PITR validation CronJob is a new template; without the
# pgvector symlink the feature renders nothing despite the values exposing it.
pgv_pgbr_val=$(helm template test-pgv "${PGVECTOR_DIR}" \
  --set pgbackrest.enabled=true --set repmgr.enabled=true \
  --set pgbackrest.s3.endpoint=https://s3.example.com --set pgbackrest.s3.bucket=b \
  --set pgbackrest.existingSecret.name=creds --set pgbackrest.validation.enabled=true \
  --show-only templates/pgbackrest-validation-cronjob.yaml 2>&1)
assert_contains "pgvector #38: pgbackrest-validation CronJob renders (symlink present)" "${pgv_pgbr_val}" "app.kubernetes.io/component: pgbackrest-validation"
assert_contains "pgvector #38: restores into a throwaway PGDATA, not the live dir" "${pgv_pgbr_val}" "value: /work/pgdata"
# validate.sh now lives in pgbackrest-configmap.yaml (also symlinked): a missing pgvector
# symlink for THAT template would pass the CronJob check above but break the Job at runtime.
pgv_pgbr_cm=$(helm template test-pgv "${PGVECTOR_DIR}" \
  --set pgbackrest.enabled=true --set repmgr.enabled=true \
  --set pgbackrest.s3.endpoint=https://s3.example.com --set pgbackrest.s3.bucket=b \
  --set pgbackrest.existingSecret.name=creds --set pgbackrest.validation.enabled=true \
  --show-only templates/pgbackrest-configmap.yaml 2>&1)
assert_contains "pgvector #38: validate.sh renders from the ConfigMap (symlink present)" "${pgv_pgbr_cm}" "validate.sh:"
assert_contains "pgvector #38: validate.sh body inherited (archive_mode safeguard)" "${pgv_pgbr_cm}" "archive_mode=off"
# #218 parity: the databases-roles hook Job is a new template; without the pgvector
# symlink the feature renders nothing despite the values exposing roles/databases.
pgv_dr=$(helm template test-pgv "${PGVECTOR_DIR}" \
  --set-json 'postgresql.roles=[{"name":"app","grants":[{"database":"appdb","privileges":["CONNECT"]}]}]' \
  --set-json 'postgresql.databases=[{"name":"appdb","owner":"app"}]' \
  --show-only templates/databases-roles-job.yaml 2>&1)
assert_contains "pgvector #218: databases-roles Job renders (symlink present)" "${pgv_dr}" "app.kubernetes.io/component: databases-roles"
assert_contains "pgvector #218: creates the declared database" "${pgv_dr}" "format('CREATE DATABASE %I OWNER %I', 'appdb', 'app')"
# #27 parity: the backup ServiceAccount is a separate template; its pgvector symlink
# must render or the backup Jobs fall back to the namespace default SA.
pgv_bksa=$(helm template test-pgv "${PGVECTOR_DIR}" \
  --set backup.enabled=true --set backup.s3.endpoint=https://s3.example.com \
  --set backup.s3.bucket=b --set backup.existingSecret.name=creds \
  --show-only templates/backup-serviceaccount.yaml 2>&1)
assert_contains "pgvector #27: backup ServiceAccount renders (symlink present)" "${pgv_bksa}" "kind: ServiceAccount"
assert_contains "pgvector #27: backup SA token not automounted" "${pgv_bksa}" "automountServiceAccountToken: false"
# #28 parity: the monitoring-user hook Job is a separate template; without the
# pgvector symlink the exporter would reference a pg_monitor user nothing creates.
pgv_mon=$(helm template test-pgv "${PGVECTOR_DIR}" --set prometheusExporter.enabled=true --show-only templates/monitoring-user-job.yaml 2>&1)
assert_contains "pgvector #28: monitoring-user hook Job renders (symlink present)" "${pgv_mon}" "app.kubernetes.io/component: monitoring-user"
assert_contains "pgvector #28: hook grants pg_monitor" "${pgv_mon}" "GRANT pg_monitor"

# --- pgvector agent-mode parity ---
# The agent-mode templates are symlinks to pg's, but pgvector/values.yaml is an
# independent copy: a missing repmgr.agent.* / monitoring value would break
# agent-mode rendering only for pgvector. Render the agent-mode paths against the
# pgvector chart to catch that #126-class gap, and confirm the agent is the default.
pgv_agent_rc=0
pgv_agent=$(helm template test-pgv "${PGVECTOR_DIR}" \
  --show-only templates/statefulset.yaml --show-only templates/rbac.yaml 2>&1) || pgv_agent_rc=$?
assert_eq "pgvector agent: renders in agent mode" "0" "${pgv_agent_rc}"
assert_contains "pgvector agent: postgresql runs the agent arm" "${pgv_agent}" '"/usr/local/bin/entrypoint.sh", "agent"'
assert_not_contains "pgvector agent: no repmgrd sidecar" "${pgv_agent}" "name: repmgrd"
assert_contains "pgvector agent: rbac grants coordination.k8s.io leases" "${pgv_agent}" "coordination.k8s.io"
assert_contains "pgvector agent: lease scoped to <fullname>-leader" "${pgv_agent}" "test-pgv-pgvector-leader"
pgv_agent_hl=$(helm template test-pgv "${PGVECTOR_DIR}" \
  --show-only templates/service-headless.yaml 2>&1)
assert_contains "pgvector agent: headless exposes agent-metrics port" "${pgv_agent_hl}" "name: agent-metrics"
pgv_agent_mon=$(helm template test-pgv "${PGVECTOR_DIR}" \
  --set repmgr.agent.monitoring.serviceMonitor.enabled=true \
  --set repmgr.agent.monitoring.prometheusRule.enabled=true \
  --show-only templates/agent-servicemonitor.yaml --show-only templates/agent-prometheusrule.yaml 2>&1)
assert_contains "pgvector agent: ServiceMonitor renders" "${pgv_agent_mon}" "kind: ServiceMonitor"
assert_contains "pgvector agent: PrometheusRule scoped to the pgvector headless Service" "${pgv_agent_mon}" "test-pgv-pgvector-headless"
# pgvector default is the agent (since 1.0.0), matching pg.
pgv_default=$(helm template test-pgv "${PGVECTOR_DIR}" --show-only templates/statefulset.yaml 2>&1)
assert_contains "pgvector: default runs the agent arm (1.0.0 default flip)" "${pgv_default}" '"/usr/local/bin/entrypoint.sh", "agent"'
assert_not_contains "pgvector: default has no repmgrd sidecar" "${pgv_default}" "name: repmgrd"
# #286: pgvector rejects the removed repmgrd key just as pg does (byte-identical templates).
pgv_repmgrd_rc=0
helm template test-pgv "${PGVECTOR_DIR}" --set repmgr.failoverMode=repmgrd >/dev/null 2>&1 || pgv_repmgrd_rc=$?
assert_eq "pgvector #286: repmgr.failoverMode is rejected" "1" "$([ "${pgv_repmgrd_rc}" -ne 0 ] && echo 1 || echo 0)"

# pgvector parity for the security/resource cluster: the templates are symlinked but the
# values are per-chart, so guard the #126-class "drop a key -> securityContext: null"
# regression on the symlink-fed, securityContext-bearing keys (#155/#118/#166).
pgv_pgbackrest_cron=$(helm template test-pgv "${PGVECTOR_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" --show-only templates/pgbackrest-cronjob.yaml 2>&1)
assert_contains "pgvector #155: pgbackrest CronJob runs non-root" "${pgv_pgbackrest_cron}" "runAsNonRoot: true"
assert_not_contains "pgvector #155: pgbackrest CronJob has no null securityContext" "${pgv_pgbackrest_cron}" "securityContext: null"
pgv_pgpool_svc=$(helm template test-pgv "${PGVECTOR_DIR}" --set pgpool.enabled=true --show-only templates/pgpool-service.yaml 2>&1)
assert_not_contains "pgvector #118: pgpool Service does not expose PCP 9898 by default" "${pgv_pgpool_svc}" "9898"
pgv_backup_cron=$(helm template test-pgv "${PGVECTOR_DIR}" --set backup.enabled=true --set backup.existingSecret.name=s --set backup.s3.endpoint=https://m --set backup.s3.bucket=b --show-only templates/backup-cronjob.yaml 2>&1)
assert_contains "pgvector #166: backup pod disables SA token automount" "${pgv_backup_cron}" "automountServiceAccountToken: false"

# --- full-chart review fixes (1.2.1) ---
# C1: pgvector/values.yaml was missing pgbackrest.s3.uriStyle/verifyTls, which the shared
# template dereferences -> pgvector rendered repo1-storage-verify-tls=n (S3 cert verification
# OFF) and an empty repo1-s3-uri-style=. Guard both, against the pgvector chart specifically.
pgv_pgbr_conf=$(helm template test-pgv "${PGVECTOR_DIR}" \
  --set pgbackrest.enabled=true --set pgbackrest.s3.keyType=auto \
  --set-string pgbackrest.s3.endpoint=s3.example.com --set-string pgbackrest.s3.bucket=b \
  --show-only templates/pgbackrest-configmap.yaml 2>&1)
assert_not_contains "C1 pgvector: pgbackrest does not disable S3 TLS verification" "${pgv_pgbr_conf}" "repo1-storage-verify-tls=n"
assert_not_contains "C1 pgvector: no empty repo1-s3-uri-style" "${pgv_pgbr_conf}" "repo1-s3-uri-style="

# H1/H2: the exporter NetworkPolicy must be named/select the pods' actual component label
# (postgres-exporter; the stale prometheus-exporter matched zero pods), and the postgresql
# NetworkPolicy must admit the monitoring-user hook Job on 5432 (else the install/upgrade
# hook fails under a default-deny CNI). pgpool is enabled so --show-only emits all NP docs
# (an empty middle doc otherwise collapses helm's multi-doc --show-only output).
netpol_fix=$(helm template test-pg "${CHART_DIR}" \
  --set prometheusExporter.enabled=true --set prometheusExporter.monitoringUser.enabled=true \
  --set pgpool.enabled=true --set networkPolicy.enabled=true \
  --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "H1: exporter NetworkPolicy named -postgres-exporter" "${netpol_fix}" "name: test-pg-postgres-exporter"
assert_contains "H1: exporter NetworkPolicy selects postgres-exporter" "${netpol_fix}" "component: postgres-exporter"
assert_not_contains "H1: no stale prometheus-exporter label anywhere" "${netpol_fix}" "prometheus-exporter"
assert_contains "H2: postgresql NetworkPolicy admits monitoring-user" "${netpol_fix}" "component: monitoring-user"
# monitoring-user ingress is gated: absent when the monitoring user is disabled.
netpol_nomon=$(helm template test-pg "${CHART_DIR}" \
  --set prometheusExporter.enabled=true --set prometheusExporter.monitoringUser.enabled=false \
  --set pgpool.enabled=true --set networkPolicy.enabled=true \
  --show-only templates/networkpolicy.yaml 2>&1)
assert_not_contains "H2: no monitoring-user ingress when disabled" "${netpol_nomon}" "component: monitoring-user"

# H8: values.schema.json enum guards reject typos at install time, not pod runtime.
schema_rc=0; helm template test-pg "${CHART_DIR}" --set prometheusExporter.sslmode=requir >/dev/null 2>&1 || schema_rc=$?
assert_gt "H8: bogus prometheusExporter.sslmode rejected by schema" "${schema_rc}" "0"
schema_rc=0; helm template test-pg "${CHART_DIR}" --set pgpool.tls.backendSslmode=bogus >/dev/null 2>&1 || schema_rc=$?
assert_gt "H8: bogus pgpool.tls.backendSslmode rejected by schema" "${schema_rc}" "0"
schema_rc=0; helm template test-pg "${CHART_DIR}" --set repmgr.agent.mechanism=patroni >/dev/null 2>&1 || schema_rc=$?
assert_gt "#287: bogus repmgr.agent.mechanism rejected by schema" "${schema_rc}" "0"
schema_rc=0; helm template test-pg "${CHART_DIR}" --set pgbackrest.s3.uriStyle=virtual >/dev/null 2>&1 || schema_rc=$?
assert_gt "H8: bogus pgbackrest.s3.uriStyle rejected by schema" "${schema_rc}" "0"
schema_rc=0; helm template test-pg "${CHART_DIR}" --set pgbackrest.repoEncryption.cipherType=bogus >/dev/null 2>&1 || schema_rc=$?
assert_gt "H8: bogus pgbackrest.repoEncryption.cipherType rejected by schema" "${schema_rc}" "0"

# --- low-priority review fixes (1.2.1) ---
# K8S-6: the agent ServiceMonitor selector is scoped to the postgresql component so it
# matches only the headless Service (which carries that label in its metadata + the
# agent-metrics port), not every Service in the release.
sm_scope=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.agent.monitoring.serviceMonitor.enabled=true \
  --show-only templates/agent-servicemonitor.yaml 2>&1)
assert_contains "K8S-6: agent ServiceMonitor selector scoped to postgresql component" "${sm_scope}" "app.kubernetes.io/component: postgresql"
hl_label=$(helm template test-pg "${CHART_DIR}" \
  --show-only templates/service-headless.yaml 2>&1)
# the label must live in metadata (the SM matches on metadata labels), i.e. above spec:
hl_meta=$(printf '%s\n' "${hl_label}" | sed -n '/^metadata:/,/^spec:/p')
assert_contains "K8S-6: headless Service carries component=postgresql in metadata" "${hl_meta}" "app.kubernetes.io/component: postgresql"
# K8S-5: one-shot Jobs/CronJobs carry the kube-linter probe waivers.
bk_waiver=$(helm template test-pg "${CHART_DIR}" --set backup.enabled=true \
  --set backup.existingSecret.name=s --set backup.s3.endpoint=https://m --set backup.s3.bucket=b \
  --show-only templates/backup-cronjob.yaml 2>&1)
assert_contains "K8S-5: backup CronJob has no-liveness-probe waiver" "${bk_waiver}" "ignore-check.kube-linter.io/no-liveness-probe"
assert_contains "K8S-5: backup CronJob has no-readiness-probe waiver" "${bk_waiver}" "ignore-check.kube-linter.io/no-readiness-probe"

# --- #128: global.annotations render as metadata.annotations, not labels ---
# Splicing global.annotations into pg.labels would render them under metadata.labels, where
# non-label-safe values (spaces, URLs, >63 chars) break apply and annotation consumers never
# see them. They must render
# under metadata.annotations on every resource (including common-lib resources).
gann=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --set prometheusExporter.serviceMonitor.enabled=true \
  --set backup.enabled=true --set-string backup.existingSecret.name=bk \
  --set-string backup.s3.endpoint=s3.example.com --set-string backup.s3.bucket=b \
  --set pgbackrest.enabled=true --set-string pgbackrest.existingSecret.name=pb \
  --set-string pgbackrest.s3.endpoint=s3.example.com --set-string pgbackrest.s3.bucket=b \
  --set networkPolicy.enabled=true \
  --set-string 'global.annotations.example\.com/team=data platform' 2>&1)
# the value is a valid annotation but an INVALID label (contains a space)
gann_kinds=$(printf '%s\n' "${gann}" | grep -c '^kind:')
gann_hits=$(printf '%s\n' "${gann}" | grep -c 'example.com/team')
assert_eq "global.annotations: present on every rendered resource (#128)" "${gann_kinds}" "${gann_hits}"
# never under a labels: block (would fail server-side label validation)
gann_leak=$(printf '%s\n' "${gann}" | awk '/^  labels:/{l=1;next} /^  [a-z]/{l=0} l && /example.com\/team/{c++} END{print c+0}')
assert_eq "global.annotations: never rendered under labels (#128)" "0" "${gann_leak}"
# common-lib-rendered resources (PDB, exporter Service/Deployment/ServiceMonitor) carry it too
assert_contains "global.annotations: reaches common-lib resources (#128)" "${gann}" "example.com/team: data platform"
# unset -> no stray resource-level annotations block on a resource that has none
gann_unset=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --show-only templates/service.yaml 2>&1)
assert_not_contains "global.annotations: unset adds no annotations block (#128)" "${gann_unset}" "annotations:"
# merge: global + per-component annotations coexist on the StatefulSet
gann_merge=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-full-test.yaml" \
  --set-string 'global.annotations.example\.com/team=data platform' \
  --set-string 'postgresql.annotations.sts\.local/own=yes' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "global.annotations: merges, global key kept (#128)" "${gann_merge}" "example.com/team: data platform"
assert_contains "global.annotations: merges, component key kept (#128)" "${gann_merge}" "sts.local/own"

# ======================================================================
# #110: client-connection TLS (PostgreSQL + PGPool + exporter sslmode)
# ======================================================================
# Off by default the render is byte-stable (the rest of this suite renders with
# TLS off); these assert the OFF render adds nothing, then exercise each knob.

# --- default (TLS off): no ssl, no cert mount, no TLS env ---
tls_off=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" 2>&1)
assert_not_contains "#110 off: no postgresql tls.conf ssl=on" "${tls_off}" "ssl = on"
assert_not_contains "#110 off: no postgresql-tls volume" "${tls_off}" "postgresql-tls"
assert_not_contains "#110 off: no TLS_REQUIRE_SSL env" "${tls_off}" "TLS_REQUIRE_SSL"

# --- Component 1: PostgreSQL server TLS (ssl=on via conf.d) ---
tls_cm=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --show-only templates/postgresql-configmap.yaml 2>&1)
assert_contains "#110 C1: tls.conf sets ssl = on" "${tls_cm}" "ssl = on"
assert_contains "#110 C1: tls.conf sets ssl_cert_file" "${tls_cm}" "ssl_cert_file = '/etc/postgresql/tls/tls.crt'"
assert_contains "#110 C1: tls.conf sets ssl_key_file" "${tls_cm}" "ssl_key_file = '/etc/postgresql/tls/tls.key'"
assert_not_contains "#110 C1: no ssl_ca_file without mTLS" "${tls_cm}" "ssl_ca_file = '"
# mTLS -> ssl_ca_file present (verifies client certs)
tls_cm_mtls=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --set postgresql.tls.clientCertAuth=true \
  --set pgpool.enabled=false \
  --show-only templates/postgresql-configmap.yaml 2>&1)
assert_contains "#110 C1: mTLS adds ssl_ca_file" "${tls_cm_mtls}" "ssl_ca_file = '/etc/postgresql/tls/ca.crt'"
# cert mount + volume (defaultMode 0400, BYO secret name)
tls_sts=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#110 C1: cert mounted at /etc/postgresql/tls" "${tls_sts}" "mountPath: /etc/postgresql/tls"
assert_contains "#110 C1: cert volume uses the BYO secret" "${tls_sts}" 'secretName: "pg-tls"'
assert_contains "#110 C1: cert volume defaultMode 0400" "${tls_sts}" "defaultMode: 0400"
# TLS-only install (no postgresql.configuration / pgbackrest): conf.d include must
# still be wired (checksum annotation + include_dir management) or ssl=on never applies.
assert_contains "#110 C1: TLS-only install keeps postgresql-config checksum" "${tls_sts}" "checksum/postgresql-config"
assert_contains "#110 C1: TLS-only install keeps the conf.d include" "${tls_sts}" "include_dir = '/etc/postgresql/conf.d'"
# standalone (repmgr off, replicaCount 0, persistence on): the cert VOLUME must
# render alongside its mount (the outer volumes gate must include tls.enabled).
tls_standalone=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false --set postgresql.replicaCount=0 \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --set postgresql.persistence.enabled=true \
  --show-only templates/statefulset.yaml 2>&1)
sa_mounts=$(printf '%s\n' "${tls_standalone}" | grep -c "name: postgresql-tls")
assert_eq "#110 C1: standalone+TLS emits both the tls mount AND volume" "2" "${sa_mounts}"
# fail-fast: tls.enabled without a Secret
tls_nosecret_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set postgresql.tls.enabled=true >/dev/null 2>&1 || tls_nosecret_rc=$?
assert_eq "#110 C1: tls.enabled without existingSecret fails fast" "1" "$([ "${tls_nosecret_rc}" -ne 0 ] && echo 1 || echo 0)"

# --- Component 2: require/mTLS pg_hba env wiring (agent assembles pg_hba) ---
assert_contains "#110 C2: TLS_REQUIRE_SSL env present when tls.enabled" "${tls_sts}" "name: TLS_REQUIRE_SSL"
assert_contains "#110 C2: TLS_CLIENT_CERT_AUTH env present when tls.enabled" "${tls_sts}" "name: TLS_CLIENT_CERT_AUTH"
tls_require=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --set postgresql.tls.require=true \
  --set prometheusExporter.enabled=true --set prometheusExporter.sslmode=require \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#110 C2: require -> TLS_REQUIRE_SSL true" "${tls_require}" 'name: TLS_REQUIRE_SSL
              value: "true"'
# monitoring user passed so the agent can exempt it from clientcert
tls_mon=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --set postgresql.tls.clientCertAuth=true \
  --set prometheusExporter.enabled=true --set prometheusExporter.monitoringUser.enabled=true \
  --set prometheusExporter.sslmode=require \
  --set pgpool.enabled=false \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#110 C2: mTLS passes MONITORING_USER for exemption" "${tls_mon}" "name: MONITORING_USER"
# fail-fast: require/clientCertAuth need tls.enabled
tls_req_noenable_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set postgresql.tls.require=true >/dev/null 2>&1 || tls_req_noenable_rc=$?
assert_eq "#110 C2: require without tls.enabled fails fast" "1" "$([ "${tls_req_noenable_rc}" -ne 0 ] && echo 1 || echo 0)"

# --- #335: requested TLS is verified against the RUNNING server, and fails closed ---
# The reported failure was a server that served plaintext while the ConfigMap, the mounted
# Secret and the values file all said TLS was on. Both halves of the remedy are render-gated
# on tls.enabled, so a release without TLS must be byte-identical to before.
assert_not_contains "#335 off: no TLS_ENABLED env" "${tls_off}" "TLS_ENABLED"
assert_not_contains "#335 off: readiness does not query ssl" "${tls_off}" "SHOW ssl"
assert_contains "#335: TLS_ENABLED env present when tls.enabled" "${tls_sts}" 'name: TLS_ENABLED
              value: "true"'
# Agent mode: the agent verifies `SHOW ssl` itself and /readyz fails on a definitive off (#395),
# so the rendered probe carries no psql.
assert_not_contains "#335 agent: readiness runs no SHOW ssl (the agent checks it)" "${tls_sts}" 'SHOW ssl'
assert_contains "#335 agent: readiness is the agent /readyz" "${tls_sts}" "path: /readyz"
# Standalone has no agent, so the readiness gate is the ONLY channel there -- it must render
# in that branch too, which previously carried a bare one-line pg_isready.
tls_sa_ready=$(helm template test-pg "${CHART_DIR}" \
  --set ha.enabled=false --set postgresql.replicaCount=0 \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#335 standalone: readiness asserts ssl" "${tls_sa_ready}" "SHOW ssl"
assert_contains "#335 standalone: readiness still checks pg_isready first" "${tls_sa_ready}" 'pg_isready -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" >/dev/null 2>&1 || exit 1'
sa_notls=$(helm template test-pg "${CHART_DIR}" \
  --set ha.enabled=false --set postgresql.replicaCount=0 \
  --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "#335 standalone off: readiness unchanged" "${sa_notls}" "SHOW ssl"
# The alert is the channel that makes the gauge useful, and it renders only where TLS was
# asked for -- an inert rule is still a rule an operator has to reason about.
tls_rule=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --set ha.agent.monitoring.prometheusRule.enabled=true \
  --show-only templates/agent-prometheusrule.yaml 2>&1)
assert_contains "#335: PGHAServerTLSInactive alert renders under tls.enabled" "${tls_rule}" "alert: PGHAServerTLSInactive"
assert_contains "#335: the alert fires on the agent gauge" "${tls_rule}" "pg_ha_agent_tls_inactive"
notls_rule=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set ha.agent.monitoring.prometheusRule.enabled=true \
  --show-only templates/agent-prometheusrule.yaml 2>&1)
assert_not_contains "#335: no TLS alert where TLS was never requested" "${notls_rule}" "PGHAServerTLSInactive"
# fail-fast: require/mTLS need the agent-assembled pg_hba, so standalone rejects them
# (the stock image's md5-fallback line would bypass a hostssl rule).
tls_standalone_rc=0
helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false --set postgresql.replicaCount=0 \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --set postgresql.tls.require=true >/dev/null 2>&1 || tls_standalone_rc=$?
assert_eq "#110 C2: require in standalone mode fails fast (HA-only)" "1" "$([ "${tls_standalone_rc}" -ne 0 ] && echo 1 || echo 0)"
# standalone with plain server TLS (no require) still renders ssl=on
tls_standalone_ok=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false --set postgresql.replicaCount=0 \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --show-only templates/postgresql-configmap.yaml 2>&1)
assert_contains "#110 C2: standalone allows optional server TLS (ssl=on)" "${tls_standalone_ok}" "ssl = on"

# --- Component 3: PGPool TLS (frontend + backend) ---
pp_tls=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set pgpool.enabled=true --set pgpool.tls.enabled=true --set pgpool.tls.existingSecret=pp-tls \
  --show-only templates/pgpool-configmap.yaml 2>&1)
assert_contains "#110 C3: pgpool frontend ssl = on" "${pp_tls}" "ssl = on"
assert_contains "#110 C3: pgpool ssl_cert path" "${pp_tls}" "ssl_cert = '/usr/local/etc/tls/tls.crt'"
assert_not_contains "#110 C3: no ssl_ca_cert without frontend mTLS" "${pp_tls}" "ssl_ca_cert"
pp_tls_mtls=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set pgpool.enabled=true --set pgpool.tls.enabled=true --set pgpool.tls.existingSecret=pp-tls \
  --set pgpool.tls.clientCertAuth=true \
  --show-only templates/pgpool-configmap.yaml 2>&1)
assert_contains "#110 C3: pgpool frontend mTLS adds ssl_ca_cert" "${pp_tls_mtls}" "ssl_ca_cert = '/usr/local/etc/tls/ca.crt'"
pp_dep=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set pgpool.enabled=true --set pgpool.tls.enabled=true --set pgpool.tls.existingSecret=pp-tls \
  --set pgpool.tls.backendSslmode=require \
  --show-only templates/pgpool-deployment.yaml 2>&1)
assert_contains "#110 C3: pgpool stages key as 0600" "${pp_dep}" "chmod 0600 /usr/local/etc/tls/tls.key"
assert_contains "#110 C3: pgpool-tls frontend volume" "${pp_dep}" "name: pgpool-tls"
assert_contains "#110 C3: backend PGSSLMODE set" "${pp_dep}" 'name: PGSSLMODE
              value: "require"'
assert_contains "#110 C3: pgpool-exporter SSLMODE follows frontend (require)" "${pp_dep}" 'name: SSLMODE
              value: "require"'
# backend client cert (for PostgreSQL mTLS passthrough)
pp_dep_bcc=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set pgpool.enabled=true --set pgpool.tls.enabled=true --set pgpool.tls.existingSecret=pp-tls \
  --set pgpool.tls.backendClientCert=pp-backend \
  --show-only templates/pgpool-deployment.yaml 2>&1)
assert_contains "#110 C3: backend client cert -> PGSSLCERT" "${pp_dep_bcc}" "name: PGSSLCERT"
assert_contains "#110 C3: backend client cert volume" "${pp_dep_bcc}" "name: pgpool-tls-backend"
# default off: pgpool ssl = off
pp_off=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set pgpool.enabled=true --show-only templates/pgpool-configmap.yaml 2>&1)
assert_contains "#110 C3: pgpool off keeps ssl = off" "${pp_off}" "ssl = off"
# fail-fast: pgpool.tls.enabled without a Secret
pp_nosecret_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set pgpool.enabled=true --set pgpool.tls.enabled=true >/dev/null 2>&1 || pp_nosecret_rc=$?
assert_eq "#110 C3: pgpool.tls.enabled without existingSecret fails fast" "1" "$([ "${pp_nosecret_rc}" -ne 0 ] && echo 1 || echo 0)"

# --- Component 4: exporter sslmode ---
exp_req=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set prometheusExporter.enabled=true --set prometheusExporter.sslmode=require 2>&1)
assert_contains "#110 C4: exporter DSN carries sslmode=require" "${exp_req}" "sslmode=require"
assert_contains "#110 C4: exporter auth_modules sslmode require" "${exp_req}" "sslmode: require"
assert_not_contains "#110 C4: require has no sslrootcert" "${exp_req}" "sslrootcert"
exp_verify=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --set prometheusExporter.enabled=true --set prometheusExporter.sslmode=verify-ca 2>&1)
assert_contains "#110 C4: verify-ca adds sslrootcert" "${exp_verify}" "sslrootcert: /etc/postgres_exporter/tls/ca.crt"
assert_contains "#110 C4: verify-ca mounts the CA on the exporter" "${exp_verify}" "mountPath: /etc/postgres_exporter/tls"
# default off: sslmode disable
exp_off=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set prometheusExporter.enabled=true 2>&1)
assert_contains "#110 C4: exporter default sslmode=disable" "${exp_off}" "sslmode=disable"
# fail-fast: verify-* requires tls.enabled (CA comes from the server cert Secret)
exp_verify_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set prometheusExporter.enabled=true --set prometheusExporter.sslmode=verify-ca >/dev/null 2>&1 || exp_verify_rc=$?
assert_eq "#110 C4: verify-* without tls.enabled fails fast" "1" "$([ "${exp_verify_rc}" -ne 0 ] && echo 1 || echo 0)"

# --- Cross-component fail-fast guards ---
g_exp_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --set postgresql.tls.require=true \
  --set prometheusExporter.enabled=true >/dev/null 2>&1 || g_exp_rc=$?
assert_eq "#110 guard: require + exporter sslmode=disable fails fast" "1" "$([ "${g_exp_rc}" -ne 0 ] && echo 1 || echo 0)"
g_pp_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --set postgresql.tls.require=true \
  --set pgpool.enabled=true --set pgpool.tls.enabled=true --set pgpool.tls.existingSecret=pp-tls \
  --set pgpool.tls.backendSslmode=disable >/dev/null 2>&1 || g_pp_rc=$?
assert_eq "#110 guard: require + pgpool backendSslmode=disable fails fast" "1" "$([ "${g_pp_rc}" -ne 0 ] && echo 1 || echo 0)"
g_mtls_pp_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --set postgresql.tls.clientCertAuth=true \
  --set prometheusExporter.enabled=true --set prometheusExporter.sslmode=require \
  --set pgpool.enabled=true --set pgpool.tls.enabled=true --set pgpool.tls.existingSecret=pp-tls >/dev/null 2>&1 || g_mtls_pp_rc=$?
assert_eq "#110 guard: mTLS + pgpool without backendClientCert fails fast" "1" "$([ "${g_mtls_pp_rc}" -ne 0 ] && echo 1 || echo 0)"
# clientCertAuth alone (require=false) also forces hostssl, so the sslmode guards must
# fire on it too -- else the exporter / pgpool backend silently break.
g_cca_exp_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --set postgresql.tls.clientCertAuth=true --set postgresql.tls.require=false \
  --set prometheusExporter.enabled=true >/dev/null 2>&1 || g_cca_exp_rc=$?
assert_eq "#110 guard: clientCertAuth-only + exporter sslmode=disable fails fast" "1" "$([ "${g_cca_exp_rc}" -ne 0 ] && echo 1 || echo 0)"
g_cca_pp_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --set postgresql.tls.clientCertAuth=true --set postgresql.tls.require=false \
  --set pgpool.enabled=true --set pgpool.tls.enabled=true --set pgpool.tls.existingSecret=pp-tls \
  --set pgpool.tls.backendClientCert=pp-backend \
  --set pgpool.tls.backendSslmode=disable >/dev/null 2>&1 || g_cca_pp_rc=$?
assert_eq "#110 guard: clientCertAuth-only + pgpool backendSslmode=disable fails fast" "1" "$([ "${g_cca_pp_rc}" -ne 0 ] && echo 1 || echo 0)"

# --- pgvector parity (templates are symlinks; values carry the TLS blocks) ---
pgv_tls=$(helm template test-pgv "${PGVECTOR_DIR}" \
  --set postgresql.tls.enabled=true --set postgresql.tls.existingSecret=pg-tls \
  --show-only templates/postgresql-configmap.yaml 2>&1)
assert_contains "#110 pgvector: server TLS renders ssl = on" "${pgv_tls}" "ssl = on"

# ======================================================================
# #29: cascading replication. Off by default (byte-stable); the agent gets the
# CASCADE_REPLICATION env only when the knob is on, and only in agent mode.
# ======================================================================
casc_off=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "#29 off: no CASCADE_REPLICATION env by default" "${casc_off}" "CASCADE_REPLICATION"
casc_on=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.cascadingReplication=true \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#29 on: agent gets CASCADE_REPLICATION env" "${casc_on}" 'name: CASCADE_REPLICATION
              value: "true"'
# standalone: no agent, so the env is never emitted even if the knob is set
casc_standalone=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false --set postgresql.replicaCount=0 \
  --set repmgr.agent.cascadingReplication=true \
  --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "#29: standalone never gets CASCADE_REPLICATION (agent-only)" "${casc_standalone}" "CASCADE_REPLICATION"

# ======================================================================
# #288: shared_preload_libraries must not carry repmgr under the native mechanism. These
# fragments load via conf.d's include_dir, so they would OVERRIDE the entrypoint's native gate
# and put repmgr.so back on a cluster that has no repmgr extension -- making every native
# cluster unstartable the moment #290/#294 drop the package from the image.
spl_native=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.agent.mechanism=native \
  --set postgresql.majorVersion=18 \
  --set postgresql.audit.enabled=true 2>&1)
assert_contains "#288: native preloads pgaudit without repmgr" "${spl_native}" "shared_preload_libraries = 'pgaudit'"
assert_not_contains "#288: native does not preload repmgr" "${spl_native}" "shared_preload_libraries = 'repmgr"

# #290: MECHANISM reaches the postgresql container ONLY. It had to reach repmgr-init as well
# while init-repmgr.sh gated on it -- without it, native standbys polled repmgr.nodes for a
# registration that never came and sat in Init:CrashLoopBackOff. That script is gone: the
# reduced `init` mode reads nothing but PG_MAJOR, so passing MECHANISM (or the credentials, the
# headless service, the node count) into that container would be dead config, and the Secret in
# particular is credential surface a container that only stats a binary has no use for.
mech_native_res=$(helm template test-pg "${CHART_DIR}" \
  --set postgresql.majorVersion=18 \
  --show-only templates/statefulset.yaml 2>&1)
assert_eq "#290: MECHANISM reaches exactly one container (postgresql)" "1" \
  "$(printf '%s\n' "${mech_native_res}" | grep -c 'name: MECHANISM')"
# And it is the postgresql one, not the init one. End anchor must render AFTER the start:
# `- name: postgresql` is the next container after the init list, so it is a real terminator.
mech_init_block=$(printf '%s\n' "${mech_native_res}" | sed -n '/name: repmgr-init/,/^        - name: postgresql$/p')
assert_not_contains "#290: repmgr-init carries no MECHANISM" "${mech_init_block}" "name: MECHANISM"
# Nor any credential: the reduced init container must not mount the release Secret.
assert_not_contains "#290: repmgr-init carries no REPMGR_PASSWORD" "${mech_init_block}" "REPMGR_PASSWORD"
assert_not_contains "#290: repmgr-init carries no POSTGRES_PASSWORD" "${mech_init_block}" "POSTGRES_PASSWORD"
# ...and no /etc/repmgr emptyDir, which nothing writes or reads.
assert_not_contains "#290: no repmgr-config volume is mounted" "${mech_native_res}" "repmgr-config"
# The default render carries it now (#294): native is the default, and an image built before
# #294 assumes repmgr when the variable is absent, so omitting it would run the removed
# mechanism during a two-step image-then-chart release.
mech_default_res=$(helm template test-pg "${CHART_DIR}" --show-only templates/statefulset.yaml 2>&1)
assert_contains "#294: the default render carries MECHANISM=native" "${mech_default_res}" 'value: "native"'

# #287: experimental native HA mechanism selector. repmgr by default
# (byte-stable); the agent gets MECHANISM only when set to a non-default
# value, and only in agent mode (standalone has no agent to read it).
# ======================================================================
# #294: MECHANISM is emitted UNCONDITIONALLY. An env-less agent assumes repmgr, so relying on
# the absent-value default would silently run the REMOVED mechanism on any image built before
# #294 -- exactly the image-then-chart release sequence this repo uses.
mech_default=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#294 default: MECHANISM=native is emitted explicitly" "${mech_default}" 'name: MECHANISM
              value: "native"'
# One container: the reduced init container has no gate to fire (#290).
assert_eq "#290: MECHANISM reaches exactly one container in the default render" "1" "$(echo "${mech_default}" | grep -c 'name: MECHANISM')"
# And the removed value is refused, with a message naming the migration rather than a bare enum
# error -- values.schema.json deliberately still accepts it so this validator speaks first.
mech_repmgr_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.mechanism=repmgr >/dev/null 2>&1 || mech_repmgr_rc=$?
assert_gt "#294: mechanism repmgr is rejected at render time" "${mech_repmgr_rc}" "0"
mech_repmgr_msg=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.mechanism=repmgr 2>&1 || true)
assert_contains "#294: the rejection says the mechanism was REMOVED" "${mech_repmgr_msg}" "was removed in chart 2.0.0"
assert_contains "#294: the rejection points at the in-place migration" "${mech_repmgr_msg}" "#292"
mech_standalone=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false --set postgresql.replicaCount=0 \
  --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "#287: standalone never gets MECHANISM (agent-only)" "${mech_standalone}" "MECHANISM"

# #294: cascading replication now WORKS under native, so the render-time refusal #289 needed is
# gone. Creation was never the problem -- every slot-using native path (Clone, Follow,
# RejoinForceRewind) calls ensureSlotOnUpstream, so a follower provisions its own slot on
# whichever upstream it points at. The reclaim policy was: the primary pre-created a slot per
# live ordinal (useless, and WAL-retaining, for a child that streams from a peer) and a standby
# reclaimed every agent-minted slot it found (deleting exactly its children's slots). Both are
# now cascade-aware, so every combination of the two flags must render.
for casc in false true; do
  mech_casc_rc=0
  helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
    --set "repmgr.agent.cascadingReplication=${casc}" >/dev/null 2>&1 || mech_casc_rc=$?
  assert_eq "#294: cascadingReplication ${casc} renders under native" "0" "${mech_casc_rc}"
done
# CASCADE_REPLICATION must reach the container -- it is what the agent's topology choice reads.
mech_casc_env=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --set repmgr.agent.cascadingReplication=true \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#294: CASCADE_REPLICATION reaches the pod" "${mech_casc_env}" "CASCADE_REPLICATION"

# ======================================================================
# #262: postgresql.extraVolumes / extraVolumeMounts / extraEnv passthrough,
# its render-time guards, and the repmgr shared_preload_libraries merge that
# the review surfaced (previously audit-gated -> silently dropped repmgr).
# ======================================================================
xv_args=(--set-json 'postgresql.extraVolumes=[{"name":"pgsodium-key","secret":{"secretName":"pgsodium-root-key","defaultMode":256}}]'
         --set-json 'postgresql.extraVolumeMounts=[{"name":"pgsodium-key","mountPath":"/etc/postgresql/pgsodium","readOnly":true}]'
         --set-json 'postgresql.extraEnv=[{"name":"SOME_FLAG","value":"1"},{"name":"KEY_REF","valueFrom":{"secretKeyRef":{"name":"s","key":"k"}}}]')

# Agent mode (the HA path the pgsodium failover case depends on)
xv_agent=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  "${xv_args[@]}" --show-only templates/statefulset.yaml 2>&1)
assert_contains "#262 agent: extra volume renders on the pod" "${xv_agent}" "secretName: pgsodium-root-key"
assert_contains "#262 agent: extra mount renders on the container" "${xv_agent}" "mountPath: /etc/postgresql/pgsodium"
assert_contains "#262 agent: extraEnv value form renders" "${xv_agent}" 'name: SOME_FLAG'
assert_contains "#262 agent: extraEnv valueFrom form renders" "${xv_agent}" 'secretKeyRef:'

# Default render must be byte-stable: nothing extra when the values are unset
xv_default=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-agent.yaml" \
  --show-only templates/statefulset.yaml 2>&1)
assert_not_contains "#262 off: no extra volume by default" "${xv_default}" "pgsodium-key"

# extraVolumes alone must open the volumes block with persistence ON (the new gate
# clause): with repmgr/tls/pgbackrest/extensions/configuration all off and persistence
# on, no other condition renders a `volumes:` block.
xv_gate=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-minimal.yaml" \
  --set postgresql.persistence.enabled=true \
  --set-json 'postgresql.extraVolumes=[{"name":"pgsodium-key","emptyDir":{}}]' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#262 gate: extraVolumes alone opens the volumes block" "${xv_gate}" "pgsodium-key"

# --- guards: each plausible mistake must fail the render, not apply/runtime ---
guard_fails() { # name, extra helm args...
  local name="$1"; shift
  local rc=0
  helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-minimal.yaml" "$@" >/dev/null 2>&1 || rc=$?
  assert_eq "${name}" "1" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)"
}
guard_fails "#262 guard: extraEnv as a map fails fast"          --set-json 'postgresql.extraEnv={"FOO":"bar"}'
guard_fails "#262 guard: extraVolumes as a map fails fast"      --set-json 'postgresql.extraVolumes={"name":"x"}'
guard_fails "#262 guard: extraVolumes without a name fails"     --set-json 'postgresql.extraVolumes=[{"emptyDir":{}}]'
guard_fails "#262 guard: extraVolumes colliding with data fails" --set-json 'postgresql.extraVolumes=[{"name":"data","emptyDir":{}}]'
# postgresql-config, not repmgr-config (#298): the reserved name has to be one a render
# actually emits, or the fail message cites a chart-managed volume that does not exist.
guard_fails "#262 guard: extraVolumes colliding with postgresql-config fails" --set-json 'postgresql.extraVolumes=[{"name":"postgresql-config","emptyDir":{}}]'
# Reserved UNCONDITIONALLY, including the volumes only a currently-disabled feature emits
# (#298 review). Both of these were missing from the reserved list while the sibling
# pgbackrest guard already carried them, so `postgresql.extraVolumes: [{name: agent-control-tls}]`
# rendered CLEAN and emitted the same volume name twice -- the apiserver then rejects the
# StatefulSet with `volumes[1].name: Duplicate value`, which is the apply-time failure this
# guard exists to convert into a render-time one. The feature is deliberately left OFF here:
# the reservation must hold before a later upgrade turns it on.
guard_fails "#298 guard: extraVolumes colliding with agent-control-tls fails" --set-json 'postgresql.extraVolumes=[{"name":"agent-control-tls","emptyDir":{}}]'
guard_fails "#298 guard: extraVolumes colliding with pgbackrest-bootstrap-script fails" --set-json 'postgresql.extraVolumes=[{"name":"pgbackrest-bootstrap-script","emptyDir":{}}]'
guard_fails "#262 guard: duplicate extraVolumes name fails"     --set-json 'postgresql.extraVolumes=[{"name":"a","emptyDir":{}},{"name":"a","emptyDir":{}}]'
guard_fails "#262 guard: dangling extraVolumeMounts fails"      --set-json 'postgresql.extraVolumeMounts=[{"name":"typo","mountPath":"/x"}]'
guard_fails "#262 guard: extraVolumeMounts without mountPath fails" --set-json 'postgresql.extraVolumes=[{"name":"a","emptyDir":{}}]' --set-json 'postgresql.extraVolumeMounts=[{"name":"a"}]'
guard_fails "#262 guard: extraEnv reusing PGDATA fails"         --set-json 'postgresql.extraEnv=[{"name":"PGDATA","value":"/x"}]'
guard_fails "#262 guard: extraEnv reusing POSTGRES_PASSWORD fails" --set-json 'postgresql.extraEnv=[{"name":"POSTGRES_PASSWORD","value":"x"}]'
guard_fails "#262 guard: extraEnv reusing a disabled-feature name (REPMGR_DB) fails" --set-json 'postgresql.extraEnv=[{"name":"REPMGR_DB","value":"x"}]'
guard_fails "#262 guard: duplicate extraEnv name fails"         --set-json 'postgresql.extraEnv=[{"name":"A","value":"1"},{"name":"A","value":"2"}]'
# #298 review: the reservation is UNCONDITIONAL -- it must hold on a release where the
# feature is off, so a later `helm upgrade` that turns it on cannot land on a shadowed
# name. TLS_ENABLED was missing from the list while its two siblings were present, so
# extraEnv could shadow it (appended after the chart's block, last-wins) and silently
# disable the #335 postmaster TLS verification while the release still looked fully
# TLS-enabled. PG_MAJOR is the same shape and the worst of them: it points both the
# entrypoint's require_pg_bindir and the agent's bindir check at a PostgreSQL the image
# does not bundle.
guard_fails "#298 guard: extraEnv reusing TLS_ENABLED fails (tls off)" --set-json 'postgresql.extraEnv=[{"name":"TLS_ENABLED","value":"false"}]'
guard_fails "#298 guard: extraEnv reusing TLS_REQUIRE_SSL fails" --set-json 'postgresql.extraEnv=[{"name":"TLS_REQUIRE_SSL","value":"false"}]'
guard_fails "#298 guard: extraEnv reusing TLS_CLIENT_CERT_AUTH fails" --set-json 'postgresql.extraEnv=[{"name":"TLS_CLIENT_CERT_AUTH","value":"false"}]'
guard_fails "#298 guard: extraEnv reusing PG_MAJOR fails" --set-json 'postgresql.extraEnv=[{"name":"PG_MAJOR","value":"17"}]'
guard_fails "#298 guard: extraEnv reusing MONITORING_USER fails" --set-json 'postgresql.extraEnv=[{"name":"MONITORING_USER","value":"x"}]'
guard_fails "#298 guard: extraEnv reusing MIGRATE_LEGACY_MD5_USERS fails" --set-json 'postgresql.extraEnv=[{"name":"MIGRATE_LEGACY_MD5_USERS","value":"false"}]'
guard_fails "#298 guard: extraEnv reusing CONTROL_ALLOWED_CNS fails" --set-json 'postgresql.extraEnv=[{"name":"CONTROL_ALLOWED_CNS","value":"eve"}]'
# The fail message has to NAME the offending variable, or an operator with a long
# extraEnv list has nothing to act on.
tls_env_guard_msg=$(helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-minimal.yaml" \
  --set-json 'postgresql.extraEnv=[{"name":"TLS_ENABLED","value":"false"}]' 2>&1 || true)
assert_contains "#298 guard: the extraEnv refusal names TLS_ENABLED" "${tls_env_guard_msg}" "TLS_ENABLED"

# --- shared_preload_libraries: what the chart merges into an operator-set value ---
#
# #262's original subject was "repmgr must survive an operator value", because a bare value in
# custom.conf loaded via include_dir AFTER the image's own postgresql.conf and silently
# overrode `shared_preload_libraries = 'repmgr'`, disabling failover. With nothing to preserve,
# HA mode behaves like standalone and the operator's value passes straight through. What #262
# guards is that the value is
# emitted exactly once, from one authoritative place.
spl_ha=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=true --set repmgr.image.majorVersion=18 --set postgresql.majorVersion=18 \
  --set-string postgresql.configuration.shared_preload_libraries=pgsodium \
  --show-only templates/postgresql-configmap.yaml 2>&1)
assert_contains "#262/#294 preload: HA passes the operator value through" "${spl_ha}" "shared_preload_libraries = 'pgsodium'"
assert_not_contains "#262/#294 preload: nothing merges repmgr in any more" "${spl_ha}" "repmgr,pgsodium"
assert_not_contains "#262/#294 preload: no repmgr-preload.conf is emitted" "${spl_ha}" "repmgr-preload.conf"
# audit ON: pgaudit.conf stays authoritative and appends only pgaudit.
spl_audit=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=true --set repmgr.image.majorVersion=18 --set postgresql.majorVersion=18 \
  --set postgresql.audit.enabled=true \
  --set-string postgresql.configuration.shared_preload_libraries=pgsodium \
  --show-only templates/postgresql-configmap.yaml 2>&1)
assert_contains "#262/#294 preload: audit merges the operator value + pgaudit" "${spl_audit}" "shared_preload_libraries = 'pgsodium,pgaudit'"
# standalone: nothing to preserve, operator value passes through untouched
spl_standalone=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false --set postgresql.replicaCount=0 \
  --set-string postgresql.configuration.shared_preload_libraries=pgsodium \
  --show-only templates/postgresql-configmap.yaml 2>&1)
assert_contains "#262 preload: standalone passes the value through" "${spl_standalone}" "shared_preload_libraries = 'pgsodium'"
assert_not_contains "#262 preload: standalone adds no repmgr" "${spl_standalone}" "repmgr,pgsodium"

# --- #293: repmgr must never be preloaded under the native mechanism ---
#
# The line is persisted INSIDE the data directory by the image entrypoint and cloned to every
# standby, so once #290 drops repmgr.so a cluster still asking for it crash-loops every pod at
# once and helm rollback cannot fix it. #288 stopped the chart emitting it under native; these
# assertions cover the two remaining chart-side paths.

# The operator can still smuggle it in via postgresql.configuration, and that value loads via
# conf.d's include_dir -- so it OVERRIDES the entrypoint's native gate. Refused at render time.
# NOT via guard_fails: that helper renders with values-minimal.yaml, which is standalone
# (repmgr.enabled=false), and the guard is deliberately scoped to agent mode -- standalone runs
# the stock postgres image, which never had repmgr in the first place. Chart defaults instead.
spl_guard_rc=0
helm template test-pg "${CHART_DIR}" \
  --set repmgr.agent.mechanism=native \
  --set-string 'postgresql.configuration.shared_preload_libraries=repmgr\,pgsodium' >/dev/null 2>&1 || spl_guard_rc=$?
assert_eq "#293 guard: native + operator-preloaded repmgr fails" "1" "$([ "${spl_guard_rc}" -ne 0 ] && echo 1 || echo 0)"

# --- #298 security review: postgresql.pgHba entries with a quote/newline are refused ---
# They are inserted verbatim into a shell postStart hook and pg_hba.conf; a quote or newline
# crash-loops the pod or mangles the file. The schema pattern catches it, and pg.validatePgHba
# is the render-time backstop; either failing the render is the pass condition here.
pghba_guard_rc=0
helm template test-pg "${CHART_DIR}" \
  --set-string "postgresql.pgHba[0]=host all all 10.0.0.0/8 scram-sha-256' -- x" >/dev/null 2>&1 || pghba_guard_rc=$?
assert_eq "#298 guard: postgresql.pgHba with a single quote fails" "1" "$([ "${pghba_guard_rc}" -ne 0 ] && echo 1 || echo 0)"
# A plain rule must still render.
pghba_ok_rc=0
helm template test-pg "${CHART_DIR}" \
  --set-string "postgresql.pgHba[0]=host all all 10.0.0.0/8 scram-sha-256" >/dev/null 2>&1 || pghba_ok_rc=$?
assert_eq "#298: a plain postgresql.pgHba rule renders" "0" "${pghba_ok_rc}"

# --- #298 security review: security keys may not be set via the deprecated repmgr.* alias ---
# The alias overwrites ha.* key-by-key even over --set, and Helm has already merged the ha.*
# defaults by render time, so "both set" cannot be detected -- the deterministic rule is that
# these security keys must be on ha.*, not the alias. Any such key on repmgr.* fails the render.
alias_cidr_rc=0
helm template test-pg "${CHART_DIR}" \
  --set repmgr.agent.podCidr=10.0.0.0/8 >/dev/null 2>&1 || alias_cidr_rc=$?
assert_eq "#298 guard: podCidr via the repmgr.* alias fails" "1" "$([ "${alias_cidr_rc}" -ne 0 ] && echo 1 || echo 0)"
alias_adm_rc=0
helm template test-pg "${CHART_DIR}" \
  --set repmgr.agent.control.restore.admissionPolicy.enabled=false >/dev/null 2>&1 || alias_adm_rc=$?
assert_eq "#298 guard: admissionPolicy.enabled via the repmgr.* alias fails" "1" "$([ "${alias_adm_rc}" -ne 0 ] && echo 1 || echo 0)"
alias_cns_rc=0
helm template test-pg "${CHART_DIR}" \
  --set 'repmgr.agent.control.allowedClientCNs={a}' >/dev/null 2>&1 || alias_cns_rc=$?
assert_eq "#298 guard: control.allowedClientCNs via the repmgr.* alias fails" "1" "$([ "${alias_cns_rc}" -ne 0 ] && echo 1 || echo 0)"
# The SAME key on ha.* must render (the canonical path), and a NON-security repmgr.* alias key
# (e.g. control.enabled) still works -- only the security keys are refused on the alias.
alias_ok_rc=0
helm template test-pg "${CHART_DIR}" \
  --set ha.agent.podCidr=10.0.0.0/8 >/dev/null 2>&1 || alias_ok_rc=$?
assert_eq "#298: podCidr under ha.* renders" "0" "${alias_ok_rc}"
# The message must name the offending value and both fixes, not just the key (invariant 4).
spl_guard=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.agent.mechanism=native \
  --set-string 'postgresql.configuration.shared_preload_libraries=repmgr\,pgsodium' 2>&1 || true)
assert_contains "#293 guard: names the offending value" "${spl_guard}" 'got "repmgr,pgsodium"'
# The remediation must NOT offer "switch back to the repmgr mechanism": there is none, so that
# advice would send the operator into a second render failure.
assert_contains "#293 guard: names the real fix" "${spl_guard}" 'drop "repmgr" from the list'
assert_not_contains "#293 guard: does not offer the removed mechanism as a way out" "${spl_guard}" 'set repmgr.agent.mechanism to "repmgr"'

# A directory-qualified or .so-suffixed entry is the SAME library to PostgreSQL, which
# supplies `$libdir/` and `.so` itself when absent. Matching the bare string only let
# `$libdir/repmgr` evade this guard, the agent's strip and the agent's absent-module refusal
# all at once -- straight to the crash-loop the three of them exist to prevent (#293 review).
for spl_variant in 'repmgr' '$libdir/repmgr' 'repmgr.so' '$libdir/repmgr.so' '/usr/lib/postgresql/18/lib/repmgr.so' '"repmgr"' '"$libdir/repmgr"'; do
  spl_v_rc=0
  helm template test-pg "${CHART_DIR}" --set repmgr.agent.mechanism=native \
    --set-string "postgresql.configuration.shared_preload_libraries=${spl_variant}" >/dev/null 2>&1 || spl_v_rc=$?
  assert_eq "#293 guard: native rejects the '${spl_variant}' spelling" "1" "$([ "${spl_v_rc}" -ne 0 ] && echo 1 || echo 0)"
done
# ...and a library that merely ends in the same characters must still render.
for spl_ok in 'my_repmgr' '$libdir/repmgr_extra' '"pgaudit"'; do
  spl_ok_rc=0
  helm template test-pg "${CHART_DIR}" --set repmgr.agent.mechanism=native \
    --set-string "postgresql.configuration.shared_preload_libraries=${spl_ok}" >/dev/null 2>&1 || spl_ok_rc=$?
  assert_eq "#293 guard: native accepts the unrelated '${spl_ok}'" "0" "${spl_ok_rc}"
done

# No configuration preloads repmgr, so an operator asking for it in HA mode is always the #290
# hazard this guard exists for.

# The chart does not OWN the value: with no repmgr to preserve, the operator's value passes
# through custom.conf and no repmgr-preload.conf is emitted at all.
spl_native_own=$(helm template test-pg "${CHART_DIR}" \
  --set-string postgresql.configuration.shared_preload_libraries=pgsodium \
  --show-only templates/postgresql-configmap.yaml 2>&1)
assert_contains "#293: native passes the operator value through custom.conf" "${spl_native_own}" "custom.conf"
assert_not_contains "#293: native emits no repmgr-preload.conf" "${spl_native_own}" "repmgr-preload.conf"
assert_not_contains "#293: native never adds repmgr to the list" "${spl_native_own}" "repmgr,pgsodium"

# Standalone is deliberately out of scope: it runs the stock postgres image, which never
# bundled repmgr, so an operator asking for it there is their own (already broken) choice and
# not the #290 migration hazard this guard exists for.
spl_standalone_native=$(helm template test-pg "${CHART_DIR}" \
  --set repmgr.enabled=false --set postgresql.replicaCount=0 \
  --set-string 'postgresql.configuration.shared_preload_libraries=repmgr\,pgsodium' 2>&1 || true)
assert_not_contains "#293: standalone is not caught by the native guard" "${spl_standalone_native}" "repmgr.agent.mechanism is"

# --- pgvector parity (symlinked templates + its own values defaults) ---
pgv_xv=$(helm template test-pgv "${PGVECTOR_DIR}" "${xv_args[@]}" \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#262 pgvector: extra volume renders" "${pgv_xv}" "secretName: pgsodium-root-key"
assert_contains "#262 pgvector: extra mount renders" "${pgv_xv}" "mountPath: /etc/postgresql/pgsodium"
pgv_guard_rc=0
helm template test-pgv "${PGVECTOR_DIR}" --set-json 'postgresql.extraEnv=[{"name":"PGDATA","value":"/x"}]' >/dev/null 2>&1 || pgv_guard_rc=$?
assert_eq "#262 pgvector: guards apply too" "1" "$([ "${pgv_guard_rc}" -ne 0 ] && echo 1 || echo 0)"

# --- #276 agent control REST API ---

ctl_base=(--set repmgr.enabled=true
  --set repmgr.image.majorVersion=18 --set postgresql.majorVersion=18)

# Default: the control API is OFF, and nothing about it appears anywhere. This is the
# byte-stability contract -- a release that does not enable it renders as before.
ctl_off=$(helm template test-pg "${CHART_DIR}" "${ctl_base[@]}" 2>&1)
assert_not_contains "#276 default: no control listener" "${ctl_off}" "agent-control"
assert_not_contains "#276 default: no CONTROL_ env" "${ctl_off}" "CONTROL_ENABLED"
assert_not_contains "#276 default: no control TLS mount" "${ctl_off}" "/etc/agent-control-tls"
assert_not_contains "#276 default: no batch RBAC" "${ctl_off}" 'resources: \["jobs"\]'
assert_not_contains "#276 default: no pods/log RBAC" "${ctl_off}" 'resources: \["pods/log"\]'

# Enabling it without the mTLS Secret must fail at RENDER, not leave the operator with
# a crash-looping database: the agent refuses to open an unauthenticated mutating port.
ctl_nosecret_rc=0
helm template test-pg "${CHART_DIR}" "${ctl_base[@]}" \
  --set repmgr.agent.control.enabled=true >/dev/null 2>&1 || ctl_nosecret_rc=$?
assert_eq "#276 enabled without tls.existingSecret fails to render" "1" "$([ "${ctl_nosecret_rc}" -ne 0 ] && echo 1 || echo 0)"

# The control API is served by the Go agent, so standalone mode cannot offer it.
ctl_standalone_rc=0
helm template test-pg "${CHART_DIR}" --set repmgr.enabled=false --set postgresql.replicaCount=0 \
  --set repmgr.agent.control.enabled=true --set repmgr.agent.control.tls.existingSecret=ctl-tls \
  >/dev/null 2>&1 || ctl_standalone_rc=$?
assert_eq "#276 control in standalone mode fails to render" "1" "$([ "${ctl_standalone_rc}" -ne 0 ] && echo 1 || echo 0)"

# Sharing the metrics port would defeat the whole point of separate listeners: the
# NetworkPolicy admits every same-namespace pod to 9200 so scrapes work.
ctl_port_rc=0
helm template test-pg "${CHART_DIR}" "${ctl_base[@]}" \
  --set repmgr.agent.control.enabled=true --set repmgr.agent.control.tls.existingSecret=ctl-tls \
  --set repmgr.agent.control.port=9200 >/dev/null 2>&1 || ctl_port_rc=$?
assert_eq "#276 control.port=9200 (the metrics port) fails to render" "1" "$([ "${ctl_port_rc}" -ne 0 ] && echo 1 || echo 0)"
ctl_port5432_rc=0
helm template test-pg "${CHART_DIR}" "${ctl_base[@]}" \
  --set repmgr.agent.control.enabled=true --set repmgr.agent.control.tls.existingSecret=ctl-tls \
  --set repmgr.agent.control.port=5432 >/dev/null 2>&1 || ctl_port5432_rc=$?
assert_eq "#276 control.port=5432 fails to render" "1" "$([ "${ctl_port5432_rc}" -ne 0 ] && echo 1 || echo 0)"

# Enabled: port, env and the mTLS mount, and STILL no restore RBAC (separate opt-in).
ctl_on=$(helm template test-pg "${CHART_DIR}" "${ctl_base[@]}" \
  --set repmgr.agent.control.enabled=true \
  --set repmgr.agent.control.tls.existingSecret=ctl-tls 2>&1)
assert_contains "#276 enabled: control containerPort" "${ctl_on}" "name: agent-control"
assert_contains "#276 enabled: default port 9201" "${ctl_on}" "containerPort: 9201"
assert_contains "#276 enabled: CONTROL_ENABLED" "${ctl_on}" "CONTROL_ENABLED"
assert_contains "#276 enabled: CONTROL_ADDR is the control port" "${ctl_on}" '":9201"'
assert_contains "#276 enabled: server cert path" "${ctl_on}" "/etc/agent-control-tls/tls.crt"
assert_contains "#276 enabled: client CA path" "${ctl_on}" "/etc/agent-control-tls/ca.crt"
assert_contains "#276 enabled: TLS secret mounted" "${ctl_on}" 'secretName: "ctl-tls"'
assert_contains "#276 enabled: metrics port still present" "${ctl_on}" "name: agent-metrics"
# Enabling the API alone must NOT widen Kubernetes RBAC at all.
assert_not_contains "#276 enabled: no Job RBAC without restore" "${ctl_on}" 'resources: \["jobs"\]'
assert_not_contains "#276 enabled: no CronJob RBAC without restore" "${ctl_on}" 'resources: \["cronjobs"\]'
assert_not_contains "#276 enabled: restore env absent" "${ctl_on}" "CONTROL_RESTORE_ENABLED"

# A custom port must reach both the containerPort and CONTROL_ADDR.
ctl_port=$(helm template test-pg "${CHART_DIR}" "${ctl_base[@]}" \
  --set repmgr.agent.control.enabled=true --set repmgr.agent.control.tls.existingSecret=ctl-tls \
  --set repmgr.agent.control.port=9301 --show-only templates/statefulset.yaml 2>&1)
assert_contains "#276 custom port: containerPort" "${ctl_port}" "containerPort: 9301"
assert_contains "#276 custom port: CONTROL_ADDR" "${ctl_port}" '":9301"'

# CN allowlist passes through as a comma-separated list.
ctl_cns=$(helm template test-pg "${CHART_DIR}" "${ctl_base[@]}" \
  --set repmgr.agent.control.enabled=true --set repmgr.agent.control.tls.existingSecret=ctl-tls \
  --set 'ha.agent.control.allowedClientCNs={ops-admin,ci-bot}' \
  --show-only templates/statefulset.yaml 2>&1)
assert_contains "#276 allowlist: CNs joined" "${ctl_cns}" "ops-admin,ci-bot"

# --- restore triggering: the separate opt-in with the sharp RBAC ---

ctl_restore_args=("${ctl_base[@]}"
  --set repmgr.agent.control.enabled=true --set repmgr.agent.control.tls.existingSecret=ctl-tls
  --set repmgr.agent.control.restore.enabled=true
  --set 'ha.agent.control.restore.allowedClientCNs={dba-break-glass}'
  --set pgbackrest.enabled=true --set pgbackrest.s3.endpoint=https://s3 --set pgbackrest.s3.bucket=b
  --set pgbackrest.s3.keyType=auto)

# Every dependency is a render guard, because each one makes the API unusable in a way
# that would otherwise only show up as a failed request during an incident.
for guard in \
  "--set repmgr.agent.control.enabled=false:control disabled" \
  "--set pgbackrest.restore.enabled=false:restore Job not rendered" \
  "--set pgbackrest.restore.mode=job:mode=job has no CronJob to clone" \
  "--set ha.agent.control.restore.allowedClientCNs=null:empty allowlist denies everyone"
do
  flag="${guard%%:*}"; why="${guard##*:}"
  rc=0
  # shellcheck disable=SC2086
  helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
    ${flag} >/dev/null 2>&1 || rc=$?
  assert_eq "#276 restore guard: ${why}" "1" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)"
done

# readPodLogs without restore is a mistake worth naming: it only widens RBAC.
ctl_logs_rc=0
helm template test-pg "${CHART_DIR}" "${ctl_base[@]}" \
  --set repmgr.agent.control.enabled=true --set repmgr.agent.control.tls.existingSecret=ctl-tls \
  --set repmgr.agent.control.restore.readPodLogs=true >/dev/null 2>&1 || ctl_logs_rc=$?
assert_eq "#276 readPodLogs without restore fails to render" "1" "$([ "${ctl_logs_rc}" -ne 0 ] && echo 1 || echo 0)"

ctl_restore=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" \
  --set pgbackrest.restore.enabled=true 2>&1)
assert_contains "#276 restore: env enabled" "${ctl_restore}" "CONTROL_RESTORE_ENABLED"
assert_contains "#276 restore: allowlist passed" "${ctl_restore}" "dba-break-glass"
assert_contains "#276 restore: CronJob to clone named" "${ctl_restore}" "test-pg-pgbackrest-restore"
assert_contains "#276 restore: deterministic Job name" "${ctl_restore}" "test-pg-pgbackrest-restore-api"
assert_contains "#276 restore: pod ordinal passed for confirmation" "${ctl_restore}" "CONTROL_RESTORE_POD_ORDINAL"
# create on jobs cannot be resourceName-scoped; get/delete can, and must be.
assert_contains "#276 restore RBAC: create jobs" "${ctl_restore}" 'resources: \["jobs"\]'
assert_contains "#276 restore RBAC: get/delete scoped to the one Job" "${ctl_restore}" 'resourceNames: \["test-pg-pgbackrest-restore-api"\]'
assert_contains "#276 restore RBAC: CronJob get scoped" "${ctl_restore}" 'resourceNames: \["test-pg-pgbackrest-restore"\]'
# pods/log stays out unless explicitly asked for.
assert_not_contains "#276 restore RBAC: no pods/log by default" "${ctl_restore}" 'resources: \["pods/log"\]'
# The requester reaches the container via the downward API, for the record restore.sh
# writes onto the data volume.
assert_contains "#276 restore: requester env from pod annotation" "${ctl_restore}" "metadata.annotations\['pg-ha/requested-by'\]"

ctl_restore_logs=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" \
  --set pgbackrest.restore.enabled=true --set repmgr.agent.control.restore.readPodLogs=true 2>&1)
assert_contains "#276 readPodLogs: env set" "${ctl_restore_logs}" "CONTROL_RESTORE_READ_POD_LOGS"
assert_contains "#276 readPodLogs: pods/log granted" "${ctl_restore_logs}" 'resources: \["pods/log"\]'

# The restore program records its outcome on the data volume so it outlives the Job.
ctl_restore_sh=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" \
  --set pgbackrest.restore.enabled=true --show-only templates/pgbackrest-configmap.yaml 2>&1)
assert_contains "#276 restore.sh: writes a status record" "${ctl_restore_sh}" "pgbackrest-restore.status"
assert_contains "#276 restore.sh: atomic write via a temp file" "${ctl_restore_sh}" "STATUS_FILE}.tmp"
# The record is a cross-language contract: restore.sh (bash) writes it and the agent's
# internal/pgbackrest (Go) parses it. Assert every key the parser reads, so renaming one
# on either side is caught here rather than silently reporting an empty lastRestore.
for key in startedAt finishedAt restoredAt stanza targetType target backupSet exitCode requestedBy clusterState checkpoint; do
  assert_contains "#276 restore.sh: records ${key}" "${ctl_restore_sh}" "${key}="
done
# The trap is installed AFTER the postmaster.pid interlock, so a refused attempt cannot
# clobber the record of the restore the data directory actually came from.
assert_contains "#276 restore.sh: outcome trap installed on EXIT" "${ctl_restore_sh}" "trap 'write_status"
# A FAILED attempt must not become the directory's provenance either: many failures copy
# nothing, so the previous record's descriptive fields are kept and the attempt is recorded
# separately. Without this a mistyped PITR target erases where the data really came from.
assert_contains "#276 restore.sh: reads the previous record on failure" "${ctl_restore_sh}" "prev_field"
for key in attemptedTargetType attemptedTarget attemptedBackupSet; do
  assert_contains "#276 restore.sh: records ${key} on failure" "${ctl_restore_sh}" "${key}="
done
# #288: restoredAt is the volume's provenance and must OUTLIVE a failed attempt -- the agent
# ranks it in a failover election, so if a mistyped retry (which copies nothing) reset it, a
# stale peer could win the lease and promote pre-restore data. exitCode still marks the attempt.
# #288: the postStart hook must RETRY when no primary is reachable, not break out. pg_isready
# has no -h, so a socket-only postmaster (exactly what bootstrap_initdb runs while creating the
# cluster) satisfies it while no pod is reachable over TCP -- breaking there skipped the user's
# additionalCommands silently, with no error and no retry, on every fresh install.
ps_hook=$(helm template test-pg "${CHART_DIR}" --set repmgr.enabled=true \
  --set 'postgresql.lifecycle.postStart.additionalCommands=psql -c "SELECT 1"' 2>&1)
# Scope the needle to the no-primary branch itself (#288 review). Grepping the whole render for
# a bare "continue" passed on any chart containing that word anywhere -- including the comment
# this change added -- so it could not fail. Take the `if [ -n "$PRIMARY_HOST" ]` block up to
# its `fi` and assert the else arm retries rather than breaking out of the wait loop.
# End the range at the outer wait loop's `done`, not at the first `fi`: the else arm now nests
# its own bounded-give-up `if`, and stopping at that `fi` truncated the region before `continue`.
ps_branch=$(printf '%s\n' "${ps_hook}" | sed -n '/if \[ -n "\$PRIMARY_HOST" \]; then/,/^ *done$/p')
assert_contains "#288 postStart: the no-primary branch is rendered at all" "${ps_branch}" "PRIMARY_HOST"
# Anchored as whole statements: assert_contains greps a BRE, and the branch's own comment says
# "instead of breaking", which a bare `break` needle matches.
assert_contains "#288 postStart: waits instead of skipping when no primary is reachable" \
  "${ps_branch}" "^ *continue$"
# The wait is bounded SEPARATELY from the outer pg_isready loop (#288 review, round 3): postStart
# holds the container out of Started -- so out of every Service -- until it returns, and spending
# the full 90s there delayed readiness on every cold boot, on pgvector's default path.
assert_contains "#288 postStart: the primary wait has its own, smaller budget" \
  "${ps_branch}" "primary_wait_deadline"
# WALL CLOCK, not an iteration count (#298 review): each iteration probes every peer with
# PGCONNECT_TIMEOUT=3, so `-ge 20` iterations was up to ~260s on a black-holed 4-pod cluster,
# not the 20s the comment and values.yaml promise.
assert_contains "#288 postStart: that budget is a 20s wall-clock deadline, not 20 iterations" \
  "${ps_branch}" "primary_wait_deadline:=\$((SECONDS + 20))"
assert_contains "#288 postStart: the deadline is what ends the wait" \
  "${ps_branch}" "SECONDS\" -ge \"\$primary_wait_deadline"
# ...and the budget is only meaningful if each probe is bounded: an unresponsive-but-routable
# peer otherwise blocks psql for the kernel TCP timeout, making 20 iterations minutes long.
assert_contains "#288 postStart: the primary probe has a connect timeout" \
  "${ps_hook}" "PGCONNECT_TIMEOUT=3 psql -h" 
# And nothing initialises the counter on a chart that renders no additionalCommands at all.
noac=$(helm template test-pg "${CHART_DIR}" --set repmgr.enabled=true 2>&1)
assert_not_contains "#288 postStart: no discovery counter when additionalCommands is empty" \
  "${noac}" "primary_wait_deadline"

assert_contains "#288 restore.sh: carries restoredAt across a failed attempt" \
  "${ctl_restore_sh}" 'restored="$(prev_field restoredAt)"'
assert_contains "#288 restore.sh: a clean restore stamps restoredAt with its own finish time" \
  "${ctl_restore_sh}" 'restored="${finished}"'

# --- #279: the job-create grant and its admission-policy bound ---
#
# The cross-render invariant, which helm-unittest cannot express because it asserts one
# template at a time: any render carrying the unscopeable `create jobs` rule must also
# carry the ValidatingAdmissionPolicy that bounds it. A Role with the escalation primitive
# and no policy is the exact state #279 exists to make unreachable.
assert_contains "#279: the policy renders alongside the grant" "${ctl_restore}" "kind: ValidatingAdmissionPolicy"
assert_contains "#279: so does its binding" "${ctl_restore}" "kind: ValidatingAdmissionPolicyBinding"
assert_contains "#279: fails closed -- Ignore would silently re-open the hole" "${ctl_restore}" "failurePolicy: Fail"
assert_contains "#279: the binding denies rather than warns" "${ctl_restore}" 'validationActions: \["Deny"\]'
# Cluster-scoped objects, so the name must be unique per (namespace, release). The namespace
# and fullname are there to be read; the trailing hash of the "<namespace>/<fullname>" pair is
# what actually discriminates, because a bare hyphen join maps distinct pairs onto one name
# ("db" in "pg-prod" and "prod-db" in "pg"). Asserted as a shape, not a literal, so the
# assertion cannot pass on a name that dropped the hash.
assert_contains "#279: the cluster-scoped name carries a discriminating hash" "${ctl_restore}" \
  "name: default-test-pg-restore-guard-[0-9a-f]\{8\}$"
# The ambiguity itself: the two colliding (namespace, release) pairs must not produce one name.
vap_name() { helm template "$2" "${CHART_DIR}" "${ctl_restore_args[@]}" -n "$1" \
  --set pgbackrest.restore.enabled=true --show-only templates/agent-restore-admissionpolicy.yaml 2>/dev/null \
  | awk '/^kind: ValidatingAdmissionPolicy$/{f=1} f&&/^  name:/{print $2; exit}'; }
assert_not_eq "#279: a hyphen-ambiguous namespace/release pair does not collide" \
  "$(vap_name pg-prod db)" "$(vap_name pg prod-db)"
# Exactly one subject is policed. Every other creator of Jobs in the cluster -- humans,
# GitOps controllers, the CronJob controller -- must be untouched.
assert_contains "#279: policed subject is pinned exactly" "${ctl_restore}" \
  "request.userInfo.username == 'system:serviceaccount:default:test-pg-repmgr'"
ctl_vap_subject=$(grep -o 'expression: "request.userInfo.username[^"]*"' <<< "${ctl_restore}")
# Non-empty first: assert_not_contains passes on an empty haystack, so without this the check
# below stops testing anything the moment the template emits that scalar differently.
assert_contains "#279: the subject expression was actually extracted" "${ctl_vap_subject}" "userInfo"
assert_not_contains "#279: not a prefix/suffix match on the username" "${ctl_vap_subject}" "endsWith("
# The binding must NOT narrow by objectSelector: a Job created without the pg-ha/restore
# label would then simply not match the binding, and would be admitted -- making the label
# validation self-defeating. What the caller controls is checked by a validation, never by
# a match rule.
assert_not_contains "#279: the binding has no objectSelector" "${ctl_restore}" "objectSelector"

# The grant cannot be rendered without the bound unless the trade is stated in values.
ctl_vap_rc=0
helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set ha.agent.control.restore.admissionPolicy.enabled=false >/dev/null 2>&1 || ctl_vap_rc=$?
assert_eq "#279 guard: disabling the policy without acknowledging it fails to render" "1" \
  "$([ "${ctl_vap_rc}" -ne 0 ] && echo 1 || echo 0)"
ctl_vap_ack=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set ha.agent.control.restore.admissionPolicy.enabled=false \
  --set ha.agent.control.restore.admissionPolicy.acknowledgeUnbounded=true 2>&1)
assert_not_contains "#279 opt-out: acknowledged, so no policy is rendered" "${ctl_vap_ack}" "kind: ValidatingAdmissionPolicy"
assert_contains "#279 opt-out: the grant itself is unchanged" "${ctl_vap_ack}" 'resources: \["jobs"\]'

# Default install: the chart's only cluster-scoped objects stay absent, so a namespace-
# limited installer is unaffected by this feature existing.
assert_not_contains "#279 default: no cluster-scoped policy" "${minimal}" "ValidatingAdmissionPolicy"

# Drift guard, and the reason it earns a place here: the policy pins literal values that
# the restore CronJob renders independently. If the two ever disagree, failurePolicy: Fail
# turns that into every API-driven restore being denied -- a hard outage of the feature,
# discovered during an incident. Compare them directly instead.
ctl_vap=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
ctl_vap_cj=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --show-only templates/pgbackrest-restore-job.yaml 2>&1)
pinned() { grep -o "$1 == '[^']*'" <<< "${ctl_vap}" | head -1 | sed "s/.*'\(.*\)'/\1/"; }
# Numbers and booleans are interpolated into CEL unquoted, so they need their own extractor.
pinned_bare() { grep -o "$1 == [A-Za-z0-9]*" <<< "${ctl_vap}" | head -1 | sed "s/.* == //"; }
rendered() { grep -o "$1: [\"']\?[^\"']*" <<< "${ctl_vap_cj}" | head -1 | sed "s/^[^:]*: [\"']\?//"; }
# Each drift pair asserts non-emptiness first, so a renamed template or a moved expression
# fails loudly instead of comparing "" with "".
drift() {
  local what="$1" have="$2" want="$3"
  if [[ -z "${have}" || -z "${want}" ]]; then
    assert_eq "#279 drift: ${what} (both sides must be non-empty)" "non-empty/non-empty" "${have}/${want}"
  else
    assert_eq "#279 drift: ${what}" "${have}" "${want}"
  fi
}
drift "pinned ServiceAccount is the one the Job renders" \
  "$(rendered serviceAccountName)" "$(pinned 'variables.pod.serviceAccountName')"
drift "pinned image is the one the Job renders" \
  "$(rendered image)" "$(pinned 'c.image')"
drift "pinned data PVC is the one the Job mounts" \
  "$(rendered claimName)" "$(pinned 'v.persistentVolumeClaim.claimName')"
drift "pinned label is the one the jobTemplate carries" \
  "$(rendered 'pg-ha/restore')" "$(pinned "object.metadata.labels\['pg-ha/restore'\]")"
# The command, the securityContext values and the pod labels are pinned from the release's
# own values too, and a mismatch there denies every restore just as hard. Compared against
# the CronJob's independently rendered text rather than against a literal.
drift "pinned command is the one the Job runs" \
  "$(grep -o 'command: \[.*\]' <<< "${ctl_vap_cj}" | head -1 | sed 's/command: //')" \
  "$(grep -o "c.command == \[[^]]*\]" <<< "${ctl_vap}" | head -1 | sed "s/c.command == //;s/'/\"/g;s/,\"/, \"/g")"
drift "pinned container runAsUser is the one the Job runs as" \
  "$(grep -o 'runAsUser: [0-9]*' <<< "${ctl_vap_cj}" | head -1 | sed 's/runAsUser: //')" \
  "$(pinned_bare 'c.securityContext.runAsUser')"
drift "pinned pod component label is the one the pod template carries" \
  "$(grep -o 'app.kubernetes.io/component: pgbackrest-restore' <<< "${ctl_vap_cj}" | head -1 | sed 's/.*: //')" \
  "$(pinned "variables.podLabels\['app.kubernetes.io/component'\]")"
# The label lives on the jobTemplate, not only on the CronJob: `kubectl create job --from`
# and the agent's clone copy THOSE, and nothing else puts labels on the created Job.
assert_contains "#279: the jobTemplate carries the label the policy requires" "${ctl_vap_cj}" "pg-ha/restore: test-pg"
# The four labels the API SERVER stamps on a Job's pod template before validating admission
# runs. They must stay in the key allowlist: without them the pod-label rule denies every
# legitimate restore, which is how this rule was caught in the first place.
for k in batch.kubernetes.io/controller-uid batch.kubernetes.io/job-name controller-uid job-name; do
  assert_contains "#279: the pod-label allowlist tolerates the server-stamped ${k}" "${ctl_vap}" "'${k}'"
done
# Pins that exist to stop the Job being "run anything as the database's uid with the live
# PGDATA mounted", or a strictly larger privilege set than the token started with.
assert_contains "#279: nodeName is denied outright" "${ctl_vap}" '!has(variables.pod.nodeName)'
assert_contains "#279: manualSelector is denied" "${ctl_vap}" '!has(object.spec.manualSelector)'
assert_contains "#279: args are denied alongside the pinned command" "${ctl_vap}" '!has(c.args)'
assert_contains "#279: added capabilities are bounded" "${ctl_vap}" 'c.securityContext.capabilities.add'
# seccomp is pinned to the release's own: the command pin does not make code execution in the
# restore container impossible (bash reads $BASH_ENV, and PGDATA is mounted), so Unconfined
# would widen past "the privileges the token already holds".
assert_contains "#279: the pod seccomp profile is pinned to the release's own" "${ctl_vap}" \
  "variables.pod.securityContext.seccompProfile.type == 'RuntimeDefault'"
assert_contains "#279: a single pod only" "${ctl_vap}" 'object.spec.parallelism <= 1'
assert_contains "#279: requests and limits are required" "${ctl_vap}" "'cpu' in c.resources.limits"
# priorityClassName is pinned, unlike nodeSelector/tolerations: a priority class does not
# restrict placement, it lets the scheduler PREEMPT this release's own postgresql pods.
assert_contains "#279: priorityClassName is pinned, not just node placement" "${ctl_vap}" \
  '!has(variables.pod.priorityClassName)'
ctl_vap_pcn=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set pgbackrest.cronjob.priorityClassName=db-critical --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
assert_contains "#279: a values-set priority class widens the pin to exactly it" "${ctl_vap_pcn}" \
  "variables.pod.priorityClassName == 'db-critical'"
# A lifecycle hook runs caller-chosen code in the pinned container without touching command.
assert_contains "#279: lifecycle hooks are denied alongside the command pin" "${ctl_vap}" '!has(c.lifecycle)'
# An operator who empties the security contexts must not have their own restore denied:
# `containerSecurityContext: {}` renders `securityContext: {}`, which has() sees as PRESENT,
# so the no-values branch has to be "absent OR sets none of the pinned fields".
ctl_vap_emptysc=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set postgresql.containerSecurityContext=null --set postgresql.podSecurityContext=null \
  --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
assert_contains "#279: emptied security contexts tolerate a present-but-empty securityContext" \
  "${ctl_vap_emptysc}" '!has(c.securityContext) || (!has(c.securityContext.privileged)'
# Every value reaching a single-quoted CEL literal is charset-checked, not just the obvious
# ones: `RuntimeDefault'"'"' || true || '"'"'` renders a valid always-true expression.
for crafted in "postgresql.podSecurityContext.seccompProfile.type=x' || true || '" \
               "postgresql.containerSecurityContext.seccompProfile.type=x' || true || '" \
               "postgresql.containerSecurityContext.capabilities.add={SYS_ADMIN' || true || '}" \
               "pgbackrest.cronjob.priorityClassName=p' || true || '"; do
  rc=0
  crafted_out=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
    --set "${crafted}" 2>&1) || rc=$?
  assert_eq "#279: a CEL tautology through ${crafted%%=*} fails the render" "1" \
    "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)"
  # Non-zero alone is not enough: a render that failed for an unrelated reason (a future
  # schema constraint on these values, say) would keep this passing while the charset guard
  # stopped being exercised.
  assert_contains "#279: ...and it is the CEL-literal guard that rejected it" "${crafted_out}" \
    "cannot be embedded in the restore admission policy"
done

# The security-context pins must MOVE with the values rather than being a fixed profile: a
# hardcoded hardened profile would deny the release's own restore Job the moment an operator
# legitimately changed the context, which is worse than no policy at all.
ctl_vap_priv=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set postgresql.containerSecurityContext.privileged=true \
  --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
assert_contains "#279: a values-set privileged container widens the pin, not denies the release" \
  "${ctl_vap_priv}" 'c.securityContext.privileged == true'

# With cloud workload identity the release reads no Secret at all. The rule must stay an
# ALLOWLIST of sources (fieldRef only) rather than degrading into "no secretKeyRef", which
# would ADMIT configMapKeyRef in exactly the keyless configuration -- the opposite of what
# its own message promises.
assert_contains "#279 keyType=auto: only the downward API is permitted" "${ctl_vap}" \
  '!has(e.valueFrom) || (has(e.valueFrom.fieldRef))'
assert_not_contains "#279 keyType=auto: configMapKeyRef is not admitted by a bare negation" \
  "${ctl_vap}" '!has(e.valueFrom.secretKeyRef)'

# --- #283: FORCE is pinned; the recovery-point parameters are not ---
# FORCE is `pgbackrest restore --force`, the bypass of the postmaster.pid interlock. Rule 16
# admits any literal env, so without a pin a token-holder could restore over a RUNNING
# primary. The pin follows the rendered value (an operator who sets force=true for a stale
# pid file must not be denied their own Job), so it is a drift pair like the others -- and
# the FORCE entry spans two lines (`- name:` / `value:`), so `rendered()` cannot read it.
rendered_env() { awk -v n="$1" '$0 ~ "- name: "n"$" {getline; sub(/^ *value: ["'\'']?/, ""); sub(/["'\'']$/, ""); print; exit}' <<< "${ctl_vap_cj}"; }
# Anchored to rule 17's own clause: `pinned 'e.value'` would take the first e.value pin in
# file order, which is rule 18's PGDATA the moment the rules are reordered.
pinned_force() { grep "e.name != 'FORCE' || " <<< "${ctl_vap}" | head -1 | sed "s/.*e.value == '//; s/'.*$//"; }
drift "pinned FORCE is the one the Job renders (#283)" \
  "$(rendered_env FORCE)" "$(pinned_force)"
assert_eq "#283: the default pin is false" "false" "$(pinned_force)"
# The three closures are each load-bearing (see the rule's comment): presence, every
# occurrence (env is last-wins on duplicates), and literal-only (rule 16 admits fieldRef,
# and the Job creator controls the annotations a fieldRef could read).
assert_contains_literal "#283: FORCE must be present" "${ctl_vap}" "c.env.exists(e, e.name == 'FORCE')"
assert_contains_literal "#283: every FORCE entry is pinned, not just the first" "${ctl_vap}" "c.env.all(e, e.name != 'FORCE' ||"
assert_contains_literal "#283: FORCE must be a literal, not valueFrom" "${ctl_vap}" \
  "e.name != 'FORCE' || (!has(e.valueFrom) && has(e.value) && e.value =="

assert_contains "#283: the denial names the fix" "${ctl_vap}" 'change pgbackrest.restore.force in values instead (#283)'
# The pin moves with values: force=true renders FORCE="true" on the CronJob and 'true' in
# the policy, so the chart never denies its own Job.
ctl_vap_force=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set pgbackrest.restore.force=true 2>&1)
assert_contains_literal "#283 force=true: the policy pins 'true'" "${ctl_vap_force}" "e.value == 'true'"
ctl_vap_force_cj=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set pgbackrest.restore.force=true --show-only templates/pgbackrest-restore-job.yaml 2>&1)
assert_eq "#283 force=true: the CronJob renders the same value" "true" \
  "$(awk '$0 ~ "- name: FORCE$" {getline; sub(/^ *value: ["'\'']?/, ""); sub(/["'\'']$/, ""); print; exit}' <<< "${ctl_vap_force_cj}")"
assert_not_contains "#283 force=true: nothing still pins 'false'" "${ctl_vap_force}" "e.value == 'false'"
# The recovery point stays FREE. The API overrides exactly these on every request
# (restoreEnvOverrides), so pinning any of them would deny every API-driven restore.
for free in TARGET_TYPE TARGET BACKUP_SET PGBACKREST_LOG_LEVEL_CONSOLE; do
  assert_not_contains "#283: ${free} is not pinned (the API overrides it)" "${ctl_vap}" "e.name == '${free}'"
done
# --- #283: the env-name allowlist (rule 18) ---
# The FORCE pin means nothing on its own: pgbackrest reads any PGBACKREST_<OPTION> from the
# environment, so FORCE=false plus an unlisted PGBACKREST_FORCE=y is --force under another
# name. Rule 18 allowlists env NAMES to what the jobTemplate renders. This is the drift pair
# that matters most: a new env added to pgbackrest-restore-job.yaml without a matching
# allowlist entry would make every API-driven restore fail admission.
allowlist() { grep -o "e.name in \['[^]]*'\]" <<< "$1" | head -1 | sed "s/e.name in \[//; s/\]//; s/'//g" | tr ',' '\n' | sort; }
# Env names, from the CronJob's env block only (volumes and mounts carry `- name:` too, so
# stop at the first `volumeMounts:`). Charset is what validateCelLiterals admits, not just
# upper-case, so a lower-case or dotted extraEnv name cannot slip past the drift check.
cj_env_names() { awk '/^ *env:$/{f=1;next} /volumeMounts:/{f=0} f && /^ *- name: [A-Za-z0-9._:\/@-]+$/{sub(/.*- name: /, ""); print}' <<< "$1" | sort; }
# The drift pair, as a function so it runs over every configuration the jobTemplate branches
# on -- a new env added under `if repoEncryption.enabled` would otherwise be caught by no
# render but the hand-written string assertions.
env_drift() { # env_drift <label> <policy render> <cronjob render>
  local label="$1" pol="$2" cj="$3" allow names
  allow=$(allowlist "${pol}"); names=$(cj_env_names "${cj}")
  assert_eq "#283 drift (${label}): every env the Job renders is on the allowlist" "" "$(comm -13 <(echo "${allow}") <(echo "${names}"))"
  # The one name the allowlist carries that the CronJob does not is the agent's own addition
  # under readPodLogs (restoreEnvOverrides). Anything else is an allowlist entry with no
  # render behind it -- an unnecessary hole.
  assert_eq "#283 drift (${label}): the allowlist has exactly one entry the Job does not render (the agent's log level)" \
    "PGBACKREST_LOG_LEVEL_CONSOLE" "$(comm -23 <(echo "${allow}") <(echo "${names}"))"
}
env_drift "keyType=auto" "${ctl_vap}" "${ctl_vap_cj}"
ctl_shared_enc_args=(--set pgbackrest.s3.keyType=shared --set pgbackrest.existingSecret.name=s3-backup-creds
  --set pgbackrest.repoEncryption.enabled=true --set pgbackrest.repoEncryption.existingSecret.name=cph
  --set-json 'pgbackrest.extraEnv=[{"name":"https_proxy","value":"http://p:3128"},{"name":"CA_PEM","valueFrom":{"secretKeyRef":{"name":"ca","key":"pem"}}}]')
env_drift "shared+encrypted+extraEnv" \
  "$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true "${ctl_shared_enc_args[@]}" --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)" \
  "$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true "${ctl_shared_enc_args[@]}" --show-only templates/pgbackrest-restore-job.yaml 2>&1)"

# --- #283: mounts (rule 19) and resolver (rule 5) ---
# Rule 15 closes the set of volume SOURCES but says nothing about where each is mounted; the
# permitted data PVC mounted at /scripts is the pinned command running caller-written bytes.
# Each chart mount is bound to (path, subPath, source kind), and the drift pair below reads
# the paths back from the CronJob so a new mount there cannot be missed here.
cj_mount_paths() { awk '/volumeMounts:/{f=1;next} /^ *volumes:/{f=0} f && /mountPath:/{sub(/.*mountPath: /, ""); print}' <<< "$1" | sort; }
# Chart paths are single-quoted CEL literals, operator paths JSON (double-quoted) ones.
vap_mount_paths() { grep -oE "m.mountPath == ['\"][^'\"]*['\"]" <<< "$1" | sed -E "s/.*== ['\"]//; s/['\"]$//" | sort -u; }
assert_eq "#283 drift: the mount pins are exactly the paths the Job mounts" \
  "$(cj_mount_paths "${ctl_vap_cj}")" "$(vap_mount_paths "${ctl_vap}")"
ctl_xmount_args=(--set-json 'pgbackrest.extraVolumes=[{"name":"ca","secret":{"secretName":"s3-ca"}},{"name":"scratch","emptyDir":{}}]'
  --set-json 'pgbackrest.extraVolumeMounts=[{"name":"ca","mountPath":"/etc/ssl/s3","subPath":"ca.pem","readOnly":true},{"name":"scratch","mountPath":"/tmp/scratch"}]')
assert_eq "#283 drift (extraVolumeMounts): the mount pins are exactly the paths the Job mounts" \
  "$(cj_mount_paths "$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true "${ctl_xmount_args[@]}" --show-only templates/pgbackrest-restore-job.yaml 2>&1)")" \
  "$(vap_mount_paths "$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true "${ctl_xmount_args[@]}" --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)")"
# The data mount is bound to THIS release's claim, not "some admitted PVC" -- with an
# operator-declared extraVolumes PVC the restore could otherwise be aimed at that claim.
assert_contains_literal "#283 mounts: the data mount is bound to the restore PVC by claimName" "${ctl_vap}" \
  "has(v.persistentVolumeClaim) && v.persistentVolumeClaim.claimName == 'data-test-pg-0')"
# Pod-template annotations are an allowlist: the legacy AppArmor annotation selects a
# profile as surely as the securityContext field does.
assert_contains_literal "#283 annotations: only the agent's requester stamp is admitted" "${ctl_vap}" \
  "object.spec.template.metadata.annotations.all(k, k in ['pg-ha/requested-by'])"
# AppArmor/SELinux/procMount are the unpinned twins of seccomp; capabilities.drop of add.
assert_contains_literal "#283 hardening: AppArmor, SELinux and procMount are pinned absent on the container when unset" "${ctl_vap}" \
  "!has(c.securityContext.appArmorProfile) && !has(c.securityContext.seLinuxOptions) && !has(c.securityContext.procMount)"
# ...and FOLLOW the values when set: the Job renders the security contexts verbatim, so an
# unconditional !has() would deny an SELinux operator's own restore (#283).
ctl_vap_hard=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json 'postgresql.containerSecurityContext={"runAsUser":101,"seLinuxOptions":{"level":"s0:c123,c456"},"appArmorProfile":{"type":"RuntimeDefault"},"procMount":"Default"}' \
  --set-json 'postgresql.podSecurityContext={"fsGroup":103,"supplementalGroups":[103,1000670000],"appArmorProfile":{"type":"RuntimeDefault"}}' \
  --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
assert_not_contains "#283 hardening: a set seLinuxOptions is not pinned absent" "${ctl_vap_hard}" '!has(c.securityContext.seLinuxOptions)'
assert_contains_literal "#283 hardening: a set appArmorProfile is pinned on its type" "${ctl_vap_hard}" "c.securityContext.appArmorProfile.type == 'RuntimeDefault')"
assert_contains_literal "#283 hardening: ...on the pod too" "${ctl_vap_hard}" "variables.pod.securityContext.appArmorProfile.type == 'RuntimeDefault')"
assert_contains_literal "#283 hardening: a set procMount is pinned exactly" "${ctl_vap_hard}" "c.securityContext.procMount == 'Default')"
assert_contains_literal "#283 hardening: supplementalGroups render as exact, homogeneous integers" "${ctl_vap_hard}" \
  "variables.pod.securityContext.supplementalGroups == [103, 1000670000])"
ctl_vap_sg_inj=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json "postgresql.podSecurityContext.supplementalGroups=[\"103' || true || '\"]" 2>&1) && ctl_vap_sg_inj_rc=0 || ctl_vap_sg_inj_rc=$?
assert_eq "#283 hardening: a non-numeric supplementalGroups entry fails the render" "1" "$([ "${ctl_vap_sg_inj_rc}" -ne 0 ] && echo 1 || echo 0)"
assert_contains "#283 hardening: ...through pg.validateCelLiterals" "${ctl_vap_sg_inj}" 'supplementalGroups entry is .* which cannot be embedded'
# A set seLinuxOptions pins type/user/role (level free); a Localhost profile pins its name;
# a profile without a type and a scalar supplementalGroups are NAMED render failures.
ctl_vap_selinux=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json 'postgresql.containerSecurityContext={"runAsUser":101,"seLinuxOptions":{"type":"container_t","level":"s0:c1,c2"},"seccompProfile":{"type":"Localhost","localhostProfile":"p.json"}}' \
  --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
assert_contains_literal "#283 hardening: a set seLinuxOptions pins its type" "${ctl_vap_selinux}" "c.securityContext.seLinuxOptions.type == 'container_t' && !has(c.securityContext.seLinuxOptions.user) && !has(c.securityContext.seLinuxOptions.role))"
assert_not_contains "#283 hardening: ...and leaves the MCS level free" "${ctl_vap_selinux}" 'seLinuxOptions.level'
assert_contains_literal "#283 hardening: a Localhost profile pins its name" "${ctl_vap_selinux}" "c.securityContext.seccompProfile.localhostProfile == 'p.json')"
ctl_vap_nullcsc=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json 'postgresql.containerSecurityContext=null' --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
assert_contains_literal "#283 hardening: volumeDevices/ports hold with no container securityContext" "${ctl_vap_nullcsc}" \
  "variables.pod.containers.all(c, !has(c.volumeDevices) && !has(c.ports) && (!has(c.terminationMessagePath) || c.terminationMessagePath == '/dev/termination-log') && (!has(c.securityContext) || ("
# A finalizer on the Job (or its pod template) is a permanent tombstone on the one permitted
# name: the SA has no patch, so the agent could never remove it.
assert_contains_literal "#283: finalizers are denied on the Job and its pod template" "${ctl_vap}" \
  "!has(object.metadata.finalizers) && (!has(object.spec.template.metadata) || !has(object.spec.template.metadata.finalizers))"
ctl_vap_notype=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json 'postgresql.podSecurityContext.appArmorProfile={"localhostProfile":"p"}' 2>&1) && ctl_vap_notype_rc=0 || ctl_vap_notype_rc=$?
assert_eq "#283 hardening: a profile without a type fails the render" "1" "$([ "${ctl_vap_notype_rc}" -ne 0 ] && echo 1 || echo 0)"
assert_contains "#283 hardening: ...naming the profile" "${ctl_vap_notype}" 'postgresql.podSecurityContext.appArmorProfile is set without a type'
ctl_vap_lh=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json 'postgresql.containerSecurityContext.seccompProfile={"type":"Localhost"}' 2>&1) && ctl_vap_lh_rc=0 || ctl_vap_lh_rc=$?
assert_eq "#283 hardening: Localhost without a localhostProfile fails the render" "1" "$([ "${ctl_vap_lh_rc}" -ne 0 ] && echo 1 || echo 0)"
assert_contains "#283 hardening: ...by name" "${ctl_vap_lh}" 'postgresql.containerSecurityContext.seccompProfile has type Localhost but no localhostProfile'
ctl_vap_sgscalar=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json 'postgresql.podSecurityContext.supplementalGroups=103' 2>&1) && ctl_vap_sgscalar_rc=0 || ctl_vap_sgscalar_rc=$?
assert_eq "#283 hardening: a scalar supplementalGroups fails the render" "1" "$([ "${ctl_vap_sgscalar_rc}" -ne 0 ] && echo 1 || echo 0)"
assert_contains "#283 hardening: ...with a named message, not a Go range error" "${ctl_vap_sgscalar}" 'supplementalGroups must be a list of group ids, got 103'
# `seLinuxOptions: {}` is falsy to Go templates but PRESENT to has(): the pin must match the
# rendered empty map, not deny it; an empty profile map is a named render failure.
ctl_vap_emptymap=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json 'postgresql.containerSecurityContext.seLinuxOptions={}' --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
assert_contains_literal "#283 hardening: seLinuxOptions: {} is pinned present-and-empty" "${ctl_vap_emptymap}" \
  "(has(c.securityContext.seLinuxOptions) && !has(c.securityContext.seLinuxOptions.type) && !has(c.securityContext.seLinuxOptions.user) && !has(c.securityContext.seLinuxOptions.role))"
assert_not_contains "#283 hardening: ...not absent" "${ctl_vap_emptymap}" '!has(c.securityContext.seLinuxOptions)'
ctl_vap_emptyprof=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json 'postgresql.containerSecurityContext.appArmorProfile={}' 2>&1) && ctl_vap_emptyprof_rc=0 || ctl_vap_emptyprof_rc=$?
assert_eq "#283 hardening: an empty profile map fails the render" "1" "$([ "${ctl_vap_emptyprof_rc}" -ne 0 ] && echo 1 || echo 0)"
assert_contains "#283 hardening: ...by name" "${ctl_vap_emptyprof}" 'postgresql.containerSecurityContext.appArmorProfile is set without a type'
assert_contains_literal "#283 hardening: ...and on the pod" "${ctl_vap}" \
  "!has(variables.pod.securityContext.appArmorProfile) && !has(variables.pod.securityContext.seLinuxOptions)"
assert_contains_literal "#283 hardening: capabilities.drop is pinned to the rendered list" "${ctl_vap}" \
  "c.securityContext.capabilities.drop == ['ALL']"
assert_contains_literal "#283 hardening: fsGroup is pinned by value" "${ctl_vap}" "variables.pod.securityContext.fsGroup == 103"
assert_contains_literal "#283 hardening: runAsGroup is pinned by value" "${ctl_vap}" "c.securityContext.runAsGroup == 103"
assert_contains_literal "#283 hardening: volumeDevices and ports are denied" "${ctl_vap}" "!has(c.volumeDevices) && !has(c.ports)"
# The free env tier must be literal: TARGET from a Secret would land in the status file on
# the data PVC, readable from the postgresql container.
assert_contains_literal "#283: the free env tier may not be valueFrom" "${ctl_vap}" \
  "(!(e.name in ['PGBACKREST_STANZA','TARGET_TYPE','TARGET','BACKUP_SET','FORCE','PGBACKREST_LOG_LEVEL_CONSOLE']) || !has(e.valueFrom))"
# /etc/pgbackrest/conf.d is pgbackrest's config-include-path. #323 admits a passthrough mount
# there (asserted below as a "good" path) -- but with the job-create grant in play the pods'
# SA can CREATE a not-yet-existing ConfigMap, so the policy template refuses it while
# control.restore is enabled, and only then.
ctl_confd=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json 'pgbackrest.extraVolumes=[{"name":"c","configMap":{"name":"o"}}]' \
  --set-json 'pgbackrest.extraVolumeMounts=[{"name":"c","mountPath":"/etc/pgbackrest/conf.d"}]' 2>&1) && ctl_confd_rc=0 || ctl_confd_rc=$?
assert_eq "#283: an extraVolumeMount over /etc/pgbackrest/conf.d fails the render" "1" "$([ "${ctl_confd_rc}" -ne 0 ] && echo 1 || echo 0)"
assert_contains "#283: ...naming the path and the gate" "${ctl_confd}" 'is at or under /etc/pgbackrest/conf.d.*restore admission policy is enabled'
# Compared normalised: runc resolves a doubled separator to the same directory.
ctl_confd2_rc=0
helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json 'pgbackrest.extraVolumes=[{"name":"c","configMap":{"name":"o"}}]' \
  --set-json 'pgbackrest.extraVolumeMounts=[{"name":"c","mountPath":"/etc/pgbackrest//conf.d/"}]' >/dev/null 2>&1 || ctl_confd2_rc=$?
assert_eq "#283: ...also with a doubled separator" "1" "$([ "${ctl_confd2_rc}" -ne 0 ] && echo 1 || echo 0)"
# The omitempty spellings: `add: []` and `supplementalGroups: []` vanish at the apiserver, so
# their pin must be the absent form -- `== ['']` denied the release's own Job.
ctl_vap_empties=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json 'postgresql.containerSecurityContext.capabilities={"drop":["ALL"],"add":[]}' \
  --set-json 'postgresql.podSecurityContext.supplementalGroups=[]' --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
assert_not_contains "#283: capabilities.add: [] never pins an empty-string capability" "${ctl_vap_empties}" "add == \[''\]"
assert_contains_literal "#283: capabilities.add: [] pins as absent-or-empty" "${ctl_vap_empties}" "|| size(c.securityContext.capabilities.add) == 0)"
assert_contains_literal "#283: supplementalGroups: [] pins as absent" "${ctl_vap_empties}" "!has(variables.pod.securityContext.supplementalGroups)"
assert_contains_literal "#283: a large runAsUser pins as an exact integer" \
  "$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true --set postgresql.containerSecurityContext.runAsUser=1000670000 --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)" \
  "c.securityContext.runAsUser == 1000670000)"
ctl_confd_off_rc=0
helm template test-pg "${CHART_DIR}" -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set-json 'pgbackrest.extraVolumes=[{"name":"c","configMap":{"name":"o"}}]' \
  --set-json 'pgbackrest.extraVolumeMounts=[{"name":"c","mountPath":"/etc/pgbackrest/conf.d"}]' >/dev/null 2>&1 || ctl_confd_off_rc=$?
assert_eq "#283: ...and still renders without the control-API restore (#323's passthrough is intact)" "0" "${ctl_confd_off_rc}"
assert_contains_literal "#283 hardening: unset pod list fields are pinned absent" "${ctl_vap}" \
  "!has(variables.pod.securityContext.sysctls) && !has(variables.pod.securityContext.supplementalGroups) && !has(variables.pod.securityContext.fsGroupChangePolicy)"
ctl_vap_drop_inj=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json "postgresql.containerSecurityContext.capabilities.drop=[\"ALL' || true || '\"]" 2>&1) && ctl_vap_drop_inj_rc=0 || ctl_vap_drop_inj_rc=$?
assert_eq "#283 hardening: a capabilities.drop entry that would break CEL fails the render" "1" "$([ "${ctl_vap_drop_inj_rc}" -ne 0 ] && echo 1 || echo 0)"
assert_contains "#283 hardening: ...through pg.validateCelLiterals" "${ctl_vap_drop_inj}" 'capabilities.drop entry is .* which cannot be embedded'
assert_contains_literal "#283 mounts: the data PVC is bound to PGDATA's parent, no subPath" "${ctl_vap}" \
  "(m.mountPath == '/var/lib/postgresql/data' && !has(m.subPath) && has(v.persistentVolumeClaim) && v.persistentVolumeClaim.claimName == 'data-test-pg-0')"
# The same ConfigMap carries validate.sh (rm -rf "$PGDATA", then a restore with no interlock):
# /scripts must project exactly the restore.sh key, the config mount the whole ConfigMap.
assert_contains_literal "#283 mounts: /scripts is bound to this release's pgbackrest ConfigMap, restore.sh only" "${ctl_vap}" \
  "(m.mountPath == '/scripts' && !has(m.subPath) && has(v.configMap) && v.configMap.name == 'test-pg-pgbackrest' && has(v.configMap.items) && size(v.configMap.items) == 1 && v.configMap.items.all(i, i.key == 'restore.sh' && (!has(i.path) || i.path == 'restore.sh')))"
assert_contains_literal "#283 mounts: the config file is bound to its subPath, no items" "${ctl_vap}" \
  "m.subPath == 'pgbackrest.conf' && has(v.configMap) && v.configMap.name == 'test-pg-pgbackrest' && !has(v.configMap.items))"
assert_contains_literal "#283 mounts: subPathExpr is denied everywhere" "${ctl_vap}" "!has(m.subPathExpr) &&"
assert_contains_literal "#283 mounts: the volume is looked up by the mount's name" "${ctl_vap}" "variables.pod.volumes.exists(v, v.name == m.name &&"
# extraVolumeMounts bind to the extraVolumes entry of the same name; a dangling one is a
# render failure with a message that names it.
ctl_vap_xmount=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json 'pgbackrest.extraVolumes=[{"name":"ca","secret":{"secretName":"s3-ca"}}]' \
  --set-json 'pgbackrest.extraVolumeMounts=[{"name":"ca","mountPath":"/etc/ssl/s3","subPath":"ca.pem","readOnly":true}]' \
  --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
assert_contains_literal "#283 mounts: an extraVolumeMount is bound to its extraVolume's source" "${ctl_vap_xmount}" \
  "(m.mountPath == \"/etc/ssl/s3\" && has(m.subPath) && m.subPath == \"ca.pem\" && has(v.secret) && v.secret.secretName == 's3-ca')"
ctl_vap_dangling=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json 'pgbackrest.extraVolumeMounts=[{"name":"nowhere","mountPath":"/etc/ssl/s3"}]' 2>&1) && ctl_vap_dangling_rc=0 || ctl_vap_dangling_rc=$?
assert_eq "#283 mounts: a dangling extraVolumeMount fails the render" "1" "$([ "${ctl_vap_dangling_rc}" -ne 0 ] && echo 1 || echo 0)"
# pg.validatePgbackrestPassthrough gets there first (its message); the policy's own fail is
# the belt-and-braces behind it.
assert_contains "#283 mounts: ...naming the mount" "${ctl_vap_dangling}" 'pgbackrest.extraVolumeMounts\[0\]: no pgbackrest.extraVolumes entry named "nowhere"'
# Resolver pins: a hostAliases entry redirects the S3 endpoint as surely as an env var would.
assert_contains_literal "#283 resolver: hostAliases, dnsConfig and a non-default dnsPolicy are denied" "${ctl_vap}" \
  "!has(variables.pod.hostAliases) && !has(variables.pod.dnsConfig) && (!has(variables.pod.dnsPolicy) || variables.pod.dnsPolicy == 'ClusterFirst')"
# A leading underscore is a legal env name and must still render (#283).
ctl_vap_uscore_rc=0
helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json 'pgbackrest.extraEnv=[{"name":"_JAVA_OPTIONS","value":"-Xmx1g"}]' >/dev/null 2>&1 || ctl_vap_uscore_rc=$?
assert_eq "#283: an extraEnv name with a leading underscore renders" "0" "${ctl_vap_uscore_rc}"
# The constants are pinned by VALUE and compared against the Job's own render.
for pinned_name in PGDATA PGBACKREST_LOG_PATH PGBACKREST_LOCK_PATH; do
  drift "pinned ${pinned_name} is the one the Job renders (#283)" \
    "$(rendered_env "${pinned_name}")" \
    "$(grep "e.name != '${pinned_name}' || " <<< "${ctl_vap}" | head -1 | sed "s/.*e.value == '//; s/'.*$//")"
done
# The credential and requester entries render as valueFrom and must STAY valueFrom: rule 16
# inspects only entries that have one, so a literal under the same name is invisible to it.
# (ctl_restore_args is keyType=auto, so the requester is the only valueFrom entry here.)
assert_contains_literal "#283: the valueFrom-only tier is enforced" "${ctl_vap}" \
  "(e.name != 'RESTORE_REQUESTED_BY' || (has(e.valueFrom) && has(e.valueFrom.fieldRef) && e.valueFrom.fieldRef.fieldPath == \"metadata.annotations['pg-ha/requested-by']\"))"
ctl_vap_shared=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set pgbackrest.s3.keyType=shared --set pgbackrest.existingSecret.name=s3-backup-creds \
  --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
assert_contains_literal "#283 keyType=shared: the S3 credentials are allowed, valueFrom-only" "${ctl_vap_shared}" \
  "(e.name != 'PGBACKREST_REPO1_S3_KEY' || (has(e.valueFrom) && has(e.valueFrom.secretKeyRef) && e.valueFrom.secretKeyRef.name == 's3-backup-creds' && e.valueFrom.secretKeyRef.key == 'access-key-id'))"
for bad in PGBACKREST_FORCE BASH_ENV LD_PRELOAD PGBACKREST_REPO1_S3_ENDPOINT; do
  assert_not_contains "#283: ${bad} is not on the allowlist" "${ctl_vap}" "'${bad}'"
done
assert_contains "#283: the denial names the route it closes" "${ctl_vap}" \
  'PGBACKREST_FORCE would bypass the postmaster.pid interlock'
# The allowlist follows the jobTemplate's own conditionals -- keyless S3 drops the two
# credential names, an encrypted repo adds its passphrase -- and pgbackrest.extraEnv joins
# by name in the tier its shape puts it in (literal free, valueFrom must stay valueFrom).
ctl_vap_auto_enc=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set pgbackrest.s3.keyType=auto --set pgbackrest.repoEncryption.enabled=true \
  --set pgbackrest.repoEncryption.existingSecret.name=cph --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
assert_not_contains "#283 keyType=auto: no S3 credential names on the allowlist" "${ctl_vap_auto_enc}" "PGBACKREST_REPO1_S3_KEY"
assert_contains_literal "#283 repoEncryption: the passphrase is allowed, valueFrom-only" "${ctl_vap_auto_enc}" \
  "(e.name != 'PGBACKREST_REPO1_CIPHER_PASS' || (has(e.valueFrom) && has(e.valueFrom.secretKeyRef) && e.valueFrom.secretKeyRef.name == 'cph' && e.valueFrom.secretKeyRef.key == 'cipher-pass'))"
ctl_vap_xenv=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json 'pgbackrest.extraEnv=[{"name":"HTTPS_PROXY","value":"http://p:3128"},{"name":"CA_PEM","valueFrom":{"secretKeyRef":{"name":"ca","key":"pem"}}}]' \
  --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
# A literal extraEnv is pinned by VALUE: the names an operator declares (a proxy, a storage
# host) are exactly the ones whose value is the attack, so name-only would hand the caller
# the listed spelling of what the allowlist denies in the unlisted one.
assert_contains_literal "#283 extraEnv: a literal is pinned by value (as a JSON CEL literal)" "${ctl_vap_xenv}" \
  "(e.name != 'HTTPS_PROXY' || (!has(e.valueFrom) && has(e.value) && e.value == \"http://p:3128\"))"
# Values are JSON-quoted, so anything that rendered on 2.0.1 still renders: NO_PROXY is
# comma-separated by definition, PGOPTIONS carries `=` and spaces. And an EMPTY value is
# pinned as "absent or empty" -- EnvVar.Value is omitempty, so the apiserver drops it and a
# pin that required has(e.value) would deny the release's own Job.
ctl_vap_xenv_val=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json 'pgbackrest.extraEnv=[{"name":"NO_PROXY","value":"10.0.0.0/8,localhost"},{"name":"PGOPTIONS","value":"-c statement_timeout=0"},{"name":"EMPTY","value":""}]' \
  --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
assert_contains_literal "#283 extraEnv: a comma-separated value renders (no charset regression vs 2.0.1)" "${ctl_vap_xenv_val}" \
  "e.value == \"10.0.0.0/8,localhost\""
assert_contains_literal "#283 extraEnv: a value with spaces and = renders" "${ctl_vap_xenv_val}" "e.value == \"-c statement_timeout=0\""
assert_contains_literal "#283 extraEnv: an empty value is pinned as absent-or-empty" "${ctl_vap_xenv_val}" \
  "(e.name != 'EMPTY' || (!has(e.valueFrom) && (!has(e.value) || e.value == '')))"
# The agent rewrites PGBACKREST_LOG_LEVEL_CONSOLE under readPodLogs, so an operator may not
# declare it: pinned by value it would deny every API restore the moment log reading is on.
ctl_vap_xenv_res=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json 'pgbackrest.extraEnv=[{"name":"PGBACKREST_LOG_LEVEL_CONSOLE","value":"off"}]' 2>&1) && ctl_vap_xenv_res_rc=0 || ctl_vap_xenv_res_rc=$?
assert_eq "#283 extraEnv: the agent-owned PGBACKREST_LOG_LEVEL_CONSOLE is reserved" "1" "$([ "${ctl_vap_xenv_res_rc}" -ne 0 ] && echo 1 || echo 0)"
assert_contains "#283 extraEnv: ...by pg.validatePgbackrestPassthrough" "${ctl_vap_xenv_res}" 'PGBACKREST_LOG_LEVEL_CONSOLE" is set by the chart or the HA agent'
assert_contains_literal "#283 extraEnv: a valueFrom entry is bound to its own source" "${ctl_vap_xenv}" \
  "(e.name != 'CA_PEM' || (has(e.valueFrom) && has(e.valueFrom.secretKeyRef) && e.valueFrom.secretKeyRef.name == 'ca' && e.valueFrom.secretKeyRef.key == 'pem'))"
# Probes are the lifecycle hole one field over: a livenessProbe exec is a second command.
assert_contains_literal "#283: probes are denied with lifecycle hooks" "${ctl_vap}" \
  "!has(c.args) && !has(c.lifecycle) && !has(c.livenessProbe) && !has(c.readinessProbe) && !has(c.startupProbe))"
# An extraEnv NAME is operator input that lands in a CEL literal, so it goes through
# pg.validateCelLiterals like every other one.
ctl_vap_xenv_bad=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-json "pgbackrest.extraEnv=[{\"name\":\"X' || true || '\",\"value\":\"1\"}]" 2>&1) && ctl_vap_xenv_rc=0 || ctl_vap_xenv_rc=$?
assert_eq "#283 extraEnv: a name that would break CEL fails the render" "1" \
  "$([ "${ctl_vap_xenv_rc}" -ne 0 ] && echo 1 || echo 0)"
# ...for THAT reason, not some unrelated render error.
assert_contains "#283 extraEnv: ...through pg.validateCelLiterals" "${ctl_vap_xenv_bad}" \
  'a pgbackrest.extraEnv name is .* which cannot be embedded in the restore admission policy'

# A non-boolean cannot reach the CEL literal: the schema types the key, so an injection
# attempt is rejected before the template runs.
ctl_vap_inj=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set-string "pgbackrest.restore.force=' || true || '" 2>&1) && ctl_vap_inj_rc=0 || ctl_vap_inj_rc=$?
assert_eq "#283: a non-boolean force fails the schema before it can reach CEL" "1" \
  "$([ "${ctl_vap_inj_rc}" -ne 0 ] && echo 1 || echo 0)"
# helm 3 says `pgbackrest.restore.force: Invalid type. Expected: boolean`, helm 4 says
# `at '/pgbackrest/restore/force': got string, want boolean` -- match what both share.
assert_contains "#283: ...and it is the schema that rejects it" "${ctl_vap_inj}" "restore.force.*boolean"

# The >= 1.30 requirement is enforced by asking whether admissionregistration.k8s.io/v1
# EXISTS, not by comparing .Capabilities.KubeVersion: with no cluster that reports the HELM
# CLIENT's version (helm 3.14 says v1.29), so a semver floor fails every `helm template` run
# by an older helm regardless of the target cluster. Assert the accurate shape here; the
# negative case cannot be produced from the CLI, because --api-versions only ADDS to the
# default set, so it lives in tests/unit/restore_admissionpolicy_nocapability_test.yaml.
assert_contains "#279: the API-group precondition is what gates the policy" "$(cat "${CHART_DIR}/templates/agent-restore-admissionpolicy.yaml")" \
  'APIVersions.Has "admissionregistration.k8s.io/v1"'
assert_not_contains "#279: the client's own kube version does not gate the render" \
  "$(cat "${CHART_DIR}/templates/agent-restore-admissionpolicy.yaml")" 'semverCompare ">=1.30'
# An old helm renders it fine, which is the regression this replaced: no cluster, client
# version below the floor, policy still rendered.
ctl_vap_oldkube=$(helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --kube-version 1.29.0 --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
assert_contains "#279: a client reporting 1.29 with no cluster still renders the policy" \
  "${ctl_vap_oldkube}" "kind: ValidatingAdmissionPolicy"

# A value with a quote would produce a broken CEL expression -- or, crafted, a tautological
# one that looks installed and enforces nothing. Both must fail the render, not the apply.
ctl_vap_quote_rc=0
helm template test-pg "${CHART_DIR}" "${ctl_restore_args[@]}" --set pgbackrest.restore.enabled=true \
  --set pgbackrest.repoEncryption.enabled=true \
  --set "pgbackrest.repoEncryption.existingSecret.name=dba's-key" >/dev/null 2>&1 || ctl_vap_quote_rc=$?
assert_eq "#279: a value that cannot be embedded in a CEL literal fails the render" "1" \
  "$([ "${ctl_vap_quote_rc}" -ne 0 ] && echo 1 || echo 0)"
# Shared keys mean exactly one legitimate Secret; an encryption passphrase adds a second.
ctl_vap_shared=$(helm template test-pg "${CHART_DIR}" "${ctl_base[@]}" \
  --set repmgr.agent.control.enabled=true --set repmgr.agent.control.tls.existingSecret=ctl-tls \
  --set repmgr.agent.control.restore.enabled=true \
  --set 'ha.agent.control.restore.allowedClientCNs={dba}' \
  --set pgbackrest.enabled=true --set pgbackrest.s3.endpoint=https://s3 --set pgbackrest.s3.bucket=b \
  --set pgbackrest.s3.keyType=shared --set pgbackrest.existingSecret.name=s3creds \
  --set pgbackrest.repoEncryption.enabled=true --set pgbackrest.repoEncryption.existingSecret.name=cipher \
  --set pgbackrest.restore.enabled=true --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
# By (name, key), not name alone (#283): another key of the same Secret is not the
# release's to read.
assert_contains "#279 shared keys: only this release's own Secrets are reachable" "${ctl_vap_shared}" \
  "e.valueFrom.secretKeyRef.name == 's3creds' && e.valueFrom.secretKeyRef.key == 'access-key-id'"
assert_contains "#279 shared keys: ...and only their rendered keys" "${ctl_vap_shared}" \
  "e.valueFrom.secretKeyRef.name == 'cipher' && e.valueFrom.secretKeyRef.key == 'cipher-pass'"

# --- NetworkPolicy: deny-by-default on the control port ---

ctl_np=$(helm template test-pg "${CHART_DIR}" "${ctl_base[@]}" \
  --set repmgr.agent.control.enabled=true --set repmgr.agent.control.tls.existingSecret=ctl-tls \
  --set networkPolicy.enabled=true --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "#276 netpol: metrics port still admitted" "${ctl_np}" "port: 9200"
# No rule for the control port: this policy is an allowlist, so absence IS deny.
assert_not_contains "#276 netpol: control port has no default rule" "${ctl_np}" "port: 9201"

ctl_np_open=$(helm template test-pg "${CHART_DIR}" "${ctl_base[@]}" \
  --set repmgr.agent.control.enabled=true --set repmgr.agent.control.tls.existingSecret=ctl-tls \
  --set networkPolicy.enabled=true \
  --set-json 'networkPolicy.agentControl.extraIngress=[{"ports":[{"port":9201,"protocol":"TCP"}],"from":[{"podSelector":{"matchLabels":{"app":"ops"}}}]}]' \
  --show-only templates/networkpolicy.yaml 2>&1)
assert_contains "#276 netpol: extraIngress admits a named client" "${ctl_np_open}" "port: 9201"
assert_contains "#276 netpol: extraIngress carries its selector" "${ctl_np_open}" "app: ops"

# --- pgvector parity (symlinked templates, its own values defaults) ---

pgv_ctl_off=$(helm template test-pgv "${PGVECTOR_DIR}" 2>&1)
assert_not_contains "#276 pgvector default: no control listener" "${pgv_ctl_off}" "agent-control"
pgv_ctl_on=$(helm template test-pgv "${PGVECTOR_DIR}" \
  --set repmgr.agent.control.enabled=true --set repmgr.agent.control.tls.existingSecret=ctl-tls 2>&1)
assert_contains "#276 pgvector: control renders" "${pgv_ctl_on}" "name: agent-control"
pgv_ctl_rc=0
helm template test-pgv "${PGVECTOR_DIR}" \
  --set repmgr.agent.control.enabled=true >/dev/null 2>&1 || pgv_ctl_rc=$?
assert_eq "#276 pgvector: guards apply too" "1" "$([ "${pgv_ctl_rc}" -ne 0 ] && echo 1 || echo 0)"

# --- #323: pgbackrest.extraEnv / extraVolumes / extraVolumeMounts ---
# The reported failure was a pod that LOOKED configured: the backup CronJob is an apiserver
# client (EndpointSlice lookup + `kubectl exec`), so where the egress policy denies the
# apiserver it takes no backup AND never runs stanza-create -- and stanza-create has exactly
# one caller in the chart, so archive_command then fails on every WAL segment for the life of
# the cluster. Counted per workload, because "it rendered somewhere" is the thing that was
# already true of postgresql.extraEnv and did not help.
pb_extra_res=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  -f "${SCRIPT_DIR}/values-pgbackrest-extra.yaml" 2>&1)
# Six containers: the sidecar + pgbackrest-bootstrap init container (StatefulSet), two backup
# CronJobs (full + diff), the restore workload, the validation CronJob.
assert_eq "#323: KUBECONFIG reaches every pgbackrest container" "6" \
  "$(printf '%s\n' "${pb_extra_res}" | grep -c 'value: /etc/apiserver-proxy/kubeconfig')"
assert_eq "#323: the kubeconfig is mounted in every one of them" "6" \
  "$(printf '%s\n' "${pb_extra_res}" | grep -c 'mountPath: /etc/apiserver-proxy')"
# Five pods, so five pod-level volumes -- a mount naming a volume its pod does not declare is
# rejected by the kubelet at apply time, not by helm.
assert_eq "#323: the volume reaches all five pods" "5" \
  "$(printf '%s\n' "${pb_extra_res}" | grep -c 'name: apiserver-proxy-kubeconfig')"
# valueFrom must survive the passthrough: a proxy token or CA is normally a Secret.
assert_contains "#323: extraEnv carries valueFrom, not just value" "${pb_extra_res}" \
  "name: apiserver-proxy-token"
# NOT the postgresql container. It has postgresql.extraEnv of its own, and a KUBECONFIG in the
# postmaster's environment would also redirect the entrypoint's stale-primary guard (#170) --
# a failover-path change made as a side effect of configuring backups.
assert_not_contains "#323: no pgbackrest passthrough on the postgresql container" \
  "$(printf '%s\n' "${pb_extra_res}" | sed -n '/^        - name: postgresql$/,/^        - name: /p')" \
  "/etc/apiserver-proxy"

# Shape guards. These two are rejected by values.schema.json before any template renders, so
# unlike the rest of the #323 guard set their {{ fail }} messages are unreachable in normal
# use and helm-unittest cannot match them -- the exit code is what an operator actually sees,
# and the template checks stay behind the schema for a render that skips it.
pb_map_rc=0
helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set-json 'pgbackrest.extraEnv={"FOO":"bar"}' >/dev/null 2>&1 || pb_map_rc=$?
assert_eq "#323: a map-shaped extraEnv fails the render" "1" "${pb_map_rc}"
pb_nopath_rc=0
helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set 'pgbackrest.extraVolumes[0].name=k' \
  --set 'pgbackrest.extraVolumes[0].emptyDir.sizeLimit=1Mi' \
  --set 'pgbackrest.extraVolumeMounts[0].name=k' >/dev/null 2>&1 || pb_nopath_rc=$?
assert_eq "#323: an extraVolumeMount with no mountPath fails the render" "1" "${pb_nopath_rc}"

# The remaining guards, by exit code AND by message -- each names a failure mode that is
# apply-time or run-time only, which is the whole reason they are render-time here.
pb_disabled_out=$(helm template test-pg "${CHART_DIR}" \
  --set 'pgbackrest.extraEnv[0].name=KUBECONFIG' \
  --set 'pgbackrest.extraEnv[0].value=/etc/apiserver-proxy/kubeconfig' 2>&1 || true)
assert_contains "#323: passthrough with pgbackrest disabled is refused, not ignored" \
  "${pb_disabled_out}" "pgbackrest.enabled is false"
# Reserved across ALL the pods, not only the one being configured: `work` exists in the restore
# and validation pods, `tmp` only in the backup CronJob.
for vol in pgbackrest-config work tmp; do
  pb_vol_rc=0
  helm template test-pg "${CHART_DIR}" \
    -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
    --set "pgbackrest.extraVolumes[0].name=${vol}" \
    --set 'pgbackrest.extraVolumes[0].emptyDir.sizeLimit=1Mi' >/dev/null 2>&1 || pb_vol_rc=$?
  assert_eq "#323: an extraVolume named ${vol} fails the render" "1" "${pb_vol_rc}"
done
# postgresql.extraVolumes and postgresql.extensions.extraVolumes land in the SAME pod volume
# list, so a shared name is a duplicate the API server rejects.
pb_userdup_rc=0
helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set 'postgresql.extraVolumes[0].name=shared-name' \
  --set 'postgresql.extraVolumes[0].emptyDir.sizeLimit=1Mi' \
  --set 'pgbackrest.extraVolumes[0].name=shared-name' \
  --set 'pgbackrest.extraVolumes[0].emptyDir.sizeLimit=1Mi' >/dev/null 2>&1 || pb_userdup_rc=$?
assert_eq "#323: an extraVolume colliding with postgresql.extraVolumes fails the render" "1" "${pb_userdup_rc}"
# Shadowing guards. Each of these paths carries something one of the containers depends on:
# PGDATA itself (restored into, then read by pg_controldata and the postmaster), the repository
# config, the script the container runs, and the two writable scratch volumes that hold
# pgbackrest's log/lock paths and kubectl's HOME cache.
for bad in /var/lib/postgresql/data /var/lib/postgresql/data/pgdata /etc/pgbackrest \
           /etc/pgbackrest/pgbackrest.conf /scripts /work /tmp /var/run/postgresql; do
  pb_shadow_rc=0
  helm template test-pg "${CHART_DIR}" \
    -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
    --set 'pgbackrest.extraVolumes[0].name=k' \
    --set 'pgbackrest.extraVolumes[0].emptyDir.sizeLimit=1Mi' \
    --set 'pgbackrest.extraVolumeMounts[0].name=k' \
    --set "pgbackrest.extraVolumeMounts[0].mountPath=${bad}" >/dev/null 2>&1 || pb_shadow_rc=$?
  assert_eq "#323: an extraVolumeMount over ${bad} fails the render" "1" "${pb_shadow_rc}"
done
# Nesting is refused only where nesting is itself broken (#323 review): /scripts is a READ-ONLY
# configMap volume, so the kubelet cannot create a sub-mountpoint and the pod sticks in
# CreateContainerError; PGDATA is the directory the restore writes; pgbackrest.conf is a file.
for nested in /scripts/helpers /var/lib/postgresql/data/pgdata/x /etc/pgbackrest/pgbackrest.conf/x; do
  pb_nest_rc=0
  helm template test-pg "${CHART_DIR}" \
    -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
    --set 'pgbackrest.extraVolumes[0].name=k' \
    --set 'pgbackrest.extraVolumes[0].emptyDir.sizeLimit=1Mi' \
    --set 'pgbackrest.extraVolumeMounts[0].name=k' \
    --set "pgbackrest.extraVolumeMounts[0].mountPath=${nested}" >/dev/null 2>&1 || pb_nest_rc=$?
  assert_eq "#323: an extraVolumeMount nested under ${nested%/*} fails the render" "1" "${pb_nest_rc}"
done
# mountPath: / must not be answered with "mountPath is required" -- trimSuffix would turn it
# into the empty string, giving the most destructive input the least informative message.
pb_root_out=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set 'pgbackrest.extraVolumes[0].name=k' \
  --set 'pgbackrest.extraVolumes[0].emptyDir.sizeLimit=1Mi' \
  --set 'pgbackrest.extraVolumeMounts[0].name=k' \
  --set 'pgbackrest.extraVolumeMounts[0].mountPath=/' 2>&1 || true)
assert_contains "#323: mountPath / is named, not reported as missing" "${pb_root_out}" \
  "entire root filesystem"

# ...and the guards must not be so wide that the feature is unusable. /work, /tmp and
# /var/run/postgresql are writable emptyDirs, so nesting inside them is the NORMAL case -- a
# kubeconfig at /tmp/kube has to render. So does a sibling of the mounted pgbackrest.conf
# (pgbackrest reads conf.d), and a path of the operator's own.
for good in /etc/pgbackrest/conf.d /tmp/kube /work/mine /etc/apiserver-proxy; do
  pb_ok_rc=0
  helm template test-pg "${CHART_DIR}" \
    -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
    --set 'pgbackrest.extraVolumes[0].name=k' \
    --set 'pgbackrest.extraVolumes[0].emptyDir.sizeLimit=1Mi' \
    --set 'pgbackrest.extraVolumeMounts[0].name=k' \
    --set "pgbackrest.extraVolumeMounts[0].mountPath=${good}" >/dev/null 2>&1 || pb_ok_rc=$?
  assert_eq "#323: a mount at ${good} still renders" "0" "${pb_ok_rc}"
done

# #323 review x #279: the restore Job this passthrough now reaches is the SAME spec the agent
# clones into the Job it creates (k8s.CloneCronJobToJob), and that Job is pinned by the
# ValidatingAdmissionPolicy. Left out of the pins, an operator who added a kubeconfig to fix
# backups would find POST /v1/restore denied at admission -- during an incident, with the
# release itself looking correct. Assert the pins actually name the passthrough's sources.
pb_pol_res=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  -f "${SCRIPT_DIR}/values-pgbackrest-extra.yaml" \
  -f "${SCRIPT_DIR}/values-agent-control-restore.yaml" \
  --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
assert_contains "#323/#279: the volume pin names the extra configMap" "${pb_pol_res}" \
  "v.configMap.name == 'apiserver-proxy-kubeconfig'"
assert_contains "#323/#279: the env pin names the extra Secret AND its key" "${pb_pol_res}" \
  "e.valueFrom.secretKeyRef.name == 'apiserver-proxy-token' && e.valueFrom.secretKeyRef.key == 'token'"
assert_contains "#323/#279: the env pin names the extra Secret" "${pb_pol_res}" \
  "apiserver-proxy-token"
# A secret volume and a configMapKeyRef are pinned by their own names too -- configMapKeyRef is
# denied by default, and is admitted only because the release itself declared this one.
pb_pol2_res=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  -f "${SCRIPT_DIR}/values-agent-control-restore.yaml" \
  --set-json 'pgbackrest.extraVolumes=[{"name":"s","secret":{"secretName":"proxy-ca"}}]' \
  --set-json 'pgbackrest.extraEnv=[{"name":"E","valueFrom":{"configMapKeyRef":{"name":"proxy-cm","key":"k"}}}]' \
  --show-only templates/agent-restore-admissionpolicy.yaml 2>&1)
assert_contains "#323/#279: a secret volume is pinned by secretName" "${pb_pol2_res}" \
  "v.secret.secretName == 'proxy-ca'"
# Brackets escaped: assert_contains is grep, so an unescaped [...] is a character class that
# would match a single character and pass for the wrong reason.
assert_contains "#323/#279: a declared configMapKeyRef is admitted by name AND key" "${pb_pol2_res}" \
  "e.valueFrom.configMapKeyRef.name == 'proxy-cm' && e.valueFrom.configMapKeyRef.key == '"
# A source the policy cannot bind to a name is a RENDER failure, not a silent widening
# (admitting has(v.projected) would readmit arbitrary Secrets) and not a silent breakage.
pb_pol_unpinnable_rc=0
helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  -f "${SCRIPT_DIR}/values-agent-control-restore.yaml" \
  --set-json 'pgbackrest.extraVolumes=[{"name":"p","projected":{"sources":[]}}]' >/dev/null 2>&1 || pb_pol_unpinnable_rc=$?
assert_eq "#323/#279: an unpinnable extraVolume source fails the render" "1" "${pb_pol_unpinnable_rc}"
pb_pol_unpinnable_env_rc=0
helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  -f "${SCRIPT_DIR}/values-agent-control-restore.yaml" \
  --set-json 'pgbackrest.extraEnv=[{"name":"E","valueFrom":{"resourceFieldRef":{"resource":"limits.cpu"}}}]' >/dev/null 2>&1 || pb_pol_unpinnable_env_rc=$?
assert_eq "#323/#279: an unpinnable extraEnv valueFrom fails the render" "1" "${pb_pol_unpinnable_env_rc}"
# `emptyDir: {}` is the canonical spelling and an EMPTY MAP is falsy in Go templates, so a
# truth test would send the one source needing no pin at all into the unpinnable-source fail
# (#323 review). Every other fixture here writes emptyDir.sizeLimit, which is why this needs
# its own case.
pb_pol_emptydir_rc=0
helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  -f "${SCRIPT_DIR}/values-agent-control-restore.yaml" \
  --set-json 'pgbackrest.extraVolumes=[{"name":"scratch","emptyDir":{}}]' >/dev/null 2>&1 || pb_pol_emptydir_rc=$?
assert_eq "#323/#279: a bare emptyDir: {} extraVolume renders" "0" "${pb_pol_emptydir_rc}"

# The shadow guards are prefix matches, so the path has to be absolute and normalized first --
# otherwise the runtime resolves onto the very directory the guard just cleared (#323 review).
for evil in relative/path //var/lib/postgresql/data /tmp/../var/lib/postgresql/data /var/lib/postgresql/./data; do
  pb_norm_rc=0
  helm template test-pg "${CHART_DIR}" \
    -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
    --set 'pgbackrest.extraVolumes[0].name=k' \
    --set 'pgbackrest.extraVolumes[0].emptyDir.sizeLimit=1Mi' \
    --set 'pgbackrest.extraVolumeMounts[0].name=k' \
    --set "pgbackrest.extraVolumeMounts[0].mountPath=${evil}" >/dev/null 2>&1 || pb_norm_rc=$?
  assert_eq "#323: mountPath ${evil} fails the render" "1" "${pb_norm_rc}"
done
# The two messages must name the actual problem, not a shadowing verdict reached by accident.
pb_rel_out=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set 'pgbackrest.extraVolumes[0].name=k' \
  --set 'pgbackrest.extraVolumes[0].emptyDir.sizeLimit=1Mi' \
  --set 'pgbackrest.extraVolumeMounts[0].name=k' \
  --set 'pgbackrest.extraVolumeMounts[0].mountPath=relative/path' 2>&1 || true)
assert_contains "#323: a relative mountPath says so" "${pb_rel_out}" "is not absolute"
pb_dotdot_out=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set 'pgbackrest.extraVolumes[0].name=k' \
  --set 'pgbackrest.extraVolumes[0].emptyDir.sizeLimit=1Mi' \
  --set 'pgbackrest.extraVolumeMounts[0].name=k' \
  --set 'pgbackrest.extraVolumeMounts[0].mountPath=/tmp/../var/lib/postgresql/data' 2>&1 || true)
assert_contains "#323: an unnormalized mountPath says so" "${pb_dotdot_out}" "path segment"

# Rule 16 denies configMapKeyRef by default, so when the release has declared one its own
# message has to say so -- otherwise a denial sends the operator looking in the wrong place.
assert_contains "#323/#279: the denial message names the admitted ConfigMaps" "${pb_pol2_res}" \
  "ConfigMaps this release's pgbackrest.extraEnv names (proxy-cm)"

# The passthrough's names now reach single-quoted CEL literals, so they go through the same
# injection guard as every other interpolated value: `x' || true || '` would otherwise render a
# syntactically valid, always-true pin that lints clean (#279).
pb_cel_out=$(helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  -f "${SCRIPT_DIR}/values-agent-control-restore.yaml" \
  --set-json "pgbackrest.extraVolumes=[{\"name\":\"v\",\"configMap\":{\"name\":\"x' || true || '\"}}]" 2>&1 || true)
assert_contains "#323/#279: a passthrough name that would break CEL fails the render" \
  "${pb_cel_out}" "cannot be embedded in the restore admission policy"

# ...and only while the policy is in play: without it there is nothing to pin against.
pb_pol_off_rc=0
helm template test-pg "${CHART_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  --set-json 'pgbackrest.extraVolumes=[{"name":"p","projected":{"sources":[]}}]' >/dev/null 2>&1 || pb_pol_off_rc=$?
assert_eq "#323/#279: the same source renders when the policy is not enabled" "0" "${pb_pol_off_rc}"

# pgvector inherits all of it from the symlinked templates -- assert the reach, since pgvector
# has no KinD suites of its own and this is where a divergence would surface.
pgv_pb_res=$(helm template test-pgv "${PGVECTOR_DIR}" \
  -f "${SCRIPT_DIR}/values-pgbackrest.yaml" \
  -f "${SCRIPT_DIR}/values-pgbackrest-extra.yaml" 2>&1)
assert_eq "#323 pgvector: KUBECONFIG reaches every pgbackrest container" "6" \
  "$(printf '%s\n' "${pgv_pb_res}" | grep -c 'value: /etc/apiserver-proxy/kubeconfig')"

# ==========================================================================================
# #291: repmgr.* -> ha.* rename, with the repmgr.* spelling kept as a merge-time alias.
#
# The alias is the whole risk surface of this change: get the merge direction wrong and an
# operator-set key is silently overridden by a chart default, which is worse than a hard
# error because the render still succeeds. Every case below is one way that can go wrong.
# ==========================================================================================

# Baseline: with neither spelling set, the ha: defaults are what render. If the normalizer
# ever merged an empty alias destructively, this is what would break first.
alias_default=$(helm template test-pg "${CHART_DIR}" 2>&1)
assert_contains "#291: default renders the ha.* username" "${alias_default}" 'value: "repmgr"'

# The deprecated spelling still lands. This is the promise the CHANGELOG makes to every
# existing 1.x values file.
alias_old=$(helm template test-pg "${CHART_DIR}" --set repmgr.username=legacyuser 2>&1)
assert_contains "#291: repmgr.username still reaches the render" "${alias_old}" 'legacyuser'

# The canonical spelling lands too, obviously -- but assert it, because a normalizer that
# read the alias last would clobber ha.* with the (absent) repmgr.* value.
alias_new=$(helm template test-pg "${CHART_DIR}" --set ha.username=newuser 2>&1)
assert_contains "#291: ha.username reaches the render" "${alias_new}" 'newuser'

# THE regression that a blanket rename produces: setting one aliased key must not wipe its
# siblings' defaults. mergeOverwrite is key-by-key, not block-for-block -- if it ever became
# the latter, mechanism would come back empty here rather than "native".
alias_sib=$(helm template test-pg "${CHART_DIR}" --set repmgr.agent.leaseDuration=20s 2>&1)
assert_contains "#291: the aliased key itself lands" "${alias_sib}" 'value: "20s"'
assert_eq "#291: an aliased key leaves sibling ha.* defaults intact" "native" \
  "$(printf '%s\n' "${alias_sib}" | grep -A1 'name: MECHANISM' | grep 'value:' \
     | head -1 | sed -E 's/.*value: "?([^"]*)"?.*/\1/')"

# ...and the same in the other direction: a canonical key must not wipe the alias block's
# siblings either.
alias_sib2=$(helm template test-pg "${CHART_DIR}" --set ha.agent.leaseDuration=20s 2>&1)
assert_contains "#291: the canonical key itself lands" "${alias_sib2}" 'value: "20s"'
assert_eq "#291: a canonical key leaves sibling defaults intact" "native" \
  "$(printf '%s\n' "${alias_sib2}" | grep -A1 'name: MECHANISM' | grep 'value:' \
     | head -1 | sed -E 's/.*value: "?([^"]*)"?.*/\1/')"

# Validation must not be bypassable by choosing the old spelling. Both schemas carry the same
# shape for exactly this reason, and the removed-value validators read the alias namespace.
alias_bad_rc=0
helm template test-pg "${CHART_DIR}" --set repmgr.agent.mechanism=bogus >/dev/null 2>&1 \
  || alias_bad_rc=$?
assert_gt "#291: a bogus mechanism is rejected under the repmgr.* spelling" "${alias_bad_rc}" 0
alias_bad2_rc=0
helm template test-pg "${CHART_DIR}" --set ha.agent.mechanism=bogus >/dev/null 2>&1 \
  || alias_bad2_rc=$?
assert_gt "#291: a bogus mechanism is rejected under the ha.* spelling" "${alias_bad2_rc}" 0

# The two schema shapes are generated from one source and must stay identical, or the alias
# window quietly becomes a validation hole for whichever spelling drifted.
for schema_chart in pg pgvector; do
  shape_same=$(python3 -c "
import json,copy,sys
d=json.load(open('${SCRIPT_DIR}/../../${schema_chart}/values.schema.json'))
a=copy.deepcopy(d['properties']['ha']); b=copy.deepcopy(d['properties']['repmgr'])
a.pop('description',None); b.pop('description',None)
print('same' if a==b else 'DRIFTED')")
  assert_eq "#291 ${schema_chart}: ha and repmgr schema shapes are identical" "same" "${shape_same}"
done

# The removed keys are removed, not aliased -- #286's validators must still fire on the
# spelling a 1.x values file actually uses.
alias_removed=$(helm template test-pg "${CHART_DIR}" --set repmgr.failoverMode=repmgrd 2>&1 || true)
assert_contains "#291: a removed key still fails under the repmgr.* spelling" \
  "${alias_removed}" "failoverMode"

# pgvector shares the templates but has its own values.yaml and schema, so the rename has to
# be asserted there independently -- it has no KinD coverage of its own.
pgv_alias=$(helm template test-pgv "${PGVECTOR_DIR}" --set repmgr.username=legacyuser 2>&1)
assert_contains "#291 pgvector: the repmgr.* alias reaches the render" "${pgv_alias}" 'legacyuser'
pgv_alias_new=$(helm template test-pgv "${PGVECTOR_DIR}" --set ha.username=newuser 2>&1)
assert_contains "#291 pgvector: ha.* reaches the render" "${pgv_alias_new}" 'newuser'

# #291 review: the removed-key guards must fire under BOTH spellings. Reading only the alias
# namespace made them skippable by taking the very rename NOTES.txt recommends -- a 1.x file
# with `failoverMode: repmgrd` renamed to `ha:` rendered clean and deployed an agent cluster
# to an operator who believed repmgrd was running, into the immutable podManagementPolicy trap.
for removed_spelling in repmgr ha; do
  for removed_key in failoverMode=repmgrd serviceUpdater.enabled=true monitoringHistoryDays=7 \
    splitBrainDetection.action=log; do
    rm_rc=0
    helm template test-pg "${CHART_DIR}" --set "${removed_spelling}.${removed_key}" >/dev/null 2>&1 \
      || rm_rc=$?
    assert_gt "#291: ${removed_spelling}.${removed_key%%=*} is still rejected" "${rm_rc}" 0
  done
done

# ...and `failoverMode: agent` too, which has its own gentler message and is the spelling a
# 1.x file on the default would carry.
fm_agent=$(helm template test-pg "${CHART_DIR}" --set ha.failoverMode=agent 2>&1 || true)
assert_contains "#291: ha.failoverMode=agent is rejected with the delete-the-key message" \
  "${fm_agent}" "no longer means anything"

# Templates that read .Values.ha transitively must normalize themselves rather than relying on
# statefulset.yaml having sorted earlier and mutated .Values -- helm-unittest renders per file,
# so an alias-driven assertion on one of these would otherwise pass vacuously (#291 review).
for lone_tpl in networkpolicy service-headless databases-roles-job; do
  norm_hits=$(grep -c 'pg.normalizeValues' "${CHART_DIR}/templates/${lone_tpl}.yaml" || true)
  assert_gt "#291: templates/${lone_tpl}.yaml normalizes before reading .Values.ha" \
    "${norm_hits}" 0
done

# The behavioural half of the same point: rendered ALONE, the alias still decides.
# `|| true`: with HA off this template renders nothing and helm exits non-zero ("could not
# find template"), which under set -e would kill the suite. Absence IS the expected result.
lone_off=$(helm template test-pg "${CHART_DIR}" \
  --show-only templates/service-headless.yaml --set repmgr.enabled=false 2>&1 || true)
assert_not_contains "#291: a lone-rendered template honours the repmgr.* alias" \
  "${lone_off}" "agent-metrics"
lone_on=$(helm template test-pg "${CHART_DIR}" --show-only templates/service-headless.yaml 2>&1)
assert_contains "#291: ...and still renders the agent port by default" "${lone_on}" "agent-metrics"

# The chart's own example overlays must not trip the deprecation notice they exist to precede.
#
# Asserted on the FILE, not on a render: NOTES.txt is not part of `helm template` output at
# all (only `helm install --dry-run` renders it), so an assert_not_contains "DEPRECATED VALUES"
# against a render would pass no matter what the overlay contained. That vacuous form was
# written here first and caught by checking it against a values file known to be deprecated.
# The notice's own logic is covered by pg.usesDeprecatedRepmgrValues; what this guards is that
# a chart-shipped example does not use the deprecated spelling.
for overlay_chart in "${CHART_DIR}" "${PGVECTOR_DIR}"; do
  overlay_file="${overlay_chart}/values-cloud.yaml"
  assert_eq "#291: $(basename "${overlay_chart}")/values-cloud.yaml has no repmgr: block" "0" \
    "$(grep -c '^repmgr:' "${overlay_file}" || true)"
  # ...and it must still be a values file the chart actually accepts.
  overlay_rc=0
  helm template test-o "${overlay_chart}" -f "${overlay_file}" >/dev/null 2>&1 || overlay_rc=$?
  assert_eq "#291: $(basename "${overlay_chart}")/values-cloud.yaml still renders" "0" "${overlay_rc}"
done

# #291 review: the alias beats Helm's OWN precedence, including --set. That is deliberate (the
# `ha:` side of the merge holds chart defaults, so preferring it would let a default beat an
# operator value), it is counter-intuitive enough that README/NOTES/values.yaml all call it out,
# and it cannot be guarded at render time -- Helm gives templates no provenance, so a chart-side
# `fail` would fire on every legitimate alias use or none. Pin the behaviour instead: if the
# merge direction is ever flipped, this fails rather than silently changing what a released
# values file resolves to.
# mktemp + trap, not a repo-root scratch dir: this suite runs under `set -euo pipefail`, and
# any unexpected non-zero between here and the cleanup would leave an untracked directory in
# the working tree -- the exact `git add -A` hazard .git/info/exclude exists to document.
# One EXIT trap for every scratch dir this suite makes: a second `trap ... EXIT` REPLACES the
# first rather than adding to it, so per-block traps would silently leak all but the last.
TMP_SCRATCH=()
cleanup_scratch() { [ ${#TMP_SCRATCH[@]} -gt 0 ] && rm -rf "${TMP_SCRATCH[@]}"; return 0; }
trap cleanup_scratch EXIT
prec_dir="$(mktemp -d)"; TMP_SCRATCH+=("${prec_dir}")
printf 'repmgr:\n  agent:\n    leaseDuration: 15s\n' > "${prec_dir}/legacy.yaml"
printf 'ha:\n  agent:\n    leaseDuration: 30s\n' > "${prec_dir}/canonical.yaml"
lease_of() { printf '%s\n' "$1" | grep -A1 'name: LEASE_DURATION' | grep 'value:' | head -1 | sed -E 's/.*value: "?([^"]*)"?.*/\1/'; }

prec_set=$(helm template test-pg "${CHART_DIR}" -f "${prec_dir}/legacy.yaml" \
  --set ha.agent.leaseDuration=30s 2>&1)
assert_eq "#291: --set ha.* loses to a repmgr.* value from -f (documented, not a bug)" "15s" \
  "$(lease_of "${prec_set}")"

# ...and order-independent, in both directions, so the docs' "order does not matter" holds.
prec_ab=$(helm template test-pg "${CHART_DIR}" -f "${prec_dir}/legacy.yaml" -f "${prec_dir}/canonical.yaml" 2>&1)
assert_eq "#291: repmgr.* wins with the canonical file last" "15s" "$(lease_of "${prec_ab}")"
prec_ba=$(helm template test-pg "${CHART_DIR}" -f "${prec_dir}/canonical.yaml" -f "${prec_dir}/legacy.yaml" 2>&1)
assert_eq "#291: repmgr.* wins with the canonical file first" "15s" "$(lease_of "${prec_ba}")"

# The canonical spelling alone must of course still land -- otherwise the assertions above
# would pass on a chart that ignored ha.* entirely.
prec_only=$(helm template test-pg "${CHART_DIR}" -f "${prec_dir}/canonical.yaml" 2>&1)
assert_eq "#291: ha.* alone lands (guards the three assertions above against vacuity)" "30s" \
  "$(lease_of "${prec_only}")"

# The docs must actually state the rule, in every place an operator could reasonably look.
assert_contains "#291: the README documents the cross-source precedence" \
  "$(cat "${SCRIPT_DIR}/../README.md")" "wins over"
assert_contains "#291: NOTES.txt warns about it where an affected operator sees it" \
  "$(cat "${CHART_DIR}/templates/NOTES.txt")" "even over a --set"
for prec_chart in pg pgvector; do
  assert_contains "#291 ${prec_chart}: values.yaml warns about it too" \
    "$(cat "${SCRIPT_DIR}/../../${prec_chart}/values.yaml")" "MOVE"
done

# #291 review: the lease triple is cross-validated by client-go, and nothing checked it at
# render time -- so an alias mixture could produce leaseDuration=15s renewDeadline=20s from two
# values files that are each individually fine, render clean, and CrashLoopBackOff every pod.
lease_dir="$(mktemp -d)"; TMP_SCRATCH+=("${lease_dir}")
printf 'repmgr:\n  agent:\n    leaseDuration: 15s\n' > "${lease_dir}/legacy.yaml"

# The chart's own cloud overlay was the most reachable instance of the trap.
lease_mix=$(helm template test-pg "${CHART_DIR}" \
  -f "${lease_dir}/legacy.yaml" -f "${CHART_DIR}/values-cloud.yaml" 2>&1 || true)
assert_contains "#291: an alias-mixed lease triple fails the render" \
  "${lease_mix}" "leaseDuration > renewDeadline > retryPeriod"
assert_contains "#291: ...and the message names the offending values" "${lease_mix}" "leaseDuration=15s"
assert_contains "#291: ...and points at the alias mixture as the cause" "${lease_mix}" "MIXTURE"

# Each source alone is valid -- which is the whole point: neither file is wrong.
lease_legacy_rc=0
helm template test-pg "${CHART_DIR}" -f "${lease_dir}/legacy.yaml" >/dev/null 2>&1 || lease_legacy_rc=$?
assert_eq "#291: the legacy file alone renders (the mixture is the defect, not the file)" "0" "${lease_legacy_rc}"
lease_cloud_rc=0
helm template test-pg "${CHART_DIR}" -f "${CHART_DIR}/values-cloud.yaml" >/dev/null 2>&1 || lease_cloud_rc=$?
assert_eq "#291: values-cloud.yaml alone renders" "0" "${lease_cloud_rc}"

# Direct violations, and the boundary: equal is not greater.
for bad_triple in "5s:10s:2s" "15s:20s:4s" "10s:10s:2s" "20s:5s:5s"; do
  IFS=: read -r bt_ld bt_rd bt_rp <<<"${bad_triple}"
  bt_rc=0
  helm template test-pg "${CHART_DIR}" --set "ha.agent.leaseDuration=${bt_ld}" \
    --set "ha.agent.renewDeadline=${bt_rd}" --set "ha.agent.retryPeriod=${bt_rp}" >/dev/null 2>&1 \
    || bt_rc=$?
  assert_gt "#291: lease triple ${bad_triple} is rejected" "${bt_rc}" 0
done

# ...and valid triples across units must still render, or the guard is just an outage.
for ok_triple in "15s:10s:2s" "30s:20s:4s" "1m:30s:5s" "1500ms:1000ms:200ms"; do
  IFS=: read -r ot_ld ot_rd ot_rp <<<"${ok_triple}"
  ot_rc=0
  helm template test-pg "${CHART_DIR}" --set "ha.agent.leaseDuration=${ot_ld}" \
    --set "ha.agent.renewDeadline=${ot_rd}" --set "ha.agent.retryPeriod=${ot_rp}" >/dev/null 2>&1 \
    || ot_rc=$?
  assert_eq "#291: lease triple ${ok_triple} renders" "0" "${ot_rc}"
done

# Compound and fractional durations are what time.ParseDuration accepts, so the parser handles
# them rather than skipping -- the first version of this block asserted a "skip" for 1.5h that
# never happened (the regex's optional fraction already matched it), so it was passing on the
# ordering result, not on the skip. Each of these is > the 10s renewDeadline default, so a
# correct parse renders and a mis-parse does not.
for compound in "2h45m" "1.5h" "1m30s" "90s"; do
  cp_rc=0
  helm template test-pg "${CHART_DIR}" --set "ha.agent.leaseDuration=${compound}" >/dev/null 2>&1 || cp_rc=$?
  assert_eq "#291: compound/fractional duration ${compound} parses and renders" "0" "${cp_rc}"
done

# A value that is NOT a Go duration must FAIL, not be skipped. Skipping was the original bug:
# time.ParseDuration rejects `15` and `20 s`, so config.Load fail-fasts and every pod
# CrashLoopBackOffs -- render clean, apply broken, the invariant-4 outcome the guard exists for.
for notdur in "15" "20 s" "bogus" "s"; do
  nd_out=$(helm template test-pg "${CHART_DIR}" --set "ha.agent.leaseDuration=${notdur}" 2>&1 || true)
  assert_contains "#291: a non-duration leaseDuration (${notdur}) is rejected" \
    "${nd_out}" "is not a Go duration"
done

# ...and the same check covers the other two keys, not just the first.
for nd_key in renewDeadline retryPeriod; do
  nd_out=$(helm template test-pg "${CHART_DIR}" --set "ha.agent.${nd_key}=7" 2>&1 || true)
  assert_contains "#291: a non-duration ${nd_key} is rejected too" "${nd_out}" "is not a Go duration"
done

# The etcd backend has a floor of its own (whole-second lease TTL), enforced in config.go and
# until now not at render time: a valid ORDERING below 5s rendered clean and refused to boot.
etcd_low=$(helm template test-pg "${CHART_DIR}" --set ha.agent.dcs.backend=etcd \
  --set etcd.enabled=true --set ha.agent.leaseDuration=3s --set ha.agent.renewDeadline=2s \
  --set ha.agent.retryPeriod=1s 2>&1 || true)
assert_contains "#291: etcd DCS below the 5s lease floor is rejected" \
  "${etcd_low}" "requires at least 5s"
etcd_ok_rc=0
helm template test-pg "${CHART_DIR}" --set ha.agent.dcs.backend=etcd --set etcd.enabled=true \
  >/dev/null 2>&1 || etcd_ok_rc=$?
assert_eq "#291: etcd DCS on the default 15s lease renders" "0" "${etcd_ok_rc}"
# #298 review: client-go's JitterFactor bound is NOT implied by the ordering rule.
# leaderelection requires renewDeadline > 1.2 x retryPeriod and config.Load enforces it, so
# 15s/12s/10s passed the ordering check, rendered clean, and then CrashLoopBackOffed every pod.
jitter_out=$(helm template test-pg "${CHART_DIR}" --set ha.agent.renewDeadline=12s \
  --set ha.agent.retryPeriod=10s 2>&1 || true)
assert_contains "#298: renewDeadline <= 1.2 x retryPeriod is rejected" \
  "${jitter_out}" "requires renewDeadline > 1.2 x retryPeriod"
assert_contains "#298: ...and the message names both offending values" "${jitter_out}" "12s"
# The boundary is exclusive: exactly 1.2x must fail, just above it must render.
jb_rc=0
helm template test-pg "${CHART_DIR}" --set ha.agent.renewDeadline=12s --set ha.agent.retryPeriod=10s \
  >/dev/null 2>&1 || jb_rc=$?
assert_gt "#298: exactly 1.2 x retryPeriod is rejected (the bound is exclusive)" "${jb_rc}" 0
jb_ok_rc=0
helm template test-pg "${CHART_DIR}" --set ha.agent.renewDeadline=12100ms --set ha.agent.retryPeriod=10s \
  >/dev/null 2>&1 || jb_ok_rc=$?
assert_eq "#298: just above 1.2 x retryPeriod renders" "0" "${jb_ok_rc}"
# A triple that breaks BOTH rules reports the ordering one -- the commoner mistake, and the
# precedence config.Load itself uses.
both_out=$(helm template test-pg "${CHART_DIR}" --set ha.agent.renewDeadline=1s \
  --set ha.agent.retryPeriod=10s 2>&1 || true)
assert_contains "#298: a triple breaking both rules reports the ordering rule" \
  "${both_out}" "must satisfy leaseDuration > renewDeadline > retryPeriod"

# #298 review: the whole lease-timing guard is HA-only. Standalone renders no agent -- no Lease,
# no leaderelection, no env carrying these -- so a leftover ha.agent.* timing configures nothing
# and must not block the install. A 1.x file switching to standalone while still carrying a bare
# int (inert and accepted on 1.x, which had no such validator) failed the render outright.
sa_lease_rc=0
helm template test-pg "${CHART_DIR}" --set ha.enabled=false --set postgresql.replicaCount=0 \
  --set repmgr.agent.leaseDuration=15 >/dev/null 2>&1 || sa_lease_rc=$?
assert_eq "#298: standalone ignores a non-duration leftover ha.agent.leaseDuration" "0" "${sa_lease_rc}"
sa_bad_rc=0
helm template test-pg "${CHART_DIR}" --set ha.enabled=false --set postgresql.replicaCount=0 \
  --set ha.agent.leaseDuration=5s --set ha.agent.renewDeadline=10s --set ha.agent.retryPeriod=2s \
  >/dev/null 2>&1 || sa_bad_rc=$?
assert_eq "#298: standalone ignores an out-of-order leftover lease triple" "0" "${sa_bad_rc}"
# #367: values.yaml is the only default for the five agent durations. A key removed with
# `--set ...=null` (Helm deletes it) fails the render in agent mode, naming the key, instead of
# rendering on a fallback written into the template; standalone still ignores them.
for _k in leaseDuration renewDeadline retryPeriod reconcileInterval saturationGrace; do
  _miss_out=$(helm template test-pg "${CHART_DIR}" --set "ha.agent.${_k}=null" 2>&1 || true)
  assert_contains "#367: agent mode with ha.agent.${_k}=null fails, naming the key" "${_miss_out}" "ha.agent.${_k} is missing"
  assert_not_contains "#367: ...not with a raw nil-pointer (${_k})" "${_miss_out}" "nil pointer evaluating"
  _miss_rc=0
  helm template test-pg "${CHART_DIR}" --set ha.enabled=false --set postgresql.replicaCount=0 \
    --set "ha.agent.${_k}=null" >/dev/null 2>&1 || _miss_rc=$?
  assert_eq "#367: standalone with ha.agent.${_k}=null still renders" "0" "${_miss_rc}"
done
# A nulled 1.x alias key survives coalescing as nil and is merged over ha.agent; it is absent too,
# not the non-duration "<nil>".
_alias_null_out=$(helm template test-pg "${CHART_DIR}" --set repmgr.agent.leaseDuration=null 2>&1 || true)
assert_contains "#367: repmgr.agent.leaseDuration=null fails as missing" "${_alias_null_out}" "ha.agent.leaseDuration is missing"
assert_not_contains "#367: ...not as the non-duration \"<nil>\"" "${_alias_null_out}" '"<nil>"'
# The #291 distinction holds: an explicit empty value is present, so it fails as a non-duration.
assert_contains "#367: an explicit empty leaseDuration still fails as not a Go duration" \
  "$(helm template test-pg "${CHART_DIR}" --set-string 'ha.agent.leaseDuration=' 2>&1 || true)" 'is "", which is not a Go duration'
# The 1.x alias still fills the key; the other four come from values.yaml.
alias_env=$(helm template test-pg "${CHART_DIR}" --set repmgr.agent.leaseDuration=20s --show-only templates/statefulset.yaml 2>&1)
assert_contains "#367: repmgr.agent.leaseDuration still reaches LEASE_DURATION" "$(grep -A1 'name: LEASE_DURATION$' <<< "${alias_env}")" 'value: "20s"'
assert_contains "#367: ...and SATURATION_GRACE comes from values.yaml" "$(grep -A1 'name: SATURATION_GRACE$' <<< "${alias_env}")" 'value: "2m"'
# No call site carries its own default any more.
assert_eq "#367: no pg.haAgentDuration call passes a default" "0" \
  "$(cat "${CHART_DIR}"/templates/*.yaml "${CHART_DIR}"/templates/*.tpl | grep -cE 'haAgentDuration" \(list [^)]*"[0-9][^"]*"\)' || true)"
# ...and the guard still fires in HA mode, which is the point of scoping rather than deleting.
ha_bad_rc=0
helm template test-pg "${CHART_DIR}" --set ha.agent.leaseDuration=5s >/dev/null 2>&1 || ha_bad_rc=$?
assert_gt "#298: the same triple is still rejected with ha.enabled=true" "${ha_bad_rc}" 0

# #298 review: a non-string tag must be REFUSED BY NAME before the etcd bootstrap-image
# comparison, not coerced into it. This guard renders from statefulset.yaml well ahead of any
# pg.image call, so while it built its two refs with `toString` the first (and only) thing an
# operator with an unquoted `ha.image.tag: 2.0` saw was the MISMATCH message printing
# `cagriekin/pg-ha:2` -- a coordinate no values file ever wrote -- telling them to copy it onto
# etcd.rbac.bootstrapImage. That is the wrong-remediation trap pg.validateHaImageGeneration
# exists to document: obey it and BOTH workloads end up pinned to a tag that was never theirs.
# --set-json, not --set: helm's strvals parser types an integer but leaves a float a string, so
# a plain --set would not reach the float path at all.
etcd_boot_float=$(helm template test-pg "${CHART_DIR}" --set etcd.enabled=true \
  --set-json 'ha={"enabled":true,"image":{"repository":"cagriekin/pg-ha","tag":2.0,"pullPolicy":"IfNotPresent","majorVersion":"18"}}' 2>&1 || true)
assert_contains "#298: a float ha.image.tag is refused by name, ahead of the mismatch compare" \
  "${etcd_boot_float}" "ha.image.tag is 2, a float64 and not a string"
assert_not_contains "#298: ...and no message ever shows a Go format verb" "${etcd_boot_float}" '%!s('
assert_not_contains "#298: ...and the mismatch message never fires against a coerced tag" \
  "${etcd_boot_float}" "must match ha.image"

# --- #298 review: a 1.x HA image pin cannot run chart 2.0.0 ---
# The repmgr-init container passes only PG_MAJOR; a 1.x image's `entrypoint.sh init` runs
# init-repmgr.sh, which hard-fails on the unset HEADLESS_SERVICE/REPMGR_PASSWORD, so every pod
# goes Init:CrashLoopBackOff after an upgrade helm accepted silently. ha.image keeps honouring
# the repmgr.* alias, so carrying a 1.x values file forward is exactly how this is reached.
legacy_img=$(helm template test-pg "${CHART_DIR}" --set repmgr.image.tag=trixie-5.5.0-33 2>&1 || true)
assert_contains "#298: a 1.x trixie-* HA image tag is rejected" "${legacy_img}" "is a 1.x image tag"
assert_contains "#298: ...the message names the offending tag" "${legacy_img}" "trixie-5.5.0-33"
assert_contains "#298: ...and names the 2.x pin to use instead" "${legacy_img}" "cagriekin/pg-ha"
# Under the canonical ha.* spelling too.
legacy_img_ha=$(helm template test-pg "${CHART_DIR}" --set ha.image.tag=trixie-5.5.0-34 2>&1 || true)
assert_contains "#298: rejected under the ha.image spelling as well" "${legacy_img_ha}" "is a 1.x image tag"
# The current scheme renders, and so does any tag that is merely unfamiliar -- the guard is
# narrow on purpose (a private mirror's tags are not second-guessed).
for good_tag in "2.6.0-pg18" "internal-build-42"; do
  gt_rc=0
  helm template test-pg "${CHART_DIR}" --set ha.image.tag="${good_tag}" \
    --set etcd.rbac.bootstrapImage.tag="${good_tag}" >/dev/null 2>&1 || gt_rc=$?
  assert_eq "#298: HA image tag ${good_tag} renders" "0" "${gt_rc}"
done
# The REPOSITORY half of the same pin (#298 review). The commonest half-carried values file
# sets only the repository -- `repmgr.image: {repository: cagriekin/repmgr, pullPolicy: Always}`
# from an air-gapped mirror setup, or any 1.x file that never pinned a tag -- and the tag then
# stays at the 2.0.0 default. That rendered CLEAN as cagriekin/repmgr:2.0.0-pg18, a coordinate
# that has never existed (the 1.x registry is frozen at its last trixie- tag), so every pod went
# ImagePullBackOff after an upgrade helm accepted.
legacy_repo=$(helm template test-pg "${CHART_DIR}" --set repmgr.image.repository=cagriekin/repmgr 2>&1 || true)
assert_contains "#298: a 1.x ha.image.repository is rejected" "${legacy_repo}" "is the 1.x image"
assert_contains "#298: ...the message names the offending repository" "${legacy_repo}" "cagriekin/repmgr"
assert_contains "#298: ...and names the 2.x repository to use instead" "${legacy_repo}" "cagriekin/pg-ha"
# Matched on the last path segment, so a private mirror of the 1.x image is caught too.
legacy_repo_mirror=$(helm template test-pg "${CHART_DIR}" --set ha.image.repository=registry.internal/mirrors/repmgr 2>&1 || true)
assert_contains "#298: a mirrored 1.x repository is rejected too" "${legacy_repo_mirror}" "is the 1.x image"
# ...and the guard is narrow: a 2.x repository, mirrored or not, renders.
for good_repo in "cagriekin/pg-ha" "registry.internal/mirrors/pg-ha" "registry.internal/repmgr-ha"; do
  gr_rc=0
  helm template test-pg "${CHART_DIR}" --set ha.image.repository="${good_repo}" \
    --set etcd.rbac.bootstrapImage.repository="${good_repo}" >/dev/null 2>&1 || gr_rc=$?
  assert_eq "#298: HA image repository ${good_repo} renders" "0" "${gr_rc}"
done

# Standalone uses the stock postgres image and never runs repmgr-init, so the guard must skip.
sa_img_rc=0
helm template test-pg "${CHART_DIR}" --set ha.enabled=false --set postgresql.replicaCount=0 \
  --set ha.image.tag=trixie-5.5.0-33 >/dev/null 2>&1 || sa_img_rc=$?
assert_eq "#298: standalone ignores a stale ha.image.tag" "0" "${sa_img_rc}"

# ...and the floor is etcd-only -- it must not fire on the kubernetes backend.
k8s_low_rc=0
helm template test-pg "${CHART_DIR}" --set ha.agent.leaseDuration=3s \
  --set ha.agent.renewDeadline=2s --set ha.agent.retryPeriod=1s >/dev/null 2>&1 || k8s_low_rc=$?
assert_eq "#291: a sub-5s lease is fine on the kubernetes backend" "0" "${k8s_low_rc}"

# pgvector shares the templates but has its own values-cloud.yaml, so assert the reach there too.
pgv_lease=$(helm template test-pgv "${PGVECTOR_DIR}" \
  -f "${lease_dir}/legacy.yaml" -f "${PGVECTOR_DIR}/values-cloud.yaml" 2>&1 || true)
assert_contains "#291 pgvector: the same alias-mixed triple fails" \
  "${pgv_lease}" "leaseDuration > renewDeadline > retryPeriod"

# #291 review round 5: the duration guard diverged from time.ParseDuration in BOTH directions,
# and each direction is its own bug -- too permissive means the render-clean/CrashLoopBackOff
# outcome the guard exists to stop happens anyway; too strict turns a working 1.x value into a
# hard failure on upgrade. These cases were checked against real time.ParseDuration output.

# Valid Go durations the guard must ACCEPT (paired with a valid ordering so only the shape
# check is under test). ".5s"/"5.s" omit a side of the decimal point, "+15s" carries Go's
# optional sign, and both µ spellings (U+00B5, U+03BC) are units Go takes.
while IFS='|' read -r dg_ld dg_rd dg_rp dg_why; do
  [ -n "${dg_ld}" ] || continue
  dg_rc=0
  helm template test-pg "${CHART_DIR}" --set-string "ha.agent.leaseDuration=${dg_ld}" \
    --set-string "ha.agent.renewDeadline=${dg_rd}" --set-string "ha.agent.retryPeriod=${dg_rp}" \
    >/dev/null 2>&1 || dg_rc=$?
  assert_eq "#291: ${dg_why} (${dg_ld}/${dg_rd}/${dg_rp}) renders" "0" "${dg_rc}"
done <<'DURATIONS_OK'
5.s|2.s|1.s|a trailing decimal point
.5s|.2s|.1s|a leading decimal point
+15s|+10s|+2s|Go's optional leading sign
1m30s|60s|2s|a compound duration
15µs|10µs|2µs|microseconds spelled U+00B5
15μs|10μs|2μs|microseconds spelled U+03BC
DURATIONS_OK

# Values time.ParseDuration REJECTS. Each renders cleanly and then refuses the agent's boot, so
# each must fail the render instead. "15S"/"1M30S" are the case-sensitivity hole (a `lower` in
# the parser would accept them); "" is the default-substitution hole (`| default "15s"`
# validates the default while the StatefulSet emits the empty string).
for dg_key in leaseDuration renewDeadline retryPeriod reconcileInterval; do
  while IFS= read -r dg_bad; do
    [ -n "${dg_bad}" ] || continue
    dg_out=$(helm template test-pg "${CHART_DIR}" --set-string "ha.agent.${dg_key}=${dg_bad}" 2>&1 || true)
    assert_contains "#291: ha.agent.${dg_key}=${dg_bad} is rejected as a non-duration" \
      "${dg_out}" "is not a Go duration"
  done <<'DURATIONS_BAD'
15S
1M30S
15
20 s
bogus
DURATIONS_BAD
done

# The empty string needs its own case: --set-string with an empty value, checked per key.
for dg_key in leaseDuration renewDeadline retryPeriod reconcileInterval; do
  dg_empty=$(helm template test-pg "${CHART_DIR}" --set-string "ha.agent.${dg_key}=" 2>&1 || true)
  assert_contains "#291: an explicitly empty ha.agent.${dg_key} is rejected" \
    "${dg_empty}" "is not a Go duration"
done

# reconcileInterval is not part of the ordering comparison, but config.Load parses it with the
# same helper -- so a VALID value must still render, or the loop above would be passing for the
# wrong reason.
dg_ri_rc=0
helm template test-pg "${CHART_DIR}" --set-string "ha.agent.reconcileInterval=7s" >/dev/null 2>&1 \
  || dg_ri_rc=$?
assert_eq "#291: a valid reconcileInterval renders (guards the loop above)" "0" "${dg_ri_rc}"

# #291 review round 5: the bundled etcd's RBAC-bootstrap Job runs the agent binary, so its
# image must track ha.image. values.yaml pinned both halves but nothing enforced it, so the
# next image bump would silently reintroduce the drift.
etcd_boot_args=(--set etcd.enabled=true --set ha.agent.dcs.backend=etcd)
etcd_drift=$(helm template test-pg "${CHART_DIR}" "${etcd_boot_args[@]}" \
  --set ha.image.tag=2.1.1-pg18 2>&1 || true)
assert_contains "#291: an etcd bootstrapImage that drifts from ha.image fails the render" \
  "${etcd_drift}" "must match ha.image"
etcd_lock_rc=0
helm template test-pg "${CHART_DIR}" "${etcd_boot_args[@]}" \
  --set ha.image.repository=cagriekin/pg-ha --set ha.image.tag=2.6.0-pg18 \
  --set etcd.rbac.bootstrapImage.repository=cagriekin/pg-ha \
  --set etcd.rbac.bootstrapImage.tag=2.6.0-pg18 >/dev/null 2>&1 || etcd_lock_rc=$?
assert_eq "#291: moving both halves together renders" "0" "${etcd_lock_rc}"
# ...and exactly one image reaches the manifests in that case.
etcd_lock_imgs=$(helm template test-pg "${CHART_DIR}" "${etcd_boot_args[@]}" \
  --set ha.image.repository=cagriekin/pg-ha --set ha.image.tag=2.6.0-pg18 \
  --set etcd.rbac.bootstrapImage.repository=cagriekin/pg-ha \
  --set etcd.rbac.bootstrapImage.tag=2.6.0-pg18 2>/dev/null \
  | grep -oE 'cagriekin/[^"[:space:]]*' | sort -u | wc -l)
assert_eq "#291: the lockstep render uses exactly one cagriekin image" "1" "${etcd_lock_imgs}"
# The default (bundled etcd, untouched pins) must be in lockstep already.
etcd_def_rc=0
helm template test-pg "${CHART_DIR}" "${etcd_boot_args[@]}" >/dev/null 2>&1 || etcd_def_rc=$?
assert_eq "#291: the shipped etcd pins are already in lockstep" "0" "${etcd_def_rc}"
# With an EXTERNAL etcd the Job never renders, so a stale pin there is inert, not an error.
etcd_ext_rc=0
helm template test-pg "${CHART_DIR}" --set ha.agent.dcs.backend=etcd \
  --set 'ha.agent.dcs.etcd.endpoints[0]=e:2379' --set ha.image.tag=2.6.0-pg18 >/dev/null 2>&1 \
  || etcd_ext_rc=$?
assert_eq "#291: an external etcd does not enforce the bootstrapImage lockstep" "0" "${etcd_ext_rc}"
# The DIGEST is part of the reference (#298 review). Both image dicts carry one and both are
# rendered (pg.haImage, and etcd/templates/rbac-bootstrap-job.yaml's own `{{ with .digest }}`),
# so a guard comparing repository:tag alone let the exact supply-chain pin the digest exists for
# through: ha.image.digest set with the bootstrap image's left empty renders CLEAN while the
# database pods run the pinned build and the Job runs whatever the mutable tag resolves to.
etcd_dig_one_rc=0
helm template test-pg "${CHART_DIR}" "${etcd_boot_args[@]}" \
  --set ha.image.digest=sha256:aaa >/dev/null 2>&1 || etcd_dig_one_rc=$?
assert_eq "#298: ha.image.digest without a matching bootstrapImage.digest fails the render" "1" \
  "${etcd_dig_one_rc}"
etcd_dig_rev_rc=0
helm template test-pg "${CHART_DIR}" "${etcd_boot_args[@]}" \
  --set etcd.rbac.bootstrapImage.digest=sha256:bbb >/dev/null 2>&1 || etcd_dig_rev_rc=$?
assert_eq "#298: a bootstrapImage.digest without a matching ha.image.digest fails the render" "1" \
  "${etcd_dig_rev_rc}"
etcd_dig_diff_rc=0
helm template test-pg "${CHART_DIR}" "${etcd_boot_args[@]}" \
  --set ha.image.digest=sha256:aaa --set etcd.rbac.bootstrapImage.digest=sha256:bbb \
  >/dev/null 2>&1 || etcd_dig_diff_rc=$?
assert_eq "#298: two DIFFERENT digests fail the render" "1" "${etcd_dig_diff_rc}"
etcd_dig_lock_rc=0
helm template test-pg "${CHART_DIR}" "${etcd_boot_args[@]}" \
  --set ha.image.digest=sha256:aaa --set etcd.rbac.bootstrapImage.digest=sha256:aaa \
  >/dev/null 2>&1 || etcd_dig_lock_rc=$?
assert_eq "#298: matching digests on both halves render" "0" "${etcd_dig_lock_rc}"

# #298 review: the three chart-managed role names must be distinct. Every collision here is
# silent at render and destructive at runtime -- a replication role holding the superuser's
# password (pod Running/NotReady with no path out but deleting the PVC), or the monitoring
# hook Job's unconditional `ALTER ROLE ... PASSWORD` overwriting a working credential minutes
# after a successful install.
role_ha_eq_rc=0
helm template test-pg "${CHART_DIR}" --set ha.username=myuser --set postgresql.username=myuser \
  >/dev/null 2>&1 || role_ha_eq_rc=$?
assert_eq "#298: ha.username equal to postgresql.username fails the render" "1" "${role_ha_eq_rc}"
role_ha_eq_msg=$(helm template test-pg "${CHART_DIR}" --set ha.username=myuser \
  --set postgresql.username=myuser 2>&1 || true)
# Arguments in (haystack, needle) order (#298 review fix): they were swapped, and grep with the
# multi-line helm output as the PATTERN matched everything via its empty line -- the assertion
# could never fail, whatever the message said.
assert_contains "#298: the collision message names the offending value" "${role_ha_eq_msg}" "both .myuser."
role_ha_pg_rc=0
helm template test-pg "${CHART_DIR}" --set postgresql.username=admin --set ha.username=postgres \
  >/dev/null 2>&1 || role_ha_pg_rc=$?
assert_eq "#298: ha.username=postgres fails even when the superuser is renamed" "1" "${role_ha_pg_rc}"
role_mon_pg_rc=0
helm template test-pg "${CHART_DIR}" --set prometheusExporter.enabled=true \
  --set prometheusExporter.monitoringUser.username=postgres >/dev/null 2>&1 || role_mon_pg_rc=$?
assert_eq "#298: a monitoring role named like the superuser fails the render" "1" "${role_mon_pg_rc}"
role_mon_ha_rc=0
helm template test-pg "${CHART_DIR}" --set prometheusExporter.enabled=true \
  --set prometheusExporter.monitoringUser.username=repmgr >/dev/null 2>&1 || role_mon_ha_rc=$?
assert_eq "#298: a monitoring role named like the replication role fails the render" "1" "${role_mon_ha_rc}"
role_ok_rc=0
helm template test-pg "${CHART_DIR}" --set prometheusExporter.enabled=true >/dev/null 2>&1 || role_ok_rc=$?
assert_eq "#298: the default three role names render cleanly" "0" "${role_ok_rc}"
role_mon_off_rc=0
helm template test-pg "${CHART_DIR}" --set prometheusExporter.enabled=true \
  --set prometheusExporter.monitoringUser.enabled=false \
  --set prometheusExporter.monitoringUser.username=postgres >/dev/null 2>&1 || role_mon_off_rc=$?
assert_eq "#298: no collision when the monitoring Job is disabled (it never ALTERs)" "0" "${role_mon_off_rc}"

# #298 review: validate what statefulset.yaml EMITS, not the default. REPMGR_USER/REPMGR_DB
# carry the raw values, so an explicitly empty ha.username rendered clean (the defaulted
# comparison saw "repmgr") and then config.Load refused the empty env on every pod at once.
role_ha_empty_rc=0
helm template test-pg "${CHART_DIR}" --set ha.username= >/dev/null 2>&1 || role_ha_empty_rc=$?
assert_eq "#298: an explicitly empty ha.username fails the render (it is emitted raw)" "1" "${role_ha_empty_rc}"
role_ha_empty_msg=$(helm template test-pg "${CHART_DIR}" --set ha.username= 2>&1 || true)
assert_contains "#298: the empty-ha.username message names REPMGR_USER" "${role_ha_empty_msg}" "REPMGR_USER"
role_db_empty_rc=0
helm template test-pg "${CHART_DIR}" --set ha.database= >/dev/null 2>&1 || role_db_empty_rc=$?
assert_eq "#298: an explicitly empty ha.database fails the render (it is emitted raw)" "1" "${role_db_empty_rc}"

# #298 review: the ha.* role checks are HA-mode only, like pg.validateLeaseTimings. Standalone
# renders no REPMGR_* env and creates no replication role, so a 1.x standalone release with
# postgresql.username=repmgr rendered fine and must not become a 2.0.0 upgrade blocker.
role_standalone_rc=0
helm template test-pg "${CHART_DIR}" --set ha.enabled=false --set postgresql.replicaCount=0 \
  --set postgresql.username=repmgr >/dev/null 2>&1 || role_standalone_rc=$?
assert_eq "#298: standalone with postgresql.username=repmgr renders (no replication role exists)" "0" "${role_standalone_rc}"
role_standalone_mon_rc=0
helm template test-pg "${CHART_DIR}" --set ha.enabled=false --set postgresql.replicaCount=0 \
  --set prometheusExporter.enabled=true \
  --set prometheusExporter.monitoringUser.username=repmgr >/dev/null 2>&1 || role_standalone_mon_rc=$?
assert_eq "#298: standalone monitoring role named repmgr renders (nothing to collide with)" "0" "${role_standalone_mon_rc}"

# ==========================================================================================
# #292: the in-place repmgr -> native migration suite. It is the ONLY suite that starts from a
# released chart and a released image, so the things that would silently un-wire it -- or turn
# its "install a 1.x cluster" phase into something that is not a 1.x cluster -- are asserted
# here, where they cost a second, rather than discovered by a 30-minute KinD leg passing
# vacuously.
# ==========================================================================================
mig_suite="${SCRIPT_DIR}/test-migrate-native.sh"
mig_fixture="${SCRIPT_DIR}/values-migrate-native.yaml"
assert_eq "#292: the migration suite exists and is executable" "yes" \
  "$([ -x "${mig_suite}" ] && echo yes || echo no)"
assert_eq "#292: it is wired into the chart Makefile" "1" \
  "$(grep -c '^test-migrate-native:' "${CHART_DIR}/Makefile" || true)"
assert_eq "#292: it is wired into the CI suite matrix" "1" \
  "$(grep -c '^          - migrate-native$' "${SCRIPT_DIR}/../../.github/workflows/pg-test.yaml" || true)"

mig_src="$(cat "${mig_suite}")"

# The "from" image must be an OLDER RELEASED tag: it has to CONTAIN repmgr (the #290 image does
# not), so if it ever equals the tag the chart pins -- which is the tag CI builds and loads into
# KinD -- phase 1 would run the repmgr-free image and the suite would prove nothing.
#
# Compared on the BASE, with any -pgNN suffix stripped from both sides: set-pg-major.sh
# normalizes the keep-marked pin to <base>-pg<major>, so a raw string compare would differ by
# the suffix alone and pass even when the bases had converged. An earlier version of this
# assertion did exactly that -- it extracted "-trixie-5.5.0-33" (a stray leading dash from
# `sed 's/.*://'` on the `:-` expansion) and compared it to "trixie-5.5.0-33", which is never
# equal, so it passed on a tree where the from-image HAD been dragged onto the chart's tag.
mig_from=$(printf '%s\n' "${mig_src}" | grep -oE 'FROM_IMAGE_BASE:-[^}]+' | head -1 | sed 's/^FROM_IMAGE_BASE:-//')
mig_from_base="${mig_from%-pg[0-9]*}"
mig_chart_tag=$(awk '/^(repmgr|ha):/{r=1} r&&/^    tag:/{gsub(/"/,"",$2); print $2; exit}' "${CHART_DIR}/values.yaml")
mig_chart_base="${mig_chart_tag%-pg[0-9]*}"
# Explicit non-empty checks, NOT assert_not_eq "" ...: the helper rejects an empty operand by
# design (#279's anti-vacuity guard), so that form always fails regardless of the value.
assert_eq "#292: the from-image base is resolvable" "yes" \
  "$([ -n "${mig_from_base}" ] && echo yes || echo no)"
assert_eq "#292: the chart's own image tag is resolvable" "yes" \
  "$([ -n "${mig_chart_base}" ] && echo yes || echo no)"
assert_eq "#292: the from-image differs from the chart's own pin (else phase 1 is not 1.x)" \
  "differ" "$([ "${mig_from_base}" = "${mig_chart_base}" ] && echo same || echo differ)"

# ...and the keep mark is what stops set-pg-major.sh dragging it forward, so it has to be on the
# line that carries the literal -- not on a line that merely derives from it.
assert_eq "#292: the keep mark is on the from-image literal's own line" "1" \
  "$(grep -c 'FROM_IMAGE_BASE:-.*set-pg-major: keep' "${mig_suite}" || true)"

# The fixture is handed to BOTH the released 1.x chart and this one, so it must use the
# deprecated spelling: 1.x has never heard of `ha:`. That also makes the suite the only live
# proof that #291's alias survives a chart UPGRADE, not just a fresh install.
assert_eq "#292: the fixture uses the repmgr: spelling both charts accept" "1" \
  "$(grep -c '^repmgr:' "${mig_fixture}" || true)"
assert_eq "#292: ...and no ha: block, which the 1.x chart would reject" "0" \
  "$(grep -c '^ha:' "${mig_fixture}" || true)"
# No image pin in the fixture: it would fall under set-pg-major.sh's tag rewrite (fixtures are
# not keep-marked) and be dragged to the chart's tag, destroying the from-image premise.
assert_eq "#292: the fixture pins no HA image" "0" \
  "$(grep -c 'cagriekin/' "${mig_fixture}" || true)"
# Persistence is load-bearing: the repmgr state being migrated lives in PGDATA, so an emptyDir
# would make every no-re-clone assertion vacuous.
#
# Scoped to the persistence BLOCK, not a whole-file grep. The first version of this assertion
# searched the file for "enabled: true", which four unrelated keys also satisfy
# (repmgr.enabled, both probes, service) -- so flipping persistence.enabled to false, the exact
# change it exists to catch, still passed (#292 review).
mig_persist=$(awk '/^  persistence:/{f=1;next} f&&/^  [a-zA-Z]/{f=0} f' "${mig_fixture}" \
  | grep -E '^\s+enabled:' | head -1 | awk '{print $2}')
assert_eq "#292: the fixture enables persistence" "true" "${mig_persist}"
mig_fx_rc=0
helm template test-mig "${CHART_DIR}" -f "${mig_fixture}" >/dev/null 2>&1 || mig_fx_rc=$?
assert_eq "#292: the fixture renders against the current chart" "0" "${mig_fx_rc}"

# The suite proves the migration works; the runbook is the only thing that tells an operator how
# to verify it and how to get back. Both halves have to exist.
mig_readme="$(cat "${CHART_DIR}/README.md")"
for mig_need in "Migrating a live repmgr cluster to native" \
                "Cleaning up the repmgr catalog" \
                "DROP EXTENSION IF EXISTS repmgr" \
                "pg-ha/pause" \
                "Rolling back" \
                "force-conflicts" \
                "pg_last_wal_receive_lsn"; do
  assert_contains "#292: the runbook covers '${mig_need}'" "${mig_readme}" "${mig_need}"
done
# The rollback section must not resurrect the ALTER SYSTEM step: it was verified unnecessary
# (a migrated cluster rolled back to 1.17.0 with the preload absent came up healthy, repmgr CLI
# included) and it would not have persisted anyway, since the agent rewrites postgresql.auto.conf
# on every boot (#292 review).
assert_not_contains "#292: the runbook does not tell anyone to ALTER SYSTEM the preload back" \
  "$(awk '/^#### Rolling back/,/^#### Cleaning up/' "${CHART_DIR}/README.md")" \
  "ALTER SYSTEM SET shared_preload_libraries"
# ...and it must warn off --force / --force-replace, which Helm rejects alongside server-side apply.
assert_contains "#292: the runbook warns off --force-replace" \
  "$(cat "${CHART_DIR}/README.md")" "force-replace"
# It must NOT tell anyone to drop the role or database: the agent authenticates as that role and
# primary_conninfo carries dbname=repmgr, so either drop breaks a working cluster.
assert_contains "#292: the runbook warns off dropping the role/database" \
  "${mig_readme}" "both are live dependencies of the agent"
# The pause control is on the marker ConfigMap, not a pod -- an earlier draft of the runbook said
# `kubectl annotate pod`, which silently does nothing.
assert_contains "#292: the runbook pauses via the marker ConfigMap" \
  "${mig_readme}" "annotate configmap"
# And the .diverged directory is a SIBLING of PGDATA (native.go names it <datadir>.diverged.<ts>),
# so a check globbing inside PGDATA's parent for a dotfile would assert 0 forever.
assert_contains "#292: the runbook looks for the diverged dir at the right path" \
  "${mig_readme}" "pgdata.diverged."
assert_contains "#292: the suite looks for the diverged dir at the right path" \
  "${mig_src}" '${PGDATA_DIR}.diverged.'


# ---------------------------------------------------------------------------------------------
# #386: standbyResources -- the template carries the standby size, the agent resizes in place.
# ---------------------------------------------------------------------------------------------
sr_args=(-f "${SCRIPT_DIR}/values-pgbackrest.yaml" --kube-version 1.35.0 --set postgresql.replicaCount=2)
sr_pg=(--set postgresql.standbyResources.requests.cpu=50m --set postgresql.standbyResources.requests.memory=256Mi
       --set postgresql.standbyResources.limits.cpu=500m --set postgresql.standbyResources.limits.memory=512Mi)
sr_br=(--set pgbackrest.standbyResources.requests.cpu=10m --set pgbackrest.standbyResources.requests.memory=32Mi
       --set pgbackrest.standbyResources.limits.cpu=100m --set pgbackrest.standbyResources.limits.memory=64Mi)
sr_ctr() { # sr_ctr <render> <container> -> that container's block of the StatefulSet
  awk -v c="$2" '/^kind: StatefulSet/{s=1} s && /^      containers:/{k=1} k && $0 ~ "^        - name: "c"$"{p=1; print; next} p && /^        - name: /{exit} p{print}' <<< "$1"
}

# Off (the default): nothing of the feature in the render.
sr_off=$(helm template test-pg "${CHART_DIR}" "${sr_args[@]}" 2>&1)
assert_not_contains "#386: off by default: no PG_HA_RESIZE" "${sr_off}" "PG_HA_RESIZE"
assert_not_contains "#386: off by default: no resizePolicy" "${sr_off}" "resizePolicy"
assert_not_contains "#386: off by default: no pods/resize grant" "${sr_off}" "pods/resize"

# On, both containers.
sr_on=$(helm template test-pg "${CHART_DIR}" "${sr_args[@]}" "${sr_pg[@]}" "${sr_br[@]}" 2>&1)
sr_on_pg=$(sr_ctr "${sr_on}" postgresql)
sr_on_br=$(sr_ctr "${sr_on}" pgbackrest)
assert_contains "#386: the postgresql container carries the standby memory limit" "${sr_on_pg}" "memory: 512Mi"
assert_not_contains "#386: ...not the primary's" "${sr_on_pg}" "memory: 1Gi"
assert_contains "#386: the pgbackrest container carries the standby memory limit" "${sr_on_br}" "memory: 64Mi"
assert_contains "#386: postgresql gets resizePolicy NotRequired" "${sr_on_pg}" "restartPolicy: NotRequired"
assert_contains "#386: pgbackrest gets resizePolicy NotRequired" "${sr_on_br}" "restartPolicy: NotRequired"
sr_env=$(awk '/- name: PG_HA_RESIZE$/{getline; print; exit}' <<< "${sr_on}" | sed 's/\\"/"/g')
assert_contains "#386: PG_HA_RESIZE holds the postgresql primary size" "${sr_env}" '"postgresql":{"primary":{"limits":{"cpu":"1000m","memory":"1Gi"}'
assert_contains "#386: ...and its standby size" "${sr_env}" '"standby":{"limits":{"cpu":"500m","memory":"512Mi"}'
assert_contains "#386: PG_HA_RESIZE holds the pgbackrest pair" "${sr_env}" '"pgbackrest":{"primary":'
sr_rbac=$(awk '/pods\/resize/{p=1} p{print} p && /verbs:/{exit}' <<< "${sr_on}")
assert_contains "#386: the agent may patch pods/resize" "${sr_rbac}" '"patch"'
assert_contains "#386: ...scoped to the StatefulSet's own pods" "${sr_rbac}" '"test-pg-2"'
assert_not_contains "#386: ...and no further" "${sr_rbac}" '"test-pg-3"'

# On, postgresql only: pgbackrest keeps one size and is not in the spec.
sr_pgonly=$(helm template test-pg "${CHART_DIR}" "${sr_args[@]}" "${sr_pg[@]}" 2>&1)
assert_contains "#386: postgresql-only: pgbackrest keeps pgbackrest.resources" "$(sr_ctr "${sr_pgonly}" pgbackrest)" "memory: 1Gi"
assert_not_contains "#386: postgresql-only: pgbackrest is not in PG_HA_RESIZE" \
  "$(awk '/- name: PG_HA_RESIZE$/{getline; print; exit}' <<< "${sr_pgonly}")" "pgbackrest"

# Guards, each with its message.
sr_fail() { # sr_fail <label> <expected message fragment> <helm args...>
  local label="$1" want="$2"; shift 2
  local out rc=0
  out=$(helm template test-pg "${CHART_DIR}" "$@" 2>&1) || rc=$?
  assert_eq "${label} fails the render" "1" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)"
  assert_contains "${label}: the message says why" "${out}" "${want}"
  assert_contains "${label}: the message cites #386" "${out}" "(#386)"
}
sr_fail "#386 guard: standalone" "need the pg-ha agent" \
  --kube-version 1.35.0 --set ha.enabled=false --set postgresql.replicaCount=0 "${sr_pg[@]}"
sr_fail "#386 guard: Kubernetes 1.33 (cannot lower a memory limit in place)" "need Kubernetes 1.34 or later" \
  "${sr_args[@]/1.35.0/1.33.0}" "${sr_pg[@]}"
sr_k134_rc=0
helm template test-pg "${CHART_DIR}" "${sr_args[@]/1.35.0/1.34.0}" "${sr_pg[@]}" >/dev/null 2>&1 || sr_k134_rc=$?
assert_eq "#386: Kubernetes 1.34 passes the floor" "0" "${sr_k134_rc}"
# pgpool load-balances reads to the standbys: the pair needs an explicit acknowledgement.
sr_fail "#386 guard: pgpool load-balances reads to small standbys" "set postgresql.standbyResourcesAcknowledgeReads=true" \
  "${sr_args[@]}" "${sr_pg[@]}" --set pgpool.enabled=true
sr_ack_rc=0
helm template test-pg "${CHART_DIR}" "${sr_args[@]}" "${sr_pg[@]}" --set pgpool.enabled=true \
  --set postgresql.standbyResourcesAcknowledgeReads=true >/dev/null 2>&1 || sr_ack_rc=$?
assert_eq "#386: pgpool + standbyResources renders once acknowledged" "0" "${sr_ack_rc}"
sr_nosr_rc=0
helm template test-pg "${CHART_DIR}" "${sr_args[@]}" --set pgpool.enabled=true >/dev/null 2>&1 || sr_nosr_rc=$?
assert_eq "#386: pgpool without standbyResources needs no acknowledgement" "0" "${sr_nosr_rc}"
sr_fail "#386 guard: a standby size without a memory limit" "postgresql.standbyResources.limits.memory is missing" \
  "${sr_args[@]}" --set postgresql.standbyResources.requests.cpu=50m --set postgresql.standbyResources.requests.memory=256Mi \
  --set postgresql.standbyResources.limits.cpu=500m
sr_fail "#386 guard: a primary size without limits" "postgresql.resources.limits.cpu is missing" \
  "${sr_args[@]}" "${sr_pg[@]}" --set postgresql.resources.limits=null
sr_fail "#386 guard: pgbackrest.standbyResources without pgbackrest" "pgbackrest.enabled=false" \
  --kube-version 1.35.0 -f "${SCRIPT_DIR}/values-agent.yaml" --set pgbackrest.enabled=false "${sr_br[@]}"
# A custom tag is the operator's call, as for the other image floors.
sr_custom_rc=0
helm template test-pg "${CHART_DIR}" "${sr_args[@]}" "${sr_pg[@]}" --set repmgr.image.tag=internal-build-42 \
  --set etcd.rbac.bootstrapImage.tag=internal-build-42 >/dev/null 2>&1 || sr_custom_rc=$?
assert_eq "#386: a custom image tag passes the floor" "0" "${sr_custom_rc}"
# The Infeasible alert ships only where a primary can end up at the standby size.
assert_contains "#386: PGHAPodResizeInfeasible is rendered with standbyResources" \
  "$(helm template test-pg "${CHART_DIR}" "${sr_args[@]}" "${sr_pg[@]}" --set ha.agent.monitoring.prometheusRule.enabled=true --show-only templates/agent-prometheusrule.yaml 2>&1)" \
  "alert: PGHAPodResizeInfeasible"
assert_not_contains "#386: ... and not without" \
  "$(helm template test-pg "${CHART_DIR}" "${sr_args[@]}" --set ha.agent.monitoring.prometheusRule.enabled=true --show-only templates/agent-prometheusrule.yaml 2>&1)" \
  "PGHAPodResizeInfeasible"
sr_rule=$(helm template test-pg "${CHART_DIR}" "${sr_args[@]}" "${sr_pg[@]}" --set ha.agent.monitoring.prometheusRule.enabled=true --show-only templates/agent-prometheusrule.yaml 2>&1)
assert_contains "#386: PGHAPodResizeStuck is rendered with standbyResources" "${sr_rule}" "alert: PGHAPodResizeStuck"
assert_contains "#386: ... and excludes Infeasible, which PGHAPodResizeInfeasible owns" \
  "$(awk '/alert: PGHAPodResizeStuck/{getline; print; exit}' <<< "${sr_rule}")" \
  'pg_ha_agent_pod_resize_pending{ namespace="default",service="test-pg-headless" } - pg_ha_agent_pod_resize_infeasible'
assert_not_contains "#386: ... and PGHAPodResizeStuck is not without" \
  "$(helm template test-pg "${CHART_DIR}" "${sr_args[@]}" --set ha.agent.monitoring.prometheusRule.enabled=true --show-only templates/agent-prometheusrule.yaml 2>&1)" \
  "PGHAPodResizeStuck"
# No QoS guard, because no pair of sizes can change this chart's pod QoS class: the
# unconditional setup-config init container is Burstable (requests below limits), so every
# pod is Burstable whatever the containers say. If this ever stops holding, in-place resize
# can be rejected for a QoS change and pg.validateStandbyResources needs a QoS guard (#386).
sr_setup=$(awk '/^kind: StatefulSet/{s=1} s && /^        - name: setup-config$/{p=1} p && /^      containers:/{exit} p{print}' <<< "${sr_on}")
assert_contains "#386: setup-config is present in every render" "${sr_setup}" "name: setup-config"
assert_contains "#386: setup-config requests 10m cpu" "${sr_setup}" "cpu: 10m"
assert_contains "#386: ...below its 100m limit, so the pod is never Guaranteed" "${sr_setup}" "cpu: 100m"

end_suite
print_summary
