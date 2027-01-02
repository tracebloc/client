# tracebloc Client — Security Architecture

**Audience:** security engineers, platform operators, and customers evaluating the tracebloc client for deployment in their own Kubernetes environment.

**Scope:** the defenses that protect a customer cluster against malicious code submitted by external data scientists who train models on that cluster.

> **Found a vulnerability?** Report it privately, never in a public issue: see [§12](#12-questions-or-reports).

## TL;DR

The tracebloc platform lets external data scientists upload **Python code, model weights, and training plans** that run inside a customer's Kubernetes cluster. Everything submitted by the data scientist is treated as **untrusted** — it executes only inside an ephemeral "training pod" that is isolated from the rest of the customer environment by multiple layers:

| Layer | What it does | Mechanism |
|---|---|---|
| Identity | Training pods carry no Kubernetes API token | `automountServiceAccountToken: false` |
| Runtime | Non-root, no privileges, no capabilities, seccomp-default | Pod + container `securityContext` |
| Filesystem | Read-only root filesystem for every training image | `readOnlyRootFilesystem: true` + scoped `emptyDir` mounts |
| Storage | Dataset volume mounted read-only | `readOnly: true` on the shared PVC mount |
| Network | Default-deny ingress; egress only to the chart's restricted DNS resolver, the in-cluster MySQL, the outbound gate and the egress gateway, so external HTTPS goes only through the gateway's FQDN allowlist | Kubernetes `NetworkPolicy` + squid egress gateway |
| Admission | Namespace-level Pod Security Admission tripwire | `pod-security.kubernetes.io/warn` + `audit` labels |

Every layer is implemented at the pod spec / chart level — no change to training code is required to benefit, and there is nothing the customer must configure beyond installing the chart on a cluster whose CNI enforces NetworkPolicy.

---

## 1. Threat model

### 1.1 What we defend against

A data scientist submits a malicious Python module that is distributed to one or more customer edges for training. The submitted code:

- Has full control over the Python process inside the training pod (`os.environ`, `open()`, `socket`, `subprocess`, etc.).
- Runs on the customer's own infrastructure, with access to whatever the pod spec grants.
- Cannot be prevented with static analysis — backend-side Bandit scanning is known to be bypassable (base64-encoded payloads, dynamic imports, `__import__` at the expression level).

The attacker's goals we care about:

1. **Exfiltrate the customer's training data** over the network.
2. **Impersonate the customer's edge** to the tracebloc backend or on Azure Service Bus.
3. **Steal the customer's Azure Service Bus credentials** to forge messages affecting other customers.
4. **Pivot to other Kubernetes workloads** in the customer cluster (cluster-level escalation).
5. **Poison another experiment's** data, weights, or outputs on the same edge.
6. **Persist** across training-pod termination.

### 1.2 Trusted components

The following parts of the system are treated as trusted and are **not** in scope for these defenses:

- The tracebloc backend (`*.tracebloc.io`) and its Azure infrastructure (Service Bus, App Insights, Application Runner).
- The **jobs-manager** and **pods-monitor** containers (tracebloc/jobs-manager, tracebloc/pods-monitor). Trusted, and still held to their own account: a `ValidatingAdmissionPolicy` (`<release>-jobs-manager-accounts`) admits jobs-manager's pods and Jobs only as the namespace's `default` ServiceAccount, with one exception, the MySQL migration Job, which runs as auto-upgrade's account and is admitted in that exact shape. jobs-manager may also update a pod of its own account, which is how it annotates its own pod. The policy also refuses jobs-manager's writes of ServiceAccount token Secrets and Helm release records. An existing install with auto-upgrade gets it in two upgrades: the first gives auto-upgrade's account the right to manage the policy, the next one adds the policy. It is not installed with `clusterScope: false` and `autoUpgrade.enabled: false` together, nor on a cluster that does not serve the API. The policy does not limit which volumes or privileges a Job asks for; that is Pod Security's part (§4.7).
- The **egress gate** (`egress-gate`), which carries training traffic to tracebloc and holds the client's login (§4.1).
- The **resource-monitor** DaemonSet (tracebloc/resource-monitor).

  The jobs-manager, pods-monitor and resource-monitor containers run with `readOnlyRootFilesystem: true`. Outside their data volumes they can write only to `emptyDir` scratch: `/tmp`, and for the first two also `/app/logs`, where they keep their log.
- The **auto-upgrade** CronJob (on by default). Its ServiceAccount has full control of the release namespace and can gain cluster-admin, because it may rewrite the ClusterRoles this chart owns, its own included. Trust it as you would a cluster admin, or set `autoUpgrade.enabled: false` and upgrade by hand.
- The customer's own Kubernetes cluster, including its worker nodes and admins.
- Tracebloc engineers publishing the training base images (`tracebloc/*-cpu`, `tracebloc/*-gpu`) and the chart artifact.
- The Helm chart itself and the values the customer provides at install time.

> **Delivery integrity is verified, not assumed.** Trusting "the chart artifact"
> and "the installer scripts" means trusting the bytes that actually reach the
> box — so the `curl | bash` bootstrap pins to one release tag and
> verifies every sub-script against a cosign-signed manifest before running the
> privileged steps (credential mint/write, Helm). See [§4.8](#48-installer-supply-chain-integrity-g8)
> and [docs/SUPPLY_CHAIN.md](SUPPLY_CHAIN.md). This addresses the
> dominant supply-chain gap for a regulated buyer.

### 1.3 Untrusted components

- **The Python file, weight file, and training plan submitted by an external data scientist.**
- **The training pod** that runs that submission — a Kubernetes `Job` spawned at request time by the jobs-manager.
- Any package the submitted code attempts to `import` from its image-provided environment.

### 1.4 Explicitly out of scope

- Protecting the platform against a compromised **tracebloc engineer** (insider threat at the vendor).
- Protecting the platform against a compromised **customer admin** (insider threat at the deploying organization).
- Kernel-level container-escape CVEs (see §7.6 for mitigations).
- Side-channel attacks (speculative execution, cache timing, etc.).
- Denial-of-service by resource exhaustion from legitimate-shaped training code.

---

## 2. Design goals for the training-pod sandbox

Seven explicit goals. Every defense in this document ties back to one or more of these.

| # | Goal | Status on new-architecture (use_cases/) tasks | Status on legacy tasks |
|---|---|---|---|
| G1 | No long-lived edge credentials in training-pod env | 🟡 In progress (see [§8 residual risks](#8-residual-risks)) | 🟡 In progress |
| G2 | No network egress except pre-approved in-cluster paths | ✅ Shipped — [NetworkPolicy](#42-network-egress-control-g2) |
| G3 | No Kubernetes API access from training pods | ✅ Shipped — [SA token off](#43-kubernetes-api-access-g3) |
| G4 | Non-root, no capabilities, seccomp, read-only rootfs | ✅ / ✅ / ✅ / ✅ | ✅ / ✅ / ✅ / ✅ |
| G5 | No cross-experiment read access | 🟡 Dataset sharing is by design; access is scoped to experiments the data scientist is authorized for |
| G6 | No write access outside experiment scratch | 🟡 The dataset volume is readOnly. A training pod can also write the shared logs volume (`/data/logs`) and its own experiment's resume and artifact-cache directories, see [§4.5](#45-storage-isolation-g5-g6) |
| G7 | No cross-tenant Service Bus forgeability | 🟡 Pending backend work |

Green = hard guarantee via chart or pod spec. Yellow = known remaining risk, described in §8 or in the section the row links.

---

## 3. Architecture overview

The customer deploys a single Helm chart (this repo) that creates, in their cluster namespace:

- **jobs-manager** (Deployment) — long-running listener on Azure Service Bus; spawns training `Job` objects in response to backend messages.
- **pods-monitor** (sidecar in jobs-manager) — watches training pod lifecycle.
- **mysql-client** (Deployment) — local MySQL for dataset metadata.
- **resource-monitor** (DaemonSet) — per-node metrics collection. Requires `metrics-server` (polls `/apis/metrics.k8s.io/v1beta1`); the chart fails the install up front if it's missing. Disable via `resourceMonitor: false` on clusters where metrics-server cannot be installed. Note the *post*-install failure mode is silent: if metrics-server is later removed or broken, these pods keep reporting `Running` (no liveness or readiness probe) and simply stop sending heartbeats. Monitor heartbeat freshness, not pod restarts — there is no crash-loop to alert on.
- **local API** (`localApi`, installer installs only) — a small listener in jobs-manager that the tracebloc dashboard, open in a browser on the same computer, uses to learn that the two are on one machine. **Off by default**, and the chart refuses to render it on anything but a single-machine cluster: on a shared cluster its NodePort would open a port on every node. The installer turns it on after mapping `127.0.0.1:47910` on the host to the NodePort, so nothing beyond the machine can reach it, and leaves it off (with a warning, never a failed install) when that port is already taken. Set `TRACEBLOC_LOCAL_API=off` before running the installer to opt out. The listener answers only a request carrying a one-time ticket that tracebloc's servers confirm belongs to someone allowed to reach this client; it checks the `Host` header (DNS rebinding) and the page's `Origin` before doing anything, parses no request body before then, and signs every answer with a key only tracebloc's servers and the confirmed browser hold, so a program pretending to be the client on that port cannot answer convincingly. Separately, at the end of an interactive install the installer opens the dashboard at its normal address. It sends no credential and asks tracebloc's servers for nothing to do so. When no browser opens, or the install runs over ssh, where a browser on this machine would open on its screen rather than in front of you, it prints the address instead.
- **egress-gate** (Deployment) — the training pods' way to tracebloc. It checks each message and sends it on, logged in as the client.
- **auto-upgrade** (CronJob, on by default) — checks hourly for a newer signed chart and runs `helm upgrade` on this release. To re-apply the whole chart it holds full control of the release namespace and write access to the chart's cluster-scoped objects, which is enough to gain cluster-admin (§1.2).
- Supporting: ServiceAccount, RBAC Role/ClusterRole, PVCs, Secrets, optional NetworkPolicy, optional Namespace.

When the backend assigns an experiment to this edge, jobs-manager creates a Kubernetes `Job`. The resulting pod runs a training image (`tracebloc/client-<category>-<arch>`) that executes the uploaded user code.

The rest of this document covers how the chart and jobs-manager constrain that pod.

---

## 4. Defense layers

### 4.1 Credential isolation (G1)

Two components log in to the tracebloc backend as the client: the **jobs-manager** and the **egress gate**. Both read the client's ID and password from the release Secret.

What a training pod holds depends on its training engine:

- **Pinned engine that advertises `no-backend-token`** (the chart's default for `prod`): the pod holds no tracebloc credential. It sends everything through the egress gate.
- **Any other engine** (a floating one, which is the default outside `prod`, `images.training.pinned: false`, or images from a registry the pin does not name): the pod may still hold the client's long-lived backend token.

The MySQL credentials a training pod needs are minted per experiment and passed as environment variables.

The work to remove legacy `CLIENT_ID` / `CLIENT_PASSWORD` injection from training pods is in progress as a separate effort; see §8 for the residual risk until it lands.

#### 4.1.1 MySQL database identity model

The in-cluster MySQL (`mysql-client`, §3) holds two databases — `metadata` (pod tokens, Service Bus connection lookups, ingestion-run bookkeeping, per-experiment credential records) and `training_test_datasets` (the ingested dataset tables). Historically every component reached both through a single account, **`edgeuser`**, provisioned root-equivalent (`ALL PRIVILEGES ON *.* WITH GRANT OPTION`). A compromised component — or a training pod that reached MySQL — authenticating as `edgeuser` would hold the whole instance.

The target model is least-privilege, one identity per job, with `edgeuser` retired. The identities:

| Identity | Scope | Used by | Status |
|---|---|---|---|
| **`root`** | the whole instance | MySQL itself, and jobs-manager at startup to create the accounts below (`DB_BOOTSTRAP_USER`/`DB_BOOTSTRAP_PASSWORD`) | On wherever the root password is rotated: every new install, and an existing one once it rotates. `bootstrapAccount: true` gives jobs-manager the dedicated `tb_bootstrap` account instead; it is off by default |
| **per-experiment user** | `SELECT` on one experiment's physical table(s) only | training pods (injected via per-job Secret as `MYSQL_USER`/`MYSQL_PASSWORD`) | Shipped. On for `stg`/`prod` via `perExperimentDbCredsByEnv` — baked once staging and prod DROPped edgeuser |
| **`tb_credmgr`** | `CREATE USER` + `SELECT … WITH GRANT OPTION` on `training_test_datasets.*` — mints the per-experiment users, nothing else | jobs-manager | Shipped with `perExperimentDbCreds` |
| **`tb_meta`** | `ALL PRIVILEGES` on `metadata.*` only (no `*.*`, no `GRANT OPTION`) | jobs-manager + outbound gate metadata work | **Consumed** since S2. Always on, in every environment |
| **`tb_ingest`** | `ALL PRIVILEGES` on `training_test_datasets.*` only (no `*.*`, no `GRANT OPTION`) | jobs-manager dataset work + spawned ingestion Jobs | **Consumed** since S2. Always on, in every environment |
| **`edgeuser`** | `ALL PRIVILEGES ON *.*` — root-equivalent | **secure environments not yet upgraded to this chart only** — every secure environment on it authenticates the data plane as `tb_meta`/`tb_ingest` | Legacy. Where the root password is rotated, jobs-manager revokes its privileges and drops it at startup, by default (§8.10) |

The dedicated accounts are minted by jobs-manager at startup via runtime DDL (mirroring `ensure_tb_credmgr_account`), created `IDENTIFIED WITH mysql_native_password` so they survive the 5.7→8.4 datadir migration, each reset to exactly its one-database grant on every startup. Minting is **always on, in every environment**, and S2 shipped, so the consumers authenticate as the dedicated identities. The retired `serviceDbAccounts` and `serviceDbAccountsByEnv` values are accepted and ignored: a secure environment that stored `false` is migrated by its next upgrade, when jobs-manager mints both accounts at boot, and the upgrade's notes name the value it ignored.

> **One ingestor pin for every prod secure environment.** An ingestor built from the change that removed the `edgeuser` fallback, or later (first released as `v0.8.8`), **requires** `DB_USER`/`DB_PASSWORD`, which jobs-manager injects as `tb_ingest`. With the service accounts always on, every secure environment gets them, so none needs an ingestor from before that change, and the chart pins one prod ingestor: `images.ingestor.prodDigestServiceDb`, on the `channelTags.prod` line (`0.13`). The older `images.ingestor.prodDigest` pin, which held secure environments with the accounts off at `v0.8.2`, is gone with its acknowledged-drift hold; a stored `prodDigest` is ignored. The invariant is checked in CI by `client-runtime/tests/test_ingestor_env_contract.py` against the contract `data-ingestors` publishes as `runtime_env.v1.json`.
>
> **The pin is watched.** `tooling/check-digest-drift.sh` runs on a schedule and reports whenever a float stops resolving to the pinned digest — deliberately without asserting anything about `DB_USER`, because the next thing to move will not be `DB_USER`.
>
> **The prod pin moves by pull request once the build is re-verified.** When the `channelTags.prod` float names a newer patch on its line, the drift watch runs `tooling/verify-ingestor-release.sh` on it. That script checks, in order:
>
> - the float, the exact tag and the release's GitHub Release all name one digest;
> - that digest is an OCI index of exactly linux/amd64 and linux/arm64, whose version, revision and source labels agree on both platforms;
> - the revision is on the release branch, and the version tag points at it;
> - both platforms' SLSA provenance names one successful run of the release workflow, pushed by that protected tag at that revision;
> - `cosign verify` accepts the digest under the exact keyless signer identity of the release train's publish-path inventory, with GitHub's OIDC issuer.
>
> Only when every check passes does `tooling/ingestor-auto-pin.sh` open the pin PR. It moves the pin, its `VERIFIED` note and its `pinnedImageLabels` entry, and it runs the PR's required checks like any other. A read the verifier cannot make is a failed check. A failed check keeps the watch red, names the check in the run, and opens nothing; a person then re-verifies by hand with the same script, which needs `crane`, `cosign`, `gh` and `jq` and no Docker. A newer verified release closes the watch's older pin PR. It never follows the float onto a new line: moving `channelTags.prod` to a new line, and the pin with it, is a person's change.
>
> **Third-party pins move the same way, with fewer checks.** When the tag of an image that another organisation publishes, or of `images.mysqlClient`, names a new build, `tooling/image-auto-pin.sh` checks it and opens one pin PR for that image. It checks, in order:
>
> - the new digest has every platform that the pinned one has;
> - on linux/amd64 and linux/arm64, both builds start with the same entrypoint, command, user, working directory, ports and volumes;
> - `cosign verify` accepts the new digest under the publisher's exact identity, for the two images with a known signer: `mysql-client` and Sigstore's `cosign`.
>
> These checks do not say what changed inside the build, so the person who reviews the PR decides that. While the PR is open the watch is green. A failed check, a pin PR that a person closed, or a moved tag on any other tracebloc image keeps it red: those tags are written once, so none should move.

**Staged retirement:** **S1** mint `tb_meta` + `tb_ingest` (done) → **S2** switch jobs-manager, requests-proxy, and spawned ingestion Jobs off the hardcoded `edgeuser` constants onto the injected identities, and re-parent the `tb_credmgr` bootstrap → **S3** `REVOKE` `edgeuser` to nothing and `DROP USER`: jobs-manager does both at startup, once the root password is rotated and per-experiment credentials are on (§8.10). `edgeuser` must retain `CREATE USER` + `GRANT OPTION` until the bootstrap is re-parented, so the revoke is deliberately last.

### 4.2 Network egress control (G2)

**Mechanism:** Kubernetes `NetworkPolicy` selected on the `tracebloc.io/workload: training` label, which the jobs-manager attaches to every spawned training pod.

**Policy**, as the chart renders it by default for `prod`:

```yaml
spec:
  podSelector:
    matchLabels:
      tracebloc.io/workload: training
  policyTypes:
    - Ingress
    - Egress
  ingress: []    # deny all inbound
  egress:
    - to:   # DNS, to the restricted resolver only (restrictedDns)
        - podSelector:
            matchLabels:
              app: restricted-dns
      ports:
        - port: 5353
          protocol: UDP
        - port: 5353
          protocol: TCP
    - to:   # the in-cluster MySQL
        - podSelector:
            matchLabels:
              app: mysql-client
      ports:
        - port: 3306
          protocol: TCP
    - to:   # the egress gate, the pod's way to tracebloc
        - podSelector:
            matchLabels:
              app: egress-gate
      ports:
        - port: 8888
          protocol: TCP
```

Two settings add a rule: `networkPolicy.training.allowExternalHttps: true` opens external 443, and a training engine that may still hold the client's token (§4.1) also gets the egress gateway on 3128.

**What this blocks:**

- Pod-to-pod traffic (can't reach jobs-manager's pod IP)
- Every in-cluster service the policy does not name, the Kubernetes apiserver's service IP included
- All direct internet egress, on every port: 443 opens only with `allowExternalHttps: true`
- All incoming connections

**What this still allows:**

- DNS lookups to the chart's restricted resolver only, which answers cluster names and NXDOMAINs the rest (`restrictedDns.enabled`, on by default wherever the egress gateway routes trainings; see [DNS exfiltration](#dns-exfiltration-restricteddns) below). With it turned off, DNS lookups go to the cluster DNS — **and the cluster DNS forwards any name it does not own to the internet**, so a pod can leak data by encoding it into query names (`<chunk>.attacker.example`), with no TCP connection at all.
- In-cluster egress to MySQL (3306) and the outbound gate (8888, never its record port). Where the gate carries every message the training engine sends, a training pod holds no tracebloc credential and the gate is its one way to tracebloc. The egress gateway (3128) is reachable too only while the pinned training engine may still hold the client's token, and goes once the pinned engine advertises `no-backend-token`.
- Outbound HTTPS/443 to the public internet — **dropped by default as of 1.9.96 (`networkPolicy.training.allowExternalHttps: false`, deny-by-default).** Set `allowExternalHttps: true` to opt a fleet back out (see §8.2).

#### DNS exfiltration (`restrictedDns`)

A NetworkPolicy cannot filter DNS by name, and the cluster DNS is the cluster operator's. So the chart ships its own resolver instead of changing the cluster's: with `restrictedDns.enabled: true` it deploys a small CoreDNS (`restricted-dns-service`) that forwards only `restrictedDns.clusterDomain` (to the cluster DNS) plus any zones in `restrictedDns.allowlist`, and answers NXDOMAIN for every other name, reverse (PTR) lookups included — there is no catch-all forward. The training NetworkPolicy's DNS rule then targets that resolver instead of the cluster DNS, an ingestion-pod policy does the same, and jobs-manager spawns training and ingestion pods with `dnsPolicy: None` and a `dnsConfig` naming it (same search domains and `ndots:5` as the kubelet default). A pod that ignores its `resolv.conf` and queries the cluster DNS or a public resolver directly is dropped by the CNI.

This works because, with `egressProxy.routeWorkloads` on, these pods never resolve an external name themselves: they send `CONNECT host:443` to the egress gateway, which resolves it. The chart refuses to render `restrictedDns.enabled: true` with routing off and an empty allowlist.

It is **on by default** wherever it can work: the default, `restrictedDns.enabled: ""`, turns it on when the egress gateway routes trainings (`egressProxy.routeWorkloads`, on by default) or `restrictedDns.allowlist` names zones, so on every machine type the installer sets up. With routing off and no allowlist it stays off, since those pods resolve the backend themselves. On the macOS node the installer also keeps it on over any values file (§5.5). `true` forces it on; `false` turns it off and puts training and ingestion pods back on the cluster DNS, which reopens this channel. What it needs: a jobs-manager image with the `dnsConfig` support (the one the chart pins carries it; an older one of your own leaves pods on the cluster DNS, which the policy then blocks, so every run loses DNS); `clusterDomain` must be the cluster's real domain; and on a node-local DNS cache set `restrictedDns.upstream` to its IP. `networkPolicy.training.enforcementProbeHost` must stay an IP, since a training pod cannot resolve an external host. What stays open: ingestion pods keep all TCP egress, so DNS-over-TCP straight to an outside resolver is not blocked for them (they run tracebloc's own image, not uploaded code). Like every rule here, the policy half holds only where the CNI enforces egress policy.

**Enforcement prerequisite:** every bullet above is a *request* to the CNI, not a guarantee. It holds only on a CNI that enforces **egress** NetworkPolicy — Calico, Cilium, OpenShift OVN-Kubernetes, Azure CNI created with a network policy, or the **EKS VPC CNI managed add-on with `enableNetworkPolicy=true`**. See [§5.1](#enforcing-cnis) for the full list and the EKS caveat, and §6.2 for how to verify it on a given cluster. On a non-enforcing CNI the policy object exists and blocks nothing.

**Configuration:** `networkPolicy.training.enabled: true` (the default). Egress lockdown: `networkPolicy.training.allowExternalHttps` + `egressProxy.*` (see §8.2).

### 4.3 Kubernetes API access (G3)

Training pods set `automountServiceAccountToken: false` on the pod spec. No token is mounted at `/var/run/secrets/kubernetes.io/serviceaccount/token`. Training code cannot introspect or authenticate to the apiserver.

The guarantee is enforced in two places — the base `job.yaml` template inside the jobs-manager image and defensively again in the jobs-manager's `_prepare_job_config` — so the protection holds even if the template is edited.

### 4.4 Container runtime hardening (G4)

Every training pod has the following `securityContext` applied at admission time by the jobs-manager:

**Pod-level:**
```yaml
securityContext:
  runAsNonRoot: true
  seccompProfile: {type: RuntimeDefault}
```

**Container-level:**
```yaml
securityContext:
  allowPrivilegeEscalation: false
  capabilities: {drop: [ALL]}
  readOnlyRootFilesystem: true
```

`readOnlyRootFilesystem: true` is applied to every training pod, whatever its task type: every training image writes its runtime files under `EXPERIMENT_SCRATCH_PATH` and its framework caches under `$HOME`, so the root filesystem is locked down uniformly (§8.4 records the earlier per-category rollout).

The training pod also gets three `emptyDir` mounts to host framework caches and experiment outputs:

| Mount path | Why |
|---|---|
| `/home/appuser` | HuggingFace / Transformers / Torch caches (via `HOME`, `HF_HOME`, `TRANSFORMERS_CACHE` in the Dockerfile) |
| `/tmp` | matplotlib, numpy, and other framework scratch |
| `/data/scratch` | per-experiment working directory — weights, model files, intermediate state (training code reads `EXPERIMENT_SCRATCH_PATH=/data/scratch` and roots its writes there) |

All three mounts are `emptyDir` volumes **backed by node disk** — not tmpfs — and are destroyed with the pod. Each carries a `sizeLimit`; before that they were unbounded, which is how an ephemeral-storage eviction came to be reported to a user as "CPU Overload".

> Disk-backed is the **correct** choice and must stay that way. `medium: Memory` would charge every file written there against the pod's *memory* limit, so a resume checkpoint (RFC §X3 writes roughly 3× model size — ~3.6 GiB for BERT-large) would OOM the very run the checkpoint exists to save. This sentence previously read "tmpfs-backed", which was simply wrong about the code; if you are tempted to "fix" the code to match an older copy of this doc, don't.

### 4.5 Storage isolation (G5, G6)

**Read-only dataset mount.** The shared-volume PVC (`/data/shared`) holds dataset inputs shared across all experiments on the edge. Training pods mount it read-only:

```yaml
volumeMounts:
  - name: shared-volume
    mountPath: /data/shared
    readOnly: true
```

This prevents a malicious training pod from overwriting dataset files, planting backdoors in weight files used by other experiments, or writing executable content to shared storage.

**Writable logs PVC.** `/data/logs` is writable because training code legitimately writes per-experiment log files there. Nothing else in the threat model relies on this volume being read-only.

**Writable resume volume.** Durable pause/resume is on by default in every environment; `trainingResume.enabled: false` turns it off for one client. On, the chart creates the claim `training-resume-pvc` (or uses `trainingResume.existingClaim`), and each training pod mounts its own experiment's directory of that claim, writable, at `/data/resume/<experiment>`. A paused PyTorch training cycle keeps its model weights and optimizer state there, so they outlive the pod: the jobs-manager removes the directory when the experiment is stopped, and deletes a pause that is neither resumed nor stopped within 7 days. Two cases keep it longer, never past 38 days after the pause: a pause made by a monthly limit is kept until 7 days after the month starts again, and a machine that cannot get an answer from tracebloc keeps it until it gets one. Models on other frameworks are not checkpointed and restart the cycle on resume.

**Writable artifact cache.** Off by default; `artifactCache.enabled: true` turns it on for one secure environment. On, the chart creates the claim `artifact-cache-pvc` (or uses `artifactCache.existingClaim`), and each training pod mounts only its own experiment's directory of that claim, writable, at `/data/artifact-cache/<experiment>`. The model files, tokenizers and weights delivered to a training cycle are kept there, so the next cycle of the same experiment does not need them delivered again, and an unchanged file adds no Model Delivery. Like the resume volume, this keeps model files past the pod, but only while the experiment runs: the jobs-manager removes the directory whenever the experiment is stopped, paused or completed.

**Read-side isolation.** Training pods can read files under `/data/shared/<table_name>/` for the dataset they were assigned. Dataset sharing across experiments is by design — multiple experiments on the same dataset read from the same location for efficiency. The tracebloc backend controls which dataset a data scientist is authorized to see; the client-side enforcement is access (the experiment assignment itself), not on-disk separation.

### 4.6 Cross-tenant forgeability (G7)

**Still in progress.** Today the Azure Service Bus connection strings training pods use for `experiments_queue` and `flops_queue` are global settings shared across every edge in a tracebloc environment, not per-edge. A compromised training pod can extract them and post forged messages that the backend will attribute to any edge.

The planned fix is a backend-side endpoint that mints short-TTL, send-only, entity-scoped SAS tokens per experiment. Training pods receive only a scoped token that can be revoked centrally. See §8.1.

### 4.7 Admission-time tripwire (defense in depth)

Kubernetes Pod Security Admission labels the namespace so every new pod is evaluated against the `restricted` profile:

```yaml
pod-security.kubernetes.io/warn:  restricted
pod-security.kubernetes.io/audit: restricted
```

`warn` surfaces violations in `kubectl` output; `audit` writes them to the cluster audit log. These are **visibility**, not enforcement — a tripwire against accidental regressions in pod specs.

These labels, and `enforce: restricted` with them, are set only when the chart creates the namespace: `namespace.create: true`, which is **off by default**. A default install puts no Pod Security label on the release namespace, so add them yourself (§6.3). On bare metal, leave `enforce` off (§6.6, §8.5).

### 4.8 Installer supply-chain integrity (G8)

**Threat.** The `curl | bash` bootstrap (`scripts/install.sh`) is the most
privileged code in the product: the sub-scripts it fetches mint the machine
credential, write it to disk, and run Helm as a cluster admin. If the bytes that
reach the box can be altered — by moving a mutable branch ref or by an on-path
attacker — none of the in-cluster defenses above matter, because the attacker
runs first, as root.

**Mechanism:**

- **Pinned ref.** The bootstrap fetches every sub-script from one release **tag**,
  never a mutable branch. A tag and its release assets can still be replaced by
  whoever can edit the release, so the trust rests on the signed manifest below, not
  on the tag. A branch / non-`vX.Y.Z` ref is refused unless an operator sets
  `TRACEBLOC_ALLOW_UNVERIFIED=1` (a loud, developer-only escape hatch).
- **Signed manifest.** Each sub-script's sha256 is checked against a
  `manifest.sha256` published on the release. A tampered sub-script, or one
  missing from the manifest, **aborts the install before any privileged step**.
- **Authenticated + fail-closed.** The manifest is verified with a **cosign
  keyless signature** (same Sigstore chain as the CLI binary), whose certificate must
  name the tag being installed, so an older signed release cannot be served as a newer
  one. If cosign is absent the bootstrap bootstraps a pinned, checksum-verified cosign;
  if it can neither find nor bootstrap cosign it **fails closed** rather than degrading
  to a same-channel checksum.
- **The chart too.** The installer and the hourly auto-upgrade check the client chart's
  own signature, then that its `Chart.yaml` gives the name and version asked for.
- **What is still not checked.** The Helm index is unsigned, so one that hides a newer
  release goes unnoticed, and the one-line installers do not check the bootstrap's own
  signature before they run it ([SUPPLY_CHAIN.md §2a](SUPPLY_CHAIN.md#2a-the-bootstraps-are-signed-too)).

**Where implemented:** `scripts/install.sh` (verification), `tooling/gen-manifest.sh`
(manifest generation), `.github/workflows/release-helm-chart.yaml`
(`sign-installer-manifest` job: generate + sign + stamp + attach), and the CLI's
own installer for the leaf binary (`tracebloc/cli` `scripts/install.sh`, made
mandatory under the same ticket). Full model + release-pipeline + key-management
follow-ups: [docs/SUPPLY_CHAIN.md](SUPPLY_CHAIN.md).

---

## 5. Per-platform caveats

NetworkPolicy and Pod Security Admission behave differently depending on the customer's Kubernetes distribution and CNI.

### 5.1 NetworkPolicy enforcement

| Platform | Default CNI | Enforces NetworkPolicy? | Operator action |
|---|---|---|---|
| **AKS** | Azure CNI | Only with `--network-policy azure` or Calico add-on **enabled at cluster-create time** | Create the cluster with one of these options |
| **EKS** | AWS VPC CNI | **Not by default.** VPC CNI enforces only as the **managed add-on with `enableNetworkPolicy=true`** (v1.14+). A self-managed VPC CNI DaemonSet does **not** — the flag alone is insufficient without the control-plane PolicyEndpoint controller the managed add-on installs | Set `enableNetworkPolicy=true` on the `vpc-cni` managed add-on, or install Calico / Cilium; or leave `networkPolicy.training.enabled: false` and accept the residual risk |
| **Bare-metal** | depends on install | Calico / Cilium / kube-router: yes. Flannel alone: no | If Flannel-only, install a NetworkPolicy engine or disable the toggle |
| **OpenShift** | OVN-Kubernetes | Yes (default) | No action — selector defaults differ, see below |

**OpenShift DNS selector:** The CoreDNS selector must be overridden in your values:

```yaml
networkPolicy:
  training:
    dnsNamespace: openshift-dns
    dnsSelector:
      dns.operator.openshift.io/daemonset-dns: default
    clusterCidrs:
      - "10.128.0.0/14"   # OpenShift default pod CIDR
      - "172.30.0.0/16"   # OpenShift default service CIDR
```

<a id="enforcing-cnis"></a>**Which CNIs enforce *egress* NetworkPolicy** — the concrete list the §4.2 and §8.2 layers require:

- **Calico** (any distribution, including the EKS add-on)
- **Cilium**
- **OpenShift OVN-Kubernetes** (default on OCP)
- **Azure CNI** with `--network-policy azure` or `calico`, set **at cluster-create time**
- **AWS VPC CNI** — **only** as the **managed EKS add-on with `enableNetworkPolicy=true`** (v1.14+). The bare DaemonSet env flag on a self-managed VPC CNI install is **not** enough: enforcement needs the control-plane PolicyEndpoint controller that the managed add-on brings. In the add-on's default `standard` mode a brand-new pod is allowed all traffic until its per-pod policy is programmed (a few-second reconcile) — real training pods start far slower than that window, and the `egress-enforcement` seal check retries across it.
- **k3s / kube-router, Antrea, Weave** — enforce, but verify per §6.2 rather than assuming.

Anything else — notably **Flannel alone** and a **self-managed AWS VPC CNI** — does not enforce.

**Silent-no-enforcement risk:** If `networkPolicy.training.enabled: true` on a cluster whose CNI does not enforce, the policy is created but ignored. Customers must verify their CNI enforces NetworkPolicy before relying on this layer. The chart's default is `enabled: true` on every platform, EKS included. Where your CNI does not enforce, either fix it or set `enabled: false`, so that nobody reads the policy as protection.

> Verified 2026-06 on the dev cluster (then EKS **self-managed** VPC CNI, NetworkPolicy disabled): a DNS-only egress NetworkPolicy did **not** block `https://example.com` — the probe returned `200`. On such a fleet, flipping `allowExternalHttps=false` is **cosmetic**: the rule renders and nothing enforces it.
>
> **Updated 2026-08 — both tracebloc EKS fleets now enforce.** The dev cluster and the shared staging + prod cluster have since moved to the **managed** `vpc-cni` add-on with `enableNetworkPolicy=true` (verified via `aws eks describe-addon --cluster-name <c> --addon-name vpc-cni --query addon.configurationValues` → `{"enableNetworkPolicy":"true"}`). Egress NetworkPolicy is now **enforced** on both — the "cosmetic" caveat above applied to the older self-managed CNI, not to the current state. (Standard-mode reconcile window still applies; the `egress-enforcement` seal check retries across it.)
>
> **Updated 2026-11 — the dev fleet is retired.** Its cluster has been deleted, so the shared staging + prod cluster is the one tracebloc EKS fleet cluster left.

### 5.2 Pod Security Admission

PSA is built into every Kubernetes version the chart supports: the chart refuses to install on anything older than 1.32. It acts only on a namespace that carries the labels (§6.3).

### 5.3 `runAsUser` and OpenShift arbitrary UIDs

The chart does **not** set `runAsUser` on training pods. Training images declare `USER 1001` in their Dockerfiles, and OpenShift's SCC assigns arbitrary UIDs at admission time. Both strategies work because the image's filesystem is group-`0`-writable (`chgrp -R 0 /app && chmod -R g=u /app`) per the Dockerfile pattern.

### 5.4 Bare-metal hostPath

When `hostPath.enabled: true`, the PVCs backing `/data/shared`, `/data/logs`, and MySQL data are rooted at `/tracebloc/<release>/*` on the node filesystem. Training pods still mount those volumes through the PVC abstraction — the read-only enforcement applies. Operators should be aware that compromising the node directly (outside of tracebloc's threat model) gives filesystem-level access to the same data.

**Network-mounted datasets.** MySQL/InnoDB must stay on a local disk — file-locking and `O_DIRECT` over NFS are unsafe — so the installer preflight fails fast when `TRACEBLOC_HOST_DATA_DIR` is on a network filesystem (override: `TRACEBLOC_ALLOW_NETWORK_FS=1`). Large datasets may instead live on a customer network (NFS) mount via `TRACEBLOC_HOST_DATASET_DIR`: only the dataset PV base path (`hostPath.datasetPath`, mounted at `/data/shared`) is relocated there, while mysql + logs stay on the local `/tracebloc` tree. Under NFS `root_squash` a non-admin researcher has access only as their own uid and cannot grant the fixed uid `999` access, so the installer passes the host user's uid/gid to jobs-manager, which runs spawned **ingestion** pods as that uid — dataset writes then land as the user who owns the export, with no chown and no root mapping. Training pods still mount `/data/shared` read-only and keep their arbitrary-UID posture (§5.3); only the ingestion writer is pinned to the host uid.

### 5.5 The macOS node (Apple `container`)

On a Mac (Apple silicon, macOS 26 or later) the installer runs k3s as one Linux VM on Apple's `container` runtime, the macOS node. The training-pod defenses above apply inside it unchanged. What differs is the network around the node, and the values the installer sets for it.

#### The cluster

**Other VMs on the same Mac share the node's network.** Every VM the runtime starts sits on one virtual network (by default `192.168.64.0/24`, with this Mac as its gateway), and inside the node k3s listens on every address: the kubelet (`10250`), the API (`6443`) and every NodePort. Without a filter, any other VM on the Mac (a developer's container, another tool's VM) could reach all three. The node closes this itself:

- **A packet filter inside the node.** The node's entrypoint sets it on every start, before k3s runs: a chain, `TRACEBLOC-WALL`, in the `mangle` table of both IP families, which every packet arriving on the node's interface passes before kube-proxy's NodePort rules can see it. The chain lets back replies to the node's own connections (image pulls, DNS, the egress gateway's traffic), lets this Mac reach the API port and, when the node publishes it, the local API's NodePort over IPv4, and drops everything else, IPv6 neighbour discovery included. The VM's address changes on every start, so the filter does not name it: it names this Mac by the gateway of the node's default route, read at each start. A node with no default route within 30 seconds, or a rule the kernel refuses, stops before k3s starts, so a node that cannot set its filter never serves.
- **The API and the local API on this Mac's loopback only.** The runtime publishes the node's API on `127.0.0.1:6443` and the local API on `127.0.0.1:47910` (below), and those forwards are the only paths the filter lets in. The kubelet and every other NodePort are reachable from nowhere outside the node.
- **Read back on every install.** After the node is Ready, the installer reads the filter back from both families and stops if PREROUTING's first rule is not the jump to the chain or the chain does not end in `DROP` ("the node's packet filter is not set"), and, when the node publishes the local API, if no rule lets one address to its NodePort. A table it cannot read back stops the install too; it is never taken as walled. A node the login item starts again after a reboot or a crash sets the filter in the same entrypoint; the read-back runs on every install and re-run of the installer.
- **Proven from a second VM.** The live suite (`scripts/tests/mac-container-live.sh`, check 27) runs a probe VM on the same Mac against a pod behind the local API's NodePort. As the node is first started, after a restart and after a recreate on its volume, the kubelet, the NodePort and the API give that VM no answer over IPv4 or IPv6, while this Mac's API answers. With the filter's jump taken out of the live node, the same probe reaches the kubelet and the NodePort, so the timeouts are the filter's and not a probe that cannot reach the node.
- **And from this Mac.** In each of those stages, check 29 asks `127.0.0.1:47910` from this Mac, as the dashboard does, and gets the pod behind the NodePort the second VM could not reach. With the filter's rule for that NodePort taken out of the live node, this Mac gets no answer, so that rule, and no other, lets this Mac in.

**One NodePort, to this Mac alone: the local API.** The macOS node publishes `127.0.0.1:47910` on this Mac to the local API's NodePort (`localApi.nodePort`, `30910`) with the runtime's own publish, and its filter lets this Mac alone to it. The chart then renders the local API (`localApi.enabled=true`, `localApi.singleMachine=true`) from the installer's mapping, not from the Mac's values profile. With `TRACEBLOC_LOCAL_API=off`, or with `47910` already taken on this Mac, the node publishes nothing, its filter has no rule for the port, and the chart renders no NodePort: a warning, never a failed install. No other VM on the Mac reaches the NodePort, since the filter drops its packets before kube-proxy sees them.

**Restricted DNS is on.** The macOS node's values profile sets `restrictedDns.enabled=true` ([DNS exfiltration](#dns-exfiltration-restricteddns)). The installer passes the profile as the last `--set` of every Helm call it makes on the macOS node (a fresh install, a dev-mode install with a caller's own values file, and the reconcile of an existing release), so it outranks the values file and any stored value. Helm stores it with the release, so an upgrade that reuses the release's values keeps it. Every other platform has it from the chart's default, which its own values can turn off.

#### The job data

**On this Mac, private to you.** A new macOS node keeps its release's datasets, logs and resume points in one folder on this Mac, `~/.tracebloc/job-data` (in the data folder, `TRACEBLOC_HOST_DATA_DIR`), and mounts it at the same path. The chart's static volumes put each in `<folder>/<release>/{data,logs,resume}`. MySQL and k3s stay on the node's own volume.

- **Mode 0700, the user's own.** The installer makes the folder as the user at mode `0700` and sets it back to `0700` on every run. Apple's file sharing enforces no modes inside the VM, and files written in the node land on this Mac as the user, so the folder's mode is what keeps the Mac's other users out. It is never made world-writable.
- **Never adopted.** A symbolic link, a file, or a folder another user owns at that path stops the install: the installer refuses it rather than change it, and says to point `TRACEBLOC_HOST_DATA_DIR` at a folder of the user's own.
- **Mounted, or stopped.** Once the release is read, the installer checks that the node mounts the folder its volumes name, and stops if not, so job data never lands inside the VM by mistake.
- **Removed with the install.** `tracebloc delete` removes the folder after the node and before Apple's runtime, as the user, unless `--keep-data` keeps it. It removes only a folder the installer could have made: an absolute path named `job-data`, a folder and not a link, the user's own.

A Mac installed before this layout keeps its job data in the node's volume until it is reinstalled.

#### The runner: GPU training on the Mac

A Mac whose GPU meets [PREREQUISITES.md § The Mac's GPU](PREREQUISITES.md#the-macs-gpu) also trains on it. The tracebloc runner, part of the tracebloc CLI, joins the cluster from the Mac and starts each GPU training as a process on the Mac itself, outside the VM. The pod-level defenses above therefore do not wrap a GPU training. The runner puts its own walls around the same untrusted code, and gives it no more reach than a training pod has. Every wall is measured from inside the sandbox, with the same probe succeeding outside it, so that a refusal is the sandbox's and not a probe that fails anyway.

- **A sandbox per training, applied before its code loads.** The runner renders one macOS Seatbelt profile per training from a single tested template, and the training's own process applies it to itself before any contributor code loads. A training whose sandbox does not apply stops. The profile denies everything it does not list: the training reads the GPU engine, its own code, its one dataset and macOS's own libraries, writes only its own folder and its writable mounts, and reaches no other file, the keychain, the clipboard, the window server or another process. It cannot start another process or program, listen or bind.
- **The network a training pod has.** For each training the runner opens three forwards from random loopback ports to MySQL, the outbound gate and the egress gateway inside the VM, and closes them when the training ends. Those three ports are its whole network: the same three places a training pod's NetworkPolicy allows, so the egress gateway's allowlist applies on the Mac too. It has no DNS, no UDP and no internet.
- **Its own credentials and nothing else.** A training gets its per-experiment MySQL user and its job token, which the runner reads from the cluster. The runner's cluster credentials, its kubeconfig and the Mac user's environment stay outside: the training's environment is cleared, the runner keeps no secret in its own command line or environment, and each training leads a session of its own, so the kernel refuses it the arguments and environment of its parent and of every other process.
- **The shape of a training pod.** Before it starts a training, the runner checks the pod against the shape jobs-manager produces: the training label, the known volumes, the dataset path, and no privileged fields. Anything else is refused and the pod marked Failed. Inside the VM, Pod Security and NetworkPolicy do this; on the Mac, the runner does.
- **A verified engine.** The GPU engine is a Python build tracebloc publishes with each engine release, pinned by digest. The runner checks its digest and its Sigstore cosign signature before unpacking it, refuses any file that carries macOS's quarantine flag and fetches it again instead, and checks the engine before every training. The training cannot write it.
- **An up-to-date macOS.** The runner takes GPU trainings only on the current update of the Mac's macOS version, read from Apple's public release list with no dialog and nothing executed. It fails closed: when it cannot tell, the GPU stays off.

**Hard limits, on by default.** They protect the Mac's session and its kernel. Full load does not damage the chip, which throttles itself; what can fail is the running system.

| What | Limit | Enforced by |
|---|---|---|
| Memory, GPU memory included | half the Mac's memory at most, always leaving the VM and 8 GB for macOS and the user | a kernel memory limit the runner sets when it starts the training, which the training cannot raise, and a check every second that also ends it at critical memory pressure, or when swap grows by 2 GB within a minute |
| PyTorch's MPS memory cap | 1.5 GB below the memory limit; any value the training brings is removed | the training itself. Not a security control: it turns most overruns into a clean out-of-memory error, and the kernel limit is the wall |
| GPU | one GPU training at a time by default; `tracebloc resources set --gpu-jobs` lets more share it, splitting the memory limit | the runner |
| CPU | about 30 % of normal speed | a background QoS clamp set at start, which the training cannot lift |
| Heat | no new training starts at macOS's "fair" thermal state; paused at "serious", ended at "critical" | the runner, which reads the thermal state every 5 seconds |
| Power | starts only on mains power, never in Low Power Mode; paused on battery, ended after 30 minutes on battery or below 30 % | the runner |
| Time | 24 hours at most; ended after 10 minutes without training progress | the runner, from the engine's progress signal |
| A training that will not stop | up to 5 minutes to disappear; then the Mac takes no GPU trainings and suggests a restart | the runner, which holds the next GPU training until the stuck one has gone |

**Known limit: a GPU training can list the Mac's process ids.** macOS's `proc_listallpids` succeeds inside the sandbox. The call names no other process, so no Seatbelt rule covers it. The training learns how many processes are running and their numeric ids, and nothing more: every call that would name one of those processes, read it or reach it is denied, and the sandbox's probes report on every training whether this limit is still open. Accepted for the first release; it is revisited if a macOS release lets a profile deny the call, or if a process id alone ever becomes enough to reach a process.

---

### 5.6 The k3s host: Secrets on disk

On Linux, and in the WSL distro on Windows, the installer sets up k3s on the machine itself. k3s keeps every Kubernetes Secret, the client's credentials among them, in its datastore under `/var/lib/rancher/k3s/server`, readable by root only.

- **A new install encrypts them.** The installer turns on k3s's [secrets encryption](https://docs.k3s.io/security/secrets-encryption) before k3s first starts, with `/etc/rancher/k3s/config.yaml.d/tracebloc-secrets-encryption.yaml`. Keep that file: without it k3s cannot read its own Secrets. Re-running the installer leaves it as it is.
- **An existing install stays as it is.** An install set up before this keeps its Secrets in plain text in the datastore, and re-running the installer does not change that. Anyone who gets a copy of the disk, a VM image or a backup of `/var/lib/rancher/k3s` can read them. To encrypt them, reinstall, or encrypt the disk.
- **What it does not cover.** The key is on the same disk, in `/var/lib/rancher/k3s/server/cred/encryption-config.json`. Encryption protects a copy of the datastore alone. It does not protect against root on the machine, or a copy of the whole disk: use disk encryption (LUKS, BitLocker) for that, and treat a backup that holds the `cred` folder as a secret.
- **The macOS node** (§5.5) does not turn it on. Its datastore is in the node's volume in the user's home folder, which FileVault encrypts when it is on.

Check it with `sudo k3s secrets-encrypt status`.

**Not confirmed: flannel's UDP port.** The installer's firewall closes TCP `6443` and `10250` to other machines. It does not close UDP `8472`, which flannel uses between nodes. Whether another machine on the same network can send packets to pods through it has not been tested. On a network you do not trust, block inbound UDP `8472` on the machine: tracebloc runs one node and needs it from nowhere else.

### 5.7 Windows: the WSL distro

On Windows the installer runs k3s in its own WSL distro, `tracebloc`. WSL is not a security boundary between the distro and the Windows user who runs it, and two of its defaults stay on:

- **Windows interop and drive mounts.** Root in the distro can start Windows programs and can read and write the Windows drives under `/mnt`, with the rights of the Windows user who installed tracebloc. The installer uses interop to read the machine's details. Code that escapes a training pod to the node therefore reaches that user's files, so the training-pod defenses in §4 are what stands between the two. Install with a Windows account that is not an administrator and holds nothing else of value, where that matters.
- **The machine's trusted root certificates.** The installer copies every root certificate that Windows trusts, the machine's and the user's, into the distro, so that image pulls work behind a proxy that inspects TLS. That includes any root added for local development. Whoever holds the key of such a root can impersonate the registries k3s pulls from. Remove roots you do not need from the Windows certificate stores before installing.

---

## 6. What operators must do themselves

The chart ships safe defaults, but a few things require operator attention at install or operationally.

### 6.1 Rotate secrets before trusting the install

If `clientId` / `clientPassword` are leaked after install (published to a dashboard, shared in a ticket, committed to a private config repo), rotate them on the tracebloc console and re-apply the Secret:

```bash
kubectl -n <ns> create secret generic <release>-secrets \
  --from-literal=TRACEBLOC_CLIENT_ID=<new-id> \
  --from-literal=TRACEBLOC_CLIENT_PASSWORD=<new-password> \
  --dry-run=client -o yaml | kubectl apply -f -

kubectl -n <ns> rollout restart deployment/<release>-jobs-manager
```

The Secret carries each credential under its `TRACEBLOC_CLIENT_ID` / `TRACEBLOC_CLIENT_PASSWORD` key, which the pods read; the chart no longer writes the legacy `CLIENT_ID` / `CLIENT_PASSWORD` keys, and an upgrade removes them. Set the `TRACEBLOC_*` keys. A rotation that sets only `CLIENT_*` keys changes nothing the pods see, and the chart ignores them while the `TRACEBLOC_*` keys exist. The installers and the tracebloc CLI (0.10.63 and later) read the `TRACEBLOC_*` key to identify the installed client.

Rotating replaces the credential; it does **not** remove the copies already stored in the release's retained revisions. If this install passes `clientId`/`clientPassword` as values, see §6.7 for how to stop it doing that.

### 6.2 Verify CNI enforces NetworkPolicy

Before trusting §4.2, verify the cluster's CNI actually enforces. Create a test pod with the training label and confirm it reaches MySQL and nothing outside. This is for the default policy; with `allowExternalHttps: true`, `8.8.8.8:443` is open.

```bash
# The pod cannot use the cluster DNS, so take MySQL's address first:
kubectl -n <ns> get svc mysql-client -o jsonpath='{.spec.clusterIP}{"\n"}'

kubectl -n <ns> run np-test --rm -it \
  --labels="tracebloc.io/workload=training" \
  --image=nicolaka/netshoot -- bash

# Inside the pod:
timeout 5 bash -c ': < /dev/tcp/<mysql-ip>/3306' && echo OK   || echo FAIL  # expect OK: MySQL is reachable
timeout 5 bash -c ': < /dev/tcp/8.8.8.8/443'     && echo FAIL || echo OK    # expect OK: the internet is blocked
timeout 5 bash -c ': < /dev/tcp/8.8.8.8/80'      && echo FAIL || echo OK    # expect OK: the internet is blocked
```

If an `8.8.8.8` line prints FAIL, the CNI is not enforcing: investigate before relying on §4.2. On a CNI that programs a new pod's policy after a delay, wait 15 seconds in the pod first. If only the MySQL line prints FAIL, training pods cannot load their dataset.

<a id="egress-preflight-probe"></a>**Egress pre-flight probe (required gate before the §8.2 lockdown).** The check above needs an installed release that is already locked down. This one proves the CNI can **block** egress before you rely on the lockdown. Run this in a throwaway namespace on **every fleet** before flipping `allowExternalHttps=false`:

```bash
NS=np-preflight
kubectl create namespace "$NS"

# A DNS-only egress policy over everything in the namespace.
kubectl -n "$NS" apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: dns-only-egress
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - ports:
        - {port: 53, protocol: UDP}
        - {port: 53, protocol: TCP}
EOF

# Give the CNI a moment to program the per-pod policy (AWS VPC CNI in its
# default "standard" mode allows a new pod all traffic until it reconciles),
# then probe. -k so a cert error is not misread as a block.
kubectl -n "$NS" run probe --rm -i --restart=Never   --image=curlimages/curl:8.20.0 --   sh -c 'sleep 15; curl --noproxy "*" -k -sS -m 5 -o /dev/null -w "http=%{http_code} connects=%{num_connects}\n" https://1.1.1.1; echo "exit=$?"'

kubectl delete namespace "$NS"
```

**It MUST fail to connect** (`exit=7` connection refused, or `exit=28` timeout with `connects=0`). If it prints an HTTP code such as `http=200`, a TLS-layer error, or `connects=1` (even with `exit=28`), the TCP connect succeeded and **the CNI is not enforcing egress**: fix the CNI first (§5.1), because flipping the lockdown on this fleet would be cosmetic.

Note the failure modes this probe shares with the `egress-enforcement` seal check: `exit=6` is a DNS failure (**inconclusive**, not a pass), and a connection refused against a host that simply *has nothing listening on :443* is a **false pass** — see §8.2.

### 6.3 Apply PSA labels on existing namespaces

The chart only creates a `Namespace` resource when `namespace.create: true` is explicitly set, and only on greenfield installs. If the namespace was pre-created by `kubectl create namespace` or `helm install --create-namespace`, apply the labels yourself:

```bash
# CSI-backed deployments (EKS/AKS/OC): enforce is safe.
kubectl label namespace <ns> \
  pod-security.kubernetes.io/warn=restricted \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/enforce=restricted

# Bare-metal (hostPath): skip enforce -- the privileged init-mysql-data
# chown container required on hostPath (kubernetes/kubernetes#138411)
# would be rejected. warn+audit still give visibility.
kubectl label namespace <ns> \
  pod-security.kubernetes.io/warn=restricted \
  pod-security.kubernetes.io/audit=restricted
```

### 6.4 Monitor audit log + kubectl warnings

If PSA is active, watch for audit events and kubectl warnings indicating a pod spec has regressed out of the restricted profile. These are signals that something has drifted — investigate promptly.

### 6.5 Pin or trust the chart version

Chart versions bundle specific Dockerfile + jobs-manager builds. Mixing an old chart with new images or vice-versa may leave hardening gaps. Prefer `helm install` from a pinned chart version and coordinate upgrades.

### 6.6 `enforce: restricted` on bare-metal

`namespace.podSecurity.enforce` defaults to `restricted`, and applies only with `namespace.create: true` (off by default; §6.3 labels an existing namespace). Bare-metal installs (`hostPath.enabled: true`) cannot use enforce because the privileged `init-mysql-data` container — required because kubelet does not apply `fsGroup` to hostPath volumes ([kubernetes/kubernetes#138411](https://github.com/kubernetes/kubernetes/issues/138411)) — would be rejected. With `namespace.create: true` on bare metal, set `namespace.podSecurity.enforce: ""`. `warn` and `audit` remain on so violations are still logged.

Node-level agents (`tracebloc-resource-monitor` DaemonSet) run in a separate namespace (`tracebloc-node-agents`) at `enforce: privileged` — they legitimately need hostPath access to `/proc` / `/sys` / cgroups, **and to the filesystems the client stores on** (`resourceMonitor.hostStoragePath`, default `/`, plus the relocated dataset tree where there is one — see below). The release namespace stays clean.

Those last mounts are a different kind from the other two and are called out separately for that reason: `/proc` and `/sys` are kernel metric interfaces, while these are the node's real filesystems. They back the cockpit's Storage meter, which reports the whole storage available to the client rather than the dataset PVC. The posture is **read-only**, non-root (the pod sets `runAsNonRoot: true`, with `allowPrivilegeEscalation: false` and `capabilities.drop: [ALL]` on the container; on OpenShift the SCC additionally enforces `MustRunAsNonRoot`, but `openshift.scc.enabled` defaults to `false`, so on AKS/EKS/k3s/bare-metal the pod's own context is what holds), and the agent only ever calls `statvfs` on each mount root — it reads free/total block counts and never opens, lists, or transmits file contents. `statvfs` has no narrower primitive; measuring a filesystem requires a path on it.

Operators who would rather not expose `/` can point `resourceMonitor.hostStoragePath` at a narrower mount, at the cost of the meter describing that volume instead of the node. Setting it to a path that is not a mountpoint reports the filesystem containing it, not the subtree.

**If you narrow it, the path must exist on every node.** The mount is `type: Directory`, which requires the path to be present already, and the DaemonSet runs with `tolerations: [{operator: Exists}]` — so it schedules onto *every* node, control-plane included. Point it at a mount only the workers have and those pods sit in `ContainerCreating` indefinitely. There is no liveness or readiness probe here, so that shows up as a node quietly ceasing to report rather than as a crash loop with a restart count.

**Datasets on network storage (`TRACEBLOC_HOST_DATASET_DIR`) are measured too.** That installer flag bind-mounts the customer's dataset volume at `/tracebloc-data` and points the dataset PV there, deliberately keeping datasets off the local disk (§5.4) — and datasets are the bytes that grow without anyone deciding to grow them. A single measured path cannot describe such a client: `/` misses the datasets, and the dataset mount misses mysql, logs and experiment scratch. So the chart measures **both**. Whenever `hostPath.datasetPath` names something other than the local default, the DaemonSet gains a second read-only mount of that path at `/host/dataset` and passes it to the collector as `TRACEBLOC_HOST_DATASET_PATH`; the collector sums the two after de-duplicating by backing device, so a dataset tree that shares a disk with the root mount is counted once rather than doubling the reported capacity. It needs no operator action: the installer already sets `hostPath.datasetPath` when `HOST_DATASET_DIR` is given.

Two consequences worth knowing. The second mount widens what the agent can `statvfs` to the dataset volume — the same read-only, free/total-block-counts-only posture as the root mount, and no file contents either way. And **the same every-node rule applies**: it is `type: Directory`, deliberately not `DirectoryOrCreate`, because conjuring a missing dataset directory would hand the meter an empty folder on the root disk and report it, confidently, as the dataset volume. The installer binds that volume on every node, so the flow that sets the key satisfies this; a hand-written `hostPath.datasetPath` pointing at a path only some nodes have parks resource-monitor in `ContainerCreating` there, exactly as narrowing `hostStoragePath` does. Finally, a path the agent cannot read drops that node from **both** figures rather than contributing a zero — a partial sum would be the original defect one level down, a healthy-looking percentage of the wrong disk. The per-category breakdown (datasets vs. experiments vs. database as separate figures) is tracked separately as; this is capacity and consumption for the client as a whole.

### 6.7 Move an existing install off values-stored credentials

`clientId` and `clientPassword` used to be `required` with no fallback, so they had to be supplied as values on **every install and every upgrade** — which means they were necessarily written into the Helm release's user-supplied values, in cleartext, in **every retained revision**. Anyone with `get secret` in the namespace could read them, and a single `helm get values` — which reads like a harmless configuration query — prints them in full.

The chart now resolves both three ways (values → the live Secret → hard failure; see the notes on `clientId` in `values.yaml`), so a credential need never enter release values. **That capability does nothing on its own: an install that already passes them keeps writing them.** This is the migration.

**1. Put the credentials in the Secret, if they are not already there.** On an install that has been running, they are — the chart wrote them. Confirm rather than assume:

```bash
kubectl -n <ns> get secret <release>-secrets \
  -o jsonpath='{.data.TRACEBLOC_CLIENT_ID}' | base64 -d
```

(`TRACEBLOC_CLIENT_ID` is the key the pods read, and the one the chart resolves first. A Secret that has only the legacy `CLIENT_ID` is refused by `helm upgrade`: reinstall that environment, or add both `TRACEBLOC_` keys to the Secret by hand (`client/MIGRATION.md`, "Upgrading to 1.9.218").)

Empty output means tier 2 has nothing to resolve from, and dropping the values would make the next upgrade **fail** rather than degrade. Create them first, using the labelled/annotated form in `values.yaml` so Helm adopts the Secret instead of colliding with it.

**2. Upgrade without the two values.** Do not pass `--reuse-values`: that would carry the old cleartext forward into the new revision, which is the thing being removed.

```bash
helm upgrade <release> tracebloc/client -n <ns> \
  -f your-values.yaml        # with clientId/clientPassword REMOVED
```

> On a fleet that has been running, this upgrade can abort with a server-side apply conflict (`conflict with "kubectl-patch" …`) if a field the chart renders was taken over out-of-band. The abort is **not** atomic — Helm stops at the first conflict and leaves whatever it already applied in place, so a failed run can still have removed the two values. See [MIGRATIONS.md § server-side apply conflict](MIGRATIONS.md#helm-upgrade-aborts-with-a-server-side-apply-conflict) for the cause and the `--server-side=true --force-conflicts` recovery.

**3. Verify the new revision is clean.** This is the check that matters, and it is one command:

```bash
helm get values <release> -n <ns> | grep -E 'clientId|clientPassword'
# no output = this revision no longer stores them
```

**4. The old revisions still hold them.** Rotation does not clear history and neither does this upgrade — every retained revision keeps the values it was installed with. Two honest options:

- **Rotate on the console** (§6.1) so the stored copies are worthless, *and* let the old revisions age out of `--history-max` (10 by default, so ten more upgrades).
- **Or reinstall** the release if you need the history gone now. `helm uninstall` deletes the revision Secrets outright; there is no supported way to rewrite one in place.

Prefer rotation. A reinstall is disruptive and the cleartext is only useful to someone who already has `get secret` in the namespace.

**A limit worth knowing before you plan around it.** Tier 2 is a `lookup`, so it needs a live cluster. It is inert under `helm template`, `--dry-run`, ArgoCD's default renderer and Flux post-render alike — and unlike the chart's other five credentials these two cannot degrade there, because the backend issues them and tier 3 is a hard failure. **A GitOps install that renders without cluster access must keep both in its values, and for it this section does not apply.** Server-side apply, or `helm upgrade` run from CI against the cluster, is what makes the value-free path reachable.

### 6.8 Bring your own registry credential

`dockerRegistry.password` has the same shape of exposure and its own escape hatch, which is easy to miss because the default path does not use it:

```yaml
dockerRegistry:
  create: false                    # do not build a Secret from values
  existingSecret: my-pull-secret   # a kubernetes.io/dockerconfigjson you own
```

With `create: true` the registry PAT is supplied as a value and lands in release values exactly like the two above. With `existingSecret` it never enters Helm at all.

Note the chart's own default is `create: false` — an install that needs no pull secret sets nothing and has no exposure here. `create: true` is an override, and it is the path any fleet pulling from a private registry takes, which is why this section exists.

Worth doing on any install whose registry credential is more than a read-only pull token: a registry's personal access tokens can carry write and **delete** scopes and no expiry unless you narrow them when you create one, so a leaked one is not merely a read of your images.

---

## 7. Verification: check each layer is active

After a fresh install, the following `kubectl` checks confirm each defense layer is in place.

The chart also ships an in-cluster conformance suite — the **seal check** — that automates the enforcement-level verifications as `helm test` hook Jobs (egress-enforcement probe, backend-reachability check, storage assertions), each labelled `tracebloc.io/seal-check` for tooling to enumerate. Run it with `helm test <release> -n <ns>`: the exit status is the verdict. A guarantee that cannot be verified fails loudly (unsealed), never silently passes. See [SEAL-CHECK.md](SEAL-CHECK.md) for the contract, coverage, and runbooks.

### 7.1 Training pod has the workload label

```bash
# After at least one experiment has been assigned:
kubectl -n <ns> get jobs -l app=client -o json \
  | jq '.items[].spec.template.metadata.labels."tracebloc.io/workload"'
# expected: "training" (not null)
```

### 7.2 NetworkPolicy exists and targets training pods

```bash
kubectl -n <ns> get networkpolicy <release>-training-egress -o yaml \
  | grep -A2 'podSelector'
# expected: tracebloc.io/workload: training
```

### 7.3 Training pods have no service-account token

```bash
kubectl -n <ns> get job -l app=client -o json \
  | jq '.items[].spec.template.spec.automountServiceAccountToken'
# expected: false
```

### 7.4 Training pods have the restricted securityContext

```bash
kubectl -n <ns> get job -l app=client -o json \
  | jq '.items[].spec.template.spec.securityContext'
# expected: includes runAsNonRoot:true, seccompProfile.type:"RuntimeDefault"

kubectl -n <ns> get job -l app=client -o json \
  | jq '.items[].spec.template.spec.containers[0].securityContext'
# expected: allowPrivilegeEscalation:false, capabilities.drop:["ALL"], readOnlyRootFilesystem:true
```

### 7.5 Shared data mount is read-only

```bash
kubectl -n <ns> get job -l app=client -o json \
  | jq '.items[].spec.template.spec.containers[0].volumeMounts[]
        | select(.name=="shared-volume")'
# expected: readOnly: true
```

### 7.6 Namespace has PSA labels

```bash
kubectl get namespace <ns> -o json \
  | jq '.metadata.labels | with_entries(select(.key | startswith("pod-security.kubernetes.io")))'
# expected: warn and audit keys set to "restricted"
```

An empty result means the chart did not create the namespace, which is the default: label it yourself (§6.3).

### 7.7 No consumer resolves to the legacy shared MySQL identity

Before revoking or dropping `edgeuser` on a fleet (§8.10 step 3), run the readiness
verifier. It evaluates all three acceptance criteria against the live fleet and prints one
verdict. The script is part of the chart's source and is not published with the chart:

```bash
edgeuser-drop-readiness.sh \
  --context <kube-context> --namespace <ns> \
  --baseline-datasets <N> --baseline-metadata <N> --baseline-identity root \
  --phase pre-revoke
```

It is **read-only** — it performs no `REVOKE`, no `DROP`, and no writes of any kind — and it
**fails closed**: an absent pod, a refused `exec`, a log that cannot be read **or that is empty over the `--since` window** (an aged-out cycle or a restarted pod is *not* a clean one), no RUNNING ingestion pod, an ingestion `DB_USER` that is absent rather than wrong (read, like the ingestor does, by presence: a `TRACEBLOC_DB_USER` that is set wins even when blank, and a blank one is cannot-tell, never a fallback to `DB_USER`), an ingestion Job whose `TRACEBLOC_DB_USER` and `DB_USER` name different identities, or a baseline you did not
supply each count as a finding, never as a pass. It never prints a password value, and never
places one on a command line: the MySQL passwords it must connect with are fed to the in-pod
client over stdin, so no secret reaches `kubectl`'s argv (the operator host's `ps`, or the API
server's `exec` audit log). For every `*_PASSWORD` variable it asserts only SET or UNSET.

Three things about it are worth knowing before you trust a verdict:

- **The variable list is derived from the deployed pods' own environment**, not from a list
  written inside the script, so a credential variable added to the chart later is covered the
  day it ships.
- **The table counts are read as `tb_ingest` / `tb_meta`, not as `root`.** `information_schema`
  is privilege-filtered, so a count read as `root` is the total and can never reveal a
  shrink — root sees everything by definition. This is why `--baseline-identity` is mandatory:
  a root count and a `tb_ingest` count are different measurements.
- **The baselines have no defaults.** They are the S0 reference captured for *that* fleet, and
  the script refuses to run without them rather than compare against a number baked into it.

Re-run with `--phase post-revoke` after the revoke, and `--phase post-drop` after the drop —
the last phase additionally asserts `edgeuser` is gone from `mysql.user`.

> The criterion this replaced could not fail. A point-in-time
> `information_schema.processlist` sample showed no `edgeuser` on a fleet where `edgeuser` was
> still root-equivalent and in active use, because consumers connect per-operation and
> disconnect — it would have passed before any of the retirement work started. The script keeps
> that query only as a labelled smoke test: an empty result is recorded as *not* evidence of
> absence, while a non-empty one is a real finding.

---

## 8. Residual risks

Known gaps between the current state and a fully-hardened setup, with the owner of the follow-up.

### 8.1 Global Service Bus connection strings (G7) — **backend team**

`experiments_queue_conn_str` and `flops_conn_str` returned by `/api-token-auth/` are Django settings shared across every edge in a tracebloc environment. A compromised training pod can extract them and send forged messages that the backend will attribute to any edge, potentially affecting other customers.

**Mitigation plan:** backend endpoint that mints short-TTL, entity-scoped, send-only SAS tokens per experiment. Backend team owns the design and implementation.

**Interim mitigation:** with the §8.2 egress lockdown enabled (`networkPolicy.training.allowExternalHttps: false`), a training pod can no longer reach Azure Service Bus directly — SB traffic goes through the in-cluster outbound gate (which holds the connection strings), and the conn-strings are no longer injected into the pod. Until a fleet enables the lockdown the NetworkPolicy still allows direct outbound HTTPS. The scoped/short-TTL SAS-token plan above remains the durable fix. See §8.2.

### 8.2 Training-pod outbound HTTPS (G2) — **deny-by-default shipped (1.9.96); tracebloc template fleets sealed + probe-verified (2026-09-08)**

As of chart **1.9.96** the shipped defaults are deny-by-default (`egressProxy.routeWorkloads: true` + `networkPolicy.training.allowExternalHttps: false`): a new or upgraded install routes training egress through the gateway allowlist and drops the direct external-443 rule, so a malicious pod can no longer `requests.post()` to an arbitrary endpoint. **This is a config default, not a guarantee** — it only *enforces* on a CNI that enforces egress NetworkPolicy (§5.1); on a non-enforcing fleet the rule renders and blocks nothing. Existing fleets and non-enforcing CNIs still require the per-fleet gated rollout below. Charts `≥ 1.7.0` and `< 1.9.96` shipped the mechanism permissive (`routeWorkloads: false`, `allowExternalHttps: true`).

> **Status (2026-09-08): the three tracebloc template fleets are sealed and enforcement-probe-verified** — dev (`tracebloc-templates`, on its own cluster), staging (`tracebloc-templates-stg`) and prod (`tracebloc-templates-prod`), the latter two on one shared cluster. The dev fleet has since been retired and its cluster deleted. On each, the rendered training NetworkPolicy allows egress only to DNS + mysql(3306) + requests-proxy(8888) + egress-proxy(3128) — **no direct `0.0.0.0/0:443`** — and a training-labelled probe pod was **BLOCKED** on direct `1.1.1.1:443` and `huggingface.co:443` (after the VPC-CNI standard-mode reconcile window, ~≤16s), with HuggingFace also `403`-denied through the squid allowlist. Each fleet then ran a real `image_classification` experiment to **COMPLETED** through the gateway, its spawned training pod carrying `HF_HUB_OFFLINE`/`TRANSFORMERS_OFFLINE`/`HF_DATASETS_OFFLINE=1` and `HTTPS_PROXY=egress-proxy-service:3128`. The HF runtime-fetch gate that previously **held** these mixed NLP-inclusive fleets is resolved: the jobs-manager now injects the offline flags, so an NLP template that would have runtime-fetched HuggingFace fails **closed at the library layer** — the clean "closed door" — rather than by an opaque network block. The fleet records are in [SEAL-CHECK.md](SEAL-CHECK.md). **New installs and any customer fleet still follow the per-fleet rollout below** — Gate 0 (CNI enforcement pre-flight) is non-negotiable, since the default only *enforces* where the CNI enforces egress NetworkPolicy.

**Mechanism (chart 1.7.0):** an in-cluster **egress gateway** (`egressProxy`, a squid forward proxy) permits HTTPS CONNECT only to the FQDNs `egressProxy.allowlistByEnv` lists for the client's own environment (`env.TRACEBLOC_ENV`, unset is prod), plus any extra hosts an operator puts on `egressProxy.allowlist`. By default that is the tracebloc backend API host of that one environment, nothing else: a prod client's gateway does not permit the staging API. App Insights is not on the gateway allowlist any more: the edge stopped exporting there, the backend stopped handing out the credential, and `client/tests/egress_proxy_test.yaml` asserts its absence. Behind a corporate proxy the gateway chains upstream via `cache_peer`. A proxy login is kept in the `<release>-proxy-login` Secret, never in a ConfigMap or a literal env value, so the built-in `view` role cannot read it. With routing on, jobs-manager injects `HTTPS_PROXY=egress-proxy-service:3128` into each training pod (and drops the raw `HTTP_PROXY_HOST`), so backend traffic flows through the gateway; Service Bus already goes via the requests-proxy. The pod then needs no direct internet, and the external-443 rule can be dropped. `scripts/tests/egress-prose-agreement.sh` derives the allowlist and the two egress defaults from `client/values.yaml` and reddens on any document here that contradicts them.

**Rollout (per fleet, progressive — each step reversible):**

**Gate 0 — CNI enforcement pre-flight (required, before anything else).** Run the [§6.2 egress pre-flight probe](#egress-preflight-probe) on this fleet. It must fail to connect. If it returns `200`, this fleet's CNI does **not** enforce egress and steps 1–3 buy nothing: the rule renders, nothing blocks, and the fleet reads as locked down when it is not. Fix the CNI first (§5.1 — on EKS, that usually means moving to the `vpc-cni` managed add-on with `enableNetworkPolicy=true`). Do not proceed on a fleet that fails this gate.

**Before step 1, record the value the fleet has now**, because the rollback restores it: `helm get values <release> -n <ns> --all | grep allowExternalHttps`. No line at all means the stored values predate the key, which the chart treats as `true`.

1. Upgrade to ≥ 1.9.96 — the gateway deploys with routing **on** by default (`egressProxy.routeWorkloads: true`). (On `≥ 1.7.0` and `< 1.9.96` it deploys inert; set `routeWorkloads: true` explicitly there.)
2. Set `egressProxy.routeWorkloads: true`; verify a training run completes via the gateway.
3. **Drain first.** Wait for in-flight experiments to finish (`kubectl -n <ns> get pods -l tracebloc.io/workload=training`). Step 4 changes the policy for *running* pods too, so a training pod mid-run that still reaches the internet directly — one whose image or user code has not picked up `HTTPS_PROXY` — fails at the moment of the flip rather than at submit time. Select **pods, not Jobs**: jobs-manager sets `tracebloc.io/workload: training` on the pod template only (`job.yaml`, `jobs_manager._prepare_job_config`), never on the Job object — which is all the NetworkPolicy needs, since its `podSelector` matches the pod. `get jobs -l …` therefore returns nothing even mid-run, which reads as a false all-clear.
4. Set `networkPolicy.training.allowExternalHttps: false` to drop the external-443 rule.
5. **Verify, do not assume.** The `egress-enforcement` seal check renders exactly when the lockdown is on:

   ```bash
   helm test <release> -n <ns> --filter name=<release>-egress-enforcement-check
   ```

   The exit status is the verdict. If it passes, **G2** holds on this fleet. If it fails, treat the fleet as **unsealed** and roll back (below). Read the reason within two minutes, before the check is cleaned up:

   ```bash
   kubectl logs -n <ns> job/<release>-egress-enforcement-check
   ```

   `WARNING  EGRESS LOCKDOWN NOT ENFORCED` means training pods can reach the internet. `INCONCLUSIVE`, any other ending, or no log means the check could not tell. See [SEAL-CHECK.md](SEAL-CHECK.md) for the contract.
6. Run one real training experiment end to end through the gateway before declaring the fleet done.

**Rollback (any step, at any time), only where the value recorded before step 1 was `true`:** set `networkPolicy.training.allowExternalHttps: true` again and upgrade. On a fleet that was already at `false` there is nothing to roll back, and setting `true` would open direct internet egress on a sealed edge. After the rollback the external-443 rule returns within a CNI reconcile and training pods reach the internet directly again. Nothing persists, no data migrates, and the gateway can stay deployed and routing. Use `--reset-then-reuse-values` (Helm ≥ 3.14) rather than `--reuse-values`, which would re-apply the stored `false`.

**Probe-host caveat (false pass).** Both the pre-flight probe and the `egress-enforcement` check read a refused TCP connect (curl exit 7) as "egress is blocked". A probe host that has **nothing listening on :443** refuses the same way, so it **passes without testing anything**. `enforcementProbeHost` must be a host that genuinely *accepts* TCP :443 when egress is open — the `1.1.1.1` default does. Before trusting a custom value, confirm it is reachable with the lockdown OFF; if that probe *also* fails to connect, the host is wrong, not the CNI. A DNS failure (exit 6) is reported INCONCLUSIVE and fails the check rather than passing it.

**Residual:** where the training engine may still need the client's token (§4.1 says on which edges), the pod holds `BACKEND_TOKEN` and authenticates to the backend with it through the gateway. Scoping / short-TTL of that token is tracked under §8.1.

### 8.3 Backend token lifetime (SEC-06) — **mitigated for web sessions; JS-readable storage accepted as residual risk (2026-10-06)**

Previously the tracebloc backend issued Django REST Framework `authtoken` credentials with no TTL, so a leaked token was valid forever until manually deleted from the DB.

**Mitigated for interactive web sessions.** Data-scientist web logins now receive a bounded, revocable **30-day `ClientAccessToken`** (Bearer). It can be revoked via `/auth/revoke`, `/logout/`, a password change, or a Django-admin action; there is no refresh token by design, so re-login simply mints a fresh token. The frontend sends a scheme-aware `Authorization: <token_scheme> <token>` header and centrally handles `401 → re-login`.

**Intentionally unchanged — edge devices and bots.** Non-interactive service credentials (edge devices, bots) deliberately keep the legacy long-lived DRF `Token`: these are machine identities with no interactive re-login path, so a bounded web-session token doesn't apply. This is by design, not an oversight.

**Ingestion Jobs — per-run token, on by default.** With `ingestRunToken` on, the jobs-manager gives each ingestion Job its own backend token, scoped to ingestion and valid for one run and 24 hours, instead of the edge's shared long-lived token, so a compromised ingestion pod leaks far less. It is on unless set off: `ingestRunTokenByEnv` turns it on for `stg` and `prod`, and an edge with no entry for its environment, or none of these keys, resolves on too, unless its pinned ingestor is labelled older than v0.8.70. Every ingestor since data-ingestors v0.8.70 supports it, every one the chart pins included; an older ingestor fails its backend calls under one, so an edge that pins one sets `ingestRunToken: false`. Where the backend does not offer the token yet, the jobs-manager falls back to the shared one.

**Residual risk — accepted, 2026-10-06.** The web-session token is still stored in JS-readable storage (localStorage + a non-`httpOnly` cookie), so it remains exfiltratable via XSS. The alternative was to move it to an `httpOnly; Secure` cookie (the issue proposed `SameSite=Strict`; the backend half was built as `SameSite=Lax`); that migration has been **assessed and declined**, and SEC-06 is closed as mitigated rather than eliminated.

**What was weighed.** The backend half of the cookie migration was built and reviewed (behind a default-off `SESSION_COOKIE_AUTH` flag, sets an `httpOnly` cookie on every login-style response and reads it in authentication, with CSRF enforcement and bootstrap; the body token stayed, since the CLI, SDK and edge devices authenticate from it, and dropping it was a later phase). It was approved and green. The migration was declined on cost, not feasibility: cookie auth reintroduces CSRF across every state-changing endpoint, where the current `Authorization`-header scheme is structurally immune to it, and the frontend half requires reworking token storage and the central 401 path. Against that, the token the attacker obtains is already bounded and revocable — a **30-day `ClientAccessToken`**, killable via `/auth/revoke`, `/logout/`, a password change, or a Django-admin action.

**What this means in practice.** An XSS anywhere in the data-scientist web app can still exfiltrate a session token and act as that user until the token is revoked or expires. The compensating controls are therefore the only thing standing between an XSS and a session takeover, and they are load-bearing:

- **XSS prevention in the web app is now a Sev-1 class of bug, not a hygiene item.** A stored or reflected XSS in tracebloc/frontend-app is a session-compromise vulnerability by definition. Treat any such finding as a security incident, not a UI defect.
- **Revocation must stay fast and must work.** `/auth/revoke`, `/logout/` and the password-change and admin revocation paths are the containment mechanism; a regression in any of them turns a bounded exposure back into an unbounded one.
- **Token TTL should not be lengthened** beyond 30 days without re-opening this decision.

**Re-open this decision if** the web app starts handling materially more sensitive data, an XSS is found in production, a third-party script is added to the authenticated app surface, or the CSRF cost falls (for example if the API moves behind a framework with built-in CSRF handling). A backend implementation exists, but it predates the backend's current structure and would need rework first.

**Still open — SEC-07 "Remember Me" retention.** Not covered by this acceptance. Worth stating precisely, because the original SEC-07 framing is out of date: there is no 365-day session. The backend mints one bounded 30-day token for every web login and has no "remember me" concept at all; the frontend still writes a **365-day expiry on the cookie** carrying it. So the checkbox promises a year of a credential the server kills at 30 days, and a dead token lingers in script-reachable storage long after it stops working. That is a correctness and storage-hygiene problem, not a live 365-day exposure — but it leans on the same storage hygiene this acceptance now depends on.

### 8.4 Read-only root filesystem for every task type — **resolved**

Earlier versions of this document listed six task types (`image_classification`, `keypoint_detection`, `object_detection`, `semantic_segmentation`, `time_series_forecasting`, `time_to_event_prediction`) that still wrote weight files inside the image and so ran without `readOnlyRootFilesystem: true`. That is no longer the case: every training image now writes under `EXPERIMENT_SCRATCH_PATH`, and the jobs-manager applies the read-only root filesystem and its three `emptyDir` mounts to every training pod, with no per-category allow-list (§4.4). Verify it on a running edge with §7.4.

### 8.5 PSA `enforce: restricted` on bare-metal — **operator**

`enforce: restricted` applies where the chart creates the namespace (`namespace.create: true`, off by default) or you label it yourself (§6.3). Bare-metal installs cannot use enforce because kubelet does not apply `fsGroup` to hostPath volumes ([kubernetes/kubernetes#138411](https://github.com/kubernetes/kubernetes/issues/138411)), forcing the chart to render a privileged `init-mysql-data` chown container on the hostPath path. Set `namespace.podSecurity.enforce: ""` there so the install works; `warn` and `audit` remain on. If / when upstream fixes the hostPath fsGroup gap (or the chart moves to a rootless mysql image that doesn't need the chown), bare metal can use enforce too.

### 8.6 NetworkPolicy silent no-op on unsupported CNI — **operator**

If the customer enables the policy on a CNI that doesn't enforce (default EKS, Flannel-only bare-metal), the chart creates the resource but nothing is blocked. Customers must verify per §6.2.

### 8.7 Kernel-level container escape — **out of scope today**

`readOnlyRootFilesystem`, capability drop, and seccomp-default substantially reduce the exploitable attack surface for kernel CVEs, but a zero-day in the container runtime could still escape a training pod to the node. Defense-in-depth via user-namespace-based runtimes (gVisor, Kata Containers) is available: set `env.RUNTIME_CLASS_NAME` in your values to a RuntimeClass the customer has installed. Not enabled by default because RuntimeClass availability varies by cluster. The class applies to the pods tracebloc starts for training, not to the chart's own node agents: the resource-monitor DaemonSet, which reads each node's `/proc` and `/sys`, keeps the default runtime, or the NVIDIA device plugin's class on a GPU node.

### 8.8 DoS via resource exhaustion — **out of scope**

A malicious model can consume resources up to whatever bound applies to each one. This section used to claim a single blanket property — *"`resources.limits` are always applied"* — which was **never true of disk** and, on client-runtime images with the proportional-share CPU change, is not true of CPU either. The honest statement is per resource, and two rows carry a version qualifier because they describe the *runtime image*, not this chart — see the note under the table:

| Resource | Bound | Enforced by |
|---|---|---|
| **Memory** | Hard limit; `requests == limits` | cgroup `memory.max` → OOMKill. **Unchanged**, and load-bearing: this is what stops one tenant consuming another's memory |
| **CPU** | **From client-runtime images with the proportional-share CPU change:** proportional share, **no ceiling**; ≥1/N under contention with N contenders. **Earlier images apply `requests == limits`** — a hard quota | cgroup `cpu.weight` on newer images, `cpu.max` on earlier ones. N is bounded by the L4.1 concurrency cap, not by this section |
| **Disk** | **From client-runtime images with the ephemeral-storage limits:** hard limit; pod-level `ephemeral-storage` request **and** limit, plus a `sizeLimit` on each of the three scratch `emptyDir`s. **Earlier images bound it nowhere** | kubelet eviction on the pod-level limit; `sizeLimit` on each volume. Same version-qualifier reason as the CPU row: the bound is applied by `jobs_manager.py` in the runtime image, not by anything this chart renders |

**Disk is bounded now, and the row above was stale until disk bounding shipped.** It read *"not bounded at all — there is no `ephemeral-storage` request or limit anywhere, and the resource grammar cannot express one"*, which was true when written and stopped being true in three steps: the client-runtime image added the pod-level request/limit and a `sizeLimit` per scratch volume, the chart opened the resource grammar to `ephemeral-storage`, and the backend gave an eviction its own `disk` failure class so it stops being reported as CPU (the earlier mislabel). Bounding disk is what makes a disk failure **attributable**: a pod now exceeds its *own* limit rather than filling the node, and the report says so.

**Why the CPU and Disk rows are version-qualified and always will be.** The chart and the runtime are versioned separately, and both rows describe behaviour owned by the client-runtime image — `node_sizing.py` for CPU, `jobs_manager.py` for disk — not by anything the chart renders. A customer on chart 1.9.66 with an older runtime image gets the hard CPU quota — and no disk bound at all — however this file reads, and upgrading the chart alone will never change either. So the qualifier is not a note about a merge window that can be deleted once those client-runtime changes land: it stays correct before that merge, after it, and on a fleet running mixed image versions, which is the only form of the sentence that is true of every deployment at once. (Same treatment, and the same reason, as the ingestor-build ordering paragraph in §4.)

Envelope provenance, for completeness: `cpu=1,memory=2Gi` by default — the contract floor (it was `cpu=2,memory=8Gi`, which exceeded a default Docker Desktop VM) — or whatever the operator pins via `env.RESOURCE_REQUESTS`/`env.RESOURCE_LIMITS` (the installer writes that pair, sized to the machine at install time). Sizing from node allocatable is available but gated OFF behind `env.DERIVE_JOB_ENVELOPE` and only consulted when the pair is unset. The CPU row above describes the derive path; an operator-pinned `env.RESOURCE_LIMITS` is an explicit statement and still applies a hard CPU ceiling.

**Why dropping the CPU ceiling does not widen the threat model.** A CPU quota looks like isolation and mostly is not:

- **Memory is untouched.** The DoS vector that matters stays closed — a tenant cannot consume another's memory, OOM it, or exceed its own limit.
- **Noisy-neighbour is bounded by construction, not by trust.** Equal weights give each of N contenders ≥1/N of CPU time whatever the code does. A quota bounds the *ceiling*; a weight bounds the *floor*, which is the property a victim actually needs.
- **Eviction changes class, not exposure.** kubelet ranks memory-pressure eviction by usage *above* requests, and a pod whose memory request equals its need never exceeds it. To make the scheduler preempt training pods before mysql as well, set `priorityClass.create: true` and `priorityClass.name`; it is off by default.
- **Deliberate CPU-burning is charged, and the alignment is exact.** The compute budget meters `CPU_FLOPS_BENCHMARK × cpu_usage × time` — burning CPU is precisely what it bills. A tenant degrading a rival spends their own allocation and gets paused when it runs out (`experiment_utils.py` refuses a start at ≥99% of allocation and accumulates atomically under `select_for_update`).

Rejected alternative, recorded: keeping `limits` at a generous fraction would have preserved the old sentence literally, but CPU quota throttles in **bursts** and multi-threaded processes suffer most — our pods run N dataloader workers plus a torch thread pool — so a ceiling reintroduces a fraction of the very problem the proportional-share change exists to remove.

A pod running at 100% of its memory limit is expected behavior for training; OOMKill or eviction is the Kubernetes-native response. The chart does not attempt to detect or prevent resource-intensive pathological inputs.

### 8.9 Cosign-bootstrap trust root on boxes without cosign — **security / operator**

When cosign is not already installed, the bootstrap (§4.8) downloads a pinned
cosign from the sigstore GitHub release and verifies it against
`cosign_checksums.txt` fetched over the **same TLS channel**. This is a pragmatic
trust root — strictly better than the previous "no verification at all" — but it
is not signature-rooted (you can't verify cosign's signature without cosign). A
sufficiently capable on-path attacker who can also forge a TLS chain to GitHub
could substitute both. **Mitigation for regulated buyers:** pre-install cosign
from the OS package manager (or an internal mirror) before running the
installer, so the bootstrap uses a cosign you already trust. Documented in
[docs/SUPPLY_CHAIN.md §6](SUPPLY_CHAIN.md#6-operator-guidance--verifying-a-release-by-hand).

### 8.10 `edgeuser` MySQL root-equivalence (G1) — **security / platform, automatic once the root password is rotated**

The in-cluster MySQL identity `edgeuser` is provisioned root-equivalent (`ALL PRIVILEGES ON *.* WITH GRANT OPTION`). Every secure environment on this chart authenticates the data plane as `tb_meta`/`tb_ingest`: the service accounts are always on, and a stored `false` is ignored, so an existing secure environment migrates on its next upgrade. Until then, one still on an older chart authenticates jobs-manager, requests-proxy, and the ingestion pods as `edgeuser` (§4.1.1). Any of those components compromised while holding `edgeuser` holds the whole MySQL instance — both the metadata DB and every customer's dataset tables.

**Mechanism:** dedicated least-privilege identities — `tb_meta` (metadata DB) and `tb_ingest` (dataset DB) — that each own exactly one database, plus the already-shipped `tb_credmgr` (mints per-experiment users) and per-experiment training-pod users. See §4.1.1 for the full model.

**Rollout (per fleet, staged, each step reversible until S3):**
1. **S1 — mint (done).** jobs-manager mints `tb_meta` + `tb_ingest` at startup, always.
2. **S2 — switch consumers (done; always on; existing edges migrate on upgrade).** Move jobs-manager and requests-proxy off the hardcoded `edgeuser` constants onto `tb_meta`/`tb_ingest`; stamp `tb_ingest` onto spawned ingestion Jobs (`DB_USER`/`DB_PASSWORD`); re-parent the `tb_credmgr` bootstrap. Verify heartbeat `information_schema` dataset visibility, not just "no exceptions" — over-revoking degrades silently.
3. **S3 — retire (automatic by default).** jobs-manager revokes `edgeuser`'s privileges and drops the account at startup, in `stg` and `prod`, once the MySQL root password is rotated and `perExperimentDbCreds` is on. The drop cannot be undone. Set `dropEdgeuser: false` to keep the account with no privileges, or `narrowEdgeuser: false` to leave it as it is. To retire it by hand instead, take a `SHOW GRANTS FOR 'edgeuser'@'%'` snapshot first and confirm readiness as in [§7.7](#77-no-consumer-resolves-to-the-legacy-shared-mysql-identity) rather than by eye.

**Residual until then:** on a secure environment whose root password is not rotated yet, the root-equivalent account still exists, and one not yet upgraded to this chart still authenticates as it. `edgeuser` intentionally retains `CREATE USER` + `GRANT OPTION` until the `tb_credmgr` bootstrap is re-parented (S2), so the revoke is deliberately the last step.

---

## 9. If you suspect compromise

If a specific training run is suspected of malicious behavior:

1. **Stop the training job** via the tracebloc console or:
   ```bash
   kubectl -n <ns> delete job <job-name>
   ```
2. **Snapshot the pod logs** before the pod is garbage-collected (default `ttlSecondsAfterFinished: 30`):
   ```bash
   kubectl -n <ns> logs --previous <pod-name> > suspect-pod.log
   ```
3. **Rotate `clientId` / `clientPassword`** if you have any reason to believe the pod exfiltrated them:
   - Change the password on the tracebloc console (backend team can invalidate the old token)
   - Update the Kubernetes Secret per §6.1
4. **Check the audit log** for PSA violations or anomalous K8s API calls (though training pods have no token, so this should be a no-op):
   ```bash
   # Depends on cluster audit policy configuration
   ```
5. **Report the model to the tracebloc security team** ([§12](#12-questions-or-reports)) with the job name, experiment ID, and pod logs so the model file can be quarantined on the backend and the data scientist's submission blocked.

---

## 10. Where each defense is implemented

Cross-reference for reviewers and contributors.

| Layer | Code path |
|---|---|
| Workload label on training pod | `client-runtime:jobs_manager._prepare_job_config` |
| `automountServiceAccountToken: false` | same |
| Pod + container securityContext | same |
| Shared volume `readOnly` | same |
| `readOnlyRootFilesystem` + emptyDir mounts | same (every task type) |
| `readOnlyRootFilesystem` on jobs-manager, pods-monitor and resource-monitor | [`client:templates/jobs-manager-deployment.yaml`](../client/templates/jobs-manager-deployment.yaml), [`templates/resource-monitor-daemonset.yaml`](../client/templates/resource-monitor-daemonset.yaml) |
| Training-pod NetworkPolicy | [`client:templates/network-policy-training.yaml`](../client/templates/network-policy-training.yaml) |
| Namespace PSA labels | [`client:templates/namespace.yaml`](../client/templates/namespace.yaml) (opt-in) |
| Experiment scratch-path env | `tracebloc-engine:core/utils/general.py` |
| Stripped Dockerfile CMD credentials | `tracebloc-engine:*.cpu.Dockerfile`, `*.gpu.Dockerfile` |
| MySQL identity minting (`tb_credmgr` / `tb_meta` / `tb_ingest`, per-experiment users) | `client-runtime:sql_utils.ensure_*_account` |
| Service-account minting (always on) | [`client:templates/jobs-manager-deployment.yaml`, `templates/secrets.yaml`](../client/templates/jobs-manager-deployment.yaml) |
| Per-run ingestion token gate (`ingestRunToken`) | [`client:templates/jobs-manager-deployment.yaml`](../client/templates/jobs-manager-deployment.yaml) |

---

## 11. Document history

- **2026-04** — Initial version. Documents the training-pod sandbox as shipped in client chart ≥ 1.0.4 and client-runtime images built from `develop` at that date. Reflects the narrow threat model (trusted platform, untrusted external data scientist submissions).
- **2026-08** — Documented the MySQL database identity model (§4.1.1) and the `edgeuser` root-equivalence retirement (§8.10) close-out.
- **2026-08** — Flipped the shipped chart defaults to **deny-by-default egress** (`egressProxy.routeWorkloads: true` + `networkPolicy.training.allowExternalHttps: false`, chart 1.9.96) so new/upgraded installs are locked down out of the box. Per-fleet enforcement still follows the §8.2 gated rollout (CNI pre-flight → verify a run → drop the rule → seal-check); non-enforcing CNIs render the rule without blocking.
- **2026-08** — Sharpened the §8.2 egress-lockdown guidance: named the enforcing CNIs concretely in §5.1 (including the EKS `vpc-cni` managed add-on `enableNetworkPolicy=true` prerequisite), added the §6.2 egress pre-flight probe as a required gate before the flip, and gave §8.2 a drain → flip → verify → rollback rollout with the probe-host false-pass caveat. Fleet runbook in [SEAL-CHECK.md](SEAL-CHECK.md).
- **2026-09-08** — Recorded the egress seal as **sealed + enforcement-probe-verified** across all three tracebloc template fleets — dev on its own cluster, staging + prod on a shared one — in §8.2, and corrected the §5.1 staging-fleet cluster attribution to match. The hold lifted because the HF runtime-fetch gate now ships `HF_HUB_OFFLINE`/`TRANSFORMERS_OFFLINE`/`HF_DATASETS_OFFLINE`, so an NLP template fails closed at the library layer. New/customer fleets still follow the §8.2 gated rollout. Fleet records in [SEAL-CHECK.md](SEAL-CHECK.md).
- **2026-09-18** — Corrected §8.2, which still said the egress gateway allowlist permits App Insights although it no longer does (`client/tests/egress_proxy_test.yaml` asserts the absence). Corrected the TL;DR network row, which still read as if direct external HTTPS were the default. Added `scripts/tests/egress-prose-agreement.sh`, which derives the egress defaults and the allowlist from `client/values.yaml` and reddens on any document that contradicts them, with `egress-prose-mutations.sh` proving it can fail.
- **2026-10-06** — Recorded the **SEC-06 residual-risk acceptance** in §8.3: the web-session token stays in JS-readable storage; the `httpOnly`-cookie migration was assessed and declined on CSRF and frontend-rework cost against an already-bounded, revocable 30-day token (the migration was closed unmerged). Names the compensating controls this now leans on — XSS in the web app is a session-compromise class of bug, revocation paths are load-bearing, and the 30-day TTL should not grow — plus the conditions that re-open the decision. SEC-07 "Remember Me" retention is explicitly *not* covered, and is now tracked standalone — with the correction that it is a client-side cookie-expiry mismatch against the backend's single 30-day TTL, not the 365-day session the original finding described.
- **2026-10-19** — §5.5: the macOS node now publishes the local API on `127.0.0.1:47910`, as k3d does, and its packet filter lets this Mac alone to the NodePort behind it; the install reads that rule back, and the live suite's check 29 proves it from this Mac, with the rule taken out as its mutation row. It replaces "no NodePort on the Mac".
- **2026-10-18** — Added §5.5, the macOS node: the packet filter that keeps other VMs on the Mac away from the node's kubelet, API and NodePorts, its read-back and its live proof from a second VM; no NodePort on the Mac; restricted DNS on by default there. Corrected the read-only root filesystem, which the jobs-manager now applies to every task type: the TL;DR, §4.4, §7.4, §8.4 and §10 still said new-architecture categories only.
- **2026-10-24** — §5.5: the local API paragraph describes the macOS node alone, without its comparison with a runtime the installer no longer sets up.
- **2026-10-26** — §4.1.1: the drift watch re-verifies each new ingestor release on the prod line and opens the service-DB pin PR itself; a failed check keeps it red and opens nothing. `prodDigest`, its `ackDrift` hold and the ordering constraint stay human-only.
- **2026-10-28** — §8.2: the egress gateway allowlist is per environment (`egressProxy.allowlistByEnv`). A client's gateway permits only its own environment's API host, so a prod client no longer reaches the dev or staging API; `scripts/tests/egress-allowlist-env.sh` holds each environment's render to the installer's backend host for that environment.
- **2026-10-29** — §8.3: the per-run ingestion token is on for `stg` as well as `dev`, since the staging ingestor and the staging backend both support it. `prod` stays off while its pinned ingestor predates the per-run token.
- **2026-10-31** — §12: report a vulnerability through GitHub's private reporting or to security@tracebloc.io, with the times we answer in; the address it named before could not receive mail. A pointer to §12 at the top and in §9.
- **2026-11-01** — §4.2: restricted DNS (`restrictedDns.enabled`) is on by default wherever the egress gateway routes trainings, so on every machine type, not only on the macOS node; `false` turns it off. §5.5 says so for the other platforms.
- **2026-11-03** — §8.3: the per-run ingestion token is on for `prod` too, except on a secure environment that runs the held `images.ingestor.prodDigest` ingestor, which keeps the shared token.
- **2026-11-06** — §4.1.1, §8.3, §8.10: the `tb_meta`/`tb_ingest` service accounts are always on in every environment; a stored `serviceDbAccounts: false` is ignored and the secure environment migrates on its next upgrade. Prod runs one ingestor pin, on the `0.12` line. The `v0.8.2` `prodDigest` pin, its acknowledged-drift hold and the ordering constraint are gone, so the per-run ingestion token is on for every prod secure environment.
- **2026-11** — The dev fleet is retired: its cluster was deleted. §5.1 and §8.2 say so, and [SEAL-CHECK.md](SEAL-CHECK.md) marks its row; the staging and prod records are unchanged.
- **2026-12-11** — §4.1.1: prod's one ingestor pin moves from the `0.12` line to the `0.13` line (`channelTags.prod` and `images.ingestor.prodDigestServiceDb`), so prod edges read a bare-stem `labels.csv` as text. The drift watch keeps moving the pin within the new line.
- **2026-12-31** — §8.2: the rollback restores an earlier opt-out only. The rollout now records the fleet's own `allowExternalHttps` value first, because setting `true` on a fleet that was already at `false` opens a sealed edge.
- **2026-12-31** — Corrected statements that did not match the chart: auto-upgrade can gain cluster-admin (§1.2, §3); the Pod Security labels need `namespace.create: true` (§4.7, §6.6, §8.5); which training pods still hold the client's token (§4.1, §8.2); jobs-manager's MySQL root password and the automatic `edgeuser` retirement (§4.1.1, §8.10); the §4.2 policy, now the default render; and the §6.2 manual check, which expected the opposite of the default policy.
- **2027-01-01** — Added §5.6 and §5.7: a new install on k3s encrypts its Secrets on disk and an existing one stays as it is; the untested UDP `8472`; what the WSL distro shares with Windows (interop, drive mounts, trusted root certificates).
- **2027-01-01** — §1.2: jobs-manager's pods, Jobs and Secrets are held to its own account by an admission policy.
- **2027-01-01** — §1.2, §10: the jobs-manager, pods-monitor and resource-monitor containers run with a read-only root filesystem.

---

## 12. Questions or reports

Report a suspected vulnerability privately, never in a public issue:

- **On GitHub:** the `tracebloc/client` repository's **Security** tab, then **Report a vulnerability** ([open the form](https://github.com/tracebloc/client/security/advisories/new)).
- **By email:** [security@tracebloc.io](mailto:security@tracebloc.io).

We confirm that we have your report within 2 working days, and within 7 days we tell you how we assess it. We fix it, release the fix and publish a security advisory, which credits you unless you ask us not to. Please wait 90 days, or until the fix is released if that comes first, before you disclose it; if it is being exploited, we agree a shorter time with you.

For questions about this document or a specific defense, write to the same address.
