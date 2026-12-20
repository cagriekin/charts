# Kafka Helm Chart

This chart installs Apache Kafka in KRaft mode: a controller quorum, brokers, a bootstrap Job that provisions users, topics and ACLs, and an optional metrics exporter.

## Components

- Kafka controller StatefulSet (KRaft quorum, 3 replicas by default)
- Kafka broker StatefulSet (3 replicas by default)
- ConfigMaps for broker and controller `server.properties`
- Secret holding the chart-managed SASL user passwords (`<fullname>-kafka-secret`)
- TLS certificates via cert-manager (a chart-managed self-signed CA by default)
- Bootstrap Job (Helm `post-install,post-upgrade` hook) that provisions SCRAM users, topics and ACLs
- Topics ConfigMap documenting each declared topic's metadata
- Kafka exporter Deployment, Service and optional ServiceMonitor
- PodDisruptionBudgets, NetworkPolicies, and optional HPA / KEDA ScaledObject

## Prerequisites

- Helm 3.
- [cert-manager](https://cert-manager.io/) when `kafka.tls.enabled=true` (the default) and `kafka.tls.existingSecret` is empty. The chart creates a SelfSigned Issuer, a CA Certificate and a CA Issuer unless `kafka.tls.certManager.issuerRef.name` points at your own issuer.
- Kubernetes 1.25+ (`autoscaling/v2`, PodSecurity admission).
- One node per controller and per broker: both StatefulSets ship a required pod anti-affinity on `kubernetes.io/hostname`, so the 3 + 3 default needs at least three schedulable nodes. Override `affinity` for smaller clusters.

## Values

Key options are summarized below; see `values.yaml` for the complete list and the inline comments.

### Naming

| Key | Description | Default |
| --- | --- | --- |
| `fullnameOverride` | Base name for every rendered resource. When empty, the name is derived from the release name (and the chart name unless the release name already contains it). | `""` |
| `serviceAccount.create` / `serviceAccount.name` | ServiceAccount used by the controller and broker pods | `true` / `""` (the fullname) |

### Controllers and brokers

| Key | Description | Default |
| --- | --- | --- |
| `kafka.image.repository` / `kafka.image.tag` | Kafka image | `apache/kafka` / `4.1.0` |
| `kafka.controller.replicaCount` | KRaft controller voters. Must be `>= 1`; use an odd number (3 or 5) so the quorum survives a failure. | `3` |
| `kafka.controller.persistence.size` | Controller PVC size | `10Gi` |
| `kafka.controller.persistence.storageClass` | Controller StorageClass (empty uses the cluster default) | `""` |
| `kafka.controller.resources` | Controller requests / limits | `1` CPU, `2Gi` / `2` CPU, `4Gi` |
| `kafka.controller.jvm.heapOpts` | Controller heap | `-Xms1g -Xmx1g` |
| `kafka.broker.replicaCount` | Broker replicas | `3` |
| `kafka.broker.persistence.size` | PVC size per broker | `100Gi` |
| `kafka.broker.persistence.storageClass` | Broker StorageClass (empty uses the cluster default) | `""` |
| `kafka.broker.resources` | Broker requests / limits | `2` CPU, `4Gi` / `4` CPU, `8Gi` |
| `kafka.broker.jvm.heapOpts` | Broker heap | `-Xms4g -Xmx4g` |
| `kafka.broker.config.defaultReplicationFactor` | `default.replication.factor` | `3` |
| `kafka.broker.config.minInsyncReplicas` | `min.insync.replicas` | `2` |
| `kafka.broker.config.offsetsTopicReplicationFactor` | `offsets.topic.replication.factor` | `3` |
| `kafka.broker.config.transactionStateLogReplicationFactor` / `transactionStateLogMinIsr` | Transaction log replication / min ISR | `3` / `2` |
| `kafka.broker.config.*` | Other modelled broker settings: partitions, I/O and network threads, retention, segment size, cleanup policy | see `values.yaml` |
| `kafka.broker.extraConfig` | Map of extra `server.properties` entries appended to the broker config | `{}` |
| `kafka.{controller,broker}.podDisruptionBudget` | PDB per component | enabled, `maxUnavailable: 1` |
| `kafka.{controller,broker}.affinity` | Pod affinity | required anti-affinity per hostname |
| `kafka.{controller,broker}.topologySpreadConstraints`, `nodeSelector`, `tolerations`, `priorityClassName`, `podAnnotations` | Scheduling and pod metadata | empty |
| `kafka.{controller,broker}.podSecurityContext` / `containerSecurityContext` | Restricted-profile defaults (UID/GID 1000, `RuntimeDefault` seccomp, all capabilities dropped) | see `values.yaml` |
| `kafka.autoCreateTopicsEnable` | `auto.create.topics.enable` | `false` |
| `kafka.deleteTopicEnable` | `delete.topic.enable` | `true` |

The broker defaults (replication factor 3, `min.insync.replicas` 2) assume at least three brokers. With fewer brokers, lower `kafka.broker.config.*` replication settings to match, or topic and internal-topic creation fails.

### TLS

| Key | Description | Default |
| --- | --- | --- |
| `kafka.tls.enabled` | TLS on every listener. Disabling it also requires `kafka.auth.allowInsecure=true`, otherwise the render fails. | `true` |
| `kafka.tls.existingSecret` | Bring your own TLS secret instead of cert-manager | `""` |
| `kafka.tls.certFilename` / `keyFilename` / `caFilename` | Keys inside the TLS secret | `tls.crt` / `tls.key` / `ca.crt` |
| `kafka.tls.endpointIdentificationAlgorithm` | Hostname verification: `https` or `""` (disabled, insecure). Any other value fails the render. | `https` |
| `kafka.tls.certManager.issuerRef.name` / `kind` / `group` | Your cert-manager issuer. Empty name uses the chart-managed self-signed CA. | `""` / `ClusterIssuer` / `cert-manager.io` |
| `kafka.tls.certManager.duration` / `renewBefore` | Certificate lifetime / renewal window | `8760h` / `720h` |
| `kafka.tls.certManager.additionalDnsNames` | Extra SANs on the broker certificate | `[]` |

### Authentication and authorization

| Key | Description | Default |
| --- | --- | --- |
| `kafka.auth.saslMechanism` | SASL mechanism on the client listener: `SCRAM-SHA-512`, `SCRAM-SHA-256` or `PLAIN` (legacy) | `SCRAM-SHA-512` |
| `kafka.auth.allowInsecure` | Required to run with `kafka.tls.enabled=false` | `false` |
| `kafka.auth.users` | SASL users (`username`, `password`, `existingSecret`, `existingSecretPasswordKey`). See [Users and credentials](#users-and-credentials). | one user, `admin` |
| `kafka.auth.authorization.enabled` | StandardAuthorizer | `true` |
| `kafka.auth.authorization.allowEveryoneIfNoAcl` | `allow.everyone.if.no.acl.found` | `false` (deny by default) |
| `kafka.auth.authorization.superUsers` | SASL usernames added to `super.users` | `[admin]` |
| `kafka.auth.authorization.acls` | Declarative ACLs, role-based or raw. See the comments in `values.yaml`. | `[]` |

### Topics

| Key | Description | Default |
| --- | --- | --- |
| `kafka.topics` | Map of topic definitions keyed by topic name. See [Topic specification](#topic-specification). | `{}` |
| `kafka.bootstrapServer` | Bootstrap server the bootstrap Job connects to instead of the chart's brokers (for running it against an existing cluster) | `""` |

### Exporter, monitoring and scaling

| Key | Description | Default |
| --- | --- | --- |
| `exporters.kafka.enabled` | Deploy `danielqsj/kafka-exporter` (port 9308) | `true` |
| `exporters.kafka.image.tag` | Exporter image tag | `v1.9.0` |
| `exporters.kafka.autoscaling.*` | HPA for the exporter | disabled |
| `serviceMonitors.enabled` | Create a Prometheus ServiceMonitor for the exporter | `false` |
| `serviceMonitors.labels` | Labels on the ServiceMonitor | `{ release: kube-prometheus-stack }` |
| `autoscaling.broker.*` | `autoscaling/v2` HPA for the broker StatefulSet | disabled |
| `keda.broker.*` | KEDA ScaledObject for the brokers | disabled |
| `networkPolicy.enabled` | Render NetworkPolicies for controller, broker and exporter | `true` |
| `networkPolicy.{controller,broker,exporter}.ingress` / `egress` | Replace the generated rules for that component | `[]` (generated rules) |

### Topic specification

Each entry under `kafka.topics` follows this structure:

| Attribute | Type | Description |
| --- | --- | --- |
| `partitions` | integer | Partition count. Defaults to `1` when omitted. |
| `replicationFactor` | integer | Replication factor, applied only when the topic is created. Defaults to `1` when omitted. |
| `config` | map<string,string> | Per-topic configs passed as `--config` flags (e.g. `retention.ms`, `cleanup.policy`), applied only when the topic is created. |
| `metadata.description` | string | Summary of the topic's purpose. |
| `metadata.producers` | string[] | Producer service names. |
| `metadata.consumers` | string[] | Consumer service names. |
| `metadata.messageType` | string | Message schema identifier. |
| `metadata.partitioning` | string | Partitioning strategy. |
| `metadata.purpose` | string | How the topic is used end-to-end. |

`metadata` is documentation only: it is rendered into the topics ConfigMap and never reaches Kafka. Omitted `partitions` and `replicationFactor` default to `1`, not to the broker's `num.partitions` / `default.replication.factor`, so set both explicitly for production topics.

## Connecting clients

Clients connect to the broker headless Service on port 9092:

```
<fullname>-kafka-broker-<i>.<fullname>-kafka-broker.<namespace>.svc.cluster.local:9092
```

With the defaults the client listener is `SASL_SSL` with SCRAM-SHA-512; with `kafka.tls.enabled=false` it is `SASL_PLAINTEXT`. Inter-broker (9094) and controller (9093) listeners use mutual TLS and are not for clients. A client needs:

```properties
security.protocol=SASL_SSL
sasl.mechanism=SCRAM-SHA-512
sasl.jaas.config=org.apache.kafka.common.security.scram.ScramLoginModule required username="<user>" password="<password>";
ssl.truststore.type=PEM
ssl.truststore.location=/path/to/ca.crt
```

The CA is the `ca.crt` key of the TLS secret (`<fullname>-kafka-tls`, or `kafka.tls.existingSecret`). The `helm install` notes print the broker addresses, the exact client settings and the command that reads each user's password.

Every user other than a super-user needs ACLs, because authorization is deny-by-default. Grant them with `kafka.auth.authorization.acls`.

## Users and credentials

SCRAM users are stored in KRaft metadata. The bootstrap Job creates or updates each user in `kafka.auth.users` on every install and upgrade. Each password resolves in this order:

1. `password`, when set.
2. The value already stored in the chart Secret `<fullname>-kafka-secret` (key `<username>-password`), read with Helm `lookup` so it stays stable across upgrades.
3. A random 32-character value on first install.

`lookup` returns nothing when the chart is rendered without cluster access, which is how Argo CD renders it. In that case step 2 never applies, and a new random password is generated on every render. When you deploy with Argo CD or another tool that runs `helm template`, set `password` explicitly for every user.

A user with `existingSecret` set is skipped entirely: the chart creates no Secret entry for it, the bootstrap Job does not provision its SCRAM credential, and with `PLAIN` it is not added to the broker JAAS file. Provision such users yourself, for example with `kafka-configs.sh --alter --add-config 'SCRAM-SHA-512=[password=...]' --entity-type users --entity-name <user>`.

With `saslMechanism: PLAIN`, users are written into the broker JAAS file at pod start instead of KRaft metadata, so a password change takes effect only after the brokers restart.

## Example configuration

```yaml
fullnameOverride: platform-kafka
kafka:
  auth:
    users:
      - username: admin
        password: change-me-admin
      - username: orders-app
        password: change-me-app
    authorization:
      acls:
        - principal: orders-app
          role: producer
          topics: ["orders"]
        - principal: orders-app
          role: consumer
          topics: ["orders"]
          groups: ["orders-consumers"]
  topics:
    orders:
      partitions: 6
      replicationFactor: 3
      config:
        retention.ms: "604800000"
      metadata:
        description: Order lifecycle events
        producers: [checkout]
        consumers: [fulfilment]
```

A single-node setup for development needs the replication defaults lowered to 1, the anti-affinity relaxed if the cluster has fewer nodes than pods, and, only for throwaway clusters, `kafka.tls.enabled=false` with `kafka.auth.allowInsecure=true`. `tests/values-minimal.yaml` is a working example.

## Security hardening

- Controller, broker and exporter pods default to the restricted PodSecurity profile: non-root UID/GID 1000, `RuntimeDefault` seccomp, no privilege escalation, all capabilities dropped.
- TLS is on by default, with hostname verification (`endpointIdentificationAlgorithm: https`). Turning TLS off fails the render unless `kafka.auth.allowInsecure=true` is also set.
- Authorization is deny-by-default (`allowEveryoneIfNoAcl: false`). The chart's own TLS client certificate principal is always a super-user, so inter-broker traffic, the exporter and the bootstrap Job keep working.
- With `networkPolicy.enabled=true` (the default), the generated broker policy allows port 9092 from any pod in the release namespace and port 9094 only from the chart's own pods. Clients in other namespaces are blocked until you override `networkPolicy.broker.ingress`. That override replaces all generated broker ingress rules, including the 9094 rule the brokers, exporter and bootstrap Job depend on, so copy that rule into your override.
- Every workload has a PodDisruptionBudget with `maxUnavailable: 1`.

## Scaling and JVM sizing

- Heap is set by `kafka.controller.jvm.heapOpts` and `kafka.broker.jvm.heapOpts`: 1 GiB against a 4 GiB limit for controllers, 4 GiB against 8 GiB for brokers. Kafka relies on the OS page cache, so leave a large share of the memory limit outside the heap. Update heap and `resources` together; the chart does not check them against each other.
- `kafka.controller.replicaCount` sets the KRaft voter count. The chart renders any value `>= 1` and fails the render on `0`. Use 3 or 5 in production.
- `autoscaling.broker` creates an `autoscaling/v2` HPA for the broker StatefulSet, and `exporters.kafka.autoscaling` does the same for the exporter. Each fails the render unless at least one of `targetCPUUtilizationPercentage` or `targetMemoryUtilizationPercentage` is set.
- `keda.broker` creates a KEDA ScaledObject for the brokers. It fails the render without at least one trigger, and needs the KEDA operator and CRDs in the cluster.
- Kafka does not move existing partitions onto new brokers. After scaling out, reassign partitions with `kafka-reassign-partitions.sh`. Scaling in removes brokers that may still hold the only replicas of some partitions, so drain them first.

## Upgrades

Both StatefulSets use `updateStrategy: OnDelete`. `helm upgrade` updates the StatefulSet specs but restarts nothing. Roll the pods yourself, one at a time: delete a pod, wait until it is Ready and the cluster has no under-replicated partitions, then move to the next. Roll the controllers before the brokers.

## Operational runbooks

### Bootstrap

1. Install cert-manager, or set `kafka.tls.existingSecret` or your own `kafka.tls.certManager.issuerRef`.
2. Label the target namespace for restricted PodSecurity (`enforce=restricted`, `audit=restricted`) if your cluster enforces it.
3. Decide how passwords are managed (see [Users and credentials](#users-and-credentials)). Under Argo CD, set every password explicitly.
4. Confirm the StorageClass for `persistence.storageClass` exists, or leave it empty to use the cluster default.
5. Declare the initial topics in `kafka.topics` and the access rules in `kafka.auth.authorization.acls`.
6. Run `helm install`. The bootstrap Job runs after the release resources are created. It waits for the brokers to answer, then provisions users, topics and ACLs. If clients cannot authenticate or a topic is missing, check that Job's logs.

### Topic management

The bootstrap Job runs on every install and upgrade. Its name carries a hash of the chart version, image, topics, ACLs and users, so any change to those starts a new run. For each declared topic it:

- creates the topic if it does not exist, with the declared `partitions`, `replicationFactor` and `config`;
- increases the partition count if the declared value is higher than the current one.

It does not change the replication factor or the `config` of an existing topic, never decreases partitions (Kafka cannot), and never deletes a topic that you remove from `kafka.topics`. Make those changes with `kafka-topics.sh`, `kafka-configs.sh` or `kafka-reassign-partitions.sh`.

Keep `kafka.autoCreateTopicsEnable` at `false` so every topic is declared and documented through the chart.

### Disaster recovery

- Take periodic volume snapshots of the controller and broker PVCs with your storage provider's tooling.
- The cluster ID is derived from the release name, so a restore must reuse the same release name.
- Before a restore, scale both StatefulSets to zero, recover the PVCs from the snapshots, and make sure the user Secret and the TLS secret match the backed-up state.
- For cross-cluster migrations, replicate topics into a new cluster with MirrorMaker 2 or by consumer-driven replay. The chart does not deploy MirrorMaker 2.

## Troubleshooting

- Pods in `CrashLoopBackOff` with filesystem permission errors usually mean a custom image that does not run under the restricted security context. Adjust the `*.containerSecurityContext` values.
- Pods stuck in `Pending` with an anti-affinity message: there are fewer schedulable nodes than controllers or brokers. Add nodes or relax `affinity`.
- Clients in another namespace time out: the broker NetworkPolicy only admits the release namespace. Extend `networkPolicy.broker.ingress`, keeping the 9094 rule.
- Clients connect but get authorization errors: authorization is deny-by-default. Add ACLs for the client principal.
- A render fails on autoscaling or KEDA: set a CPU or memory target for each enabled HPA, and at least one trigger for KEDA.
- After `helm upgrade` nothing changed in the pods: the StatefulSets use `OnDelete`. See [Upgrades](#upgrades).

## Testing

Tests require [Kind](https://kind.sigs.k8s.io/) and [Helm](https://helm.sh/) installed locally.

```bash
# Run everything (creates cluster, runs tests, deletes cluster)
make test

# Template/lint tests only (no cluster needed)
make test-template

# Create cluster, then run individual suites
make cluster-create
make test-minimal    # 1 controller + 1 broker, produce/consume
make test-full       # 1 controller + 2 brokers, exporter, declarative topics
make cluster-delete
```

## Compatibility matrix

| Chart version | Kafka version | Kubernetes | Notes |
| --- | --- | --- | --- |
| 0.4.4 | 4.1.0 | 1.25+ | Requires cert-manager for the default TLS setup |
