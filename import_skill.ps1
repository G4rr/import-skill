<#
.SYNOPSIS
    import_skill.ps1 — Import AI Agent Skills (SKILL.md) for Claude Code,
    GitHub Copilot, or OpenAI Codex on Windows.

.DESCRIPTION
    Source can be:
      - a directory containing SKILL.md          (single skill)
      - a directory containing skill subfolders  (bulk import)
      - a single .md file                        (wrapped into <name>\SKILL.md)
      - a git URL (https://... or git@...)       (cloned to temp, then imported)

    Destination mapping:
      agent    personal                         project
      claude   %USERPROFILE%\.claude\skills     <repo>\.claude\skills
      copilot  %USERPROFILE%\.copilot\skills    <repo>\.github\skills
      codex    %USERPROFILE%\.codex\skills      <repo>\.agents\skills

.PARAMETER Agent
    Target agent: claude | copilot | codex. Alias: -a

.PARAMETER Environment
    Skill scope: personal (default) | project. Alias: -e

.PARAMETER Name
    Override skill name (single-skill import only). Alias: -n

.PARAMETER Force
    Overwrite an existing skill with the same name but different content. Alias: -f

.PARAMETER Test
    Smoke-test: run a minimal headless prompt against the agent CLI
    (consumes tokens). Alias: -t

.PARAMETER Source
    Path to a skill directory, a .md file, or a git repository URL.

.EXAMPLE
    .\import_skill.ps1 -a claude C:\skills\vuln-triage

.EXAMPLE
    .\import_skill.ps1 -a codex -e project .\skills\pentest-helper

.EXAMPLE
    .\import_skill.ps1 -a copilot -t https://github.com/org/security-skills.git
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [Alias('a')]
    [ValidateSet('claude', 'copilot', 'codex')]
    [string]$Agent,

    [Alias('e')]
    [ValidateSet('personal', 'project')]
    [string]$Environment = 'personal',

    [Alias('n')]
    [string]$Name = '',

    [Alias('f')]
    [switch]$Force,

    [Alias('t')]
    [switch]$Test,

    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Source
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

#--------------------------------- logging ------------------------------------
function Log-Info  ([string]$Msg) { Write-Host "[INFO]  $Msg" -ForegroundColor Cyan }
function Log-Ok    ([string]$Msg) { Write-Host "[ OK ]  $Msg" -ForegroundColor Green }
function Log-Warn  ([string]$Msg) { Write-Host "[WARN]  $Msg" -ForegroundColor Yellow }
function Log-Error ([string]$Msg) { Write-Host "[FAIL]  $Msg" -ForegroundColor Red }
function Die       ([string]$Msg) { Log-Error $Msg; exit 1 }

#--------------------------- destination resolution ---------------------------
function Resolve-DestRoot {
    param([string]$AgentName, [string]$Env)

    if ($Env -eq 'personal') {
        switch ($AgentName) {
            'claude'  { return Join-Path $env:USERPROFILE '.claude\skills' }
            'copilot' { return Join-Path $env:USERPROFILE '.copilot\skills' }
            'codex'   { return Join-Path $env:USERPROFILE '.codex\skills' }
        }
    }
    else {
        # Project scope: anchor to the git repo root if inside one, else CWD.
        $root = $null
        if (Get-Command git -ErrorAction SilentlyContinue) {
            # Guard: under EAP=Stop, redirecting native stderr throws in PS 5.1
            $prevEAP = $ErrorActionPreference
            $ErrorActionPreference = 'SilentlyContinue'
            $root = (& git rev-parse --show-toplevel 2>$null)
            $ErrorActionPreference = $prevEAP
            if ($LASTEXITCODE -ne 0) { $root = $null }
        }
        if (-not $root) { $root = (Get-Location).Path }
        $root = $root -replace '/', '\'

        switch ($AgentName) {
            'claude'  { return Join-Path $root '.claude\skills' }
            'copilot' { return Join-Path $root '.github\skills' }
            'codex'   { return Join-Path $root '.agents\skills' }
        }
    }
}

#----------------------------- frontmatter utils ------------------------------
function Get-FrontmatterField {
    param([string]$File, [string]$Key)

    $lines = @(Get-Content -LiteralPath $File -ErrorAction SilentlyContinue)
    if ($lines.Count -eq 0 -or ($lines[0].Trim() -ne '---')) { return '' }

    for ($i = 1; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line.Trim() -eq '---') { break }
        if ($line -match "^$([regex]::Escape($Key)):\s*(.*)$") {
            return $Matches[1].Trim().Trim('"').Trim("'")
        }
    }
    return ''
}

function Test-HasFrontmatter {
    param([string]$File)
    $first = Get-Content -LiteralPath $File -TotalCount 1 -ErrorAction SilentlyContinue
    return ($first -and $first.Trim() -eq '---')
}

function Get-SkillContentHash {
    # Hash all file contents of a skill dir, path-relative, order-stable.
    param([string]$Dir)

    $root = (Resolve-Path -LiteralPath $Dir).Path
    $entries = Get-ChildItem -LiteralPath $root -Recurse -File |
        ForEach-Object {
            $rel = $_.FullName.Substring($root.Length).TrimStart('\', '/').Replace('\', '/')
            $h = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            "${rel}:${h}"
        } | Sort-Object

    $combined = ($entries -join "`n")
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($combined)
        return ([System.BitConverter]::ToString($sha.ComputeHash($bytes))) -replace '-', ''
    }
    finally { $sha.Dispose() }
}

#----------------------------- skill validation -------------------------------
function Test-SkillDir {
    param([string]$Dir)

    $errors = 0
    $skillMd = Join-Path $Dir 'SKILL.md'

    if (-not (Test-Path -LiteralPath $skillMd -PathType Leaf)) {
        Log-Error "Missing SKILL.md in: $Dir"
        return $false
    }

    if (-not (Test-HasFrontmatter $skillMd)) {
        Log-Error "SKILL.md has no YAML frontmatter (must start with ---): $skillMd"
        return $false
    }

    $skillName = Get-FrontmatterField $skillMd 'name'
    $desc      = Get-FrontmatterField $skillMd 'description'

    if (-not $skillName) {
        Log-Error "Frontmatter field 'name' is missing or empty: $skillMd"
        $errors++
    }
    elseif ($skillName -cnotmatch '^[a-z0-9]+(-[a-z0-9]+)*$') {
        Log-Error "Invalid 'name: $skillName' - must be lowercase letters/digits with hyphens"
        $errors++
    }

    if (-not $desc) {
        Log-Error "Frontmatter field 'description' is missing or empty: $skillMd"
        $errors++
    }

    $dirName = Split-Path -Leaf $Dir
    if ($skillName -and ($skillName -cne $dirName)) {
        Log-Warn "Skill 'name: $skillName' differs from directory name '$dirName' (recommended to match)"
    }

    $lineCount = @(Get-Content -LiteralPath $skillMd).Count
    if ($lineCount -gt 500) {
        Log-Warn "SKILL.md is $lineCount lines (>500). Consider moving details to references\"
    }

    return ($errors -eq 0)
}

#----------------------------- duplicate checks -------------------------------
# Returns: 'none' | 'identical' | 'conflict'
function Get-DuplicateStatus {
    param([string]$SkillName, [string]$SrcDir)

    $destDir = Join-Path $script:DestRoot $SkillName

    # 1) Same directory name already installed
    if (Test-Path -LiteralPath $destDir -PathType Container) {
        if ((Get-SkillContentHash $SrcDir) -eq (Get-SkillContentHash $destDir)) {
            return 'identical'
        }
        return 'conflict'
    }

    # 2) Another installed skill declares the same frontmatter name
    if (Test-Path -LiteralPath $script:DestRoot -PathType Container) {
        $existing = Get-ChildItem -LiteralPath $script:DestRoot -Directory -ErrorAction SilentlyContinue |
            ForEach-Object { Join-Path $_.FullName 'SKILL.md' } |
            Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }

        foreach ($file in $existing) {
            if ((Get-FrontmatterField $file 'name') -ceq $SkillName) {
                Log-Warn "Skill name '$SkillName' already declared by: $file"
                return 'conflict'
            }
        }
    }

    return 'none'
}

#------------------------------- install one ----------------------------------
$script:InstalledSkills = @()

function Install-Skill {
    param([string]$SrcDir)

    $skillMd = Join-Path $SrcDir 'SKILL.md'
    $skillName = Get-FrontmatterField $skillMd 'name'
    if ($Name)        { $skillName = $Name }
    if (-not $skillName) { $skillName = Split-Path -Leaf $SrcDir }

    Log-Info "Importing skill '$skillName' -> $(Join-Path $script:DestRoot $skillName)"

    # Pre-install validation of the source
    if (-not (Test-SkillDir $SrcDir)) {
        Die "Source skill failed validation: $SrcDir"
    }

    # Duplicate handling
    switch (Get-DuplicateStatus -SkillName $skillName -SrcDir $SrcDir) {
        'identical' {
            Log-Ok "Identical skill '$skillName' already installed - skipping"
            return
        }
        'conflict' {
            if ($Force) {
                Log-Warn "Overwriting existing skill '$skillName' (-Force)"
                $old = Join-Path $script:DestRoot $skillName
                if (Test-Path -LiteralPath $old) {
                    Remove-Item -LiteralPath $old -Recurse -Force
                }
            }
            else {
                Die "Skill '$skillName' already exists with different content. Use -Force to overwrite."
            }
        }
    }

    # Copy (Get-ChildItem -Force ensures hidden files are included; a bare
    # wildcard in Copy-Item silently skips hidden items on Windows)
    $destDir = Join-Path $script:DestRoot $skillName
    New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    Get-ChildItem -LiteralPath $SrcDir -Force |
        Copy-Item -Destination $destDir -Recurse -Force

    $gitDir = Join-Path $destDir '.git'
    $hadGit = Test-Path -LiteralPath (Join-Path $SrcDir '.git')
    if (Test-Path -LiteralPath $gitDir) {
        Remove-Item -LiteralPath $gitDir -Recurse -Force
    }

    # Post-install validation: structure + content integrity
    if (-not (Test-SkillDir $destDir)) {
        Die "Post-install validation failed: $destDir"
    }
    if (-not $hadGit) {
        if ((Get-SkillContentHash $SrcDir) -ne (Get-SkillContentHash $destDir)) {
            Die "Content hash mismatch after copy: $destDir"
        }
    }

    Log-Ok "Installed and validated: $destDir"
    $script:InstalledSkills += $skillName
}

#----------------------------- source dispatch --------------------------------
function Import-FromSource {
    param([string]$Src)

    if (Test-Path -LiteralPath $Src -PathType Leaf) {
        # Single .md file -> wrap into <name>\SKILL.md
        if ($Src -notmatch '\.md$') {
            Die "Single-file source must be a .md file: $Src"
        }
        $skillName = Get-FrontmatterField $Src 'name'
        if ($Name) { $skillName = $Name }
        if (-not $skillName) {
            $skillName = ([System.IO.Path]::GetFileNameWithoutExtension($Src)).ToLower() -replace '[_ ]', '-'
            Log-Warn "No 'name' in frontmatter; derived name: $skillName"
        }
        $wrap = Join-Path $script:TmpDir "wrap\$skillName"
        New-Item -ItemType Directory -Path $wrap -Force | Out-Null
        Copy-Item -LiteralPath $Src -Destination (Join-Path $wrap 'SKILL.md')
        Install-Skill $wrap
        return
    }

    if (-not (Test-Path -LiteralPath $Src -PathType Container)) {
        Die "Source is neither file nor directory: $Src"
    }

    if (Test-Path -LiteralPath (Join-Path $Src 'SKILL.md') -PathType Leaf) {
        Install-Skill $Src
        return
    }

    # Bulk: find skill subdirectories (any depth, e.g. repo\skills\foo\SKILL.md)
    $skillFiles = Get-ChildItem -LiteralPath $Src -Recurse -File -Filter 'SKILL.md' |
        Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' } |
        Sort-Object FullName

    if (-not $skillFiles) {
        Die "No SKILL.md found anywhere under: $Src"
    }
    if ($Name -and $skillFiles.Count -gt 1) {
        Die "-Name cannot be used with bulk import (multiple skills found)"
    }
    foreach ($file in $skillFiles) {
        Install-Skill $file.DirectoryName
    }
}

#------------------------------- smoke test -----------------------------------
function Invoke-SmokeTest {
    param([string]$SkillName)

    $cli = $Agent  # CLI binary names match the agent names
    $prompt = "List your available skills. Reply with only 'SKILL FOUND: $SkillName' if a skill named '$SkillName' is available to you, otherwise reply 'SKILL NOT FOUND'."

    if (-not (Get-Command $cli -ErrorAction SilentlyContinue)) {
        Log-Warn "Smoke test skipped: '$cli' CLI not found in PATH"
        return
    }

    Log-Info "Smoke test via '$cli' (this consumes tokens)..."
    $output = ''
    try {
        switch ($Agent) {
            'claude'  { $output = & $cli -p $prompt 2>&1 | Out-String }
            'codex'   { $output = & $cli exec $prompt 2>&1 | Out-String }
            'copilot' { $output = & $cli -p $prompt --allow-all-tools 2>&1 | Out-String }
        }
    }
    catch {
        Log-Warn "Smoke test could not complete: $($_.Exception.Message). Verify manually."
        return
    }

    if ($LASTEXITCODE -ne 0) {
        Log-Warn "Smoke test could not complete (CLI exit $LASTEXITCODE). Verify manually."
        return
    }

    if ($output -match [regex]::Escape("SKILL FOUND: $SkillName")) {
        Log-Ok "Smoke test passed: agent sees skill '$SkillName'"
    }
    else {
        Log-Warn "Agent did not confirm skill '$SkillName'. A session restart may be required."
    }
}

#--------------------------------- summary ------------------------------------
function Show-PostInstallNotes {
    switch ($Agent) {
        'claude'  { Log-Info "Claude Code: start a new session (or /skills) to pick up new skills" }
        'copilot' { Log-Info "Copilot CLI: run '/skills reload', then '/skills info <name>' to verify" }
        'codex'   { Log-Info "Codex: restart the session; verify with the /skills selector" }
    }
}

#---------------------------------- main --------------------------------------
$script:DestRoot = Resolve-DestRoot -AgentName $Agent -Env $Environment
Log-Info "Agent: $Agent | Environment: $Environment | Destination: $script:DestRoot"

# Temp dir (for git clones and single-file wrapping), cleaned up at the end
$script:TmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("import_skill_" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $script:TmpDir -Force | Out-Null

try {
    # Git URL source -> shallow clone into temp
    $srcPath = $Source
    if ($Source -match '^(https?://|git@|ssh://)') {
        if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
            Die "git is required to import from a repository URL"
        }
        Log-Info "Cloning repository: $Source"
        $repoDir = Join-Path $script:TmpDir 'repo'
        & git clone --depth 1 --quiet $Source $repoDir
        if ($LASTEXITCODE -ne 0) { Die "Failed to clone $Source" }
        $srcPath = $repoDir
    }
    elseif (-not (Test-Path -LiteralPath $srcPath)) {
        Die "Source not found: $srcPath"
    }

    Import-FromSource $srcPath

    if ($script:InstalledSkills.Count -eq 0) {
        Log-Ok "Nothing new to install."
        exit 0
    }

    Write-Host ''
    Log-Ok "Imported $($script:InstalledSkills.Count) skill(s): $($script:InstalledSkills -join ' ')"
    Show-PostInstallNotes

    if ($Test) {
        foreach ($s in $script:InstalledSkills) {
            Invoke-SmokeTest $s
        }
    }
}
finally {
    if (Test-Path -LiteralPath $script:TmpDir) {
        Remove-Item -LiteralPath $script:TmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}