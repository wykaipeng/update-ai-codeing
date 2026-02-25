param(
  [bool]$DryRun = $false,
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

function Install-Or-Update-NpmPackage {
  param(
    [Parameter(Mandatory = $true)][string]$Package,
    [Parameter(Mandatory = $true)][string]$DisplayName
  )

  $installed = Get-NpmInstalledVersion -Package $Package
  $latest = Get-NpmLatestVersion -Package $Package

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

Write-Log "Starting daily update script. DryRun=$DryRun InstallMissing=$InstallMissing"

$tools = @(
  @{ Display = "Claude Code"; Package = "@anthropic-ai/claude-code"; Key = "claude" },
  @{ Display = "Codex"; Package = "@openai/codex"; Key = "codex" },
  @{ Display = "Gemini CLI"; Package = "@google/gemini-cli"; Key = "gemini" },
  @{ Display = "ccg-workflow"; Package = "ccg-workflow"; Key = "ccg-workflow" }
)

$claudeUpdated = $false
$updatedKeys = New-Object System.Collections.Generic.List[string]

foreach ($t in $tools) {
  $didUpdate = Install-Or-Update-NpmPackage -Package $t.Package -DisplayName $t.Display
  if ($didUpdate) {
    $updatedKeys.Add([string]$t.Key) | Out-Null
    if ($t.Key -eq "claude") { $claudeUpdated = $true }
  }
}

if ($claudeUpdated) {
  Write-Log "Claude Code updated; checking ccline (@cometix/ccline)."
  $cclineUpdated = Install-Or-Update-NpmPackage -Package "@cometix/ccline" -DisplayName "ccline"
  if ($cclineUpdated) { $updatedKeys.Add("ccline") | Out-Null }

  if ($PatchOnClaudeUpdate) {
    Require-Command ccline
    $cliPath = Resolve-ClaudeCliJsPath -ExplicitPath $ClaudeCliJsPath

    if (-not (Test-Path -LiteralPath $cliPath)) {
      throw "Claude cli.js not found: $cliPath"
    }

    if ($DryRun) {
      Write-Log "DryRun: would run ccline --patch $cliPath"
    } else {
      Write-Log "Running: ccline --patch $cliPath"
      & ccline --patch $cliPath
      if ($LASTEXITCODE -ne 0) {
        throw "ccline --patch failed (exit=$LASTEXITCODE)"
      }
      Write-Log "Patch completed."
    }
  }
} else {
  Write-Log "Claude Code not updated; skipping ccline update/patch."
}

if ($updatedKeys.Count -gt 0) {
  Write-Log ("Updated: " + ($updatedKeys -join ", "))
} else {
  Write-Log "No updates."
}
