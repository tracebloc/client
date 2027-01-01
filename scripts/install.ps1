# =============================================================================
#  Bootstrap installer (Windows) — the signed-installer trust root, Windows
#  side. This is the PowerShell peer of scripts/install.sh; the two implement
#  the SAME supply-chain guarantee:
#
#    1. Fetch every sub-script from one release tag, never a mutable branch. What is
#       trusted is the manifest signed for that tag (2, 3), not where it came from.
#    2. Verify each fetched sub-script against a signed manifest (sha256) before
#       it runs.
#    3. Anchor the manifest's authenticity with a cosign keyless signature (the
#       same Sigstore machinery the CLI binary + install.sh already use). On the
#       default path the signature is REQUIRED: if cosign is unavailable AND
#       cannot be bootstrapped, the install FAILS CLOSED rather than silently
#       degrading to a checksum fetched over the same channel an on-path attacker
#       controls.
#
#  Usage (PowerShell, as the signed-in user; an administrator is needed only once
#  per machine, to enable WSL, and the installer names that one step):
#    irm https://github.com/tracebloc/client/releases/latest/download/install.ps1 | iex
#  (Only the release asset is stamped with its pinned tag. The raw.githubusercontent
#   .../main/scripts/... copy is this file unstamped, so it refuses to run -- never
#   hand a customer that URL.)
#
#  Developer / unreleased-branch override (UNVERIFIED — not for customers). The
#  sub-scripts are fetched from the raw TREE of $env:TRACEBLOC_SOURCE_REPO (default
#  tracebloc/client, which carries no scripts/ tree), so point it at a source whose
#  tree is readable — a public fork with your branch pushed — and fetch install.ps1
#  itself from that same fork:
#    $env:TRACEBLOC_SOURCE_REPO = "<you>/client"; $env:TRACEBLOC_BRANCH = "<branch>"; $env:TRACEBLOC_ALLOW_UNVERIFIED = "1"
#  ($env:TRACEBLOC_REF = "<vX.Y.Z>" pins another release instead.)
#    irm https://raw.githubusercontent.com/<you>/client/<branch>/scripts/install.ps1 | iex
#
#  macOS / Linux:
#    curl -fsSL https://github.com/tracebloc/client/releases/latest/download/install.sh | bash
#    bash <(curl -fsSL https://tracebloc.io/i.sh)
# =============================================================================
#Requires -Version 5.1

# ── Pinned, immutable release ref ──────────────────────────────────────────
# $DefaultRef is the immutable git tag this bootstrap fetches from. The release
# pipeline rewrites this line on every release so the published installer always
# pins itself to its own release (see .github/workflows/release-helm-chart.yaml
# "Stamp the published installer"). It MUST be a tag (vX.Y.Z), never a branch —
# a tag's bytes can't be moved. Un-stamped, the fail-closed guard below refuses.
$DefaultRef = "__TRACEBLOC_RELEASE_REF__"

# The sub-scripts the Windows bootstrap fetches: the integrity surface, each MUST have a digest in manifest.sha256.
# gen-manifest.sh hashes exactly this set (WINDOWS_FILES); its --check fails CI if the two drift. Keep them in lockstep.
$Files = @(
  # install-wsl.ps1, the one Windows install path (its bash core: Get-CoreScriptKeys), then what it
  # dot-sources from beside itself: the helpers shared with this file (pasted in by the release), its sections.
  "scripts/install-wsl.ps1"
  "scripts/install-base.ps1"
  "scripts/install-wsl-distro.ps1"
  "scripts/install-wsl-gpu.ps1"
  "scripts/install-wsl-record.ps1"
  "scripts/install-wsl-ready.ps1"
  "scripts/install-wsl-account.ps1"
)

# The one runtime Windows sets up: k3s in the tracebloc WSL distro. An unset
# TRACEBLOC_SUBSTRATE takes it, and so does this value; any other is refused by
# name (Assert-WindowsSubstrate). The vocabulary is the install-record schema's
# (properties.substrate.enum); a Pester test holds this value, and the
# variable's name, to it.
$WslSubstrate = 'k3s'

# The Windows floor: Windows 11, whose first build is 22000 (Windows 10 is not
# supported). The floor is the build, not the name: from
# build 22000 on, ProductName still reads "Windows 10".
$WslMinWindowsBuild = 22000

# Keep in lockstep with install.sh COSIGN_VERSION and cli release.yml's
# cosign-installer pin.
$CosignVersion = "v2.6.6"

# Who may SIGN the manifest -- deliberately a DIFFERENT constant from where it is
# DOWNLOADED ($repoRaw / $repoRel in Invoke-Bootstrap). Customers fetch from the
# public mirror (tracebloc/client), but the release is built and cosign-signed in
# the private source repo (renamed from tracebloc/client on 2026-09-17), and the
# keyless certificate's SAN names the repo that RAN the release workflow: releases cut before the rename carry the old name, every
# release after it the new one. Trust exactly those two -- anything else is
# rejected. A verifier pinned to the old name alone fails every post-rename
# release; the CLI shipped that live.
# SAME set as install.sh's SIGNER_REPOS -- a Pester test holds the two in lockstep.
$SignerRepos = 'client|client-dev'
# Derived from that set and narrowed to the exact release workflow on a tag ref
# (every signed release to date carries .../release-helm-chart.yaml@refs/tags/vX.Y.Z),
# anchored at the start so a look-alike host or org cannot prefix its way in.
$SignerIdRe  = "^https://github\.com/tracebloc/($SignerRepos)/\.github/workflows/release-helm-chart\.yaml@refs/tags/v.*"

# The ✖ line of a release whose signature is missing or wrong (TERMINOLOGY.md), and
# what to do when a download did not come through.
$NotSignedLine = "This release isn't signed by tracebloc, so nothing was changed"
$CheckNetworkNext = "Check this machine's connection and proxy, then run the installer again:"

# =============================================================================
#  Logging helpers — match install-wsl.ps1 / install.sh UX.
# =============================================================================
# Outside the markers, so the signed file resets them too: irm | iex keeps $script: per session.
$script:CommonUrl = ''; $script:CommonStop = ''
# >>> install-base.ps1 >>>
# The helpers shared with install-wsl.ps1 are in scripts/install-base.ps1. The release
# pastes it here in place of these lines before it signs this one (release-helm-chart.yaml,
# the stamp step): the signed installer carries them whole and fetches nothing first.
# Unstamped: from beside itself (a checkout), else the main block fetches it from
# Invoke-BootstrapMain's raw tree (ALLOW_UNVERIFIED only, same shapes) or stops (exit 1).
$commonPs1 = if ($PSScriptRoot) { Join-Path $PSScriptRoot 'install-base.ps1' } else { '' }
if ($commonPs1 -and (Test-Path -LiteralPath $commonPs1 -PathType Leaf)) {
  . $commonPs1
} elseif ($env:TRACEBLOC_ALLOW_UNVERIFIED -eq '1') {
  $commonRepo = if ($env:TRACEBLOC_SOURCE_REPO) { $env:TRACEBLOC_SOURCE_REPO } else { 'tracebloc/client' }
  $commonRef = if ($env:TRACEBLOC_REF) { $env:TRACEBLOC_REF } elseif ($env:TRACEBLOC_BRANCH) { $env:TRACEBLOC_BRANCH } else { 'main' }
  $commonBad = @(@($commonRepo.Split('/')) + @($commonRef.Split('/')) | Where-Object { $_ -notmatch '^[A-Za-z0-9._-]+$' -or $_ -eq '.' }).Count
  if ($commonBad -or $commonRepo -notmatch '^[^/]+/[^/]+$' -or "$commonRepo/$commonRef" -match '\.\.' -or ($env:TRACEBLOC_REF -and $commonRef -match '/')) {
    $script:CommonStop = "TRACEBLOC_SOURCE_REPO='$commonRepo' or the ref '$commonRef' is not valid, so nothing was changed."
  } else { $script:CommonUrl = "https://raw.githubusercontent.com/$commonRepo/$commonRef/scripts/install-base.ps1" }
} else {
  $script:CommonStop = "This installer wasn't stamped with a pinned release tag, so it can't verify what it fetches. Install the published release (irm https://tracebloc.io/i.ps1 | iex), or for local development only set `$env:TRACEBLOC_ALLOW_UNVERIFIED = '1'`."
}
# <<< install-base.ps1 <<<

# The banner install.sh draws: "tracebloc · <version>" (a vX.Y.Z tag only), then
# "Setting up tracebloc on your machine" and a rule.
function Write-Banner([string]$Version) {
  Write-Host ""; Write-Host ""
  Write-Host "  " -NoNewline; Write-Host "tracebloc" -ForegroundColor Cyan -NoNewline
  if ($Version -match '^v[0-9]') { Write-Host " $Dot $Version" -ForegroundColor DarkGray } else { Write-Host "" }
  Write-Host ""
  Write-Host "  Setting up tracebloc on your machine"
  Write-Host ""
  Write-Rule
  Write-Host ""; Write-Host ""
}

# This run's log, ~\.tracebloc\install-<stamp>-windows.log beside the core's, handed to
# install-wsl.ps1 as TRACEBLOC_HOST_LOG. A log that cannot be written is no log.
function Get-HostLogStamp { return (Get-Date -Format 'yyyyMMdd-HHmmss') }
function New-HostLog {
  $script:LOG_FILE = $null
  try {
    $dir = Get-HostLogDir
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $path = Join-Path $dir "install-$(Get-HostLogStamp)-windows.log"
    [IO.File]::WriteAllText($path, '')
    $script:LOG_FILE = $path
  } catch { $null = $_ }
  $env:TRACEBLOC_HOST_LOG = $script:LOG_FILE
}

# =============================================================================
#  Ref resolution + validation (mirrors install.sh). Functions THROW on failure
#  so the test suite can assert fail-closed behaviour without the whole process
#  exiting; the main block below turns a throw into a red error + exit 1.
# =============================================================================

# Resolve the ref to fetch from and enforce the immutable-tag guarantees. Precedence:
# $env:TRACEBLOC_REF (pin a different release tag) > the branch override (dev only)
# > the stamped $DefaultRef. Returns the validated ref string, or throws.
function Resolve-InstallRef {
  param(
    [string]$DefaultRef,
    [string]$RefEnv,
    [string]$BranchEnv,
    [bool]$AllowUnverified
  )

  $usingBranch = $false
  if ($RefEnv) {
    $ref = $RefEnv                 # explicit pin — honored as-is (still validated)
  } elseif ($BranchEnv) {
    $ref = $BranchEnv
    $usingBranch = $true
  } else {
    $ref = $DefaultRef
  }

  # If the published installer wasn't stamped with a real tag (e.g. someone ran a
  # raw checkout of install.ps1 off a branch instead of the released artifact),
  # $DefaultRef is still the placeholder. Refuse rather than silently fetch from
  # an unpinned location.
  if ($ref -eq "__TRACEBLOC_RELEASE_REF__") {
    if ($AllowUnverified) {
      Warn "No pinned release ref baked into this installer; falling back to 'main' because TRACEBLOC_ALLOW_UNVERIFIED=1."
      $ref = "main"
      $usingBranch = $true
    } else {
      throw "This installer wasn't stamped with a pinned release tag, so it can't verify what it fetches. Install the published release (irm https://tracebloc.io/i.ps1 | iex), or for local development only set `$env:TRACEBLOC_ALLOW_UNVERIFIED = '1'`."
    }
  }

  # Validate the ref shape (defends the URL we build from it).
  if ($ref -notmatch '^[a-zA-Z0-9._/-]+$') {
    throw "Invalid ref: $ref"
  }

  # A ref that isn't a vX.Y.Z tag is a mutable branch — the exact thing this pin closes.
  # Allow it only under the explicit unverified opt-in, and say so loudly. The
  # version-suffix class is restricted to [A-Za-z0-9.] (e.g. -rc1, .4): a looser
  # trailer would admit '/' and '..', letting a ref like 'v1.2.3-../../heads/main'
  # slip past this gate and fetch off the MUTABLE 'main' branch.
  if ($usingBranch -or $ref -notmatch '^v[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.]+)?$') {
    if ($AllowUnverified) {
      Warn "============================================================================"
      Warn "UNVERIFIED INSTALL: fetching from mutable ref '$ref', signature checks"
      Warn "relaxed. This is for tracebloc development only -- never for a customer or"
      Warn "production box. A moved ref here can run arbitrary privileged code."
      Warn "============================================================================"
    } else {
      throw "'$ref' is not an immutable release tag (expected vX.Y.Z). The bootstrap only trusts content-addressable release tags so a moved branch ref can't change what runs as Administrator on your box. Use a release tag, or for local dev set `$env:TRACEBLOC_ALLOW_UNVERIFIED = '1'`."
    }
  }

  # Belt-and-suspenders: even after the shape checks above, refuse a parent-dir
  # token before the ref is interpolated into a URL. '..' is the traversal lever
  # -- it is what could escape the pinned tag onto a mutable branch
  # -- and it is refused on EVERY path, opt-in or not.
  if ($ref -match '\.\.') {
    throw "Ref '$ref' contains '..' -- refusing to build a fetch URL from it (path-traversal guard)."
  }

  # '/' IS NOT THE LEVER, AND REFUSING IT OUTRIGHT BROKE THE ONLY FLOW IT EXISTS
  # FOR. Every real development branch is `fix/1234-thing` or
  # `feat/...`, so a blanket refusal meant the documented developer override
  # could fetch `develop`, `staging` and `main` and NOTHING ELSE -- while the
  # whole point of the escape hatch is testing unreleased code, which lives on
  # feature branches. Measured on a real Windows box: the install stopped at
  # "contains a path separator" before it did anything.
  #
  # The immutable-tag property is unchanged, because it never rested on '/': a TAG still
  # cannot carry one (the vX.Y.Z shape check above rejects it, so a ref like
  # 'v1.2.3-../../heads/main' is refused twice over -- by that check and by the
  # '..' guard). A '/' is accepted ONLY on the path that has already announced
  # itself as an unverified branch install and printed the four-line warning.
  if ($ref -match '/') {
    if (-not ($usingBranch -and $AllowUnverified)) {
      throw "Ref '$ref' contains a path separator -- only a branch ref under TRACEBLOC_ALLOW_UNVERIFIED may contain one (path-traversal guard)."
    }
    # SEGMENT BY SEGMENT, so a multi-segment ref is held to exactly the same
    # shape as a single-segment one: no empty segment (which is a leading,
    # trailing or doubled slash), and no bare '.'.
    foreach ($seg in $ref.Split('/')) {
      if ($seg -eq '' -or $seg -eq '.' -or $seg -notmatch '^[A-Za-z0-9._-]+$') {
        throw "Ref '$ref' has an invalid path segment -- refusing to build a fetch URL from it (path-traversal guard)."
      }
    }
  }

  return $ref
}

# =============================================================================
#  Fetch + integrity helpers.
# =============================================================================

# ONE backoff schedule for every release download -- the sub-scripts
# Get-WithRetry fetches and the optional trust assets Get-Optional gets -- so the
# two can't drift apart (parity with install.sh's DL_DELAYS). Each entry is the
# wait before the next attempt: $DlDelays.Count + 1 attempts over ~75 s. It used
# to be three attempts 5 s apart, ~10 s in all, and a GitHub 500 on a release
# asset one minute after the release was published outlasted that and failed a
# fresh install. Only a failure a wait can cure is retried: no
# answer (a timeout, a reset, DNS), 408, 429, a 5xx, or a code outside 100-599 (an edge fault); any other 4xx is the
# server's answer and returns at once. Invoke-WebRequest throws on a status alone
# only at 400 and above, so a thrown error that carries a lower status failed in
# transport (the body cut after 200, a redirect whose target never answered) and
# is retried too -- parity with install.sh's _dl_retriable.
$script:DlDelays = @(5, 10, 20, 40)

function Test-DownloadRetriable {
  param([int]$Code)
  return (-not ($Code -ge 400 -and $Code -le 499) -or $Code -eq 408 -or $Code -eq 429)
}

# What each Invoke-WebRequest here takes: the proxy, and install.sh's 300 s bound on a server
# that takes the request and never answers. A body that stops is PowerShell 7.4's second bound,
# and 5.1's own 300 s default; one that is slow but moving is never cut. The unstamped
# installer's fetch of install-base.ps1 comes before the helper, so it passes the URL as set.
$script:DlTimeoutSec = 300
function Get-DownloadArgs {
  $a = if (Get-Command Get-HostProxyArgs -ErrorAction Ignore) { Get-HostProxyArgs } elseif ($env:HTTPS_PROXY) { @{ Proxy = $env:HTTPS_PROXY } } else { @{} }
  $a.TimeoutSec = $script:DlTimeoutSec
  if ((Get-Command Invoke-WebRequest -CommandType Cmdlet).Parameters.ContainsKey('OperationTimeoutSeconds')) { $a.OperationTimeoutSeconds = $script:DlTimeoutSec }
  return $a
}

# TEXT without a proxy's login: on each line, all from the first :// (or quote) to the last @
# goes, since a password may hold a raw / or @.
function Hide-ProxyLogin([string]$Text) { return ($Text -replace '(["'']?[a-z][a-z0-9+.-]*://|["''])[^\r\n]*@', '$1') }

# Fetch $Url to $Dest on the schedule above; $true = fetched, $false = not. Never
# throws. Leaves the last outcome in $script:FetchStatus (the HTTP code, or 'none'
# for no answer), $script:FetchTries, $script:FetchWaited (seconds slept),
# $script:FetchUrl and $script:FetchError, so a refusal can name them.
# Honors $env:HTTPS_PROXY for the corporate-proxy segment. Unlike curl
# in install.sh it does not currently apply $NO_PROXY exclusions or a custom CA
# bundle -- HTTPS_PROXY covers the common case.
$script:FetchStatus = ''
$script:FetchTries = 0
$script:FetchWaited = 0
$script:FetchUrl = ''
$script:FetchError = ''
function Invoke-DownloadOnSchedule {
  param(
    [string]$Url,
    [string]$Dest
  )
  # PS 5.1's progress overlay throttles Invoke-WebRequest massively (its render
  # loop dominates the transfer) and its "Writing request stream" banner reads
  # like a hang. Function-local assignment -- the preference reverts
  # automatically when this function returns.
  $ProgressPreference = 'SilentlyContinue'
  $max = $script:DlDelays.Count + 1
  $script:FetchUrl = $Url
  $script:FetchStatus = ''
  $script:FetchTries = 0
  $script:FetchWaited = 0
  $script:FetchError = ''
  while ($true) {
    $script:FetchTries++
    try {
      $dlArgs = Get-DownloadArgs
      Invoke-WebRequest -Uri $Url -OutFile $Dest -UseBasicParsing -ErrorAction Stop @dlArgs
      $script:FetchStatus = '200'
      return $true
    } catch {
      # PS 5.1 (WebException) and 7 (HttpResponseException) both carry the
      # response's StatusCode; a network error carries no response at all.
      $script:FetchError = Hide-ProxyLogin "$_"
      $code = 0
      try { $code = [int]$_.Exception.Response.StatusCode } catch { $code = 0 }
      if ($code -gt 0) { $script:FetchStatus = "$code" } else { $script:FetchStatus = 'none' }
      if (-not (Test-DownloadRetriable -Code $code)) { return $false }
      if ($script:FetchTries -ge $max) { return $false }
      $delay = $script:DlDelays[$script:FetchTries - 1]
      $note = "Download failed (attempt $($script:FetchTries)/$max, status $($script:FetchStatus)). Retrying in ${delay}s..."
      if ($script:CommonUrl -and -not (Get-Command Warn -ErrorAction Ignore)) { Write-Host "  $note" -ForegroundColor Yellow } else { Warn $note }
      Start-Sleep -Seconds $delay
      $script:FetchWaited += $delay
    }
  }
}

# A sub-script the installer can't run without: fetched on the schedule, or a
# throw naming the URL, the last status and how long it waited.
function Get-WithRetry {
  param(
    [string]$Url,
    [string]$Dest
  )
  if (Invoke-DownloadOnSchedule -Url $Url -Dest $Dest) { return }
  throw "Failed to download $Url (last status: $($script:FetchStatus)) after $($script:FetchTries) attempt(s) over $($script:FetchWaited)s: $($script:FetchError)"
}

# Try a download and never throw -- used for optional assets (manifest
# fall-through, sig/cert/bundle, the cosign checksums) where the caller decides
# fail-closed vs. opt-out. A 404 is an answer (a release cut before signing, or
# before the offline bundle, has no such asset), so it returns at once. A
# timeout, a reset, a 5xx is a blip and gets the same schedule Get-WithRetry
# gives every sub-script. These fetches used to be single-shot, so one dropped
# connection on the manifest refused the whole install as "couldn't fetch the
# integrity checksums" (parity with install.sh's fetch_optional).
function Get-Optional {
  param(
    [string]$Url,
    [string]$Dest
  )
  return (Invoke-DownloadOnSchedule -Url $Url -Dest $Dest)
}

# The cause sentence of a refusal over an optional asset Get-Optional couldn't
# get. $IfMissing is the advice for a 404 (the release doesn't publish it); any
# other status was the network, and pinning a different tag would not have helped.
function Get-FetchRefusalCause {
  param([string]$IfMissing)
  if ($script:FetchStatus -eq '404') { return $IfMissing }
  return "Downloading $($script:FetchUrl) failed after $($script:FetchTries) attempt(s) over $($script:FetchWaited)s (last status: $($script:FetchStatus)) -- check your network or proxy and re-run."
}

# Where to fetch one sub-script from. Customer path -> the RELEASE ASSET
# addressed by basename ("$RepoRel/<name>"), and ONLY the release asset: the
# customer path never reads the source tree, so it can never fetch from
# raw.githubusercontent. Dev/unverified path -> the source TREE
# ("$RepoRaw/scripts/..."), DELIBERATELY tree-only: it does not prefer or fall
# back to the release asset (unlike Confirm-ManifestSignature's manifest fetch,
# which is release-first), because a privileged sub-script must come from exactly
# the one place the operator chose. Coherent only against a ref whose tree
# $RepoRaw serves; set TRACEBLOC_SOURCE_REPO to a source you control (a public
# fork). Parity with install.sh's subscript_url; a Pester test holds the two in
# lockstep.
function Get-SubscriptUrl {
  param(
    [string]$File,
    [string]$RepoRaw,
    [string]$RepoRel,
    [bool]$AllowUnverified
  )
  if ($AllowUnverified) {
    return "$RepoRaw/$File"
  }
  return "$RepoRel/" + (Split-Path -Leaf $File)
}

# Print a dim heartbeat dot every $TickSeconds while $Job runs — a quiet window
# on a multi-minute step reads as a hang and gets killed. Returns
# $true once the job has left the Running state on its own; $false if it is
# still running after $TimeoutSeconds (the job is stopped, caller owns Remove-Job).
function Wait-JobWithTicks {
  param(
    [object]$Job,
    [int]$TimeoutSeconds,
    [int]$TickSeconds = 3
  )
  $elapsed = 0
  $ticked = $false
  while (($Job.State -eq 'Running' -or $Job.State -eq 'NotStarted') -and $elapsed -lt $TimeoutSeconds) {
    Start-Sleep -Seconds $TickSeconds
    $elapsed += $TickSeconds
    if ($Job.State -ne 'Running' -and $Job.State -ne 'NotStarted') { break }
    if (-not $ticked) { Write-Host -NoNewline "  " }
    Write-Host -NoNewline "." -ForegroundColor DarkGray
    $ticked = $true
  }
  if ($ticked) { Write-Host "" }
  if ($Job.State -eq 'Running' -or $Job.State -eq 'NotStarted') {
    Stop-Job $Job -ErrorAction SilentlyContinue
    return $false
  }
  return $true
}

# Get-Optional for a LARGE asset: the same $true/$false, never-throw contract,
# but ONE attempt (a wedged transfer already waits out the timeout below, and a
# retry would wait it out again), and the fetch runs in a background job so the
# parent can tick a liveness dot.
# The job re-applies the TLS 1.2 floor (fresh powershell.exe — PS 5.1 defaults
# to TLS 1.0), silences the progress overlay, and pins its cwd to a local
# directory so UNC-homed roaming profiles don't splash red noise. The
# timeout only bounds a wedged transfer; a slow-but-moving download must never
# be killed — that is the exact failure mode this function exists to prevent.
function Get-OptionalWithTicks {
  param(
    [string]$Url,
    [string]$Dest,
    [int]$TimeoutMinutes = 30
  )
  try { $dlArgs = Get-DownloadArgs } catch {
    $script:FetchUrl = $Url; $script:FetchTries = 1; $script:FetchWaited = 0; $script:FetchStatus = 'none'; $script:FetchError = Hide-ProxyLogin "$_"
    Log "Download of $Url failed: $($script:FetchError)"
    return $false
  }
  $job = Start-Job -InitializationScript { if ($env:SystemRoot) { Set-Location $env:SystemRoot } } -ScriptBlock {
    param($u, $d, $dlArgs)
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -Uri $u -OutFile $d -UseBasicParsing -ErrorAction Stop @dlArgs
  } -ArgumentList $Url, $Dest, $dlArgs

  $script:FetchUrl = $Url; $script:FetchTries = 1; $script:FetchWaited = 0; $script:FetchStatus = 'none'; $script:FetchError = ''; $script:FetchErrorDetail = ''
  if (-not (Wait-JobWithTicks -Job $job -TimeoutSeconds ($TimeoutMinutes * 60))) {
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    $script:FetchError = "still running after $TimeoutMinutes minutes"
    Err "Download still running after $TimeoutMinutes minutes -- giving up: $Url"
    Log "Download of $Url gave up: $($script:FetchError)"
    return $false
  }
  $ok = ($job.State -eq 'Completed')
  # The job's State is the verdict: a request that fails ends it Failed. An error Receive-Job
  # raises says why it failed; after a completed job it is only a log line.
  try { Receive-Job $job -ErrorAction Stop | Out-Null } catch {
    if (-not $ok) { $script:FetchError = Hide-ProxyLogin "$_" }
    # The message alone may not name the call that raised it; the id and the stack do.
    $script:FetchErrorDetail = Hide-ProxyLogin "$_ | $($_.FullyQualifiedErrorId) | $($_.Exception.GetType().FullName) | $($_.ScriptStackTrace) | $($_.InvocationInfo.PositionMessage)"
    Log "Download job error: $($script:FetchErrorDetail)"
  }
  if (-not $ok -and -not $script:FetchError) { $script:FetchError = "job ended $($job.State)" }
  Remove-Job $job -Force -ErrorAction SilentlyContinue
  $ok = ($ok -and (Test-Path -LiteralPath $Dest))
  if ($ok) { $script:FetchStatus = '200' } else {
    if (-not $script:FetchError) { $script:FetchError = 'no file was written' }
    Log "Download of $Url failed: $($script:FetchError)"
  }
  return $ok
}

# The files of this run's folder that Windows runs or trusts, each held open from before its
# hash is checked until the run ends. Windows lets nobody write, replace or remove a file
# held this way, so what was checked is what runs, also in an elevated run, whose temp
# folder the same user's other programs can write. Not the core's .sh files: WSL opens those.
$script:HeldFiles = @{}
function Lock-CheckedFile([string]$Path) {
  if ($script:HeldFiles.ContainsKey($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
  $script:HeldFiles[$Path] = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
}
function Unlock-CheckedFile([string[]]$Path = @($script:HeldFiles.Keys)) {
  foreach ($p in $Path) { if ($script:HeldFiles[$p]) { $script:HeldFiles[$p].Dispose(); $script:HeldFiles.Remove($p) } }
}
# Is BIN, in this run's folder, the build WANT names? Held from before the hash; let go if not.
function Test-PinnedCosign([string]$Bin, [string]$Want) {
  Lock-CheckedFile $Bin
  if ((Get-Sha256 $Bin) -eq $Want) { return $true }
  Unlock-CheckedFile $Bin
  return $false
}

# Resolve a usable cosign into a path. Prefer one already on PATH; else fetch the
# pinned release binary for this OS/arch from the cosign GitHub release and verify
# it against its published checksums before use (a cosign we can't vouch for is no
# better than no cosign). Returns the cosign path, or $null on failure, with
# $script:CosignNotFetched saying whether a download that did not come through was why.
function Resolve-Cosign {
  param([string]$TmpDir)
  $script:CosignNotFetched = $false
  $onPath = Get-Command cosign -ErrorAction SilentlyContinue
  if ($onPath) { return $onPath.Source }

  # BOTH architectures fetch the amd64 build, deliberately.
  #
  # Sigstore has never published a Windows arm64 cosign — not at $CosignVersion,
  # not at any release. `cosign-windows-amd64.exe` is the only Windows asset there
  # is. Asking for `cosign-windows-arm64.exe` (as this did) 404s, Resolve-Cosign
  # returns $null, and a Windows-on-ARM install fails closed reading like a network
  # blip — permanently, since retrying cannot conjure the asset.
  #
  # Running it under Windows-on-ARM's x64 emulation costs nothing that matters:
  # cosign verifies a signature over BYTES, so the instruction set it was compiled
  # for cannot change the verdict, and the binary we hand it is still the native
  # arm64 one. The bootstrapped cosign is checksum-verified below exactly as on
  # amd64, so the trust chain is identical.
  #
  # Do not "fix" this back to $arch. There is nothing on the other end.
  switch ($env:PROCESSOR_ARCHITECTURE) {
    "AMD64" { }
    "ARM64" { }
    default { return $null }
  }
  $base  = "https://github.com/sigstore/cosign/releases/download/$CosignVersion"
  $asset = "cosign-windows-amd64.exe"
  $bin   = Join-Path $TmpDir "cosign.exe"
  $sums  = Join-Path $TmpDir "cosign_checksums.txt"

  # The checksums first (a few KB): they vouch for a handed-down cosign too.
  if (-not (Get-Optional "$base/cosign_checksums.txt" $sums)) {
    $script:CosignNotFetched = ($script:FetchStatus -ne '404')   # a 404 is an answer, not the network
    Log "cosign bootstrap: the checksums download failed (status $($script:FetchStatus), $($script:FetchTries) attempt(s)): $($script:FetchError)"
    return $null
  }

  # cosign_checksums.txt lines: "<sha256>␠␠<asset>". Take the one for our asset.
  $want = $null
  foreach ($line in Get-Content -LiteralPath $sums) {
    $parts = @($line -split '\s+' | Where-Object { $_ -ne '' })
    if ($parts.Count -ge 2 -and $parts[-1] -eq $asset) { $want = $parts[0].ToLower(); break }
  }
  if (-not $want) { Log "cosign bootstrap: $asset is not in cosign_checksums.txt"; return $null }

  # The website shim (tracebloc.io/i.ps1) has usually just fetched and digest-checked
  # this same pinned build to verify THIS script, into its own temp folder, which
  # is not on PATH. TRACEBLOC_COSIGN hands that path down so it is not downloaded a
  # second time (~180 MB). It is copied into this run's folder and
  # hashed there, and used only when it IS the pinned build, so any other file costs
  # one warning and the download below, never trust.
  $handed = $env:TRACEBLOC_COSIGN
  if ($handed) {
    try {
      if (Test-Path -LiteralPath $handed -PathType Leaf) {
        Copy-Item -LiteralPath $handed -Destination $bin -Force -ErrorAction Stop
        if (Test-PinnedCosign $bin $want) { return $bin }
      }
    } catch { Log "cosign bootstrap: could not reuse $handed ($($_.Exception.Message))" }
    Remove-Item -LiteralPath $bin -Force -ErrorAction SilentlyContinue
    Warn "TRACEBLOC_COSIGN ($handed) is not cosign $CosignVersion for Windows -- downloading it instead."
  }

  # A run on this machine before kept the build it verified (Save-CosignCache): copied
  # into this run's folder and hashed there, so the file checked is the file run. Held
  # to the same checksum as a download, so a changed copy costs the download, never trust.
  $cached = Get-CosignCacheFile
  if ($cached -and (Test-Path -LiteralPath $cached -PathType Leaf)) {
    try {
      Copy-Item -LiteralPath $cached -Destination $bin -Force -ErrorAction Stop
      if (Test-PinnedCosign $bin $want) {
        Log "cosign $CosignVersion reused from $cached (checksum-verified)"
        return $bin
      }
      Log "cosign bootstrap: $cached is not the pinned build -- downloading it again"
    } catch { Log "cosign bootstrap: could not reuse $cached ($($_.Exception.Message))" }
    Remove-Item -LiteralPath $bin -Force -ErrorAction SilentlyContinue
  }

  # Set expectations BEFORE the big fetch: this is the bootstrap's one large
  # download, and during v1.9.7-rc.1 FR a healthy install got killed as
  # "frozen" in exactly this window. The size is cosign-windows-amd64.exe's
  # at the pin: 192,825,222 bytes (it said ~17 MB).
  Log "cosign not found -- downloading pinned cosign $CosignVersion (~180 MB) to verify the manifest."
  Show-Live -Keep "Downloading what checks tracebloc's signature (180 MB, a few minutes on a slow network)..."
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  if (-not (Get-OptionalWithTicks "$base/$asset" $bin)) {
    $script:CosignNotFetched = $true
    Log "cosign bootstrap: the cosign download failed after $([math]::Round($sw.Elapsed.TotalSeconds))s: $($script:FetchError)"
    return $null
  }
  if (-not (Test-PinnedCosign $bin $want)) {
    Log "cosign bootstrap: the download's sha256 is not the pinned build's"
    Err "Bootstrapped cosign failed its own checksum -- not using it."
    return $null
  }
  Log "cosign $CosignVersion downloaded and checksum-verified ($([math]::Round($sw.Elapsed.TotalSeconds))s)"
  Save-CosignCache -Bin $bin
  return $bin
}

# Where a verified cosign is kept between runs, so a re-run does not download ~180 MB
# again (W-13): one folder per pinned version under the user's ~\.tracebloc. $null when
# there is no USERPROFILE.
function Get-CosignCacheFile {
  if (-not $env:USERPROFILE) { return $null }
  return (Join-Path (Join-Path (Join-Path (Join-Path $env:USERPROFILE '.tracebloc') 'cache') "cosign-$CosignVersion") 'cosign.exe')
}

# Keeps the verified BIN for the next run, and removes the builds of other pins. Never
# fatal: a run that cannot keep it only downloads it again next time.
function Save-CosignCache {
  param([Parameter(Mandatory)][string]$Bin)
  $file = Get-CosignCacheFile
  if (-not $file) { return }
  try {
    $dir = Split-Path -Parent $file
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Copy-Item -LiteralPath $Bin -Destination $file -Force -ErrorAction Stop
    Get-ChildItem -LiteralPath (Split-Path -Parent $dir) -Directory -Filter 'cosign-*' -ErrorAction SilentlyContinue |
      Where-Object { $_.FullName -ne $dir } |
      ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
  } catch { Log "cosign bootstrap: could not keep cosign in $file ($($_.Exception.Message))" }
}

# Run cosign verify-blob with the fail-closed sentinel + stderr suppression, returning
# $true iff it verified. Shared by Confirm-ManifestSignature's offline-bundle and online
# sig/cert paths so the hardening lives in ONE place:
#  - $LASTEXITCODE is seeded to a NONZERO sentinel first, so a cosign that returns
#    WITHOUT setting it (corrupt / AV-quarantined / wrong exec format) fails closed,
#    never a stale 0 read as "verified".
#  - stderr is merged to stdout and discarded: a native tool writing to stderr would
#    otherwise surface as a NativeCommandError dumping this script's source line +
#    internal identifiers into the console/transcript.
# Can this cosign actually EXECUTE here? A trivial `cosign version`.
#
# Invoke-CosignVerifyBlob fails closed on a binary that won't start (the 255
# sentinel is never overwritten, or the call throws) — correct, but it reports it
# identically to a signature that did not verify. Those are different events with
# different remedies, and only one of them means "this artifact may be tampered
# with". Windows-on-ARM makes the distinction real: the amd64 cosign we fetch runs
# under x64 emulation, and where that emulation is absent the binary cannot start
# at all. Telling that user their download failed verification would be alarming
# and wrong.
#
# Same shape as Invoke-CosignVerifyBlob deliberately: the 255 preset means a
# binary that never runs cannot leave a stale 0 behind.
function Test-CosignRuns {
  param([Parameter(Mandatory)][string]$Cosign)
  $global:LASTEXITCODE = 255
  $prevEAP = $ErrorActionPreference
  try {
    $ErrorActionPreference = 'Continue'
    & $Cosign version 2>&1 | Out-Null
  } catch {
    return $false
  } finally {
    $ErrorActionPreference = $prevEAP
  }
  return ($LASTEXITCODE -eq 0)
}

# -TufRoot: cosign keeps the TUF root it verifies with under $env:TUF_ROOT, else
# under ~/.sigstore/root (v2.4.1 and v3 alike, measured), and nothing removed that
# folder: every install left ~/.sigstore behind. TUF_ROOT is set
# for this one call to a folder inside the run's TmpDir, which goes with it, and put
# back as it was in `finally` -- this script may run in the user's own session
# (irm | iex), where a process variable would outlive it. Their own TUF_ROOT is held
# only to be restored; it never names the cache, and their ~/.sigstore is never
# written. A ~/.sigstore an earlier install left stays: it cannot be told from one
# the user's own cosign made.
function Invoke-CosignVerifyBlob {
  param([Parameter(Mandatory)][string]$Cosign, [Parameter(Mandatory)][string[]]$VerifyArgs,
        [Parameter(Mandatory)][string]$TufRoot)
  $global:LASTEXITCODE = 255
  $prevEAP = $ErrorActionPreference
  $prevTuf = [Environment]::GetEnvironmentVariable('TUF_ROOT', 'Process')
  try {
    $ErrorActionPreference = 'Continue'
    [Environment]::SetEnvironmentVariable('TUF_ROOT', $TufRoot, 'Process')
    & $Cosign @VerifyArgs 2>&1 | Out-Null
  } catch {
    return $false
  } finally {
    $ErrorActionPreference = $prevEAP
    # Unset stays unset: on .NET 9 and later (pwsh 7.5+), setting a variable to
    # $null keeps it, empty, so the restore would leave TUF_ROOT="" in the session.
    if ($null -eq $prevTuf) {
      Remove-Item Env:TUF_ROOT -ErrorAction SilentlyContinue
    } else {
      [Environment]::SetEnvironmentVariable('TUF_ROOT', $prevTuf, 'Process')
    }
  }
  return ($LASTEXITCODE -eq 0)
}

# Authenticate manifest.sha256 with cosign keyless before trusting a single digest
# in it. The signing identity is the client release workflow's OIDC certificate
# (same chain as install.sh + the CLI binary). Fail-closed unless the operator
# explicitly accepted the risk. Throws on failure.
function Confirm-ManifestSignature {
  param(
    [string]$Manifest,
    [string]$RepoRel,
    [string]$Ref,
    [string]$TmpDir,
    [bool]$AllowUnverified
  )
  # An explicit corporate CA can't be wired into cosign via env on Windows: cosign is
  # Go, and Go on Windows reads the certificate store and IGNORES SSL_CERT_FILE.
  # So there's nothing to export here — the CA must live in the Windows
  # store (Cert:\LocalMachine\Root), or use the offline installer path.
  # We still validate the path so a typo fails fast with a clear message rather than
  # a later generic cosign authenticity error.
  $ca = if ($env:TRACEBLOC_CA_BUNDLE) { $env:TRACEBLOC_CA_BUNDLE } elseif ($env:CURL_CA_BUNDLE) { $env:CURL_CA_BUNDLE } else { $null }
  if ($ca) {
    if (-not (Test-Path -LiteralPath $ca -PathType Leaf)) {
      throw "A CA bundle is set (TRACEBLOC_CA_BUNDLE/CURL_CA_BUNDLE) but no such file exists at '$ca' - fix its path and re-run."
    }
    # Existence isn't enough: a present-but-unreadable file must fail here too (mirrors
    # bash's -r and Resolve-CaBundle), not as a later generic cosign error.
    try { [System.IO.File]::OpenRead($ca).Dispose() }
    catch { throw "A CA bundle is set (TRACEBLOC_CA_BUNDLE/CURL_CA_BUNDLE) but '$ca' can't be read ($($_.Exception.Message)) - fix its permissions and re-run." }
  }

  $cosign = Resolve-Cosign -TmpDir $TmpDir
  if (-not $cosign) {
    if ($AllowUnverified) {
      Warn "cosign unavailable -- the installer's signature NOT verified (TRACEBLOC_ALLOW_UNVERIFIED=1)."
      Warn "Proceeding on checksum-only integrity. Not for production."
      return
    }
    if ($script:CosignNotFetched) {
      Stop-Setup -What "Couldn't check that this release is signed by tracebloc" -Next $CheckNetworkNext -Reason ("cosign, which checks the installer's signature, couldn't be downloaded, so the installer was not run. " + (Get-FetchRefusalCause ''))
    }
    Stop-Setup -What "Couldn't check that this release is signed by tracebloc" -Next "Install cosign (https://docs.sigstore.dev/cosign/installation/), then run the installer again:" -Reason "cosign is required to verify the installer's signature and couldn't be found or bootstrapped. Refusing to fall back to an unauthenticated, same-channel checksum. Fix: install cosign (https://docs.sigstore.dev/cosign/installation/) and re-run, or for local development only set `$env:TRACEBLOC_ALLOW_UNVERIFIED = '1'`."
  }

  # We have a cosign; prove it can run before any failure it reports is read as a
  # bad signature. On Windows-on-ARM the amd64 build (the only one sigstore ships)
  # needs x64 emulation; without it the binary never starts. Still fail closed —
  # but say the true reason, because "your download may be tampered with" and "the
  # verifier won't start on this machine" call for opposite reactions.
  if (-not (Test-CosignRuns $cosign)) {
    if ($AllowUnverified) {
      Warn "cosign can't run on this machine -- the installer's signature NOT verified (TRACEBLOC_ALLOW_UNVERIFIED=1)."
      Warn "Proceeding on checksum-only integrity. Not for production."
      return
    }
    # Deliberately suggests no second cosign. We already HAVE a cosign
    # here -- it will not start. Another copy of the same amd64 build, the only one
    # sigstore publishes, reproduces the failure exactly. A remedy that cannot clear
    # the error is worse than none: it costs the user a round trip and teaches them
    # the message is noise.
    Stop-Setup -What "Couldn't check that this release is signed by tracebloc" -Next "Allow cosign.exe in your antivirus, then run the installer again:" -Reason "cosign was obtained but won't run on this machine, so the installer's signature can't be checked. This is NOT a failed verification -- nothing suggests the download is bad. Two things cause it: security software may have quarantined or blocked the downloaded cosign.exe (check your antivirus / SmartScreen and allow it); or, on Windows-on-ARM, x64 emulation is unavailable -- Windows 11 on ARM includes it, Windows 10 on ARM may not, and sigstore publishes no native arm64 cosign to fall back on, so one would have to be built from source and put on PATH. For local development only you can set `$env:TRACEBLOC_ALLOW_UNVERIFIED = '1'`."
  }

  # A cosign this run downloaded (into its own temp folder) goes to what runs next,
  # as install.sh exports it: install-wsl.ps1 inherits it, and so does the CLI
  # installer it starts (Install-HostCli), which reuses it after the same checksum
  # check instead of downloading another ~180 MB. The folder is
  # removed only after install-wsl.ps1 exits. A cosign from PATH is not handed
  # down (the CLI installer finds that one itself); for one the shim handed down,
  # this run's checked copy is. Invoke-Bootstrap puts the session's own value back.
  if ($cosign -eq (Join-Path $TmpDir "cosign.exe")) { $env:TRACEBLOC_COSIGN = $cosign }

  # The keyless signing identity: the release workflow's OIDC cert, from the ONE
  # declaration at the top ($SignerIdRe -- both repo names, exact workflow),
  # held to the tag asked for: an older release's signed manifest served as $Ref is
  # refused. SAME pins as install.sh; shared by both verification paths below.
  $idRe   = ($SignerIdRe -replace 'v\.\*$', '') + [regex]::Escape($Ref) + '$'
  $issuer = 'https://token.actions.githubusercontent.com'

  # OFFLINE Sigstore bundle first: the bundle carries the Rekor inclusion
  # proof, so this verifies signature + cert identity + tlog inclusion with NO live
  # Rekor call — immune to networks that block/TLS-inspect sigstore, and the only
  # path that verifies our short-lived keyless cert once it has expired (its embedded
  # timestamp proves the cert was valid at signing). Releases cut before the bundle
  # existed 404 here and fall through to the online .sig/.cert path; so does a bundle
  # that doesn't verify — the online path does the SAME full keyless check, just
  # needing live Rekor, so this is a fallback, never a downgrade.
  $tufRoot = Join-Path $TmpDir "sigstore-root"
  $bundle = Join-Path $TmpDir "manifest.sha256.bundle"
  if (Get-Optional "$RepoRel/manifest.sha256.bundle" $bundle) {
    if (Invoke-CosignVerifyBlob -TufRoot $tufRoot $cosign @(
          'verify-blob',
          '--bundle', $bundle,
          '--certificate-identity-regexp', $idRe,
          '--certificate-oidc-issuer', $issuer,
          '--offline',
          $Manifest)) {
      Log "Download verified as published by tracebloc."
      $script:SignatureOk = $true
      return
    }
  }

  $sig  = Join-Path $TmpDir "manifest.sha256.sig"
  $cert = Join-Path $TmpDir "manifest.sha256.cert"
  if (-not (Get-Optional "$RepoRel/manifest.sha256.sig"  $sig) -or
      -not (Get-Optional "$RepoRel/manifest.sha256.cert" $cert)) {
    if ($AllowUnverified) {
      Warn "The installer's signature isn't published for this ref -- not verified (TRACEBLOC_ALLOW_UNVERIFIED=1)."
      return
    }
    $why = "Couldn't fetch the installer's signature for this release -- can't confirm the download is authentic. " + (Get-FetchRefusalCause "This release doesn't publish one. Pin a release tag that ships it.")
    if ($script:FetchStatus -eq '404') { Stop-Setup -Reason $why -What $NotSignedLine }
    Stop-Setup -Reason $why -What "Couldn't download the installer" -Next $CheckNetworkNext
  }

  if (Invoke-CosignVerifyBlob -TufRoot $tufRoot $cosign @(
        'verify-blob',
        '--certificate-identity-regexp', $idRe,
        '--certificate-oidc-issuer', $issuer,
        '--certificate', $cert,
        '--signature', $sig,
        $Manifest)) {
    Log "Download verified as published by tracebloc."
    $script:SignatureOk = $true
  } else {
    Stop-Setup -What $NotSignedLine -Reason "Couldn't confirm the installer download is authentic, so the install stopped before changing anything on your machine."
  }
}

# Verify each fetched sub-script against the signed manifest. A missing manifest
# entry or a digest mismatch ABORTS — before any privileged sub-script runs.
function Confirm-ScriptIntegrity {
  param(
    [string]$Manifest,
    [string]$TmpDir,
    [string[]]$Files
  )
  foreach ($f in $Files) {
    $rel      = $f                                   # manifest keys are repo-relative: scripts/...
    $local    = Join-Path $TmpDir ($f -replace '^scripts/', '')
    $expected = Find-ManifestDigest -ManifestPath $Manifest -Key $rel
    if (-not $expected) {
      Stop-Setup -What $NotSignedLine -Reason "$rel isn't in the installer's signed checksum list -- refusing to run it."
    }
    if ($f -like '*.ps1') { Lock-CheckedFile $local }
    $actual = Get-Sha256 -Path $local
    if ($actual -ne $expected) {
      Stop-Setup -What $NotSignedLine -Reason "Integrity check FAILED for $rel`n          expected: $expected`n          actual:   $actual`n        Someone may have tampered with the installer. Aborting before any privileged step runs."
    }
  }
  Log "all installer scripts verified against the signed manifest"
}

# This machine's Windows build and name, from one registry key, or $null where
# they cannot be read (off Windows, the test suite). Below build 22000 the key's
# ProductName is the machine's own ("Windows 10 Pro", "Windows Server 2022
# Datacenter"), so a refusal can name it.
function Get-WindowsBuildInfo {
  try {
    $cv = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
    return [pscustomobject]@{ Build = [int]$cv.CurrentBuildNumber; Name = [string]$cv.ProductName }
  } catch { return $null }
}

# Assert-WslWindowsBuild -- the install refuses Windows older than Windows 11 by
# name. A build it cannot read is refused too, saying what it could not read: one
# contract with the Mac floor, whose verdict refuses a macOS version it cannot read.
function Assert-WslWindowsBuild {
  $os = Get-WindowsBuildInfo
  if ($null -eq $os) {
    Stop-Setup -What "Couldn't read this PC's Windows version $Dot tracebloc needs Windows 11" -Reason "This installer could not read this machine's Windows build (CurrentBuildNumber under HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion), so it cannot tell whether this is Windows 11. The tracebloc install needs Windows 11 (build $WslMinWindowsBuild or later)."
  }
  if ($os.Build -lt $WslMinWindowsBuild) {
    $name = if ($os.Name) { $os.Name } else { 'Windows' }
    Stop-Setup -What "This PC runs $name $Dot tracebloc needs Windows 11" -Next 'Update to Windows 11, then run the installer again:' -Reason "This machine runs $name (build $($os.Build)). The tracebloc install needs Windows 11 (build $WslMinWindowsBuild or later). Update to Windows 11, then run the install again."
  }
}

# Assert-64BitProcess -- a 32-bit PowerShell ("Windows PowerShell (x86)") is refused by
# name: its System32 is SysWOW64, which has no wsl.exe, so nothing after this could work.
function Test-64BitProcess { return [Environment]::Is64BitProcess }
function Assert-64BitProcess {
  if (Test-64BitProcess) { return }
  Stop-Setup -What "This is the 32-bit PowerShell $Dot tracebloc needs the 64-bit one" -Next 'Open "Windows PowerShell", not "Windows PowerShell (x86)", then run the installer again:' -Reason 'This installer was run in a 32-bit PowerShell, which cannot reach WSL. Nothing was changed. Open the 64-bit one ("Windows PowerShell", not "Windows PowerShell (x86)"), then run the install again.'
}

# Assert-WindowsSubstrate -- Windows sets up one runtime, $WslSubstrate in the
# tracebloc WSL distro. Any other TRACEBLOC_SUBSTRATE is refused by name, as the
# shell installer refuses a runtime it cannot set up: never read as the distro, so
# a run that asked for another runtime does not get the distro instead. Blank means
# unset, as for every TRACEBLOC_* setting.
function Assert-WindowsSubstrate {
  $asked = [string]$env:TRACEBLOC_SUBSTRATE
  if ($asked -and $asked -cne $WslSubstrate) {
    Stop-Setup -What "TRACEBLOC_SUBSTRATE='$asked' is not one the installer sets up on Windows" -Next 'Unset TRACEBLOC_SUBSTRATE, then run the installer again:' -Reason "TRACEBLOC_SUBSTRATE='$asked' is not a runtime this installer can set up on Windows (it supports: $WslSubstrate, in the tracebloc WSL distro). Nothing was changed. Unset it, then run the install again."
  }
}

# =============================================================================
#  BEFORE ANYTHING IS DOWNLOADED: A MACHINE THAT IS ALREADY SET UP (W-35, F-54)
# =============================================================================
# install.sh's early bailout, for Windows. On a machine this installer set up (it has
# a host record), before the ~180 MB cosign or anything else is fetched:
#   - a client of another stage than this run's (TRACEBLOC_ENV) is refused by name, in
#     the core's words (lib/assess.sh _assess_refuse_stage_mismatch);
#   - a healthy one (tracebloc doctor exits 0) already on this release says so and
#     stops: nothing is downloaded or reinstalled. Not when its last run did not finish.
# Anything it cannot read is no answer, and the install goes on as before.
$HostDistroName = 'tracebloc'

# Why this run skips the early answer, or $null: an explicit (re)install request, as
# install.sh's _tb_bail_ok reads it.
function Get-HostEarlySkipReason {
  if ($env:TRACEBLOC_FORCE_REINSTALL -eq '1') { return 'TRACEBLOC_FORCE_REINSTALL=1' }
  if ($env:TRACEBLOC_ALLOW_UNVERIFIED -eq '1') { return 'TRACEBLOC_ALLOW_UNVERIFIED=1' }
  if ($env:TRACEBLOC_REF -or $env:TRACEBLOC_BRANCH) { return 'a pinned TRACEBLOC_REF or TRACEBLOC_BRANCH' }
  if ($env:TRACEBLOC_UPGRADE_CLI -eq '1') { return 'TRACEBLOC_UPGRADE_CLI=1' }
  return $null
}

# A stage as the core names it: '' and production are prod, staging is stg.
function ConvertTo-HostStage([string]$Stage) {
  $s = "$Stage".Trim().ToLowerInvariant()
  switch ($s) {
    '' { return 'prod' }
    'production' { return 'prod' }
    'staging' { return 'stg' }
  }
  return $s
}
# The stage as a person says it: stg is staging (lib/assess.sh _assess_stage_label).
function Get-HostStageLabel([string]$Stage) { if ($Stage -eq 'stg') { return 'staging' } return $Stage }

# The host record (install-wsl-record.ps1 writes it), parsed, or $null.
function Read-HostRecordEarly {
  if (-not $env:USERPROFILE) { return $null }
  $path = Join-Path (Join-Path $env:USERPROFILE '.tracebloc') 'install-record.json'
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
  try { return (Get-Content -Raw -LiteralPath $path -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop) } catch { return $null }
}

# Did the last run not finish? It left install-wsl-record.ps1's marker, in any state.
function Test-HostInstallUnfinished {
  if (-not $env:USERPROFILE) { return $false }
  return (Test-Path -LiteralPath (Join-Path (Join-Path $env:USERPROFILE '.tracebloc') 'install-in-progress.json'))
}

# Runs FILE with ARGUMENTLIST (words with no space or quote), STDIN written to it, for at
# most TIMEOUTSEC. Returns @{ Code; Out }: Code is $null when it did not start or finish.
function Invoke-HostProbe {
  param([string]$File, [string[]]$ArgumentList, [string]$Stdin, [int]$TimeoutSec = 20)
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $File
  $psi.Arguments = ($ArgumentList -join ' ')
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.RedirectStandardInput = $true
  $psi.CreateNoWindow = $true
  # Invoke-CoreRun's switch (install-wsl.ps1): on a UTF-8 console 5.1 puts a byte-order mark
  # ahead of STDIN, and sh takes it as part of the script's first word.
  $restore = $null
  try {
    $enc = Get-ConsoleInputEncoding
    if ($enc.GetPreamble().Length -gt 0) { Set-ConsoleInputEncoding -Encoding (New-Object System.Text.UTF8Encoding $false); $restore = $enc }
  } catch { $null = $_ }
  try { $p = [System.Diagnostics.Process]::Start($psi) } catch { return @{ Code = $null; Out = '' } } finally {
    if ($null -ne $restore) { try { Set-ConsoleInputEncoding -Encoding $restore } catch { $null = $_ } }
  }
  try {
    $errTask = $p.StandardError.ReadToEndAsync()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    try {
      if ($Stdin) { $p.StandardInput.Write($Stdin) }
      $p.StandardInput.Close()
    } catch [System.IO.IOException] { $null = $_ }
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
      try { $p.Kill() } catch { $null = $_ }
      return @{ Code = $null; Out = '' }
    }
    $p.WaitForExit()
    $null = $errTask.Result
    return @{ Code = $p.ExitCode; Out = [string]$outTask.Result }
  } finally { $p.Dispose() }
}

# The script Read-HostInstalledStage runs in the distro, as root: install.sh's
# _tb_stage_matches read on k3s's own kubeconfig. It prints stage=<value> for the one
# client release, stage-none for none, and exits non-zero when it cannot tell. The
# values hold secrets: only the stage leaves the distro.
$HostStageScript = @'
K=/etc/rancher/k3s/k3s.yaml
PATH=/usr/local/bin:/usr/bin:/bin:$PATH; export PATH
[ -r "$K" ] || exit 3
all=$(helm --kubeconfig "$K" list -A --deployed --failed --pending --uninstalling 2>/dev/null </dev/null) || exit 3
rel_ns=$(printf '%s\n' "$all" | awk '/[[:space:]]client-[0-9]/ { n++; if (n == 1) first = $1 " " $2 } END { if (n == 1) print first; else if (n > 1) print "many" }')
[ -n "$rel_ns" ] || { echo stage-none; exit 0; }
[ "$rel_ns" != many ] || exit 3
set -- $rel_ns
v=$(helm --kubeconfig "$K" get values "$1" -n "$2" 2>/dev/null </dev/null) || exit 3
printf '%s\n' "$v" | awk '
  /^[^[:space:]#]/ { in_env = ($0 ~ /^env:/); next }
  in_env && /^[[:space:]]+(TRACEBLOC_ENV|CLIENT_ENV):/ {
    k=$1; sub(/:$/, "", k); x=$0; sub(/^[^:]*:[[:space:]]*/, "", x); gsub(/["\047[:space:]]/, "", x)
    if (x != "") val[k] = x
  }
  END { print "stage=" (val["TRACEBLOC_ENV"] != "" ? val["TRACEBLOC_ENV"] : val["CLIENT_ENV"]) }'
'@

# The stage the client in the tracebloc WSL distro was installed for: 'prod' or 'stg',
# 'none' when its cluster has no client, $null when it cannot tell. The script goes in
# on stdin, so no word of it is quoted for wsl.exe.
function Read-HostInstalledStage {
  $script = ($HostStageScript -replace "`r", '') + "`n"
  $r = Invoke-HostProbe -File 'wsl.exe' -ArgumentList @('-d', $HostDistroName, '-u', 'root', '--exec', 'sh', '-s') -Stdin $script -TimeoutSec 30
  if ($r.Code -ne 0) { Log "Early check: the installed stage could not be read (exit $($r.Code))."; return $null }
  $lines = @(($r.Out -replace "`0", '') -split "`r?`n")
  if ($lines -contains 'stage-none') { return 'none' }
  $line = @($lines | Where-Object { $_ -like 'stage=*' })
  if ($line.Count -ne 1) { Log 'Early check: the installed stage could not be read (no stage line).'; return $null }
  return (ConvertTo-HostStage $line[0].Substring(6))
}

# The host's tracebloc CLI, or $null.
function Find-HostCliEarly {
  $c = Get-Command tracebloc -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($c) { return $c.Source }
  if ($env:LOCALAPPDATA) {
    $p = Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'Programs') 'tracebloc') 'tracebloc.exe'
    if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
  }
  return $null
}

# Does `tracebloc doctor` say this machine is healthy: exit 0 within
# TRACEBLOC_DOCTOR_TIMEOUT seconds (20 by default)? Anything else is no.
function Test-HostDoctorHealthy([string]$Cli) {
  $t = 20
  if ("$env:TRACEBLOC_DOCTOR_TIMEOUT" -match '^[0-9]+$' -and [int]$env:TRACEBLOC_DOCTOR_TIMEOUT -gt 0) { $t = [int]$env:TRACEBLOC_DOCTOR_TIMEOUT }
  $r = Invoke-HostProbe -File $Cli -ArgumentList @('doctor') -TimeoutSec $t
  Log "Early check: tracebloc doctor exited $($r.Code)."
  return ($r.Code -eq 0)
}

# The CLI's version (`tracebloc version`'s second word, no leading v), or ''.
function Get-HostCliVersionEarly([string]$Cli) {
  $r = Invoke-HostProbe -File $Cli -ArgumentList @('version') -TimeoutSec 10
  if ($r.Code -ne 0) { return '' }
  $first = @($r.Out -split "`r?`n" | Where-Object { $_ })[0]
  $w = @("$first" -split '\s+' | Where-Object { $_ })
  if ($w.Count -ge 2) { return $w[1].TrimStart('v') }
  return ''
}

# What this run does on a machine that may be set up already, before any download:
#   @{ Action = 'install' }                      no early answer: the install goes on
#   @{ Action = 'refuse'; Installed; Wanted }    a client of another stage
#   @{ Action = 'up-to-date'; Cli; Release }     healthy, and on this installer's release
function Get-HostEarlyAnswer {
  param([string]$DefaultRef)
  $go = @{ Action = 'install' }
  $skip = Get-HostEarlySkipReason
  if ($skip) { Log "Early check: skipped ($skip)."; return $go }
  $rec = Read-HostRecordEarly
  if (-not $rec) { return $go }
  $installed = Read-HostInstalledStage
  if (-not $installed -or $installed -eq 'none') { return $go }
  $wanted = ConvertTo-HostStage "$env:TRACEBLOC_ENV"
  # A stage no table knows is install-wsl.ps1's to refuse by name (Assert-HostStageKnown).
  if ($wanted -notin @('prod', 'stg')) { return $go }
  if ($installed -ne $wanted) { return @{ Action = 'refuse'; Installed = $installed; Wanted = $wanted } }
  # The record names a release before the client is upgraded to it, so it proves nothing here.
  if (Test-HostInstallUnfinished) { Log 'Early check: the last install did not finish: installing.'; return $go }
  $release = "$($rec.installer_version)".TrimStart('v')
  if (-not $release -or $release -ne "$DefaultRef".TrimStart('v')) {
    Log "Early check: this machine runs release '$release' and this installer is ${DefaultRef}: installing."
    return $go
  }
  $cli = Find-HostCliEarly
  if (-not $cli) { return $go }
  if (-not (Test-HostDoctorHealthy $cli)) { return $go }
  return @{ Action = 'up-to-date'; Cli = (Get-HostCliVersionEarly $cli); Release = $release }
}

# Acts on Get-HostEarlyAnswer: a refusal stops the run; up to date says so and returns
# $true (the run ends there); anything else returns $false and the install goes on.
function Invoke-HostEarlyAnswer {
  param([string]$DefaultRef)
  $a = Get-HostEarlyAnswer -DefaultRef $DefaultRef
  if ($a.Action -eq 'refuse') {
    $have = Get-HostStageLabel $a.Installed
    $want = Get-HostStageLabel $a.Wanted
    Log "Early check: this machine runs a $have client and this run installs a $want one; refusing."
    Stop-Setup -What "This machine is set up for $have, not $want" -Next "To keep it, run the $have install command. To install $want here instead, remove this one first, then run the $want install command again:" -Command 'tracebloc login; tracebloc delete' -Reason "This machine runs a $have client, and this command installs a $want client. tracebloc runs one secure environment per machine and never switches its stage in place. Nothing was downloaded or changed."
  }
  if ($a.Action -eq 'up-to-date') {
    $cli = if ($a.Cli) { "CLI $($a.Cli), " } else { '' }
    Ok "tracebloc is already up to date (${cli}release $($a.Release)) on this machine."
    Write-MachineLine 'Already set up and healthy -- nothing to download or install.'
    Write-Host ""
    Write-Host "  Run " -NoNewline; Write-Host "tracebloc" -ForegroundColor Cyan -NoNewline; Write-Host " to manage your secure environment."
    Write-Host "  To repair or reinstall it:  " -NoNewline; Write-Host "`$env:TRACEBLOC_FORCE_REINSTALL = '1'; $InstallCommand" -ForegroundColor Cyan
    return $true
  }
  return $false
}

# =============================================================================
#  Orchestration.
# =============================================================================
function Invoke-Bootstrap {
  param([object[]]$BootstrapArgs)

  $label = if ($env:TRACEBLOC_REF) { $env:TRACEBLOC_REF } else { $DefaultRef }
  Write-Banner $label
  # The bootstrap takes no arguments, and install-wsl.ps1 takes only the tree. One
  # it was given is refused before anything is fetched, so a -Help never installs.
  if ($BootstrapArgs -and $BootstrapArgs.Count -gt 0) {
    Stop-Setup -What "The installer takes no arguments, and it was given: $($BootstrapArgs -join ' ')" -Next 'Run it again without them:' -Reason "This installer takes no arguments, and it was given: $($BootstrapArgs -join ' '). Nothing was changed. Run it again without them."
  }
  # The runtime asked for, the Windows floor and a 64-bit shell, before anything is fetched.
  Assert-WindowsSubstrate
  Assert-WslWindowsBuild
  Assert-64BitProcess
  if (Invoke-HostEarlyAnswer -DefaultRef $DefaultRef) { Complete-Bootstrap -Code 0; return }

  $allowUnverified = ($env:TRACEBLOC_ALLOW_UNVERIFIED -eq "1")
  # TRACEBLOC_REF alone pins the release, TRACEBLOC_BRANCH alone a branch, as in install.sh.
  $refEnv    = $env:TRACEBLOC_REF
  $branchEnv = $env:TRACEBLOC_BRANCH
  $ref = Resolve-InstallRef -DefaultRef $DefaultRef -RefEnv $refEnv -BranchEnv $branchEnv -AllowUnverified $allowUnverified

  # Everything the customer path fetches -- the sub-scripts (attached as flat
  # release assets by basename), the signed manifest, and its cosign sig/cert --
  # is served from the RELEASE ASSETS ($repoRel): the public mirror
  # carries no scripts/ tree (its default branch is .github + README only, and no
  # tag exposes scripts/), so the old raw-by-tag transport 404s for every customer
  # tag; and even where a tree IS present on the mirror it tracks only the newest
  # stable publish, so raw-by-tag of an older or pre-release tag would serve
  # another release's bytes and fail the signature check. Release assets are
  # published per tag, so they are the correct transport for the sub-script
  # content. Every fetched byte is still verified against the signed manifest
  # below, so serving from the release changes the transport, not the integrity
  # guarantee.
  #
  # $repoRaw is the source TREE, a dev/unverified-only transport. It reads from
  # $TRACEBLOC_SOURCE_REPO (default tracebloc/client, which has no scripts/ tree),
  # so a maintainer iterating on an unreleased branch points it at a source whose
  # raw tree is readable -- a public fork. Validate the owner/repo shape before it
  # is interpolated into a URL: exactly one '/' and shell-safe chars. The character
  # class admits '.', so a segment could be all dots ('a/..' matches) -- reject '..'
  # explicitly, the same parent-dir traversal lever $ref guards against.
  $sourceRepo = if ($env:TRACEBLOC_SOURCE_REPO) { $env:TRACEBLOC_SOURCE_REPO } else { "tracebloc/client" }
  if ($sourceRepo -notmatch '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' -or $sourceRepo -match '\.\.') {
    throw "TRACEBLOC_SOURCE_REPO='$sourceRepo' is not a valid owner/repo."
  }
  $repoRaw = "https://raw.githubusercontent.com/$sourceRepo/$ref"
  $repoRel = "https://github.com/tracebloc/client/releases/download/$ref"

  # Unpredictable, per-run temp dir (a GUID, not Get-Random) that must NOT already
  # exist — defeats a local attacker pre-creating it to race a sub-script write in
  # before the integrity check (parity with install.sh's `mktemp -d`, 0700).
  $tmpDir = Join-Path $env:TEMP ("tracebloc-installer-" + [guid]::NewGuid().ToString('N'))
  if (Test-Path -LiteralPath $tmpDir) {
    throw "temp dir $tmpDir already exists -- refusing to reuse it."
  }
  New-Item -ItemType Directory -Path $tmpDir | Out-Null
  # Confirm-ManifestSignature hands a cosign it downloaded down as TRACEBLOC_COSIGN;
  # under `irm | iex` this is the user's own session, so the finally puts it back.
  $prevCosign = [Environment]::GetEnvironmentVariable('TRACEBLOC_COSIGN', 'Process')
  $prevLog = [Environment]::GetEnvironmentVariable('TRACEBLOC_HOST_LOG', 'Process')
  $prevRef = [Environment]::GetEnvironmentVariable('TRACEBLOC_INSTALL_REF', 'Process')
  $script:SignatureOk = $false
  try {
    New-HostLog
    Log "Downloading the tracebloc installer (ref: $ref) from $repoRel"
    Write-Section 'Downloading'
    Show-Live 'Downloading the installer...'

    # ── Fetch the sub-scripts (release assets on the customer path) ──
    $fetch = {
      param([string]$f)
      $dest = Join-Path $tmpDir ($f -replace '^scripts/', '')
      # CREATE THE PARENT FIRST. The bash core's keys include `scripts/lib/`
      # entries, and Invoke-WebRequest -OutFile does not create
      # directories: without this the very first fetch of a lib file throws
      # DirectoryNotFound and the Windows bootstrap dies before it verifies
      # anything. install.sh has always done the equivalent `mkdir -p`. This
      # weakens no integrity property — every fetched file is still checked
      # against the signed manifest below.
      $destDir = Split-Path -Parent $dest
      if ($destDir -and -not (Test-Path -LiteralPath $destDir)) {
        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
      }
      $src = Get-SubscriptUrl -File $f -RepoRaw $repoRaw -RepoRel $repoRel -AllowUnverified $allowUnverified
      try { Get-WithRetry -Url $src -Dest $dest }
      catch { Stop-Setup -Reason "$_" -What "Couldn't download the installer" -Next $CheckNetworkNext }
    }
    foreach ($f in $Files) { & $fetch $f }

    # ── Fetch + authenticate the manifest, then check every sub-script ──
    $manifest = Join-Path $tmpDir "manifest.sha256"
    if (-not (Get-Optional "$repoRel/manifest.sha256" $manifest)) {
      if ($allowUnverified -and (Get-Optional "$repoRaw/scripts/manifest.sha256" $manifest)) {
        Warn "Using in-repo integrity checksums from ref '$ref' (TRACEBLOC_ALLOW_UNVERIFIED=1)."
      } elseif ($allowUnverified) {
        Warn "No integrity checksums for ref '$ref' -- skipping the integrity check (TRACEBLOC_ALLOW_UNVERIFIED=1)."
        $manifest = $null
      } else {
        Stop-Setup -What "Couldn't download the installer" -Next $CheckNetworkNext -Reason ("Couldn't fetch the installer's integrity checksums for ref '$ref' -- refusing to run unverified installer scripts. " + (Get-FetchRefusalCause "If this ref pre-dates signed releases, pin a newer release tag."))
      }
    }

    if ($manifest) {
      Lock-CheckedFile $manifest   # read again after its signature is checked
      Confirm-ManifestSignature -Manifest $manifest -RepoRel $repoRel -Ref $ref -TmpDir $tmpDir -AllowUnverified $allowUnverified
      # The distro path also runs the bash core inside WSL: the authenticated
      # manifest's own list of its scripts, fetched now and checked with the rest.
      # With no manifest there is no list, and install-wsl.ps1 refuses the tree.
      $verify = @($Files)
      $core = @(Get-CoreScriptKeys -ManifestPath $manifest)
      foreach ($f in $core) { & $fetch $f }
      $verify += $core
      Confirm-ScriptIntegrity -Manifest $manifest -TmpDir $tmpDir -Files $verify
    }
    # What the download came to, claiming no more than was checked, as install.sh's.
    if ($manifest -and $script:SignatureOk) { Ok "Downloaded and verified $Dot signed by tracebloc" }
    elseif ($manifest) { Ok 'Downloaded and verified' }
    else { Ok 'Downloaded' }
    Write-SectionEnd

    # ── Run the verified main installer ──
    # Hand the resolved ref down, exactly as install.sh:247 exports
    # TRACEBLOC_INSTALL_REF. install-wsl.ps1 runs as a CHILD process, so an
    # environment variable set here is inherited, and it hands the value to the
    # core in the distro. Without it `service.version` on
    # every Windows telemetry record was permanently "0.0.0-unknown" — the field
    # that says WHICH installer failed, on the platform this feature was added for.
    # (Found by the derived ScriptVar test, not by review.)
    $env:TRACEBLOC_INSTALL_REF = $ref

    # The distro path. Its one input is the tree
    # verified just above: install-wsl.ps1 checks it again and refuses any other,
    # and there is no way to hand it an unverified one. Its exit code goes through
    # unchanged: 2 is the declared "restart, then re-run" handoff.
    $wsl = Join-Path $tmpDir "install-wsl.ps1"
    Log "Running install-wsl.ps1 from $tmpDir"
    & powershell.exe -ExecutionPolicy Bypass -File $wsl -CoreDir $tmpDir
    $childExit = $LASTEXITCODE
  } finally {
    # Before the hold, not after it: a window closed while Complete-Bootstrap waits for
    # a key ends this process without running a `finally` still waiting below it.
    Unlock-CheckedFile
    Remove-InstallerTemp -Path $tmpDir | Out-Null
    $env:TRACEBLOC_COSIGN = $prevCosign   # $null removes it again
    $env:TRACEBLOC_HOST_LOG = $prevLog
    $env:TRACEBLOC_INSTALL_REF = $prevRef
  }
  Complete-Bootstrap -Code $childExit
}

# Remove this run's temp folder (~180 MB with a bootstrapped cosign.exe), and SAY
# so when it cannot be removed. One Remove-Item used to do this,
# silently: on Windows a file just written or run is often still held for a moment
# (Defender scanning a fresh .exe, the image of a process that only just exited),
# and Windows PowerShell 5.1's -Recurse deletes children asynchronously, so the
# folder itself can still read "not empty" when it is removed. Either left
# %TEMP%\tracebloc-installer-* behind with nothing said. So: retry a few times a
# second apart, and if it is still there, one warning naming the folder.
function Remove-InstallerTemp {
  param([Parameter(Mandatory)][string]$Path, [int]$Tries = 5, [int]$DelayMs = 1000)
  for ($i = 1; $i -le $Tries; $i++) {
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    if ($i -lt $Tries) { Start-Sleep -Milliseconds $DelayMs }
  }
  Warn "The installer's temporary folder could not be removed (a file in it is still in use): $Path -- it is safe to delete it yourself."
  return $false
}

# =============================================================================
#  EXITING WITHOUT TAKING THE USER'S WINDOW WITH IT
# =============================================================================
# `irm ... | iex` runs this file in the person's own session, where `exit` closes their
# window over the outcome; tracebloc.io/i.ps1 runs it as a child (-File), where only the
# exit code reaches the caller. e2e reads that code (2 is the restart handoff).

# PowerShell ISE's window is the person's editor, and its host has no console to ask.
function Get-BootstrapHostName { return $Host.Name }
# What this process was started with, and who is there to read it.
function Get-BootstrapConsole {
  $redirected = $true
  try { $redirected = [Console]::IsOutputRedirected } catch { $null = $_ }
  return @{ Args = @([Environment]::GetCommandLineArgs()); Redirected = $redirected; Ci = [bool]$env:CI
            ShellStays = ($env:TRACEBLOC_SHELL_STAYS -eq '1'); Ise = ((Get-BootstrapHostName) -eq 'Windows PowerShell ISE Host') }
}

# Does the shell go on after this script? Yes at a prompt someone opened; no when it was
# started to run one thing (-File, -Command, any option not known to leave a prompt).
function Test-ShellOutlivesScript {
  param([string[]]$ShellArgs)
  if (@($ShellArgs) -match '^[-/]noe') { return $true }
  for ($i = 1; $i -lt @($ShellArgs).Count; $i++) {
    if ($ShellArgs[$i] -match '^[-/](nol[a-z]*|nop[a-z]*|sta|mta|l|login)$') { continue }
    if ($ShellArgs[$i] -match '^[-/](ex[a-z]*|ep|w|wi[a-z]*|wd|wo[a-z]*|v[a-z]*)$') { $i++; continue }
    return $false
  }
  return $true
}

# How a run ends. 'exit' at once: nobody is there to read it, or tracebloc.io/i.ps1 goes
# back to the person's prompt itself (TRACEBLOC_SHELL_STAYS). 'return': to their own
# prompt, and always in ISE, which `exit` closes with the outcome in it. 'wait': for a
# key, however long, in a window that ends with this script.
function Get-BootstrapEnding {
  param([bool]$CanPrompt, [hashtable]$Console)
  if ($Console.Ise) { return 'return' }
  if (-not $CanPrompt -or $Console.ShellStays) { return 'exit' }
  if ($Console.Redirected -or $Console.Ci -or (@($Console.Args) -match '^[-/]noni')) { return 'exit' }
  if (Test-ShellOutlivesScript -ShellArgs $Console.Args) { return 'return' }
  return 'wait'
}

# A host that cannot report keystrokes (a redirected console) throws on KeyAvailable:
# caught, and nothing is waited for.
function Complete-Bootstrap {
  param([int]$Code)
  # On the $CommonStop path its helper never loaded: the same question, asked inline.
  try { $canPrompt = if ($script:CommonStop) { [Environment]::UserInteractive -and -not [Console]::IsInputRedirected } else { Test-BootstrapCanPrompt } } catch { $canPrompt = $false }
  $ending = Get-BootstrapEnding -CanPrompt $canPrompt -Console (Get-BootstrapConsole)
  if ($ending -eq 'return') { $global:LASTEXITCODE = $Code; return }
  if ($ending -eq 'wait') {
    try {
      Write-Host ""
      Write-Host "  This window closes when you press a key." -ForegroundColor DarkGray
      # Drain first: a key tapped during the install is still queued, and would end the
      # wait before it began.
      while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) }
      while (-not [Console]::KeyAvailable) { Start-Sleep -Milliseconds 200 }
      [void][Console]::ReadKey($true)
    } catch {}
  }
  exit $Code
}

# One run of the bootstrap, from its arguments to its exit: the main block's body,
# a function so the copy catalog's Windows scenarios run it as a person does.
function Invoke-BootstrapMain {
  param([object[]]$BootstrapArgs)
  try {
    Invoke-Bootstrap -BootstrapArgs $BootstrapArgs
  } catch {
    # Clean, branded failure — never a raw stack. "$_" stringifies to the
    # exception MESSAGE (curated at the throw sites), not the source/stack.
    Write-SetupStopped $_
    Complete-Bootstrap -Code 1
  }
}

# =============================================================================
#  Main. $env:TRACEBLOC_PESTER lets the test suite dot-source this file to load the
#  functions without tripping the platform gate (which exits off-Windows) or
#  running the bootstrap.
# =============================================================================
if (-not $env:TRACEBLOC_PESTER) {
  # ── Platform gate ──
  if ($PSVersionTable.PSEdition -eq "Core" -and -not $IsWindows) {
    Write-Host "  " -NoNewline; Write-Host ([char]0x2716) -ForegroundColor Red -NoNewline
    Write-Host " This script is for Windows. On macOS / Linux use:" -ForegroundColor Red
    Write-Host "  bash <(curl -fsSL https://tracebloc.io/i.sh)" -ForegroundColor Cyan
    # A BARE exit, deliberately, and the only one outside Complete-Bootstrap. This
    # branch is reachable only on macOS/Linux (`Core -and -not $IsWindows`), where
    # this script runs as a child `pwsh` and `exit` closes no window at all -- and
    # where [Environment]::UserInteractive is hardcoded $true on non-Windows .NET,
    # so Test-BootstrapCanPrompt would say "yes" and stall an instant, zero-cost
    # bail-out on a key. There is no window to lose here; holding only wastes time.
    exit 1
  }
  # TLS 1.2 floor — Windows PowerShell 5.1 otherwise negotiates down to TLS 1.0.
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  # Unstamped, nothing beside it: fetch the helpers into script scope, or stop (exit 1).
  if ($script:CommonUrl) {
    $commonTmp = Join-Path ([IO.Path]::GetTempPath()) "tracebloc-install-base-$PID.ps1"
    if (Invoke-DownloadOnSchedule -Url $script:CommonUrl -Dest $commonTmp) { . $commonTmp } else {
      $script:CommonStop = "Couldn't download $($script:CommonUrl) (last status: $($script:FetchStatus)) after $($script:FetchTries) attempt(s) over $($script:FetchWaited)s, so nothing was changed: $($script:FetchError)"
    }
    Remove-Item -LiteralPath $commonTmp -Force -ErrorAction SilentlyContinue
  }
  if ($script:CommonStop) { Write-Host "  $($script:CommonStop)" -ForegroundColor Red; Complete-Bootstrap -Code 1 }
  # The stop above returns when the person's own prompt goes on after this script.
  if (-not $script:CommonStop) { Invoke-BootstrapMain -BootstrapArgs $args }
}
