# Migration Guide: Per-Platform Charts → Unified `tracebloc` Chart

This guide explains how to migrate from the legacy per-platform charts (`aks/`, `bm/`, `eks/`, `oc/`) to the unified `client/` chart.

## The MySQL passwords are in `mysql-credentials` only

**What changed.** Since 1.9.205 the chart has written the MySQL passwords into
`mysql-credentials` and, for a rollback to an older chart, a second copy into
`<release>-secrets`. The second copy is gone: `<release>-secrets` now holds
`TRACEBLOC_CLIENT_ID`, `TRACEBLOC_CLIENT_PASSWORD` and
`TRACEBLOC_POD_TOKEN_SIGNING_SECRET`, and an upgrade removes the rest from it.

**What you have to do: nothing,** unless something of your own reads a MySQL
password from `<release>-secrets`. Point it at the same key in
`mysql-credentials`. No password changes.

**The oldest version you can roll back to is 1.18.80.** It reads the MySQL
passwords from `mysql-credentials`, as this version does.

## `ingestRunToken` is on unless you set it off

**What changed.** A secure environment whose values carry no
`ingestRunTokenByEnv` map, or no entry for its environment, now resolves
`ingestRunToken` on: each ingestion run gets its own backend token, scoped to
ingestion and valid for one run and 24 hours, instead of the secure
environment's shared backend token. Before, such a secure environment resolved
it off. That is mainly one upgraded with plain `--reuse-values` from a chart
older than 1.9.198. An explicit `false`, in `ingestRunToken` or in the map,
turns it off. It also stays off, when neither key says anything, on a secure
environment whose pinned ingestor is labelled older than v0.8.70: plain
`--reuse-values` keeps the old chart's pin, for example v0.8.65 from 1.9.197.

**What you have to do: nothing,** unless you pin the ingestor yourself. Every
ingestor this chart version pins supports the per-run token, as does every
ingestor since data-ingestors v0.8.70.

**If you pin an ingestor older than v0.8.70** with `images.ingestor.digest`,
its backend calls fail under a per-run token. Before you upgrade, either
remove the pin, so the chart's own ingestor runs, or set
`ingestRunToken: false`.

## Usage events follow your account's answer to usage reporting

**What changed.** The installer now passes your account's answer to usage
reporting to the chart as `telemetryCollector.usageReporting.answer` (`yes`,
`no`, or empty when the CLI does not print one). The chart follows it while
`telemetryCollector.usageReporting.followAnswer` is `true`, the default:

- The log Collector runs only when the answer is `yes`. With any other answer,
  no usage event leaves your secure environment, even with
  `telemetryCollector.enabled: true`, and the `<release>-telemetry-status`
  ConfigMap records `off-usage-reporting-not-yes`.
- `telemetryCollector.enabled: false` still turns usage events off, whatever
  the answer.
- Nothing recorded before your current yes leaves. While the answer is not
  `yes`, a `<release>-telemetry-purge` DaemonSet empties the Collector's
  stored read positions and queue on every node. When it is `yes` again, each
  Collector pod first empties anything left from before, on a node that was
  down the whole time too. The `<release>-telemetry-status` ConfigMap records
  the current yes as `answerEpoch`, a random token each new yes replaces.
- Metering is not a usage event and is unaffected: usage records, compute
  records and model downloads travel on their own routes.

**What you have to do: nothing.** To change your answer, change it in your
account and run the installer again.

## A training starts only through the outbound gate

**What changed.** jobs-manager now gets `TRACEBLOC_REQUIRE_REQUESTS_PROXY=true`.
A training that could not get its token for the outbound gate is refused and
reported, instead of starting with the queue credentials in its own
environment. The chart always runs the gate, so on a working client no
training is refused.

`env.TRACEBLOC_REQUIRE_REQUESTS_PROXY`, `env.TRACEBLOC_REQUESTS_PROXY_URL` and
`env.REQUESTS_PROXY_URL` no longer reach jobs-manager: it always sends training
through the chart's own gate.

**What you have to do: nothing.** A jobs-manager build that predates the switch
ignores it and runs as before.

## pods-monitor and resource-monitor no longer hold the client's credential

**What changed.** Both monitors send only through the outbound gate, which signs
in with the client's credential itself, so the chart no longer gives them that
credential:

- pods-monitor and resource-monitor no longer get `TRACEBLOC_CLIENT_ID` or
  `TRACEBLOC_CLIENT_PASSWORD`.
- The copy of `<release>-secrets` in the node-agents namespace is gone; the
  upgrade removes it. Only resource-monitor read it.
- An `env.CLIENT_PASSWORD` or `env.TRACEBLOC_CLIENT_PASSWORD` value no longer
  reaches pods-monitor, as `env.CLIENT_ID` already did not.

jobs-manager and the outbound gate keep reading the credential from
`<release>-secrets`.

**What you have to do: nothing.** A monitor you pinned to an older build with
`images.podsMonitor.digest` or `images.resourceMonitor.digest` still signs in
itself, fails without the credential, and stops reporting. Clear the pin to run
the build this chart names:

```bash
helm upgrade <release> tracebloc/client -n <namespace> \
  --reset-then-reuse-values --set images.resourceMonitor.digest= \
  --set images.podsMonitor.digest=
```

## The outbound gate refuses what is not on the list, by default

**What changed.** `egressGate.mode` is `enforce` by default. The outbound gate
refuses a message that is not on the list of what may leave: nothing of it
leaves, and the outbound record lists it as refused. Before, the default was
`report`: such a message left, and the outbound record marked it as would be
refused.

On patient data, a training's preprocessing state leaves only as a JSON
document, which the gate reads whole and checks before any of it leaves. The
gate refuses the pooled preprocessing statistics of a federated training, which
stops at its first cycle.

**What you have to do: nothing.** The hourly auto-upgrade moves a secure
environment that never set the mode to `enforce`, and keeps a mode you set. To
have the gate send such a message and only mark it:

```bash
helm upgrade <release> tracebloc/client -n <namespace> \
  --reset-then-reuse-values --set egressGate.mode=report
```

**Upgrading with plain `--reuse-values`** replays the previous chart's values,
so a release that ran `report` keeps it; `--reset-then-reuse-values` takes the
new default. A release whose stored values have no `egressGate` keys gets
`enforce` either way.

## The outbound gate can refuse what is not on the list

**What changed.** `egressGate.mode` takes `enforce` as well as `report`. With
`enforce`, the outbound gate refuses a message that is not on the list of what
may leave: nothing of it leaves, and the outbound record lists it as refused.
The gate checks a training's messages under the mark its dataset was given at
ingest. Any other value is refused when the chart renders.

On patient data, `enforce` refuses:
- the preprocessing file a training uploads with its weights, so that upload is
  refused and the training fails;
- the pooled preprocessing statistics of a federated training, which stops at
  its first cycle.

**What you have to do: nothing.** The default stays `report`. To have the gate
refuse, set the mode on the release; the hourly auto-upgrade keeps it:

```bash
helm upgrade <release> tracebloc/client -n <namespace> \
  --reset-then-reuse-values --set egressGate.mode=enforce
```

## Service database accounts are always on, and prod ingests with ingestor 0.12

**What changed.** jobs-manager creates the two service database accounts,
`tb_meta` and `tb_ingest`, in every secure environment, and the data plane signs
in to MySQL with them instead of `edgeuser`. The `serviceDbAccounts` and
`serviceDbAccountsByEnv` values are retired. A stored `false` in either is
ignored: the secure environment moves to the service accounts on its next
upgrade, and the upgrade's notes name the value they ignored.

Prod secure environments run the ingestor from the `0.13` line (the `0.12` line until December 2026)
(`images.ingestor.prodDigestServiceDb`), which reads FASTA folders, four-channel
images, images of mixed sizes and tabular data with a text column. The older
prod pin `images.ingestor.prodDigest` is gone, and a value stored under that name
is ignored. So the per-run ingestion token is on in every prod secure
environment too.

**What you have to do: nothing.** The hourly auto-upgrade moves the secure
environment. To clear the notice, drop the stored value:

```bash
helm upgrade <release> tracebloc/client -n <namespace> \
  --reset-then-reuse-values --set serviceDbAccounts=null --set serviceDbAccountsByEnv=null
```

**In the same upgrade.** On a secure environment that has rotated its MySQL
root password and uses per-experiment database credentials, jobs-manager also
narrows and then removes `edgeuser` at the start that creates the service
accounts. An ingestion that started before the upgrade can fail then; ingest
that dataset again.

**Upgrading with plain `--reuse-values`** (Helm older than 3.14) keeps the old
chart's defaults, so the secure environment keeps the ingestor it ran. Upgrade
with `--reset-then-reuse-values` to pick up the new pin.

## The installer reads the stage from `TRACEBLOC_ENV` only

**What changed.** The installers (`install.sh`, `install.ps1`) take the stage
a client is installed for from the shell variable `TRACEBLOC_ENV` alone. The
older `CLIENT_ENV` is ignored: a shell that sets only `CLIENT_ENV` installs
against prod, and the installer's sign-in goes to prod with it. The Windows
installer no longer hands `CLIENT_ENV` to the install it runs in WSL.

**What you have to do.**
- **Nothing**, unless you set `CLIENT_ENV` yourself before running the
  installer. Set `TRACEBLOC_ENV` instead, with the same value.
- **A client installed already** keeps the stage stored in its release's values
  when it is updated. Installed again from scratch, it takes the stage from
  `TRACEBLOC_ENV`.

## A secure environment last updated before 1.9.180 is reinstalled

**What changed.** The chart reads the credentials in `<release>-secrets` and
`mysql-credentials` under their `TRACEBLOC_` keys only. A chart older than
1.9.180 wrote them under the older names alone, so a secure environment that has
not been updated since then holds none of the `TRACEBLOC_` keys. The upgrade refuses
it rather than generating new MySQL passwords over a database that still has the
old ones: the release stays as it is, and the error (in the auto-upgrade Job's
log, or from your `helm upgrade`) says the Secret has no `TRACEBLOC_CLIENT_ID`
and `TRACEBLOC_CLIENT_PASSWORD` keys. Setting `clientId` and `clientPassword`
does not get past it.

**What you have to do.** Nothing, if the secure environment was updated at any time
since 1.9.180. Otherwise reinstall it: `tracebloc delete`, then run the
installer again. On a cluster you manage with Helm, `helm uninstall <release> -n
<ns>`, `kubectl -n <ns> delete pvc mysql-pvc`, then install the chart again
([docs/INSTALL.md](../docs/INSTALL.md)). Reinstalling deletes the secure
environment's data, so its datasets are ingested again; use cases and models stay on
tracebloc. A release Secret you created by hand without the `TRACEBLOC_` keys is
refused the same way: add `TRACEBLOC_CLIENT_ID` and `TRACEBLOC_CLIENT_PASSWORD`
to it instead.

With `hostPath.enabled`, deleting the claim does not delete the database: the
files stay on the node, and MySQL either does not start over them or refuses the
new passwords. Between the uninstall and the install, also delete the `client-pvc`
and `client-logs-pvc` claims (the uninstall removes the volumes they are bound
to) and empty `<hostPath.root>/<release>/mysql` on the node (`hostPath.root` is
`/tracebloc` unless you set it).

## The auto-upgrade checks each chart's signature

**What changed.** Before every upgrade, the hourly auto-upgrade checks the new
chart against the Sigstore bundle its release attaches beside it, signed by
tracebloc's release workflow, and upgrades from that checked file. A chart with
no bundle, or one that does not verify, is not installed: the release stays as
it is, and the Job's log says *This release isn't signed by tracebloc, so nothing
was changed*.

- The CronJob's pod has a new init container, `cosign`, from
  `ghcr.io/sigstore/cosign/cosign` pinned by digest (`autoUpgrade.cosign.image`).
  It takes the helm container's resources, so the pod reserves no more.
- Sigstore's public keys ship with the chart, so the check reaches no new host.

**What you have to do: nothing**, unless you mirror. With `global.imageRegistry`,
copy the cosign image too (`scripts/list-images.sh` lists it). With your own chart
repository in `autoUpgrade.repoUrl`, serve each chart's `.tgz.bundle` beside it.

## The log Collector sends only usage events

**What changed.** The telemetry Collector sends only the events tracebloc's own
services record about their work, such as a sign-in or a training pod that
failed: each event's name and fields, every field cut to 1024 characters,
through the outbound gate. Every other line those services write to their logs
stays in your secure environment. Before, the Collector sent those lines too,
with credentials scrubbed from them.

**What you have to do: nothing.** A service's full log is still on the machine:
read it with `kubectl logs`.

## `ingestRunToken` is on for `prod`

**What changed.** `ingestRunTokenByEnv.prod` is now `true`, as `dev` and `stg`
are. In a **prod** secure environment, each ingestion run now gets its own
backend token, scoped to ingestion and valid for one run and 24 hours, instead
of the secure environment's shared backend token (see 1.9.198 below for how).
The run's token carries the mark you give the dataset at ingest, so a dataset
you mark as open data or synthetic data is no longer read as patient data.

**What you have to do: nothing.** The prod ingestor and the prod backend both
support the per-run token.

**To keep a prod secure environment as it was**, set `ingestRunToken: false`.

**Upgrading with plain `--reuse-values`** keeps the value the release already
stored, so the setting stays off there. `--reset-then-reuse-values`, which the
auto-upgrade runs, picks up the new default.

## The log Collector no longer waits for the telemetry token

**What changed.** The chart decides whether to run the telemetry Collector
without looking for the telemetry token Secret, which the Collector no longer
reads. With `telemetryCollector.enabled` unset, the Collector runs from the first
install. With `telemetryCollector.enabled: true`, an install no longer fails when
that Secret is missing.

- The `<release>-telemetry-status` ConfigMap records `enabled`,
  `disabled-by-operator` or `skipped-incomplete-values`. It no longer records
  `skipped-no-token`.
- The auto-upgrade CronJob upgrades only to a newer published chart. It no
  longer runs `helm upgrade` on the chart version already installed when the
  Secret appears.
- jobs-manager still writes the telemetry token Secret. Nothing reads it.

**What you have to do: nothing.**

## The outbound gate replaces the requests-proxy

**What changed.** The `<release>-requests-proxy` Deployment is gone. In its place
the `<release>-egress-gate` Deployment runs the outbound gate: the one service a
training sends its results through. It checks each message against the list of
what may leave and keeps a record on the machine of every message, in a new 2Gi
claim, `<release>-egress-record`. It runs in report mode
(`egressGate.mode: report`): nothing is refused yet, and a message that is not on
the list is sent and recorded.

The Service `requests-proxy-service` stays, and now selects the gate's pods, so a
training that was running during the upgrade keeps sending. The new Service
`egress-gate` carries the same port and the record's read-only port, `record`.
No pod can connect to the record port: the gate's NetworkPolicy admits only its
send port, and the owner reads the record through the Kubernetes API.

`images.requestsProxy` and `resources.requestsProxy` keep their names and now
pin and size the gate's `gate` container. `egressGate.record.resources` sizes the
`record` container, which requests nothing by default.

The `gate` container reads the client's credential from the release's Secret and
runs as its own ServiceAccount, `<release>-egress-gate`. A ClusterRole and
ClusterRoleBinding of the same name let it create TokenReviews and nothing else,
so it can check which of the client's own services is sending. Only the `gate`
container holds that account's token. With `clusterScope: false` the chart
creates neither, as for jobs-manager.

**What you have to do: nothing.** On a cluster where the Kubernetes API server
does not run on the node of the gate's pod and the CNI enforces NetworkPolicy,
the API server cannot reach the record port either: reading the record needs an
ingress rule for the API server's addresses.

**Upgrading with plain `--reuse-values`** works too: when the stored values have
no `egressGate` keys, the chart renders the same defaults.

## The log Collector sends through the outbound gate

**What changed.** The telemetry Collector DaemonSet no longer sends its records
to tracebloc itself. It sends them to the outbound gate's `egress-gate` Service
in the release namespace, which checks each batch against the list of what may
leave, keeps it in the outbound record and sends it on with the client's
credential. The Collector proves who it is with its own ServiceAccount token,
which Kubernetes mounts into the pod and renews every hour. It no longer reads
the telemetry token for that, and no longer uses the proxy settings: the gate's
requests carry them.

- `telemetryCollector.authScheme` is gone. A value stored in an existing release
  is ignored.
- jobs-manager still writes the telemetry token Secret.
- A container's log line is free text, which the list does not cover. In report
  mode, the default, the gate sends it and the outbound record marks it as
  would be refused. With `egressGate.mode: enforce` the gate refuses it, and the
  Collector's records no longer leave your secure environment.

**What you have to do: nothing.**

## The image-refresh CronJob is off on prod

**What changed.** `imageRefresh.enabled` is now `""`, which means: off where
`env.TRACEBLOC_ENV` (or the legacy `env.CLIENT_ENV`) resolves to prod, every
spelling of it included (`prod`, `production`, or unset), and on for `dev` and
`stg`. `true` and `false` still switch it on or off on any stage.

A prod secure environment runs the control-plane images its chart version names
(`images.prodDigests`), and nothing re-images them between chart releases: a new
build reaches it as the next chart. On a published chart with the digests in
place, nothing changes, because the CronJob had nothing to refresh there and was
not rendered.

**Where you notice it on prod.** An image no digest pin covers: an
`images.<image>.digest` pin the chart ignores (resolved on another registry),
`images.prodDigests=null`, or a chart packaged from git. Before, the CronJob
came back and re-pinned that image from the live registry every 15 minutes. Now
the image runs its tag with `imagePullPolicy: Always` and moves when its pod
restarts, and `helm install/upgrade` says so in its notes.

**What you have to do: nothing.** `dev` and `stg` secure environments keep the
CronJob.

**To keep the CronJob on a prod secure environment**, set
`imageRefresh.enabled: true`. It is user-supplied, so the hourly auto-upgrade
keeps it:

```bash
helm upgrade <release> tracebloc/client -n <namespace> \
  --reset-then-reuse-values --set imageRefresh.enabled=true
```

**Upgrading with plain `--reuse-values`** keeps the value the release already
stored, so the CronJob stays where it rendered. `--reset-then-reuse-values`,
which the auto-upgrade runs, picks up the new default.

## Restricted DNS is on by default

**What changed.** `restrictedDns.enabled` is now `""`, which means: on wherever
the egress gateway routes trainings (`egressProxy.routeWorkloads`) or
`restrictedDns.allowlist` names zones, so on every secure environment the
installer sets up, not only on the macOS node. `true` and `false` still switch it
on or off. The chart runs a small DNS resolver,
`restricted-dns-service`, in the release namespace. Trainings and ingestion runs
resolve only the cluster's own names through it, every other name gets
NXDOMAIN, and they can reach no other DNS server. So no data can leave in the
name of a DNS lookup. They still reach tracebloc through the egress gateway,
which resolves for them. The training NetworkPolicy allows DNS to the resolver
only, and a new NetworkPolicy, `<release>-ingestion-dns`, does the same for
ingestion runs.

**What you have to do: nothing,** with the jobs-manager image this chart pins
and `egressProxy.routeWorkloads` on (the default). Check your values if they
change any of these:

- `restrictedDns.clusterDomain` must be the cluster's DNS domain,
  `cluster.local` unless the cluster was set up with another.
- On a node-local DNS cache, set `restrictedDns.upstream` to its IP.
- With `egressProxy.routeWorkloads` off it stays off, as before, unless
  `restrictedDns.allowlist` names the zones trainings resolve.

**A training that runs during the upgrade** keeps the cluster DNS its pod
started with, which the new policy blocks, so it can fail. The hourly
auto-upgrade waits while the secure environment trains
(`autoUpgrade.deferWhileTraining`).

**To keep it off**, set `restrictedDns.enabled: false`. Trainings and ingestion
runs then use the cluster DNS again, which forwards any name to the
internet. It is user-supplied, so the hourly auto-upgrade keeps it. On the
macOS node the installer turns it on again on every run.

```bash
helm upgrade <release> tracebloc/client -n <namespace> \
  --reset-then-reuse-values --set restrictedDns.enabled=false
```

**Upgrading with plain `--reuse-values`** keeps the value the release already
stored, so restricted DNS stays off there. `--reset-then-reuse-values`, which
the auto-upgrade runs, picks up the new default.

## `ingestRunToken` is on for `stg`

**What changed.** `ingestRunTokenByEnv.stg` is now `true`; `dev` stays `true`
and `prod` stays `false`. In a **stg** secure environment, each ingestion run
now gets its own backend token, scoped to ingestion and valid for one run and
24 hours, instead of the secure environment's shared backend token (see 1.9.198
below for how).

**What you have to do: nothing,** on any environment. The staging ingestor and
the staging backend both support the per-run token.

**To keep a stg secure environment as it was**, set `ingestRunToken: false`.

**Upgrading with plain `--reuse-values`** keeps the value the release already
stored, so the setting stays off there. `--reset-then-reuse-values`, which the
auto-upgrade runs, picks up the new default.

## The installer writes the stage as `env.TRACEBLOC_ENV` only

**What changed.** The values file the installer generates used to carry a dev
or staging client's stage twice, as `env.TRACEBLOC_ENV` and `env.CLIENT_ENV`,
with one value. It now writes `env.TRACEBLOC_ENV` alone. The chart has read
`env.TRACEBLOC_ENV` first since 1.9.122, and so do the installer's own checks
and the tracebloc CLI, so every client resolves the same stage as before. A
prod client is unchanged: the installer writes no stage for it, and the chart
resolves prod.

The installer reads the stage from the shell's `TRACEBLOC_ENV` only (see
"The installer reads the stage from `TRACEBLOC_ENV` only" above).

**What you have to do.**
- **Nothing**, unless you read the release's values yourself.
- **Scripts of your own that read the stage from `helm get values`** must read
  `env.TRACEBLOC_ENV`, falling back to `env.CLIENT_ENV` for a release installed
  before this change. The chart reads them in that order.
- **A values file you wrote yourself** keeps working with either key. Prefer
  `env.TRACEBLOC_ENV`: the chart stops reading `env.CLIENT_ENV` after
  2027-06-30.

## Upgrading to 1.12.11 — the last older environment variable names are gone: `NODE_NAME`, `CHART_NAME`, `REPO_URL`

**What changed.** 1.9.218 stopped setting the older environment variable names
beside their `TRACEBLOC_` names, but kept three, because a component still read
them under the old name alone. From 1.12.10 on, the control-plane images that
prod edges run read the `TRACEBLOC_` name first, so this release stops setting
all three:

- **`NODE_NAME`** on jobs-manager and the resource monitor. They get the name of
  the node they run on as `TRACEBLOC_NODE_NAME` only (the pod's `spec.nodeName`,
  as before). The older name was kept for the telemetry library in the
  control-plane images, which reports the node in each record.
- **`CHART_NAME` and `REPO_URL`** on the auto-upgrade CronJob. It gets the chart
  it upgrades to as `TRACEBLOC_CHART_NAME` and `TRACEBLOC_HELM_REPO_URL` only
  (from `autoUpgrade.chartName` and `autoUpgrade.repoUrl`, as before). The older
  names were kept for the MySQL migration run, which reads the chart source off
  this CronJob.

Nothing changes in your values. The node name reaches the heartbeat, the
resource monitor and telemetry as before, and the auto-upgrade and the MySQL
migration find the chart as before.

**What you have to do.**
- **Nothing**, unless you read the pods' environment yourself or run a
  control-plane image that the chart does not name.
- **Scripts of your own** that read `NODE_NAME` from a jobs-manager or resource
  monitor pod, or `CHART_NAME` / `REPO_URL` from the auto-upgrade CronJob, must
  read `TRACEBLOC_NODE_NAME`, `TRACEBLOC_CHART_NAME` and
  `TRACEBLOC_HELM_REPO_URL`.
- **A jobs-manager image you pinned yourself** (`images.jobsManager.digest`)
  must be the build chart 1.12.10 names, or a later one. An older build still
  runs, but its telemetry records can lose the node name, and its MySQL
  migration can fail to find the chart. Clear the pin to run the images this
  chart version names.
- **A mirror (`global.imageRegistry`)** must serve the control-plane images
  chart 1.12.10 names, or later ones, for the same reason. Refresh its copies
  before upgrading.

**Going back.** `helm rollback` restores the older revision's workloads with
both names. `helm upgrade --version 1.12.10` works too, since every earlier
chart sets both names.

## Upgrading to 1.10.0 — MySQL 8.4 is the default engine

**What changed.** The chart's default MySQL image is now MySQL 8.4, a
multi-architecture image (amd64 and arm64) pinned by digest. Until this release
the default was the MySQL 5.7-lineage image, which runs on amd64 only, and 8.4
was an option for new installs. The installer now gives every new install 8.4,
on every architecture.

MySQL 8.4 cannot open a MySQL 5.7 data directory. The chart's MySQL format
guard checks this before the database starts, so a mismatch stops the upgrade
instead of touching your data.

**What you have to do.**
- **A new install, or a client that already runs MySQL 8.4: nothing.** A client
  on 8.4 carries `images.mysqlClient.tag: "8.4"` in its values and keeps it.
- **A client that still runs MySQL 5.7** (check with
  `kubectl -n <namespace> get deploy mysql-client -o jsonpath='{.spec.template.spec.containers[0].image}'`:
  an image ending in `@sha256:f546e47f…` or `:prod` is 5.7) keeps 5.7 only if
  its values say so. Without that, its upgrade to this version renders 8.4 over
  the 5.7 data, the format guard refuses, and the upgrade fails:
  - the hourly auto-upgrade rolls back to your current version and tries again
    on the next run, and each attempt restarts MySQL;
  - a manual `helm upgrade` without `--atomic` leaves MySQL stopped until you run
    `helm rollback <release> -n <namespace>`.

  Pin 5.7 explicitly to stay on it:

  ```bash
  helm upgrade <release> tracebloc/client -n <namespace> \
    --reset-then-reuse-values \
    --set images.mysqlClient.tag=prod \
    --set images.mysqlClient.digest=sha256:f546e47fb339e0982c902cef063b081ccf2cbbaf35b475287d583b9bf3163354
  ```

  Re-running the installer on a 5.7 client writes this pin for you. To move a
  5.7 client to 8.4, contact support@tracebloc.io: the migration runs on your
  client, and your data never leaves it.

**Going back.** `--version 1.9.218` restores the 5.7 default. A client on 8.4
whose values do not name the 8.4 image must add `--set images.mysqlClient.tag=8.4
--set images.mysqlClient.digest=""` before it goes back, or the older chart
would start 5.7 over its 8.4 data.

## The ingestor chart 0.2.2 — the post-install hook sets the `TRACEBLOC_` names only

**What changed.** The `ingestor` chart's post-install hook used to set its two
settings twice, as `TRACEBLOC_JOBS_MANAGER_ENDPOINT` / `JOBS_MANAGER_ENDPOINT` and
`TRACEBLOC_SUBMIT_PATH` / `SUBMIT_PATH`. From 0.2.2 it sets only the `TRACEBLOC_`
names. The hook's own script reads them first, so an ingestion submitted with
0.2.2 behaves exactly as before.

**What you have to do: nothing.** Your values (`jobsManager.endpoint`,
`jobsManager.submitPath`) keep their names. **Going back:** an older ingestor
chart version sets both names and reads either, so `--version 0.2.1` still works.

## Upgrading to 1.9.218 — the pods carry the `TRACEBLOC_` environment variable names only

**What changed.** Until this release the chart set each renamed tracebloc
environment variable on its workloads twice: under its `TRACEBLOC_` name and under the older
name it replaced (for example `TRACEBLOC_CLIENT_ID` and `CLIENT_ID`,
`TRACEBLOC_ENV` and `CLIENT_ENV`, `TRACEBLOC_META_USER` and `TB_META_USER`), with
one value. Every tracebloc component that runs against this chart reads the
`TRACEBLOC_` name first, so from this release the chart sets only the
`TRACEBLOC_` name on jobs-manager, the requests proxy, the resource monitor, the
auto-upgrade and image-refresh CronJobs, the storage and egress checks and the
MySQL format guard. The same goes for the operator settings you pass through
`env:`: `env.EMIT_TOPOLOGY` (or `env.TRACEBLOC_EMIT_TOPOLOGY`) now reaches the pod
as `TRACEBLOC_EMIT_TOPOLOGY` only.

Unchanged:
- **Your values.** The `env.*` keys you set (`env.RESOURCE_REQUESTS`,
  `env.GPU_LIMITS`, `env.CLIENT_ENV`, ...) keep their names and their meaning.
- **The protected names** `MYSQL_*`, `DB_BOOTSTRAP_*`, `DB_USER` and
  `DB_PASSWORD`, which have no `TRACEBLOC_` spelling.
- **Three older names the chart still sets beside their `TRACEBLOC_` name**,
  because a component still reads them under the old name: `CHART_NAME` and
  `REPO_URL` on the auto-upgrade CronJob, and `NODE_NAME` on jobs-manager and the
  resource monitor.

**What you have to do.**
- **Nothing**, unless you read the pods' environment yourself.
- **Scripts of your own that read a tracebloc pod's environment** (`kubectl exec
  ... env`, `kubectl set env --list`, or a `jsonpath` on `env`) must read the
  `TRACEBLOC_` name. The tracebloc CLI from 0.10.63 does.
- **A control-plane image you pinned yourself** (`images.jobsManager.digest`,
  `images.podsMonitor.digest`, `images.resourceMonitor.digest`) must be a build
  that reads the `TRACEBLOC_` names; an older build loses those settings. Clear
  the pin to run the images this chart version names.
- **A client that pulls the tracebloc images from Docker Hub**
  (`images.traceblocRegistry=docker.io`, or `global.imageRegistry=docker.io`)
  must clear that value. Docker Hub has been a frozen archive since 2026-09-19:
  its control-plane images are older builds that read only the legacy names, so
  a jobs-manager pulled from there would sign in with an empty client id. The
  chart refuses that render and names the fix. A refused render fails the fleet
  auto-upgrade, so such a client stays on 1.9.217 until the value is cleared:

  ```bash
  helm upgrade <release> tracebloc/client -n <namespace> \
    --reset-then-reuse-values --set images.traceblocRegistry=
  ```

  The same holds for any host under `docker.io` (`index.docker.io`,
  `registry-1.docker.io`), in any case, with any port or path.
- **A mirror (`global.imageRegistry`)** must serve control-plane images built
  on or after 2026-09-28, the first that read the `TRACEBLOC_` names. The chart
  cannot see how old a mirror's copies are, so refresh them before upgrading.

**Going back.** `helm rollback` restores the older revision's workloads as they
were, both names included. `helm upgrade --version` to an older chart works
too: every chart before this one set both names. Pointing the tracebloc images
at Docker Hub is not a way back any more (above).

## Upgrading to 1.9.218 — credential Secret keys are written under their `TRACEBLOC_` names only

**What changed.** The chart writes every credential key in `<release>-secrets`,
its node-agents copy and `mysql-credentials` under its `TRACEBLOC_` name only.
Since 1.9.180 it wrote each one under both names; since 1.9.196 every pod has read
the `TRACEBLOC_` key. The legacy keys are no longer written, and the upgrade
removes them from the live Secrets:

| No longer written | Written (unchanged value) |
|---|---|
| `CLIENT_ID`, `CLIENT_PASSWORD` | `TRACEBLOC_CLIENT_ID`, `TRACEBLOC_CLIENT_PASSWORD` |
| `POD_TOKEN_SIGNING_SECRET` | `TRACEBLOC_POD_TOKEN_SIGNING_SECRET` |
| `TB_CREDMGR_PASSWORD`, `TB_META_PASSWORD`, `TB_INGEST_PASSWORD` | `TRACEBLOC_CREDMGR_PASSWORD`, `TRACEBLOC_META_PASSWORD`, `TRACEBLOC_INGEST_PASSWORD` |

`MYSQL_ROOT_PASSWORD` and `DB_BOOTSTRAP_PASSWORD` keep their names. For the
environment variables inside the pods, see the section above.

**What you have to do.**
- **Upgrade the tracebloc CLI to 0.10.63 or later.** An older CLI looks for the
  client id only under `CLIENT_ID`; the platform asks it to upgrade.
- **Scripts of your own that read the Secret** (`kubectl get secret ... -o
  jsonpath='{.data.CLIENT_ID}'`, or a manifest of yours with a `secretKeyRef`
  onto one of these keys) must read the `TRACEBLOC_` key.
- **Rotating a credential by hand:** set the `TRACEBLOC_` key (`docs/SECURITY.md`
  §6.1). A legacy key set beside it is ignored.

**A Secret with only the legacy keys is refused.** When the live Secret has
neither `TRACEBLOC_CLIENT_ID` nor `TRACEBLOC_CLIENT_PASSWORD` (it was last written
by a chart older than 1.9.180, or created by hand without them), the upgrade stops
before it changes anything: updating in place would generate new MySQL passwords
while the existing database still holds the old ones. Reinstall that environment:
delete it with `tracebloc delete` and run the installer again, or on a cluster you
manage with Helm, `helm uninstall <release> -n <ns>` and `kubectl -n <ns> delete
pvc mysql-pvc`, then install the chart again. Reinstalling deletes the
environment's data; its datasets are ingested again. With `hostPath.enabled` there
is one more step, see
[A secure environment last updated before 1.9.180 is reinstalled](#a-secure-environment-last-updated-before-19180-is-reinstalled).
If you created the Secret by hand, add both `TRACEBLOC_` keys to it instead.

**Going back:** `helm rollback` restores the older revision's Secret as it was.
`helm upgrade --version` to a chart from 1.9.180 on works too, because those
charts read the `TRACEBLOC_` keys. A chart older than 1.9.180 reads only the
legacy keys, so do not downgrade to one from this release.

## Upgrading to 1.9.214 — `selfRotateMysqlRoot` is on for `prod`

**What changed.** `selfRotateMysqlRootByEnv.prod` is now `true`, so the setting
is on for every environment. On a **prod** edge, MySQL now sets its root
password from `MYSQL_ROOT_PASSWORD` in `mysql-credentials` at each start (see
1.9.205 below for how).

**What you have to do: nothing.** On a prod edge:

- The MySQL pod restarts once during the upgrade.
- An edge whose MySQL datadir predates root-password rotation gets a generated
  root password in `mysql-credentials`, and the jobs-manager logs in as root with
  it. If that edge's jobs-manager could not log in to MySQL before, it now can.
  Anything that still logs in to MySQL as root with the old password stops
  working: read the password from `mysql-credentials`' `MYSQL_ROOT_PASSWORD`.
- An edge that is already rotated keeps its root password.
- If your values pin `bootstrapDbPassword` to something other than root's
  password, the upgrade refuses to render and says so. Unset
  `bootstrapDbPassword`: with rotation on it follows root's password.

**To keep a prod edge as it was**, set `selfRotateMysqlRoot: false`.

## Upgrading to 1.9.212 — `selfRotateMysqlRoot` is on for `stg`

**What changed.** `selfRotateMysqlRootByEnv.stg` is now `true`; `dev` stays
`true` and `prod` stays `false`. On a **stg** edge, MySQL now sets its root
password from `MYSQL_ROOT_PASSWORD` in `mysql-credentials` at each start (see
1.9.205 below for how).

**What you have to do: nothing,** on any environment. On a stg edge:

- The MySQL pod restarts once during the upgrade.
- An edge whose MySQL datadir predates root-password rotation gets a generated
  root password in `mysql-credentials`, and the jobs-manager logs in as root with
  it. Anything that still logs in to MySQL as root with the old password stops
  working: read the password from `mysql-credentials`' `MYSQL_ROOT_PASSWORD`.
- An edge that is already rotated keeps its root password.

**To keep a stg edge as it was**, set `selfRotateMysqlRoot: false`.

## Upgrading to 1.9.210 — `selfRotateMysqlRoot` is on for `dev`

**What changed.** `selfRotateMysqlRootByEnv.dev` is now `true`; `stg` and `prod`
stay `false`. On a **dev** edge, MySQL now sets its root password from
`MYSQL_ROOT_PASSWORD` in `mysql-credentials` at each start (see 1.9.205 below
for how).

**What you have to do: nothing,** on any environment. On a dev edge:

- The MySQL pod restarts once during the upgrade.
- An edge whose MySQL datadir predates root-password rotation gets a generated
  root password in `mysql-credentials`, and the jobs-manager logs in as root with
  it. Anything that still logs in to MySQL as root with the old password stops
  working: read the password from `mysql-credentials`' `MYSQL_ROOT_PASSWORD`.
- An edge that is already rotated keeps its root password.

**To keep a dev edge as it was**, set `selfRotateMysqlRoot: false`.

## Upgrading to 1.9.205 — `selfRotateMysqlRoot`: MySQL can rotate its own root password

**What changed.** A MySQL datadir created before root-password rotation keeps
the root password it was installed with until someone runs a one-time
`ALTER USER 'root'` against it. The new `selfRotateMysqlRoot` setting lets MySQL
do that itself. At each start on an existing datadir it sets root's password to
`MYSQL_ROOT_PASSWORD` in `mysql-credentials`, before it accepts connections and
without needing the old password.
That is the same Secret and key every other reader of root's password uses. A small `mysql-root-init` init container decides at
each pod start:

| Datadir | What happens |
|---|---|
| Existing | MySQL sets root from `mysql-credentials` at startup. |
| New (first install) | Nothing; MySQL initialises root from the Secret as before. |
| Existing, but `mysql-credentials` has no `MYSQL_ROOT_PASSWORD`, or one that is not alphanumeric | Nothing; a warning is logged and MySQL starts on its current password. |

It is resolved per environment by `selfRotateMysqlRootByEnv` and overridable
per edge by `selfRotateMysqlRoot`:

| Environment | Default |
|---|---|
| `dev` | `false` |
| `stg` | `false` |
| `prod` | `false` |

**What you have to do: nothing.** With the setting off, the chart renders
exactly as before.

**When it is turned on** for an edge whose datadir predates rotation:

- The next upgrade generates a root password into `mysql-credentials`, the
  jobs-manager logs in to MySQL as root with it, and the MySQL pod restarts once.
- Anything that still logs in as MySQL root with the old password stops
  working. Read the password from `mysql-credentials`' `MYSQL_ROOT_PASSWORD`.
- To change root's password by hand, change `MYSQL_ROOT_PASSWORD` in
  `mysql-credentials` (letters and digits only) and restart the MySQL pod: MySQL
  sets root to it at that start, and the next upgrade keeps it.
- The upgrade refuses to render if the root password it would apply is not
  alphanumeric, or if `bootstrapDbPassword` is pinned to a different value.
  Pin `mysqlRootPassword` to an alphanumeric value, or unset
  `bootstrapDbPassword`; with rotation on it follows root's password.
- A render that cannot see the cluster (`helm template`, a GitOps renderer that
  renders without cluster access) still refuses to generate a root password.
  Pin `mysqlRootPassword` or render server-side, as for rotation itself.

**To force one answer on an edge**, set `selfRotateMysqlRoot: true` or `false`.
Leave it unset (`null`) to follow `selfRotateMysqlRootByEnv`.

## Upgrading to 1.9.205 — the MySQL passwords move to their own Secret, kept across uninstall

**What changed.** The local MySQL passwords now live in a Secret of their own,
`mysql-credentials`, instead of in the release Secret (`<release>-secrets`):

| Key | Now in |
|---|---|
| `MYSQL_ROOT_PASSWORD`, `DB_BOOTSTRAP_PASSWORD` | `mysql-credentials` |
| `TB_CREDMGR_PASSWORD`, `TB_META_PASSWORD`, `TB_INGEST_PASSWORD` and their `TRACEBLOC_` twins | `mysql-credentials` |
| `CLIENT_ID`, `CLIENT_PASSWORD`, `POD_TOKEN_SIGNING_SECRET` and their `TRACEBLOC_` twins | `<release>-secrets` (unchanged) |

`mysql-credentials` carries `helm.sh/resource-policy: keep`, like `mysql-pvc`, so
`helm uninstall` leaves it in the namespace beside the database it opens. Before
this version, uninstall deleted the passwords with the release Secret while it
kept the database, and a reinstall over that database refused to render. Now a
reinstall under the same release name into the same namespace reads the kept
passwords and opens the database. The client credentials still leave on
uninstall.

The name is fixed: it does not follow `fullnameOverride`, so renaming a release
no longer loses the MySQL passwords.

**What you have to do: nothing.** The first upgrade copies every MySQL password
from `<release>-secrets` into `mysql-credentials` verbatim; nothing is
regenerated, and every pod (and the MySQL migration Job) reads the new Secret.
Later versions no longer write a second copy into `<release>-secrets`: see
"The MySQL passwords are in `mysql-credentials` only" above for the oldest
version you can roll back to.

**After you change a MySQL password by hand**, change it in `mysql-credentials`.
Once that Secret exists the chart reads it as a whole and ignores the copies in
`<release>-secrets`: a key you delete from `mysql-credentials` is not read back
from there. With `selfRotateMysqlRoot` on, MySQL also sets root from
`mysql-credentials` at every start, so a root password changed there is the one
the next MySQL start applies.

**Offboarding.** Because uninstall keeps `mysql-credentials`, removing the
database for good means deleting it with the data:
`kubectl -n <ns> delete secret mysql-credentials` alongside
`kubectl -n <ns> delete pvc mysql-pvc`. Backing up before an uninstall now means
both Secrets — see `docs/MIGRATIONS.md`, Option C, step 0.

**A rollback, then a roll forward.** Rolling back to a chart older than 1.9.205,
which is no longer supported, leaves
`mysql-credentials` in place (Helm does not delete a `keep` resource). If a MySQL
password changes while the older chart runs, it changes only in
`<release>-secrets`, and the next upgrade reads the stale `mysql-credentials`.
Copy the changed key into `mysql-credentials` before upgrading again, or delete
`mysql-credentials` so the upgrade copies it afresh from `<release>-secrets`.

## Upgrading to 1.9.198 — `ingestRunToken`: each ingestion run gets its own backend token

**What changed.** The jobs-manager can give every ingestion Job its own backend
token — scoped to ingestion, valid for one run and 24 hours — instead of the
edge's shared backend token. The chart now sets `TRACEBLOC_INGEST_RUN_TOKEN` on
the jobs-manager, always, to `"true"` or `"false"`, resolved per environment by
`ingestRunTokenByEnv` and overridable per edge by `ingestRunToken`:

| Environment | Default | Why |
|---|---|---|
| `dev` | `true` | Its ingestor channel already reads the per-run token's identity. |
| `stg` | `false` | Turns on once the staging ingestor and backend both support it. |
| `prod` | `false` | Turns on once the pinned prod ingestor moves to a release that supports it. |

**What you have to do: nothing.** On staging and production nothing changes. On
dev, ingestion runs use per-run tokens; if the backend does not offer them yet,
the jobs-manager falls back to the shared token.

**To force one answer on an edge**, set `ingestRunToken: true` or `false`. Turn it
on only where the edge's ingestor supports the per-run token: an older ingestor
fails its backend calls under one. Leave it unset (`null`) to follow
`ingestRunTokenByEnv`.

**`env.TRACEBLOC_INGEST_RUN_TOKEN` is no longer passed through** to the
jobs-manager: `ingestRunToken` is the one setting. If you set the env var
directly, move it to `ingestRunToken`.

**Upgrading with plain `--reuse-values`** keeps the old release's values, which
have neither key, so the setting resolves to `false` on every environment — the
behaviour that edge already had — and the upgrade renders normally. Use
`--reset-then-reuse-values` (Helm ≥ 3.14) to pick up the per-environment default.

## Upgrading to 1.9.189 — the egress gateway runs a tracebloc build of squid, and prod edges run the control plane this chart version names

This release carries two changes, each with its own instructions below.

### The egress gateway runs a tracebloc build of squid

**What changed.** The egress gateway (`egressProxy`) moves from
`docker.io/ubuntu/squid:6.6-24.04_beta` (squid 6.13 on Ubuntu 24.04) to
`ghcr.io/tracebloc/squid-tracebloc:7.6-r0-tb.2`, pinned by digest: Alpine's squid
7.6 package on a pinned Alpine base, about 11 MB compressed where the Ubuntu
image is about 70 MB. The squid.conf the chart renders, the allowlist, the port,
the user (uid 13) and the pod are unchanged. Every build is checked against every
variant of that config before it is published: each allowlisted FQDN tunnels on
443, and an unlisted name, a subdomain of an exact entry and a port-80 CONNECT are
denied. The tag reads `<package>-tb.<N>`: the Alpine package version, and N
counts tracebloc builds of it.

Alpine builds squid without ICMP, so the chart no longer sets `pinger_enable`
and the gateway's log has no error line at start.

**What you have to do: nothing, on a default install.**

**If you mirror images** (`global.imageRegistry`), copy
`ghcr.io/tracebloc/squid-tracebloc:7.6-r0-tb.2` into your mirror under the path
`tracebloc/squid-tracebloc` **before** this upgrade reaches the edge.
`./scripts/list-images.sh` prints it, by digest. The chart's digest is still
applied on the mirror, because the registry is not part of a pin's identity.
Without the copy, the new gateway pod fails to pull, and training pods that route
through it lose their egress until it does.

**If you set the image yourself:**

- **Your own `repository`, `tag` and `digest`**: still honoured. You keep
  running the image you pinned.
- **`egressProxy.image.tag` alone** (for example `6.6-24.04_beta`): the
  repository is now `tracebloc/squid-tracebloc`, whose tags read
  `<package>-tb.<N>`. An Ubuntu tag does not exist there, and the gateway fails to
  pull. Drop your tag, or set `repository` back to `ubuntu/squid` beside it.
- **`egressProxy.image.repository` alone** (a mirror path to `ubuntu/squid`):
  your repository now renders with the chart's tag, `7.6-r0-tb.2`, which
  `ubuntu/squid` does not have. Point `repository` at your mirror's copy of
  `tracebloc/squid-tracebloc`, and if your mirror rewrites the path, change
  `digestFor` to `"<your repository>:7.6-r0-tb.2"` to keep the chart's pin.
- **`egressProxy.runAsUser`**: the new image runs squid as uid 13, like the old
  one. If you changed it, check it against the image you run.

### Prod edges run the control plane this chart version names

**What changed.** Each published chart release now carries
`images.prodDigests`: one digest per control-plane image (`jobs-manager`,
`pods-monitor`, `resource-monitor`), on `ghcr.io`, with
`images.prodDigestsRegistry: ghcr.io` beside it. The digests are the
control-plane build that release was cut and tested with, written into the
chart when it is packaged. A chart you package yourself from the source
repository has the map empty, and floats as before. On a **prod** edge that pulls
from `ghcr.io`, a published chart's control-plane workloads now run

    ghcr.io/tracebloc/<image>@sha256:<digest>    imagePullPolicy: IfNotPresent

instead of the floating `:prod` tag. requests-proxy runs the jobs-manager digest,
as it runs the jobs-manager image. With all three pinned, the `image-refresh`
CronJob and its RBAC are no longer rendered, and the upgrade removes them: a new
control-plane build reaches prod edges as the next chart release, not as an
in-cluster re-pin. So a chart version names the control-plane
bytes, and holding an edge on an older chart that ships the map puts that
chart's control plane back:

```bash
helm upgrade <release> tracebloc/client -n <namespace> --version <older version> \
  --reset-then-reuse-values --set autoUpgrade.enabled=false
```

The same caveat as for the training images (1.9.156): not `helm rollback`, which
the next hourly auto-upgrade undoes. Set `autoUpgrade.enabled=true` again once a
fixed chart is published.

**Where nothing changes** (the workloads float on `:<CLIENT_ENV>` and the
`image-refresh` CronJob stays, exactly as before):

- dev and staging edges. The map pins only where `env.TRACEBLOC_ENV` (or the
  legacy `env.CLIENT_ENV`) resolves to prod, every spelling of it included:
  `prod`, `production`, or unset;
- an edge that pulls from a mirror (`global.imageRegistry`) or from Docker Hub
  (`images.traceblocRegistry=docker.io`), unless it declares
  `images.prodDigestsRegistry` as that host (below). The chart's own map never
  prints the `digest pin(s) IGNORED` warning: that warning is for pins you set;
- an image you pin yourself. `images.<image>.digest` always wins over the map,
  whether it is honoured or not. A pin the chart ignores (1.9.119) floats that
  image and brings the CronJob back; it does not fall back to the map. Setting
  `images.<image>.digest: ""`, the remedy the 1.9.119 note recommends, now means
  "run the map's digest" on a prod edge.

**What you need to do: nothing.** On prod edges the upgrade rolls the
jobs-manager, requests-proxy and resource-monitor workloads once, because their
image reference changes, even where the bytes are the ones already running.

**Check an edge:**

```bash
# the control-plane images and their pull policy
kubectl get deploy,daemonset -n <namespace> \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{range .spec.template.spec.containers[*]}{.image} {.imagePullPolicy}{"  "}{end}{"\n"}{end}'
# no image-refresh CronJob on a pinned prod edge
kubectl get cronjob -n <namespace>
```

**Stale-pin annotations.** The `tracebloc.io/stale-pin-<image>` annotations are
written by the `image-refresh` CronJob, which a fully pinned prod edge no longer
runs. A pin the chart ships cannot go stale on your edge: it names the bytes
that chart release was tested with, and a newer control plane arrives as a newer
chart.

**Canary a newer control plane on one prod edge.** Pin the image yourself: your
pin wins over the map. Declare the registry you resolved it on (1.9.119):

```bash
helm upgrade <release> tracebloc/client -n <namespace> --reset-then-reuse-values \
  --set images.jobsManager.digest=sha256:<digest> \
  --set images.jobsManager.digestRegistry=ghcr.io
# leave the canary: back to the map's digest
helm upgrade <release> tracebloc/client -n <namespace> --reset-then-reuse-values \
  --set images.jobsManager.digest="" --set images.jobsManager.digestRegistry=""
```

**Break-glass: float one edge again.** `images.prodDigests=null` clears the map:
every control-plane image floats on its tag. The `image-refresh` CronJob comes
back only with `imageRefresh.enabled=true` as well (it is off on prod; see "The
image-refresh CronJob is off on prod"). It is user-supplied, so the hourly
auto-upgrade keeps it until you remove it:

```bash
helm upgrade <release> tracebloc/client -n <namespace> \
  --reset-then-reuse-values --set images.prodDigests=null
# later, back to the chart's digests: re-supply your values without that key
helm get values <release> -n <namespace> -o yaml > my-values.yaml
#   (delete the `prodDigests: null` line under `images:`)
helm upgrade <release> tracebloc/client -n <namespace> --reset-values -f my-values.yaml
```

Use `--reset-then-reuse-values`, never `--reuse-values`: `--reuse-values`
replays the previous release's values in place of the new chart's defaults, so
the map never reaches the edge and it goes on floating, with the CronJob.

**If you mirror images** by digest (a copy that keeps the index digest, such as
`crane copy` or `skopeo copy --all`), the map's digests name the same bytes on
your mirror. Declare it and the mirror adopts the map:

```bash
helm upgrade <release> tracebloc/client -n <namespace> --reset-then-reuse-values \
  --set images.prodDigestsRegistry=<your mirror host>
```

Declare it only for a digest-preserving copy. The render honours the
declaration, so a mirror that re-pushed the images under new digests would be
told to pull digests it does not have. `./scripts/list-images.sh --env prod`,
run without the mirror settings, prints the pinned `ghcr.io` references to copy.

## Upgrading to 1.9.181 — the log Collector runs a tracebloc build

**What changed.** The telemetry Collector DaemonSet moves from OpenTelemetry's
contrib distribution
(`ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib:0.159.0`)
to `ghcr.io/tracebloc/otelcol-tracebloc:0.159.0-tb.2`, pinned by digest. It is built
from the same Collector release, 0.159.0, and holds only the six component types
the chart's config uses, where the contrib distribution carries a few hundred:
about 15 MB compressed. The config, the disk-backed queue, the user and the pod
are unchanged. The tag reads `<upstream>-tb.<N>`: the upstream part is the
Collector release, and N counts tracebloc builds of it.

**What you have to do: nothing, on a default install.**

**If you mirror images** (`global.imageRegistry`), copy
`ghcr.io/tracebloc/otelcol-tracebloc:0.159.0-tb.2` into your mirror under the path
`tracebloc/otelcol-tracebloc` **before** this upgrade reaches the edge.
`./scripts/list-images.sh` prints it, by digest. The chart's digest is still
applied on the mirror, because the registry is not part of a pin's identity.
Without the copy, the new Collector pods fail to pull. The DaemonSet replaces at
most 10% of them at a time, so the other nodes keep collecting on the old image
until the copy is there.

**If you set the image yourself:**

- **Your own `repository`, `tag` and `digest`**: still honoured. You keep
  running the image you pinned.
- **`telemetryCollector.image.tag` alone** (for example `0.159.0`): the
  repository is now `tracebloc/otelcol-tracebloc`, whose tags read
  `<upstream>-tb.<N>`. An upstream tag does not exist there, and the Collector
  fails to pull. Drop your tag, or set `repository` back to the contrib image
  beside it.
- **`telemetryCollector.image.repository` alone** (a mirror path to the contrib
  image): your repository now renders with the chart's tag, `0.159.0-tb.2`, which
  the contrib image does not have. Point `repository` at your mirror's copy of
  `tracebloc/otelcol-tracebloc`. If your mirror rewrites the path, also set
  `digestFor: "<your repository>:0.159.0-tb.2"` to keep the chart's pin. To stay on
  contrib instead, set `tag: "0.159.0"`.

Either override alone now also drops the chart's digest, and the install notes
name it. The previous image carried no digest, so there was none to drop.

## Upgrading to 1.9.177 — the auto-upgrade CronJob runs Helm 4

**What changed.** The hourly auto-upgrade CronJob, and the MySQL migration Job
that copies its `helm` binary, move from `alpine/helm:3.16.4` to
`alpine/helm:4.2.3`, pinned by digest. That is the Helm the installers already
put on the host. Helm 3 stops receiving security fixes on 2026-11-11, and this
CronJob is how an edge receives chart fixes, so it has to run a supported Helm.
The CronJob's requests and limits are unchanged, and so are its flags except one
(below). A MySQL migration run by Helm 4 needs a jobs-manager build that knows
three Helm 4 differences: it lists the release without Helm 3's `--all` flag,
which Helm 4 removed; on a release that applies server-side it takes back the
auto-upgrade CronJob's `suspend` field, which the migration changes directly
while it runs; and it passes `--wait=legacy` to its `helm upgrade --atomic`, for
the same reason the CronJob does (below). That build reaches edges through
image-refresh, like any jobs-manager update.

**What you have to do: nothing, on a default install** or one that re-homes
images only through `global.imageRegistry` / `autoUpgrade.image.registry`.

**If you mirror images** (`global.imageRegistry`), copy `alpine/helm:4.2.3`
into your mirror **before** this upgrade reaches the edge.
`./scripts/list-images.sh` prints it. Without it, the next hourly run and any
MySQL migration fail to pull. The upgrade that brings this chart in still runs on
the old image, so it goes through. The runs after it are the ones that need the
new one.

**If you pinned the image yourself:**

- **A path-rewriting mirror that declared `autoUpgrade.image.digestFor:
  "<your repository>:3.16.4"`** (see 1.9.146): the declaration names the old tag,
  so the chart's pin is no longer applied and the image floats on the `4.2.3`
  tag, with a NOTES warning. Keep the pin by changing it to `"<your
  repository>:4.2.3"`.
- **Your own `autoUpgrade.image.digest` or `tag`**: it is still honoured, so you
  keep running the Helm you pinned. The CronJob's flags work on Helm 3.14 and
  later as well as on Helm 4. Move the pin to Helm 4 before 2026-11-11 anyway.

**What Helm 4 does differently here.** `helm upgrade` picks client-side or
server-side apply from the method the release's last revision recorded. A release
last written by a Helm 4 install (the installers since they moved to Helm 4)
records server-side apply, which conflicts with the fields the chart's own
`image-refresh` job sets. So on Helm 4 the CronJob passes `--server-side=false` to
its upgrade and to its rollback, and the first tick moves such a release to
client-side apply, as every release the Helm 3 image upgraded already is. A Helm 3
image gets no flag: it has none. See `docs/MIGRATIONS.md` for what a server-side
apply conflict looks like and how to recover from it. Helm 4's `--atomic` (now an alias of `--rollback-on-failure`)
also moves the default wait to a watcher that lists and watches every kind the
release renders, which the CronJob's name-only grants in the GPU device-plugin
namespace do not allow, so on Helm 4 the CronJob passes `--wait=legacy`, the
per-object readiness checks Helm 3 made, and on Helm 3 it passes nothing extra.

## Upgrading to 1.9.173 — MySQL runs with `performance_schema` off

**What changed.** The chart's MySQL config (`mysql.cnf`, every engine: 5.7, 8.0
and 8.4) now sets `performance_schema = 0`. MySQL turns it on by default, and on
an idle 8.4 server it holds about 235 MiB: 378 MiB with it on, 143 MiB off.
Nothing in the chart or the services it runs reads it.

**When it takes effect.** `performance_schema` is read only when mysqld starts,
and this upgrade does not restart MySQL. Each edge picks the setting up at its
MySQL's next restart for any other reason, such as a node reboot or an image
change. A restart forced by the chart would take MySQL down on every edge within
an hour of the release, because MySQL uses the `Recreate` strategy.

**What you have to do: nothing.** The MySQL memory request and limit are
unchanged. If you query the `performance_schema` or `sys` schemas yourself, they
return nothing once the setting is in effect. To keep them, set it back in your
own MySQL config.

## Upgrading to 1.9.158 — MySQL requests 1Gi, and training runs shrink to fit beside it

**What changed.** MySQL's memory request and limit rise from `704Mi` to `1Gi`.
MySQL 8.4 at production data sizes peaks above 704Mi, and at a 704Mi limit it is
OOM-killed. The platform's own footprint on the node, the part the scheduler
reserves before any training run, grows by 320 MiB: from 1792 MiB to 2112 MiB
(envelope contract v5).

**Who is affected.** An edge keeps the training envelope (`RESOURCE_REQUESTS` /
`RESOURCE_LIMITS`) written when it was set up, by the installer or by
`tracebloc resources set`. The upgrade does not recalculate it. An envelope sized
to the old maximum, for example `cpu=7,memory=30Gi` on an 8-core / 32 GiB node,
no longer fits beside the larger platform.

**What happens, with nothing to do.** When a run's envelope no longer fits beside
the platform, the jobs-manager shrinks it to the largest one that does and logs a
WARNING naming both numbers. On that node, for example, `memory=30Gi` becomes a
little under 30Gi, whatever the node actually leaves. It no longer refuses the
run.
- Only CPU and memory are lowered, CPU to whole cores and memory to whole MiB.
- Disk and GPU counts are never lowered.
- A run is still refused if the node cannot hold the minimum envelope (1 CPU /
  2 GiB) beside the platform.

This needs a jobs-manager build that carries the shrink. It reaches edges through
image-refresh, like any jobs-manager update.

**One transient case.** If the upgrade lands while a training run sized to the old
maximum is running, the new MySQL pod needs 1Gi and waits until that run
finishes. The database is unavailable for that time. Runs after it are shrunk,
so there is room from then on.

**To pin your own numbers instead**, run `tracebloc resources set max` after
upgrading (or `--cores` / `--memory`). It re-derives the envelope from the node
and the new footprint, and the shrink then has nothing to do.

## Upgrading from 1.9.156 — prod training pods run a pinned engine image

**What changed.** `images.training.digests` ships **populated**: one digest per
training image (every task, `cpu` and `gpu`), resolved on `ghcr.io`, with
`images.training.digestRegistry: ghcr.io` and the engine's own capabilities beside
it. On a **prod** edge that pulls from `ghcr.io`, the jobs-manager now spawns every
training pod as

    ghcr.io/tracebloc/client-<task>-<arch>@sha256:<digest>    imagePullPolicy: IfNotPresent

instead of the floating `:prod` tag with `Always`. Every cycle of an experiment
runs the same engine bytes, and a node that already holds the image does not pull
it again. New engine releases reach prod edges as chart releases that advance the
map.

**Where nothing changes** (the training pods float on `:<CLIENT_ENV>` exactly as
before, and the jobs-manager pod spec is unchanged):

- dev and staging edges — `images.training.pinned: ""` pins prod only;
- an edge that pulls from a mirror (`global.imageRegistry`) or from Docker Hub
  (`images.traceblocRegistry=docker.io`), unless it declared
  `images.training.digestRegistry` itself (1.9.155);
- an edge with `images.training.pinned=false`.

**What you need to do: nothing.** The upgrade rolls the jobs-manager once on prod
edges (two new environment variables). The first experiment of each task after
it pulls its pinned image once.

**Check an edge:**

```bash
# what the jobs-manager will spawn from (chart 1.9.171 and later; an older chart
# sets only the legacy names JOB_IMAGE_HOST, CLIENT_ENV, TRAINING_IMAGE_PINNED
# and TRAINING_ENGINE_CAPABILITIES, which newer charts still set alongside)
kubectl get deploy -n <namespace> <release>-jobs-manager -o jsonpath='{range .spec.template.spec.containers[0].env[*]}{.name}={.value}{"\n"}{end}' \
  | grep -E '^(TRACEBLOC_JOB_IMAGE_HOST|TRACEBLOC_ENV|TRACEBLOC_TRAINING_IMAGE_PINNED|TRACEBLOC_TRAINING_ENGINE_CAPABILITIES)='
# what a running training pod was spawned from
kubectl get pods -n <namespace> -l tracebloc.io/workload=training \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.containers[0].image}{"\t"}{.spec.containers[0].imagePullPolicy}{"\n"}{end}'
```

**Break-glass: float one edge again.** `pinned=false` returns the edge to the
floating tag in one upgrade. It is user-supplied, so it survives the hourly
auto-upgrade until you clear it:

```bash
helm upgrade <release> tracebloc/client -n <namespace> \
  --reset-then-reuse-values --set images.training.pinned=false
# later, back to the default (auto: pin on prod)
helm upgrade <release> tracebloc/client -n <namespace> \
  --reset-then-reuse-values --set images.training.pinned=""
```

Use `--reset-then-reuse-values`, never `--reuse-values`: `--reuse-values` replays
the previous release's values in place of the new chart's defaults, so a chart
that ships a new map would not reach the edge.

**Roll one edge back to an older chart.** Hold the edge on the chart version you
want and stop the hourly auto-upgrade from moving it forward again:

```bash
helm upgrade <release> tracebloc/client -n <namespace> --version <older version> \
  --reset-then-reuse-values --set autoUpgrade.enabled=false
```

Not `helm rollback`: it restores the previous revision, and the next auto-upgrade
tick upgrades the edge straight back. Set `autoUpgrade.enabled=true` again once a
fixed chart is published.

## Upgrading to 1.9.155 — the training-image digest map is honoured only on the registry it was resolved on

**What changed.** `images.training` gains **`digestRegistry`**: the bare host the
digest map was resolved on, spelled exactly as `images.traceblocRegistry` or
`global.imageRegistry` would be. The resolver that writes the map writes this key
beside it. The jobs-manager now receives the map (`TRAINING_IMAGE_DIGESTS`) and
the pinned engine's capabilities (`TRAINING_ENGINE_CAPABILITIES`) **only when all
three hold**:

1. the map is not empty;
2. the edge will pin — `images.training.pinned: true`, or `""` (auto) on a prod
   edge;
3. `digestRegistry` equals the registry the training pods pull from
   (`JOB_IMAGE_HOST`: `global.imageRegistry`, else `images.traceblocRegistry`,
   else `ghcr.io`).

Otherwise neither variable is rendered and the training pods float on
`:<CLIENT_ENV>` with `imagePullPolicy: Always`, exactly as with an empty map.

**Why.** The jobs-manager builds `<JOB_IMAGE_HOST>tracebloc/client-<task>-<arch>@<digest>`.
A digest names bytes on the registry it was resolved on, and a map resolved on
`ghcr.io` names bytes that a customer mirror may not hold and that Docker Hub —
a frozen archive since the move to `ghcr.io` — does not hold. Rendered on such an
edge, every training pod would fail to pull. The same rule already governs the
control-plane pins (1.9.119). The capabilities describe the pinned engine, so they
are no longer sent to an edge that floats either (`pinned: false`, or dev/stg in
auto mode).

**What you need to do: nothing.** The map still ships empty in this version, so no
edge changes behaviour on upgrade.

**If your mirror holds the exact digests** and you want pinned training images
there once the map ships, declare it:

```bash
helm upgrade <release> tracebloc/client -n <namespace> --reset-then-reuse-values \
  --set images.training.digestRegistry=<your mirror, spelled as global.imageRegistry>
```

**If you set `images.training.digests` yourself** (for a test install, say), add
`images.training.digestRegistry` naming the registry you resolved those digests on.
A map with no `digestRegistry` is honoured nowhere: unlike the control-plane pins
there is no legacy rule, because no chart version ever shipped a populated map, so
a map without the key says nothing about where its bytes live.

## Upgrading to 1.9.146 — a third-party image digest is applied only to the image it was resolved for

**What changed.** The chart pins its third-party images by digest
(`autoUpgrade.image`, `imageRefresh.image`, `sealCheck.storageAssertions.image`,
`egressProxy.image`, `gpu.devicePlugin.amd`, `images.busybox`; the same rule
covers the unpinned `gpu.devicePlugin.nvidia` and `telemetryCollector.image`).
Helm merges values, so an override of `repository` or `tag` alone used to keep
the chart's digest and render **our digest on your image**:

    you set:   autoUpgrade.image.repository: my-mirror/helm
    before:    docker.io/my-mirror/helm@sha256:9b25e60a...   (alpine/helm's digest)
    after:     docker.io/my-mirror/helm:3.16.4

That reference does not pull, or — in a mirror that happens to hold that
digest — runs something other than the image you named. A digest is now
honoured only for the `repository:tag` it was resolved for. When it is not,
the site renders `repository:tag` and the install/upgrade NOTES print
`WARNING: third-party image digest(s) NOT applied`, naming the site.

The identity is read from a new key beside each `digest`:

    <site>.digestFor: "<repository>:<tag>"    # the image the digest was resolved for

Left empty (the default), the chart's own digest is deemed resolved for the
chart's own `repository:tag`, and a digest **you** set is deemed resolved for
the image you set beside it — so your own digest is always honoured.
`registry` and `global.imageRegistry` are not part of the identity: a
registry-only re-home keeps the pin, as before.

**What you have to do: nothing, on a default install** or one that re-homes
images only through `global.imageRegistry` / `<site>.registry`.

**If you override `repository` or `tag` and left the digest in place**, pick one:

- **your image is different from ours** — nothing to do: it now renders your
  `repository:tag`. Set `<site>.digest` to your own digest to pin it, or
  `digest: ""` to silence the warning.
- **your registry is a mirror serving the SAME bytes under another path**
  (a proxy cache such as `harbor.example/dockerhub/alpine/helm`) — before this
  release that shape pulled the right bytes by accident; it now falls back to
  the tag. Keep the pin by declaring it:
  `autoUpgrade.image.digestFor: "dockerhub/alpine/helm:3.16.4"`.

## Upgrading to 1.9.135 — the telemetry Collector comes from OpenTelemetry's own registry, so a mirrored install must re-sync it under a new path

**What changed.** `telemetryCollector.image` moved from Docker Hub to
OpenTelemetry's first-party registry:

    before:  docker.io/otel/opentelemetry-collector-contrib:0.159.0
    after:   ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib:0.159.0

Both `registry:` and `repository:` changed. **The image did not** — measured
2026-09-22, the two references resolve to the same manifest,
`sha256:1f2c54a30e713fac6b3ae77a1ec84010c2007e29ced8ec666214fc2f6739c1cc`. The
tag is unchanged, so the ≥ 0.130 feature floor that
`tests/telemetry_collector_test.yaml` reads off the rendered tag still binds.

**Why.** OpenTelemetry publishes the contrib Collector themselves, so Docker Hub
was a second-hand copy of an image with a first-party home — one more pull
against Docker Hub's shared anonymous rate-limit bucket, for no provenance we
did not already have upstream. `ghcr.io` is already reached by
every install for the tracebloc images, so this adds **no host** to a proxied
install's allowlist and removes one more reason to reach `docker.io`.

**What you have to do: nothing, on a default install.** The chart ships the new
registry and repository together.

**If you mirror images or run air-gapped, this release does need one action** —
unlike 1.9.134, whose note below says mirrored installs need nothing.
`global.imageRegistry` wins over `registry:`, but it does **not** rewrite
`repository:`, so the path your mirror has to serve moves with this release:

    before:  <your-mirror>/otel/opentelemetry-collector-contrib:0.159.0
    after:   <your-mirror>/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib:0.159.0

Copy the image under the new path — or re-run `scripts/list-images.sh`, which
derives the whole set from the chart — and re-sync **before** upgrading. A
mirror that holds only the old path leaves the Collector DaemonSet in
`ImagePullBackOff` on every node the Collector runs on, which is every node.

The same applies if you point `telemetryCollector.image.registry` at a mirror
yourself instead of using `global.imageRegistry`: override
`telemetryCollector.image.repository` beside it with the path your mirror
serves, or move the mirrored copy to the new one.

**Nothing is pinned by this change.** `telemetryCollector.image.digest` still
ships empty, deliberately: the feature-floor guard reads the minor version off
the rendered tag, and a digest render carries no tag for it to read.

## Upgrading to 1.9.134 — three images gain `registry:`, so a registry host baked into `repository:` must move

**What changed.** `autoUpgrade.image`, `imageRefresh.image` and
`sealCheck.storageAssertions.image` took `repository` + `tag` only and rendered

    {{ include "tracebloc.mirrorPrefix" $ }}{{ $img.repository }}:{{ $img.tag }}

where `tracebloc.mirrorPrefix` emits **nothing** unless `global.imageRegistry` is
set. All three now render through `tracebloc.image`, and each block gained a
`registry:` key (shipped as `docker.io`, which is the registry the bare reference
already resolved to) and a `digest:` key (shipped empty).

**Why.** A prefix that is usually empty means those three sites could name no
registry and take no digest: `images.<x>.digest` had nowhere to land, and
`autoUpgrade.image` is the image that performs auto-upgrades — rate-limited or
re-tagged, the fleet loses the ability to upgrade itself. There was no `docker.io`
anywhere in the chart to find them by.

**What you have to do: nothing, on a default install, and nothing if you mirror
with `global.imageRegistry`.** That knob still wins over `registry:`, so an
air-gapped install re-homes all three exactly as before.

**If you put a registry HOST in one of those three `repository:` values** —
`autoUpgrade.image.repository: myhost.io/alpine/helm`, or the same shape under
`imageRefresh.image` or `sealCheck.storageAssertions.image` — **move the host to
the new `registry:` key**:

```yaml
autoUpgrade:
  image:
    registry: "myhost.io"          # was the first path segment of `repository`
    repository: alpine/helm
```

Before this version, with no `global.imageRegistry` set, the empty prefix left
your value untouched and the pod pulled `myhost.io/alpine/helm:3.16.4`. From
1.9.134 the helper always names a registry, so the same values render
`docker.io/myhost.io/alpine/helm:3.16.4` — a Docker Hub repository named
`myhost.io/alpine/helm`, which does not exist, and the pod never starts. This is
the one behaviour change in the release, and it is newly introduced at these
three sites: they are the sites whose prefix used to be empty.

**A `repository:` whose first segment has no dot, colon or `localhost` is not a
host and needs no change.** `my-mirror/helm` is a Docker Hub *namespace* by the
reference grammar Docker and the kubelet share, so it rendered — and still
renders — the same image; only its spelling in the chart tests changed
(`docker.io/my-mirror/helm`).

**Nothing is pinned by this change.** `digest:` ships empty at all three sites;
pinning them is the next work item, kept separate so a pin can be
rolled back without reverting the move to one helper.

## Upgrading to 1.9.129 — `tracebloc/mysql-client` moves to ghcr.io with the rest of the tracebloc images

**What changed.** `tracebloc/mysql-client` was the one tracebloc-published image
that did not follow `images.traceblocRegistry` / `global.imageRegistry`: its
Deployment resolved the registry with a hardcoded `docker.io` fallback, because
the image was published nowhere else. The registry rework ends that — the
image is copied to `ghcr.io` at the same digests and published there — so it now
follows the same knob as the control plane, and its pin follows the same
registry rule (`images.mysqlClient.digestRegistry`, shipped as `ghcr.io`).

**The bytes did not change.** `crane copy` writes the same manifest under the
same digest, so `images.mysqlClient.digest` is unchanged and the frozen
5.7-lineage image is still what runs. What changed is the host in front of it.

**What you have to do: nothing, on a default install.** The chart ships the pin
and its registry together.

**If you set `images.mysqlClient.digest` yourself**, add
`images.mysqlClient.digestRegistry` beside it naming the registry you resolved it
on. A pin with no `digestRegistry` is read as resolved on `docker.io` (the legacy
rule) and is therefore **ignored** at the `ghcr.io` default: the pod falls back to
`repository:tag`, which both registries serve — safe, but not your pin.

**If you mirror images**, `mysql-client` now comes from `ghcr.io` in the set
`scripts/list-images.sh` emits; re-run it and re-sync. On a locked-down network,
`registry-1.docker.io` is still required for k3s and busybox.

**Rolling back** is the same one flag as the rest: `--set
images.traceblocRegistry=docker.io` moves the control plane, the training-image
host and mysql-client together. The Docker Hub namespace is retained and frozen
— never deleted — precisely so that rollback keeps working.

## Upgrading to 1.9.119 — a control-plane digest pin is honoured only on the registry it was resolved against

**What changed.** The four control-plane pins (`images.jobsManager.digest`,
`images.podsMonitor.digest`, `images.resourceMonitor.digest`,
`images.requestsProxy.digest`) each gain a sibling key, **`digestRegistry`**: the
bare host the digest was resolved on, spelled exactly as `images.traceblocRegistry`
or `global.imageRegistry` would be. A pin is now rendered **only when
`digestRegistry` equals the registry this release actually pulls from**
(`global.imageRegistry`, else `images.traceblocRegistry`, else the chart default
`ghcr.io`). Otherwise the pin is **ignored**: the workload renders the channel
tag, the `image-refresh` CronJob treats the image as unpinned and re-pins it from
the live registry on its first tick (an ignored pin is not a fresh install), and `helm install`/`helm upgrade` prints a NOTES warning naming
the image, the registry the pin was resolved on and the one the release pulls
from. The render never fails on a pin — the tag is the safe state. requests-proxy
follows the *honoured* jobs-manager pin, so an ignored requests-proxy pin is not
an override either.

**Why.** A digest names bytes on the registry it was resolved on; nothing
guarantees another registry ever held them, and a pod told to pull a digest its
registry does not have never starts. That is how a digest pin outlived its
registry: an operator pin resolved on Docker Hub was replayed after the chart
default moved to `ghcr.io` (1.9.113), the chart rendered
`ghcr.io/tracebloc/jobs-manager@sha256:<x>` for a digest `ghcr.io` never had, and
every auto-upgrade timed out and rolled back for two days — one killed attempt
left the edge with no jobs-manager. `image-refresh` reported the pin stale and,
by design, did not edit it. The 1.9.114 note's claim that pins are
"registry-agnostic" was wrong for operator pins and has been retracted in
`values.yaml`.

**The legacy rule — what happens to a pin you already have.** `digest` set with
`digestRegistry` empty is a pin written before the key existed. Every such pin
was resolved on `docker.io` (the only registry these images were pulled from
until then), so it is read as `digestRegistry: docker.io`:

| Your pin | `images.traceblocRegistry` | Result on upgrade |
|---|---|---|
| `digest` only (legacy) | `docker.io` (the rollback) | **honoured** — unchanged behaviour |
| `digest` only (legacy) | default (`ghcr.io`) or a mirror | **ignored** — the tag renders, `image-refresh` re-pins, NOTES warns. This is the incident case; if your edge was wedged on it, this upgrade is what unwedges it. |
| `digest` + `digestRegistry` matching the effective registry | any | honoured |
| `digest` + `digestRegistry` NOT matching | any | ignored, NOTES warns |

**What you need to do.** Nothing, unless you carry a control-plane pin:

- **Recommended: drop it.** Set `images.<image>.digest: ""` and let
  `image-refresh` pin the live digest from the registry the pods pull from. That
  is the reproducible-*and*-current state, and it survives the next registry
  move without any action.
- **To keep a pin, re-resolve it on the registry you pull from and declare it:**

  ```bash
  crane digest ghcr.io/tracebloc/jobs-manager:prod        # or the tag your CLIENT_ENV maps to
  helm upgrade <release> tracebloc/client --reset-then-reuse-values \
    --set images.jobsManager.digest=sha256:<that digest> \
    --set images.jobsManager.digestRegistry=ghcr.io
  ```

  Do not copy a Docker Hub digest across and declare `ghcr.io`: the render will
  honour it (the declaration is what it checks), and the pod will not pull. The
  refresh tick now catches exactly that: it HEADs every honoured pin **by digest**
  on its registry, and a 404 logs `ERROR: PIN IS NOT PULLABLE on <registry>` and
  writes `tracebloc.io/stale-pin-<image>=unpullable:<digest>` on the jobs-manager
  Deployment (`kubectl describe deployment <release>-jobs-manager`), leaving the
  workload untouched.

**How you see it.** The NOTES warning block (`WARNING: digest pin(s) IGNORED`)
prints on every `helm install`/`helm upgrade`, including the fleet auto-upgrade
tick, whose log carries helm's output. One entry per ignored pin, with both
registries and the two remedies above.

## Upgrading to 1.9.115 — `env.TRACEBLOC_DDP` defaults ON

`env.TRACEBLOC_DDP` now renders as **`"1"`** at the chart default. This is the
ARM step: the precondition bundle holds — the engine
defaults its effective-batch mechanism to `per_rank_split` (each rank trains on B/N so the effective batch stays B and the numerics are the
one-GPU experiment's), a run on which that mechanism cannot
apply falls back to **one GPU** rather than to an uncompensated N×B,
and both were verified on the published `:dev` engine and
jobs-manager digests before this default flipped.

**What changes on upgrade: nothing expands yet.** Multi-GPU needs **both**
switches — `TRACEBLOC_DDP` truthy **and** `env.MULTI_GPU_MIN_PARAMETERS` set
(1.9.103) — and the floor still has no default, so an edge that never set a
floor keeps one GPU per run, with `GPU_COUNT_SIZE_FLOOR_UNSET` in the
jobs-manager log. To arm an edge, set the floor:

```bash
helm upgrade <release> tracebloc/client --reset-then-reuse-values --set-string env.MULTI_GPU_MIN_PARAMETERS=1000000
```

(1,000,000 admits ResNet-18-class models and refuses LeNet-class ones; it is the
floor the multi-GPU measurement used, not a general recommendation; the
speedup crossover depends on your hardware.)

**Rollback lever, per edge:**

```bash
helm upgrade <release> tracebloc/client --reset-then-reuse-values --set-string env.TRACEBLOC_DDP=0
```

An explicit `"0"` travels to the jobs-manager and wins over the default; the
runtime reads it as OFF (`GPU_COUNT_SWITCH_OFF`) and spawns one GPU per run
whatever the floor says. `TRACEBLOC_AMP` is unchanged (still OFF by default).

## Upgrading to 1.9.114 — training pods pull from the tracebloc registry (`ghcr.io`) by default

The training-image host now follows `images.traceblocRegistry`: `JOB_IMAGE_HOST`,
the registry prefix the jobs-manager stamps onto every training image it spawns
(`tracebloc/client-<task>-<cpu|gpu>:<CLIENT_ENV>`), renders as **`ghcr.io/`** at
the chart default instead of `docker.io/`, on both jobs-manager containers. It is
resolved by the same `tracebloc.tbRegistry` helper as the control-plane images,
as ONE precedence chain: a `global.imageRegistry` mirror wins, then
`images.traceblocRegistry`, then the chart default. From this version the
control plane (moved in 1.9.113) and the training pods pull from the same
registry and cannot be pointed at different ones.

**Why:** every training image is published to GHCR at the same digests as its
Docker Hub copy (the GHCR migration), so this changes where the training pods
pull from, not which bytes run.

**What you need to do: nothing for most edges.**

- **Egress.** No new host: `ghcr.io` (and `pkg-containers.githubusercontent.com`,
  where GHCR redirects layer downloads) is already required for the
  control-plane images since 1.9.113 and for the ingestor image before that.
  If your allowlist was built by hand from an older egress table, add both
  before upgrading. Docker Hub is still needed for k3s, `tracebloc/mysql-client`
  and busybox.
- **One rollout, then one pull per task.** The jobs-manager pod template changes
  (`JOB_IMAGE_HOST`), so the upgrade rolls the jobs-manager once. The next
  experiment of each task pulls its training image from `ghcr.io` — a full pull
  the first time, as after any tag move; the digest-pinned spawn path
  (`TRAINING_IMAGE_DIGESTS`) is unaffected, the same digest exists on both
  registries.
- **Mirrors.** Edges with `global.imageRegistry` set are unaffected: the mirror
  re-homes every image, `JOB_IMAGE_HOST` included, and always wins — exactly as
  before.
- **Runtime default.** The chart always sets `JOB_IMAGE_HOST`, so the
  client-runtime's own fallback for an *unset* variable (changed separately, in
  that project) only ever applies to installs from before the chart carried the
  key.

**Rollback (per edge): retired in 1.9.218.** This section used to offer
`--set images.traceblocRegistry=docker.io`, which moved the control plane and
the training-image host back to Docker Hub together. From 1.9.218 the chart
refuses Docker Hub, because its frozen control plane reads only the legacy
environment names the chart no longer sets (see *Upgrading to 1.9.218 — the
pods carry the `TRACEBLOC_` environment variable names only*). To go back a
release, use `helm rollback`.

Confirm which host the training pods will pull from:

```bash
kubectl get deploy -n <namespace> <release>-jobs-manager \
  -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="TRACEBLOC_JOB_IMAGE_HOST")].value}{"\n"}'
```

Chart 1.9.171 and later set this as `TRACEBLOC_JOB_IMAGE_HOST` and still set the
legacy `JOB_IMAGE_HOST` beside it with the same value. On an older chart, read
`JOB_IMAGE_HOST`.

## Upgrading to 1.9.113 — the control-plane images pull from `ghcr.io` by default

`images.traceblocRegistry` now defaults to **`ghcr.io`**: the four
tracebloc-published control-plane images (jobs-manager, pods-monitor,
resource-monitor, and the requests-proxy, which runs the jobs-manager image)
are pulled from GitHub Container Registry instead of Docker Hub. The
image-refresh CronJob resolves digests there too (`IMAGE_REGISTRY`), and
`NOTES.txt` reports it. Nothing else moves: `tracebloc/mysql-client`, busybox
and the other third-party images keep their registries, the training-image host
(`JOB_IMAGE_HOST`) is unchanged, and a `global.imageRegistry` mirror still wins
over everything.

**Why:** the control-plane packages are public on GHCR and published there by
digest alongside the Docker Hub copies (the GHCR migration). The same digests
exist on both registries, so this changes where the bytes come from, not which
bytes run.

**What you need to do: nothing for most edges.**

- **Egress.** No new host: `ghcr.io` (and `pkg-containers.githubusercontent.com`,
  where GHCR redirects layer downloads) is already required for the ingestor
  image and probed by the installer preflight. If your allowlist was built by
  hand from an older egress table, add both before upgrading.
- **One rollout.** The image reference in each control-plane pod template
  changes (`docker.io/…` → `ghcr.io/…`), so the upgrade rolls those pods once
  and the kubelet pulls the new reference. `imagePullPolicy: IfNotPresent`
  behaves as before from then on.
- **Digest pins.** `images.*.digest` values keep working unchanged — the pin
  renders as `ghcr.io/tracebloc/<image>@<digest>`, and the digest is the same
  on both registries.
- **Mirrors.** Edges with `global.imageRegistry` set are unaffected: the mirror
  re-homes every image and always wins.

**Rollback (per edge): retired in 1.9.218.** This section used to offer
`--set images.traceblocRegistry=docker.io`. From 1.9.218 the chart refuses
Docker Hub, because its frozen control plane reads only the legacy environment
names the chart no longer sets (see *Upgrading to 1.9.218 — the pods carry the
`TRACEBLOC_` environment variable names only*). To go back a release, use
`helm rollback`.

Confirm which registry an edge pulls from:

```bash
kubectl get deploy -n <namespace> <release>-jobs-manager \
  -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
```

## Upgrading to 1.9.105 — `env.GPU_LIMITS` alone now renders an equal `GPU_REQUESTS`

Nothing to do if your values set both keys, or neither — that is every
installer-provisioned edge: the installer writes the pair with one value, and so
did the retired PowerShell installer.

If your values file set **only `env.GPU_LIMITS`** (say `nvidia.com/gpu=2`), the
chart used to fill the absent `GPU_REQUESTS` with a literal `nvidia.com/gpu=1`,
so the jobs-manager received *requests=1, limits=2*. Kubernetes requires an
extended resource's request to equal its limit, so every training pod on that
edge was rejected by the API server — and the runtime's own mirror ("setting
only one of them now mirrors it into the other", 1.9.104 below) could not help,
because from values both keys always arrived set. From this version the chart
renders an absent `GPU_REQUESTS` **with `GPU_LIMITS`' own value**, so a lone
`GPU_LIMITS` gives an equal pair. Both set to different values are still written
as given — the runtime warns once and the pod is rejected; set both to one
value, or set only `GPU_LIMITS`.

`GPU_LIMITS` stays the **only** gate, exactly as before: `GPU_LIMITS: ""` still
means "no GPU on this cluster" and renders both keys empty; `GPU_LIMITS` absent
still renders nothing (the runtime's legacy assume-a-GPU default) — **including
when `GPU_REQUESTS` alone is set, empty or not**, so an edge carrying a lone
`GPU_REQUESTS` keeps its behaviour on upgrade. The chart test
`gpu_env_declaration_test.yaml` asserts `requests == limits` on both containers
for every rendering that sets `GPU_LIMITS`, and that a lone `GPU_REQUESTS`
renders neither.

## Upgrading to 1.9.104 — what the jobs-manager now tells you about GPU admission

Nothing to configure, and **nothing in this chart carries the change**: both
behaviours below live in the jobs-manager image, which this chart does not pin
to a version (`images.jobsManager.digest` is empty by default, so the running
image follows your environment's channel and the image-refresh CronJob
reconciles its digest). They are present on an edge once its jobs-manager image
is built from client-runtime at or after `a04288f` (two runtime changes). This entry sits under the next chart version so the note reads in
order; upgrading the chart neither adds nor removes the behaviour.

- **A queued GPU run says so.** When a training run wants `nvidia.com/gpu`
  devices another run is holding, the experiment's status shows
  `waiting_for_capacity` and the run is admitted as a Pending pod that the
  scheduler places when the device frees. Before, the same run showed no
  status until it was overdue. On a cluster with `env.SINGLE_NODE: "true"`, a
  GPU run whose cpu/memory can never fit the node is refused immediately with
  the same message a CPU run gets ("training needs more than this machine has
  at all …"); on an elastic cluster (`SINGLE_NODE` false) it waits instead,
  because an autoscaler may add the node.
- **`GPU_REQUESTS` and `GPU_LIMITS` are one number.** Setting only one of them
  now mirrors it into the other (an INFO line names the mirror); Kubernetes
  requires an extended resource's request to equal its limit, so a pod with
  only `GPU_LIMITS` set used to be rejected by the API server. Setting both to
  different values is still written as given and warned about once — it will
  be rejected; set both to one value, or set only one.

## Upgrading to 1.9.103 — `env.MULTI_GPU_MIN_PARAMETERS`, the multi-GPU size floor

Nothing changes on upgrade: the key is **absent by default**, and absent means
the runtime's size gate **refuses every run** (`GPU_COUNT_SIZE_FLOOR_UNSET`), so
an edge that has `TRACEBLOC_DDP=1` still gets one GPU per run until an operator
also sets this floor. That is by design: the floor is unmeasured
(the multi-GPU measurement produces it), so neither the runtime nor the
chart guesses one. This release only makes the key a schema-checked values
change:

```bash
helm upgrade <release> tracebloc/client --reset-then-reuse-values --set-string env.MULTI_GPU_MIN_PARAMETERS=50000000
```

The vocabulary is closed to a positive integer. A non-numeric or non-positive
value reads as unset with one WARNING and then the same refusal as the dark
default, so a typo would be indistinguishable from never setting the key; unset
or empty itself logs one INFO line at jobs-manager startup, not a warning, so
grep the log for `Multi-GPU size gate`, not for WARN. Leading zeros are refused
for a different reason: the runtime parses `int(value.strip())`, so `007` would
read as a valid floor of 7 -- the schema admits one canonical spelling per floor
so two values files cannot disagree about the same number. Multi-GPU expansion needs
**both** `env.TRACEBLOC_DDP=1` (1.9.101) **and** this floor; the parameter count
it compares against is the backend's server-computed one, so the
backend carrying that column must be deployed to the edge's environment first.

## Upgrading to 1.9.101 — per-edge `TRACEBLOC_DDP` / `TRACEBLOC_AMP` switches

Nothing changes on upgrade: both keys are **absent by default**, and absent
means OFF. This release only teaches the chart the two operator switches that
act as the kill switch and the rollback lever for automatic multi-GPU
training, so that setting them is a schema-checked values change:

```bash
helm upgrade <release> tracebloc/client --reset-then-reuse-values --set-string env.TRACEBLOC_DDP=1
```

The value reaches the training pods only through a jobs-manager that forwards
it (`client-runtime` on or after that change). On an older
runtime it lands on the jobs-manager container and goes no further — inert.
The vocabulary is closed (`1|0|true|false|yes|no`, case-insensitive, empty =
unset); any other spelling is refused at `helm upgrade` time rather than
silently read as off.

It also documents the two **reporting** switches, `env.EMIT_TOPOLOGY` and
`env.EMIT_OOM_RESCUE` with the same
vocabulary and the same absent-by-default rule — and one ordering rule of their
own: **deploy the backend that has the destination columns to that environment
first**, then set the switch. An emitted cycle-payload key the backend lacks
destroys the edge's cycle row rather than being ignored.

The same release documents `env.MULTI_GPU_LEASE_SECONDS`,
the per-run lease jobs-manager applies as `activeDeadlineSeconds` to
**multi-GPU** pods only. Also absent by default — jobs-manager's own 86400 s
default stands — and also rendered only when set, because the runtime reads an
empty value as *disabled*. Digits, or `0`/`off`/`false`/`no` to disable.
## Upgrading to 1.9.100 — `images.training`: the digest-pinned engine image half

Nothing changes on upgrade: `images.training.digests` ships **empty**, so no
`TRAINING_IMAGE_DIGESTS` / `TRAINING_IMAGE_PINNED` / `TRAINING_ENGINE_CAPABILITIES`
is rendered and every edge keeps spawning the floating `:<CLIENT_ENV>` tag
exactly as before. What lands is the render path and its
contract, so that populating the map is a values change the release train can
make rather than a template change:

- `digests` — task → `{cpu, gpu}` → canonical `sha256:` digest, rendered onto
  jobs-manager as JSON; the runtime (client-runtime `jobs_manager.py`) validates
  it at boot and spawns `repo@digest` with `IfNotPresent` where it applies.
- `pinned` — `""` (auto: prod only), or an explicit `true`/`false`.
- `capabilities` — the engine's own `io.tracebloc.engine.capabilities` label
  read off the pinned images; **written only by the resolver that writes the
  digests, never by hand.** The chart refuses to render it with an empty map.

Do **not** populate `digests` by hand on an edge: a hand-pinned edge stops
following engine promotions until someone advances the pin.
## Upgrading to 1.9.99 — `rotateMysqlRoot` / `bootstrapDbReparent` baked for `stg` and `prod` (datadir-aware)

`rotateMysqlRootByEnv` and `bootstrapDbReparentByEnv` are now baked `true` for
**`stg` and `prod`** as well as `dev`. The bake is **datadir-aware**,
so what an edge does on upgrade depends on its state — no operator flip required:

* **Fresh install** (no MySQL datadir yet, on a live cluster) → **born rotated**:
  the chart mints a root password into the Secret, re-parents the account-minting
  bootstrap onto root, and records a `mysql-root-rotated` ConfigMap so the edge is
  recognised as rotated on every later render.
* **An edge already born-rotated by this bake** (the marker is present) → **stays
  rotated**, and its generated root password is preserved across upgrades.
* **Existing un-rotated / "blind" edge** (a datadir predating the rotation, no
  marker) → **left exactly as it is** on its current (image-baked) password. The
  baked default resolves *off* for it — no wedge, no `1045`. Rotating such an edge
  is still the deliberate manual path in `docs/migration-tools/rotate-mysql-root.md`
  (explicit `rotateMysqlRoot=true` + the one-time `ALTER USER 'root'`).
* **Cluster-less render** (`helm template`, `--dry-run=client`, ArgoCD default /
  Flux post-render) cannot prove a datadir fresh, so it resolves **off** — pin
  `mysqlRootPassword` or render server-side to rotate a cluster-less fleet.

Nothing here changes an already-rotated fleet (dev, edge 713) that carries an
explicit `rotateMysqlRoot=true` override: the override bypasses the datadir gate
entirely and its posture is unchanged.

## Upgrading to 1.9.71 — the `rotateMysqlRoot` gate, and one new object outside the release namespace

Two things matter when you cross this version from anything below it.

**1. The MySQL root-rotation gate now exists.** `rotateMysqlRoot` /
`rotateMysqlRootByEnv` were added in `1.9.71`. They were `false` for every
environment when this section was written; **since baking dev's
retired posture, `rotateMysqlRootByEnv.dev` is `true`** — so on a **dev** fleet
an upgrade across that version DOES change something: the Secret gains
`MYSQL_ROOT_PASSWORD` and the mysql pod rolls once to pick it up. Since
then `rotateMysqlRootByEnv` is baked `true` for **`stg` and `prod`** too
(see *Upgrading to 1.9.99* below) — but datadir-aware, so an **existing
un-rotated** stg/prod edge is left on its current password and is unaffected,
while only a **fresh** install born-rotates. The gate is a *precondition* for the
rotation runbook (`docs/migration-tools/rotate-mysql-root.md`), not the rotation
itself.

> **Read this before the first auto-upgrade on a dev edge that has never
> rotated root.** The bake turns on the re-parent and the rotation together, and
> on such an edge those two interact badly:
>
> * The Secret has no `MYSQL_ROOT_PASSWORD`, so the chart **generates** one.
> * The mysql entrypoint applies that value only at **fresh datadir init** — an
>   existing datadir keeps root's current (image-baked) password.
> * `DB_BOOTSTRAP_PASSWORD` is **derived from the rotation value**,
>   so `jobs-manager` authenticates as `root` with the generated
>   password the live account does not have.
>
> The visible result is a **`jobs-manager` CrashLoop after the hourly
> auto-upgrade**, not a silent no-op — auto-upgrade uses
> `--reset-then-reuse-values`, so it picks up the new chart defaults on its own.
>
> This does not affect an edge that already rotated: its Secret holds the
> current value, the preserve-across-upgrades tier wins, and root's live
> password matches. Fleet-wide, dev rotated before the re-parent was enabled,
> which is why the ordering hazard has not bitten (see the `secrets.yaml`
> derivation comment) — but *check the edge* rather than assume it. If
> `kubectl -n <ns> get secret <release>-secrets -o jsonpath='{.data.MYSQL_ROOT_PASSWORD}'`
> is empty on a dev edge with an existing datadir, complete the one-time
> `ALTER USER 'root'` step in the rotation runbook **before** letting the
> upgrade land, or pin `bootstrapDbPassword` to the live root password.

Below `1.9.71` the key does not exist and `values.schema.json` does not close
`additionalProperties`, so `--set rotateMysqlRoot=true` on an older chart is
**accepted, exits 0, and renders nothing**. Enable the gate only once the edge is
actually on `>= 1.9.71`; the runbook's precondition 1 has the version check.

**2. The Collector's token `Role`/`RoleBinding` render unconditionally, in the
node-agents namespace.** In `1.9.63` all of
`templates/telemetry-token-rbac.yaml` sat behind the Collector's own `enabled`
flag; in `1.9.71` the file carries no `if` at all, so the two objects render on
every install. With default
values that namespace is `tracebloc-node-agents` — **not** the release namespace
— so the identity running the upgrade needs write reach there too. This is the
same cluster-scope requirement documented in `docs/INSTALL.md`: namespace `admin`
on the release namespace is not sufficient, and no `--set` flag substitutes for
it.

Measured, rendering `1.9.63` and `1.9.71` offline with `CLIENT_ENV: prod` and
otherwise-default values: the object set gains exactly the two objects from
`templates/telemetry-token-rbac.yaml`, and nothing is removed.

**What this upgrade does not do.** It does not enable per-database service
identities — `serviceDbAccountsByEnv` is still `dev: true`, `stg: true`,
`prod: false`. On an edge where that flag resolves false, `requests-proxy`
renders byte-for-byte identically across these versions apart from the chart
labels, so its metadata-bootstrap behaviour is unchanged by the upgrade. That
flag has since been retired: see *Service database accounts are always on* at
the top of this guide.

**New values keys, all off or empty by default — and they did not all arrive at
the same version.** All six are new to the `1.9.63` fleet this section targets,
which is why they are listed together; an operator crossing from `1.9.67` or
later will already have the first three.

| key | first shipped |
|---|---|
| `bootstrapDbPassword` · `bootstrapDbReparent` · `bootstrapDbReparentByEnv` | **1.9.67** (`e03edbb`) |
| `mysqlRootPassword` · `rotateMysqlRoot` · `rotateMysqlRootByEnv` | **1.9.71** (`09bb86c`) |

Read from the chart rather than recalled: `git log -S<key> -- client/values.yaml`
gives the introducing commit, and `Chart.yaml` at that commit gives the version.

## Upgrading to 1.9.49 — `RESOURCE_PROVENANCE`: who chose the training envelope

**Nothing to do.** This adds a bookkeeping key. It never changes the training
envelope, and an upgrade cannot move any edge's training size.

### What it is

`env.RESOURCE_PROVENANCE` records **who** chose `RESOURCE_REQUESTS` /
`RESOURCE_LIMITS`:

| Value | Meaning |
|---|---|
| `installer` | sized to this machine by the installer, and sized again each time it re-runs with credentials |
| `user` | an explicit `tracebloc resources set`, or a `TRACEBLOC_TRAINING_RESOURCES` install-time override |
| `unknown` | carried forward from before this key existed — genuinely unattributable |

If you set `RESOURCE_REQUESTS` / `RESOURCE_LIMITS` with Helm yourself, set
`RESOURCE_PROVENANCE: user` beside them, so an installer re-run keeps your size.

It renders only when the envelope itself is set, and defaults to `unknown` on
any release that predates it.

### Why it has to exist

`RESOURCE_*` has **no unset state** once Helm has seen it. The fleet auto-upgrade
CronJob runs `helm upgrade --reset-then-reuse-values`, which re-applies the
release's *user-supplied* values forever, and the installer reconcile path does
the same. So a value written once at install time is re-applied indefinitely.

That means an installer-written envelope and a deliberate human choice are
**indistinguishable** once the value differs from the historic
`cpu=2,memory=8Gi` literal — the installer carries any differing value forward
precisely because it cannot tell them apart. Without a marker, any future
automatic-sizing work would have to either strand every already-pinned edge or
silently overrule operators who had deliberately set a size. Neither is
acceptable, so the marker records the difference from now on.

**`unknown` must be treated as `user`.** It means we do not know, and guessing
`installer` would risk overruling a human. Existing edges will therefore report
`unknown` and keep their current size until someone opts in explicitly.

### If you want an edge to size itself from the node again

Clearing the envelope is an **explicit, deliberate** act — a chart change cannot
do it for you, because `--reset-then-reuse-values` re-applies the stored
user-supplied value on every upgrade. Setting the keys to `null` removes them
(Helm deletes null-valued keys during value coalescing), which drops all three
env vars and returns `jobs-manager` to its built-in `cpu=1,memory=2Gi` literal
(the contract floor; it was `cpu=2,memory=8Gi`)
— and, if `env.DERIVE_JOB_ENVELOPE` is also set, unblocks the node-allocatable
derivation (read the caveat below before you do that):

```bash
helm upgrade "$NAMESPACE" tracebloc/tracebloc -n "$NAMESPACE" \
  --reset-then-reuse-values \
  --set env.RESOURCE_LIMITS=null \
  --set env.RESOURCE_REQUESTS=null \
  --set env.RESOURCE_PROVENANCE=null
```

Verify the three vars are gone before relying on it:

```bash
kubectl -n "$NAMESPACE" get deploy "$NAMESPACE-jobs-manager" -o yaml | grep RESOURCE_
```

> **Read this before you run it.** Node-derived sizing is currently gated OFF by
> default (`DERIVE_JOB_ENVELOPE`): an envelope sized to ~75% of a
> node fits only **one** training job per node, so a second concurrent
> experiment cannot schedule. With the gate off, clearing the keys returns the
> edge to the fixed `cpu=1,memory=2Gi` literal — the contract floor since
> the contract floor, which fits the smallest host we support. (Before that the
> fallback was `cpu=2,memory=8Gi`, which on a machine with less than ~8 GiB
> allocatable could not schedule at all, so clearing the keys on a small machine
> was unsafe; the floor removes that hazard.) To opt in to node sizing
> deliberately, clear the pair **and** set the gate in
> the same upgrade — `--set-string env.DERIVE_JOB_ENVELOPE=true`, with
> `--set-string`, because every key under `env` is typed `string` and a bare
> `--set ...=true` is rejected as a boolean. The key is documented in
> `client/values.yaml`.

## Upgrading to 1.9.6 — the prod ingestor pin moved into chart defaults; `values-prod.yaml` removed

The digest that pins the spawned ingestion image on prod now lives in the
chart's **default** `client/values.yaml` as `images.ingestor.prodDigest`, gated
to prod. (The prod pin is `images.ingestor.prodDigestServiceDb` today: see
*Service database accounts are always on* at the top of this guide.) The `client/values-prod.yaml` install-time overlay has been **deleted**.

**Why:** an install-time `-f` overlay could never deliver the pin.

- The installer only ever passes its own generated values file, so a standard
  prod install never applied the overlay at all — prod floated on the tag
  exactly like dev and staging.
- Even where an operator layered it by hand, it could never be *updated*. The
  fleet auto-upgrade CronJob runs `helm upgrade --reset-then-reuse-values` with
  no `-f` and no `--set`: that resets to the **new chart's `values.yaml`
  defaults**, then re-applies the release's stored **user-supplied** values. An
  overlay value is user-supplied, so it was replayed verbatim forever — and
  because Helm only auto-reads `values.yaml` from a chart, the overlay shipped
  inside the new chart archive was never read. The edge stayed frozen on its
  install-day digest while the chart version advanced.

Chart **defaults** propagate through that upgrade; user-supplied values freeze.
So the pin has to be a default, which is how the egress-proxy squid image has
always been pinned. Removing the overlay rather than keeping it as a shim is
deliberate: passing `-f values-prod.yaml` would re-create the frozen-value bug.

**What you need to do: nothing for most clusters.**

| Edge | `env.CLIENT_ENV` | Ingestor image |
|---|---|---|
| Prod (installer writes no `CLIENT_ENV`) | unset → resolves `prod` | Pinned to the chart's prod pin, `imagePullPolicy: IfNotPresent` |
| Dev / staging | `dev` / `stg` | Floating `images.ingestor.tag`, `imagePullPolicy: Always` (unchanged) |

The pin arrives on the next hands-off auto-upgrade, and each subsequent
republished pin follows the same way.

**If you hand-layered the old overlay, clear the stored value.** A manually
applied `-f client/values-prod.yaml` stored `images.ingestor.digest` as a
user-supplied value, and that key still takes precedence over the prod pin — so
such an edge would stay frozen on its install-day digest. Clear it once:

```bash
helm upgrade <release> tracebloc/client -n <namespace> \
  --reset-then-reuse-values --set images.ingestor.digest=""
```

Confirm the edge now tracks the chart pin:

```bash
kubectl get deploy -n <namespace> <release>-jobs-manager \
  -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="TRACEBLOC_INGESTOR_IMAGE_DIGEST")].value}{"\n"}'
```

Chart 1.9.169 and later set this as `TRACEBLOC_INGESTOR_IMAGE_DIGEST` and still
set the legacy `INGESTOR_IMAGE_DIGEST` beside it with the same value. On an
older chart, read `INGESTOR_IMAGE_DIGEST`.

**Canary edges.** To float one prod edge on the tag while the rest of the fleet
stays pinned — e.g. to validate a new ingestor release in place — set
`images.ingestor.prodPin=false` on that edge. It is user-supplied, so the
opt-out persists across auto-upgrades until you change it back. To pin an edge
to a *specific* different digest instead, set `images.ingestor.digest`; that
wins in any environment.

## Upgrading to 1.5.1 — single-node gating of the GPU→CPU pending fallback

jobs-manager's
GPU→CPU fallback (a GPU pod stuck `Pending` past the scheduling-overdue
interval is stopped and respun as a CPU job) is now gated on a new
`env.SINGLE_NODE` flag.

**Why:** on a multi-node / elastic cluster (EKS cluster-autoscaler / Karpenter,
AKS) a `Pending` GPU pod usually just means a GPU node is still autoscaling in
(3–10 min). Downgrading to CPU after ~180s is premature — it silently moves a
GPU experiment onto CPU and drives a stop→respin cycle that churns the
experiment's requests-proxy token: on charts of this era, a pod still running
when its token was retired got a 401 on every result it posted for the rest of
its life. (That failure is gone wherever `podTokenSigningSecret` is in effect —
the proxy then validates tokens statelessly and never consults the legacy
`pod_tokens` table. Leaving the value empty auto-generates it, so it is in
effect by default.) On a fixed single-node cluster (installer-provisioned k3d)
GPU presence is known at install time and no node will autoscale in, so the
fallback is correct.

**What you need to do: nothing for most clusters.** `SINGLE_NODE` defaults to
`hostPath.enabled`, so the behavior tracks your existing topology across the
hands-off auto-upgrade:

| Deployment | `hostPath.enabled` | `SINGLE_NODE` default | Behavior |
|---|---|---|---|
| Installer k3d / bare-metal single-host | `true` | `"true"` | GPU→CPU fallback **on** (unchanged) |
| EKS / AKS / OpenShift (dynamic PVC) | `false` | `"false"` | Pending GPU pods left for the autoscaler |

- **EKS/AKS/OpenShift** automatically stop the premature downgrade on the next
  auto-upgrade — no value change needed.
- **The installer** now writes `env.SINGLE_NODE: "true"` explicitly for new k3d
  installs, so they don't depend on the heuristic.
- **A fixed multi-node bare-metal cluster** (e.g. an NFS-backed cluster with
  `hostPath.enabled: false`) that *wants* the hard CPU/GPU fallback must set it
  explicitly: `env.SINGLE_NODE: "true"`. Must be a quoted string.

`SINGLE_NODE` requires the matching jobs-manager image (it ships in the same
release train). During the brief window where image-refresh rolls the new image
before this chart upgrade injects the var, an absent `SINGLE_NODE` is treated as
single-node (fallback on), so a single-node cluster is never regressed mid-rollout.

## Upgrading to 1.3.4 — parent chart owns the shared ingestor ServiceAccount

The ingestor
ServiceAccount has moved from the `tracebloc/ingestor` subchart into this
parent chart. Background: the SA is shared by every ingestor subchart
release in a namespace, but per-release Helm ownership meant two concurrent
`helm install tracebloc/ingestor` calls collided with "cannot import into
current release", and uninstalling the first release ripped the SA out
from under all the others. With the SA in the parent chart, every
ingestor release in the namespace shares it cleanly and `helm uninstall`
of any individual ingestor release leaves it alone.

> **The matching ingestor subchart change** ships as
> `tracebloc/ingestor` **0.2.0** — `serviceAccount.create` default
> flipped from `true` to `false`. Upgrade the subchart releases in
> lockstep with the parent so they stop trying to own the SA.

### When you need to adopt an existing SA

If you already have a `tracebloc/ingestor` 0.1.0 release installed in the
same namespace as this `tracebloc/client` release, `kubectl get sa
ingestor -n <ns> -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}'`
returns that subchart release's name. Plain `helm upgrade tracebloc/client`
to 1.3.4 will fail with `Unable to continue with update: ServiceAccount
"ingestor" ... exists and cannot be imported into the current release`.

Transfer Helm ownership before upgrading:

```bash
# 1. Identify the values you need.
NAMESPACE=<your-tracebloc-namespace>
CLIENT_RELEASE=<your-client-release-name>          # e.g. "tracebloc"
SA_NAME=ingestor                                    # or ingestionAuthz.serviceAccountName if overridden

# 2. Re-annotate the SA so Helm sees the parent client release as its owner.
kubectl annotate sa "$SA_NAME" -n "$NAMESPACE" \
  meta.helm.sh/release-name="$CLIENT_RELEASE" \
  meta.helm.sh/release-namespace="$NAMESPACE" \
  --overwrite

kubectl label sa "$SA_NAME" -n "$NAMESPACE" \
  app.kubernetes.io/managed-by=Helm \
  --overwrite

# 3. Now run the upgrade — Helm adopts the SA on next reconcile.
helm upgrade "$CLIENT_RELEASE" tracebloc/client \
  -n "$NAMESPACE" --version 1.3.4 --reset-then-reuse-values

# 4. Upgrade each ingestor subchart release to 0.2.0 so it stops trying
#    to create the SA itself. The flipped default does this for you, but
#    use --reset-then-reuse-values so pre-0.2.0 stored values don't
#    re-apply serviceAccount.create=true.
helm upgrade <ingestor-release> tracebloc/ingestor \
  -n "$NAMESPACE" --version 0.2.0 --reset-then-reuse-values
```

If no ingestor 0.1.0 release exists in the namespace yet, you don't have
to do anything — the parent chart creates the SA on first install of
1.3.4 and subsequent ingestor 0.2.0 releases consume it.

### `--reuse-values` upgrade path

Operators using plain `--reuse-values` (or the auto-upgrade cronjob
prior to 1.3.0, which used that flag) won't get the new
`ingestionAuthz.serviceAccountName` default. The chart's template
defaults the value to `"ingestor"` when absent, so the SA is created
with the expected name and existing `allowed` entries keep matching.
No template-level breakage; this is the same nil-guard pattern the
`allowed` entries already use.

## Upgrading to 1.3.0 — self-upgrade CronJob lands on by default

Releases of 1.3.0+ install a `<release>-auto-upgrade` CronJob that polls
`https://tracebloc.github.io/client` and runs
`helm upgrade --reset-then-reuse-values` when a newer chart version is
published, so
older deployed clients stop drifting from the latest secure / stable release.

The default cadence is **hourly at :23 UTC** as of 1.3.2 (was daily at 02:23
UTC in 1.3.0 / 1.3.1). The off-hour minute spreads load across the
`tracebloc.github.io/client` GitHub Pages origin. Operators who want a
different schedule can override `autoUpgrade.schedule`.

> **Verified end-to-end on a development cluster during the 1.3.1 release**:
> a `tracebloc` release at 1.3.0 self-upgraded to 1.3.1 within a single
> CronJob tick after publish, with no operator intervention.

> **Operator note for the 1.x → 1.3.0 jump.** Use `--reset-then-reuse-values`
> on the *manual* upgrade command too, not plain `--reuse-values`. The new
> `autoUpgrade` block was added in 1.3.0; with `--reuse-values` Helm reuses
> the last release's *computed* values, which don't contain `autoUpgrade`,
> and the new templates fail with `nil pointer evaluating interface {}.enabled`.
> Once you're on 1.3.0+ the CronJob handles future bumps with the correct
> flag itself.
>
> ```bash
> helm upgrade <release> tracebloc/client \
>   -n <namespace> --version 1.3.0 \
>   --reset-then-reuse-values
> ```

The upgrader's ServiceAccount is bound to the built-in `cluster-admin`
ClusterRole because the chart already templates cluster-scoped resources
(`PriorityClass`, `StorageClass`, `ClusterRole`/`Binding`, optionally
`Namespace`); a curated narrower role would silently break the day a future
chart version adds a new resource kind.

To opt out and keep the manual approval gate you had on 1.2.x:

```yaml
# values-overrides.yaml
autoUpgrade:
  enabled: false
```

Or for a one-shot pause without removing the resources, set
`autoUpgrade.suspend: true`.

## What Changed

| Legacy | Unified |
|--------|---------|
| 4 separate charts (`aks/`, `bm/`, `eks/`, `oc/`) | 1 chart (`tracebloc/`) with platform toggles |
| Hardcoded `tracebloc-secrets` | `{{ .Release.Name }}-secrets` via helper |
| `default` ServiceAccount | Dedicated `{{ .Release.Name }}-jobs-manager` SA |
| No standard labels | Kubernetes recommended labels on all resources |
| Monolithic `mysql-client-deployment.yaml` | Split into `mysql-deployment.yaml`, `mysql-configmap.yaml`, `mysql-service.yaml` |
| Unused `namespace` value in `values.yaml` | Removed — use `helm install -n <ns>` |

## Key Value Mapping

### AKS → Unified

No structural changes. Add platform-specific storage values:

```yaml
# values-aks.yaml
storageClass:
  create: true
  provisioner: file.csi.azure.com
  parameters:
    skuName: Standard_LRS
  mountOptions:
    - dir_mode=0750
    - file_mode=0640
    - uid=999
    - gid=999
    - mfsymlinks
    - cache=strict
    - actimeo=30

clusterScope: true
```

### EKS → Unified

```yaml
# values-eks.yaml
storageClass:
  create: true
  provisioner: efs.csi.aws.com
  volumeBindingMode: Immediate
  reclaimPolicy: Retain
  mountOptions:
    - actimeo=30
  parameters:
    directoryPerms: "700"
    uid: "999"
    gid: "999"
    fileSystemId: <YOUR_EFS_FILESYSTEM_ID>
    provisioningMode: efs-ap

clusterScope: true
```

### Bare-Metal → Unified

Key change: `hostPath` section replaces per-PVC `hostPath` values.

```yaml
# values-bm.yaml
hostPath:
  enabled: true

pvcAccessMode: ReadWriteOnce

storageClass:
  create: true
  provisioner: kubernetes.io/no-provisioner

clusterScope: true
```

**PV paths (fixed):** When `hostPath.enabled` is true, PVs use `/tracebloc/data`, `/tracebloc/logs`, `/tracebloc/mysql` (e.g. map to `~/.tracebloc/{data,logs,mysql}` when that dir is mounted at `/tracebloc`).

### OpenShift → Unified

```yaml
# values-oc.yaml
storageClass:
  create: false
  name: ocs-storagecluster-cephfs  # or your existing SC

clusterScope: false  # namespace-scoped RBAC

openshift:
  scc:
    enabled: true  # creates the resource-monitor SCC
```

## Migration Steps

**This is a reinstall, and the data does not come with it.** The per-platform
charts are older than 1.9.180, and the chart does not take over a database they
created. Datasets are ingested again afterwards; use cases and models stay on
tracebloc. If you cannot ingest the datasets again, do not uninstall: leave the
release running and contact support@tracebloc.io.

### 1. Export current values

```bash
helm get values <release-name> -n <namespace> -o yaml > old-values.yaml
```

### 2. Create new values file

Map old values to the unified schema (see tables above). Credentials stay the same.

### 3. Dry-run the upgrade

```bash
helm template <release-name> ./client -n <namespace> -f new-values.yaml > new-manifests.yaml
```

Compare with current manifests:

```bash
helm get manifest <release-name> -n <namespace> > old-manifests.yaml
diff old-manifests.yaml new-manifests.yaml
```

A clean render does not mean the install will be accepted. The chart decides that
from the Secrets and claims in the namespace, which `helm template` does not read.

### 4. Key differences to expect

- **Resource names**: Secret name changes from `tracebloc-secrets` to `<release>-secrets`
- **Labels**: All resources get standard `app.kubernetes.io/*` labels
- **ServiceAccount**: Dedicated SA instead of `default`

### 5. Apply the migration

**First, check what the uninstall deletes.** Do this before anything else: the
stored manifest goes away with the release.

```bash
# Which claims does the stored manifest keep?
helm get manifest <release-name> -n <namespace> | grep -B5 'resource-policy'

# What happens to each volume when its claim is deleted?
kubectl get pv $(kubectl get pvc -n <namespace> -o jsonpath='{.items[*].spec.volumeName}') \
  -o custom-columns=NAME:.metadata.name,CLAIM:.spec.claimRef.name,RECLAIM:.spec.persistentVolumeReclaimPolicy
```

| The claim in the stored manifest | Reclaim policy | What `helm uninstall` does |
|---|---|---|
| has `helm.sh/resource-policy: keep` | any | keeps the claim and its volume |
| has no `keep` | `Retain` | deletes the claim; the volume and its data stay, `Released` |
| has no `keep` | `Delete` | **deletes the claim and its data** |

Do not assume `keep` is there: not every release of the per-platform charts wrote
it. Adding the annotation with `kubectl annotate` changes nothing, because Helm
reads the stored manifest ([docs/MIGRATIONS.md](../docs/MIGRATIONS.md)).

Even claims that are kept cannot be carried over. The uninstall deletes the
release's Secret, and the chart then refuses the install while `mysql-pvc` is there:

> already has MySQL data (PersistentVolumeClaim "mysql-pvc" …), but neither Secret
> that holds its passwords exists …

Putting the old Secret back does not get past it. The chart then refuses that Secret,
because it "has no TRACEBLOC_CLIENT_ID and TRACEBLOC_CLIENT_PASSWORD keys".

**Then reinstall.** Go on only when every dataset can be ingested again from a source
outside this cluster, anything else you need is backed up, and no training is running.

```bash
# 1. Uninstall the old release
helm uninstall <release-name> -n <namespace>

# 2. Delete the claims it kept. THIS GIVES UP THE OLD DATA: a volume whose
#    reclaim policy is Delete goes with its claim. The chart refuses to install
#    while mysql-pvc exists. Use your own names if your old values changed them.
kubectl -n <namespace> delete pvc mysql-pvc client-pvc client-logs-pvc --ignore-not-found

# 3. Install the new chart. new-values.yaml must set clientId and clientPassword.
helm install <release-name> ./client -n <namespace> -f new-values.yaml
```

On bare metal, `<hostPath.root>/<release-name>/mysql` on the node must be empty
before step 3 (`hostPath.root` is `/tracebloc` unless you set it). Deleting a claim
leaves the files on the node, and MySQL does not start over an old database.

Then ingest the datasets again.

### 6. Clean up pre-Helm `resource-monitor` remnants

Some early-era edges were installed with a `resource-monitor` DaemonSet deployed via raw `kubectl apply` — **before** the per-platform charts existed. The live manifest has no Helm ownership annotations (`meta.helm.sh/release-*`), and its pods are named `resource-monitor-<suffix>` (not `tracebloc-resource-monitor-<suffix>`).

The unified chart's `tracebloc-resource-monitor` DaemonSet supersedes it. After migrating, delete the legacy resources so the namespace has a single node-level agent and isn't carrying an unmanaged, hostPath-mounting pod that blocks PSA `enforce=restricted`:

```bash
# Check whether your cluster has the legacy DS
kubectl -n <namespace> get ds resource-monitor 2>/dev/null

# If present, delete it and its cluster-scoped RBAC (all four names are exact).
# The ClusterRole/Binding are global — verify they aren't shared by any other workload first:
kubectl get clusterrolebinding resource-monitor -o jsonpath='{.subjects}'
# Expect a single subject: ServiceAccount/resource-monitor in <namespace>.

kubectl -n <namespace> delete ds resource-monitor
kubectl -n <namespace> delete sa resource-monitor
kubectl delete clusterrolebinding resource-monitor
kubectl delete clusterrole resource-monitor
```

The chart-managed `tracebloc-resource-monitor` keeps running throughout; no rollout is triggered.

## Rollback

The legacy per-platform chart directories (`aks/`, `bm/`, `eks/`, `oc/`) were
removed from the repo once the unified chart had been validated across
every supported platform. If you must install one of those legacy charts,
recover the directory from git history at the deletion commit:

```bash
# find the SHA where the legacy dirs were last present
git log --diff-filter=D --summary -- aks bm eks oc | head
git checkout <pre-delete-sha> -- aks bm eks oc
helm install <release-name> ./<old-chart> -n <namespace> -f old-values.yaml
```

In practice, rolling back *within* the unified chart family is the safer
path — `helm rollback <release-name> <revision>` keeps the cluster on a
chart it has been exercising.
