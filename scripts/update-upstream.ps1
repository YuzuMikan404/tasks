param(
    [switch]$BuildInstaller
)

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot

Push-Location $repoRoot
try {
    if (git status --porcelain) {
        throw "The working tree is not clean. Commit or stash local changes before updating."
    }
    $branch = git branch --show-current
    if ($branch -ne "main") {
        throw "Run this from main (currently on '$branch'). The candidate is built on a scratch branch."
    }

    # Same path as the automatic release: merge the latest numeric upstream
    # tag, reapply the fork patch, verify markers and run desktop tests.
    # Requires Git Bash (bash) and gh on PATH.
    git checkout -b "manual/upstream-candidate"
    if ($LASTEXITCODE -ne 0) { throw "Could not create the candidate branch." }

    $env:GITHUB_OUTPUT = [System.IO.Path]::GetTempFileName()
    $env:CANDIDATE_PUSH = "false"
    bash scripts/resolve_upstream_release.sh
    if ($LASTEXITCODE -ne 0) { throw "Could not resolve the upstream release." }
    Get-Content $env:GITHUB_OUTPUT | ForEach-Object {
        if ($_ -match "^version=(.+)$") { $env:UPSTREAM_VERSION = $Matches[1] }
        if ($_ -match "^tag_sha=(.+)$") { $env:UPSTREAM_TAG_SHA = $Matches[1] }
        if ($_ -match "^tag_ref_sha=(.+)$") { $env:UPSTREAM_TAG_REF_SHA = $Matches[1] }
    }
    bash scripts/prepare_upstream_release.sh
    if ($LASTEXITCODE -ne 0) {
        throw "Candidate preparation failed. Inspect the output above; 'git merge --abort' and checkout main to return."
    }

    if ($BuildInstaller) {
        Write-Host "MSI packaging needs SQLite natives; dispatch the 'Desktop build and release' workflow on this branch instead of building locally."
    }
    Write-Host "Candidate ready on manual/upstream-candidate. Review it, then merge to main to publish via the automatic workflow."
} finally {
    Pop-Location
}
