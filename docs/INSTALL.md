# Production-ready installation: tracebloc Helm chart

This guide covers installing the **tracebloc** unified Helm chart (AKS, EKS, bare-metal, OpenShift) in a production-ready way.

> **Don't have a Kubernetes cluster yet?** The standalone installer provisions a cluster, installs GPU drivers, deploys a full tracebloc client, and installs the [tracebloc CLI](https://github.com/tracebloc/cli) — in a single command:
>
> - **macOS / Linux:** `bash <(curl -fsSL https://tracebloc.io/i.sh)`
> - **Windows 11 (PowerShell):** `irm https://tracebloc.io/i.ps1 | iex`
> - **Windows 11 (Command Prompt):** `powershell -ExecutionPolicy Bypass -Command "irm https://tracebloc.io/i.ps1 | iex"`
>
> **What your machine needs, and what the installer puts on it:** [PREREQUISITES.md § macOS](PREREQUISITES.md#macos) on a Mac, [§ Linux](PREREQUISITES.md#linux) on Linux.
>
> **On Windows, run it as yourself.** It sets tracebloc up in its own WSL2 Linux distro under your account, so there is no Docker Desktop and no Docker Desktop licence. It needs Windows 11 and WSL 2.5 or newer. Turning WSL on needs administrator rights once: if your account is an administrator, Windows asks you to allow it; otherwise the installer prints the one command for your IT team to run in an administrator PowerShell, and stops: `wsl --install --no-distribution`, or `wsl --update` when a WSL older than 2.5 is installed. When Windows asks for a restart, restart and run the same command again: it continues from there. A deployment tool (Intune, Configuration Manager) must run it in the user's context, not as SYSTEM. The Command-Prompt form also works from `cmd.exe`, so a paste into the wrong shell still runs. Everything the Windows install needs and puts on the machine is in [PREREQUISITES.md § Windows](PREREQUISITES.md#windows).
>
> See the [README's Quick install section](../README.md#quick-install) for what it does. Continue here if you're deploying into an existing cluster.

---

## Prerequisites

- A **Kubernetes** cluster, 1.32 or later: the chart refuses an older one
- **kubectl** configured for the cluster
- **Helm 3.14 or later**, Helm 4 included
- Your Client ID, its password and a storage class (see [Required configuration](#required-configuration))
- A CNI that enforces NetworkPolicy if you want the training-pod egress lockdown to actually block traffic — see [SECURITY.md § Per-platform caveats](SECURITY.md#5-per-platform-caveats)

**Migrating from another chart?** Read [MIGRATIONS.md](MIGRATIONS.md) first. Skipping the pre-flight `resource-policy: keep` check can delete your PVCs during uninstall, even if you live-annotated them.

---

## Network requirements (egress allowlist)

The standalone installer runs a **preflight** check that verifies this connectivity before doing any work, and fails fast (naming the blocked host) if egress is missing. On a locked-down VM, allow outbound **HTTPS (443)** to:

| Host | Why |
|---|---|
| `registry-1.docker.io`, `auth.docker.io` (Docker Hub and its sign-in service) | k3s, and the chart's helper images (busybox, alpine, curl and others). Not the tracebloc-published images: the chart refuses Docker Hub for those from 1.9.218 (see below) |
| `ghcr.io` (+ `pkg-containers.githubusercontent.com`, where GHCR redirects layer downloads) | the tracebloc control-plane images (jobs-manager, pods-monitor, resource-monitor, the outbound gate), the training images jobs-manager spawns and `mysql-client` — all the default since the GHCR migration — + the ingestor image. On a Mac that trains on its GPU, also the GPU engine: about 460 MB to download, about 1.7 GB on disk |
| `gdmf.apple.com` | on a Mac that trains on its GPU: Apple's public list of macOS releases, which the runner reads to check that the Mac runs the current update of its macOS. **Not probed by preflight:** the runner reads it once it runs |
| `api.tracebloc.io` (`stg-api` for staging) | client credential check + the running client's platform connection |
| `*.servicebus.windows.net` | Azure Service Bus, the experiment and results queues the running client's jobs-manager, pods-monitor and outbound gate connect to (AMQP over WebSockets on 443, so it honors the same HTTP proxy). **Not probed by preflight:** the namespace host is issued by the platform after the credential check, so a block here shows up only once the client is running, as experiments that never leave Pending (`tracebloc cluster doctor` checks the requests-proxy) |
| `tracebloc.github.io` | the tracebloc Helm chart repository |
| `tuf-repo-cdn.sigstore.dev` (+ `github.com` and `release-assets.githubusercontent.com`, where each release's chart and its signature are) | Sigstore's trust root, which the installer checks tracebloc's signatures against: its own files, and the chart it installs. **Not probed by preflight:** the chart check at the end of step 1 fetches them before anything changes, and stops naming a host it cannot reach |

On **Linux**, the installer sets up native k3s and fetches no Docker, k3d or kubectl; its download hosts are listed in [PREREQUISITES.md § Linux](PREREQUISITES.md#linux). On a **Mac**, it fetches no Docker, colima, Homebrew or k3d either; its hosts are listed in [PREREQUISITES.md § macOS](PREREQUISITES.md#macos).

**Behind a corporate proxy?** Set `HTTPS_PROXY` (the one the downloads use) and `HTTP_PROXY` before running (the installer auto-augments `NO_PROXY` with the cluster-internal ranges). On a Mac, these settings reach the VM that runs k3s through a file only your user can read (`proxy.env`, in the node's folder). They never appear on a command line. Change the proxy and re-run the installer: the VM is rebuilt with the new setting, and its data is kept. On a **TLS-inspecting** (break-and-inspect) network, also point the installer at your corporate CA bundle with **`TRACEBLOC_CA_BUNDLE=/path/to/corporate-ca.pem`** (a PEM file). `CURL_CA_BUNDLE` is also honored, but it replaces the system's CAs for the installer's own downloads, so its file must hold the standard CAs as well as yours. On Linux the installer installs it in `/etc/rancher/k3s` and points k3s's `registries.yaml` at it, for Docker Hub, `ghcr.io`, `nvcr.io` (the NVIDIA device plugin) and your registry mirror's host when `TRACEBLOC_IMAGE_REGISTRY` names one. On a Mac it copies it beside the VM that runs k3s, mounts that folder into the VM read-only, and adds it to the VM's trust bundle on every start, keeping the image's own roots. So in-cluster image pulls don't fail `x509: certificate signed by unknown authority`. Without it, the install stops with a message naming the CA and the env var — never a generic "image couldn't be pulled." Ask your IT team for the bundle if unsure.

> **`TRACEBLOC_CA_BUNDLE` is not installer-only.** `scripts/list-images.sh`, which lists the images to mirror (below), reads it too and maps it onto `CURL_CA_BUNDLE` for its own fetches, with no install involved. **Only if unset:** an explicit `CURL_CA_BUNDLE` always wins, because these variables *replace* the trust store rather than adding to it. If you set both, the `CURL_CA_BUNDLE` one is used and the `TRACEBLOC_CA_BUNDLE` one is inert. When a fetch fails with `x509: certificate signed by unknown authority`, the script says which of the two it used.

> **On Windows there is nothing to set.** The installer copies this computer's trusted root certificates into its WSL2 distro before its first download there ([PREREQUISITES.md § Windows](PREREQUISITES.md#windows)).

### Blocked container registry (mirror / air-gapped)

Some sites hard-block Docker Hub / GHCR outright — the images aren't reachable directly at all (this is different from a proxy or TLS-inspection, which the section above covers). The preflight check detects a blocked registry and points you here rather than failing with a raw pull error.

The chart follows the **`global.imageRegistry`** convention: set it once and **every** image the chart pulls — the tracebloc services, the spawned ingestor, the training-job images, the log Collector (`tracebloc/otelcol-tracebloc`), the egress gateway (`tracebloc/squid-tracebloc`), and the `alpine/*`, `busybox`, `curl` helper images — is re-homed onto your registry. No per-image overrides.

**Moving only the tracebloc images.** `global.imageRegistry` re-homes *everything*. The tracebloc-published images — the control-plane images (jobs-manager, pods-monitor, resource-monitor, the outbound gate) and the training images jobs-manager spawns (through `TRACEBLOC_JOB_IMAGE_HOST`, the registry prefix it stamps onto every training image) — pull from `ghcr.io` by default. `docker.io` still serves the tags it last received — Docker Hub is a frozen archive, published to no longer, so it holds older images and none of the digests resolved on `ghcr.io` since. To point just those images at a different registry, set `images.traceblocRegistry` (a bare host) and leave `global.imageRegistry` unset; `global.imageRegistry` always wins when both are set. Docker Hub is not a rollback any more: from chart 1.9.218 the chart refuses `docker.io` in either key, because its frozen control-plane images read only the legacy environment names the chart no longer sets, and names the fix, which is to clear the value. The image-refresh CronJob follows the same value and can resolve digests anonymously on `ghcr.io` and `docker.io` only; any other registry makes the reconcile inert, exactly as a mirror does. `tracebloc/mysql-client` moves with this knob too — it is still frozen and digest-pinned, but it is published to `ghcr.io` like the rest, so the one knob moves the whole tracebloc set together. The ingestor does not move with it (named by full repository, already on `ghcr.io`). A control-plane digest pin you set yourself (`images.<image>.digest`) is honoured only on the registry it was resolved on — declare it in `images.<image>.digestRegistry`, or the pin is ignored and the workload floats on the tag with a NOTES warning (see `client/MIGRATION.md`, 1.9.119). The training-image digest map follows the same rule: it is rendered only when `images.training.digestRegistry` names the registry the training pods pull from, so on a mirror the training pods float on their tag. The control plane's prod defaults (`images.prodDigests`) follow it too, through `images.prodDigestsRegistry`: on a mirror the control plane floats on its tag and moves when its pods restart, unless a mirror that copies by digest declares its own host there (see `client/MIGRATION.md`, 1.9.189).

**Re-homing one third-party image under a different path.** The helper images (`alpine/*`, `busybox`, the ROCm device plugin), the log Collector and the egress gateway are pinned by digest, and a digest is applied only to the `repository:tag` it was resolved for. Overriding `<site>.repository` or `<site>.tag` therefore renders your `repository:tag` and NOTES warns that the chart pin was not applied; set your own `<site>.digest` to pin it. If your mirror serves the *same* bytes under another path (a proxy cache), keep the chart pin by declaring its new identity: `<site>.digestFor: "<your repository>:<tag>"` (see `client/MIGRATION.md`, 1.9.146).

**A mirrored chart repository and the hourly auto-upgrade.** Each auto-upgrade tick installs a chart only after checking it against the Sigstore bundle its release attaches beside it (`<chart url>.bundle`), with the cosign image `list-images.sh` lists. So a chart repository you mirror (`autoUpgrade.repoUrl`) must serve each chart's bundle beside the chart, and your image mirror must carry that cosign image. A tick that finds no bundle, or a chart that does not verify, upgrades nothing and logs *This release isn't signed by tracebloc, so nothing was changed*.

**1. A private/mirror registry your site *can* reach.**

First mirror the images into it. List exactly what to copy (tags/digests stay authoritative across chart versions) with:

```bash
# Every image this install pulls, at the version you're installing:
./scripts/list-images.sh -- -f my-values.yaml
```

`list-images.sh` prints the **complete** pull set, because `helm template` on its
own cannot: it renders only the chart's own manifests, and the training-job
images and the ingestor are spawned by jobs-manager **at run time**, so they
appear in no rendered manifest. An enumeration built from the render alone comes
up clean and then fails with `ImagePullBackOff` on the first experiment. The
script adds those two run-time sets to the rendered ones and **fails loudly**
rather than printing a partial list. Its output is grouped:

```
# --- rendered by the chart ---
# --- spawned at run time: ingestor ---
# --- spawned at run time: training images (tag :<TRACEBLOC_ENV>) ---
```

The header line above those sections reports how many images each holds; treat
that as the count to mirror, rather than any number written down here — the task
set grows, and a count in prose would be wrong the first time it does.

Pass anything after `--` straight through to Helm, so the list reflects the
values you are actually installing with. **The training-image tag is taken from
your values' `env.TRACEBLOC_ENV`** (`prod` when they set none), so pass your
values file and the tags follow it. An older values file may still use the
former name, `env.CLIENT_ENV`, which is read only when `env.TRACEBLOC_ENV` is not
set. `--env stg|prod` exists to enumerate a *different*
environment than the values describe; if it disagrees with the rendered
`TRACEBLOC_ENV`, the script stops and says so rather than picking one, because a
mismatch mirrors the wrong training set.

Copy each into your registry under the **same repository path and tag/digest** (e.g. `mirror.corp.example/tracebloc/jobs-manager:<tag>`, `mirror.corp.example/library/busybox:1.38`). That includes the two run-time sets the script lists separately — the **ingestor** (`ghcr.io/tracebloc/ingestor`, digest-pinned) and the **training images** (`tracebloc/client-<task>-<cpu|gpu>:<TRACEBLOC_ENV>`, one per task x arch), both pulled by jobs-manager only once an experiment starts. Miss them and the install itself is clean; the first experiment is not. Where your values pin the training images on the mirror (`images.training.digestRegistry` set to the mirror's host), the chart section also lists the shared torch parent the GPU training images build from (`tracebloc/torch@sha256:…`); copy it by digest like the rest.

Then point the install at the mirror. **With the standalone installer**, one environment variable moves every image the **chart** pulls:

```bash
# bash (Linux/macOS) — the installer writes global.imageRegistry into the
# generated values.yaml, so every image the chart pulls resolves to the mirror.
export TRACEBLOC_IMAGE_REGISTRY=mirror.corp.example
# If the mirror needs credentials, add these and it mints the pull secret too:
export TRACEBLOC_REGISTRY_USERNAME=<user>
export TRACEBLOC_REGISTRY_PASSWORD=<token>
```

On Windows, set the same variables in PowerShell (`$env:TRACEBLOC_IMAGE_REGISTRY = 'mirror.corp.example'`) before you run `install.ps1`. It runs this same installer inside its WSL2 distro and hands them in, and no value appears on a command line.

**With plain Helm** (no installer), set the same value directly:

```bash
helm install tracebloc tracebloc/client -n tracebloc --create-namespace \
  -f my-values.yaml \
  --set global.imageRegistry=mirror.corp.example
```

```yaml
# ...or in my-values.yaml. Leave dockerRegistry out if the mirror needs no credentials.
global:
  imageRegistry: mirror.corp.example
dockerRegistry:
  create: true                          # without it, no pull secret is made
  server: https://mirror.corp.example   # must be a URL (scheme required)
  username: <user>
  password: <token>
  email: <email>                        # required with create: true
```

> `global.imageRegistry` is a **bare host** (no scheme); `dockerRegistry.server` is the pull-secret's auths key and must be a **URL**. The installer derives `https://<host>` for you. To keep the credentials out of your values, create the pull secret yourself and name it in `dockerRegistry.existingSecret` instead of `create: true`; [`client/values.yaml`](../client/values.yaml) lists the namespaces that need it.

**What the mirror does not cover: k3s itself.** The mirror setting reaches the chart, not k3s, so with the standalone installer these images still come from the public registries:

- **Linux: k3s's own system images** (`rancher/mirrored-*`: the pause image, CoreDNS and the rest), pulled from Docker Hub when the cluster is first created. `list-images.sh` does not list them. Where Docker Hub is blocked, load them before you install: take `k3s-airgap-images-<arch>.tar.zst` from the k3s release the installer uses and put it in `/var/lib/rancher/k3s/agent/images/`, as [k3s's air-gap guide](https://docs.k3s.io/installation/airgap) describes. The preflight check on Linux probes your mirror over HTTPS in place of Docker Hub and `ghcr.io`; when k3s is about to be installed and Docker Hub does not answer, it says so and goes on; without those images the cluster cannot start.
- **macOS: the node image** (`rancher/k3s`, from Docker Hub) and **the node's kernel and init image** (from `ghcr.io`). The installer pulls them itself, so on a Mac the preflight check still needs both registries, beside your mirror.
- **Windows: the WSL2 distro's image** (from `ghcr.io`), which Windows downloads itself, and, inside the distro, **k3s's own system images** from Docker Hub, as on Linux. A Windows machine needs to reach both, beside your mirror.

**2. A fully air-gapped site (no reachable mirror).** Stand up a registry the cluster *can* reach (an internal Harbor/Nexus/Artifactory, or a registry running inside the cluster), mirror the images into it as in option 1 — moving the tarballs across the air gap with `docker save` / `docker load` or `skopeo copy` — then install with `global.imageRegistry` pointed at that internal registry. For the chart's images that single knob is the whole story; k3s's own images are loaded beforehand, as described in option 1.

> **Honest limit:** a site that blocks the registries **and** offers no reachable mirror (not even an internal one) cannot be served — the software isn't reachable by definition. Everything short of that is handleable.

---

## Naming: the release name equals the namespace

**Use the same string for the Helm release and the namespace.** The bundled
installer does this for a new install — `scripts/lib/install-client-helm.sh` runs
`helm upgrade --install <name> … --namespace <name>`, the name taken from
`TRACEBLOC_NAMESPACE` and defaulting to `tracebloc` — so a self-service install
is consistent without anyone choosing. Match it when installing by hand. A client
already installed under another release name keeps it: the installer upgrades that
release in place. The commands on this page use `tracebloc` for both. If your release
has another name (`helm list -A` shows it), use that name in them.

```bash
# good — one name, used twice
helm install tracebloc tracebloc/client --namespace tracebloc --create-namespace -f my-values.yaml

# on a multi-tenant cluster, the tenant namespace is the release name
helm install acme-prod tracebloc/client --namespace acme-prod --create-namespace -f my-values.yaml
```

**Why it matters more than it looks.** Every resource the chart renders is
prefixed with the release name — `<release>-jobs-manager`,
`<release>-auto-upgrade`, `<release>-resource-monitor` — and **Helm cannot rename
a release.** Correcting a release name means uninstall + reinstall, with the
downtime and PV re-binding that implies. A name chosen in thirty seconds is one
you keep.

So, concretely:

- **Do not use a person's name.** It ends up in every resource name on the
  cluster, visible to whoever runs `kubectl` there, permanently.
- **Do not use the environment alone** (`prod`, `stg`) on a cluster that hosts
  more than one tenant — the names collide in shared namespaces.
- **Do keep it DNS-1123 safe, and at most 37 characters.** The chart adds a
  suffix to it, and Kubernetes limits the result. A name too long for the
  chart's CronJobs is refused before anything is created: over 39 characters,
  or over 38 with image refresh on. At 38 or 39 the install works, but some of
  the `helm test` checks get a Job name over Kubernetes' 63 characters. To keep a
  longer release name, set `fullnameOverride` to a shorter one when you install.

## 1. Add the Helm repository (recommended for production)

Released charts are served from `https://tracebloc.github.io/client`. Add the repository and install from it, so you get versioning and `helm upgrade` support.

```bash
# Add the official tracebloc chart repository
helm repo add tracebloc https://tracebloc.github.io/client
helm repo update

# Install with a release name and namespace
helm install tracebloc tracebloc/client \
  --namespace tracebloc \
  --create-namespace \
  -f my-values.yaml
```

---

## 2. Install from a packaged chart (`.tgz`)

Useful for air-gapped or controlled deployments when you have the chart artifact. Each [release](https://github.com/tracebloc/client/releases) carries its chart as `client-<version>.tgz`.

```bash
# After downloading client-<version>.tgz from the releases page or your artifact store
helm install tracebloc ./client-<version>.tgz \
  --namespace tracebloc \
  --create-namespace \
  -f my-values.yaml
```

---

## 3. Install from chart source (development / CI)

When working from a clone of the repo:

```bash
helm install tracebloc ./client \
  --namespace tracebloc \
  --create-namespace \
  -f my-values.yaml
```

---

## Required configuration

An install needs these; the chart does not render without them:

| Value | Description | Example |
|-------|-------------|---------|
| `clientId` | Your Client ID | From the tracebloc dashboard |
| `clientPassword` | The password that goes with it | From the tracebloc dashboard |
| `storageClass` | Where the chart's volumes come from: a storage class your cluster already has (`create: false` and its `name`), or one the chart makes (`create: true`, the default, and a `provisioner`) | See below |

Use a values file and **never** commit secrets. Prefer sealed secrets or a secret manager in production.

**Example minimal values file** (`my-values.yaml`), with a storage class the cluster already has:

```yaml
clientId: "<your-client-id>"
clientPassword: "<your-client-password>"
storageClass:
  create: false
  name: "<your-storage-class>"   # one that `kubectl get storageclass` lists
```

To have the chart make the storage class, set `storageClass.create: true` and name its `provisioner`, with the parameters and mount options it needs. [MIGRATION.md § Key Value Mapping](../client/MIGRATION.md#key-value-mapping) has a complete block each for AKS, EKS, bare metal and OpenShift, with the other settings of that platform.

The chart asks for `ReadWriteMany` volumes. If your storage class offers only `ReadWriteOnce`, set `pvcAccessMode: ReadWriteOnce`.

The images are public, so an install needs no registry credentials. Set `dockerRegistry` only when you pull from a registry that asks for them: see [Blocked container registry](#blocked-container-registry-mirror--air-gapped).

---

## Upgrade and rollback

```bash
# Upgrade to a new chart version (repo install)
helm repo update
helm upgrade tracebloc tracebloc/client -n tracebloc -f my-values.yaml

# Upgrade when using a tgz
helm upgrade tracebloc ./client-<version>.tgz -n tracebloc -f my-values.yaml

# Rollback one revision
helm rollback tracebloc -n tracebloc
```

**The oldest version you can roll back to is 1.18.80**, with `helm rollback` or with
`helm upgrade --version`. Charts before 1.9.205 look for the MySQL passwords in
`<release>-secrets`, where this version no longer writes them, so a downgrade that far
can generate new passwords that the kept database refuses. `helm history tracebloc -n
tracebloc` shows the chart version of each revision.

> **If an upgrade on a running fleet aborts** with `conflict … with "kubectl-patch" … resources.limits.cpu` (or any `conflict occurred while applying`), Helm 4's server-side apply is refusing to take a field a non-Helm manager owns. It is **not** a clean no-op — Helm stops at the first conflict and leaves whatever it already applied in place, so check what landed. Recover with `--server-side=true --force-conflicts` — and mind the post-rollback trap where `--force-conflicts` alone is rejected. Full explanation and the diagnostic in [MIGRATIONS.md § server-side apply conflict](MIGRATIONS.md#helm-upgrade-aborts-with-a-server-side-apply-conflict).

### Upgrading by hand needs cluster scope, not just namespace admin

**Namespace admin is not sufficient to upgrade this chart**, even for a change that
touches nothing cluster-wide. The chart templates cluster-scoped objects — Namespace,
PersistentVolume, StorageClass, PriorityClass, ClusterRole, ClusterRoleBinding and
(on OpenShift) SecurityContextConstraints — and Helm must **read every one of them to
diff a release**. Kubernetes' built-in `admin` ClusterRole contains no rules for
cluster-scoped resources, so an operator holding only `admin` fails on the first such
object, and then on the next:

```
Error: UPGRADE FAILED: could not get information about the resource:
  priorityclasses.scheduling.k8s.io "..." is forbidden: User "..."
  cannot get resource "priorityclasses" ... at the cluster scope
```

Some of these objects have a `create: false` gate (see `priorityClass.create`, for a
PriorityClass your platform manages out-of-band). **Do not use those gates to work
around a permissions error.** `ClusterRole` and `ClusterRoleBinding` have no gate — the
chart's own RBAC depends on them, and re-applying them additionally requires the
`escalate`/`bind` verbs, which Kubernetes withholds regardless of read access. So the
sequence cannot be completed by switching objects off one at a time, and every flag
added along the way **persists into the stored release values**, quietly becoming a
standing configuration change. Grant the access instead.

**On EKS specifically:** an access-scope of `type=cluster` means *"this policy applies in
all namespaces"*, **not** *"this policy grants cluster-scoped resources"*. So
`AmazonEKSAdminPolicy` at `type=cluster` reads as fully privileged while conferring none
of the objects above — you need `AmazonEKSClusterAdminPolicy`. The two readings are easy
to conflate, and the denial shown above (*"forbidden … at the cluster scope"*) sounds
like it contradicts the policy attached to you. It does not; they are different axes.

If your platform grants elevated access temporarily, elevate, upgrade, then drop back —
and **verify you actually dropped back**, since the revert names a policy and a mismatch
leaves the elevation standing while appearing to have reverted.

> **On fleets with `autoUpgrade` enabled.** The in-cluster auto-upgrade CronJob already
> holds a ClusterRole enumerating exactly these kinds, which is why the unattended
> upgrade succeeds where a human `admin` cannot. It runs
> `helm upgrade --reset-then-reuse-values`, so **`--set` values you pass by hand persist**
> across later unattended ticks — they are stored user-supplied values and get replayed
> after the reset. That is deliberate, and it is how an operator override survives; but it
> means a value set as a one-off does not stay a one-off. Note also that the CronJob
> **skips entirely** when the installed chart already matches the latest published
> version, so an hourly schedule is not an hourly `helm upgrade`.
>
> **When an unattended upgrade fails**, the Job's log says which way. An upgrade whose
> workloads do not become ready within `autoUpgrade.timeout` logs one
> `ERROR: UPGRADE TIMEOUT <from> -> <to>` line naming the timeout, whether Helm's
> automatic rollback worked, and the Deployments, StatefulSets, DaemonSets and Jobs
> that were not ready; the Job exits 1 and the next tick tries again. A timeout is
> rarely fixed by raising the timeout: a workload that never becomes ready (a pod that
> cannot reach or log in to its database, an image that cannot be pulled) fails every
> attempt the same way, so look at those pods first
> (`kubectl -n <namespace> get pods`, then `kubectl describe` / `kubectl logs` on the
> one that is not ready). If Helm's rollback **also** fails, the log adds
> `ERROR: ROLLBACK FAILED` with the status the release was left in and the Job exits
> **3**: the release is then `failed` rather than back on its old version, so check
> `helm history <release> -n <namespace>` before anything else.
>
> **A `failed` release with no newer chart to go to** is not repaired by the CronJob. A
> `helm upgrade` run by hand without `--atomic` that fails leaves the release `failed`
> with the new chart version already recorded, so there is nothing left to upgrade to.
> Every tick then exits 1 and logs the recovery: `helm rollback` to the last revision
> `helm history` shows as `deployed`, or the upgrade that failed, run again with the
> same values and `--atomic`.

---

## Uninstall

```bash
helm uninstall tracebloc -n tracebloc
```

PVCs are annotated with `helm.sh/resource-policy: keep` and are **not** deleted by `helm uninstall`. Remove them manually if needed.

---

## Verification

```bash
# Check release status
helm status tracebloc -n tracebloc

# List pods
kubectl get pods -n tracebloc -l app.kubernetes.io/instance=tracebloc
kubectl get pods -n tracebloc -l app=manager
kubectl get pods -n tracebloc -l app=mysql-client
```

---

## Namespace Pod Security Admission labels

Training Jobs run untrusted user-supplied ML code. In addition to the per-pod `securityContext` the chart already applies, you can layer on Kubernetes [Pod Security Admission](https://kubernetes.io/docs/concepts/security/pod-security-admission/) labels on the release namespace for defense-in-depth.

The chart supports two paths:

### New (greenfield) install — chart creates the namespace

Set `namespace.create: true` in your values file. The chart will template a `Namespace` resource with:

- `pod-security.kubernetes.io/warn: restricted` — kubectl warnings on violations
- `pod-security.kubernetes.io/audit: restricted` — audit-log events on violations
- `helm.sh/resource-policy: keep` — `helm uninstall` leaves the namespace and its data intact

Default profile for warn/audit is `restricted`. Enforce (hard rejection) is deliberately left off — the mysql init container runs as UID 0 and would be rejected. The resource-monitor DaemonSet previously blocked enforce too (it uses `hostPath`), but now lives in its own dedicated privileged namespace (`nodeAgents.namespace.name`, default `tracebloc-node-agents`), so it no longer constrains the release namespace.

```yaml
# my-values.yaml
namespace:
  create: true
  podSecurity:
    warn: restricted
    audit: restricted
    # enforce: "" — leave off until the mysql init is refactored
```

### Node-agents namespace (resource-monitor)

The `tracebloc-resource-monitor` DaemonSet mounts `hostPath` volumes (`/proc`, `/sys`, and the filesystems the client stores on — `resourceMonitor.hostStoragePath`, default `/`, plus a second mount of `hostPath.datasetPath` when datasets were relocated off the local tree; all read-only and used only for a `statvfs` free/total reading; see [SECURITY.md §6.6](SECURITY.md)) which Pod Security Admission's `restricted` profile bans outright. The chart isolates it in a dedicated **privileged** namespace (default `tracebloc-node-agents`) so it does not constrain the restricted profile on the release namespace.

```yaml
# my-values.yaml (defaults shown)
nodeAgents:
  namespace:
    create: true                 # set false if managing the namespace out-of-band
    name: tracebloc-node-agents
```

When `create: false`, create the namespace yourself with the required PSA labels:

```bash
kubectl create namespace tracebloc-node-agents
kubectl label namespace tracebloc-node-agents \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/warn=privileged \
  pod-security.kubernetes.io/audit=privileged
```

**Upgrading an existing release** (where the DaemonSet currently lives in the release namespace): Helm will delete the old DaemonSet / ServiceAccount / RoleBinding from the release namespace and recreate them in the node-agents namespace. Expect a brief gap in node metrics during the upgrade (DaemonSet rollout time; ~15s terminationGracePeriod + pod startup). The ClusterRole/ClusterRoleBinding keep the same name and are updated in place.

### Existing namespace — apply labels with kubectl

If the namespace already exists (pre-created by `kubectl create namespace` or `helm install --create-namespace`), leave `namespace.create: false` (the default) and apply the labels yourself:

```bash
kubectl label namespace tracebloc \
  pod-security.kubernetes.io/warn=restricted \
  pod-security.kubernetes.io/audit=restricted
```

---

## Pre-install checklist (production)

- [ ] Values file prepared with your real `clientId`, `clientPassword` and `storageClass` (no placeholders).
- [ ] Secrets injected via a secure mechanism (e.g. CI secrets, sealed secrets), not committed.
- [ ] Platform-specific options set (e.g. `hostPath` for bare-metal, OpenShift `openshift.scc`).
- [ ] Namespace created or `--create-namespace` used.
- [ ] Resource requests/limits and storage sizes reviewed in `values.yaml` (e.g. `pvc.mysql`, `pvc.logs`, `pvc.data`).
- [ ] **MySQL storage is on a LOCAL disk.** The one-line installer's `TRACEBLOC_HOST_DATA_DIR` (and the chart's mysql/logs hostPath) must be local — MySQL/InnoDB corrupts on NFS/CIFS, and the installer preflight fails fast if it is on a network filesystem (including FUSE mounts it can name — sshfs, s3fs, rclone; where the mount table reports only a generic `fuse`/`fuseblk`/`macfuse`, preflight warns instead, since it cannot tell a network mount from a local one). To keep large datasets on a network mount, point the installer's `TRACEBLOC_HOST_DATASET_DIR` at that mount: only the dataset volume moves there; MySQL + logs stay local. The cockpit's Storage meter measures that mount alongside the local disk, so no extra configuration is needed to see the dataset volume filling.
- [ ] Lint and template checked: `helm lint ./client -f my-values.yaml` and `helm template tracebloc ./client -f my-values.yaml --kube-version <your cluster's version>`. `helm template` has no cluster to ask, so without `--kube-version` it renders at Helm's built-in default Kubernetes version. Up to Helm 3.16 that default is below the chart's 1.32 floor, and the render is refused.

---

## Next: ingest your first dataset

With the client running, the typical follow-up is to land a dataset in the cluster's local MySQL so training jobs can read it. The `tracebloc/ingestor` subchart wraps that flow — customers describe the dataset in ~8 lines of YAML and run a single `helm install`. No Dockerfile, no Python script.

The chart **does not transport data into the cluster** — it points at data already accessible on the cluster's shared PVC (`client-pvc` by default, mounted at `/data/shared/` inside the ingestor Pod). Stage your CSV + image / text / annotation files there first; the ingestor chart README documents the `kubectl cp` pattern and production sync alternatives.

### Staging on a local (hostpath) install

On a **hostpath** laptop install (`hostPath.enabled: true`) `/data/shared/` is just a folder on your machine — the dataset dir is `$TRACEBLOC_HOST_DATA_DIR/data/<dataset>` — so you stage a dataset by copying it there directly (no `kubectl cp` needed). It is opt-in, on macOS/Linux, with `TRACEBLOC_STORAGE_MODE=hostpath`. On a Mac, k3s runs in a lightweight VM, and that VM mounts the folder (and `TRACEBLOC_HOST_DATASET_DIR`, when set) at the same path, so the path is the same inside and outside. The VM keeps the folders it was first made with: to move them, remove tracebloc from the Mac, then install again. On Windows, `install.ps1` runs the macOS/Linux installer inside its WSL2 distro, and that installer picks the storage mode there: node-local, below, with the data on the distro's own disk.

The macOS/Linux (k3s) installer defaults to **node-local** storage instead. On **Linux**, k3s runs on this machine itself, so node-local volumes are directories k3s manages under the storage path in [PREREQUISITES.md § Linux](PREREQUISITES.md#linux): stage a dataset with the `kubectl cp` pattern from the ingestor README, never by copying into them. On a Mac the default is node-local too, and the datasets, logs and resume points training uses are kept in `~/.tracebloc/job-data` on the Mac ([PREREQUISITES.md § macOS](PREREQUISITES.md#macos)); `tracebloc delete` removes them.

Use **idempotent** commands so re-running the step (for example after the installer got re-run) never errors on an already-staged dataset:

**macOS / Linux** — `mkdir -p` and `cp -R` (or `rsync -a`) are already idempotent:

```bash
dst="$HOME/.tracebloc/data/shapes-demo"                  # $TRACEBLOC_HOST_DATA_DIR/data/<dataset>
mkdir -p "$dst"
cp -R ~/Downloads/sample_dataset/shapes-demo/. "$dst/"
```

Example: once you've staged a cats-vs-dogs image classification dataset under `/data/shared/cats-dogs/` on the PVC, the `ingest.yaml` describes what's there:

```yaml
# my-cats-dogs.yaml
apiVersion: tracebloc.io/v1
kind: IngestConfig
category: image_classification
table: cats_dogs_train
intent: train
csv: /data/shared/cats-dogs/labels.csv
images: /data/shared/cats-dogs/images/
label: label
```

```bash
helm install my-cats-dogs tracebloc/ingestor \
  --namespace tracebloc \
  --set-file ingestConfig=./my-cats-dogs.yaml
```

The ingestor runs once: validates the data, copies files into the destination directory on the PVC, inserts rows into MySQL, sends metadata to the tracebloc backend, then exits. Repeat per dataset.

Full ingestor documentation, including the schema for every supported category, the auto-update model that keeps the ingestor image current without per-install overrides, and verification commands → **[ingestor/README.md](../ingestor/README.md)**.

Category-specific YAML examples (image classification, object detection, tabular regression, semantic segmentation, text classification, masked language modeling, etc.) → **[dataset templates on docs.tracebloc.io](https://docs.tracebloc.io/create-use-case/templates)**.
