param(
  [bool]$DryRun = $false,
  [bool]$Interactive = $true,
  [ValidateSet("npm", "github")][string]$LatestVersionSource = "npm",
  [bool]$InstallMissing = $true,
  [bool]$PatchOnClaudeUpdate = $true,
  [string]$ClaudeCliJsPath = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

function Write-Log {
  param(
    [Parameter(Mandatory = $true)][string]$Message,
    [ValidateSet("INFO", "WARN", "ERROR")][string]$Level = "INFO"
  )

  $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
  $line = "[$ts][$Level] $Message"
  Write-Host $line
  if ($script:LogPath) {
    Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
  }
}

function Test-CanPrompt {
  # Scheduled tasks and other non-interactive hosts can hang or throw on Read-Host.
  try {
    if (-not [Environment]::UserInteractive) { return $false }
    if (-not $Host -or -not $Host.UI) { return $false }

    # Console APIs throw when no console is attached; treat that as non-interactive.
    $null = [Console]::WindowHeight
    $null = [Console]::WindowWidth
    if ([Console]::IsInputRedirected) { return $false }

    return $true
  } catch {
    return $false
  }
}

function Read-YesNo {
  param(
    [Parameter(Mandatory = $true)][string]$Prompt,
    [bool]$DefaultNo = $true
  )

  while ($true) {
    try {
      $suffix = if ($DefaultNo) { "[y/N]" } else { "[Y/n]" }
      $resp = (Read-Host "$Prompt $suffix").Trim()
    } catch {
      return $false
    }

    if ([string]::IsNullOrWhiteSpace($resp)) {
      return (-not $DefaultNo)
    }

    if ($resp -match '^(y|yes)$') { return $true }
    if ($resp -match '^(n|no)$') { return $false }
    Write-Host "Please enter Y or N."
  }
}

function Require-Command {
  param([Parameter(Mandatory = $true)][string]$Name)
  if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
    throw "Missing required command: $Name"
  }
}

function Initialize-WorkspaceDirs {
  $script:RepoRoot = $PSScriptRoot | Split-Path -Parent
  $script:LogDir = Join-Path $script:RepoRoot "logs"
  $script:NpmCacheDir = Join-Path $script:RepoRoot ".npm-cache"

  New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null
  New-Item -ItemType Directory -Force -Path $script:NpmCacheDir | Out-Null

  $script:LogPath = Join-Path $script:LogDir ("daily-update_{0}.log" -f (Get-Date).ToString("yyyyMMdd"))
}

function Initialize-NpmEnv {
  $env:npm_config_cache = $script:NpmCacheDir
  $env:npm_config_update_notifier = "false"
}

function Get-NpmInstalledVersion {
  param([Parameter(Mandatory = $true)][string]$Package)

  $jsonText = (& npm ls -g $Package --depth=0 --json 2>$null | Out-String)
  if ($LASTEXITCODE -ne 0 -and [string]::IsNullOrWhiteSpace($jsonText)) {
    return $null
  }

  try {
    $obj = $jsonText | ConvertFrom-Json -ErrorAction Stop
  } catch {
    return $null
  }

  if (-not $obj.PSObject.Properties.Name.Contains("dependencies")) {
    return $null
  }

  $deps = $obj.dependencies
  if (-not ($deps.PSObject.Properties.Name -contains $Package)) {
    return $null
  }

  $dep = $deps."$Package"
  if (-not $dep -or -not $dep.PSObject.Properties.Name.Contains("version")) {
    return $null
  }

  return [string]$dep.version
}

function Get-NpmLatestVersion {
  param([Parameter(Mandatory = $true)][string]$Package)
  $v = (& npm view $Package version 2>$null | Out-String).Trim()
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($v)) {
    throw "Failed to query latest version for $Package"
  }
  return $v
}

function Normalize-GithubOwnerRepo {
  param([string]$Repo)

  if ([string]::IsNullOrWhiteSpace($Repo)) { return $null }
  $r = $Repo.Trim()

  $r = $r -replace '^git\+', ''
  $r = $r -replace '\.git$', ''
  $r = $r.TrimEnd('/')

  if ($r -match '^https?://github\.com/([^/]+)/([^/]+)$') {
    return ("{0}/{1}" -f $Matches[1], $Matches[2])
  }

  if ($r -match '^ssh://git@github\.com/([^/]+)/([^/]+)$') {
    return ("{0}/{1}" -f $Matches[1], $Matches[2])
  }

  if ($r -match '^git@github\.com:([^/]+)/([^/]+)$') {
    return ("{0}/{1}" -f $Matches[1], $Matches[2])
  }

  if ($r -match '^github:([^/]+)/([^/]+)$') {
    return ("{0}/{1}" -f $Matches[1], $Matches[2])
  }

  if ($r -match '^[^/]+/[^/]+$') {
    return $r
  }

  return $null
}

function Normalize-GithubRemoteUrl {
  param([string]$Repo)

  if ([string]::IsNullOrWhiteSpace($Repo)) { return $null }
  $r = $Repo.Trim()

  $r = $r -replace '^git\+', ''
  $r = $r.TrimEnd('/')

  if ($r -match '^https?://github\.com/[^/]+/[^/]+$') {
    if (-not $r.EndsWith(".git")) { return ($r + ".git") }
    return $r
  }

  $ownerRepo = Normalize-GithubOwnerRepo -Repo $r
  if ($ownerRepo) {
    return ("https://github.com/{0}.git" -f $ownerRepo)
  }

  return $null
}

function Try-Extract-VersionFromTagName {
  param([Parameter(Mandatory = $true)][string]$TagName)

  $t = $TagName.Trim()

  # Only accept tags that end with a numeric version (ignore preview/beta tags like v0.0.3-preview.4).
  if ($t -match '(?i)(\d+\.\d+\.\d+(?:\.\d+)?)$') {
    return $Matches[1]
  }

  return $null
}

function Get-GithubLatestVersion {
  param(
    [Parameter(Mandatory = $true)][string]$RemoteUrl,
    [string[]]$TagPatterns = @()
  )

  if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw "Missing required command: git"
  }

  $args = @("ls-remote", "--tags", "--refs", $RemoteUrl)
  if ($TagPatterns -and $TagPatterns.Count -gt 0) {
    $args += $TagPatterns
  }

  $out = (& git @args 2>$null | Out-String)
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($out)) {
    throw "git ls-remote failed for $RemoteUrl"
  }

  $bestVersionObj = $null
  $bestVersionStr = $null

  foreach ($line in ($out -split "`n")) {
    $line = $line.Trim()
    if ([string]::IsNullOrWhiteSpace($line)) { continue }

    $parts = $line -split "`t"
    if ($parts.Count -lt 2) { continue }

    $ref = [string]$parts[1]
    if ($ref -notmatch '^refs/tags/(.+)$') { continue }
    $tagName = [string]$Matches[1]

    $candidate = Try-Extract-VersionFromTagName -TagName $tagName
    if (-not $candidate) { continue }

    try {
      $vObj = [Version]$candidate
    } catch {
      continue
    }

    if (-not $bestVersionObj -or $vObj -gt $bestVersionObj) {
      $bestVersionObj = $vObj
      $bestVersionStr = $candidate
    }
  }

  if (-not $bestVersionStr) {
    throw "No semver-like Git tag found for $RemoteUrl"
  }

  return $bestVersionStr
}

function Test-NpmPackageVersionExists {
  param(
    [Parameter(Mandatory = $true)][string]$Package,
    [Parameter(Mandatory = $true)][string]$Version
  )

  $out = (& npm view "$Package@$Version" version 2>$null | Out-String).Trim()
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($out)) {
    return $false
  }

  return ($out -eq $Version)
}

function Get-NpmPackageRepoUrl {
  param([Parameter(Mandatory = $true)][string]$Package)

  $repoText = (& npm view $Package repository --json 2>$null | Out-String).Trim()
  if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($repoText)) {
    try {
      $repoObj = $repoText | ConvertFrom-Json -ErrorAction Stop
      if ($repoObj -is [string]) {
        return $repoObj
      }
      if ($repoObj -and $repoObj.PSObject.Properties.Name -contains "url" -and -not [string]::IsNullOrWhiteSpace([string]$repoObj.url)) {
        return [string]$repoObj.url
      }
    } catch {
      # If it's not JSON, treat it as a raw string.
      return $repoText
    }
  }

  $homeText = (& npm view $Package homepage 2>$null | Out-String).Trim()
  if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($homeText)) {
    return $homeText
  }

  return $null
}

function Get-LatestVersion {
  param(
    [Parameter(Mandatory = $true)][string]$Package,
    [Parameter(Mandatory = $true)][string]$DisplayName,
    [string]$RepoUrl
  )

  if ($LatestVersionSource -ne "github") {
    return Get-NpmLatestVersion -Package $Package
  }

  $resolvedRepoUrl = $RepoUrl
  if ([string]::IsNullOrWhiteSpace($resolvedRepoUrl)) {
    $resolvedRepoUrl = Get-NpmPackageRepoUrl -Package $Package
  }

  $ownerRepo = Normalize-GithubOwnerRepo -Repo $resolvedRepoUrl
  if (-not $ownerRepo) {
    Write-Log "$DisplayName ($Package) no GitHub repo URL found; falling back to npm registry." "WARN"
    return Get-NpmLatestVersion -Package $Package
  }

  try {
    return Get-GithubLatestVersion -OwnerRepo $ownerRepo
  } catch {
    Write-Log "$DisplayName ($Package) GitHub check failed ($ownerRepo): $($_.Exception.Message). Falling back to npm registry." "WARN"
    return Get-NpmLatestVersion -Package $Package
  }
}

function Get-NpmPackageUpdatePlan {
  param(
    [Parameter(Mandatory = $true)][string]$Package,
    [Parameter(Mandatory = $true)][string]$DisplayName,
    [Parameter(Mandatory = $true)][string]$Key,
    [string]$RepoUrl
  )

  $installed = $null
  $latest = $null
  $checkError = $null
  $planAction = "none" # none | update | install | skip-missing | check-failed

  $installed = Get-NpmInstalledVersion -Package $Package
  try {
    $latest = Get-LatestVersion -Package $Package -DisplayName $DisplayName -RepoUrl $RepoUrl
  } catch {
    $checkError = $_.Exception.Message
    $planAction = "check-failed"
    Write-Log "$DisplayName ($Package) version check failed: $checkError" "ERROR"
    return [pscustomobject]@{
      Key = $Key
      DisplayName = $DisplayName
      Package = $Package
      InstalledVersion = $installed
      LatestVersion = $latest
      PlanAction = $planAction
      CheckError = $checkError
    }
  }

  if ($installed) {
    if ($installed -eq $latest) {
      $planAction = "none"
      Write-Log "$DisplayName ($Package) is up-to-date ($installed)."
    } else {
      $planAction = "update"
      Write-Log "$DisplayName ($Package) update available: $installed -> $latest."
    }
  } else {
    if ($InstallMissing) {
      $planAction = "install"
      Write-Log "$DisplayName ($Package) not installed; will install $latest."
    } else {
      $planAction = "skip-missing"
      Write-Log "$DisplayName ($Package) is not installed; skipping." "WARN"
    }
  }

  return [pscustomobject]@{
    Key = $Key
    DisplayName = $DisplayName
    Package = $Package
    InstalledVersion = $installed
    LatestVersion = $latest
    PlanAction = $planAction
    CheckError = $checkError
  }
}

function Install-Or-Update-NpmPackage {
  param(
    [Parameter(Mandatory = $true)][string]$Package,
    [Parameter(Mandatory = $true)][string]$DisplayName,
    [string]$InstalledVersion,
    [string]$LatestVersion
  )

  $installed = $null
  $latest = $null

  if ($PSBoundParameters.ContainsKey("InstalledVersion")) {
    $installed = $InstalledVersion
  } else {
    $installed = Get-NpmInstalledVersion -Package $Package
  }

  if ($PSBoundParameters.ContainsKey("LatestVersion") -and -not [string]::IsNullOrWhiteSpace($LatestVersion)) {
    $latest = $LatestVersion
  } else {
    $latest = Get-LatestVersion -Package $Package -DisplayName $DisplayName
  }

  if ($installed) {
    if ($installed -eq $latest) {
      Write-Log "$DisplayName ($Package) is up-to-date ($installed)."
      return $false
    }
    Write-Log "$DisplayName ($Package) update available: $installed -> $latest."
  } else {
    if (-not $InstallMissing) {
      Write-Log "$DisplayName ($Package) is not installed; skipping." "WARN"
      return $false
    }
    Write-Log "$DisplayName ($Package) not installed; will install $latest."
  }

  if ($DryRun) {
    Write-Log "DryRun: would run npm install -g $Package@$latest"
    return $true
  }

  & npm install -g "$Package@$latest" --no-fund --no-audit
  if ($LASTEXITCODE -ne 0) {
    throw "npm install failed for $Package"
  }

  $after = Get-NpmInstalledVersion -Package $Package
  if (-not $after -or $after -ne $latest) {
    throw "Post-check failed for $Package (expected $latest, got '$after')"
  }

  Write-Log "$DisplayName ($Package) updated to $after."
  return $true
}

function Resolve-ClaudeCliJsPath {
  param([string]$ExplicitPath)

  if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
    return $ExplicitPath
  }

  $root = (& npm root -g 2>$null | Out-String).Trim()
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($root)) {
    throw "Failed to resolve npm global root."
  }

  $scopeDir = Join-Path $root "@anthropic-ai"
  $pkgDir = Join-Path $scopeDir "claude-code"
  $cli = Join-Path $pkgDir "cli.js"
  return $cli
}

Initialize-WorkspaceDirs
Require-Command npm
Initialize-NpmEnv

$effectiveInteractive = $Interactive
if ($effectiveInteractive -and -not (Test-CanPrompt)) {
  Write-Log "Interactive mode requested but host is non-interactive; falling back to automatic mode." "WARN"
  $effectiveInteractive = $false
}

Write-Log "Starting daily update script. DryRun=$DryRun Interactive=$Interactive EffectiveInteractive=$effectiveInteractive LatestVersionSource=$LatestVersionSource InstallMissing=$InstallMissing"

$tools = @(
  @{ Display = "Claude Code"; Package = "@anthropic-ai/claude-code"; Key = "claude"; RepoUrl = "https://github.com/anthropics/claude-code" },
  @{ Display = "Codex"; Package = "@openai/codex"; Key = "codex"; RepoUrl = "https://github.com/openai/codex" },
  @{ Display = "Gemini CLI"; Package = "@google/gemini-cli"; Key = "gemini"; RepoUrl = "https://github.com/google-gemini/gemini-cli" },
  @{ Display = "ccg-workflow"; Package = "ccg-workflow"; Key = "ccg-workflow"; RepoUrl = "" }
)

$plans = @()
foreach ($t in $tools) {
  $plans += Get-NpmPackageUpdatePlan -Package $t.Package -DisplayName $t.Display -Key $t.Key -RepoUrl $t.RepoUrl
}

$pendingPlans = @($plans | Where-Object { $_.PlanAction -in @("update", "install") })

if ($effectiveInteractive) {
  if ($pendingPlans.Count -gt 0) {
    Write-Host ""
    Write-Host "Pending updates (npm global):"

    $tableText = ($pendingPlans | Sort-Object DisplayName | ForEach-Object {
        [pscustomobject]@{
          Tool = $_.DisplayName
          CurrentVersion = if ($_.InstalledVersion) { $_.InstalledVersion } else { "N/A" }
          LatestVersion = $_.LatestVersion
        }
      } | Format-Table -AutoSize | Out-String).TrimEnd()
    Write-Host $tableText

    Write-Log "Pending updates:"
    foreach ($p in ($pendingPlans | Sort-Object DisplayName)) {
      $cur = if ($p.InstalledVersion) { $p.InstalledVersion } else { "N/A" }
      Write-Log ("  {0} | {1} -> {2}" -f $p.DisplayName, $cur, $p.LatestVersion)
    }

    $confirm = Read-YesNo -Prompt ("Update all {0} tool(s) to the latest version?" -f $pendingPlans.Count) -DefaultNo $true
    if (-not $confirm) {
      Write-Log "User declined updates; skipping all updates." "WARN"
    } else {
      Write-Log "User confirmed updates; proceeding."
    }
  } else {
    Write-Log "No updates available (all tools are up-to-date, missing+skipped, or failed to check)."
    $confirm = $false
  }
} else {
  Write-Log "Non-interactive mode; proceeding without confirmation."
  $confirm = $true
}

$results = New-Object System.Collections.Generic.List[object]
$claudeUpdated = $false
$updatedKeys = New-Object System.Collections.Generic.List[string]

foreach ($p in $plans) {
  $result = "SKIPPED"
  $category = "skipped"
  $notes = ""
  $afterVersion = $null

  if ($p.PlanAction -eq "check-failed") {
    $result = "FAILED"
    $category = "failed"
    $notes = $p.CheckError
  } elseif ($p.PlanAction -eq "skip-missing") {
    $result = "SKIPPED"
    $category = "skipped"
    $notes = "Not installed (InstallMissing=false)"
  } elseif ($p.PlanAction -eq "none") {
    $result = "SKIPPED"
    $category = "skipped"
    $notes = "Up-to-date"
  } elseif (-not $confirm) {
    $result = "SKIPPED"
    $category = "skipped"
    $notes = "User declined"
  } else {
    try {
      $didUpdate = Install-Or-Update-NpmPackage -Package $p.Package -DisplayName $p.DisplayName -InstalledVersion $p.InstalledVersion -LatestVersion $p.LatestVersion
      if ($didUpdate) {
        if ($DryRun) {
          $result = "DRYRUN"
          $category = "skipped"
          $notes = "DryRun"
        } else {
          $result = "SUCCESS"
          $category = "success"
          $afterVersion = Get-NpmInstalledVersion -Package $p.Package
        }

        $updatedKeys.Add([string]$p.Key) | Out-Null
        if ($p.Key -eq "claude") { $claudeUpdated = $true }
      } else {
        $result = "SKIPPED"
        $category = "skipped"
        $notes = "No change"
      }
    } catch {
      $result = "FAILED"
      $category = "failed"
      $notes = $_.Exception.Message
      Write-Log "$($p.DisplayName) ($($p.Package)) update failed: $notes" "ERROR"
    }
  }

  $results.Add([pscustomobject]@{
      Key = $p.Key
      Tool = $p.DisplayName
      Package = $p.Package
      CurrentVersion = if ($p.InstalledVersion) { $p.InstalledVersion } else { "N/A" }
      LatestVersion = if ($p.LatestVersion) { $p.LatestVersion } else { "N/A" }
      Result = $result
      Category = $category
      AfterVersion = if ($afterVersion) { $afterVersion } else { "" }
      Notes = $notes
    }) | Out-Null
}

if ($claudeUpdated) {
  Write-Log "Claude Code updated; checking ccline (@cometix/ccline)."

  $cclinePlan = Get-NpmPackageUpdatePlan -Package "@cometix/ccline" -DisplayName "ccline" -Key "ccline"
  $cclineAfter = $null
  $cclineResult = "SKIPPED"
  $cclineCategory = "skipped"
  $cclineNotes = ""

  if ($cclinePlan.PlanAction -eq "check-failed") {
    $cclineResult = "FAILED"
    $cclineCategory = "failed"
    $cclineNotes = $cclinePlan.CheckError
  } elseif ($cclinePlan.PlanAction -eq "skip-missing") {
    $cclineResult = "SKIPPED"
    $cclineCategory = "skipped"
    $cclineNotes = "Not installed (InstallMissing=false)"
  } elseif ($cclinePlan.PlanAction -eq "none") {
    $cclineResult = "SKIPPED"
    $cclineCategory = "skipped"
    $cclineNotes = "Up-to-date"
  } else {
    try {
      $cclineDidUpdate = Install-Or-Update-NpmPackage -Package "@cometix/ccline" -DisplayName "ccline" -InstalledVersion $cclinePlan.InstalledVersion -LatestVersion $cclinePlan.LatestVersion
      if ($cclineDidUpdate) {
        if ($DryRun) {
          $cclineResult = "DRYRUN"
          $cclineCategory = "skipped"
          $cclineNotes = "DryRun"
        } else {
          $cclineResult = "SUCCESS"
          $cclineCategory = "success"
          $cclineAfter = Get-NpmInstalledVersion -Package "@cometix/ccline"
        }
        $updatedKeys.Add("ccline") | Out-Null
      } else {
        $cclineResult = "SKIPPED"
        $cclineCategory = "skipped"
        $cclineNotes = "No change"
      }
    } catch {
      $cclineResult = "FAILED"
      $cclineCategory = "failed"
      $cclineNotes = $_.Exception.Message
      Write-Log "ccline (@cometix/ccline) update failed: $cclineNotes" "ERROR"
    }
  }

  $results.Add([pscustomobject]@{
      Key = "ccline"
      Tool = "ccline"
      Package = "@cometix/ccline"
      CurrentVersion = if ($cclinePlan.InstalledVersion) { $cclinePlan.InstalledVersion } else { "N/A" }
      LatestVersion = if ($cclinePlan.LatestVersion) { $cclinePlan.LatestVersion } else { "N/A" }
      Result = $cclineResult
      Category = $cclineCategory
      AfterVersion = if ($cclineAfter) { $cclineAfter } else { "" }
      Notes = $cclineNotes
    }) | Out-Null

  $patchResult = "SKIPPED"
  $patchCategory = "skipped"
  $patchNotes = ""

  if (-not $PatchOnClaudeUpdate) {
    $patchNotes = "PatchOnClaudeUpdate=false"
  } elseif ($DryRun) {
    try {
      Require-Command ccline
      $cliPath = Resolve-ClaudeCliJsPath -ExplicitPath $ClaudeCliJsPath
      if (-not (Test-Path -LiteralPath $cliPath)) {
        throw "Claude cli.js not found: $cliPath"
      }
      Write-Log "DryRun: would run ccline --patch $cliPath"
      $patchResult = "DRYRUN"
      $patchCategory = "skipped"
      $patchNotes = "DryRun"
    } catch {
      $patchResult = "FAILED"
      $patchCategory = "failed"
      $patchNotes = $_.Exception.Message
      Write-Log "Patch step failed: $patchNotes" "ERROR"
    }
  } else {
    try {
      Require-Command ccline
      $cliPath = Resolve-ClaudeCliJsPath -ExplicitPath $ClaudeCliJsPath

      if (-not (Test-Path -LiteralPath $cliPath)) {
        throw "Claude cli.js not found: $cliPath"
      }

      Write-Log "Running: ccline --patch $cliPath"
      & ccline --patch $cliPath
      if ($LASTEXITCODE -ne 0) {
        throw "ccline --patch failed (exit=$LASTEXITCODE)"
      }
      Write-Log "Patch completed."
      $patchResult = "SUCCESS"
      $patchCategory = "success"
    } catch {
      $patchResult = "FAILED"
      $patchCategory = "failed"
      $patchNotes = $_.Exception.Message
      Write-Log "Patch step failed: $patchNotes" "ERROR"
    }
  }

  $results.Add([pscustomobject]@{
      Key = "ccline-patch"
      Tool = "ccline patch"
      Package = "-"
      CurrentVersion = "-"
      LatestVersion = "-"
      Result = $patchResult
      Category = $patchCategory
      AfterVersion = ""
      Notes = $patchNotes
    }) | Out-Null
} else {
  Write-Log "Claude Code not updated; skipping ccline update/patch."
  $results.Add([pscustomobject]@{
      Key = "ccline"
      Tool = "ccline"
      Package = "@cometix/ccline"
      CurrentVersion = "N/A"
      LatestVersion = "N/A"
      Result = "SKIPPED"
      Category = "skipped"
      AfterVersion = ""
      Notes = "Claude not updated"
    }) | Out-Null

  $results.Add([pscustomobject]@{
      Key = "ccline-patch"
      Tool = "ccline patch"
      Package = "-"
      CurrentVersion = "-"
      LatestVersion = "-"
      Result = "SKIPPED"
      Category = "skipped"
      AfterVersion = ""
      Notes = "Claude not updated"
    }) | Out-Null
}

$successCount = @($results | Where-Object { $_.Category -eq "success" }).Count
$failedCount = @($results | Where-Object { $_.Category -eq "failed" }).Count
$skippedCount = @($results | Where-Object { $_.Category -eq "skipped" }).Count

Write-Log ("Summary: success={0} failed={1} skipped={2}" -f $successCount, $failedCount, $skippedCount)

Write-Host ""
Write-Host "Final report:"
Write-Host (($results | Select-Object Tool, CurrentVersion, AfterVersion, LatestVersion, Result, Notes | Format-Table -AutoSize | Out-String).TrimEnd())

if ($updatedKeys.Count -gt 0) {
  Write-Log ("Updated keys: " + ($updatedKeys -join ", "))
}

if ($failedCount -gt 0) {
  exit 1
}
