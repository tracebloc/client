# Seal check — the chart's conformance suite

The **seal check** is the tracebloc chart's conformance suite: a set of
`helm test` hook Jobs that verify, from inside the cluster, that the
guarantees the secure environment claims are actually enforced on *this*
cluster — not just declared in values.

One command runs the whole suite:

```bash
helm test <release> -n <namespace>
```

The exit status is the verdict: zero means every check passed, non-zero means
one failed. Helm stops at the first check that fails and prints its Job name
with `Phase: Failed`. Read the reason within two minutes, before the Job is
cleaned up:

```bash
kubectl logs -n <namespace> job/<job-name>
```

A check that passes is deleted straight away, so it leaves no log to read. Do
not add `--logs`: these checks are Jobs, and depending on its version Helm
either reports an error even when every check passed, or prints no log.

Run a single check by its **literal Job name**
(⚠️ not derivable from the check name — backend-reachability's Job is named
`egress-reachability`, and `helm test --filter` matching zero hooks runs
nothing and exits 0, a silent pass):

| Check | `--filter` value |
|---|---|
| egress-enforcement | `name=<release>-egress-enforcement-check` |
| backend-reachability | `name=<release>-egress-reachability-check` |
| storage-assertions | `name=<release>-storage-assertions-check` |

Because every check is a `helm.sh/hook: test` hook, **nothing here ever runs
during install or upgrade** — the suite can never block them or the hourly
auto-upgrade.

## The philosophy: unsealed, never silently sealed

Design stance the chart has always taken: **silent non-protection is worse
than explicit disabling.**

- An environment that cannot enforce a guarantee is explicitly marked
  **unsealed** — a check that cannot verify its guarantee **fails loudly**;
  it never silently claims sealed. (Example: the egress-enforcement probe
  fails on an inconclusive DNS outcome rather than assuming the lockdown
  works.)
- Turning a check off is an **explicit, values-visible declaration**
  (reviewable in `helm get values`), never a runtime fallback. An operator
  who disables a check has documented that the guarantee is not verified on
  that cluster — which is honest; a suite that quietly skips is not.
- Where a check can only *partially* verify (see `clusterScope=false` under
  storage-assertions), the output names exactly what was and was not
  verified.

## The enumeration contract (consumed by the tracebloc CLI)

Every **runnable** check is a `helm test` hook **Job** carrying two labels —
on the Job *and* on its pod template:

| Label | Value |
|---|---|
| `tracebloc.io/seal-check` | `"true"` — membership marker |
| `tracebloc.io/seal-check-name` | stable per-check identifier (below) |

Enumerate the suite without running anything (hooks are not part of the
release manifest, so use the hooks view):

```bash
helm get hooks <release> -n <namespace>
```

While a `helm test` run is live:

```bash
kubectl get jobs,pods -n <namespace> -l tracebloc.io/seal-check=true
```

**Contract rules** (tooling such as `tracebloc` CLI, depends on
these):

- The two label keys and the existing check names are public API — never
  rename them. New checks are added under new names.
- Only runnable checks (Jobs) carry the labels. Auxiliary hook resources
  (the storage check's ServiceAccount/RBAC) deliberately do not — counting
  them would inflate the suite.
- A check that does not *render* (its gating values turned it off, or its
  preconditions are not declared — e.g. the egress-enforcement probe when an
  operator has opted a fleet back out with `allowExternalHttps=true`) is **not
  part of the suite on that cluster**, and the values that gated it away say why.
- Every runnable check also declares its own time budget as the annotation
  `tracebloc.io/seal-timeout` — whole seconds, derived in the template from
  the bounds the check's script uses (storage-assertions:
  `timeoutSeconds + 180`, the same value as its `activeDeadlineSeconds`). The
  `tracebloc` CLI runs each check with `helm test --timeout` set to the larger
  of its own `--timeout` and this value, so a slow first pull on a cold
  cluster is not misread as a failed check. A CLI that predates the annotation
  ignores it.
- Log lines are human-oriented and not part of the contract; the machine
  contract today is *labels + Job exit status*. (A structured verdict is the
  CLI's job.)

## The suite today

| `seal-check-name` | Template | Verifies | Renders when | Explicit off-switch |
|---|---|---|---|---|
| `egress-enforcement` | `egress-enforcement-check.yaml` | The CNI actually blocks a training-labelled pod's direct egress to `enforcementProbeHost:443` — i.e. the §8.2 lockdown is *enforced*, not just declared. **Probe host must accept TCP :443** — see [Probe-host false pass](#probe-host-false-pass) | `networkPolicy.training.enabled` and `allowExternalHttps=false` and `enforcementProbeHost` non-empty | `networkPolicy.training.enforcementProbeHost: ""` |
| `backend-reachability` | `egress-reachability-check.yaml` | A normal (non-training) pod completes an HTTPS round trip to the tracebloc backend API — the required-egress complement (no backend egress ⇒ experiments sit Pending) | `egressReachabilityCheck.enabled` (default on) | `egressReachabilityCheck.enabled: false` |
| `storage-assertions` | `storage-assertions-check.yaml` | The data, logs and MySQL claims match the declared storage model (below) | `sealCheck.storageAssertions.enabled` (default on) | `sealCheck.storageAssertions.enabled: false` |

### storage-assertions in detail

It covers three claims: `client-pvc`, `client-logs-pvc` and `mysql-pvc` (plus
the claim `mysqlClaimName` names, where it is set). It does **not** check the
release's other claims: `<release>-egress-record`, `training-resume-pvc` (paused
runs' model weights) and `artifact-cache-pvc` (off by default). Check those with
`kubectl get pvc`.

Three sub-checks, reported line-by-line in the Job log:

1. **pvc-bound** — each covered claim exists and is `Bound`. Waits up to
   `sealCheck.storageAssertions.timeoutSeconds` (default 120) first:
   `WaitForFirstConsumer` classes bind only when the consuming pod
   schedules, and fresh installs may still be pulling images.
2. **pvc-storageclass** — each covered claim is on the release's expected
   StorageClass (`<release>-storage-class` when the chart creates it,
   `storageClass.name` otherwise). A claim satisfied by some other class is
   storage the chart does not manage.
3. **pv-hostpath** — *dynamic-PVC mode only* (`hostPath.enabled=false`): no
   covered claim is backed by a hostPath PersistentVolume on an unmanaged host
   tree. This catches the stranding scenario: a leftover
   chart hostPath PV from an older bare-metal install still carries a
   `claimRef` for our fixed PVC names and **captures the claim even in
   dynamic mode**. In hostPath mode this sub-check reports `SKIP` — hostPath
   PVs are that install's declared storage model, and the model is chosen in
   values, visible to review.

A PVC read that fails is reported, never guessed. A claim the API answers
`NotFound` is `MISSING`. Any other failed read, such as `Forbidden`, an
unreachable API or a timeout, is `UNREADABLE`, and the `FAIL` line carries
kubectl's own error (cut to 160 characters). Earlier versions of the check printed every
failed read as `MISSING` / class `'<none>'`, so a claim that existed
and was mounted looked absent. Either way the check fails: a claim that
cannot be read is unverified, and unverified is reported unsealed.

Two deliberate nuances, both deliberate:

- **Node-local provisioner paths are tolerated, with a note.** On k3s
  the bundled local-path provisioner creates PVs that are hostPath-*typed*
  but live inside the cluster node's filesystem and die with the cluster —
  exactly the **Option C** ("node-local") model. Paths under
  `sealCheck.storageAssertions.nodeLocalPathPrefixes` (default:
  `/var/lib/rancher/`, `/opt/local-path-provisioner/`; entries match whole
  path segments — a prefix admits itself and paths under it, never sibling
  paths) therefore pass, with
  an `OK` line stating the caveat: whether such a path is *additionally*
  host-visible is a cluster-creation fact (a bind mount) that cannot be
  observed from inside the cluster — it is verified at install level, not
  here. Any *other* hostPath backing in dynamic mode fails the check.
- **`clusterScope: false` degrades the PV scan, and says so.**
  PersistentVolumes are cluster-scoped; without a ClusterRole the check
  cannot read PV specs. It still runs the leftover-PV name check (needs no
  PV read) and prints a `WARNING` naming exactly what was not verified.
  Full verification needs `clusterScope: true`. The degradation is declared
  in values, not discovered at runtime.

The assertion pod authenticates with its own least-privilege ServiceAccount
(get/list on PVCs in the release namespace; get/list on PVs only when
cluster scope allows it), created as negative-weight test hooks alongside
the Job and removed with it on success. It is deliberately **not** labelled
`tracebloc.io/workload: training` — it needs the Kubernetes API, which the
training lockdown denies.

## Guarantee coverage per substrate (chart-side view)

This table is the chart-side input to the guarantee matrix
(the RFC holds the authoritative, customer-quotable matrix; precise filling
is still to be done). "Verified" below means *this suite verifies it
on the live cluster when the corresponding check runs.*

| Guarantee | EKS | AKS | OpenShift | bare metal |
|---|---|---|---|---|
| Training egress blocked (NetworkPolicy) | **Verified** — the dev/staging/prod tracebloc template fleets are sealed and `egress-enforcement`-probe-verified (2026-09-08; see [EKS fleet enforcement](#eks-fleet-enforcement--dev--staging--prod) below). The VPC CNI netpol agent enforces egress on the shared staging + prod cluster (v1.1.6), as it did on the retired dev cluster (v1.2.7), `--enable-network-policy=true`, mode `standard`. Deny-by-default is the chart default as of 1.9.96. Other EKS CNIs (Calico / Cilium) — **verified** by `egress-enforcement` (renders by default as of 1.9.96; opt-out with `allowExternalHttps=true`) | Conditional on CNI (Azure NPM / Calico) — **verified** by `egress-enforcement` (renders by default as of 1.9.96; opt-out with `allowExternalHttps=true`) | OVN-Kubernetes enforces by default — still **verified** by `egress-enforcement` | Conditional on CNI (Flannel alone does not enforce) — **verified** by `egress-enforcement` |
| Backend reachability (required egress) | **Verified** | **Verified** | **Verified** | **Verified** |
| Storage on the declared class, bound | **Verified** | **Verified** | **Verified** (PV scan degraded if `clusterScope=false`) | **Verified** |
| No unmanaged hostPath backing (dynamic mode) | **Verified** | **Verified** | **Verified** with `clusterScope=true`; partial (name check + explicit WARNING) otherwise | n/a — hostPath *is* the declared model (SKIP) |

**Native k3s (Linux) is not a column yet: nothing above is measured on it.** On Linux the installer sets up native k3s (see [PREREQUISITES.md § Linux](PREREQUISITES.md#linux)). It runs k3s directly on the machine, with k3s's embedded NetworkPolicy controller left on. The `egress-enforcement` seal-check runs on native k3s in CI (`Seal-check egress-enforcement (k3s)`, see [CI coverage](#ci-coverage--what-runs-where)), but no result of it has been recorded here yet. Until one is, read every guarantee in the table as **not yet measured** on native k3s, not as verified. To close the gap, run the suite (`helm test` on the release) on a native-k3s machine and record the result here. The table's local column measured a runtime the installer no longer sets up on any OS; its one recorded run is kept as history in the runbook below.

Two lockdown caveats the suite states rather than hides:

- `egress-enforcement` renders **by default** as of chart 1.9.96
  (`allowExternalHttps=false` is the shipped default), so a fresh
  install seals training-pod outbound :443 and `helm test` runs this check. An
  operator who opts a fleet back out (`allowExternalHttps=true`) re-opens direct
  :443; the hook then does not render and there is no enforcement to verify —
  that fleet is **not sealed for egress** until the lockdown is restored. (Charts
  `≥ 1.7.0` and `< 1.9.96` shipped permissive, so on those the hook renders only
  after an explicit flip.)
- A rendered check that fails means the environment is **unsealed** for that
  guarantee until fixed — e.g. a CNI that does not enforce NetworkPolicy
  fails `egress-enforcement` with remediation hints, exactly so the lockdown
  cannot be a silent no-op.

## Runbook: verify NetworkPolicy egress enforcement on a local k3s install

**do not assume** k3s enforces NetworkPolicy — k3s ships an
embedded (kube-router-based) NetworkPolicy controller that is *expected* to
enforce egress rules, but expected is not verified.

> **History: the one run recorded on k3d (2026-07-30).** The installer no longer
> sets up k3d, and nothing is recorded on native k3s yet (see [Guarantee coverage
> per substrate](#guarantee-coverage-per-substrate-chart-side-view)). On k3d, the
> k3s NetworkPolicy _substrate_ was verified, and the full-chart
> `egress-enforcement` probe run was never recorded: only a standalone probe-pod
> NetworkPolicy was tested, not the chart's training-labelled selector. The
> evidence: a deny-egress `NetworkPolicy` (podSelector on a probe pod,
> `policyTypes: [Egress]`, empty `egress:`) on a throwaway `k3d v5.8.3` cluster
> running `k3s v1.33.6+k3s1` took a `curl` from the pod to `1.1.1.1:443`
> **reachable → BLOCKED under the policy → reachable again after removal**
> (HTTP 301 → connect failure → HTTP 301), so the block is attributable to the
> policy, not a fluke: k3s's embedded (kube-router) controller enforced egress
> NetworkPolicy on that version.

Nothing below changes the release: the chart ships the lockdown on, so the
probe already renders and there is nothing to flip or to revert.

```bash
# 0. A local install (the installer one-liner; docs/INSTALL.md).
#    Note the release + namespace; the installer uses the same value for both.
RELEASE=<release> NS=<namespace>

# 1. Confirm the lockdown is on (this only reads the release):
helm get values "$RELEASE" -n "$NS" --all | grep allowExternalHttps
#    "allowExternalHttps: false" → go on to step 2.
#    "true", or no line at all   → this install lets training pods reach the
#      internet directly, and the probe does not render. Stop here: sealing it
#      is the fleet runbook below, which can also put the value back.

# 2. Run the probe (a training-labelled pod tries a direct TCP connect to
#    1.1.1.1:443 and must be BLOCKED; it retries up to 60s to cover CNIs
#    that program per-pod policy after a brief reconcile):
helm test "$RELEASE" -n "$NS" \
  --filter name="$RELEASE"-egress-enforcement-check

# 3. Interpret. The exit status is the verdict.
#    It passes → the k3s-embedded controller enforces egress NetworkPolicy on
#      this cluster. Sealed for this guarantee (record the run: k3s version,
#      date).
#    It fails  → not sealed. Read the reason within two minutes, before the
#      check is cleaned up:
#        kubectl logs -n "$NS" job/"$RELEASE"-egress-enforcement-check
#    "WARNING  EGRESS LOCKDOWN NOT ENFORCED" → k3s did NOT block the
#      connect. The environment is UNSEALED for the egress guarantee;
#      the lockdown must not be relied on locally until this is fixed.
#    "WARNING  … INCONCLUSIVE"               → probe host unresolvable;
#      fix DNS / probe host and re-run. Inconclusive fails the test —
#      unverified is never reported sealed.
#    Any other ending, or no log             → the check could not tell.
#      Run it again.
```

The *full-chart* probe run (steps 1–3 above, against a deployed release) is
still to be recorded here (pass/fail, k3s version, date) and folded into
the guarantee matrix. The **substrate** enforcement it builds on was
verified on k3d only — see the history note at the top of this section.

## EKS fleet enforcement — dev / staging / prod

> **Status (2026-09-08): SEALED and `egress-enforcement`-verified on all three
> tracebloc template fleets.** The 2026-08-24 hold on the dev fleet is resolved —
> the HF runtime-fetch gate shipped, so the
> jobs-manager injects `HF_HUB_OFFLINE`/`TRANSFORMERS_OFFLINE`/`HF_DATASETS_OFFLINE`
> and an NLP template that would have runtime-fetched HuggingFace now fails
> **closed at the library layer** (the clean "closed door") instead of by an
> opaque network block. That is what made these mixed, NLP-inclusive fleets
> flippable. This note is the single record of the runs.

| Fleet | Cluster / namespace | Sealed (netpol) | Probe (direct :443) | Real run |
|---|---|---|---|---|
| dev (**retired**: its cluster has since been deleted; this row is the 2026-09-08 record) | dev cluster / `tracebloc-templates` | ✅ no direct `0.0.0.0/0:443` | BLOCKED after ~≤16 s; HF 403 via squid | `image_classification` → COMPLETED |
| staging | shared staging + prod cluster / `tracebloc-templates-stg` | ✅ | BLOCKED; HF 403 via squid | `image_classification` → COMPLETED |
| prod | shared staging + prod cluster / `tracebloc-templates-prod` | ✅ | BLOCKED; HF 403 via squid | `image_classification` → COMPLETED |

On each fleet the rendered training NetworkPolicy allows egress only to DNS +
mysql(3306) + requests-proxy(8888) + egress-proxy(3128). A training-labelled
probe pod reached `1.1.1.1:443` / `huggingface.co:443` only during the VPC-CNI
**standard-mode reconcile window** (~first 8–16 s of pod life — a known
standard-mode fail-open; strict mode would close it, and the chart's
`enforcementProbeTimeoutSeconds: 60` retry covers it) and was BLOCKED
thereafter, HuggingFace additionally `403`-denied through the squid allowlist.
Each run's spawned pod carried the three HF-offline flags,
`HTTPS_PROXY=egress-proxy-service:3128`, and the restricted securityContext
(`readOnlyRootFilesystem`/`runAsNonRoot`/`automountServiceAccountToken=false`).
Full evidence — netpol dumps, probe time-series, experiment ids — is kept with the
substrate verification record.

**Substrate (read-only inspection; the enforcement rests on this):**

- dev cluster (retired and since deleted): `kube-system/aws-node` ran
  `amazon-k8s-cni:v1.20.5-eksbuild.1` +
  `aws-network-policy-agent:v1.2.7-eksbuild.2`, `--enable-network-policy=true`,
  `NETWORK_POLICY_ENFORCING_MODE=standard`.
- shared staging + prod cluster (one cluster, the two template fleets in
  separate namespaces): `aws-network-policy-agent:v1.1.6-eksbuild.1`,
  `--enable-network-policy=true`, standard mode — the probe confirms the older
  agent enforces egress just the same.

**Image durability note:** the jobs-manager on a fleet must
run a client-runtime build carrying the HF-offline injection *before* the
seal, or NLP templates fail by network block instead of the clean closed door.
On a staging edge the chart renders control-plane images as
`repository:tag` + `IfNotPresent`, and the `image-refresh` CronJob pins the live
digest — resolved on the registry the pods actually pull from and written to the
workload, never to values. **That unpinned state is the recommended one** there:
it is what keeps the running digest reproducible *and* current, and it needs no
operator action when the registry moves.

On a **prod** edge (published chart 1.9.189 and later) the chart pins the
control plane itself: `images.prodDigests` names the digests that chart release
was cut with, and no `image-refresh` CronJob renders. So a prod fleet runs the
jobs-manager its chart version names, and a build reaches it only in a published
chart that carries it — check `images.prodDigests.jobs-manager` in the chart the
fleet runs before sealing (`helm show values tracebloc/client --version <v>`;
`client/MIGRATION.md`, 1.9.189). A chart packaged from the git tree has the map
empty and floats.

Since chart **1.9.136** a `helm upgrade` **preserves** that
image-refresh pin on its own: `tracebloc.controlPlaneImage` seeds the digest from
the **live workload spec** via `lookup`, so `--reset-then-reuse-values`
re-renders `repository@digest` instead of reverting to the bare `:tag` (the
revert that let a stale-`:tag` node cache run an old build). It reads the live
spec, never an annotation, so it can never render a digest the workload has
already moved past; a fresh install, a `helm template`/`diff`, `image-refresh`
disabled, or a live ref on a different registry all fall back to `:tag`.

A **values pin** (`images.jobsManager.digest`) is for a deliberate hold only, and
since chart 1.9.119 it **must carry the registry it was resolved on**
(`images.jobsManager.digestRegistry`, a bare host spelled like
`images.traceblocRegistry`). A digest names bytes on the registry it was
resolved on; another registry may never have held them, and a pod told to pull
a digest its registry does not have never starts. So a pin is honoured **only
when `digestRegistry` equals the registry the release pulls from**; otherwise
it is ignored — the workload renders the channel tag (on staging
`image-refresh` re-pins it from the live registry; on prod, where
`image-refresh` is off, it moves when its pod restarts), and
`helm install/upgrade` prints a NOTES warning
naming the image and both registries. A pin with `digest` set and
`digestRegistry` empty is read as resolved on `docker.io` (the only registry
these images were pulled from before the key existed). The chart refuses
`images.traceblocRegistry: docker.io` from 1.9.218, so such a pin is ignored
wherever the chart renders.

That legacy shape is exactly what earlier versions of this note recommended for
staging/prod, and it is how a digest pin outlived its registry: pins resolved on
Docker Hub were rendered onto `ghcr.io` when the default moved, the pods could
not pull, and every auto-upgrade timed out and rolled back. If a fleet still
carries such a pin, either re-resolve it on the current registry and declare it
(`crane digest ghcr.io/tracebloc/jobs-manager:prod`, then set both keys), or —
preferably — drop it: on prod the chart's own map then pins the image, and
elsewhere `image-refresh` does. The refresh tick additionally
HEADs every honoured pin by digest on its registry and records one the registry
cannot serve as `tracebloc.io/stale-pin-jobs-manager=unpullable:<digest>` on the
jobs-manager Deployment, without touching the workload.

## Runbook: flip the §8.2 egress lockdown on a real fleet

The runbook above verifies the *substrate* locally. This is the production
procedure for turning the lockdown on for a customer fleet that was opted out,
or that comes from a chart older than 1.9.96. Every step is reversible and none
of it migrates data.

**Gate 0 — pre-flight, before touching the release.** A DNS-only egress
NetworkPolicy in a throwaway namespace must block `https://1.1.1.1`. The exact
commands are in [SECURITY.md §6.2](SECURITY.md#egress-preflight-probe). If the
probe connects, this fleet's CNI does not enforce egress and the rest of this
runbook is theatre — the policy will render and block nothing. Fix the CNI
first (SECURITY.md §5.1; on EKS that usually means the `vpc-cni` **managed
add-on** with `enableNetworkPolicy=true`, not a self-managed DaemonSet).

```bash
RELEASE=<release> NS=<namespace>

# 0. RECORD the value the fleet has now. The rollback below needs it. Read it
#    before any chart upgrade: 1.9.96 changed the default to false. If you have
#    upgraded already, add --revision <the revision before the upgrade>.
EARLIER=$(helm get values "$RELEASE" -n "$NS" --all | awk '$1 == "allowExternalHttps:" { print $2 }')
echo "allowExternalHttps before the flip: ${EARLIER:-not set}"
#    "false"   → already sealed: steps 2 and 3 change nothing, go to step 4.
#    "true"    → opted out: go on.
#    "not set" → check that the helm command itself worked. If it did, the stored
#      values predate the key and the chart treats that as true: run EARLIER=true.

# 1. Gateway deployed and routing (prerequisite — SECURITY.md §8.2 steps 1-2).
helm get values "$RELEASE" -n "$NS" --all | grep routeWorkloads   # routeWorkloads: true

# 2. DRAIN: wait for in-flight training to finish. The policy change applies to
#    RUNNING pods, so a mid-run pod still egressing directly fails at the flip.
#    PODS, not Jobs: tracebloc.io/workload=training is set on the pod template
#    only (never on the Job object), so `get jobs -l ...` returns nothing even
#    mid-run — a false all-clear.
kubectl -n "$NS" get pods -l tracebloc.io/workload=training    # expect: none running

# 3. FLIP.
helm upgrade "$RELEASE" tracebloc/client -n "$NS" --reset-then-reuse-values \
  --set networkPolicy.training.allowExternalHttps=false

# 4. VERIFY — the egress-enforcement check renders only now.
helm test "$RELEASE" -n "$NS" \
  --filter name="$RELEASE"-egress-enforcement-check
#    If it fails, read the reason within two minutes, before the check is
#    cleaned up:
#      kubectl logs -n "$NS" job/"$RELEASE"-egress-enforcement-check

# 5. Run one real training experiment end to end through the gateway.
```

**Interpreting step 4** — the exit status is the verdict, as in the local
runbook. `helm test` passes → sealed for **G2** on this fleet (record the run).
It fails → not sealed, and the log says why:
`WARNING  EGRESS LOCKDOWN NOT ENFORCED` → the CNI is not enforcing;
**roll back** (below). `WARNING  … INCONCLUSIVE` → the probe host did not
resolve; unverified is never reported sealed, so this fails too. Any other
ending, or no log → the check could not tell; run it again.

**Rollback** (from any step, including a failed step 4 or a bad experiment in
step 5). It restores an earlier opt-out and nothing else, so it runs only where
step 0 recorded `true`:

```bash
if [ "$EARLIER" = "true" ]; then
  helm upgrade "$RELEASE" tracebloc/client -n "$NS" --reset-then-reuse-values \
    --set networkPolicy.training.allowExternalHttps=true
fi
```

Where step 0 recorded `false`, there is nothing to roll back: this runbook did
not change the policy, and setting `true` would open direct internet egress on a
sealed edge, where every later upgrade keeps it. Leave the value alone and fix
what step 4 or 5 found.

After a rollback the external-443 rule returns within a CNI reconcile. Leave the
gateway deployed and routing — it is inert with respect to the policy, and
keeping it means the next attempt starts at step 2. Use `--reset-then-reuse-values`
(Helm ≥ 3.14): a plain `--reuse-values` re-applies the stored `false` from the
previous upgrade and silently defeats the rollback.

> If either `helm upgrade` above aborts with `conflict occurred while applying …` (Helm 4 server-side apply refusing a field a non-Helm manager owns), see [MIGRATIONS.md § server-side apply conflict](MIGRATIONS.md#helm-upgrade-aborts-with-a-server-side-apply-conflict) — re-run with `--server-side=true --force-conflicts`.

### Probe-host false pass

`enforcementProbeHost` must be a host that genuinely **accepts** TCP `:443`
when egress is open. The check reads a refused connect (curl exit 7) as
"blocked" — and a host with nothing listening on `:443` refuses identically,
so a wrong probe host **passes without testing anything**. The `1.1.1.1`
default accepts. Before trusting a custom value, confirm it is reachable with
the lockdown OFF; if that probe also fails to connect, the host is wrong, not
the CNI. A DNS failure (exit 6) is reported INCONCLUSIVE and fails — it is
never treated as a pass.

## CI coverage — what runs where

- **`egress-enforcement`, live on every PR** — seal-check-k3s.yaml's
  `seal-check-e2e-k3s` job, `Seal-check egress-enforcement (k3s)`
  (`scripts/tests/e2e-seal-check.sh`), plus develop pushes
  that touch what it reads. It has its own workflow so it can be a required
  check: no `pull_request` paths filter, so it runs in full on every PR. Real
  native k3s, the cluster the installer sets up on a new Linux machine;
  lockdown engaged, positive control (its curl image imported into k3s's own
  containerd first), then the probe via `helm test --filter`.
  Zero secrets, so it runs everywhere.
- **`storage-assertions`, live on every PR into `develop` and every push to it** — storage-assertions-k3s.yaml's
  `storage-assertions-e2e-k3s` job, `Storage-assertions (k3s)`
  (`scripts/tests/e2e-storage-assertions.sh`). Same native k3s, public images
  and placeholder credentials, so zero secrets and no backend; it runs only
  this hook via `helm test --filter` and fails when the hook fails. There is no
  skip path.

## What the suite does not cover (by design or elsewhere)

- **All three hooks in one release against a live backend** — no CI job
  installs the chart with real credentials and runs `helm test` unfiltered;
  each hook runs on its own, as listed above.
- **A single aggregated sealed/unsealed verdict with per-guarantee detail**
  — shipped in the tracebloc CLI on this label contract
  (tracebloc CLI v0.10.0); `helm test` remains the raw substrate.
- **`~/.tracebloc` host-tree check** (post-Option-C: nothing of the
  environment left under the operator's home) — host-side by construction,
  not observable from in-cluster; belongs to the CLI/installer offboard
  verification lineage, not to a helm-test Job.
- **The guarantee matrix** is filled in the RFC —
  the table above remains the chart-side input it is derived from.
- **The Option C storage flip on local installs** — the
  storage-assertions check is forward-compatible either way: it gates on
  `hostPath.enabled` and verifies whichever model the install declares.
