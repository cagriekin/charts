{{- define "pg.name" -}}
{{- include "common.name" . }}
{{- end }}

{{- define "pg.fullname" -}}
{{- include "common.fullname" . }}
{{- end }}

{{/*
Validate composed resource names against Kubernetes limits (#158). pg.fullname is
capped at 63, but per-resource suffixes are appended AFTER it, so a long
fullnameOverride can push a Service name past 63 (RFC1035 label) or a CronJob name
past ~52 (a CronJob must leave room for the generated -<timestamp> Job and -<hash>
Pod name suffixes). Truncating composed names is unsafe on a STATEFUL chart -- two
long names could collide on one StatefulSet/PVC -- so fail fast at render time with a
clear hint instead of a confusing API rejection at apply / first scheduled run.
*/}}
{{/*
Small default resources for the lightweight init containers (chown, cp, config-gen).
Init containers without requests/limits make every pod Forbidden in ResourceQuota-
enforced namespaces (#153). repmgr-init (the standby clone) is heavier and uses its own
values-overridable ha.initContainerResources instead.
*/}}
{{- define "pg.initResources" -}}
requests:
  cpu: 10m
  memory: 16Mi
limits:
  cpu: 100m
  memory: 64Mi
{{- end -}}

{{- define "pg.validateResourceNames" -}}
{{- $f := include "pg.fullname" . -}}
{{- /* Plain Services (and the base name): RFC1035 label, max 63. */ -}}
{{- $services := list $f (printf "%s-headless" $f) (printf "%s-readonly" $f) -}}
{{- range $n := $services -}}
{{- if gt (len $n) 63 -}}
{{- fail (printf "\n\nresource name %q is %d chars, but Kubernetes Service names are limited to 63 (RFC1035 label). Shorten the release name or fullnameOverride (pg.fullname is currently %q, %d chars)." $n (len $n) $f (len $f)) -}}
{{- end -}}
{{- end -}}
{{- /* Deployment-backed names (pgpool, exporter) are ALSO Services, but the binding
limit is the Deployment's generated Pod name <name>-<rs-hash>-<suffix>: the ~16-char
ReplicaSet-hash + Pod suffix must fit under 63, so the name itself must be <= 47. */ -}}
{{- $deployments := list -}}
{{- if .Values.pgpool.enabled -}}{{- $deployments = append $deployments (printf "%s-pgpool" $f) -}}{{- end -}}
{{- if .Values.prometheusExporter.enabled -}}{{- $deployments = append $deployments (printf "%s-postgres-exporter" $f) -}}{{- end -}}
{{- range $n := $deployments -}}
{{- if gt (len $n) 47 -}}
{{- fail (printf "\n\nDeployment name %q is %d chars, but must be <= 47 to leave room for the generated ReplicaSet-hash + Pod name suffixes (a 63-char Pod name limit). Shorten the release name or fullnameOverride (pg.fullname is currently %q, %d chars)." $n (len $n) $f (len $f)) -}}
{{- end -}}
{{- end -}}
{{- /* CronJobs: max 52, to leave room for the generated -<timestamp> Job suffix. */ -}}
{{- $cronjobs := list -}}
{{- if .Values.backup.enabled -}}{{- $cronjobs = append $cronjobs (printf "%s-backup" $f) -}}{{- end -}}
{{- if .Values.pgbackrest.enabled -}}{{- $cronjobs = concat $cronjobs (list (printf "%s-pgbackrest-full" $f) (printf "%s-pgbackrest-diff" $f)) -}}{{- end -}}
{{- range $n := $cronjobs -}}
{{- if gt (len $n) 52 -}}
{{- fail (printf "\n\nCronJob name %q is %d chars, but must be <= 52 to leave room for the generated Job/Pod name suffixes. Shorten the release name or fullnameOverride (pg.fullname is currently %q, %d chars)." $n (len $n) $f (len $f)) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "pg.chart" -}}
{{- include "common.chart" . }}
{{- end }}

{{- define "pg.labels" -}}
{{ include "common.labels" . }}
{{- end }}

{{- define "pg.selectorLabels" -}}
{{- include "common.selectorLabels" . }}
{{- end }}

{{/*
Global annotations applied to every resource's metadata. Returns the
YAML for .Values.global.annotations, or "" when unset. Call sites guard
with `{{- with (include "pg.annotations" .) }}` so a resource stays
annotation-free when no global annotations are configured. (Previously
these were wrongly merged into pg.labels and rendered as metadata.labels,
which both broke apply for non-label-safe values and hid them from
annotation consumers -- #128.)
*/}}
{{- define "pg.annotations" -}}
{{- with .Values.global.annotations }}
{{- toYaml . }}
{{- end }}
{{- end }}

{{- /* HA image reference: repository:tag, with @digest appended when set so a digest pin
       (supply-chain) overrides the mutable tag.
       Named pg.haImage since #298's review; it was pg.repmgrImage, which had been a lie since
       #290 renamed the image to cagriekin/pg-ha and #294 deleted repmgr from it -- the helper
       resolves .Values.ha.image and always did. Renamed rather than left alone because this is
       the one helper every workload's `image:` goes through, so a reader checking which image a
       container runs met the wrong name first.

       DELEGATES to pg.image rather than repeating its printf (#298 review). It had its own
       `printf "%s:%s" repo tag` copy, which is precisely the code pg.image's own comment
       documents as broken -- and being the helper EVERY HA workload's `image:` goes through
       (postgresql, repmgr-init, the pgbackrest sidecar and bootstrap init, the restore Job,
       the validation CronJob, and the CEL pin in the restore admission policy) made it the
       worst place to carry the copy:
         - `ha.image.tag: ` with no value -- what a values-file merge produces when someone
           clears a key -- rendered `cagriekin/pg-ha:%!s(<nil>)`, a reference containerd
           rejects as InvalidImageName, so every pod of the release fails to start;
         - clearing the tag while keeping the documented `ha.image.digest` supply-chain pin
           rendered `cagriekin/pg-ha:@sha256:...`, unparseable for the same reason.
       pg.image refuses an empty repository, refuses "neither tag nor digest" (an implicit
       :latest on a StatefulSet with existing data), and emits `repo@digest` for a
       digest-only pin. Output is byte-identical for every input that worked before. */ -}}
{{- define "pg.haImage" -}}
{{- include "pg.image" .Values.ha.image -}}
{{- end -}}

{{- /* PG_MAJOR for every container that runs the HA image (#269). The image sets
       this ENV itself from its build arg; declaring it here makes the CHART's claim
       authoritative instead, so a values file that asks for a major the image does not
       bundle fails loudly -- the entrypoint's require_pg_bindir and the agent's boot
       check both resolve their bindir from it. Without this the image would only ever
       validate itself, and a chart/image disagreement (e.g. majorVersion 17 against the
       unsuffixed PG18 tag) would run the wrong major silently. Repmgr mode only: in
       standalone mode the server is the official postgres image, which ignores it. */ -}}
{{- define "pg.pgMajorEnv" -}}
{{- if .Values.ha.enabled -}}
- name: PG_MAJOR
  value: {{ required "ha.image.majorVersion is required" .Values.ha.image.majorVersion | quote }}
{{- end -}}
{{- end -}}

{{- /* Generic image reference (#26): pass an image dict {repository, tag, digest?};
       renders repository:tag, with @digest appended when set so a digest pin overrides
       the mutable tag. */ -}}
{{- /* An empty tag must not render "repo:" -- and must not render a bare "repo" either.

       With a digest and no tag, `printf "%s:%s"` produced `repo:@sha256:...`, which containerd
       rejects as unparseable (InvalidImageName): the container never starts. That was
       reachable, because postgresql.extensions.image documents digest as the production pin
       and accepts it without a tag (#320).

       Dropping the colon whenever tag is falsy fixed that but introduced something worse
       (#320 review): a values file that CLEARS a tag -- `tag:` with no value, which is what a
       values-file merge produces -- then rendered a bare `repo`, i.e. an implicit :latest. On a
       StatefulSet with an existing PGDATA a future :latest is a different PostgreSQL major and
       the postmaster refuses to start; even on a fresh install the major is unpinned across
       restarts. The previous `repo:` at least failed fast and visibly. Every image in the chart
       routes through here, not just the extension one, so this is the wrong place to be
       permissive: an unpinned image is refused outright.

       So: digest alone is a complete reference; tag alone is the ordinary case; both together
       is legal and means "resolve this digest, the tag is decoration"; neither is an error. */ -}}
{{- define "pg.image" -}}
{{- /* A non-string tag or digest is REFUSED, not coerced (#298 review). Two earlier rounds got
       this wrong in opposite directions: `printf "%s:%s"` rendered Go's error verb
       (`repo:%!s(float64=3.5)`), which at least failed loudly at the kubelet, and `| toString`
       then made it silent and WRONG -- Go renders a float in canonical form, so `tag: 18.0`
       becomes `repo:18` (a floating patch instead of the pin the operator wrote) and
       `tag: 2.10` becomes `repo:2.1`, a different tag that may well exist. A render-clean
       manifest deploying an image the values file never named is exactly the apply-time hazard
       invariant 4 says to catch at render time, so fail here and say how to fix it. */ -}}
{{- if and .tag (not (kindIs "string" .tag)) -}}
{{- fail (printf "image tag %v for repository %v is a %s, not a string: an image tag is text, and an unquoted YAML scalar is a number -- `tag: 18.0` arrives here as 18 and `tag: 2.10` as 2.1, so the value printed above may ALREADY have lost digits, and rendering it would deploy a different image or none at all. Quote the tag you actually meant in the values file (tag: \"...\"); on the command line shell quotes are not enough (helm types `--set x.tag=18` as a number regardless) -- use --set-string." .tag (.repository | toString) (kindOf .tag)) -}}
{{- end -}}
{{- if and .digest (not (kindIs "string" .digest)) -}}
{{- fail (printf "image digest %v for repository %v is a %s, not a string: quote it in the values file, or pass --set-string on the command line." .digest (.repository | toString) (kindOf .digest)) -}}
{{- end -}}
{{- if not .repository -}}
{{- /* An empty repository renders ":tag" or "@sha256:..." -- unparseable, the same
       InvalidImageName class as the empty-tag case below (#320 review). */ -}}
{{- fail "an image block has an empty repository, which renders an unparseable reference (\":tag\"). Set the repository, or leave the whole image block at its chart default." -}}
{{- end -}}
{{- if and (not .tag) (not .digest) -}}
{{- fail (printf "image %q has neither a tag nor a digest, which would deploy an implicit :latest -- unpinned across pod restarts, and on a StatefulSet with existing data a future :latest can be a different PostgreSQL major that refuses to start on it. Set a tag or a digest." (.repository | default "<empty repository>" | toString)) -}}
{{- end -}}
{{- /* toString on the REPOSITORY, and only there: the tag and the digest are already known to
       be strings (refused above), but %s on a non-string renders Go's error verb rather than
       the value, and the repository is the one half no guard types -- `%s` on it would emit
       `%!s(float64=1.37):tag`, a render-CLEAN manifest the kubelet then rejects as
       InvalidImageName. Coerced rather than refused because, unlike a tag, a numeric
       repository cannot silently name a DIFFERENT image that exists: the pre-#320
       `{{ .repository }}` form printed it correctly and there is no canonical-form trap to
       walk into. */ -}}
{{- if .tag -}}
{{- printf "%s:%s" (.repository | toString) .tag -}}
{{- else -}}
{{- .repository | toString -}}
{{- end -}}
{{- with .digest }}@{{ . }}{{- end -}}
{{- end -}}

{{- define "pg.secretName" -}}
{{- if .Values.postgresql.existingSecret.enabled }}
{{- required "postgresql.existingSecret.name is required when postgresql.existingSecret.enabled is true" .Values.postgresql.existingSecret.name }}
{{- else }}
{{- include "pg.fullname" . }}
{{- end }}
{{- end }}

{{- define "pg.secretUsernameKey" -}}
{{- if .Values.postgresql.existingSecret.enabled }}
{{- .Values.postgresql.existingSecret.usernameKey }}
{{- else }}
{{- "username" }}
{{- end }}
{{- end }}

{{- define "pg.secretPasswordKey" -}}
{{- if .Values.postgresql.existingSecret.enabled }}
{{- .Values.postgresql.existingSecret.passwordKey }}
{{- else }}
{{- "password" }}
{{- end }}
{{- end }}

{{- define "pg.secretDatabaseKey" -}}
{{- if .Values.postgresql.existingSecret.enabled }}
{{- .Values.postgresql.existingSecret.databaseKey }}
{{- else }}
{{- "database" }}
{{- end }}
{{- end }}

{{- define "pg.secretRepmgrPasswordKey" -}}
{{- if .Values.postgresql.existingSecret.enabled }}
{{- .Values.postgresql.existingSecret.repmgrPasswordKey }}
{{- else }}
{{- "repmgr-password" }}
{{- end }}
{{- end }}

{{- define "pg.secretMonitoringPasswordKey" -}}
{{- if .Values.postgresql.existingSecret.enabled }}
{{- required "postgresql.existingSecret.monitoringPasswordKey is required when prometheusExporter.monitoringUser.enabled and postgresql.existingSecret.enabled" .Values.postgresql.existingSecret.monitoringPasswordKey }}
{{- else }}
{{- "monitoring-password" }}
{{- end }}
{{- end }}

{{- define "pg.secretAppPasswordKey" -}}
{{- if .Values.postgresql.existingSecret.enabled }}
{{- required "postgresql.existingSecret.appPasswordKey is required when postgresql.existingSecret.enabled (the application role postgresql.app is always provisioned)" .Values.postgresql.existingSecret.appPasswordKey }}
{{- else }}
{{- "app-password" }}
{{- end }}
{{- end }}

{{- define "pg.secretPgpoolCheckPasswordKey" -}}
{{- if .Values.postgresql.existingSecret.enabled }}
{{- required "postgresql.existingSecret.pgpoolCheckPasswordKey is required when postgresql.existingSecret.enabled (pgpool's check role pgpool.checkUser is always provisioned)" .Values.postgresql.existingSecret.pgpoolCheckPasswordKey }}
{{- else }}
{{- "pgpool-check-password" }}
{{- end }}
{{- end }}

{{- /* Backend TLS (pgpool -> PostgreSQL) via libpq env (#110), shared by the pgpool
       container and its wait-check-role init container so the wait connects exactly as
       pgpool's checks will. Under PostgreSQL mTLS, backendClientCert supplies the client
       cert pgpool presents. Empty when pgpool.tls is off. */ -}}
{{- define "pg.pgpoolBackendTLSEnv" -}}
{{- if .Values.pgpool.tls.enabled }}
- name: PGSSLMODE
  value: {{ .Values.pgpool.tls.backendSslmode | quote }}
{{- if has .Values.pgpool.tls.backendSslmode (list "verify-ca" "verify-full") }}
- name: PGSSLROOTCERT
  value: /usr/local/etc/tls/ca.crt
{{- end }}
{{- if .Values.pgpool.tls.backendClientCert }}
- name: PGSSLCERT
  value: /usr/local/etc/tls/backend.crt
- name: PGSSLKEY
  value: /usr/local/etc/tls/backend.key
{{- end }}
{{- end }}
{{- end -}}

{{- /* The two chart-managed non-superuser roles. Both are always provisioned (by the agent
       on the primary in HA mode, by the postStart hook in standalone), so their names are
       required and restricted to plain lower-case identifiers: they travel through psql
       variables, pgpool.conf and pool_passwd, and a plain identifier needs no quoting in
       any of them. */ -}}
{{- define "pg.managedRoleUsername" -}}
{{- $path := index . 0 -}}
{{- $u := required (printf "%s is required: the chart always provisions %s" $path (index . 2)) (index . 1) | toString -}}
{{- if not (regexMatch "^[a-z_][a-z0-9_]{0,62}$" $u) -}}
{{- fail (printf "%s is %q: it must be a plain lower-case PostgreSQL identifier (^[a-z_][a-z0-9_]{0,62}$)" $path $u) -}}
{{- end -}}
{{- /* "all" is the pg_hba.conf user wildcard: the check role's clientcert exemption line would
       match every role and disable client-certificate auth cluster-wide. public, none and pg_*
       are names CREATE ROLE refuses, so provisioning would fail forever. */ -}}
{{- if or (has $u (list "all" "public" "none")) (hasPrefix "pg_" $u) -}}
{{- fail (printf "%s is %q, a reserved name (all, public, none, pg_*): PostgreSQL refuses it as a role name or pg_hba.conf reads it as a wildcard" $path $u) -}}
{{- end -}}
{{- $u -}}
{{- end -}}

{{- define "pg.appUsername" -}}
{{- include "pg.managedRoleUsername" (list "postgresql.app.username" (.Values.postgresql.app).username "the application role") -}}
{{- end -}}

{{- define "pg.pgpoolCheckUsername" -}}
{{- include "pg.managedRoleUsername" (list "pgpool.checkUser.username" (.Values.pgpool.checkUser).username "pgpool's check role") -}}
{{- end -}}

{{- /* Name of the Secret holding the shared S3 access/secret key for pgBackRest
       (pgbackrest.s3.keyType=shared). Single source of truth for the `required`
       guard so the four secretKeyRef sites can't drift apart. */ -}}
{{- define "pg.pgbackrestS3SecretName" -}}
{{- required "pgbackrest.existingSecret.name is required (pgbackrest.s3.keyType=shared); use keyType=auto for cloud workload identity" .Values.pgbackrest.existingSecret.name -}}
{{- end }}

{{- /* Declarative databases/roles (#218): chart-managed LOGIN roles whose password the
       chart generates+persists (passwordSecret.name empty). These get a generated key in
       the chart Secret and a secretKeyRef env in the hook Job. */ -}}
{{- define "pg.aclManagedRoles" -}}
{{- $out := list -}}
{{- range $r := .Values.postgresql.roles -}}
{{- if and (ne $r.login false) (not (($r.passwordSecret).name)) -}}
{{- $out = append $out $r.name -}}
{{- end -}}
{{- end -}}
{{- $out | join "," -}}
{{- end }}

{{- /* Secret key holding a chart-generated ACL role password. */ -}}
{{- define "pg.aclRoleSecretKey" -}}
{{- printf "%s-acl-password" . -}}
{{- end }}

{{- /* Build a single GRANT statement for one role grant (#218). Input dict: "g" (grant),
       "role" (role name). Identifiers are validated elsewhere to ^[A-Za-z_][A-Za-z0-9_]*$
       so double-quoting is injection-safe; privileges are allowlist-validated keywords. */ -}}
{{- define "pg.aclGrantSql" -}}
{{- $g := .g -}}{{- $role := .role -}}
{{- $privs := $g.privileges | join ", " | upper -}}
{{- $schema := $g.schema | default "" -}}
{{- $objects := $g.objects | default "" -}}
{{- if and $schema (eq $objects "ALL_TABLES") -}}
GRANT {{ $privs }} ON ALL TABLES IN SCHEMA "{{ $schema }}" TO "{{ $role }}"; ALTER DEFAULT PRIVILEGES IN SCHEMA "{{ $schema }}" GRANT {{ $privs }} ON TABLES TO "{{ $role }}"
{{- else if and $schema (eq $objects "ALL_SEQUENCES") -}}
GRANT {{ $privs }} ON ALL SEQUENCES IN SCHEMA "{{ $schema }}" TO "{{ $role }}"; ALTER DEFAULT PRIVILEGES IN SCHEMA "{{ $schema }}" GRANT {{ $privs }} ON SEQUENCES TO "{{ $role }}"
{{- else if $schema -}}
GRANT {{ $privs }} ON SCHEMA "{{ $schema }}" TO "{{ $role }}"
{{- else -}}
GRANT {{ $privs }} ON DATABASE "{{ $g.database }}" TO "{{ $role }}"
{{- end -}}
{{- end }}

{{- /* Validate postgresql.roles[] / postgresql.databases[] (#218): identifier safety,
       uniqueness, reserved names, owner resolution, and a GRANT-privilege allowlist so a
       value can never smuggle arbitrary SQL into the hook Job. */ -}}
{{- define "pg.validateDatabasesRoles" -}}
{{- $idRe := "^[A-Za-z_][A-Za-z0-9_]*$" -}}
{{- $privs := list "CONNECT" "CREATE" "TEMP" "TEMPORARY" "USAGE" "SELECT" "INSERT" "UPDATE" "DELETE" "TRUNCATE" "REFERENCES" "TRIGGER" "EXECUTE" "MAINTAIN" "ALL" -}}
{{- $objs := list "" "ALL_TABLES" "ALL_SEQUENCES" -}}
{{- /* Reserve the chart-internal identifiers UNCONDITIONALLY (even when repmgr / the
       monitoring user are currently disabled): a declared role colliding with one that a
       later `helm upgrade` enables would produce conflicting role management. */ -}}
{{- $reserved := list "postgres" "template0" "template1" .Values.postgresql.username .Values.ha.username .Values.prometheusExporter.monitoringUser.username (include "pg.appUsername" .) (include "pg.pgpoolCheckUsername" .) -}}
{{- /* Precompute the declared role names and the databases a grant may target (declared
       databases + the primary database) so memberOf/grant refs can be checked at render
       time -- they may reference an entry declared later in the list. */ -}}
{{- $declaredRoles := list -}}
{{- range $r := .Values.postgresql.roles -}}{{- $declaredRoles = append $declaredRoles ($r.name | toString) -}}{{- end -}}
{{- $allowedDbs := list (.Values.postgresql.database | toString) -}}
{{- range $d := .Values.postgresql.databases -}}{{- $allowedDbs = append $allowedDbs ($d.name | toString) -}}{{- end -}}
{{- $roleNames := list -}}
{{- range $r := .Values.postgresql.roles -}}
  {{- $n := $r.name | toString -}}
  {{- if not (regexMatch $idRe $n) }}{{- fail (printf "postgresql.roles: invalid role name %q (must match %s)" $n $idRe) }}{{- end -}}
  {{- if has $n $reserved }}{{- fail (printf "postgresql.roles: %q is a reserved/internal role name and may not be redefined" $n) }}{{- end -}}
  {{- if has $n $roleNames }}{{- fail (printf "postgresql.roles: duplicate role name %q" $n) }}{{- end -}}
  {{- $roleNames = append $roleNames $n -}}
  {{- if and (ne $r.login false) (not (($r.passwordSecret).name)) $.Values.postgresql.existingSecret.enabled -}}
    {{- fail (printf "postgresql.roles[%s]: with postgresql.existingSecret.enabled the chart cannot generate a password; set an explicit passwordSecret.name/key" $n) -}}
  {{- end -}}
  {{- range $m := ($r.memberOf | default list) -}}
    {{- $mn := $m | toString -}}
    {{- if not (regexMatch $idRe $mn) }}{{- fail (printf "postgresql.roles[%s].memberOf: invalid role name %q" $n $mn) }}{{- end -}}
    {{- /* must be a declared role or a PostgreSQL predefined (pg_*) role -- otherwise the
           GRANT <group> TO <role> aborts the hook with "role does not exist". */ -}}
    {{- if and (not (has $mn $declaredRoles)) (not (hasPrefix "pg_" $mn)) }}{{- fail (printf "postgresql.roles[%s].memberOf %q must be a role declared in postgresql.roles[] or a built-in pg_* role" $n $mn) }}{{- end -}}
  {{- end -}}
  {{- range $g := ($r.grants | default list) -}}
    {{- $gdb := $g.database | toString -}}
    {{- if not (regexMatch $idRe $gdb) }}{{- fail (printf "postgresql.roles[%s].grants: invalid database %q" $n $gdb) }}{{- end -}}
    {{- if not (has $gdb $allowedDbs) }}{{- fail (printf "postgresql.roles[%s].grants: database %q must be declared in postgresql.databases[] or be the primary database (else the grant aborts the hook)" $n $gdb) }}{{- end -}}
    {{- if and $g.schema (not (regexMatch $idRe ($g.schema | toString))) }}{{- fail (printf "postgresql.roles[%s].grants: invalid schema %q" $n $g.schema) }}{{- end -}}
    {{- if not (has ($g.objects | default "" | toString) $objs) }}{{- fail (printf "postgresql.roles[%s].grants.objects must be one of \"\", ALL_TABLES, ALL_SEQUENCES (got %q)" $n $g.objects) }}{{- end -}}
    {{- if and ($g.objects | default "") (not $g.schema) }}{{- fail (printf "postgresql.roles[%s].grants: objects=%s requires a schema (an object-level grant has no database-level meaning)" $n $g.objects) }}{{- end -}}
    {{- if not $g.privileges }}{{- fail (printf "postgresql.roles[%s].grants: privileges is required" $n) }}{{- end -}}
    {{- range $p := $g.privileges -}}
      {{- if not (has (upper ($p | toString)) $privs) }}{{- fail (printf "postgresql.roles[%s].grants: privilege %q not in the allowlist (%s)" $n $p (join ", " $privs)) }}{{- end -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- $dbNames := list -}}
{{- range $d := .Values.postgresql.databases -}}
  {{- $n := $d.name | toString -}}
  {{- if not (regexMatch $idRe $n) }}{{- fail (printf "postgresql.databases: invalid database name %q (must match %s)" $n $idRe) }}{{- end -}}
  {{- if has $n (list "template0" "template1") }}{{- fail (printf "postgresql.databases: %q is reserved" $n) }}{{- end -}}
  {{- if has $n $dbNames }}{{- fail (printf "postgresql.databases: duplicate database name %q" $n) }}{{- end -}}
  {{- $dbNames = append $dbNames $n -}}
  {{- if $d.owner -}}
    {{- $o := $d.owner | toString -}}
    {{- if not (regexMatch $idRe $o) }}{{- fail (printf "postgresql.databases[%s].owner: invalid role name %q" $n $o) }}{{- end -}}
    {{- if and (not (has $o $roleNames)) (ne $o $.Values.postgresql.username) (ne $o (include "pg.appUsername" $)) }}{{- fail (printf "postgresql.databases[%s].owner %q must be declared in postgresql.roles[], or be the primary user or the application role (postgresql.app.username)" $n $o) }}{{- end -}}
    {{- /* The chart gives postgresql.database to the application role on every primary start
           (except the maintenance database "postgres", whose ownership it leaves alone); a
           different owner here would be re-applied by the roles Job on every upgrade, and the
           two would flip ownership back and forth. */ -}}
    {{- if and (eq $n ($.Values.postgresql.database | toString)) (ne $n "postgres") (ne $o (include "pg.appUsername" $)) }}{{- fail (printf "postgresql.databases[%s].owner is %q, but %q is postgresql.database, which the chart assigns to the application role %q. Drop the owner from this entry or set it to %q." $n $o $n (include "pg.appUsername" $) (include "pg.appUsername" $)) }}{{- end -}}
  {{- end -}}
  {{- range $e := ($d.extensions | default list) -}}
    {{- if not (regexMatch "^[A-Za-z_][A-Za-z0-9_-]*$" ($e | toString)) }}{{- fail (printf "postgresql.databases[%s].extensions: invalid extension name %q" $n $e) }}{{- end -}}
  {{- end -}}
{{- end -}}
{{- end }}

{{- /* True when the chart -- not custom.conf -- owns shared_preload_libraries, i.e. the
       merged value is emitted from an authoritative conf.d file that sorts after
       custom.conf. That is the case whenever a library must be preserved across an
       operator-declared value. Since 2.0.0 that means pgaudit and nothing else (#219).
       With audit off there is nothing to preserve, so the operator's value passes
       through custom.conf untouched.
       #298 review: the repmgr clause is GONE, not merely gated. It read
       `ne mechanism "native"`, and mechanism can no longer be anything else at render
       time -- `repmgr` survives in values.schema.json's enum ONLY so
       pg.validateRemovedRepmgrdValues can reject it with a message naming the migration
       instead of the schema failing first with a generic enum error. So the clause was
       unreachable, and with it the whole repmgr-preload.conf block in
       postgresql-configmap.yaml, whose guard was `and (not audit.enabled) (ownsPreload)`
       -- which reduced to `not X and X`. Both deleted. Dead template branches in a
       render-time-validated chart are worse than dead code: they read as coverage for a
       mode that no longer exists, and the tests asserting the file is absent
       (test-template.sh, audit_test.yaml) were passing vacuously.
       pg.userSetSharedPreloadLibraries went with it (#298 review): that clause was its only
       caller, so the helper was left defined and called by nothing -- the same "reads as
       coverage for a mode that no longer exists" this paragraph argues against. */ -}}
{{- define "pg.chartOwnsSharedPreloadLibraries" -}}
{{- if .Values.postgresql.audit.enabled -}}true{{- end -}}
{{- end -}}

{{- /* The authoritative shared_preload_libraries value. Rendered into a conf.d file that
       sorts after custom.conf under include_dir and therefore wins -- so it MUST
       reassemble the FULL list, not just the chart's own libraries.
         - pgaudit is appended when audit.enabled (#219).
         - Libraries the operator declared in postgresql.configuration are merged in
           (comma-split, trimmed, de-duplicated) so the chart never silently drops a
           preload the operator asked for.
       Originally audit-only (pg.auditSharedPreloadLibraries); generalized because the
       audit-gated merge meant an operator-set value with audit OFF silently dropped
       repmgr and broke HA failover -- back when repmgr existed.
       #298 review: the `repmgr` prepend is DELETED, not gated. It was conditioned on
       `ne mechanism "native"`, and no render can reach it: `repmgr` is accepted by
       values.schema.json's enum only so pg.validateRemovedRepmgrdValues can reject it with
       a message naming the migration. #288 had already narrowed it from `ha.enabled` to the
       mechanism for the right reason -- these fragments load via conf.d's include_dir and
       therefore OVERRIDE the entrypoint's own native gate, so a stray prepend would put
       repmgr.so back on a cluster that has nothing to use it and, since #290 dropped the
       package, could not start at all. With the mechanism axis gone the condition is simply
       never true, so the line is removed rather than left to read as live protection.
       A native release that still ASKS for repmgr is refused by
       pg.validateNativePreloadRepmgr; that guard is the live one. */ -}}
{{- define "pg.sharedPreloadLibraries" -}}
{{- $libs := list -}}
{{- $user := "" -}}
{{- range $k, $v := (.Values.postgresql.configuration | default dict) -}}
  {{- if eq (lower ($k | toString)) "shared_preload_libraries" -}}{{- $user = $v | toString -}}{{- end -}}
{{- end -}}
{{- range $l := splitList "," $user -}}
  {{- $t := trim $l -}}
  {{- if and $t (not (has $t $libs)) -}}{{- $libs = append $libs $t -}}{{- end -}}
{{- end -}}
{{- if and .Values.postgresql.audit.enabled (not (has "pgaudit" $libs)) -}}{{- $libs = append $libs "pgaudit" -}}{{- end -}}
{{- join "," $libs -}}
{{- end -}}

{{- /* #219: validate postgresql.audit. Guards: (g1) audit requires repmgr mode -- the
       cagriekin/pg-ha image bundles pgaudit; standalone uses the stock postgres image
       (no pgaudit) and a bare shared_preload_libraries=pgaudit would crash-loop the
       postmaster. (g2) log must be non-empty and every class in the allowlist (negatable
       with a leading -). (g3) role, if set, must be a valid identifier. Class + role
       validation also blocks smuggling a `'` that would break out of the single-quoted
       GUC in pgaudit.conf. */ -}}
{{- define "pg.validateAudit" -}}
{{- if .Values.postgresql.audit.enabled -}}
  {{- if not .Values.ha.enabled -}}
    {{- fail "postgresql.audit.enabled requires ha.enabled=true: audit logging needs the HA image (ha.image), which bundles pgaudit. Standalone mode uses the stock postgres image (no pgaudit) and would fail to start on shared_preload_libraries. To audit in standalone mode, build a postgresql.image that ships pgaudit." -}}
  {{- end -}}
  {{- $allowed := list "read" "write" "function" "role" "ddl" "misc" "misc_set" "all" -}}
  {{- $log := .Values.postgresql.audit.log | default "" | toString -}}
  {{- if not (trim $log) -}}{{- fail "postgresql.audit.log must not be empty when audit.enabled (e.g. \"ddl, role, write\" or \"all\")" -}}{{- end -}}
  {{- range $c := splitList "," $log -}}
    {{- $t := trim $c -}}
    {{- /* Reject empty segments (stray/trailing/double comma). The raw log string is
           rendered verbatim into `pgaudit.log = '...'`, so a value like "ddl," would
           pass a skip-empties check yet leave an empty class token that pgaudit
           rejects at postmaster start -- a config the chart accepted but that breaks
           the server. Fail fast at render time instead. */ -}}
    {{- if not $t -}}{{- fail (printf "postgresql.audit.log: empty class segment in %q (check for a stray, leading, trailing, or doubled comma)" $log) -}}{{- end -}}
    {{- $cls := lower (trimPrefix "-" $t) -}}
    {{- if not (has $cls $allowed) -}}{{- fail (printf "postgresql.audit.log: %q is not a valid pgaudit class (allowed: %s, each optionally prefixed with - to subtract)" $t (join ", " $allowed)) -}}{{- end -}}
  {{- end -}}
  {{- $role := .Values.postgresql.audit.role | default "" | toString -}}
  {{- if and $role (not (regexMatch "^[A-Za-z_][A-Za-z0-9_]*$" $role)) -}}
    {{- fail (printf "postgresql.audit.role: invalid role name %q (must match ^[A-Za-z_][A-Za-z0-9_]*$)" $role) -}}
  {{- end -}}
{{- end -}}
{{- end }}

{{- /* #303: postgresql.extensions.packages is apt-get argv, space-joined into a single
       `sh -c` string ahead of the existing extension-copy command in copy-ext/
       copy-base-ext (statefulset.yaml). A malicious or fat-fingered entry could inject
       shell -- backticks, $(), ;, &, |, quotes, whitespace/newlines all terminate or
       extend the intended `apt-get install` argv. Restrict to the character class
       legitimate Debian/PGDG package names and version pins actually use (letters,
       digits, + . ~ : = _ -), plus the literal `{major}` placeholder token substituted
       with postgresql.majorVersion at render time, and fail the render otherwise --
       mirrors pg.validateDatabasesRoles's identifier guard above. */ -}}
{{- define "pg.validateExtensionPackages" -}}
{{- $pkgs := .Values.postgresql.extensions.packages | default list -}}
{{- if $pkgs -}}
  {{- if not .Values.postgresql.extensions.enabled -}}
    {{- fail "postgresql.extensions.packages is set but postgresql.extensions.enabled is false, so nothing would ever install them. Set postgresql.extensions.enabled=true." -}}
  {{- end -}}
  {{- $re := "^[A-Za-z0-9][A-Za-z0-9+.~:=_-]*(\\{major\\}[A-Za-z0-9+.~:=_-]*)*$" -}}
  {{- range $p := $pkgs -}}
    {{- $s := $p | toString -}}
    {{- if not (regexMatch $re $s) -}}
      {{- fail (printf "postgresql.extensions.packages: invalid entry %q -- must be a plain Debian/PGDG package name, optionally with an =version pin, using only letters, digits, and the characters + . ~ : = _ - (plus the literal {major} placeholder substituted with postgresql.majorVersion); no whitespace, quotes, backticks, $(), ;, &, |, or newlines (the list is interpolated into an apt-get install shell command)." $s) -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- end }}

{{- /* #310: postgresql.extensions.aptSources lets a values-driven install add a
       non-PGDG apt source (e.g. Pigsty, for pgsodium/supabase_vault/pg_graphql/...)
       inside copy-ext/copy-base-ext's own throwaway filesystem before their apt-get
       install, closing the exact gap postgresql.extensions.packages already exists to
       close for PGDG-only packages. Same injection surface as
       pg.validateExtensionPackages -- keyUrl and aptLine both get interpolated into a
       shell command (curl | gpg --dearmor, and echo > sources.list.d), so both are
       restricted to an allowlisted character class and fail the render otherwise
       (comma is allowed in aptLine -- shell-inert inside the double-quoted echo, and
       needed for the standard multi-arch option syntax, e.g. `[arch=amd64,arm64]`).
       name is rendered as `pgchart-<name>-keyring.gpg` / `pgchart-<name>.list`, not the
       bare name, so it can never collide with a source the image itself already owns
       (the HA image's own PGDG source is postgresql-keyring.gpg/postgresql.list,
       images/pg-ha/Dockerfile) -- duplicate *entries* within aptSources itself still
       fail, since that's always a typo, never intentional. Pointless (and therefore
       rejected) without postgresql.extensions.packages: aptSources' only consumer is
       the apt-get install step gated on packages being non-empty -- see
       pg.extensionInstallCommand below. keyUrl allows & (review): it's rendered
       double-quoted in the curl argument (pg.extensionInstallCommand), where & is
       inert, and a standard keyserver lookup URL (?op=get&search=...) needs it. A
       leftover { or } in aptLine after {major} substitution fails the render (review):
       the only recognized placeholder is the literal {major} token, so anything else
       braced is a typo (e.g. {MAJOR}) that would otherwise render a literal,
       nonsensical {...} into sources.list.d and only fail later, at apply time, inside
       apt-get update. */ -}}
{{- define "pg.validateExtensionAptSources" -}}
{{- $srcs := .Values.postgresql.extensions.aptSources | default list -}}
{{- if $srcs -}}
  {{- if not .Values.postgresql.extensions.enabled -}}
    {{- fail "postgresql.extensions.aptSources is set but postgresql.extensions.enabled is false, so nothing would ever use it. Set postgresql.extensions.enabled=true." -}}
  {{- end -}}
  {{- if not (.Values.postgresql.extensions.packages | default list) -}}
    {{- fail "postgresql.extensions.aptSources is set but postgresql.extensions.packages is empty -- aptSources only exists to make packages from a non-PGDG source installable, so it has nothing to do without at least one package that needs it." -}}
  {{- end -}}
  {{- $pgMajor := .Values.postgresql.majorVersion | toString -}}
  {{- $nameRe := "^[A-Za-z0-9_-]+$" -}}
  {{- $keyUrlRe := "^https://[A-Za-z0-9._~:/?#%&=-]+$" -}}
  {{- $aptLineRe := "^[A-Za-z0-9 ./:=,_+~%\\[\\]{}@-]+$" -}}
  {{- $seen := dict -}}
  {{- range $s := $srcs -}}
    {{- $name := $s.name | toString -}}
    {{- if not (regexMatch $nameRe $name) -}}
      {{- fail (printf "postgresql.extensions.aptSources: invalid name %q -- must match ^[A-Za-z0-9_-]+$ (used to build a keyring and sources.list.d filename)" $name) -}}
    {{- end -}}
    {{- if hasKey $seen $name -}}
      {{- fail (printf "postgresql.extensions.aptSources: duplicate name %q -- each entry must have a unique name (it becomes /etc/apt/sources.list.d/pgchart-<name>.list, and a duplicate silently overwrites the earlier entry)" $name) -}}
    {{- end -}}
    {{- $seen = set $seen $name true -}}
    {{- $keyUrl := $s.keyUrl | toString -}}
    {{- if not (regexMatch $keyUrlRe $keyUrl) -}}
      {{- fail (printf "postgresql.extensions.aptSources[%s].keyUrl: invalid value %q -- must be an https:// URL using only letters, digits, and the characters . _ ~ : / ? # %% & = - (it is interpolated into a shell command); no whitespace, quotes, backticks, $(), ;, |, or newlines" $name $keyUrl) -}}
    {{- end -}}
    {{- $aptLine := $s.aptLine | toString -}}
    {{- if not (regexMatch $aptLineRe $aptLine) -}}
      {{- fail (printf "postgresql.extensions.aptSources[%s].aptLine: invalid value %q -- must use only letters, digits, spaces, and the characters . / : = , + ~ %% [ ] { } @ - (the literal {major} placeholder is substituted with postgresql.majorVersion); no quotes, backticks, $(), ;, &, |, or newlines (it is interpolated into a shell command)" $name $aptLine) -}}
    {{- end -}}
    {{- $substituted := $aptLine | replace "{major}" $pgMajor -}}
    {{- if regexMatch "[{}]" $substituted -}}
      {{- fail (printf "postgresql.extensions.aptSources[%s].aptLine: %q still contains a { or } after substituting {major} -- the only recognized placeholder is the literal {major} token; apt source lines have no legitimate use for braces otherwise" $name $substituted) -}}
    {{- end -}}
    {{- if regexMatch "(?i)(trusted|allow-insecure|allow-weak|allow-downgrade-to-insecure) *=" $substituted -}}
      {{- fail (printf "postgresql.extensions.aptSources[%s].aptLine: %q sets an apt option that weakens or disables signature verification (trusted=/allow-insecure=/allow-weak=/allow-downgrade-to-insecure=) -- this makes the curl/gpg key-verification step above decorative and installs unsigned or weakly-signed packages as root; sign the source properly with signed-by= instead" $name $substituted) -}}
    {{- end -}}
    {{- /* #320: a PGDG source here is always fatal, and the failure gives no hint why.
           Both postgres:*-trixie and the HA image already configure
           apt.postgresql.org under their OWN keyring path, and this chart derives its
           keyring path from the entry name (pgchart-<name>-keyring.gpg) with no way to
           override it -- so apt sees two entries for the same repo with different
           Signed-By values and rejects the ENTIRE source list:
             E: Conflicting values set for option Signed-By regarding source
                http://apt.postgresql.org/pub/repos/apt/ trixie-pgdg
           The install then fails before it starts, and nothing points at the aptSources
           entry as the cause. Omitting it is correct: PGDG packages already resolve from
           the image's own configuration, which is exactly what `packages` relies on. */ -}}
    {{- /* Anchored on the URL AUTHORITY, not a bare substring (#320 review). A substring
           match also rejects a mirror that merely has the upstream name in its PATH --
           e.g. https://mirror.corp/apt.postgresql.org/pub/repos/apt -- which is exactly
           the internal-mirror case this whole change exists to enable, and the failure
           message would have told the operator to rely on "the image's own configuration",
           which points at the public host they cannot reach. */ -}}
    {{- /* Authority AND dist (#320 review). APT keys the Signed-By conflict on URI plus
           DIST, and the images configure only `<codename>-pgdg` -- so `trixie-pgdg-testing`
           or a `-pgdg-snapshot` suite does NOT conflict and is a legitimate way to install a
           newer extension build. Matching the authority alone hard-failed those, and the
           message told the operator to fall back on "the image's own configuration", which
           does not carry that suite at all. The dist is the token after the URL; require it
           to END in -pgdg. */ -}}
    {{- if regexMatch "(?i)://([^/ ]*@)?apt\\.postgresql\\.org([:/][^ ]*)? +[a-z0-9.]+-pgdg( |$)" $substituted -}}
      {{- fail (printf "postgresql.extensions.aptSources[%s].aptLine points at apt.postgresql.org (%q). Remove this entry: both the HA image and postgres:*-trixie already configure PGDG under their own keyring path, and adding a second entry for the same repo under this chart's keyring path makes apt reject the whole source list (\"E: Conflicting values set for option Signed-By regarding source http://apt.postgresql.org/pub/repos/apt/ ...\"), so the install fails before it starts. PGDG packages in postgresql.extensions.packages resolve from the image's own configuration -- aptSources is only for sources the images do NOT ship, e.g. repo.pigsty.io" $name $substituted) -}}
    {{- end -}}
    {{- $expectSignedBy := printf "signed-by=/usr/share/keyrings/pgchart-%s-keyring.gpg" $name -}}
    {{- if not (contains $expectSignedBy $substituted) -}}
      {{- fail (printf "postgresql.extensions.aptSources[%s].aptLine: %q must include %q -- without it apt has no way to know which key to trust and this fails later, at apply time, inside apt-get update (NO_PUBKEY), instead of at render time; keyUrl's key is dearmored to exactly that path" $name $substituted $expectSignedBy) -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- end }}

{{- /* #309: postgresql.extensions.extraLibs copies additional files -- by exact,
       user-specified path -- out of copy-ext/copy-base-ext's own filesystem into
       /ext-extra-lib, for a transitive shared-library dependency an apt-installed
       extension needs that does NOT live under /usr/lib/postgresql/<major>/lib
       (Debian's normal package layout puts general-purpose libraries, as opposed to
       Postgres extension modules, under the multiarch path instead, e.g. libsodium23
       installs /usr/lib/x86_64-linux-gnu/libsodium.so.23 -- confirmed live -- which the
       extension-copy step, however broad its glob, never reads from). Paired with
       LD_LIBRARY_PATH on the postgresql container (statefulset.yaml), which is the
       other half of the fix: dlopen()ing the extension .so by absolute path always
       succeeds regardless of search paths, but THAT library's own NEEDED entries
       (e.g. pgsodium.so -> libsodium.so.23) still resolve via the normal dynamic-linker
       search order, and confirmed-empirically neither carries a RUNPATH/RPATH, so
       without both halves of this fix the copied dependency is simply never found.
       Explicit and values-driven, not an automatic `ldd`-and-copy-everything walk:
       copy-base-ext (HA image) and copy-ext (postgresql.image) can be different
       image builds, so blindly copying a resolved dependency's transitive closure risks
       silently shadowing the RUNNING container's own libc/libstdc++/etc. with a build
       from the OTHER image -- an ABI hazard, not a convenience. The denylist below
       exists for exactly that reason: these are never legitimate extraLibs entries.
       extraLibs' own copies land in a volume physically separate from ext-lib
       (statefulset.yaml, ext-extra-lib) specifically so this denylist is the ONLY gate
       on what ends up on LD_LIBRARY_PATH -- ext-lib is also populated by the
       unvalidated *.so* glob copy, which this validator has no visibility into.

       Denylist is `ldd /usr/lib/postgresql/<major>/bin/postgres` (verified live against
       the debian:trixie-based postgres/pg-ha images this chart ships by default) plus
       libpq (the dependency of libpqwalreceiver.so, the exact #302 ABI hazard) -- i.e.
       the full set of libraries the postmaster itself resolves, not just the historical
       libc family (review: an earlier, narrower list missed libzstd/liblz4/libxml2/
       libpam/libgssapi_krb5/libnuma/libldap/liburing/libsystemd/libxxhash/liblzma/
       libaudit/libkrb5/libk5crypto/libcom_err/libkrb5support/liblber/libsasl2/libcap/
       libcap-ng/libkeyutils, every one of which the postmaster actually links). This is
       the *current* comprehensive set for the shipped Debian trixie builds, not an
       eternal guarantee -- a future base-image bump could add a new dependency this
       list doesn't yet know about. Also requires the path to look like a shared
       library (basename ends `.so` or `.so.<digits>[.<digits>...]`, review): an
       absolute path with no such suffix (e.g. a bare directory, or an unrelated file
       like /etc/passwd) would otherwise pass the character-class check and only fail
       at cp time inside the init container, crash-looping the pod instead of failing
       the render. */ -}}
{{- define "pg.validateExtraLibs" -}}
{{- $libs := .Values.postgresql.extensions.extraLibs | default list -}}
{{- if $libs -}}
  {{- if not .Values.postgresql.extensions.enabled -}}
    {{- fail "postgresql.extensions.extraLibs is set but postgresql.extensions.enabled is false, so nothing would ever copy them. Set postgresql.extensions.enabled=true." -}}
  {{- end -}}
  {{- /* #320: satisfied by EITHER path. extraLibs names absolute paths inside whichever
         init container does the copying, so it reads from the prebuilt extension image
         just as well as from the apt-installed filesystem -- which is exactly what lets a
         working values file move from packages to image with no other edit. Requiring
         packages here would have made that migration impossible. */ -}}
  {{- if and (not (.Values.postgresql.extensions.packages | default list)) (not ((.Values.postgresql.extensions.image | default dict).repository | default "")) -}}
    {{- fail "postgresql.extensions.extraLibs is set but neither postgresql.extensions.packages nor postgresql.extensions.image.repository is -- extraLibs' copy step runs alongside one of those two (the apt-get install, or the prebuilt-image copy), so it has nothing to do without one of them." -}}
  {{- end -}}
  {{- $pathRe := "^/[A-Za-z0-9._/+-]*[A-Za-z0-9._+-]$" -}}
  {{- $soRe := "\\.so(\\.[0-9]+)*$" -}}
  {{- $denyRe := "^(lib(c|m|pthread|dl|rt|resolv|nsl|gcc_s|stdc\\+\\+|ssl|crypto|crypt|z|icu[A-Za-z0-9]*|zstd|lz4|xml2|pam|gssapi_krb5|numa|ldap|uring|systemd|xxhash|lzma|audit|krb5support|krb5|k5crypto|com_err|lber|sasl2|cap|keyutils|pq)(\\.so|[.-])|ld-linux)" -}}
  {{- $seenBase := dict -}}
  {{- range $p := $libs -}}
    {{- $path := $p | toString -}}
    {{- if not (regexMatch $pathRe $path) -}}
      {{- fail (printf "postgresql.extensions.extraLibs: invalid path %q -- must be an absolute path to a FILE (no trailing /) using only letters, digits, and the characters . _ / + - (it is interpolated into a shell command); no .. traversal, whitespace, quotes, backticks, $(), ;, &, |, or newlines" $path) -}}
    {{- end -}}
    {{- if regexMatch "(^|/)\\.\\.(/|$)" $path -}}
      {{- fail (printf "postgresql.extensions.extraLibs: invalid path %q -- must not contain a .. path segment" $path) -}}
    {{- end -}}
    {{- $base := base $path -}}
    {{- if not (regexMatch $soRe $base) -}}
      {{- fail (printf "postgresql.extensions.extraLibs: invalid path %q -- must name a shared library (basename ending .so or .so.<digits>...); a directory or unrelated file would pass the character check but fail the cp at init time, crash-looping the pod instead of failing the render" $path) -}}
    {{- end -}}
    {{- if regexMatch $denyRe $base -}}
      {{- fail (printf "postgresql.extensions.extraLibs: refusing %q -- copying a library the postgres server itself links (the full glibc/OpenSSL/Kerberos/LDAP/ICU/compression/audit set postgres:*-trixie and cagriekin/repmgr resolve at runtime, not just libc) risks silently shadowing the postgresql container's own runtime with a build from a different image (copy-base-ext and copy-ext can be different images); this value is for extension-specific dependencies (e.g. libsodium.so.23), not libraries the server itself already depends on" $base) -}}
    {{- end -}}
    {{- if hasKey $seenBase $base -}}
      {{- fail (printf "postgresql.extensions.extraLibs: duplicate basename %q -- two different source paths would both copy to the same destination filename in ext-extra-lib, and which one wins depends on copy-base-ext/copy-ext ordering (undefined behavior); use distinct filenames or drop the duplicate" $base) -}}
    {{- end -}}
    {{- $seenBase = set $seenBase $base true -}}
  {{- end -}}
{{- end -}}
{{- end }}

{{- /* #309/#310: builds the copy-base-ext/copy-ext init container command: optionally
       add postgresql.extensions.aptSources ahead of the apt-get install (#310), then
       apt-get install the pinned postgresql-<major> + packages (#303), then copy the
       extension files out, then copy any postgresql.extensions.extraLibs (#309) into
       the SEPARATE ext-extra-lib volume by their exact given path (statefulset.yaml
       mounts it and points LD_LIBRARY_PATH there -- physically apart from ext-lib so
       the *.so* glob's unvalidated copies never end up on that search path). The
       *.so* glob (not *.so) additionally covers a versioned SONAME a package places
       directly alongside the extension modules under /usr/lib/postgresql/<major>/lib
       itself -- a strict superset of the old match, so safe unconditionally -- but is
       NOT what makes a multiarch-path dependency like libsodium.so.23 work; extraLibs
       (above) plus LD_LIBRARY_PATH is. noClobber selects copy-ext's `cp -n` (#302): it
       must never overwrite a lib copy-base-ext already placed from the HA image.
       curl is pinned to https (review): keyUrl's own character allowlist already
       forces the scheme, but -L would otherwise still follow a same-origin
       https->http redirect and silently fetch the key in plaintext. */ -}}
{{- define "pg.extensionInstallCommand" -}}
{{- $pgMajor := .pgMajor | toString -}}
{{- $pkgs := .pkgs -}}
{{- $cpFlag := "" -}}
{{- if .noClobber }}{{- $cpFlag = "-n " }}{{- end -}}
{{- $srcSteps := list -}}
{{- range $s := (.aptSources | default list) -}}
  {{- $aptLine := $s.aptLine | toString | replace "{major}" $pgMajor -}}
  {{- $srcSteps = append $srcSteps (printf "curl -fsSL --proto '=https' --proto-redir '=https' \"%s\" | gpg --dearmor -o /usr/share/keyrings/pgchart-%s-keyring.gpg" $s.keyUrl $s.name) -}}
  {{- $srcSteps = append $srcSteps (printf "echo \"%s\" > /etc/apt/sources.list.d/pgchart-%s.list" $aptLine $s.name) -}}
{{- end -}}
{{- $cmdParts := list "apt-get update" -}}
{{- if $srcSteps -}}
  {{- $cmdParts = append $cmdParts "apt-get install -y --no-install-recommends curl ca-certificates gnupg" -}}
  {{- $cmdParts = concat $cmdParts $srcSteps -}}
  {{- $cmdParts = append $cmdParts "apt-get update" -}}
{{- end -}}
{{- $cmdParts = append $cmdParts (printf "apt-get install -y --no-install-recommends ${PGVER:+\"postgresql-%s=$PGVER\"} %s" $pgMajor (join " " $pkgs)) -}}
{{- $cmdParts = append $cmdParts (printf "cp %s/usr/lib/postgresql/%s/lib/*.so* /ext-lib/" $cpFlag $pgMajor) -}}
{{- $cmdParts = append $cmdParts (printf "cp %s/usr/share/postgresql/%s/extension/* /ext-share/" $cpFlag $pgMajor) -}}
{{- range $l := (.extraLibs | default list) -}}
  {{- $cmdParts = append $cmdParts (printf "cp %s%s /ext-extra-lib/" $cpFlag $l) -}}
{{- end -}}
{{- printf "PGVER=$(dpkg-query -W postgresql-%s 2>/dev/null | cut -f2); %s" $pgMajor (join " && " $cmdParts) -}}
{{- end }}

{{- /* #320: the copy command for the prebuilt-extension init container. Deliberately a
       separate helper from pg.extensionInstallCommand rather than a flag on it: that one
       renders a five-to-eight-step apt pipeline (PGVER pin, key fetch, sources.list write,
       two apt-get updates, install) and this one renders three `cp`s. Folding them together
       would put the shell that runs as root and the shell that does not behind one
       conditional, which is precisely the code you do not want to have to re-read to
       convince yourself the unprivileged path stays unprivileged.

       Always -n (no-clobber): see the copy-prebuilt-ext comment in statefulset.yaml -- this
       container is LAST and must only ADD what copy-base-ext/copy-ext did not provide.
       extraLibs paths are copied from THIS image's filesystem, so the same absolute paths
       the apt path uses work unchanged -- which is what lets an operator switch from
       packages to image without touching anything else in values. */ -}}
{{- define "pg.extensionPrebuiltCopyCommand" -}}
{{- $pgMajor := .pgMajor | toString -}}
{{- $cmdParts := list -}}
{{- $cmdParts = append $cmdParts (printf "cp -n /usr/lib/postgresql/%s/lib/*.so* /ext-lib/" $pgMajor) -}}
{{- $cmdParts = append $cmdParts (printf "cp -n /usr/share/postgresql/%s/extension/* /ext-share/" $pgMajor) -}}
{{- range $l := (.extraLibs | default list) -}}
  {{- $cmdParts = append $cmdParts (printf "cp -n %s /ext-extra-lib/" $l) -}}
{{- end -}}
{{- join " && " $cmdParts -}}
{{- end }}

{{- /* #320: postgresql.extensions.env / envFrom / extraVolumes / extraVolumeMounts exist so
       an install under a default-deny egress policy can be pointed at an in-cell apt mirror
       or proxy instead of permanently allowing apt.postgresql.org, repo.pigsty.io and
       deb.debian.org per tenant. They are rendered on the copy-ext/copy-base-ext init
       containers only, and only while packages is non-empty -- so the same
       "set but nothing would ever use it" rejection aptSources gets applies here, for the
       same reason: silently inert configuration in a values file is worse than a render
       error, because the operator concludes the proxy is in effect when it is not.

       extraVolumes names are checked against the chart's OWN volume names. A collision is
       not a merge -- the later entry in the pod's volumes list wins, so reusing `data` or
       `ext-lib` would replace the data volume or the extension tree with a ConfigMap, and
       nothing would report it until the pod was running.

       extraVolumeMounts mountPaths are checked against the three paths the install step
       itself writes: mounting over one (a ConfigMap, or anything read-only) shadows the
       tree this whole feature exists to populate, and the copy would either fail or write
       into a mount nothing reads. Every mount must also name a volume declared in
       extraVolumes, because a mount referencing an absent volume fails at APPLY time (the
       kubelet rejects the pod) rather than at render time. */ -}}
{{- define "pg.validateExtensionInitOverrides" -}}
{{- $ext := .Values.postgresql.extensions -}}
{{- $img := $ext.image | default dict -}}
{{- $repo := $img.repository | default "" | toString -}}
{{- if $repo -}}
  {{- /* #320: the prebuilt path and the apt path are mutually exclusive. Both populate the
         same ext-lib/ext-share volumes, and with `cp -n` in both the winner would be decided
         by init-container ORDER -- i.e. by an implementation detail of this template rather
         than by anything in the values file. That is the "which one wins" question the
         wal_level guard (#308) exists to make unaskable, and the answer here would be worse:
         a version-pinned package silently losing to whatever the image happened to contain.
         extraLibs is deliberately NOT rejected -- it names absolute paths inside whichever
         container does the copying, so it reads from the prebuilt image unchanged, which is
         what lets a working values file move from packages to image with no other edit. */ -}}
  {{- if not $ext.enabled -}}
    {{- fail "postgresql.extensions.image.repository is set but postgresql.extensions.enabled is false, so the init container that would copy from it is never rendered. Set postgresql.extensions.enabled=true." -}}
  {{- end -}}
  {{- if ($ext.packages | default list) -}}
    {{- fail "postgresql.extensions.image.repository and postgresql.extensions.packages are both set, and they are mutually exclusive: both populate the same ext-lib/ext-share volumes with a no-clobber copy, so which build of an extension actually wins would be decided by init-container order rather than by anything in this values file -- a version-pinned package could silently lose to whatever the image happens to contain. Use the image (packages are resolved once at build time, no apt on the pod-start path) OR packages (installed on every pod start), not both." -}}
  {{- end -}}
  {{- if ($ext.aptSources | default list) -}}
    {{- fail "postgresql.extensions.image.repository and postgresql.extensions.aptSources are both set. aptSources only exists to make an apt-get install find non-PGDG packages, and the prebuilt-image path runs no apt at all -- the source belongs in the image build instead (see images/pg-extensions/, APT_SOURCE_* build args)." -}}
  {{- end -}}
  {{- if not ($img.tag | default "" | toString) -}}
    {{- if not ($img.digest | default "" | toString) -}}
      {{- fail "postgresql.extensions.image.repository is set but neither tag nor digest is. An untagged reference resolves to :latest, which for an extension image means the extension .so files can change under a pod restart without anything in this release changing -- and an extension built for the wrong major does not load at all. Set a tag (\"{major}-v1\" substitutes postgresql.majorVersion) or a digest." -}}
    {{- end -}}
  {{- end -}}
{{- else -}}
  {{- /* #320 review: the whole image block is gated on repository, so a tag or digest set
         without it renders NOTHING -- no prebuilt container, no error -- and an operator who
         typoed the repository key concludes the prebuilt path is active while the pods are
         still taking the plain-copy one. Same reasoning as the env/aptSources rejections
         above: silently inert configuration in a values file is worse than a render error. */ -}}
  {{- if or ($img.tag | default "" | toString) ($img.digest | default "" | toString) -}}
    {{- fail "postgresql.extensions.image.tag/digest is set but postgresql.extensions.image.repository is empty, so no prebuilt-extension container is rendered at all and the setting is silently ignored. Set image.repository, or remove the tag/digest." -}}
  {{- end -}}
{{- end -}}
{{- $env := $ext.env | default list -}}
{{- $envFrom := $ext.envFrom | default list -}}
{{- $vols := $ext.extraVolumes | default list -}}
{{- $mounts := $ext.extraVolumeMounts | default list -}}
{{- $any := or (gt (len $env) 0) (gt (len $envFrom) 0) (gt (len $vols) 0) (gt (len $mounts) 0) -}}
{{- if $any -}}
  {{- if not $ext.enabled -}}
    {{- fail "postgresql.extensions.env/envFrom/extraVolumes/extraVolumeMounts are set but postgresql.extensions.enabled is false, so the init containers they configure are never rendered and nothing would use them. Set postgresql.extensions.enabled=true." -}}
  {{- end -}}
  {{- if not ($ext.packages | default list) -}}
    {{- fail "postgresql.extensions.env/envFrom/extraVolumes/extraVolumeMounts are set but postgresql.extensions.packages is empty. They configure the apt-get step (a proxy, a mirror sources.list), and with no packages there is no apt-get step -- the init containers take the plain-copy path and your proxy/mount would be silently ignored. Add at least one package, or remove these values." -}}
  {{- end -}}
{{- end -}}
{{- /* Only names a render actually emits belong here (#298). Reserving one the chart does not
       use is not free caution -- it refuses an operator a name nothing can collide with, under
       a fail message citing "a chart-managed volume" that does not exist. */ -}}
{{- /* "pgbackrest" is deliberately ABSENT (#298 review): it is the idle sidecar CONTAINER's
       name (statefulset.yaml), and Kubernetes keeps container and volume names in separate
       namespaces -- no render emits a VOLUME by that name. Listing it refused an operator a
       name that collides with nothing, under a message naming a chart volume that does not
       exist, and did so asymmetrically: postgresql.extraVolumes accepts it, and
       pg.validatePgbackrestPassthrough -- which enumerates volumes across all four pgbackrest
       pod templates -- omits it too. */ -}}
{{- $reserved := list "data" "pg-run" "postgresql-config" "postgresql-tls" "ext-lib" "ext-share" "ext-extra-lib" "etcd-tls" "agent-control-tls" "pgbackrest-config" "pgbackrest-bootstrap-script" -}}
{{- /* postgresql.extraVolumes lands in the SAME pod volumes list (#320 review), so a name
       shared with it is a duplicate the API server rejects ("volumes[n].name: Duplicate
       value") -- the same apply-time-only failure class as the chart-volume collision
       above, just from the other operator-controlled list. */ -}}
{{- range $ov := (.Values.postgresql.extraVolumes | default list) -}}
  {{- $reserved = append $reserved ($ov.name | toString) -}}
{{- end -}}
{{- $declared := dict -}}
{{- range $v := $vols -}}
  {{- $n := $v.name | toString -}}
  {{- if not $n -}}
    {{- fail "postgresql.extensions.extraVolumes: every entry needs a name (it is what extraVolumeMounts references)" -}}
  {{- end -}}
  {{- if has $n $reserved -}}
    {{- fail (printf "postgresql.extensions.extraVolumes: name %q is one of this chart's own volume names (%s). Volume names are not merged -- the later entry wins -- so this would REPLACE the chart's volume (e.g. the data PVC, or the extension tree) with yours, and nothing would report it until the pod was running. Pick a different name." $n (join ", " $reserved)) -}}
  {{- end -}}
  {{- if hasKey $declared $n -}}
    {{- fail (printf "postgresql.extensions.extraVolumes: duplicate name %q -- the later entry would silently replace the earlier one" $n) -}}
  {{- end -}}
  {{- $declared = set $declared $n true -}}
{{- end -}}
{{- /* Destinations AND sources (#320 review). Mounting over /usr/share/postgresql/<major>/
       extension shadows where apt-get INSTALLS and where the cp READS, so copy-ext dutifully
       copies the ConfigMap's contents into ext-share instead of the extensions -- a silently
       extension-less cluster, which is the exact failure this feature exists to prevent, and
       it surfaces only at CREATE EXTENSION. */ -}}
{{- $installPaths := list "/ext-lib" "/ext-share" "/ext-extra-lib" -}}
{{- $srcMajor := .Values.postgresql.majorVersion | default "" | toString -}}
{{- if $srcMajor -}}
  {{- $installPaths = append $installPaths (printf "/usr/lib/postgresql/%s/lib" $srcMajor) -}}
  {{- $installPaths = append $installPaths (printf "/usr/share/postgresql/%s/extension" $srcMajor) -}}
{{- end -}}
{{- /* With aptSources set, the install step also WRITES
       /etc/apt/sources.list.d/pgchart-<name>.list and
       /usr/share/keyrings/pgchart-<name>-keyring.gpg (#320 review). A ConfigMap mounted over
       either directory is read-only, so that `echo >` / `gpg -o` gets EROFS, the && chain
       aborts, and copy-ext crash-loops -- and the README invites exactly that mount ("a
       replacement sources.list pointing at an internal mirror"), so the combination is likely
       rather than exotic. Only added when aptSources is in play: mounting a sources.list is
       precisely the right move when it is NOT, which is the whole point of the feature. */ -}}
{{- if (.Values.postgresql.extensions.aptSources | default list) -}}
  {{- $installPaths = append $installPaths "/etc/apt/sources.list.d" -}}
  {{- $installPaths = append $installPaths "/usr/share/keyrings" -}}
{{- end -}}
{{- $seenPaths := dict -}}
{{- range $m := $mounts -}}
  {{- $n := $m.name | toString -}}
  {{- if not (hasKey $declared $n) -}}
    {{- fail (printf "postgresql.extensions.extraVolumeMounts references volume %q, which is not declared in postgresql.extensions.extraVolumes. A mount naming an absent volume is rejected by the kubelet at apply time, not by helm at render time, so the pod would simply never start." $n) -}}
  {{- end -}}
  {{- $path := $m.mountPath | toString | trimSuffix "/" -}}
  {{- if not $path -}}
    {{- fail (printf "postgresql.extensions.extraVolumeMounts[%s]: mountPath is required" $n) -}}
  {{- end -}}
  {{- /* BOTH directions, not equality (#320 review). /ext-share/extension shadows the
         extension tree just as completely as /ext-share does -- and so does its PARENT,
         /usr/share/postgresql/<major>: the copy then fails with `cannot stat` and the init
         container crash-loops. Compared with a trailing slash on both sides so
         /ext-libs-of-mine and /usr/share/postgresql-other are not caught. */ -}}
  {{- range $ip := $installPaths -}}
    {{- if or (eq $path $ip) (hasPrefix (printf "%s/" $ip) $path) (hasPrefix (printf "%s/" $path) $ip) -}}
      {{- fail (printf "postgresql.extensions.extraVolumeMounts[%s].mountPath is %q, which is at or inside %q -- where the install step copies the extension files it just built. Mounting over it shadows the tree this feature exists to populate: the copy writes into your volume (or fails outright, if it is read-only) and the postgresql container reads an empty one. Mount your apt configuration somewhere under /etc/apt instead." $n $path $ip) -}}
    {{- end -}}
  {{- end -}}
  {{- /* Duplicate mountPath is rejected by the API SERVER, not by helm
         ("volumeMounts[n].mountPath: Invalid value: ... must be unique"), so it is the
         same class of apply-time-only failure as the undeclared-volume check above. */ -}}
  {{- if hasKey $seenPaths $path -}}
    {{- fail (printf "postgresql.extensions.extraVolumeMounts: duplicate mountPath %q (volumes %q and %q). Kubernetes requires mountPaths to be unique within a container and rejects the pod at apply time, so helm has to catch it first." $path (get $seenPaths $path) $n) -}}
  {{- end -}}
  {{- $seenPaths = set $seenPaths $path $n -}}
{{- end -}}
{{- end }}

{{- /* #308: wal_level has exactly one authoritative source: postgresql.walLevel.
       pgbackrest-archive.conf (postgresql-configmap.yaml) renders it there, and that file
       sorts after custom.conf under conf.d's include_dir, so a bare
       postgresql.configuration.wal_level would be silently overridden back to
       postgresql.walLevel's value (replica, by default) the moment pgbackrest.enabled is
       true -- exactly the confusing "which one wins, and does it depend on
       pgbackrest.enabled" footgun this issue is about. Reject it outright, unconditionally
       (not just when pgbackrest is on), so the answer is never "it depends": there is
       only ever one way to set this GUC. */ -}}
{{- define "pg.validateWalLevel" -}}
{{- range $key, $_ := (.Values.postgresql.configuration | default dict) }}
{{- if eq (lower ($key | toString)) "wal_level" }}
{{- fail "postgresql.configuration.wal_level is set, but wal_level has a single authoritative source: postgresql.walLevel (enum: replica|logical). Move the value there instead." }}
{{- end }}
{{- end }}
{{- end }}

{{- /* #308: synchronized_standby_slots and the sync_replication_slots worker do not
       exist before PostgreSQL 17 -- an unrecognized GUC in a conf.d file makes the
       postmaster refuse to start, crash-looping every pod. postgresql.majorVersion is a
       freeform string (no schema enum), so nothing else catches
       syncReplicationSlots=true paired with an older major before it reaches a running
       cluster; fail at render time instead. Scoped to agent mode, matching the
       postgresql-configmap.yaml/statefulset.yaml render condition. That scoping is
       vestigial since 2.0.0 -- #286 made the agent the only failover path, so
       pg.agentMode is true whenever ha.enabled is -- but it is kept because it still
       distinguishes a standalone (ha.enabled: false) install, which renders none of
       this and must not be blocked by a leftover value. */}}
{{- define "pg.validateSyncReplicationSlotsMajor" -}}
{{- if and (eq (include "pg.agentMode" .) "true") .Values.ha.agent.syncReplicationSlots }}
{{- if lt (atoi (toString .Values.postgresql.majorVersion)) 17 }}
{{- fail (printf "ha.agent.syncReplicationSlots requires PostgreSQL 17+ (synchronized_standby_slots and the sync_replication_slots worker were introduced in 17), but postgresql.majorVersion=%q. Set postgresql.majorVersion to \"17\" or \"18\", or set ha.agent.syncReplicationSlots to false." (toString .Values.postgresql.majorVersion)) }}
{{- end }}
{{- end }}
{{- end }}

{{- /* #308: the sync_replication_slots worker PostgreSQL starts on every standby when
       syncReplicationSlots=true also requires wal_level >= logical (ValidateSlotSyncParams);
       with wal_level=replica (the chart default) it is NOT a harmless no-op -- the worker
       fails its own startup validation and PostgreSQL respawns it on a fixed interval
       forever, so every standby logs a repeating "wal_level" error. Same agent-mode
       scoping as pg.validateSyncReplicationSlotsMajor. */}}
{{- define "pg.validateSyncReplicationSlotsWalLevel" -}}
{{- if and (eq (include "pg.agentMode" .) "true") .Values.ha.agent.syncReplicationSlots }}
{{- if ne (.Values.postgresql.walLevel | default "replica") "logical" }}
{{- fail (printf "ha.agent.syncReplicationSlots requires postgresql.walLevel: logical (the sync_replication_slots worker it enables on every standby fails its own startup validation below that, and PostgreSQL restarts it forever, logging the failure on a fixed interval), but postgresql.walLevel=%q. Set postgresql.walLevel to \"logical\", or set ha.agent.syncReplicationSlots to false." (.Values.postgresql.walLevel | default "replica")) }}
{{- end }}
{{- end }}
{{- end }}

{{- /* #293: refuse `repmgr` in shared_preload_libraries under the native mechanism.

       A native cluster has no repmgr extension, so the library is dead weight -- but it is
       not merely wasteful, it is a scheduled outage. The chart stopped emitting it under
       native in #288, so the only way it still gets there is an operator-declared
       postgresql.configuration.shared_preload_libraries; and because that value reaches
       the postmaster through conf.d's include_dir, it OVERRIDES the entrypoint's native
       gate and puts the library back on a cluster that has nothing to use it. Benign only
       while the package is still in the image: the moment #290/#294 drop repmgr.so, every
       pod of that release refuses to start with `could not access file "repmgr"`, all at
       once -- and helm rollback does not fix it, because by then the line has been cloned
       into every data directory.

       This is the guard that makes the #290 image swap safe to perform blind, which is why
       it is a render-time fail rather than a warning (invariant 4). The agent removes the
       line from an EXISTING data directory under native and refuses to boot when a
       requested module is genuinely absent; this stops it being requested in the first
       place. */ -}}
{{- define "pg.validateNativePreloadRepmgr" -}}
{{- if and (eq (include "pg.agentMode" .) "true") (eq ((.Values.ha.agent).mechanism | default "native") "native") }}
{{- /* Match the way PostgreSQL resolves an entry, not the literal string: `repmgr`,
       `repmgr.so`, `$libdir/repmgr` and an absolute path to repmgr.so all load the same
       library, because PostgreSQL supplies `$libdir/` and `.so` itself when they are
       absent. Comparing the bare name only let `$libdir/repmgr` slip past this guard, the
       agent's strip AND the agent's absent-module refusal simultaneously -- delivering
       exactly the crash-loop all three exist to prevent (#293 review). The agent's
       preloadEntryNames applies the same normalisation, and the two must stay in step. */ -}}
{{- $found := false }}
{{- range $l := splitList "," (include "pg.sharedPreloadLibraries" .) }}
  {{- /* Also unwrap DOUBLE quotes: PostgreSQL parses the list with SplitDirectoriesString,
         which strips them, so `"repmgr"` loads repmgr (verified against a real postmaster).
         The agent's preloadEntryNames does the same. */ -}}
  {{- $n := trimSuffix ".so" (base (trimSuffix "\"" (trimPrefix "\"" (trim $l)))) }}
  {{- if eq $n "repmgr" }}{{- $found = true }}{{- end }}
{{- end }}
{{- if $found }}
{{- $user := "" }}
{{- range $k, $v := (.Values.postgresql.configuration | default dict) }}
  {{- if eq (lower ($k | toString)) "shared_preload_libraries" }}{{- $user = $v | toString }}{{- end }}
{{- end }}
{{- fail (printf "postgresql.configuration.shared_preload_libraries includes \"repmgr\" (got %q) but ha.agent.mechanism is \"native\": a native cluster has no repmgr extension, and this value loads via conf.d's include_dir so it OVERRIDES the image's native gate and preloads repmgr.so anyway. That makes the cluster unstartable (\"could not access file \\\"repmgr\\\"\") as soon as the repmgr-free image ships (#290/#293), on every pod at once, and helm rollback cannot fix it because the line is cloned into each data directory. Fix: drop \"repmgr\" from the list -- the chart adds nothing to it any more, so if repmgr was the only entry, omit the key entirely. There is no mechanism to switch back to: #294 removed the repmgr one." $user) }}
{{- end }}
{{- end }}
{{- end }}

{{- /* The three chart-managed role names must be DISTINCT (#298). Each is created by a
       different component that assumes it owns the name, and every collision is silent at
       render and destructive at runtime:

        - ha.username colliding: the entrypoint's `CREATE USER` fails as "role already
          exists" -- swallowed like every statement in that block -- so the replication role
          keeps the other password while the bootstrap reports success and seals in its
          sentinel. The agent authenticates as that role, so the pod is Running/NotReady for
          good, recoverable only by deleting the PVC.
        - monitoringUser.username colliding: monitoring-user-job.yaml runs `ALTER ROLE ...
          WITH LOGIN PASSWORD` unconditionally, overwriting a working superuser or
          replication password minutes after install.

       Asymmetric on purpose: postgresql.username MAY be "postgres" (initdb creates it),
       while for the other two "already exists" IS the failure. */ -}}
{{- define "pg.validateRoleNames" -}}
{{- $pgUser := .Values.postgresql.username | default "postgres" -}}
{{- $haUser := .Values.ha.username | default "repmgr" -}}
{{- /* The ha.* checks are HA-mode only (#298 review), for the same reason
       pg.validateLeaseTimings is: standalone (ha.enabled=false) renders no REPMGR_* env,
       no entrypoint CREATE USER for the replication role and no agent, so a leftover
       ha.username there configures nothing and must not block the install -- a 1.x
       standalone release with postgresql.username=repmgr rendered fine and must keep
       doing so across the 2.0.0 upgrade. */ -}}
{{- if .Values.ha.enabled -}}
{{- /* Validate what statefulset.yaml EMITS, not the default (#298 review): REPMGR_USER
       and REPMGR_DB carry the RAW values, so an explicitly empty (or whitespace, or
       null) ha.username slipped past the defaulted comparisons below, rendered clean,
       and then config.Load refused the empty env on every pod at once --
       CrashLoopBackOff after a clean render. Same validate-the-default-but-emit-raw
       divergence pg.haAgentDuration closed for the lease timings (#291 review). */ -}}
{{- if or (not .Values.ha.username) (eq (trim (.Values.ha.username | toString)) "") -}}
{{- fail (printf "ha.username is %q: statefulset.yaml emits this raw value as REPMGR_USER, and the agent's config loader treats an empty value as missing, so every postgresql pod crash-loops after a clean render. Fix: set ha.username to a non-empty role name (default \"repmgr\"), or drop the override to use the default." (.Values.ha.username | toString)) -}}
{{- end -}}
{{- if or (not .Values.ha.database) (eq (trim (.Values.ha.database | toString)) "") -}}
{{- fail (printf "ha.database is %q: statefulset.yaml emits this raw value as REPMGR_DB, and the agent's config loader treats an empty value as missing, so every postgresql pod crash-loops after a clean render. Fix: set ha.database to a non-empty database name (default \"repmgr\"), or drop the override to use the default." (.Values.ha.database | toString)) -}}
{{- end -}}
{{- if eq $haUser $pgUser -}}
{{- fail (printf "ha.username and postgresql.username are both %q: the replication role must be a role of its own. The entrypoint creates the superuser first, so the second CREATE USER fails as \"role already exists\" and the replication role silently keeps the superuser's password -- the HA agent then cannot authenticate for probes or pg_basebackup and every pod stays Running/NotReady, recoverable only by deleting the PVC. Fix: set ha.username to a distinct name (default \"repmgr\")." $haUser) -}}
{{- end -}}
{{- if eq $haUser "postgres" -}}
{{- fail (printf "ha.username is %q, which is initdb's bootstrap superuser and therefore always already exists: the entrypoint's CREATE USER for the replication role fails, the role keeps the superuser's password, and the HA agent can never authenticate with REPMGR_PASSWORD. Fix: set ha.username to a distinct name (default \"repmgr\")." $haUser) -}}
{{- end -}}
{{- end -}}
{{- /* Gated exactly as monitoring-user-job.yaml is: no Job, no ALTER ROLE, no collision.
       The ha.username comparison additionally requires ha.enabled -- standalone has no
       replication role for the monitoring name to collide with. */ -}}
{{- if and (.Values.prometheusExporter).enabled (((.Values.prometheusExporter).monitoringUser).enabled) -}}
{{- $monUser := ((.Values.prometheusExporter).monitoringUser).username | default "" -}}
{{- $haCollides := and .Values.ha.enabled (eq $monUser $haUser) -}}
{{- if and $monUser (or (eq $monUser $pgUser) $haCollides (eq $monUser "postgres")) -}}
{{- fail (printf "prometheusExporter.monitoringUser.username is %q, which collides with %s: the monitoring-user hook Job runs `ALTER ROLE ... WITH LOGIN PASSWORD` unconditionally, so it would OVERWRITE that role's password minutes after install -- breaking superuser auth cluster-wide, or streaming replication on every standby at once. Fix: give the monitoring role a distinct name (default \"monitoring\"), or set prometheusExporter.monitoringUser.enabled=false to let the exporter use the superuser." $monUser (ternary (printf "postgresql.username (%q)" $pgUser) (ternary (printf "ha.username (%q)" $haUser) "initdb's bootstrap superuser \"postgres\"" $haCollides) (eq $monUser $pgUser))) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* The managed roles are provisioned as NOSUPERUSER logins with their password reset on
       every run, so a name shared with any other role would strip that role's privileges
       or overwrite its password -- the superuser, the replication role, the monitoring
       role, a postgresql.roles[] entry, or each other. */ -}}
{{- define "pg.validateManagedRoles" -}}
{{- $app := include "pg.appUsername" . -}}
{{- $check := include "pg.pgpoolCheckUsername" . -}}
{{- $taken := dict "postgres" "initdb's bootstrap superuser" -}}
{{- $_ := set $taken (.Values.postgresql.username | toString) "postgresql.username" -}}
{{- if .Values.ha.enabled -}}
{{- $_ := set $taken (.Values.ha.username | toString) "ha.username" -}}
{{- end -}}
{{- if and (.Values.prometheusExporter).enabled (((.Values.prometheusExporter).monitoringUser).enabled) -}}
{{- $_ := set $taken (((.Values.prometheusExporter).monitoringUser).username | toString) "prometheusExporter.monitoringUser.username" -}}
{{- end -}}
{{- range $r := (.Values.postgresql.roles | default list) -}}
{{- $_ := set $taken ($r.name | toString) "a postgresql.roles[] entry" -}}
{{- end -}}
{{- range $pair := list (list "postgresql.app.username" $app) (list "pgpool.checkUser.username" $check) -}}
{{- $name := index $pair 1 -}}
{{- if hasKey $taken $name -}}
{{- fail (printf "%s is %q, which collides with %s: the chart provisions it as a non-superuser login and resets its password, which would strip or overwrite that role. Give it a distinct name." (index $pair 0) $name (get $taken $name)) -}}
{{- end -}}
{{- end -}}
{{- if eq $app $check -}}
{{- fail (printf "postgresql.app.username and pgpool.checkUser.username are both %q: the two roles get different privileges and must be distinct" $app) -}}
{{- end -}}
{{- end -}}

{{- /* postgresql.existingSecret must carry the managed roles' password keys. The keys
       default to app-password / pgpool-check-password, so `required` never fires, and a
       Secret without them only fails at rollout: every new postgresql and pgpool pod sits in
       CreateContainerConfigError. When Helm can see the Secret (install/upgrade against a
       cluster), refuse the render instead, naming the missing keys. lookup returns nothing
       under helm template / --dry-run and for a Secret that does not exist yet; there is
       nothing to inspect then, and the rollout reports it as before. */ -}}
{{- define "pg.validateExistingSecretKeys" -}}
{{- if .Values.postgresql.existingSecret.enabled -}}
{{- $name := include "pg.secretName" . -}}
{{- $secret := lookup "v1" "Secret" .Release.Namespace $name -}}
{{- if $secret -}}
{{- $missing := list -}}
{{- range $key := list (include "pg.secretAppPasswordKey" .) (include "pg.secretPgpoolCheckPasswordKey" .) -}}
{{- /* A Secret with no data at all has no keys, so every key is missing. */ -}}
{{- if or (not $secret.data) (not (hasKey $secret.data $key)) -}}
{{- $missing = append $missing $key -}}
{{- end -}}
{{- end -}}
{{- if $missing -}}
{{- fail (printf "postgresql.existingSecret %q has no %s key(s). Since chart 2.5.0 it must carry the passwords of the application role (postgresql.app) and pgpool's check role (pgpool.checkUser); without them every postgresql and pgpool pod fails with CreateContainerConfigError. Add the key(s), or point postgresql.existingSecret.appPasswordKey / pgpoolCheckPasswordKey at existing ones." $name (join ", " $missing)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* Connection reserves. PostgreSQL refuses a NEW connection once max_connections is
       used up, which used to blind the agent: a reconnect to a full node failed, and a full
       primary was then indistinguishable from a dead one. Three pools instead of one:
         - superuser_reserved_connections: superusers only. Every agent holds one READ
           session to every node, so a node needs one slot per node, plus 3 for reconnect
           overlap, the agent's short-lived write connection (CHECKPOINT, ALTER SYSTEM and
           slot create/drop run on a connection of their own since image 2.3.0, #371, so a
           long statement never holds the session the probes share), the chart's superuser
           tooling (backups, hook Jobs) and an operator's psql. A write that finds the
           reserve full gets a 53300, is logged and retried by its caller, and is never read
           as a node classification -- only the read probe feeds saturation tracking.
           ha.superuserReservedConnections, at least replicaCount + 1 + 3 (render-enforced):
           a value of its own, like pgpool.reservedConnections below and for the same reason
           (#373) -- the setting needs a PostgreSQL restart, and deriving it from
           postgresql.replicaCount rolled every database pod, the primary included, on every
           scale step. Standalone has no agent: PostgreSQL's own 3.
         - reserved_connections (PostgreSQL 16+): roles with pg_use_reserved_connections,
           i.e. pgpool's check role: pgpool.reservedConnections, at least 2 per pgpool
           pod (a health check and a streaming check; 3 with pgpool.metrics, whose
           exporter logs in as the check role), counting the pod a rollout surges (#368),
           plus 1. 0 without pgpool.
         - the rest: everyone else, applications included.
       Chart-owned: setting either in postgresql.configuration is refused, so there is one
       source of truth and the sizing cannot silently drift from the topology. */ -}}
{{- define "pg.superuserReservedConnections" -}}
{{- if .Values.ha.enabled -}}
{{- $want := add .Values.postgresql.replicaCount 1 3 -}}
{{- $raw := .Values.ha.superuserReservedConnections -}}
{{- if or (eq (kindOf $raw) "invalid") (eq (kindOf $raw) "string") (ne (toString (int $raw)) (toString $raw)) -}}
{{- fail (printf "ha.superuserReservedConnections must be an integer (got %v): it sets superuser_reserved_connections on every PostgreSQL node, at least postgresql.replicaCount + 1 + 3 = %d here" $raw $want) -}}
{{- end -}}
{{- $have := int $raw -}}
{{- if lt $have $want -}}
{{- fail (printf "ha.superuserReservedConnections is %d, but postgresql.replicaCount=%d means %d nodes, each agent holding one session to every node: needs at least %d (one per node plus 3). Raise ha.superuserReservedConnections; it needs a PostgreSQL restart, which is why it does not follow replicaCount on its own (#373)." $have (int .Values.postgresql.replicaCount) (add .Values.postgresql.replicaCount 1) $want) -}}
{{- end -}}
{{- $have -}}
{{- else -}}
3
{{- end -}}
{{- end -}}

{{- /* The pgpool Deployment's rollingUpdate.maxSurge, in one place: pg.reservedConnections
       sizes the check-role reserve over replicaCount + this many pods (#368), so the two can
       only move together. */ -}}
{{- define "pg.pgpoolMaxSurge" -}}1{{- end -}}

{{- define "pg.reservedConnections" -}}
{{- if .Values.pgpool.enabled -}}
{{- /* Per pgpool pod: a health check and a streaming check, plus the metrics exporter's
       one session when pgpool.metrics is on (it logs in as the check role too). Counted over
       replicaCount + 1 pods (#368): the Deployment rolls with maxSurge 1 and maxUnavailable 0,
       so every rollout (an image bump, a config change, the roll a chart upgrade brings) runs
       one pod more than replicaCount, and the surge pod logs in as the check role from its
       wait-check-role init container on. Sized on replicaCount alone, a rollout on a node at
       max_connections could leave the surge pod's check a 53300 from an exhausted reserve,
       and pgpool would detach the backend -- the failure the reserve exists to prevent. +1
       covers a reconnect, whose old backend connection stays cached in another pgpool child
       until connection_life_time. */ -}}
{{- $perPod := ternary 3 2 .Values.pgpool.metrics.enabled -}}
{{- $surge := include "pg.pgpoolMaxSurge" . | int -}}
{{- $pods := add .Values.pgpool.replicaCount $surge -}}
{{- $want := add (mul $pods $perPod) 1 -}}
{{- $have := required "pgpool.reservedConnections is required when pgpool.enabled: it sets reserved_connections for pgpool's check role" .Values.pgpool.reservedConnections | int -}}
{{- if lt $have $want -}}
{{- fail (printf "pgpool.reservedConnections is %d, but pgpool.replicaCount=%d needs at least %d (%d pods during a rollout, which surges %d pod: per pod a health check and a streaming check%s, plus 1). Raise pgpool.reservedConnections; it needs a PostgreSQL restart, which is why it does not follow replicaCount on its own (#368)." $have (int .Values.pgpool.replicaCount) $want (int $pods) $surge (ternary " and the metrics exporter" "" (eq $perPod 3))) -}}
{{- end -}}
{{- $have -}}
{{- else -}}
0
{{- end -}}
{{- end -}}

{{- /* max_connections as the server will run it: the postgresql.configuration value when
       set (GUC names are case-insensitive), else PostgreSQL's compiled-in 100 -- the chart
       never sets it otherwise. */ -}}
{{- define "pg.maxConnections" -}}
{{- $max := 100 -}}
{{- range $k, $v := (.Values.postgresql.configuration | default dict) -}}
{{- if eq (lower ($k | toString)) "max_connections" -}}
{{- $max = atoi (toString $v) -}}
{{- end -}}
{{- end -}}
{{- $max -}}
{{- end -}}

{{- define "pg.validateConnectionReserves" -}}
{{- range $k, $_ := (.Values.postgresql.configuration | default dict) -}}
{{- $lk := lower ($k | toString) -}}
{{- if or (eq $lk "superuser_reserved_connections") (eq $lk "reserved_connections") -}}
{{- fail (printf "postgresql.configuration.%s is set, but the chart owns the connection reserves: superuser_reserved_connections comes from ha.superuserReservedConnections (at least one slot per agent session plus headroom, render-enforced) and reserved_connections from pgpool.reservedConnections (pgpool's check role). Remove the key; raise max_connections if the application pool is too small." $k) -}}
{{- end -}}
{{- end -}}
{{- /* Only when declared: postgresql.majorVersion is otherwise required just for extension
       paths, and an empty value has always rendered. A pre-16 server still refuses
       reserved_connections at startup, by name. */ -}}
{{- if and .Values.postgresql.majorVersion (lt (atoi (toString .Values.postgresql.majorVersion)) 16) -}}
{{- fail (printf "postgresql.majorVersion=%q: the chart sets reserved_connections and grants pg_use_reserved_connections to pgpool's check role, both introduced in PostgreSQL 16. Use PostgreSQL 16 or newer." (toString .Values.postgresql.majorVersion)) -}}
{{- end -}}
{{- $su := atoi (include "pg.superuserReservedConnections" .) -}}
{{- $res := atoi (include "pg.reservedConnections" .) -}}
{{- $max := atoi (include "pg.maxConnections" .) -}}
{{- if ge (add $su $res) $max -}}
{{- fail (printf "max_connections is %d, but the chart reserves %d superuser slots (superuser_reserved_connections: ha.superuserReservedConnections, at least one per node plus 3) and %d for pgpool's checks (reserved_connections: pgpool.reservedConnections), leaving no slot for applications. Raise postgresql.configuration.max_connections above %d." $max $su $res (add $su $res)) -}}
{{- end -}}
{{- end -}}

{{- /* #298 security review: postgresql.pgHba entries are inserted verbatim into the
       standalone postStart hook -- into single-quoted shell (printf '%s' '<rule>' and
       grep -qF '<rule>') and then into pg_hba.conf. A single quote closes that quoting and
       a newline breaks the YAML block scalar, so a malformed rule renders clean and then
       crash-loops the container (the kubelet kills the pod on the failing postStart) or
       silently mangles the file. values.schema.json also forbids the quote, but the schema
       is advisory (additionalProperties is open); this fail is the authoritative guard, in
       the fail-at-render-not-apply convention. A pg_hba line never legitimately needs
       either character. */ -}}
{{- define "pg.validatePgHba" -}}
{{- range $i, $rule := .Values.postgresql.pgHba -}}
{{- if not (kindIs "string" $rule) -}}
{{- fail (printf "postgresql.pgHba[%d] must be a string (one pg_hba.conf line), got %s" $i (kindOf $rule)) -}}
{{- end -}}
{{- if or (contains "'" $rule) (contains "\n" $rule) -}}
{{- fail (printf "postgresql.pgHba[%d]=%q contains a single quote or newline. These entries are inserted verbatim into a shell postStart hook and into pg_hba.conf; a quote or newline corrupts the hook (crash-looping the pod) or mangles the file. Fix: write each rule as one plain line, e.g. \"host all all 10.0.0.0/8 scram-sha-256\"." $i $rule) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* #262: validate the postgresql.extraVolumes / extraVolumeMounts / extraEnv
       passthrough. These are spliced verbatim into the pod spec, so without guards a
       plausible mistake becomes a silent runtime failure or an apply-time apiserver
       rejection instead of a render error -- against the chart's fail-fast convention.
       Guards:
        (g1) each value must be a LIST of objects. A map (the shape operators reach for,
             e.g. `extraEnv: {FOO: bar}`) makes toYaml emit a mapping at the sequence
             indent, so helm aborts with an opaque "did not find expected '-' indicator"
             YAML parse error naming neither the value nor the required shape.
        (g2) every entry needs a name (it is the k8s join key for volume<->mount).
        (g3) extraVolumes names may not collide with a chart-managed volume. A collision
             on `data` is the dangerous one: with persistence on, the volumeClaimTemplate
             wins and the pod-spec volume is silently discarded (the mount then resolves
             into the PVC and the expected file is simply absent -> CrashLoopBackOff with
             nothing to point at); with persistence off the pod spec carries a duplicate
             name and the apiserver rejects the StatefulSet.
        (g4) extraVolumeMounts must reference a declared extraVolumes entry. Chart-owned
             volumes are deliberately NOT mountable here -- they are internal, and
             allowing them would reintroduce the ambiguity g3 exists to prevent. This
             catches the sibling-key typo (`extraVolume:` for `extraVolumes:`), which
             values.schema.json cannot (additionalProperties is open) and which otherwise
             renders cleanly and fails only at apply, leaving a live release failed.
        (g5) extraEnv may not reuse a chart-managed env name. Duplicate env keys are legal
             YAML and last-wins in the runtime, so a PGDATA or POSTGRES_PASSWORD override
             would silently win over the chart/Secret value -- pointing the postmaster at
             the wrong data directory or breaking auth cluster-wide. */ -}}
{{- define "pg.validateExtraPassthrough" -}}
{{- /* EVERY volume the postgresql pod can carry, not just the ones a default render emits
       (#298) -- and reserved UNCONDITIONALLY, like $chartEnv below, so a passthrough that
       works today cannot start colliding once a later upgrade enables the feature that
       contributes the volume. Keep in step with pg.validatePgbackrestPassthrough. */ -}}
{{- $chartVolumes := list
      "data" "postgresql-config" "postgresql-tls" "ext-lib" "ext-share" "ext-extra-lib"
      "etcd-tls" "agent-control-tls" "pg-run" "pgbackrest-config"
      "pgbackrest-bootstrap-script" -}}
{{- /* Env vars the chart sets on the postgresql container (see statefulset.yaml). Reserved
       UNCONDITIONALLY -- including the ones only a currently-disabled feature emits -- so a
       passthrough that works today cannot start silently shadowing a chart value after a
       later `helm upgrade` enables that feature.
       PG_MAJOR and the CONTROL_* block were missing until #298's review. PG_MAJOR is the
       worst of them: extraEnv is appended AFTER the chart's block, last-wins, so
       `postgresql.extraEnv: [{name: PG_MAJOR, value: "17"}]` rendered clean and pointed both
       the entrypoint's require_pg_bindir and the agent's boot-time bindir check at a
       PostgreSQL the image does not bundle -- exactly the silent shadowing (g5) exists to
       catch. */ -}}
{{- $chartEnv := list
      "PGDATA" "POSTGRES_USER" "POSTGRES_PASSWORD" "POSTGRES_DB"
      "REPMGR_USER" "REPMGR_PASSWORD" "REPMGR_DB" "HEADLESS_SERVICE"
      "NAMESPACE" "PRIMARY_MARKER" "POD_NAME" "POD_SELECTOR" "POD_CIDR" "MASTER_SERVICE"
      "LEASE_NAME" "LEASE_DURATION" "RENEW_DEADLINE" "RETRY_PERIOD" "RECONCILE_INTERVAL"
      "CASCADE_REPLICATION" "SYNC_REPLICATION_SLOTS" "MECHANISM" "POSTGRESQL_PGHBA"
      "TLS_ENABLED" "TLS_REQUIRE_SSL" "TLS_CLIENT_CERT_AUTH"
      "MONITORING_USER" "MIGRATE_LEGACY_MD5_USERS"
      "PG_MAJOR"
      "CONTROL_ENABLED" "CONTROL_ADDR" "CONTROL_TLS_CERT" "CONTROL_TLS_KEY" "CONTROL_TLS_CA"
      "CONTROL_ALLOWED_CNS" "CONTROL_RESTORE_ENABLED" "CONTROL_RESTORE_ALLOWED_CNS"
      "CONTROL_RESTORE_CRONJOB" "CONTROL_RESTORE_JOB_NAME" "CONTROL_RESTORE_POD_ORDINAL"
      "CONTROL_RESTORE_READ_POD_LOGS"
      "DCS_BACKEND" "ETCD_ENDPOINTS" "ETCD_PREFIX" "ETCD_TLS_CERT" "ETCD_TLS_KEY" "ETCD_TLS_CA"
      "PGBACKREST_ENABLED" "PGBACKREST_STANZA" "PGBACKREST_REPO1_CIPHER_PASS"
      "PGBACKREST_REPO1_S3_KEY" "PGBACKREST_REPO1_S3_KEY_SECRET" "LD_LIBRARY_PATH" -}}
{{- /* g1: shape. `with` is not used -- an explicitly-set map must reach the check. */ -}}
{{- range $key := list "extraVolumes" "extraVolumeMounts" "extraEnv" -}}
  {{- $val := index $.Values.postgresql $key -}}
  {{- if and $val (not (kindIs "slice" $val)) -}}
    {{- fail (printf "postgresql.%s must be a list of objects, got %s. Use a YAML sequence of entries, each with a name (e.g. `postgresql.%s: [{name: my-entry, ...}]`), not a map." $key (kindOf $val) $key) -}}
  {{- end -}}
{{- end -}}
{{- $volNames := list -}}
{{- range $i, $v := (.Values.postgresql.extraVolumes | default list) -}}
  {{- $n := ($v.name | default "") | toString -}}
  {{- if not $n -}}{{- fail (printf "postgresql.extraVolumes[%d]: name is required" $i) -}}{{- end -}}
  {{- if has $n $chartVolumes -}}
    {{- fail (printf "postgresql.extraVolumes[%d]: %q is a chart-managed volume name and may not be reused (reserved: %s). With persistence enabled a %q volume is silently discarded in favour of the volumeClaimTemplate; with persistence disabled the duplicate name is rejected by the API server. Pick a distinct name." $i $n (join ", " $chartVolumes) $n) -}}
  {{- end -}}
  {{- if has $n $volNames -}}{{- fail (printf "postgresql.extraVolumes[%d]: duplicate volume name %q" $i $n) -}}{{- end -}}
  {{- $volNames = append $volNames $n -}}
{{- end -}}
{{- range $i, $m := (.Values.postgresql.extraVolumeMounts | default list) -}}
  {{- $n := ($m.name | default "") | toString -}}
  {{- if not $n -}}{{- fail (printf "postgresql.extraVolumeMounts[%d]: name is required" $i) -}}{{- end -}}
  {{- if not ($m.mountPath | default "") -}}{{- fail (printf "postgresql.extraVolumeMounts[%d] (%s): mountPath is required" $i $n) -}}{{- end -}}
  {{- if not (has $n $volNames) -}}
    {{- fail (printf "postgresql.extraVolumeMounts[%d]: no postgresql.extraVolumes entry named %q (declared: %s). Every extra mount needs a matching extra volume -- otherwise the API server rejects the StatefulSet at apply time with `volumeMounts[..].name: Not found`. Check for a typo, or that you set extraVolumes (plural). Chart-managed volumes cannot be mounted here." $i $n (ternary "none" (join ", " $volNames) (empty $volNames))) -}}
  {{- end -}}
{{- end -}}
{{- $envNames := list -}}
{{- range $i, $e := (.Values.postgresql.extraEnv | default list) -}}
  {{- $n := ($e.name | default "") | toString -}}
  {{- if not $n -}}{{- fail (printf "postgresql.extraEnv[%d]: name is required" $i) -}}{{- end -}}
  {{- if has $n $chartEnv -}}
    {{- fail (printf "postgresql.extraEnv[%d]: %q is set by the chart on the postgresql container and may not be overridden -- a duplicate env name is last-wins at runtime, so this would silently shadow the chart/Secret value (e.g. pointing the postmaster at the wrong PGDATA, or breaking cluster-wide auth). Use the chart's own value for this setting instead." $i $n) -}}
  {{- end -}}
  {{- if has $n $envNames -}}{{- fail (printf "postgresql.extraEnv[%d]: duplicate env name %q" $i $n) -}}{{- end -}}
  {{- $envNames = append $envNames $n -}}
{{- end -}}
{{- end }}

{{- /* #323: pgbackrest.extraEnv / extraVolumes / extraVolumeMounts. Same shape and the same
       reasoning as pg.validateExtraPassthrough (#262), but a WIDER blast radius: one list
       feeds five containers across four pod templates (the pgbackrest sidecar and the
       pgbackrest-bootstrap init container in the StatefulSet pod, the backup CronJob, the
       restore Job, the validation CronJob). So every reserved-name list below is the UNION
       over all of them -- a name that only collides in one of the five still breaks that one
       pod, and an operator who set it once would have no reason to suspect the pod they were
       not thinking about. */ -}}
{{- define "pg.validatePgbackrestPassthrough" -}}
{{- $pb := .Values.pgbackrest -}}
{{- /* g1: shape. `with` is not used -- an explicitly-set map must reach the check. */ -}}
{{- range $key := list "extraVolumes" "extraVolumeMounts" "extraEnv" -}}
  {{- $val := index $pb $key -}}
  {{- if and $val (not (kindIs "slice" $val)) -}}
    {{- fail (printf "pgbackrest.%s must be a list of objects, got %s. Use a YAML sequence of entries, each with a name (e.g. `pgbackrest.%s: [{name: my-entry, ...}]`), not a map." $key (kindOf $val) $key) -}}
  {{- end -}}
{{- end -}}
{{- $vols := $pb.extraVolumes | default list -}}
{{- $mounts := $pb.extraVolumeMounts | default list -}}
{{- $env := $pb.extraEnv | default list -}}
{{- /* Silently inert configuration is worse than a render error (same call as #320's
       env/aptSources gate): with pgbackrest disabled none of the five containers exists, so
       a KUBECONFIG set here would look configured and do nothing -- and the symptom of that
       is a tenant with no backups and nothing wrong in its status, which is exactly what
       #323 reported. */ -}}
{{- if and (or (gt (len $vols) 0) (gt (len $mounts) 0) (gt (len $env) 0)) (not $pb.enabled) -}}
  {{- fail "pgbackrest.extraEnv/extraVolumes/extraVolumeMounts are set but pgbackrest.enabled is false, so none of the pgbackrest containers they configure is rendered and nothing would use them. Set pgbackrest.enabled=true, or remove these values." -}}
{{- end -}}
{{- /* Chart-managed volume names across all four pod templates. The StatefulSet's own list is
       included in full -- pgbackrest.extraVolumes lands in that pod too (the sidecar and the
       bootstrap init container live there), where a duplicate name is either rejected by the
       API server or, for `data`, silently discarded in favour of the volumeClaimTemplate. */ -}}
{{- $chartVolumes := list
      "data" "postgresql-config" "postgresql-tls" "ext-lib" "ext-share" "ext-extra-lib"
      "etcd-tls" "agent-control-tls" "pg-run" "pgbackrest-config"
      "pgbackrest-bootstrap-script"
      "tmp" "work" "restore-script" "validate-script" -}}
{{- /* The two other operator-controlled lists that reach the SAME pod volumes list. A name
       shared with either is a duplicate the API server rejects at apply time
       ("volumes[n].name: Duplicate value"), i.e. render-clean and pod-never-starts. */ -}}
{{- range $ov := (.Values.postgresql.extraVolumes | default list) -}}
  {{- $chartVolumes = append $chartVolumes ($ov.name | default "" | toString) -}}
{{- end -}}
{{- /* Gated on enabled (#323 review): the extensions volumes render inside
       `if .Values.postgresql.extensions.enabled`, so with extensions off a leftover entry in
       the values file is inert and a collision against it would be a render failure citing a
       duplicate that cannot occur. */ -}}
{{- if ((.Values.postgresql.extensions).enabled) -}}
{{- range $ov := ((.Values.postgresql.extensions).extraVolumes | default list) -}}
  {{- $chartVolumes = append $chartVolumes ($ov.name | default "" | toString) -}}
{{- end -}}
{{- end -}}
{{- $volNames := list -}}
{{- range $i, $v := $vols -}}
  {{- $n := ($v.name | default "") | toString -}}
  {{- if not $n -}}{{- fail (printf "pgbackrest.extraVolumes[%d]: name is required (it is what extraVolumeMounts references)" $i) -}}{{- end -}}
  {{- if has $n $chartVolumes -}}
    {{- fail (printf "pgbackrest.extraVolumes[%d]: %q is already a volume name in one of the pods these volumes are added to (reserved: %s). Volume names are not merged -- a duplicate is rejected by the API server, and a duplicate %q would replace the chart's own volume -- so the render fails here instead. Pick a distinct name." $i $n (join ", " $chartVolumes) $n) -}}
  {{- end -}}
  {{- if has $n $volNames -}}{{- fail (printf "pgbackrest.extraVolumes[%d]: duplicate volume name %q -- the later entry would silently replace the earlier one" $i $n) -}}{{- end -}}
  {{- $volNames = append $volNames $n -}}
{{- end -}}
{{- /* Mount destinations that would shadow something one of the five containers depends on.
       Rejected when the mountPath IS one of these or CONTAINS it: over /work or /tmp it
       replaces a writable emptyDir with a read-only projection (pgbackrest's log/lock paths
       and kubectl's HOME cache both live there, and the failure surfaces as EROFS mid-run),
       and over /var/run/postgresql it hides the socket directory the sidecar shares with the
       postmaster. Nesting INSIDE these three is fine and is the normal case -- they are
       emptyDirs, so the kubelet creates the sub-mountpoint (a kubeconfig at /tmp/kube is a
       perfectly good place for it). */ -}}
{{- $shadow := list "/var/run/postgresql" "/work" "/tmp" -}}
{{- /* These get the strictest rule -- at, above, OR inside -- because nesting under them is
       broken too (#323 review). /scripts is a READ-ONLY configMap volume carrying restore.sh /
       validate.sh / bootstrap.sh, so the kubelet cannot create a nested mountpoint in it and
       the pod sticks in CreateContainerError; /etc/pgbackrest/pgbackrest.conf is a subPath
       FILE mount, so nothing can live under it; and PGDATA is the live data directory these
       containers restore into and then read with pg_controldata, where a projection anywhere
       inside is data corruption rather than a failed mount. */ -}}
{{- $noNest := list "/var/lib/postgresql/data" "/scripts" "/etc/pgbackrest/pgbackrest.conf" -}}
{{- $seenPaths := dict -}}
{{- range $i, $m := $mounts -}}
  {{- $n := ($m.name | default "") | toString -}}
  {{- if not $n -}}{{- fail (printf "pgbackrest.extraVolumeMounts[%d]: name is required" $i) -}}{{- end -}}
  {{- $rawPath := ($m.mountPath | default "") | toString -}}
  {{- if not $rawPath -}}{{- fail (printf "pgbackrest.extraVolumeMounts[%d] (%s): mountPath is required" $i $n) -}}{{- end -}}
  {{- /* Checked BEFORE the trimSuffix below, which would turn "/" into "" and answer the most
         destructive possible input with "mountPath is required" (#323 review). */ -}}
  {{- if eq $rawPath "/" -}}
    {{- fail (printf "pgbackrest.extraVolumeMounts[%d] (%s): mountPath is \"/\", which would mount over the container's entire root filesystem -- every binary the pgbackrest containers run included. Mount a specific directory instead." $i $n) -}}
  {{- end -}}
  {{- /* Absolute and normalized BEFORE the shadow comparisons below, which are prefix matches
         and would otherwise be trivially bypassable (#323 review): "//var/lib/postgresql/data"
         and "/tmp/../var/lib/postgresql/data" both miss the PGDATA guard as written, and the
         runtime resolves both straight onto the live data directory. A relative destination is
         refused outright -- runc rejects a non-absolute OCI mount destination, so the pod
         sticks in CreateContainerError with nothing in the render to explain it. */ -}}
  {{- if not (hasPrefix "/" $rawPath) -}}
    {{- fail (printf "pgbackrest.extraVolumeMounts[%d] (%s): mountPath %q is not absolute. A container mount destination must start with \"/\" -- the runtime rejects a relative one, so the pod would stay in CreateContainerError with nothing in the rendered manifest to explain it." $i $n $rawPath) -}}
  {{- end -}}
  {{- if regexMatch "(^|/)[.][.]?(/|$)" $rawPath -}}
    {{- fail (printf "pgbackrest.extraVolumeMounts[%d] (%s): mountPath %q contains a \".\" or \"..\" path segment. The chart compares this path against the directories the pgbackrest containers depend on, and an unnormalized path walks around those checks while the runtime still resolves it to the real target (e.g. /tmp/../var/lib/postgresql/data is PGDATA). Write the destination out in full." $i $n $rawPath) -}}
  {{- end -}}
  {{- /* Collapse repeated separators for the same reason: "//var/lib/postgresql/data" is the
         data directory to the runtime and a non-match to a prefix test. */ -}}
  {{- $path := regexReplaceAll "/+" $rawPath "/" | trimSuffix "/" -}}
  {{- if not (has $n $volNames) -}}
    {{- fail (printf "pgbackrest.extraVolumeMounts[%d]: no pgbackrest.extraVolumes entry named %q (declared: %s). Every extra mount needs a matching extra volume -- otherwise the kubelet rejects the pod at apply time with `volumeMounts[..].name: Not found`, so the CronJob renders, fires, and never runs. Check for a typo, or that you set extraVolumes (plural). Chart-managed volumes cannot be mounted here." $i $n (ternary "none" (join ", " $volNames) (empty $volNames))) -}}
  {{- end -}}
  {{- range $gp := $noNest -}}
    {{- if or (eq $path $gp) (hasPrefix (printf "%s/" $path) $gp) (hasPrefix (printf "%s/" $gp) $path) -}}
      {{- fail (printf "pgbackrest.extraVolumeMounts[%d] (%s): mountPath %q is at, above or inside %q, which the pgbackrest containers depend on. Nesting under it does not work either: %q is the live data directory (a projection inside it shadows part of PGDATA for the restore and for the postmaster that starts on it), /scripts is a read-only configMap volume the kubelet cannot create a sub-mountpoint in (the pod sticks in CreateContainerError), and pgbackrest.conf is a file. Mount a path of your own instead -- e.g. /etc/apiserver-proxy for a kubeconfig." $i $n $path $gp "/var/lib/postgresql/data") -}}
    {{- end -}}
  {{- end -}}
  {{- range $gp := $shadow -}}
    {{- if or (eq $path $gp) (hasPrefix (printf "%s/" $path) $gp) -}}
      {{- fail (printf "pgbackrest.extraVolumeMounts[%d] (%s): mountPath %q is at or above %q, a writable scratch volume the pgbackrest containers already use (pgbackrest's log/lock paths, kubectl's HOME cache, the postmaster socket directory). Replacing it with a projection fails at RUN time, not at apply time. Mount a path of your own, or nest INSIDE it -- %q/mine is fine." $i $n $path $gp $gp) -}}
    {{- end -}}
  {{- end -}}
  {{- /* Duplicate mountPath is rejected by the API SERVER, not by helm
         ("volumeMounts[n].mountPath: Invalid value: ... must be unique"). */ -}}
  {{- if hasKey $seenPaths $path -}}
    {{- fail (printf "pgbackrest.extraVolumeMounts: duplicate mountPath %q (volumes %q and %q). Kubernetes requires mountPaths to be unique within a container and rejects the pod at apply time, so helm has to catch it first." $path (get $seenPaths $path) $n) -}}
  {{- end -}}
  {{- $seenPaths = set $seenPaths $path $n -}}
{{- end -}}
{{- /* Env names the chart sets on at least one of the five containers. Reserved
       UNCONDITIONALLY -- including the ones only a currently-disabled feature emits
       (repoEncryption, s3.keyType=shared) -- so a passthrough that works today cannot start
       silently shadowing a chart value after a later `helm upgrade` enables that feature. */ -}}
{{- $chartEnv := list
      "NAMESPACE" "PRIMARY_SVC" "STANZA" "BACKUP_TYPE" "INFO_CONFIGMAP" "HOME"
      "PGBACKREST_STANZA" "PGDATA" "PGBACKREST_PG1_PATH"
      "PGBACKREST_LOG_PATH" "PGBACKREST_LOCK_PATH"
      "TARGET_TYPE" "TARGET" "BACKUP_SET" "FORCE" "RESTORE_REQUESTED_BY"
      "PGBACKREST_LOG_LEVEL_CONSOLE"
      "RECOVERY_TIMEOUT" "POSTGRES_USER" "POSTGRES_DB"
      "PGBACKREST_REPO1_CIPHER_PASS" "PGBACKREST_REPO1_S3_KEY" "PGBACKREST_REPO1_S3_KEY_SECRET" -}}
{{- $envNames := list -}}
{{- range $i, $e := $env -}}
  {{- $n := ($e.name | default "") | toString -}}
  {{- if not $n -}}{{- fail (printf "pgbackrest.extraEnv[%d]: name is required" $i) -}}{{- end -}}
  {{- if has $n $chartEnv -}}
    {{- fail (printf "pgbackrest.extraEnv[%d]: %q is set by the chart or the HA agent on one or more of the pgbackrest containers and may not be overridden -- a duplicate env name is last-wins at runtime, so this would silently shadow the chart/Secret value (e.g. pointing a restore at the wrong stanza, or a backup at the wrong repository credentials). Use the chart's own value for this setting instead." $i $n) -}}
  {{- end -}}
  {{- if has $n $envNames -}}{{- fail (printf "pgbackrest.extraEnv[%d]: duplicate env name %q" $i $n) -}}{{- end -}}
  {{- $envNames = append $envNames $n -}}
{{- end -}}
{{- end }}

{{- define "pg.pgpoolAdminSecretName" -}}
{{- if .Values.pgpool.admin.existingSecret.enabled }}
{{- required "pgpool.admin.existingSecret.name is required when pgpool.admin.existingSecret.enabled is true" .Values.pgpool.admin.existingSecret.name }}
{{- else }}
{{- include "pg.fullname" . }}-pgpool-admin
{{- end }}
{{- end }}

{{- define "pg.pgpoolAdminUsernameKey" -}}
{{- if .Values.pgpool.admin.existingSecret.enabled }}
{{- .Values.pgpool.admin.existingSecret.usernameKey }}
{{- else }}
{{- "username" }}
{{- end }}
{{- end }}

{{- define "pg.pgpoolAdminPasswordKey" -}}
{{- if .Values.pgpool.admin.existingSecret.enabled }}
{{- .Values.pgpool.admin.existingSecret.passwordKey }}
{{- else }}
{{- "password" }}
{{- end }}
{{- end }}

{{- define "pg.backupSecretName" -}}
{{- .Values.backup.existingSecret.name }}
{{- end }}

{{- define "pg.backupAccessKeyIdKey" -}}
{{- .Values.backup.existingSecret.accessKeyIdKey }}
{{- end }}

{{- define "pg.backupSecretAccessKeyKey" -}}
{{- .Values.backup.existingSecret.secretAccessKeyKey }}
{{- end }}

{{/*
Port implied by an S3 endpoint. Accepts host, host:port, or
scheme://host[:port]; an explicit port wins, otherwise the scheme
decides (http 80, anything else 443).
*/}}
{{- define "pg.s3EndpointPort" -}}
{{- $hostport := regexReplaceAll "^[a-zA-Z][a-zA-Z0-9+.-]*://" . "" -}}
{{- $hostport = splitList "/" $hostport | first -}}
{{- if regexMatch ":[0-9]+$" $hostport -}}
{{- splitList ":" $hostport | last -}}
{{- else if hasPrefix "http://" . -}}
80
{{- else -}}
443
{{- end -}}
{{- end }}

{{- /*
pg.agentEtcdPorts: the client ports the agent's etcd DCS actually dials, comma-joined and
deduplicated, for the NetworkPolicy egress rule (#298 review).

The rule used to hardcode 2379 while the endpoint the StatefulSet builds honours
`etcd.clientPort` -- and a BYO endpoint carries its own port in the URL. Set either to
anything else and every agent's etcd dial is dropped by the CNI: no node ever wins the
lease, the cluster comes up with no primary and no write-Service endpoint, and the only
symptom is a connection timeout in the agent log. Derive the ports from the same two
sources the endpoints come from so the policy cannot disagree with what is dialed.
*/ -}}
{{- define "pg.agentEtcdPorts" -}}
{{- $ports := list -}}
{{- $etcd := (.Values.ha).agent | default dict -}}
{{- $endpoints := (($etcd.dcs).etcd).endpoints | default list -}}
{{- if $endpoints -}}
{{- range $endpoints -}}
{{- $hostport := regexReplaceAll "^[a-zA-Z][a-zA-Z0-9+.-]*://" . "" -}}
{{- $hostport = splitList "/" $hostport | first -}}
{{- if regexMatch ":[0-9]+$" $hostport -}}
{{- $ports = append $ports (splitList ":" $hostport | last | int) -}}
{{- else -}}
{{- $ports = append $ports 2379 -}}
{{- end -}}
{{- end -}}
{{- else -}}
{{- $ports = append $ports ((.Values.etcd).clientPort | default 2379 | int) -}}
{{- end -}}
{{- uniq $ports | join "," -}}
{{- end }}

{{- define "pg.exporterPodSpec" -}}
# The exporter scrapes PostgreSQL only, never the Kubernetes API, so don't mount an SA token (#166).
automountServiceAccountToken: false
{{- with .Values.imagePullSecrets }}
imagePullSecrets:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.prometheusExporter.priorityClassName }}
priorityClassName: {{ . }}
{{- end }}
securityContext:
  {{- toYaml .Values.prometheusExporter.podSecurityContext | nindent 2 }}
initContainers:
  - name: init-config
    image: {{ include "pg.image" .Values.busyboxImage | quote }}
    imagePullPolicy: {{ .Values.busyboxImage.pullPolicy }}
    securityContext:
      {{- toYaml .Values.prometheusExporter.containerSecurityContext | nindent 6 }}
    command:
      - /bin/sh
      - -c
      - |
        # Placeholders sit inside single-quoted YAML scalars: double any
        # embedded quote, then splice byte-for-byte (sed replacement
        # corrupts values containing / & or \).
        SUB_USER=$(printf '%s' "$POSTGRES_USER" | sed "s/'/''/g")
        SUB_PASS=$(printf '%s' "$POSTGRES_PASSWORD" | sed "s/'/''/g")
        SUB_DB=$(printf '%s' "$POSTGRES_DATABASE" | sed "s/'/''/g")
        export SUB_USER SUB_PASS SUB_DB
        awk '
          function splice(s, ph, val,   out, i) {
            out = ""
            while (i = index(s, ph)) { out = out substr(s, 1, i - 1) val; s = substr(s, i + length(ph)) }
            return out s
          }
          { $0 = splice($0, "__POSTGRES_USER__", ENVIRON["SUB_USER"])
            $0 = splice($0, "__POSTGRES_PASSWORD__", ENVIRON["SUB_PASS"])
            $0 = splice($0, "__POSTGRES_DB__", ENVIRON["SUB_DB"])
            print }
        ' /config/postgres_exporter.yml > /etc/postgres_exporter/postgres_exporter.yml
        # URI userinfo cannot carry @ : / etc. raw and Kubernetes $(VAR)
        # expansion cannot encode, so the DSN is assembled here with every
        # credential byte percent-encoded (over-encoding is valid in URIs).
        enc() { printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n' | sed 's/../%&/g'; }
        ENC_USER=$(enc "$POSTGRES_USER")
        ENC_PASS=$(enc "$POSTGRES_PASSWORD")
        ENC_DB=$(enc "$POSTGRES_DATABASE")
        printf '%s' "{{ range $i := until (int (add .Values.postgresql.replicaCount 1)) }}{{ if $i }},{{ end }}postgresql://${ENC_USER}:${ENC_PASS}@{{ include "pg.fullname" $ }}-{{ $i }}.{{ include "pg.fullname" $ }}-headless:5432/${ENC_DB}?sslmode={{ $.Values.prometheusExporter.sslmode }}{{ if has $.Values.prometheusExporter.sslmode (list "verify-ca" "verify-full") }}&sslrootcert=/etc/postgres_exporter/tls/ca.crt{{ end }}{{ end }}" > /etc/postgres_exporter/dsn
    env:
{{- if .Values.prometheusExporter.monitoringUser.enabled }}
      # Scrape as the least-privilege pg_monitor role (created by the monitoring-user
      # hook Job), not the postgres superuser (#28).
      - name: POSTGRES_USER
        value: {{ .Values.prometheusExporter.monitoringUser.username | quote }}
      - name: POSTGRES_PASSWORD
        valueFrom:
          secretKeyRef:
            name: {{ include "pg.secretName" . }}
            key: {{ include "pg.secretMonitoringPasswordKey" . }}
{{- else }}
      - name: POSTGRES_USER
        valueFrom:
          secretKeyRef:
            name: {{ include "pg.secretName" . }}
            key: {{ include "pg.secretUsernameKey" . }}
      - name: POSTGRES_PASSWORD
        valueFrom:
          secretKeyRef:
            name: {{ include "pg.secretName" . }}
            key: {{ include "pg.secretPasswordKey" . }}
{{- end }}
      - name: POSTGRES_DATABASE
        valueFrom:
          secretKeyRef:
            name: {{ include "pg.secretName" . }}
            key: {{ include "pg.secretDatabaseKey" . }}
    resources:
      {{- include "pg.initResources" . | nindent 6 }}
    volumeMounts:
      - name: config
        mountPath: /config
      - name: exporter-config
        mountPath: /etc/postgres_exporter
      - name: tmp
        mountPath: /tmp
containers:
  - name: postgres-exporter
    image: {{ include "pg.image" .Values.prometheusExporter.image | quote }}
    imagePullPolicy: {{ .Values.prometheusExporter.image.pullPolicy }}
    securityContext:
      {{- toYaml .Values.prometheusExporter.containerSecurityContext | nindent 6 }}
    command:
      - /bin/sh
      - -c
      - |
        DATA_SOURCE_NAME="$(cat /etc/postgres_exporter/dsn)" exec /bin/postgres_exporter \
          --config.file=/etc/postgres_exporter/postgres_exporter.yml \
          --extend.query-path=/config/queries.yaml \
          --web.listen-address=:9116 \
          --web.telemetry-path=/metrics \
          --log.level=info
    ports:
      - name: metrics
        containerPort: 9116
        protocol: TCP
    livenessProbe:
      httpGet:
        # /metrics (not the always-200 landing page /) so the probe fails on a broken
        # scrape pipeline -- a queries.yaml/collector regression returns 500 here while
        # / stays 200 (#146). A DB outage returns 200 + pg_up 0, so this does not flap.
        path: /metrics
        port: metrics
      initialDelaySeconds: 10
      periodSeconds: 10
      timeoutSeconds: 5
      failureThreshold: 3
    readinessProbe:
      httpGet:
        # /metrics (not the always-200 landing page /) so the probe fails on a broken
        # scrape pipeline -- a queries.yaml/collector regression returns 500 here while
        # / stays 200 (#146). A DB outage returns 200 + pg_up 0, so this does not flap.
        path: /metrics
        port: metrics
      initialDelaySeconds: 5
      periodSeconds: 10
      timeoutSeconds: 5
      failureThreshold: 3
    resources:
      {{- toYaml .Values.prometheusExporter.resources | nindent 6 }}
    volumeMounts:
      - name: exporter-config
        mountPath: /etc/postgres_exporter
      # queries.yaml carries no credential placeholders, so it is read
      # straight from the configmap instead of the init-processed copy
      - name: config
        mountPath: /config
      - name: tmp
        mountPath: /tmp
{{- if and .Values.postgresql.tls.enabled (has .Values.prometheusExporter.sslmode (list "verify-ca" "verify-full")) }}
      # CA to verify the PostgreSQL server cert under sslmode=verify-* (#110).
      - name: postgresql-tls
        mountPath: /etc/postgres_exporter/tls
        readOnly: true
{{- end }}
volumes:
  - name: config
    configMap:
      name: {{ include "pg.fullname" . }}-postgres-exporter
  - name: exporter-config
    emptyDir:
      sizeLimit: 16Mi
  - name: tmp
    emptyDir:
      sizeLimit: 64Mi
{{- if and .Values.postgresql.tls.enabled (has .Values.prometheusExporter.sslmode (list "verify-ca" "verify-full")) }}
  - name: postgresql-tls
    secret:
      secretName: {{ .Values.postgresql.tls.existingSecret | quote }}
      # Project only the (public) CA at a world-readable mode (#204). Secret-volume
      # files are owned root:root; the exporter runs as a non-root UID with no fsGroup,
      # so the previous 0400 left ca.crt unreadable (sslmode=verify-* scrapes failed with
      # "permission denied", pg_up=0). The exporter verifies the server cert with ca.crt
      # only -- it needs neither tls.crt nor the server private key tls.key, so neither is
      # mounted.
      items:
        - key: ca.crt
          path: ca.crt
      defaultMode: 0444
{{- end }}
{{- end }}

{{- /*
pg.validateHaImageGeneration -- refuse a 1.x HA image pin on a 2.0.0 chart (#298 review).

Chart 2.0.0 and the HA image are versioned together and are NOT interchangeable across the
major. The chart's repmgr-init container now passes only PG_MAJOR, because 2.x's
`entrypoint.sh init` reads only that; a 1.x image's init mode execs init-repmgr.sh, which begins
with ${HEADLESS_SERVICE:?} and ${REPMGR_PASSWORD:?} and so exits non-zero on the unset-variable
expansion. The result is Init:CrashLoopBackOff on every pod at once -- the whole cluster down,
after an upgrade helm accepted silently.

That combination is reachable rather than hypothetical: ha.image keeps honouring the repmgr.*
alias, and the 2.0.0 CHANGELOG says the frozen cagriekin/repmgr pins keep resolving -- true of
the REGISTRY, but not of this chart. Nothing cross-checked the artifact's generation against the
chart's expectations, which is exactly the apply-time failure invariant 4 says to convert into a
render-time one.

Detected on the 1.x tag SCHEME, `trixie-<repmgr-version>-<n>`, the only shape ever published for
those images and one that cannot collide with the current `<chart-version>-pg<major>` scheme.
Deliberately narrow: a private mirror with arbitrary tags is not second-guessed (nothing
distinguishes a mirrored 2.x tag from anything else), and a digest pin is not inspected either.
This catches the mistake an upgrade actually makes -- carrying the old values file forward.
*/ -}}
{{- define "pg.validateHaImageGeneration" -}}
{{- if .Values.ha.enabled -}}
{{- $tag := (.Values.ha.image).tag | default "" | toString -}}
{{- /* The REPOSITORY is checked as well as the tag (#298 review), because the commonest
       half-carried pin sets only the repository. `repmgr.image: {repository: cagriekin/repmgr,
       pullPolicy: Always}` -- an air-gapped mirror path, or any 1.x values file that never
       pinned a tag -- merges through the alias into ha.image.repository while ha.image.tag
       stays at the 2.0.0 default, and the render was CLEAN: every workload came out as
       `cagriekin/repmgr:2.0.0-pg18`, a coordinate that has never existed and never will
       (cagriekin/repmgr is frozen at its last trixie- tag), so every pod goes ImagePullBackOff
       after an upgrade helm accepted. With the bundled etcd it was worse: the only error was
       pg.validateEtcdBootstrapImage saying "set etcd.rbac.bootstrapImage to the same values as
       ha.image", and following that remediation pinned BOTH workloads to the missing image.
       Matched on the repository's last path segment so a mirror (registry.internal/foo/repmgr)
       is caught too; the escape hatch is the same one the tag check offers -- retag. */ -}}
{{- $repo := (.Values.ha.image).repository | default "" | toString -}}
{{- if regexMatch "(^|/)repmgr$" $repo -}}
{{- fail (printf "ha.image.repository=%q is the 1.x image (cagriekin/repmgr), and chart 2.0.0 cannot run it: the repmgr-init container passes only PG_MAJOR, while a 1.x image's `entrypoint.sh init` runs init-repmgr.sh and hard-fails on the unset HEADLESS_SERVICE and REPMGR_PASSWORD -- every pod would go Init:CrashLoopBackOff at once. That registry is also frozen at its last `trixie-` tag, so leaving the repository behind while ha.image.tag moves to the 2.x scheme renders %s:%s, an image that does not exist, and every pod goes ImagePullBackOff instead. Pin the 2.x HA image: ha.image.repository=cagriekin/pg-ha and ha.image.tag=<chart-version>-pg<major> (e.g. 2.0.0-pg18, matching ha.image.majorVersion), and move etcd.rbac.bootstrapImage to the same reference. If you are pinning a private mirror of the 2.x image, name it something other than `.../repmgr`." $repo $repo ($tag | default "<unset>")) -}}
{{- end -}}
{{- if hasPrefix "trixie-" $tag -}}
{{- fail (printf "ha.image.tag=%q is a 1.x image tag (the `trixie-<repmgr-version>-<n>` scheme), and chart 2.0.0 cannot run it: the repmgr-init container passes only PG_MAJOR, while a 1.x image's `entrypoint.sh init` runs init-repmgr.sh and hard-fails on the unset HEADLESS_SERVICE and REPMGR_PASSWORD -- every pod would go Init:CrashLoopBackOff at once. Pin the 2.x HA image instead: ha.image.repository=cagriekin/pg-ha and ha.image.tag=<chart-version>-pg<major> (e.g. 2.0.0-pg18, matching ha.image.majorVersion), and move etcd.rbac.bootstrapImage to the same reference. If you are pinning a private mirror of the 2.x image, retag it without the `trixie-` prefix." $tag) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /*
pg.agentScrapeMs -- validates the agent ServiceMonitor's interval and scrapeTimeout and renders
"<intervalMs>,<timeoutMs>". Called from agent-servicemonitor.yaml (so the guard follows the object
it protects, whether or not the PrometheusRule renders) and from pg.leaderSampleMaxAge.

intervalMs 0 = unknown: the ServiceMonitor is off, or its interval is a zero duration (empty, 0,
"0", "0s", ...) or null, which leaves the scrape interval to Prometheus's global default, a value
this chart cannot see; the ServiceMonitor omits such a field the same way.
timeoutMs is the bound on a scrape's duration: a zero or null scrapeTimeout means Prometheus's
global scrape_timeout capped at the interval. The global value (10s by default) can be raised in
the Prometheus config, which this chart cannot see, so the only bound it can prove is the cap:
the interval. Assuming 10s would derive a window too small for a raised global timeout, and the
alert could then never fire during a real split-brain.
A scrapeTimeout longer than the interval fails: Prometheus rejects that scrape config, and the
agent would never be scraped. With the interval unknown the ServiceMonitor omits scrapeTimeout
too (agent-servicemonitor.yaml): a timeout cannot be checked against a global interval the chart
cannot see, and Prometheus rejects the whole config when the timeout exceeds it, while an
omitted timeout is the global one, which Prometheus caps at the interval.
*/ -}}
{{- define "pg.agentScrapeMs" -}}
{{- $sm := (.Values.ha.agent.monitoring | default dict).serviceMonitor | default dict -}}
{{- $ivMs := 0 -}}
{{- $toMs := 0 -}}
{{- if $sm.enabled -}}
{{- $iv := $sm.interval | default "" | toString | trim -}}
{{- $ivMs = include "pg.promDurationMs" (dict "key" "ha.agent.monitoring.serviceMonitor.interval" "value" $iv) | atoi -}}
{{- $to := $sm.scrapeTimeout | default "" | toString | trim -}}
{{- $toMs = include "pg.promDurationMs" (dict "key" "ha.agent.monitoring.serviceMonitor.scrapeTimeout" "value" $to) | atoi -}}
{{- if and (gt $ivMs 0) (gt $toMs $ivMs) -}}
{{- fail (printf "ha.agent.monitoring.serviceMonitor.scrapeTimeout %q is longer than serviceMonitor.interval %q. Prometheus rejects a scrape config whose timeout exceeds its interval, so the agent would never be scraped. Set scrapeTimeout to at most the interval (lowering the interval below the 10s default timeout needs scrapeTimeout lowered with it, e.g. scrapeTimeout %q), or raise the interval." $to $iv $iv) -}}
{{- end -}}
{{- if eq $toMs 0 -}}{{- $toMs = $ivMs -}}{{- end -}}
{{- end -}}
{{- printf "%d,%d" $ivMs $toMs -}}
{{- end -}}

{{- /*
pg.leaderSampleMaxAge -- the freshness cutoff, in whole seconds, of PGHAAgentMultipleLeaders, or
"" when the rule must stay unfiltered (#408). Called from agent-prometheusrule.yaml, so it only
runs where the rule renders. The rule's `for:` hold equals the cutoff.

Why a cutoff at all: a Prometheus that was itself down across a failover writes no staleness
marker for the old leader, so its last is_leader=1 is returned for the 5m lookback beside the new
leader's 1 and the rule reads two leaders.

Why the hold equals the cutoff: right after a failover the old leader's last sample still counts
for up to the cutoff, so the sum can read 2 for up to that long; a shorter hold pages on that
overlap. A real split-brain, where both agents keep reporting fresh 1s, holds indefinitely and
still fires. The hold is the alert's detection delay, so the cutoff is kept as small as is safe.

The rule reads last_over_time(is_leader[cutoff]): each agent's newest real sample inside the
window. A range selector skips staleness markers, so one failed or timed-out scrape of a live
agent does not drop it from the sum (an instant selector would, for one evaluation, and that
resets a long hold), while an agent with no sample for the whole window drops out.

The bounds, in seconds:
  floor: more than 2 x interval + scrapeTimeout (when the interval is known). The newest sample
    can be up to interval + scrapeTimeout old at query time (stamped when the scrape STARTS,
    landing when it ends); after one failed or late scrape the newest real sample is up to one
    more interval older. A window that does not cover that lets the sum drop below 2 during a
    REAL split-brain, every drop resets the hold, and the alert may never fire -- a dead alert
    that reads as coverage. Strictly more, because the window is open at its old end.
  floor 60: the hold was 1m before the cutoff existed; a smaller cutoff buys nothing and is far
    more likely a typo (9 for 90) than a scrape interval of a few seconds.
  ceiling below 300: Prometheus's default lookback is 5m, and a cutoff at or past it filters
    nothing while still stretching the hold.

leaderSampleMaxAgeSeconds 0 (the default) = derive max(60, 2 x interval + scrapeTimeout + 1s) from
  the agent ServiceMonitor. With the interval unknown, or a derived value at or past the ceiling,
  there is nothing safe to derive, and the rule renders UNFILTERED with a 1m hold, exactly as in
  2.9.0 -- never a guessed cutoff for an operator-owned PodMonitor or scrape config.
leaderSampleMaxAgeSeconds > 0 = an explicit cutoff, held to the bounds above. It needs a known
  interval: with the interval unknown (ServiceMonitor off, or a zero interval) the floor cannot be
  checked, and a window under the real scrape's floor is a dead alert, so the render fails rather
  than trust it.

An absent or nulled key fails only where the value is used (an explicit cutoff cannot be absent,
so: the interval is known), per the #367 rule against a hidden copy of the default; with the
interval unknown the rule is the 2.9.0 one either way, so `--reuse-values` from 2.9.0 renders.
*/ -}}
{{- define "pg.leaderSampleMaxAge" -}}
{{- $rule := (.Values.ha.agent.monitoring | default dict).prometheusRule | default dict -}}
{{- $scrape := splitList "," (include "pg.agentScrapeMs" .) -}}
{{- $ivMs := index $scrape 0 | atoi -}}
{{- $toMs := index $scrape 1 | atoi -}}
{{- $minMs := add (mul $ivMs 2) $toMs -}}
{{- $missing := or (not (hasKey $rule "leaderSampleMaxAgeSeconds")) (kindIs "invalid" $rule.leaderSampleMaxAgeSeconds) -}}
{{- if and $missing (gt $ivMs 0) -}}
{{- fail "ha.agent.monitoring.prometheusRule.leaderSampleMaxAgeSeconds is missing. The chart's values.yaml sets it (0, derive from the agent ServiceMonitor interval), so either it was nulled, or this is `helm upgrade --reuse-values` from a chart version that predates the key (Helm then renders on the OLD chart's values.yaml; use --reset-then-reuse-values). Set it to 0, or drop the override." -}}
{{- end -}}
{{- if not $missing -}}
{{- $age := $rule.leaderSampleMaxAgeSeconds -}}
{{- if or (not (or (kindIs "int" $age) (kindIs "int64" $age) (kindIs "float64" $age))) (ne (float64 $age) (floor (float64 $age))) (lt (float64 $age) 0.0) -}}
{{- fail (printf "ha.agent.monitoring.prometheusRule.leaderSampleMaxAgeSeconds must be a whole number of seconds, 0 or more, got %v. Use 0 to derive it from the agent ServiceMonitor interval." $age) -}}
{{- end -}}
{{- $age = int64 $age -}}
{{- if eq $age 0 -}}
{{- if gt $ivMs 0 -}}
{{- $derived := max 60 (add (div $minMs 1000) 1) -}}
{{- if lt $derived 300 -}}{{- $derived -}}{{- end -}}
{{- end -}}
{{- else -}}
{{- if or (lt $age 60) (ge $age 300) -}}
{{- fail (printf "ha.agent.monitoring.prometheusRule.leaderSampleMaxAgeSeconds is %d; an explicit cutoff must be from 60 to 299 seconds. It is also the alert's hold: below 60 it is most likely a typo and buys nothing over the 1m hold, and at or past Prometheus's default 5m lookback it filters nothing while delaying the page. Use 0 to derive it from the agent ServiceMonitor interval, or e.g. 90 for a 30s scrape interval." $age) -}}
{{- end -}}
{{- if eq $ivMs 0 -}}
{{- fail (printf "ha.agent.monitoring.prometheusRule.leaderSampleMaxAgeSeconds is %d, but the chart cannot see the agent's scrape interval: the agent ServiceMonitor (ha.agent.monitoring.serviceMonitor) is off, or its interval is unset or zero, which leaves it to Prometheus's global config. An explicit window is only safe above 2 x interval + scrapeTimeout of the real scrape; below that the count drops during a real split-brain, which resets the hold, and the alert never fires while reading as coverage. Enable the agent ServiceMonitor with an explicit interval, or set leaderSampleMaxAgeSeconds to 0 to keep the unfiltered rule." $age) -}}
{{- end -}}
{{- if le (mul $age 1000) $minMs -}}
{{- fail (printf "ha.agent.monitoring.prometheusRule.leaderSampleMaxAgeSeconds (%d) must be greater than 2x the agent scrape interval plus its scrape timeout: 2 x %vs + %vs = %vs, from serviceMonitor.interval and scrapeTimeout (an unset scrapeTimeout counts as the interval: Prometheus caps its global default there, and the chart cannot see the global value). The newest is_leader sample can be up to interval + scrapeTimeout old when queried, and one failed or late scrape adds another interval; a smaller window lets the count drop below 2, which resets the alert's hold, so it may never fire during a real split-brain. Set it to 0 to derive it, raise it, or shorten the interval." $age (divf $ivMs 1000.0) (divf $toMs 1000.0) (divf $minMs 1000.0)) -}}
{{- end -}}
{{- $age -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /*
pg.promDurationMs -- parses a Prometheus duration (the Prometheus Operator's ServiceMonitor
pattern: whole numbers, units y w d h m s ms in that order) into milliseconds, rendered as a
string for `atoi`. "" and "0" are 0; the caller decides whether 0 is acceptable. Anything else,
or anything over 24h (a scrape duration past that is a typo, and an unbounded one would wrap
int64), fails naming `key`.
*/ -}}
{{- define "pg.promDurationMs" -}}
{{- $v := .value -}}
{{- if not (regexMatch "^(|0|([0-9]+y)?([0-9]+w)?([0-9]+d)?([0-9]+h)?([0-9]+m)?([0-9]+s)?([0-9]+ms)?)$" $v) -}}
{{- fail (printf "%s %q is not a Prometheus duration. Use whole numbers with units in the order y w d h m s ms, e.g. \"30s\" or \"1m30s\"." .key $v) -}}
{{- end -}}
{{- $ms := 0 -}}
{{- $mult := dict "ms" 1 "s" 1000 "m" 60000 "h" 3600000 "d" 86400000 "w" 604800000 "y" 31536000000 -}}
{{- range $tok := regexFindAll "[0-9]+(ms|y|w|d|h|m|s)" $v -1 -}}
{{- /* Once over 24h, later terms are skipped rather than `break`ing: break/continue in a
       range need Go 1.18 text/template, and _helpers.tpl is parsed on every render. */ -}}
{{- if le $ms 86400000 -}}
{{- $digits := regexReplaceAll "^0+" (regexFind "^[0-9]+" $tok) "" -}}
{{- $u := regexReplaceAll "^[0-9]+" $tok "" -}}
{{- /* Bound each term before converting and multiplying, so a huge count can neither
       overflow atoi (which would read as 0) nor wrap int64. Ten or more significant digits
       is over 24h in every unit, the smallest being 1000000000ms. */ -}}
{{- if gt (len $digits) 9 -}}
{{- $ms = 86400001 -}}
{{- else -}}
{{- $n := $digits | default "0" | atoi -}}
{{- if gt $n (div 86400000 (index $mult $u)) -}}
{{- $ms = 86400001 -}}
{{- else -}}
{{- $ms = add $ms (mul $n (index $mult $u)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if gt $ms 86400000 -}}
{{- fail (printf "%s %q is longer than 24h, which is not a usable scrape duration. Use e.g. \"30s\" or \"1m\"." .key $v) -}}
{{- end -}}
{{- $ms -}}
{{- end -}}

{{- /*
pg.validateEtcdBootstrapImage -- the bundled etcd's RBAC-bootstrap Job runs `pg-ha-agent
rbac-bootstrap`, so it must run the SAME image as the database pods. pg/values.yaml pins
etcd.rbac.bootstrapImage to match ha.image and its comment says to keep them in lockstep --
but nothing enforced it, so the next image bump would silently reintroduce the drift this
change fixed by hand (#291 review). Verified drift: setting ha.image to
cagriekin/pg-ha:2.0.0-pg18 rendered the database pods on the new image and the bootstrap Job
still on cagriekin/repmgr:trixie-5.5.0-33 -- one agent build writing the etcd RBAC that a
different build then authenticates against.

Only checked when the bundled etcd is enabled: with an external etcd the Job never renders and
a stale pin there is inert. A mismatch fails rather than auto-following, because silently
overriding a subchart value the operator set is worse than naming the two keys that disagree --
and a legitimate BYO case (an air-gapped mirror holding only one of the two) has to be theirs
to acknowledge, not the chart's to assume.
*/ -}}
{{- define "pg.validateEtcdBootstrapImage" -}}
{{- if (.Values.etcd).enabled -}}
{{- $ha := .Values.ha.image | default dict -}}
{{- $boot := ((.Values.etcd).rbac).bootstrapImage | default dict -}}
{{- /* The DIGEST is part of the reference (#298 review). Both dicts carry one, pg.haImage
       renders it, and etcd/templates/rbac-bootstrap-job.yaml renders it too -- so comparing
       repository:tag alone let the exact supply-chain pin the digest exists for slip through:
       ha.image.digest set and etcd.rbac.bootstrapImage.digest left empty renders CLEAN while
       the database pods run the pinned build and the bootstrap Job runs whatever the mutable
       tag currently resolves to. That is precisely "one agent build writing the etcd RBAC that
       a different build then authenticates against", reached through the guard rather than
       around it. Same shape in reverse when only the bootstrap image is pinned. */ -}}
{{- $haDigest := ($ha.digest | default "") | toString -}}
{{- $bootDigest := ($boot.digest | default "") | toString -}}
{{- /* A NON-STRING tag or digest is refused HERE, before the comparison, not left to pg.image
       (#298 review). This guard renders from statefulset.yaml line 34, ahead of every
       pg.image call, so coercing the halves and comparing anyway made an unquoted
       `ha.image.tag: 2.0` come out as the mismatch message printing `cagriekin/pg-ha:2` -- a
       coordinate no values file ever wrote -- and instructing the operator to copy it onto
       etcd.rbac.bootstrapImage. That is the same wrong-remediation trap
       pg.validateHaImageGeneration was added for: the operator obeys, pins BOTH workloads to a
       tag that was never theirs, and only then meets pg.image's type refusal. Name the real
       defect first. Sorted key order out of `dict` keeps the message deterministic. */ -}}
{{- range $imgKey, $imgVal := dict "ha.image.tag" $ha.tag "ha.image.digest" $ha.digest "etcd.rbac.bootstrapImage.tag" $boot.tag "etcd.rbac.bootstrapImage.digest" $boot.digest -}}
{{- if and $imgVal (not (kindIs "string" $imgVal)) -}}
{{- fail (printf "%s is %v, a %s and not a string: an image reference is text, and an unquoted YAML scalar is a number -- `2.0` arrives here as 2 and `2.10` as 2.1, so the value printed above may ALREADY have lost digits. Quote the value you actually meant (%s: \"...\"); on the command line shell quotes are not enough (helm types `--set %s=2` as a number regardless) -- use --set-string." $imgKey $imgVal (kindOf $imgVal) $imgKey $imgKey) -}}
{{- end -}}
{{- end -}}
{{- /* Both halves are strings by here; `default ""` still covers an absent key. */ -}}
{{- $haRef := printf "%s:%s" ($ha.repository | default "" | toString) ($ha.tag | default "") -}}
{{- $bootRef := printf "%s:%s" ($boot.repository | default "" | toString) ($boot.tag | default "") -}}
{{- if $haDigest -}}{{- $haRef = printf "%s@%s" $haRef $haDigest -}}{{- end -}}
{{- if $bootDigest -}}{{- $bootRef = printf "%s@%s" $bootRef $bootDigest -}}{{- end -}}
{{- if ne $haRef $bootRef -}}
{{- fail (printf "etcd.rbac.bootstrapImage (%s) must match ha.image (%s): the bundled etcd's RBAC-bootstrap Job runs `pg-ha-agent rbac-bootstrap` from that image, so a mismatch has one agent build writing the etcd RBAC that a different build then authenticates against. Set etcd.rbac.bootstrapImage.repository, .tag AND .digest to the same values as ha.image.repository, .tag and .digest -- all three move together on every image bump, and the digest is part of this comparison (a digest pinned on one side and left empty on the other is a mismatch even when repository and tag are identical). If you genuinely need different images (an air-gapped mirror holding only one), use an external etcd instead: leave etcd.enabled=false and point ha.agent.dcs.etcd.endpoints at your own cluster." $bootRef $haRef) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /*
pg.durationMs -- a Go duration string as a number of milliseconds, or "" when the string is not
a Go duration. Exists only for pg.validateLeaseTimings below.

The grammar mirrors time.ParseDuration deliberately, because BOTH directions of divergence are
bugs and this helper has now had one of each (#291 review):

  - too permissive => the guard skips input the agent will reject, and the render-clean /
    CrashLoopBackOff outcome the guard exists to prevent happens anyway. `lower` was here once,
    which made "15S" and "1M30S" parse; Go's units are case-SENSITIVE, so both are errors.
  - too strict => the guard rejects input the agent accepts, turning a working 1.x value into a
    hard render failure on upgrade. ".5s" and "+15s" are valid Go durations and were refused.

So: an optional leading sign (Go allows one, at the front only), then one or more
<number><unit> pairs, where the number may omit either side of the decimal point (".5", "5.",
"5.5", "5") and the unit is one of Go's, including both spellings of microseconds -- "us",
U+00B5 "µs" and U+03BC "μs", all three of which time.ParseDuration takes.

An empty string is NOT a duration ("" is an error in Go), and reporting "" for it is correct
here -- but the caller must be careful not to have replaced it with a default first.
*/ -}}
{{- define "pg.durationMs" -}}
{{- $d := . | toString | trim -}}
{{- $num := "([0-9]+(\\.[0-9]*)?|\\.[0-9]+)" -}}
{{- $unit := "(ns|us|µs|μs|ms|s|m|h)" -}}
{{- $pair := printf "%s%s" $num $unit -}}
{{- if regexMatch (printf "^[+-]?(%s)+$" $pair) $d -}}
{{- $sign := 1.0 -}}
{{- $body := $d -}}
{{- if hasPrefix "-" $d -}}{{- $sign = -1.0 -}}{{- $body = trimPrefix "-" $d -}}
{{- else if hasPrefix "+" $d -}}{{- $body = trimPrefix "+" $d -}}
{{- end -}}
{{- $total := 0.0 -}}
{{- range $tok := regexFindAll $pair $body -1 -}}
{{- $mult := 0.0 -}}
{{- if hasSuffix "ms" $tok -}}{{- $mult = 1.0 -}}
{{- else if hasSuffix "ns" $tok -}}{{- $mult = 0.000001 -}}
{{- else if or (hasSuffix "us" $tok) (hasSuffix "µs" $tok) (hasSuffix "μs" $tok) -}}{{- $mult = 0.001 -}}
{{- else if hasSuffix "h" $tok -}}{{- $mult = 3600000.0 -}}
{{- else if hasSuffix "m" $tok -}}{{- $mult = 60000.0 -}}
{{- else if hasSuffix "s" $tok -}}{{- $mult = 1000.0 -}}
{{- end -}}
{{- $n := regexFind (printf "^%s" $num) $tok -}}
{{- /* float64 cannot cast "5." or ".5" -- Go's duration grammar allows either side of the
       point to be omitted, so pad both ends before casting. Without this, "5.s" (a valid 5s)
       cast to 0 and then failed the ORDERING check, which is a confusing error for a value
       that is not actually wrong. */ -}}
{{- if hasPrefix "." $n -}}{{- $n = printf "0%s" $n -}}{{- end -}}
{{- if hasSuffix "." $n -}}{{- $n = printf "%s0" $n -}}{{- end -}}
{{- $total = addf $total (mulf (float64 $n) $mult) -}}
{{- end -}}
{{- mulf $total $sign -}}
{{- end -}}
{{- end -}}

{{- /*
pg.haAgentDuration -- the value of one ha.agent duration key, as set, for both readers: the
pg.validateLeaseTimings guard and the agent env in statefulset.yaml, so the two can never
diverge.

An explicitly-set empty string is returned as "", NOT collapsed into a default.
`$agent.x | default "15s"` does collapse it, which is how an empty leaseDuration used to be
validated as 15s while statefulset.yaml emitted `value: ""` -- and Go rejects "", so config.Load
fail-fasts and every pod CrashLoopBackOffs after a clean render (#291 review). hasKey is the
distinction `default` cannot make; "" then fails the guard as "not a Go duration".

An ABSENT key fails the render (#367). It used to fall back to a default written into each call
site, a second and third copy of values.yaml's that had to agree by hand, and a key removed with
`--set ha.agent.<key>=null` (Helm deletes a nulled key) or nulled in a values file rendered
silently on that hidden copy. values.yaml is now the only default. `fail`, not `required`:
`required` rejects "" too, which would swap the explicit-empty message for this one.
A key present with a nil value counts as absent: Helm deletes a nulled ha.agent key, but a
nulled repmgr.agent alias key survives as nil and pg.normalizeValues' mergeOverwrite copies it
over the ha.agent value, which toString would report as the non-duration "<nil>".
`helm upgrade --reuse-values` also lands here for a key newer than the release's chart
(saturationGrace, 2.5.0): Helm renders on the OLD chart's values.yaml, so the message names
--reset-then-reuse-values. The env name in the message is the key in SCREAMING_SNAKE, the same
spelling statefulset.yaml emits, so no second key->env table has to agree with it.
*/ -}}
{{- define "pg.haAgentDuration" -}}
{{- $agent := index . 0 -}}
{{- $key := index . 1 -}}
{{- if and (hasKey $agent $key) (not (kindIs "invalid" (index $agent $key))) -}}
{{- index $agent $key | toString -}}
{{- else -}}
{{- fail (printf "ha.agent.%s is missing. The chart's values.yaml sets it, so either it was removed -- `--set ha.agent.%s=null` deletes the key, and so does a values file that sets it to null, under ha.agent or the deprecated repmgr.agent alias -- or this is `helm upgrade --reuse-values` from a chart version that predates the key (Helm then renders on the OLD chart's values.yaml; use --reset-then-reuse-values). The agent reads it as %s and the chart supplies no hidden fallback. Set it to a Go duration, e.g. \"15s\", or drop the override to get the chart's value (#367)." $key $key ($key | snakecase | upper)) -}}
{{- end -}}
{{- end -}}

{{- define "pg.validateLeaseTimings" -}}
{{- /* HA mode only, matching pg.validateSyncReplicationSlots* (#298 review). Standalone
       (ha.enabled=false) renders no agent at all -- no Lease, no leaderelection, no env
       carrying these values -- so a leftover ha.agent.* timing there configures nothing and
       must not block the install. It did: a 1.x values file switching to standalone while
       still carrying `repmgr.agent.leaseDuration: 15` (a bare int -- inert and accepted on 1.x,
       which had no such validator) failed the render outright, a hard upgrade blocker over a
       key no rendered object reads. The sibling validators state this scoping rule explicitly;
       this one simply predated it. */ -}}
{{- if ne (include "pg.agentMode" .) "true" -}}
{{- else -}}
{{- $agent := .Values.ha.agent | default dict -}}
{{- /* Every ha.agent key the agent parses with time.ParseDuration, not just the ordering
       triple: config.Load treats them all the same way, so an unparseable reconcileInterval
       refuses the boot exactly like an unparseable leaseDuration (#291 review). values.yaml
       holds the only default; an absent key fails here, naming it (#367). */ -}}
{{- $durations := list
      (list "leaseDuration"     (include "pg.haAgentDuration" (list $agent "leaseDuration")))
      (list "renewDeadline"     (include "pg.haAgentDuration" (list $agent "renewDeadline")))
      (list "retryPeriod"       (include "pg.haAgentDuration" (list $agent "retryPeriod")))
      (list "reconcileInterval" (include "pg.haAgentDuration" (list $agent "reconcileInterval")))
      (list "saturationGrace"   (include "pg.haAgentDuration" (list $agent "saturationGrace"))) -}}
{{- /* First: is each one a duration at all? A non-duration is a HARD failure, not a skip --
       time.ParseDuration rejects `15`, `20 s`, `15S` and ``, so the agent would refuse to start
       and every pod would CrashLoopBackOff after a clean render (#291 review). */ -}}
{{- range $entry := $durations -}}
{{- if eq (include "pg.durationMs" (index $entry 1)) "" -}}
{{- fail (printf "ha.agent.%s is %q, which is not a Go duration: it needs a unit, no spaces, and lower-case units, e.g. \"15s\", \"500ms\", \"1m30s\". Note the units are case-SENSITIVE (\"15S\" is an error) and an empty value is not a duration either. The agent parses this with time.ParseDuration and refuses to start if it fails, so an unparseable value renders cleanly and then CrashLoopBackOffs every postgresql pod with no primary." (index $entry 0) (index $entry 1)) -}}
{{- end -}}
{{- end -}}
{{- $sgRaw := index (index $durations 4) 1 -}}
{{- if le (float64 (include "pg.durationMs" $sgRaw)) 0.0 -}}
{{- fail (printf "ha.agent.saturationGrace is %q: it must be a positive duration. It bounds how long a primary refusing connections at max_connections still counts as alive; the agent refuses a non-positive value at startup." $sgRaw) -}}
{{- end -}}
{{- $ldRaw := index (index $durations 0) 1 -}}
{{- $rdRaw := index (index $durations 1) 1 -}}
{{- $rpRaw := index (index $durations 2) 1 -}}
{{- $ld := float64 (include "pg.durationMs" $ldRaw) -}}
{{- $rd := float64 (include "pg.durationMs" $rdRaw) -}}
{{- $rp := float64 (include "pg.durationMs" $rpRaw) -}}
{{- /* Ordering first, then client-go's JitterFactor bound -- the same precedence config.Load
       uses, so a triple that breaks both gets the message for the commoner mistake (#298
       review). The jitter bound is NOT implied by the ordering: leaderelection requires
       renewDeadline > 1.2 * retryPeriod, so 15s/12s/10s passed this validator, rendered clean,
       and then CrashLoopBackOffed every postgresql pod at once with no primary -- precisely the
       class this guard exists to prevent, on the one inequality it did not carry. */ -}}
{{- if not (and (gt $ld $rd) (gt $rd $rp)) -}}
{{- fail (printf "ha.agent lease timings must satisfy leaseDuration > renewDeadline > retryPeriod, but got leaseDuration=%s renewDeadline=%s retryPeriod=%s. client-go's leader election requires it and the agent refuses to start otherwise, so this would render cleanly and then CrashLoopBackOff every postgresql pod at once with no primary. If these came from two different values files, check for a MIXTURE of the deprecated repmgr.agent.* spelling and the canonical ha.agent.* one: where a key is set under both names the repmgr.* value wins, so one timing can come from a 1.x file while the other two come from a newer -f, producing a triple neither file contains. Set all three under the same name (ha.agent.*), or delete the repmgr.agent.* copies." $ldRaw $rdRaw $rpRaw) -}}
{{- else if le $rd (mulf $rp 1.2) -}}
{{- fail (printf "ha.agent.renewDeadline is %s and ha.agent.retryPeriod is %s, but client-go's leader election requires renewDeadline > 1.2 x retryPeriod -- it reserves a jitter margin on every renewal attempt -- so the agent refuses to start even though the ordering above is satisfied. Raise renewDeadline above %s, or lower retryPeriod below %s (keeping leaseDuration > renewDeadline > retryPeriod)." $rdRaw $rpRaw (printf "%.0fms" (mulf $rp 1.2)) (printf "%.0fms" (divf $rd 1.2))) -}}
{{- end -}}
{{- /* The etcd backend adds a floor of its own: its lease TTL is whole seconds, so config.go
       requires LEASE_DURATION >= 5s there. Same failure shape as above -- valid ordering, clean
       render, refused boot -- so it belongs in the same guard (#291 review). */ -}}
{{- if and (eq (($agent.dcs).backend | default "kubernetes") "etcd") (lt $ld 5000.0) -}}
{{- fail (printf "ha.agent.leaseDuration is %s, but the etcd DCS backend requires at least 5s: its lease TTL is expressed in whole seconds, so the agent refuses to start below that (and would CrashLoopBackOff every pod after a clean render). Raise leaseDuration to 5s or more -- keeping leaseDuration > renewDeadline > retryPeriod -- or use ha.agent.dcs.backend: kubernetes." $ldRaw) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "pg.validateListenAddresses" -}}
{{- /* postgresql.configuration renders into conf.d/custom.conf, which sorts after the
       postgresql.conf the bootstrap wrote, so it can override listen_addresses='*'. Loopback
       must stay in it: the startup and readiness probes ask pg_isready over 127.0.0.1 (#350)
       and the agent's own self-connection dials 127.0.0.1:5432 -- a list without it renders a
       pod that is never Ready and an agent that cannot see its own postmaster. IPv4 loopback
       specifically: PostgreSQL binds AF_INET6 sockets with IPV6_V6ONLY, so '::' or '::1'
       alone never answers 127.0.0.1 and must fail here too ('localhost' resolves to both
       families; '0.0.0.0' is IPv4-any). Case-insensitive key match, like the
       shared_preload_libraries scan above. */ -}}
{{- range $k, $v := (.Values.postgresql.configuration | default dict) -}}
{{- if eq (lower ($k | toString)) "listen_addresses" -}}
{{- $ok := false -}}
{{- range $addr := splitList "," ($v | toString) -}}
{{- if has (lower (trim $addr)) (list "*" "0.0.0.0" "localhost" "127.0.0.1") -}}{{- $ok = true -}}{{- end -}}
{{- end -}}
{{- if not $ok -}}
{{- fail (printf "postgresql.configuration.listen_addresses=%q does not include IPv4 loopback: the startup and readiness probes check pg_isready over 127.0.0.1 (#350), and under ha.enabled the HA agent connects to its own postmaster there, so this pod would never become Ready (an IPv6-only '::' or '::1' does not answer 127.0.0.1). Add '*' or '127.0.0.1' to the list (e.g. \"127.0.0.1, %s\"), or drop the key -- the chart already sets listen_addresses = '*'." ($v | toString) ($v | toString)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "pg.validateLagGateImage" -}}
{{- /* ha.agent.maximumLagOnFailover (#273) is read by the pg-ha agent from 2.1.0 on. An older
       image ignores MAX_LAG_ON_FAILOVER_BYTES, which would leave the operator believing an RPO
       guard is armed when nothing is -- the one failure the gate's own config loader refuses to
       let a bad value cause. The chart knows the image it ships, so refuse the pairing here.
       Only a tag of the chart's own scheme (<semver>-pg<major>) is checked; a custom tag is
       the operator's statement that they know what the image runs. Agent-mode only and
       nil-safe on the ha.agent map: standalone runs no agent, and nulling the block must
       render there rather than surface a raw nil-pointer (#298 review). */ -}}
{{- $lag := int64 ((.Values.ha.agent).maximumLagOnFailover | default 0) -}}
{{- if and (eq (include "pg.agentMode" .) "true") (gt $lag 0) -}}
{{- $ver := include "pg.haImageSchemeVersion" . -}}
{{- if and $ver (semverCompare "< 2.1.0" $ver) -}}
{{- fail (printf "ha.agent.maximumLagOnFailover=%v needs the pg-ha image at 2.1.0 or later, but ha.image.tag is %q: that agent does not read MAX_LAG_ON_FAILOVER_BYTES, so the RPO gate would be silently inactive. Set ha.image.tag to 2.1.0-pg<major> or later (chart %s ships it), or set maximumLagOnFailover to 0." $lag (.Values.ha.image.tag | toString) .Chart.Version) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "pg.haImageSchemeVersion" -}}
{{- /* The semver of ha.image.tag when the tag is of the chart's own scheme
       (<semver>-pg<major>), else the empty string. The image-floor validators
       (pg.validateLagGateImage for #273, pg.validateAgentImageFloor for #373) only ever judge a
       tag of this scheme: a custom tag is the operator's statement that they know what the
       image runs, and is never second-guessed. One parser so the two cannot drift. */ -}}
{{- $tag := .Values.ha.image.tag | toString -}}
{{- if regexMatch "^[0-9]+\\.[0-9]+\\.[0-9]+-pg[0-9]+$" $tag -}}
{{- regexReplaceAll "-pg[0-9]+$" $tag "" -}}
{{- end -}}
{{- end -}}

{{- define "pg.validateAgentImageFloor" -}}
{{- /* Chart 2.6.0 stopped rendering REPMGR_NODE_COUNT into the postgresql container and
       grants the agent `get` on its own StatefulSet instead (#373): the agent reads
       spec.replicas each tick, so scaling the database rolls nothing. An agent older than
       image 2.4.0 REQUIRES that env at boot -- config.Load lists it as missing and exits --
       so pairing this chart with an older chart-scheme tag is a crash-loop of every
       PostgreSQL pod at once, over a values file helm accepted. Refuse it here instead.
       Same shape as pg.validateLagGateImage, through pg.haImageSchemeVersion: only a tag of
       the chart's own scheme (<semver>-pg<major>) is checked, a custom tag being the
       operator's statement that they know what the image runs; agent-mode only, since
       standalone runs no agent. */ -}}
{{- if eq (include "pg.agentMode" .) "true" -}}
{{- $ver := include "pg.haImageSchemeVersion" . -}}
{{- if and $ver (semverCompare "< 2.4.0" $ver) -}}
{{- fail (printf "ha.image.tag is %q, but chart %s needs the pg-ha image at 2.4.0 or later: this chart no longer sets REPMGR_NODE_COUNT (the agent reads its StatefulSet's spec.replicas instead, so scaling rolls no pod, #373), and an older agent refuses to boot without it -- every PostgreSQL pod would crash-loop at once. Set ha.image.tag (and etcd.rbac.bootstrapImage.tag) to 2.4.0-pg<major> or later, or stay on a chart before 2.6.0 for that image." (.Values.ha.image.tag | toString) .Chart.Version) -}}
{{- end -}}
{{- /* #395: the agent-mode readiness probe is httpGet /readyz, and before image 2.6.0 that
       route answered 200 whenever the agent process was up. Paired with an older image the
       render would succeed and every pod would report Ready unconditionally: a cloning standby
       would let a RollingUpdate advance onto its clone source (#186), and a server serving
       plaintext despite postgresql.tls.enabled would stay in the client Services (#335). */ -}}
{{- if and $ver (semverCompare "< 2.6.0" $ver) -}}
{{- fail (printf "ha.image.tag is %q, but chart %s needs the pg-ha image at 2.6.0 or later: the agent-mode readiness probe is the agent's /readyz (#395), which an older agent answers with 200 whenever its process is up -- a cloning standby or a server that lost TLS would report Ready. Set ha.image.tag (and etcd.rbac.bootstrapImage.tag) to 2.6.0-pg<major> or later, or stay on a chart before 2.8.0 for that image." (.Values.ha.image.tag | toString) .Chart.Version) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /*
pg.standbyResize -- "true" when postgresql.standbyResources or pgbackrest.standbyResources is
set (#386): the StatefulSet template then carries the standby size, the agent gets
PG_HA_RESIZE and resizes its own pod in place on a role change, and its Role may patch
pods/resize. Empty otherwise, and the render is byte-identical to a chart without the feature.
pgbackrest.standbyResources counts only with pgbackrest enabled; set without it,
pg.validateStandbyResources refuses the render rather than ignoring it.
*/ -}}
{{- define "pg.standbyResize" -}}
{{- if or (not (empty .Values.postgresql.standbyResources)) (and .Values.pgbackrest.enabled (not (empty .Values.pgbackrest.standbyResources))) -}}
true
{{- end -}}
{{- end -}}

{{- /*
pg.resizeSpec -- the PG_HA_RESIZE value (#386): per container that has a standby size, the
size it runs at while the pod is the primary and while it is not. Only those containers: a
container without standbyResources keeps one size and the agent never touches it. Compact
JSON, keys sorted by toJson, so an unchanged values file renders an unchanged env.
*/ -}}
{{- define "pg.resizeSpec" -}}
{{- $spec := dict -}}
{{- if not (empty .Values.postgresql.standbyResources) -}}
{{- $_ := set $spec "postgresql" (dict "primary" .Values.postgresql.resources "standby" .Values.postgresql.standbyResources) -}}
{{- end -}}
{{- if and .Values.pgbackrest.enabled (not (empty .Values.pgbackrest.standbyResources)) -}}
{{- $_ := set $spec "pgbackrest" (dict "primary" .Values.pgbackrest.resources "standby" .Values.pgbackrest.standbyResources) -}}
{{- end -}}
{{- toJson $spec -}}
{{- end -}}

{{- define "pg.validateStandbyResources" -}}
{{- /* #386. Each guard below is a way the feature renders cleanly and then leaves a primary
       running at the standby size with nothing saying so -- the one outcome it must not have.
       No QoS guard: in-place resize cannot change a pod's QoS class, but every pod of this
       chart is Burstable whatever the values say -- the unconditional setup-config init
       container runs pg.initResources, whose requests are below its limits -- so no pair of
       sizes can move it. test-template.sh pins that, so making that init container
       Guaranteed fails there and points back here. */ -}}
{{- if and (not .Values.pgbackrest.enabled) (not (empty .Values.pgbackrest.standbyResources)) -}}
{{- fail "pgbackrest.standbyResources is set but pgbackrest.enabled=false: there is no pgbackrest sidecar to size. Remove pgbackrest.standbyResources, or enable pgbackrest (#386)." -}}
{{- end -}}
{{- if eq (include "pg.standbyResize" .) "true" -}}
{{- if ne (include "pg.agentMode" .) "true" -}}
{{- fail "postgresql.standbyResources / pgbackrest.standbyResources need the pg-ha agent (ha.enabled=true): it is the agent that raises the primary's pod to postgresql.resources. Standalone mode runs no agent and has no standby; remove standbyResources (#386)." -}}
{{- end -}}
{{- /* 1.34, not 1.33: pods/resize exists from 1.33, but 1.33's apiserver refuses to LOWER a
       memory limit under resizePolicy NotRequired (only RestartContainer could), and 1.34
       lifted that. On 1.33 every demoted primary would be refused its standby size, keep the
       primary's memory limit for good and retry every minute -- the raise works, the lower
       never does, and the feature quietly reserves the primary size twice. */ -}}
{{- if not (semverCompare ">=1.34.0-0" .Capabilities.KubeVersion.Version) -}}
{{- fail (printf "postgresql.standbyResources / pgbackrest.standbyResources need Kubernetes 1.34 or later (in-place pod resize, the pods/resize subresource, with memory-limit decreases; 1.33 refuses those, so a demoted primary would keep the primary size for good), but the target cluster is %s. Upgrade the cluster or remove standbyResources; with `helm template`, pass --kube-version (#386)." .Capabilities.KubeVersion.Version) -}}
{{- end -}}
{{- /* pgpool in agent mode load-balances every read to the -readonly backend whenever standbys
       exist (load_balance_mode = on, primary weight 0): with standbyResources set, the read
       half of the release's traffic lands on pods sized to replay WAL and nothing else, and is
       throttled or OOM-killed there. The render cannot see #275's noloadbalance tags (they are
       runtime marker annotations), so it refuses the pair and takes an explicit
       acknowledgement for a release whose standbys are all tagged, or whose reads are meant
       to run at the standby size. */ -}}
{{- if and .Values.pgpool.enabled (gt (int .Values.postgresql.replicaCount) 0) (not .Values.postgresql.standbyResourcesAcknowledgeReads) -}}
{{- fail "postgresql.standbyResources / pgbackrest.standbyResources are set with pgpool.enabled=true, and pgpool load-balances reads to the standbys -- which would serve them at the standby size. Remove standbyResources, disable pgpool, or, once every standby is tagged pg-ha/noloadbalance (#275) or reads at the standby size are intended, set postgresql.standbyResourcesAcknowledgeReads=true (#386)." -}}
{{- end -}}
{{- /* The 2.5.0 image floor PG_HA_RESIZE needs is implied by pg.validateAgentImageFloor's
       2.6.0 one (#395), which every agent-mode render runs. */ -}}
{{- range $c := list "postgresql" "pgbackrest" -}}
{{- $sr := (index $.Values $c).standbyResources -}}
{{- if not (empty $sr) -}}
{{- range $kind := list "requests" "limits" -}}
{{- range $res := list "cpu" "memory" -}}
{{- if not (hasKey ((index $sr $kind) | default dict) $res) -}}
{{- fail (printf "%s.standbyResources.%s.%s is missing: a standby size sets cpu and memory under both requests and limits, because the agent swaps the whole size on a role change and a key left to the template's default would not come back when the pod is raised. Set it, e.g. %s.standbyResources.%s.%s (#386)." $c $kind $res $c $kind $res) -}}
{{- end -}}
{{- if not (hasKey ((index (index $.Values $c).resources $kind) | default dict) $res) -}}
{{- fail (printf "%s.standbyResources is set, but %s.resources.%s.%s is missing: the primary size is what the agent raises the pod to, so it needs cpu and memory under both requests and limits too (#386)." $c $c $kind $res) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /*
pg.managedRoleDO -- the DO block that creates and converges one chart-managed role (#372).
BYTE-IDENTICAL to managedRoleDO in images/pg-ha/agent/internal/pg/roles.go, which the agent
runs in HA mode; the standalone postStart hook includes this one twice (app role, pgpool
check role). pg/tests/test-template.sh compares the two whole blocks, so a change to either
copy fails the render tests until the other follows. It reads the role's name, kind and
database from session GUCs (myvars.role_name / role_kind / role_db) and carries NO password:
each caller sets that with one top-level `ALTER ROLE ... WITH PASSWORD`, the one statement
pgaudit redacts in every class (#369). Comments on the logic live beside the Go copy.
*/ -}}
{{- define "pg.managedRoleDO" -}}
DO $$
DECLARE
  v_name TEXT := current_setting('myvars.role_name');
  v_kind TEXT := current_setting('myvars.role_kind');
  v_db TEXT := current_setting('myvars.role_db');
  v_marker TEXT := 'managed by the pg chart';
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = v_name) THEN
    EXECUTE format('CREATE ROLE %I', v_name);
    EXECUTE format('COMMENT ON ROLE %I IS %L', v_name, v_marker);
  ELSIF shobj_description((SELECT oid FROM pg_roles WHERE rolname = v_name), 'pg_authid') IS DISTINCT FROM v_marker THEN
    RAISE EXCEPTION 'role % already exists and is not managed by the pg chart: rename the chart value, or hand the role over with COMMENT ON ROLE % IS %', quote_ident(v_name), quote_ident(v_name), quote_literal(v_marker);
  END IF;
  EXECUTE format('ALTER ROLE %I WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS', v_name);
  IF v_kind = 'pgpool-check' THEN
    EXECUTE format('GRANT pg_monitor, pg_use_reserved_connections TO %I', v_name);
    IF v_db = 'postgres' AND EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'public')
       AND has_schema_privilege(v_name, 'public', 'CREATE') THEN
      EXECUTE format('REVOKE CREATE ON SCHEMA public FROM %I', v_name);
    END IF;
  ELSIF v_kind = 'app' THEN
    IF EXISTS (SELECT 1 FROM pg_auth_members m JOIN pg_roles g ON g.oid = m.roleid
               WHERE m.member = (SELECT oid FROM pg_roles WHERE rolname = v_name)
                 AND g.rolname IN ('pg_monitor', 'pg_use_reserved_connections')) THEN
      EXECUTE format('REVOKE pg_monitor, pg_use_reserved_connections FROM %I', v_name);
    END IF;
    IF v_db = 'postgres' THEN
      EXECUTE format('GRANT CONNECT ON DATABASE %I TO %I', v_db, v_name);
      IF EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'public') THEN
        EXECUTE format('GRANT USAGE, CREATE ON SCHEMA public TO %I', v_name);
      END IF;
    ELSE
      EXECUTE format('ALTER DATABASE %I OWNER TO %I', v_db, v_name);
    END IF;
  ELSE
    RAISE EXCEPTION 'unknown managed role kind %', v_kind;
  END IF;
END
$$;
{{- end -}}

{{- define "pg.validatePgpoolAdminUsername" -}}
{{- /* pcp.conf is `user:md5(password)` and pgpool splits each line at the FIRST ':', so a PCP
       admin username containing ':' can never authenticate -- and since #365 the probes
       authenticate over PCP, so that username restarted pgpool in a loop on every replica
       (#375). A newline cannot be carried by the line-based pcp.conf/.pcppass either. Only
       the chart-managed Secret is visible at render time; an existing Secret gets the same
       refusal from the init container at boot. */ -}}
{{- if and .Values.pgpool.enabled (not ((.Values.pgpool.admin).existingSecret).enabled) -}}
{{- $u := (.Values.pgpool.admin).username | default "" | toString -}}
{{- if or (contains ":" $u) (contains "\n" $u) -}}
{{- fail (printf "pgpool.admin.username=%q contains ':' or a newline, which pgpool's pcp.conf (user:md5 per line, split at the first ':') cannot carry: no PCP client could ever authenticate as it, and the pgpool probes authenticate over PCP (#375). Choose a PCP admin username without ':' or newlines." $u) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /*
pg.pgpoolPcpPrelude -- the shell the pgpool container's three PCP callers share: the re-attach
loop and the liveness and readiness probes (#375). One copy so they cannot disagree on how the
PCP credentials are read or on what an authentication fault looks like.

  PCP_USER comes from its own file, written by the init container, not from parsing pcp.conf:
  `cut -d: -f1 pcp.conf` truncated a username at its first ':' (the init container now refuses
  such a username outright, because pgpool splits pcp.conf there too).

  pcp_info runs the one PCP call that lists every backend and classifies the outcome, because a
  probe must tell "pgpool is not answering" (restart it) from "pgpool answered and refused my
  credentials" (a restart cannot mint credentials; before #365 that fault only stalled the
  re-attach loop, and the probes must stay that harmless). The wording is stable: a credential
  fault prints the server's `FATAL:  authentication failed for user "..."` (the client's own
  fallback is `ERROR: authentication failed`), while nothing answering prints `ERROR:
  connection to host ... failed` -- both checked against the pinned image, the first live.

  pcp_auth_note logs a credential episode ONCE, to the container log: pgpool is PID 1 after the
  exec, so /proc/1/fd/2 is `kubectl logs -c pgpool`, whereas a probe's own output is kept by the
  kubelet only while the probe FAILS -- and a fail-open probe never does. The marker file lives in
  the emptyDir beside .pcppass and is shared by both probes, so the two together log one line per
  episode and one on recovery.
*/ -}}
{{- define "pg.pgpoolPcpPrelude" -}}
PCPPASSFILE=/usr/local/etc/.pcppass; export PCPPASSFILE
PCP_USER=$(cat /usr/local/etc/pcp_user)
pcp_info() {
  if info=$(pcp_node_info -h 127.0.0.1 -p 9898 -U "$PCP_USER" -w 2>&1); then return 0; fi
  case "$info" in *"authentication failed"*) return 2;; esac
  return 1
}
pcp_auth_note() {
  m=/usr/local/etc/.pcp-auth-failed
  if [ "$1" = fail ]; then
    [ -e "$m" ] && return 0
    : > "$m"
    echo "[probe] PCP authentication failed (pcp.conf and .pcppass disagree, or pgpool loaded a different pcp.conf): the probes cannot see pgpool's state and pass fail-open until this clears. Fix pgpool.admin / the admin Secret and roll the Deployment (#375): $info" >/proc/1/fd/2
  elif [ -e "$m" ]; then
    rm -f "$m"
    echo "[probe] PCP authentication works again" >/proc/1/fd/2
  fi
}
{{- end -}}

{{- /* pool_passwd helpers (#366), shared verbatim by pgpool's init-config container (first
  render, busybox) and the password-sync loop in the pgpool container (every change, the
  pgpool image): one rendering of the file, one escaping, nothing to drift. Both read the
  release Secret as FILES, mounted at /etc/pg-secret, where the kubelet keeps them current
  (a projected Secret volume is refreshed; env and subPath mounts never are), instead of
  the env snapshot the init container used to splice into a ConfigMap template.

  pool_passwd_esc escapes a value for pool_passwd: backslash first, then the field separator
  (\ -> \\, : -> \:). TEXT marks an entry as cleartext: an unprefixed entry is taken as an
  md5 hash, which works against an md5 backend by accident but cannot answer a scram
  challenge. $(...) drops a trailing newline, as it did from the env.

  pool_passwd_render <dir> prints the three pooled roles -- the superuser (username/password
  of the Secret), pgpool's check role and the application role -- from <dir>: the Secret
  mount at first boot, or the loop's "applied" copy afterwards (see the loop for why).

  pool_passwd_write <dir> <file> renders <dir> over <file> IN PLACE, on the same inode. How
  pgpool reads the file decides what a rewrite must look like (src/auth/pool_passwd.c and
  the callers of pool_reopen_passwd_file, checked on the pinned 4.7 line): every pgpool
  process -- each child, the health-check and the streaming-check workers -- opens
  pool_passwd once at its start and keeps that stdio stream; every lookup (frontend auth,
  backend auth, the checks' own logins) rewinds the stream and rescans. rewind() on a
  stream whose buffer already holds the file does NOT go back to the kernel, so a process
  that authenticated once keeps serving the bytes it buffered, whatever the file says now,
  until it reopens the file -- which it does on SIGHUP (a child at its next accepted
  connection, the workers at their next loop). So the rewrite is two steps, and the second
  is the one that makes it visible: write, then pcp_reload_config (the loop does that; the
  reload re-reads pgpool.conf and pool_hba.conf, which are unchanged, and signals every
  process). Verified live: after the write alone, a child that had authenticated the role
  before still answered `md5 authentication failed` for the new password.
  In place, not a rename, so that nothing is ever lost between the two steps: a process
  that happens to reopen before the write (a fresh child) and one that reads a fragment
  during it both see a file whose first matching entry is a real one. `1<>` opens the file
  read-write WITHOUT truncation and cat writes the new content from offset 0 in one
  write(2) for anything this small, then the tail of the old content, if the new one is
  shorter, is cut off. A read between those two steps sees the new entries followed by a
  fragment of the old file: pgpool returns the FIRST matching user, so the fragment can
  never win, and a partial line matches no user at all.
*/ -}}
{{- define "pg.pgpoolPoolPasswdFns" -}}
pool_passwd_esc() { sed -e 's/\\/\\\\/g' -e 's/:/\\:/g'; }
pool_passwd_render() {
  printf '%s:TEXT%s\n' "$(pool_passwd_esc < "$1/username")" "$(pool_passwd_esc < "$1/password")"
  printf '%s:TEXT%s\n' "$(printf '%s' "$PGPOOL_CHECK_USER" | pool_passwd_esc)" "$(pool_passwd_esc < "$1/pgpool-check-password")"
  printf '%s:TEXT%s\n' "$(printf '%s' "$APP_USER" | pool_passwd_esc)" "$(pool_passwd_esc < "$1/app-password")"
}
pool_passwd_write() {
  (umask 077; pool_passwd_render "$1" > "$2.new" && : >> "$2") || return 1
  cat "$2.new" 1<> "$2" && truncate -s "$(wc -c < "$2.new")" "$2"; rc=$?
  rm -f "$2.new"; return $rc
}
{{- end -}}

{{- /* Backend 0's host and port from the rendered pgpool.conf (the RW Service in HA, pod 0
  in standalone), for the readiness probe (#374) and the password-sync gate (#366): one
  extraction, so the probe, the gate and pgpool agree on what backend 0 is. */ -}}
{{- define "pg.pgpoolBackend0" -}}
host=$(sed -n "s/^backend_hostname0 = '\(.*\)'$/\1/p" /usr/local/etc/pgpool.conf)
port=$(sed -n "s/^backend_port0 = \(.*\)$/\1/p" /usr/local/etc/pgpool.conf)
{{- end -}}

{{- define "pg.validatePgpoolPasswordSync" -}}
{{- /* Same pairing rule as pg.validatePgpoolReattach: the password-sync loop (#366) lives in
       the chart's default pgpool command, so a custom pgpool.command drops it while
       pgpool.passwordSync.enabled still reads true, and a rotated password would again wait
       for a restart that nothing announces. */ -}}
{{- if and .Values.pgpool.enabled ((.Values.pgpool.passwordSync).enabled) .Values.pgpool.command -}}
{{- fail "pgpool.passwordSync.enabled=true but pgpool.command is set: the password-sync loop (#366) lives in the chart's default pgpool command, so a custom command drops it and a password rotated in the release Secret would never reach pool_passwd without a restart. Either copy the loop from the chart's default command into yours, or set pgpool.passwordSync.enabled=false." -}}
{{- end -}}
{{- end -}}

{{- define "pg.validatePgpoolReattach" -}}
{{- /* The re-attach loop (#361) is part of the chart's default pgpool command, so a custom
       pgpool.command silently drops the only thing that re-attaches a detached read backend
       while pgpool.reattach.enabled still reads true. Refuse the pairing: an inert safety
       feature is the class of misconfiguration the chart fails at render time on. */ -}}
{{- if and .Values.pgpool.enabled ((.Values.pgpool.reattach).enabled) .Values.pgpool.command -}}
{{- fail "pgpool.reattach.enabled=true but pgpool.command is set: the re-attach loop (#361) lives in the chart's default pgpool command, so a custom command drops it and a detached read backend would never come back. Either copy the loop from the chart's default command into yours, or set pgpool.reattach.enabled=false." -}}
{{- end -}}
{{- end -}}

{{- /* #398: backup.s3.serverSideEncryption / sseKmsKeyId and backup.extraEnv, for the pg_dump
       backup CronJob and the backup-validation CronJob (one list feeds both containers).
       Nothing here runs with backup.enabled=false except the refusal of a set extraEnv:
       nothing renders to read it, as for pgbackrest.extraEnv (#323).
        - sseKmsKeyId without serverSideEncryption=aws:kms is refused: rclone sends the key
          id but still compares the ETag with the MD5, so the SSE-KMS failure this setting
          exists to fix would come straight back. extraEnv cannot route around it, since every
          spelling of both options is reserved below.
        - extraEnv: same shape guards as pg.validateExtraPassthrough (#262). Reserved:
          * both containers' env, which a last-wins duplicate would shadow;
          * every variable backup.sh / validate.sh assign, which the script would overwrite
            (configured and inert);
          * each rclone option the script sets, in all three spellings rclone reads
            (RCLONE_CONFIG_S3_<OPT>, RCLONE_S3_<OPT>, RCLONE_<OPT>): the script's
            RCLONE_CONFIG_S3_* outranks the other two, so they would be inert. The SSE options
            are exported only when backup.s3.* sets them; their other spellings are reserved
            anyway so that backup.s3.* stays the one place SSE is configured (and the
            key-id-needs-aws:kms guard above cannot be bypassed);
          * every PG* name. One list feeds both containers, and validate.sh's
            createdb/pg_restore/psql reach the throwaway trust-auth cluster over a unix socket
            with no -U, so PGUSER, PGCHANNELBINDING=require, PGREQUIREAUTH and the like, meant
            for pg_dump, would fail every restore test while the dump itself is fine.
        - A literal value must be a string, and value and valueFrom are exclusive: both
          render cleanly and the API server rejects the CronJob at apply time. */ -}}
{{- define "pg.validateBackupPassthrough" -}}
{{- $b := .Values.backup -}}
{{- $env := $b.extraEnv -}}
{{- if and $env (not (kindIs "slice" $env)) -}}
  {{- fail (printf "backup.extraEnv must be a list of objects, got %s. Use a YAML sequence of entries, each with a name (e.g. `backup.extraEnv: [{name: RCLONE_IGNORE_CHECKSUM, value: \"true\"}]`), not a map." (kindOf $env)) -}}
{{- end -}}
{{- if and $env (not $b.enabled) -}}
  {{- fail "backup.extraEnv is set but backup.enabled is false, so neither the backup nor the backup-validation container is rendered and nothing would use it. Set backup.enabled=true, or remove backup.extraEnv." -}}
{{- end -}}
{{- if $b.enabled -}}
{{- $s3 := $b.s3 | default dict -}}
{{- $sse := ($s3.serverSideEncryption | default "") | toString -}}
{{- $kmsKey := ($s3.sseKmsKeyId | default "") | toString -}}
{{- if and $kmsKey (ne $sse "aws:kms") -}}
  {{- fail (printf "backup.s3.sseKmsKeyId is set (%q) but backup.s3.serverSideEncryption is %q. rclone sends the key id, but skips its ETag-vs-MD5 upload check only when serverSideEncryption is aws:kms, so the backup would still fail with \"corrupted on transfer: md5 hash differ\". Set backup.s3.serverSideEncryption=aws:kms, or remove sseKmsKeyId." $kmsKey $sse) -}}
{{- end -}}
{{- $reserved := list
      "POSTGRES_HOST" "POSTGRES_USER" "POSTGRES_PASSWORD" "POSTGRES_DB"
      "S3_ENDPOINT" "S3_BUCKET" "S3_PREFIX" "S3_PROVIDER" "S3_REGION" "S3_ACCESS_KEY"
      "S3_SECRET_KEY" "S3_SERVER_SIDE_ENCRYPTION" "S3_SSE_KMS_KEY_ID" "RETENTION_DAYS"
      "PATH" "SSL_CERT_FILE" "RCLONE_CONFIG" "RCLONE_CACHE_DIR" "RCLONE_CONFIG_S3_TYPE"
      "TIMESTAMP" "S3_DIR" "S3_PATH" "S3_TMP" "UPLOADED_SIZE" "RECENT_COUNT" "WORK"
      "LISTING" "LATEST" "RELS" "ROWS" "SUMMARY" "rc" "rc_cat" "rc_restore" "var" -}}
{{- range $opt := list "PROVIDER" "ENDPOINT" "REGION" "ACCESS_KEY_ID" "SECRET_ACCESS_KEY"
      "ENV_AUTH" "NO_CHECK_BUCKET" "SERVER_SIDE_ENCRYPTION" "SSE_KMS_KEY_ID" -}}
  {{- $reserved = concat $reserved (list (printf "RCLONE_CONFIG_S3_%s" $opt) (printf "RCLONE_S3_%s" $opt) (printf "RCLONE_%s" $opt)) -}}
{{- end -}}
{{- $names := list -}}
{{- range $i, $e := ($env | default list) -}}
  {{- if not (kindIs "map" $e) -}}{{- fail (printf "backup.extraEnv[%d] must be an object with a name, got %s. Write it as {name: VAR, value: \"...\"}." $i (kindOf $e)) -}}{{- end -}}
  {{- $n := ($e.name | default "") | toString -}}
  {{- if not $n -}}{{- fail (printf "backup.extraEnv[%d]: name is required. Add a name: to the entry, or remove it." $i) -}}{{- end -}}
  {{- if hasPrefix "PG" $n -}}
    {{- fail (printf "backup.extraEnv[%d]: %q is a PostgreSQL variable and may not be set here -- backup.extraEnv reaches the backup-validation Job too, whose throwaway restore connects over a local socket with trust auth, so a libpq setting meant for pg_dump (PGUSER, PGCHANNELBINDING, PGREQUIREAUTH, ...) fails every restore test. The pg_dump connection comes from the release Secret; remove this entry." $i $n) -}}
  {{- end -}}
  {{- if has $n $reserved -}}
    {{- fail (printf "backup.extraEnv[%d]: %q is set by the chart or by the backup/validation script and may not be set here: a chart env name is last-wins and would shadow the chart or Secret value, a script-internal name would be overwritten by the script, and the rclone S3 options the chart manages (provider, endpoint, region, credentials, env_auth, no_check_bucket, server_side_encryption, sse_kms_key_id) are configured only through backup.s3.* and backup.existingSecret, in any spelling. Remove this entry, and set the option through backup.s3.* if it is one of those." $i $n) -}}
  {{- end -}}
  {{- if and (hasKey $e "value") (not (kindIs "invalid" $e.value)) (not (kindIs "string" $e.value)) -}}
    {{- fail (printf "backup.extraEnv[%d] (%s): value must be a string, got %s (%v). The API server rejects a non-string env value at apply time; quote it, e.g. value: \"%v\"." $i $n (kindOf $e.value) $e.value $e.value) -}}
  {{- end -}}
  {{- if and $e.value $e.valueFrom -}}
    {{- fail (printf "backup.extraEnv[%d] (%s) sets both value and valueFrom; the API server rejects that at apply time. Keep one of them." $i $n) -}}
  {{- end -}}
  {{- if has $n $names -}}{{- fail (printf "backup.extraEnv[%d]: duplicate env name %q. Remove one of the entries." $i $n) -}}{{- end -}}
  {{- $names = append $names $n -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "pg.validateRemovedBackupMc" -}}
{{- /* backup.mc.* was the MinIO client image for the pg_dump backup Jobs. MinIO withdrew
       its images from Docker Hub and quay.io and took dl.min.io down, so no value under this
       key can pull; the Jobs use rclone since 2.2.0 (#353). Any presence is operator input
       (values.yaml no longer carries the key), so it fails rather than being ignored --
       a pinned mc image that silently stopped mattering is the kind of drift g5 exists to catch. */ -}}
{{- if hasKey (.Values.backup | default dict) "mc" -}}
{{- fail "backup.mc was removed in chart 2.2.0: the pg_dump backup and validation Jobs now use rclone (#353) -- MinIO withdrew its `mc` images from every public registry, so no backup.mc.image could pull. Delete the backup.mc block; to pin the client image set backup.rclone.image.{repository,tag,digest,pullPolicy} instead (default rclone/rclone). If the endpoint is Amazon S3, also set backup.s3.provider=AWS and backup.s3.region." -}}
{{- end -}}
{{- end -}}

{{- /* The repmgrd failover path was removed in 2.0.0 (#286): the lease-based Go agent has
       been the default since 1.0.0 and repmgrd was deprecated for one major cycle. The keys
       that only ever configured repmgrd are gone, and a values file still carrying them
       would otherwise deploy an agent cluster while its author believes repmgrd is running
       -- silence here is the dangerous outcome, so fail at render time (invariant 4). */ -}}
{{- define "pg.validateRemovedRepmgrdValues" -}}
{{- /* Checked in BOTH namespaces, and that is the whole point (#291 review). Reading only
       .Values.repmgr made every guard below silently skippable by taking the rename NOTES.txt
       itself recommends: rename the top-level key to `ha:` on a 1.x file that still carries
       `failoverMode: repmgrd`, and the render went clean -- handing the operator an agent
       cluster while they believed repmgrd was running, straight into the immutable
       podManagementPolicy trap this validator exists to warn about.

       Reading only .Values.ha would be just as wrong in the other direction (it would miss
       every un-renamed 1.x file), and the normalizer cannot help: it merges the alias INTO
       .Values.ha, so a removed key arrives there indistinguishable from a canonical one --
       which is fine here, because none of these keys exists under ha: in values.yaml, so any
       presence in either namespace is operator input. The union is therefore exact, not
       merely conservative. */ -}}
{{- $alias := mergeOverwrite (deepCopy (.Values.ha | default dict)) (deepCopy (.Values.repmgr | default dict)) -}}
{{- if hasKey $alias "failoverMode" -}}
{{- $m := $alias.failoverMode | toString -}}
{{- if eq $m "agent" -}}
{{- fail "failoverMode (ha.failoverMode / repmgr.failoverMode) was removed in chart 2.0.0: the lease-based agent is now the only failover path, so `failoverMode: agent` no longer means anything. Delete this key -- nothing else changes for you, and the agent is still tuned under ha.agent.*." -}}
{{- else -}}
{{- fail (printf "failoverMode (ha.failoverMode / repmgr.failoverMode) was removed in chart 2.0.0 (got %q): repmgrd and its service-updater sidecar are gone, and the lease-based agent is now the only failover path. Deleting this key switches this release to the agent -- which also flips the StatefulSet's podManagementPolicy from OrderedReady to Parallel, and that field is IMMUTABLE. Read the 2.0.0 upgrade note in CHANGELOG.md before upgrading: the StatefulSet has to be recreated with `kubectl delete sts <name> --cascade=orphan`." $m) -}}
{{- end -}}
{{- end -}}
{{- if hasKey $alias "serviceUpdater" -}}
{{- fail "serviceUpdater.* (ha.serviceUpdater / repmgr.serviceUpdater) was removed in chart 2.0.0: the service-updater sidecar only existed to reconcile PGPool backends after a repmgrd failover, and the agent does that itself. Delete this key." -}}
{{- end -}}
{{- if hasKey $alias "monitoringHistoryDays" -}}
{{- fail "monitoringHistoryDays (ha.monitoringHistoryDays / repmgr.monitoringHistoryDays) was removed in chart 2.0.0: it pruned repmgr.monitoring_history, which only repmgrd ever wrote. Delete this key." -}}
{{- end -}}
{{- if hasKey $alias "splitBrainDetection" -}}
{{- fail "splitBrainDetection (ha.splitBrainDetection / repmgr.splitBrainDetection) was removed in chart 2.0.0: the log/fence distinction lived in the repmgrd service-updater's handle_split_brain(), which #286 deleted, so both values selected the same behaviour. Delete this key -- the protection it named still happens, unconditionally: the agent always demotes itself when it is read-write without holding the lease (a local pg_ctl operation; no pod-delete RBAC)." -}}
{{- end -}}
{{- if hasKey .Values.pgpool "autoFailback" -}}
{{- fail "pgpool.autoFailback was removed in chart 2.0.0: it rendered PGPool's auto_failback, which only applied to the repmgrd failover flow. The agent fronts the Services and re-points them itself, so PGPool never fails a backend over. Delete this key." -}}
{{- end -}}
{{- /* #294: the repmgr MECHANISM is gone, not merely non-default. Rejected here rather than
       by narrowing the values.schema.json enum, so the operator gets this message instead of
       a generic "value must be one of [native]" -- helm validates the schema before rendering,
       so a narrowed enum would win the race and say nothing useful. The key itself survives
       (see values.yaml) precisely so a stale value fails loudly rather than being ignored. */ -}}
{{- if eq ((.Values.ha.agent).mechanism | default "native") "repmgr" -}}
{{- fail "ha.agent.mechanism: repmgr was removed in chart 2.0.0 (#294): the repmgr mechanism drove the repmgr CLI (standby clone/follow/promote, node rejoin) and depended on repmgr.nodes, and both are gone -- `native` is now the only implementation, and it is the default. Delete this key (or set it to \"native\"). A cluster created by a 1.x release is migrated in place on upgrade (#292): no re-clone, timeline and system identifier preserved. Read the 2.0.0 upgrade note in CHANGELOG.md and the README migration runbook before upgrading an existing HA cluster." -}}
{{- end -}}
{{- end -}}

{{/*
pg.agentMode renders the string "true"/"false". Call sites gate with:
  {{- if eq (include "pg.agentMode" .) "true" }}
Since 2.0.0 the agent is the only failover path, so this is exactly "HA is enabled"
(ha.enabled=false is the standalone, single-node, stock-postgres-image mode). The
helper is kept rather than inlined so the ~20 call sites keep reading as a mode check.
*/}}
{{- define "pg.agentMode" -}}
{{- /* Coerced to a canonical "true"/"false" rather than echoing the raw value (#298
       review): call sites compare `eq ... "true"` while plain `if .Values.ha.enabled`
       gates elsewhere use template truthiness. A non-bool truthy value (the classic
       `ha.enabled: "false"` quoting accident, or `1`) split the two -- every `if`
       branch fired while every agentMode gate did not, rendering a clean-looking
       hybrid manifest with the agent command but none of its lease env, so every pod
       CrashLoopBackOffed. The schema now types ha.enabled as boolean too; the
       coercion keeps the helper safe even for renders that skip schema validation
       (--set-string bypasses nothing here). */ -}}
{{- if .Values.ha.enabled -}}true{{- else -}}false{{- end -}}
{{- end -}}

{{- /* The single condition under which the `create jobs` grant is rendered (#276). Both
       rbac.yaml (the grant) and agent-restore-admissionpolicy.yaml (the bound on it) gate
       on THIS helper rather than on the value directly, so the grant and its guard cannot
       drift apart -- a Role that carries the escalation primitive without the policy that
       bounds it is the failure mode #279 exists to prevent. */ -}}
{{- /* NIL-SAFE down the whole chain (#298 review). statefulset.yaml was made tolerant of an
       absent control/restore block, but this helper -- which rbac.yaml evaluates before
       statefulset.yaml's named guards can speak -- still dereferenced it straight, so
       `--set ha.agent.control=null` (or `...control.restore=null`) died with
       `nil pointer evaluating interface {}.enabled` from rbac.yaml. Nulling a sub-block means
       "the feature is off", which is what an empty chain now evaluates to. The agentMode arm
       stays FIRST so `ha.agent=null` still gets statefulset.yaml's `ha.agent is required`
       message rather than a silent false. */ -}}
{{- define "pg.controlRestoreEnabled" -}}
{{- and (eq (include "pg.agentMode" .) "true") ((((.Values.ha.agent).control).restore).enabled) -}}
{{- end -}}

{{- /* Name of the ValidatingAdmissionPolicy (and its binding) that bounds the restore
       Job-create grant (#279). Both objects are CLUSTER-scoped, so the name has to be
       unique per (namespace, release): pg.fullname alone is only namespace-unique, and two
       releases in different namespaces would otherwise fight over one policy object.

       The namespace and fullname are there to be read, but they are NOT what makes the
       name unique -- joining them with a hyphen is ambiguous, because both segments may
       contain hyphens themselves ("db" in namespace "pg-prod" and "prod-db" in namespace
       "pg" both produce pg-prod-db-restore-guard). The trailing hash of the unambiguous
       "<namespace>/<fullname>" pair is the actual discriminator. That matters more than it
       looks: on a collision the second install fails with an ownership error, and an
       operator who resolves it by adoption -- or who later uninstalls the first release --
       leaves the survivor's `create jobs` grant with no policy bounding it, which is the
       exact state #279 exists to make unreachable.

       Worst case is 63 (namespace) + 1 + 63 (fullname) + 14 + 9 = 150 characters, inside
       the 253-character DNS-subdomain limit these kinds validate against, so nothing is
       truncated (truncation would reintroduce collisions). */ -}}
{{- define "pg.restoreGuardName" -}}
{{- $fullname := include "pg.fullname" . -}}
{{- printf "%s-%s-restore-guard-%s" .Release.Namespace $fullname (printf "%s/%s" .Release.Namespace $fullname | sha256sum | trunc 8) -}}
{{- end -}}

{{- /* The restore container's command, defined once (#279). pgbackrest-restore-job.yaml
       renders it as YAML flow style and agent-restore-admissionpolicy.yaml pins it as a
       CEL list literal (the same text with CEL's single quotes), so the policy cannot
       drift from the command it is meant to pin. */ -}}
{{- define "pg.restoreCommandJSON" -}}
["/bin/bash", "/scripts/restore.sh"]
{{- end -}}

{{- /* CEL fragment pinning one scalar field to exactly what the chart renders (#279):
       "present and equal" when the release's values set the field, "absent" when they do
       not -- which is precisely the shape the rendered Job has, so the policy can never
       deny the release's own restore. Args: (list <CEL path> <values dict> <key>). */ -}}
{{- /* pg.celProfilePin: seccompProfile / appArmorProfile at <path> (#283). Absent when unset;
       pinned on .type when set, plus .localhostProfile under Localhost. A profile without a
       type fails the render (the apiserver rejects it anyway). Args: path, map, label. */ -}}
{{- define "pg.celProfilePin" -}}
{{- $path := index . 0 -}}
{{- $p := index . 1 -}}
{{- $label := index . 2 -}}
{{- /* kindIs "map", not truthiness: `{}` is falsy to Go templates but present to has(). */ -}}
{{- if not (kindIs "map" $p) -}}
!has({{ $path }})
{{- else if not $p.type -}}
{{- fail (printf "%s is set without a type (%v). Kubernetes requires .type on a security profile, so the release's own restore Job would be rejected -- and the admission policy cannot pin a profile it cannot name. Set type (RuntimeDefault, Localhost, Unconfined), or remove the block." $label $p) -}}
{{- else if and (eq (toString $p.type) "Localhost") (not $p.localhostProfile) -}}
{{- fail (printf "%s has type Localhost but no localhostProfile. Kubernetes requires one, and the admission policy pins it so the caller cannot swap in a more permissive named profile. Set localhostProfile, or use RuntimeDefault." $label) -}}
{{- else -}}
(has({{ $path }}) && has({{ $path }}.type) && {{ $path }}.type == '{{ $p.type }}'{{ if eq (toString $p.type) "Localhost" }} && has({{ $path }}.localhostProfile) && {{ $path }}.localhostProfile == '{{ $p.localhostProfile }}'{{ end }})
{{- end -}}
{{- end -}}

{{- /* pg.celSELinuxPin: seLinuxOptions at <path>. Absent when unset; type/user/role pinned when
       set (spc_t is the super-privileged domain), level free (it cannot widen a domain and
       carries a comma). Args: path, map. */ -}}
{{- define "pg.celSELinuxPin" -}}
{{- $path := index . 0 -}}
{{- $o := index . 1 -}}
{{- if not (kindIs "map" $o) -}}
!has({{ $path }})
{{- else -}}
{{- $pins := list (printf "has(%s)" $path) -}}
{{- range $f := list "type" "user" "role" -}}
{{- /* An empty string is omitempty on the object, so absent. */ -}}
{{- if index $o $f -}}
{{- $pins = append $pins (printf "has(%s.%s) && %s.%s == '%s'" $path $f $path $f (index $o $f | toString)) -}}
{{- else -}}
{{- $pins = append $pins (printf "!has(%s.%s)" $path $f) -}}
{{- end -}}
{{- end -}}
({{ join " && " $pins }})
{{- end -}}
{{- end -}}

{{- define "pg.celScalarPin" -}}
{{- $path := index . 0 -}}
{{- $src := index . 1 -}}
{{- $key := index . 2 -}}
{{- if hasKey $src $key -}}
{{- $v := index $src $key -}}
{{- if kindIs "string" $v -}}
(has({{ $path }}) && {{ $path }} == '{{ $v }}')
{{- else if and (kindIs "float64" $v) (eq (float64 (int64 $v)) $v) -}}
{{- /* helm's float64 prints 1000670000 as 1.00067e+09; a pin should read exactly. */ -}}
(has({{ $path }}) && {{ $path }} == {{ printf "%d" (int64 $v) }})
{{- else -}}
(has({{ $path }}) && {{ $path }} == {{ $v }})
{{- end -}}
{{- else -}}
!has({{ $path }})
{{- end -}}
{{- end -}}

{{- /* Reject values that cannot be safely interpolated into a single-quoted CEL string
       literal (#279). agent-restore-admissionpolicy.yaml embeds names straight into CEL
       expressions -- 'PGBACKREST_REPO1_S3_KEY' style Secret names, the image reference,
       the namespace, the fullname -- and CEL has no escaping helper on the helm side. A
       value containing an apostrophe produces a syntactically broken expression that
       renders, lints and unit-tests clean and only fails when the API server parses the
       policy; a crafted value (`x' || true || '`) would instead produce a TAUTOLOGICAL
       validation, leaving a policy that looks installed and enforces nothing. Both are
       exactly the apply-time failure the chart's render-time-validation rule exists to
       prevent, so the charset is checked here instead.

       The allowed set is the union of what Kubernetes object names and OCI image
       references need: alphanumerics plus . _ - / : @ (no quotes, no backslash, no
       whitespace). Callers pass a list of (label, value) pairs so the message can say
       which input was wrong. */ -}}
{{- define "pg.validateCelLiterals" -}}
{{- range $pair := . -}}
{{- $label := index $pair 0 -}}
{{- $value := index $pair 1 | toString -}}
{{- /* One class, one or more times (#283): a leading `_`, `/` or `-` is legal input and no
       less safe at the start of a CEL literal than in the middle. */ -}}
{{- if not (regexMatch "^[A-Za-z0-9._:/@-]+$" $value) -}}
{{- fail (printf "%s is %q, which cannot be embedded in the restore admission policy's CEL expressions (#279): it must match ^[A-Za-z0-9._:/@-]+$ (alphanumerics and . _ - / : @). Quotes, whitespace and backslashes would either break the policy at apply time or silently turn a validation into a tautology. Fix the value, or disable the policy deliberately with ha.agent.control.restore.admissionPolicy.enabled=false plus acknowledgeUnbounded=true" $label $value) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* True in agent mode when the leadership backend is etcd (ha.agent.dcs.backend
       == "etcd"), false otherwise. Nil-safe at every level so a partial overlay does
       not nil-pointer; defaults to the kubernetes backend. */ -}}
{{- define "pg.agentEtcdMode" -}}
{{- if eq (include "pg.agentMode" .) "true" -}}
{{- $agent := .Values.ha.agent | default dict -}}
{{- $dcs := $agent.dcs | default dict -}}
{{- eq ($dcs.backend | default "kubernetes") "etcd" -}}
{{- else -}}
false
{{- end -}}
{{- end -}}

{{- /* #291: `ha.*` is the values namespace for everything HA; `repmgr.*` is its deprecated
       alias. The chart reads ONE namespace internally -- .Values.ha -- and this normalizer is
       what makes that true.

       Additive on purpose, which is what keeps the rename a minor rather than a break: every
       released 1.x values file still works. `repmgr.*` wins key-by-key (mergeOverwrite, not a
       whole-block replacement) so an operator can adopt the new name for one setting without
       restating the rest.

       That direction is deliberate and easy to get backwards -- an earlier draft of this
       comment did. The `ha:` side of the merge is where the CHART DEFAULTS live (values.yaml
       ships the block under that name), so making `ha.*` win would let a default beat a value
       the operator actually set: `repmgr.agent.mechanism: repmgr` would be silently ignored
       rather than rejected. `repmgr.*` is only ever non-empty because someone wrote it, so it
       is the operator's input and it wins. The consequence to state plainly, because it is
       counter-intuitive: a file carrying BOTH spellings of one key gets the `repmgr.*` value,
       so a half-finished migration keeps the OLD value until the old key is deleted.

       Dropping the aliases is the break, and belongs to the major that also renames the image.

       Implemented as ONE mutation of .Values rather than a coalescing accessor per key: there
       are ~39 keys and 13 templates, and scattering `or .Values.ha.x .Values.ha.x` through
       them is how half of them end up reading only one namespace. Templates call this on their
       first line and then read .Values.ha.* with no further ceremony.

       deepCopy before merging: mergeOverwrite mutates its first argument, and .Values.ha is
       the operator's own map -- corrupting it would make the deprecation warning below report
       the merged shape instead of what they actually wrote.

       Idempotent, because Helm renders each file separately and several include this more than
       once transitively. */ -}}
{{- define "pg.normalizeValues" -}}
{{- $ha := deepCopy (.Values.ha | default dict) -}}
{{- /* THE ONE PLACE that must read .Values.repmgr -- a blanket rename swept this to
       .Values.ha once, which made both operands identical and silently disabled every
       alias. The probe caught it; this comment is here so it cannot happen twice. */ -}}
{{- $alias := deepCopy (.Values.repmgr | default dict) -}}
{{- /* #298 security review: the alias below overwrites ha.* key-by-key, even over --set.
       For a handful of SECURITY keys that silent precedence is a downgrade -- a stale 1.x
       repmgr.* value quietly winning over the ha.* an operator set (e.g. a leftover
       repmgr.agent.control.restore.admissionPolicy.enabled:false defeating --set ha...enabled=
       true, leaving the namespace-wide `create jobs` grant unbounded). Helm has already merged
       the chart defaults into ha.* by the time any template runs, so "operator set ha.* too"
       cannot be told apart from the default here -- which makes a "set under both, differing"
       check unsound (the dangerous case sets ha.enabled=true, equal to the default). So the
       rule is simpler and deterministic: these security keys may NOT be carried on the
       deprecated repmgr.* alias at all; set them under ha.*. Checked before the merge, the only
       place the raw alias tree is visible. The sentinel marks "absent". */ -}}
{{- $sentinel := "__pgchart_unset__" -}}
{{- include "pg.aliasSecurityKeyRefused" (dict "sentinel" $sentinel "a" (dig "agent" "podCidr" $sentinel $alias) "key" "podCidr") -}}
{{- include "pg.aliasSecurityKeyRefused" (dict "sentinel" $sentinel "a" (dig "agent" "control" "allowedClientCNs" $sentinel $alias) "key" "control.allowedClientCNs") -}}
{{- include "pg.aliasSecurityKeyRefused" (dict "sentinel" $sentinel "a" (dig "agent" "control" "restore" "allowedClientCNs" $sentinel $alias) "key" "control.restore.allowedClientCNs") -}}
{{- include "pg.aliasSecurityKeyRefused" (dict "sentinel" $sentinel "a" (dig "agent" "control" "restore" "admissionPolicy" "enabled" $sentinel $alias) "key" "control.restore.admissionPolicy.enabled") -}}
{{- include "pg.aliasSecurityKeyRefused" (dict "sentinel" $sentinel "a" (dig "agent" "control" "restore" "admissionPolicy" "acknowledgeUnbounded" $sentinel $alias) "key" "control.restore.admissionPolicy.acknowledgeUnbounded") -}}
{{- $_ := set .Values "ha" (mergeOverwrite $ha $alias) -}}
{{- end -}}

{{- /* Refuse one security key on the deprecated repmgr.* alias (#298 security review). .a is
       the value dug from the alias tree, .sentinel the "absent" marker, .key the dotted suffix
       under agent.* for the message. Presence is checked type-safely: `ne .a .sentinel` is only
       evaluated when .a is a string (Go templates do not short-circuit and cannot compare a
       list/map against a string), and a non-string kind means dig returned a real value. */ -}}
{{- define "pg.aliasSecurityKeyRefused" -}}
{{- $present := false -}}
{{- if ne (kindOf .a) "string" -}}{{- $present = true -}}{{- else if ne .a .sentinel -}}{{- $present = true -}}{{- end -}}
{{- if $present -}}
{{- fail (printf "repmgr.agent.%s is set via the deprecated repmgr.* alias. The alias overwrites ha.* key-by-key (even over --set), so a stale value here would silently override -- and downgrade -- this security control. Set it under ha.agent.%s instead and remove it from repmgr.*." .key .key) -}}
{{- end -}}
{{- end -}}

{{- /*
pg.usesDeprecatedRepmgrValues -- true when the operator's values file still spells the HA
block "repmgr:" rather than "ha:" (#291). Drives the deprecation notice in NOTES.txt.

Reads .Values.repmgr on purpose, and it is safe to call at any point: pg.normalizeValues
merges the alias INTO .Values.ha but never deletes .Values.repmgr, so the raw operator
input survives normalization and stays distinguishable from the chart's own ha: defaults.
Reading .Values.ha here would be useless in two ways at once -- it is always populated by
values.yaml, and the merge has already folded the alias into it, so the answer would be
"true" for every install. A blanket rename did exactly that once; hence this note.
*/ -}}
{{- define "pg.usesDeprecatedRepmgrValues" -}}
{{- if .Values.repmgr -}}true{{- end -}}
{{- end -}}

{{- /* How long the STANDALONE postStart hook waits for the real postmaster before failing
       the hook (#370, #358). Kubernetes starts no probe until postStart returns, so this wait
       is the only bound on a standalone start; it is the startup probe's own budget,
       periodSeconds x failureThreshold: a server the hook gives up on at N seconds is one the
       startup probe would have killed at N seconds anyway, so the hook adds no crash loop of
       its own, and postgresql.startupProbe.failureThreshold -- already the documented
       crash-recovery knob -- tunes both. Floored at 300s, the pre-#370 constant: a budget
       shorter than a first boot (initdb, the temporary server, initdb.d) kills the container
       mid-initdb, and PG_VERSION exists by then, so docker-entrypoint skips init on every later
       start and the volume is dead -- a startup probe tuned tight for a small HA clone must not
       be able to cause that. 1800s, the default probe budget, when the probe is disabled, so
       disabling it never shortens the wait. `int`: the schema leaves the probe fields untyped,
       so a quoted "180" must still multiply. */ -}}
{{- define "pg.standalonePostStartBudgetSeconds" -}}
{{- $budget := 1800 -}}
{{- if .Values.postgresql.startupProbe.enabled -}}
{{- $budget = mul (int .Values.postgresql.startupProbe.periodSeconds) (int .Values.postgresql.startupProbe.failureThreshold) -}}
{{- end -}}
{{- max $budget 300 -}}
{{- end -}}
