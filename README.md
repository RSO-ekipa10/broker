# broker

The message broker of **Chance**: one NATS server with JetStream (ADR-030). Services publish their business events to it
(each publisher creates its own stream) and read each other's events from it. There is no code here. The repository is
a Helm chart that wraps the official NATS chart, a NetworkPolicy, a smoke test, a compose file for local runs and the checks around them.

## What this repository holds

| Path | What |
|---|---|
| [`helm/Chart.yaml`](helm/Chart.yaml), [`helm/Chart.lock`](helm/Chart.lock) | Chart `broker` and its one dependency, the official NATS chart (`nats`, exactly 2.15.2, which runs NATS server 2.15.2) |
| [`helm/charts/nats-2.15.2.tgz`](helm/charts/) | The packaged dependency, committed so the pipeline needs no network for it |
| [`helm/values.yaml`](helm/values.yaml), [`values-dev.yaml`](helm/values-dev.yaml), [`values-prod.yaml`](helm/values-prod.yaml) | Settings, each with its reason in a comment |
| [`helm/values.schema.json`](helm/values.schema.json) | Rejects values that would break the contract with the services |
| [`helm/prod-local-allow.txt`](helm/prod-local-allow.txt) | Prod values that may hold a local address (the pipeline's address check) |
| [`helm/templates/networkpolicy.yaml`](helm/templates/networkpolicy.yaml) | Who may connect; the broker itself connects to nobody |
| [`helm/templates/tests/smoke-test.yaml`](helm/templates/tests/smoke-test.yaml) | The `helm test` smoke test |
| [`compose.yaml`](compose.yaml) | NATS with JetStream for local runs |
| [`.github/`](.github/) | Pipeline (the shared workflow with `build-image: false`, plus the broker's own checks) and CODEOWNERS |

## What the chart deploys

`helm template` with the prod values renders six objects: a ConfigMap (the server configuration), a **StatefulSet** with
one replica and a 2 GiB PersistentVolumeClaim for the streams, two **Services** (`nats`, a ClusterIP, and the headless
`nats-headless` the StatefulSet needs), the **NetworkPolicy** and the smoke-test Pod (runs after a deploy and is removed when it passes). With
the dev values the NetworkPolicy is left out (five objects). The NATS Pod has two containers: the server and
the metrics exporter. No Ingress, LoadBalancer, NodePort or always-on nats-box.

## The values in plain words

| Value | Setting | Why |
|---|---|---|
| Service name | `nats` (`nats.fullnameOverride`; the schema rejects any other) | Every service chart carries `NATS_URL=nats://nats:4222`; this holds whatever the release is called |
| Replicas | 1 | One small node (ADR-039); a second replica needs a NATS cluster, and a useful quorum needs three servers |
| JetStream | on, file storage on a claim of **2 GiB**, server limit **1 GiB** | Sizing below; the schema rejects JetStream off and a missing claim |
| Sync | `sync_interval: always` | An event is on the disk before its publisher gets the acknowledgement; below |
| Memory store | on, capped at **64 MiB** | No stream uses memory storage; the cap stops the server from reserving more |
| Memory | request 96 Mi, limit 256 Mi, soft Go limit 200 MiB | Measured, below |
| CPU | request 50m, no limit | Like the service charts: a CPU limit only throttles |
| Client port | 4222 on the `nats` Service | The only port the services use |
| Monitoring port | 8222 on the `nats` Service (`/healthz`, `/varz`, `/jsz`) | The probes and the metrics exporter use it |
| Metrics port | 7777 on the NATS Pod (`/metrics`), not on a Service | Prometheus finds the Pod by its `prometheus.io` annotations ("Backlog metrics") |
| Metrics exporter | `prometheus-nats-exporter` 0.20.2, request 10m CPU and 16 Mi, limit 32 Mi, same restrictions as the server | Consumers that fall behind show up before anyone misses an event |
| Not ready Pods | stay in the `nats` Service (`publishNotReadyAddresses`) | A Pod is ready only while both containers are; a broken exporter must not cut every service off from the one server |
| Exposure | ClusterIP only; the schema rejects another type in a merge, and the pipeline fails on any LoadBalancer, NodePort or host port in the render | The broker has no authentication (follow-up 1), so it must not be reachable from outside |
| Cluster, leaf nodes, gateway, WebSocket, MQTT | off | One server; nothing else open |
| Config reloader sidecar | off; a changed configuration restarts the pod (checksum annotation) | With one server a reload saves nothing, and the sidecar is one more container to run and pin |
| Security | user 1000 (the image itself runs as root), read-only root file system, no capabilities, no privilege escalation, default seccomp profile, no service account token | The server writes only to its volume and a pid file |
| Images | server by digest (`nats:2.15.2-alpine`, the version of the services' compose files), the exporter by digest (0.20.2), nats-box 0.20.0 by tag and digest | A tag can move; a digest cannot |
| PodDisruptionBudget | none | Below |
| NetworkPolicy | off by default, **on in the prod values** | Below |

### Why no PodDisruptionBudget

A PodDisruptionBudget limits how many pods of a set a voluntary disruption (a node drain, a cluster upgrade) may take
down at once. With one replica there are two choices. `maxUnavailable: 1` (the NATS chart's default) allows evicting the
one pod, so it protects nothing. `minAvailable: 1` forbids it, so every node drain and AKS upgrade hangs on the broker
until someone deletes the budget. The chart turns it off. With three servers (follow-up 5) the budget comes back.

### The NetworkPolicy

On the client port 4222 only these Pods get in: the services whose Pod label `app.kubernetes.io/name` is one of
`markets`, `trading`, `market-maker`, `market-data`, `tenants`, `payments` and `audit` (their chart names; the list is
`networkPolicy.clientApps`), and the smoke-test Pod of the release. On the monitoring port 8222 only the Pods of
the namespaces in `networkPolicy.monitorNamespaces` get in (`kube-system`: the KEDA operator reads the backlog of audit's
consumers from `/jsz`, ADR-063; while KEDA is off nothing connects from there). The services do not need it, and
`/connz` shows addresses and subjects; the exporter sits in the same Pod, and the probes come from the node. The metrics
port 7777 admits only the namespace of Prometheus (`networkPolicy.metricsNamespace`, `monitoring`). Nothing else from
other namespaces is admitted. The server Pods carry `app.kubernetes.io/name: nats`, which the render shows.

Outwards the policy allows nothing (`egress: []`). The server opens no connection of its own, the exporter reads it over
the loopback of the Pod, and neither needs DNS: both ran in Docker without any network, healthy and with metrics.

`audit` is in the list because its chart sets `NATS_URL` and it consumes all four streams.

A NetworkPolicy does something only when the cluster runs a network policy engine; without one the object is ignored.
The cluster runs Cilium, which enforces it.

## Backlog metrics

A second container in the NATS Pod, the official exporter, reads the monitoring port of its own Pod and serves the
numbers to Prometheus on `:7777/metrics`. Besides the server's own figures there is one series per stream and durable
consumer (labels `stream_name` and `consumer_name`):

| Metric | What it says |
|---|---|
| `nats_consumer_num_pending` | Messages in the stream that the consumer has not been given yet: its backlog |
| `nats_consumer_num_ack_pending` | Messages delivered and not acknowledged yet |
| `nats_consumer_num_redelivered` | Messages among them that were delivered more than once: a handler that keeps failing |

`nats_stream_total_messages`, `nats_stream_total_bytes` and `nats_server_max_storage` show how full the store is. All
names start with `nats_` because the NATS chart sets that prefix; the exporter's own documentation says `jetstream_`.
They were read from a local run with a consumer left behind on purpose: of five messages two were taken and one of them
came again, and the exporter showed 3 pending, 2 unacknowledged and 1 redelivered.

When the server is down and the exporter still runs, `/metrics` keeps answering 200 and `nats_varz_*` keeps its last
values. An alert on the broker therefore needs `absent(nats_server_total_streams)` as well as `up == 0`.

Prometheus of the observability stack scrapes every Pod with these annotations; dashboards and alerts belong to that
repository. The cost is one more small container: 8 MiB in the cluster, at most 11 in 60 hours.

## Storage and memory (the reasoning)

**What the services ask of the broker** (read from the publishers and consumers):

- JetStream with **file storage**. Each publisher creates its own stream on every connection (`MARKETS`, `TRADING`,
  `TENANTS`, `PAYMENTS`), subject `chance.<service>.>`, limits retention, **`max_age` 30 days by default** (each
  publisher's `STREAM_MAX_AGE_DAYS`, 1 to 365; long on purpose, so a service started later still sees older events),
  duplicate window 2 minutes, `Nats-Msg-Id` is the event id. Each stream has a **largest size** and refuses new messages
  when it is full (`discard: new`), so that a flood in one does not stop the others: `TENANTS` 128 MiB, `PAYMENTS` 192,
  `MARKETS` 192, `TRADING` 384.
- Durable **pull consumers**, one per service and stream (about 15: audit 4, market-data 3, trading 3, market-maker 2,
  payments 2, markets 1), delivery from the first message, explicit acknowledgement, a small limit of unacknowledged
  messages (market-data: 10). The consuming service creates them; their positions live in the broker's storage.
- Small events: CloudEvents in JSON that carry ids, never names or e-mail addresses.

**Storage: a 2 GiB claim, a 1 GiB server limit.** Measured with the chart's NATS image and configuration in Docker (user
1000, read-only root, 256 MiB limit), publishing with `nats bench` from nats-box: 200 000 messages of 800 bytes took
160 MiB in the stream and 167 601 384 bytes on disk, **838 bytes a message**, so JetStream's own records add about 5 %.
A CloudEvent of these services is about 0.5 to 1 KB (assumed, not measured on the real services), so **1 GiB holds about
a million events**. In the cluster the disk held 15 of 1,945 MiB after three days.

**The streams reserve their sizes**, 896 MiB together, and the server refuses to make a stream that no longer fits
(`insufficient storage resources available`, error code 10047). The sum therefore has to stay below the 1 GiB of the
store; tried with 512 MiB, `TRADING` could not be made. That is why the dev values keep the same store. The rest is for
the scratch stream of the smoke test. Whoever raises a size in a service raises the store and the claim here first.

For the 30 days of retention (computed from that measurement; event sizes and rates are assumptions): a generous 2 KB
event costs 2 195 bytes in the stream (2 000 x 838/800, plus about 100 bytes for the `Nats-Msg-Id` header), so the 1 GiB
limit holds about 489 000 of them, 16 300 a day, for the full 30 days (with 1 KB events: 935 700, or 31 200 a day).
A generous 30 days of a class demo is 210 000 events: three load tests of 100 events a second for 10 minutes
(3 x 60 000) and 30 000 events of demos and ordinary use, 7 000 a day on average. That takes 461 MB (43 % of the limit)
as 2 KB events and 241 MB (22 %) as 1 KB events, so the limit and the claim stay at 1 GiB and 2 GiB. The size of a single
stream is reached sooner: 384 MiB of `TRADING` are about 183 000 events of 2 KB or 350 000 of 1 KB. Three such load
tests within 30 days fit as 1 KB events; as 2 KB events `TRADING` alone could fill up.

**On the disk before it is confirmed.** By default JetStream acknowledges a message at once and syncs the disk every two
minutes. The outboxes count an acknowledged event as published and never send it again, and with one server there is no
second copy, so a machine that dies would lose up to two minutes of events, paid deposits among them. With
`sync_interval: always` the server syncs first. `/jsz?config=1` shows it as `sync_always: true`.

It costs time per event. Messages of 1 KB in Docker on a laptop, each publisher waiting for every acknowledgement as an
outbox does:

| | default | `always` |
|---|---|---|
| One publisher | 1 765 events/s, 0.6 ms each | 236 events/s, 4.2 ms each |
| Four streams with one publisher each | 2 200 events/s per stream | 240 events/s per stream |
| Seven publishers on one stream | 8 097 events/s together | 306 events/s together |

The services publish a few events a second. The Azure disk was not measured and is probably slower than the laptop's; a
burst above its rate waits in the outboxes and arrives later. Reading and acknowledging did not get slower (14 158 and
13 269 messages a second).

The server limit is half the claim because it is a safety valve, and the claim must also hold the file system's own space
and the blocks JetStream rewrites when it removes old messages. Tested with a 64 MiB limit and 160 MiB of events pushed
in: at the limit the broker answers every further publish with `503 insufficient resources` (error code 10023), the
stream keeps what it has, disk use stays at the limit (67 110 149 bytes for 64 MiB) and the server stays healthy. The
publishers then fail and the events wait in the services' outboxes, instead of the volume filling up and the server
stopping. A single stream at its own size does the same (`maximum bytes exceeded`, error code 10077).

The volume scales with the streams' `max_age`; the numbers hold for the default of 30 days. At 7 000 events a day with
2 KB events the 1 GiB limit lasts about 70 days, so a `STREAM_MAX_AGE_DAYS` above about 60 needs the limit and the claim
checked again. The memory figures below were measured with 80 000 stored messages; memory at the 210 000 events of the
demo above was not measured.

The claim uses the cluster's default storage class (AKS: an Azure disk). Azure bills a disk by size tier and the smallest
tier may be larger than 2 GiB, so read the cost in the cost view, not from this number (ADR-039 says the same for the OS
disks). The disk stays when the cluster is stopped, so the streams survive an idle stop.

**Memory: request 96 Mi, limit 256 Mi.** In the cluster the server used 41 MiB, at most 58 in 60 hours. In the
runs above the container used 5 to 9 MiB idle, and the server process had **42 MiB resident with 80 000 stored messages** (peak 48 MiB). The request equals the 96 Mi the service
charts ask for. The limit is a ceiling that costs nothing until used, and the Go runtime's soft limit (`GOMEMLIMIT`
200 MiB) sits below it so the runtime frees memory before the kernel kills the container. The 64 MiB memory store fits
under the limit even when full.

## How the services connect

Every service reads **`NATS_URL=nats://nats:4222`** (already the default in each service chart's values) and connects
from its Pod in the same namespace. There is no user name, no password and no TLS: the broker is reachable inside the
cluster only, and the NetworkPolicy decides who. Services start without the broker (they connect on demand and retry), so the deploy order does not matter;
until the broker is up their events wait in the outboxes and consumers log and retry.

| Stream | Published by | Read by |
|---|---|---|
| `MARKETS` | markets | trading, market-maker, market-data, audit |
| `TRADING` | trading | market-maker, market-data, payments, audit |
| `TENANTS` | tenants | markets, trading, payments, market-data, audit |
| `PAYMENTS` | payments | trading, audit |

The "read by" column follows the services' READMEs and contracts; a service's own README is the authority. A stream that
does not exist yet is created by its publisher on the first connection, and one that is gone (the broker came back with an
empty disk) with the publisher's next try, without a restart; a consumer of a missing stream logs and retries.

## Run locally

```bash
docker compose up -d --wait      # nats://localhost:4222, monitoring at http://localhost:8222/healthz
docker compose down -v           # stop and delete the stored streams
```

[`compose.yaml`](compose.yaml) runs the NATS version the services pin (`nats:2.15.2-alpine`), with JetStream on a
volume, and publishes the client and monitoring ports on 127.0.0.1 only. Another NATS that publishes the same ports, such
as a service's own compose file, clashes with it: start one or the other.

## Checks

Run with Helm 4.3.1 and kubeconform 0.8.0:

```bash
helm dependency list helm                                   # status "ok": the vendored chart matches Chart.yaml
helm lint helm --namespace prod --strict [-f helm/values-dev.yaml | -f helm/values-prod.yaml]
helm template broker helm --namespace prod -f helm/values-prod.yaml > render-prod.yaml
kubeconform -strict -summary -kubernetes-version 1.35.0 render-prod.yaml     # the same for the dev values
```

The pull-request check `chart-rules / test` ([`chart-ci.yml`](.github/workflows/chart-ci.yml)) runs these, plus
actionlint, a check that the NATS chart is one exact version and vendored, and the rules of the broker on both renders: a
Service called `nats`, ClusterIP only (no LoadBalancer, NodePort or host port anywhere), JetStream file storage on a
claim, one replica, the exporter with JetStream metrics and its annotations, a `helm test` hook, and a NetworkPolicy in
the prod render that admits Prometheus and KEDA and opens no port to the whole namespace.

The runtime claims above (non-root, read-only root file system, `1Gi` and `64Mi` parsed by the server, health on the probe
paths, the smoke-test script passing twice in a row and leaving no stream behind, the full-store behaviour) were checked
by running the chart's image digest, configuration and security settings in Docker, and the smoke-test script in nats-box
with its own restricted settings. In the cluster the broker runs since 2026-12-25, and every release runs the smoke test there.

## Deploy

A push to `main` releases the commit. The pipeline ([`ci-cd.yml`](.github/workflows/ci-cd.yml), which calls the
organization's shared workflow with `build-image: false`, ADR-051) writes it into the repository
[`deployments`](https://github.com/RSO-ekipa10/deployments), and Argo CD applies the chart in the namespace `prod` with
`values-prod.yaml`, waits for the server and runs the smoke test. The test's hook stands in the chart twice, for Helm and
for Argo CD, which skips Helm's. A version whose test fails is taken back (ADR-048). While the cluster is off, the version
only waits there for the next start.

A manual run (input `sha`) releases the chart of an earlier commit of `main` again. The disk with the streams stays
whatever happens to a release: `deployments` never deletes what this chart has made. The chart needs no Kubernetes
Secret, and the NATS chart is vendored, so nothing is downloaded to render it. Releasing needs the organization variable
`RELEASE_APP_CLIENT_ID` and the organization secret `RELEASE_APP_KEY`.

The rules the shared workflow does not know stay in [`chart-ci.yml`](.github/workflows/chart-ci.yml), a second job
`chart-rules` of the same caller (check `chart-rules / test`). On a push to `main` the job `pipeline` waits for it, so
nothing that breaks a rule of the broker is released.

The order does not matter: the services start without the broker (see "How the services connect").

## Update the NATS chart

Dependabot cannot update the dependency (a bump must also replace the packaged chart in `helm/charts/`, which only
`helm dependency update` does), so update it by hand when a new stable version appears. Find it in the repository index
(`https://nats-io.github.io/k8s/helm/charts/index.yaml`, newest `nats` entry that is not a pre-release), set the exact
version in `helm/Chart.yaml`, run `helm dependency update helm`, commit `helm/charts/` and `helm/Chart.lock`, raise
`appVersion` and the chart `version`, and move the image digest and tag in `helm/values.yaml` (and the compose file) to
the server version of the new chart. Read the chart's `UPGRADING.md` in the archive first. The pipeline fails when the
vendored chart does not match `Chart.yaml` or the lock.

## Follow-ups and open questions

1. **Per-service NATS users (not built).** One NATS user per service in the server's `authorization` block, with
   permissions limited to what the service does (publish on `chance.<its service>.>` and manage its own stream, read
   the streams it consumes, manage only its own durable consumers). The password would sit in a Kubernetes Secret next to
   the service's `<service>-env`, and `NATS_URL` stays unchanged: market-data's README says the URL carries no user name
   or password, so each client would take them from two new settings. Not done because all seven services need a
   credential and a code change in their NATS connection, plus a Secret, its rotation and a coordinated rollout across
   seven repositories, none of which this repository can do alone. **A known limit until then:** the NetworkPolicy is the
   only control, and every Pod it admits has every right on every stream. One that was taken over, the market maker for
   example, could publish a forged `DepositSucceeded`, for which trading credits money to any user; read all events of all
   organizations; and purge or delete the streams of the other services. Whoever may create Pods in `prod` can give one an
   admitted label and do the same.
2. **The speed of the sync on the Azure disk** is to be measured in the cluster ("Storage and memory").
3. **One server is a single point of failure.** A pod restart (node upgrade, crash) is a short outage during which the
   services keep working and their events wait in the outboxes. Losing the volume loses the streams and the consumer
   positions: the services create both again without a restart, market-data rebuilds from its own copy of the events
   (ADR-032), and the outboxes keep rows for as long as the streams keep messages (30 days by default), but a consumer without its own
   inbox history may see events again (every consumer deduplicates by event id). An event that was published but not yet
   read by a consumer is lost with the volume: the outboxes do not send it a second time. There is no backup of the
   claim; add one only if the demo needs it.
4. **No TLS inside the cluster.** Fine for traffic that never leaves the cluster network; revisit together with the
   users in follow-up 1.
5. **A high-availability demo** (two nodes for one day) would need a three-server NATS cluster with replicated streams
   (`replicas: 3` in the services' stream settings, a code change) and the PodDisruptionBudget back. Not needed now.
