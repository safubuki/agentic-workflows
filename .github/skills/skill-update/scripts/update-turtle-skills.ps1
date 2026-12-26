[CmdletBinding()]
param(
  [string]$WorkspaceRoot,
  [string]$TargetRoot,
  [switch]$Apply,
  [switch]$NoVariants,
  [switch]$Json
)

$ErrorActionPreference = 'Stop'

function Resolve-FullPath([string]$PathValue) {
  if ([string]::IsNullOrWhiteSpace($PathValue)) {
    return $null
  }
  return [System.IO.Path]::GetFullPath($PathValue)
}

function Is-UnderPath([string]$PathValue, [string]$RootValue) {
  $full = [System.IO.Path]::GetFullPath($PathValue).TrimEnd('\')
  $root = [System.IO.Path]::GetFullPath($RootValue).TrimEnd('\')
  return $full.Equals($root, [System.StringComparison]::OrdinalIgnoreCase) -or
    $full.StartsWith($root + '\', [System.StringComparison]::OrdinalIgnoreCase)
}

function Ensure-Parent([string]$FilePath) {
  $parent = Split-Path -Parent $FilePath
  if ($parent -and -not (Test-Path -LiteralPath $parent)) {
    New-Item -ItemType Directory -Force -Path $parent | Out-Null
  }
}

$script:Latin1 = [System.Text.Encoding]::GetEncoding(28591)
$script:Sha256 = [System.Security.Cryptography.SHA256]::Create()

function Get-ContentHash([string]$FilePath) {
  # Same text with CRLF or LF line endings must count as the same file: Git checkouts and
  # install-skills copies differ only in line endings, and that is not a newer version.
  $text = $script:Latin1.GetString([System.IO.File]::ReadAllBytes($FilePath)).Replace("`r`n", "`n")
  $digest = $script:Sha256.ComputeHash($script:Latin1.GetBytes($text))
  return ([System.BitConverter]::ToString($digest)).Replace('-', '')
}

function Get-HashOrNull([string]$FilePath) {
  if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
    return $null
  }
  return Get-ContentHash $FilePath
}

function Get-GitTop([string]$PathValue) {
  try {
    $top = git -C $PathValue rev-parse --show-toplevel 2>$null
    if ($LASTEXITCODE -eq 0 -and $top) {
      return [System.IO.Path]::GetFullPath($top.Trim())
    }
  } catch {}
  return $null
}

function Get-ProjectRoot([string]$PathValue, [string]$WorkspaceValue) {
  $gitTop = Get-GitTop $PathValue
  if ($gitTop) {
    return $gitTop
  }
  $full = [System.IO.Path]::GetFullPath($PathValue)
  $workspace = [System.IO.Path]::GetFullPath($WorkspaceValue).TrimEnd('\')
  $relative = $full.Substring($workspace.Length).TrimStart('\')
  $first = $relative.Split('\')[0]
  return Join-Path $workspace $first
}

function Get-GitDate([string]$ProjectRoot, [string]$FilePath) {
  try {
    $project = [System.IO.Path]::GetFullPath($ProjectRoot).TrimEnd('\')
    $file = [System.IO.Path]::GetFullPath($FilePath)
    $rel = $file.Substring($project.Length + 1).Replace('\', '/')
    $date = git -C $project log -1 --format=%cI -- $rel 2>$null
    if ($LASTEXITCODE -eq 0 -and $date) {
      return [DateTimeOffset]::Parse($date.Trim())
    }
  } catch {}
  return [DateTimeOffset]::MinValue
}

function Find-SkillsRoots([string]$WorkspaceValue, [string]$TargetValue) {
  # Folders that never hold the user's own skills: build output, caches, virtualenvs (Python packages such as
  # fastapi/typer ship their own .agents/skills), work/temp copies, backups, and tutorial samples.
  $skipNames = @('.git', 'node_modules', 'dist', 'build', '.next', 'coverage', '__pycache__', 'site-packages',
    '.work', '.tmp', 'tmp', '.codex-runtime', '.skills-backups', '.skill-variants', 'samples')
  $skipPatterns = @('.venv*', 'venv*', '.tox')
  # <workspace>/<project>/.agents/skills is depth 3; allow one grouping folder (<workspace>/<group>/<project>/...) = 4.
  $maxSkillsDepth = 4
  $queue = New-Object System.Collections.Queue
  foreach ($dir in Get-ChildItem -Path $WorkspaceValue -Directory -Force -ErrorAction SilentlyContinue) {
    $queue.Enqueue([pscustomobject]@{ Dir = $dir; Depth = 1 })
  }

  $roots = @()
  while ($queue.Count -gt 0) {
    $item = $queue.Dequeue()
    $dir = $item.Dir
    $depth = $item.Depth
    if (Is-UnderPath $dir.FullName $TargetValue) {
      continue
    }
    if ($skipNames -contains $dir.Name) {
      continue
    }
    $skipByPattern = $false
    foreach ($pattern in $skipPatterns) {
      if ($dir.Name -like $pattern) { $skipByPattern = $true; break }
    }
    if ($skipByPattern) {
      continue
    }

    $parent = Split-Path -Parent $dir.FullName
    $parentName = if ($parent) { Split-Path -Leaf $parent } else { '' }
    $skillParentNames = @('.agents', '.agent', '.claude', '.github', '.grok')
    if ($dir.Name -eq 'skills' -and ($skillParentNames -contains $parentName)) {
      $roots += $dir
      continue
    }

    if ($depth -ge $maxSkillsDepth) {
      continue
    }
    foreach ($child in Get-ChildItem -Path $dir.FullName -Directory -Force -ErrorAction SilentlyContinue) {
      $queue.Enqueue([pscustomobject]@{ Dir = $child; Depth = $depth + 1 })
    }
  }
  return $roots | Sort-Object FullName
}

function Get-VariantRank($Candidate, [int]$Count) {
  $extension = [System.IO.Path]::GetExtension($Candidate.Path).ToLowerInvariant()
  $rel = $Candidate.Rel.Replace('\', '/')
  # Accumulated references (overview records) only grow, so the longest copy holds the most knowledge.
  # Scripts are ranked by date like any other file: "longest wins" let an older script with a
  # longer path in its help text replace a newer library version.
  $isAccumulatedReference = $Candidate.Skill -like '*overview' -or
    $rel -match '^references/(implementation-patterns|project-details|current-issues-qa)\.md$'

  if ($isAccumulatedReference) {
    return [pscustomobject]@{
      A = [int64]$Candidate.Length
      B = $Candidate.GitDate.UtcTicks
      C = $Candidate.MTime.Ticks
      D = $Count
    }
  }

  return [pscustomobject]@{
    A = $Candidate.GitDate.UtcTicks
    B = $Candidate.MTime.Ticks
    C = [int64]$Candidate.Length
    D = $Count
  }
}

function Is-RankBetter($Left, $Right) {
  if ($null -eq $Right) {
    return $true
  }
  if ($Left.A -ne $Right.A) {
    return $Left.A -gt $Right.A
  }
  if ($Left.B -ne $Right.B) {
    return $Left.B -gt $Right.B
  }
  if ($Left.C -ne $Right.C) {
    return $Left.C -gt $Right.C
  }
  return $Left.D -gt $Right.D
}

function Test-LibraryRoot([string]$PathValue) {
  # The library root holds skills/ and sets/common.txt.
  return (Test-Path -LiteralPath (Join-Path $PathValue 'skills') -PathType Container) -and
    (Test-Path -LiteralPath (Join-Path $PathValue 'sets\common.txt') -PathType Leaf)
}

function Find-AggregationTarget([string]$StartPath) {
  # Locate the turtle-skills-neo library root from wherever this skill is
  # installed: inside the library (skills/skill-update), or copied into another
  # project (or a user-level folder) whose ancestor also contains turtle-skills-neo.
  $current = [System.IO.Path]::GetFullPath($StartPath)
  while ($current) {
    if (Test-LibraryRoot $current) {
      return $current
    }
    $sibling = Join-Path $current 'turtle-skills-neo'
    if (Test-LibraryRoot $sibling) {
      return $sibling
    }
    $nested = Join-Path (Join-Path $current 'git_home') 'turtle-skills-neo'
    if (Test-LibraryRoot $nested) {
      return $nested
    }
    $parent = Split-Path -Parent $current
    if (-not $parent -or $parent -eq $current) {
      break
    }
    $current = $parent
  }
  return $null
}

function Get-TargetSkillDate([string]$RepoRootValue, [string]$SkillDir) {
  # Newest commit touching the skill in the aggregation repo. Uncommitted edits
  # count as "now" so work in progress is never overwritten by older copies.
  if (-not (Test-Path -LiteralPath $SkillDir -PathType Container)) {
    return $null
  }
  try {
    $dirty = git -C $RepoRootValue status --porcelain -- $SkillDir 2>$null
    if ($LASTEXITCODE -eq 0 -and $dirty) {
      return [DateTimeOffset]::Now
    }
    $date = git -C $RepoRootValue log -1 --format=%cI -- $SkillDir 2>$null
    if ($LASTEXITCODE -eq 0 -and $date) {
      return [DateTimeOffset]::Parse($date.Trim())
    }
  } catch {}
  return [DateTimeOffset]::MinValue
}

function Get-CandidateDate($Candidate) {
  if ($Candidate.GitDate -ne [DateTimeOffset]::MinValue) {
    return $Candidate.GitDate
  }
  return [DateTimeOffset]$Candidate.MTime
}

$scriptRoot = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $TargetRoot) {
  $TargetRoot = Find-AggregationTarget $scriptRoot
  if (-not $TargetRoot) {
    throw "The turtle-skills-neo library was not found. Pass -TargetRoot <path to turtle-skills-neo>."
  }
}
$TargetRoot = Resolve-FullPath $TargetRoot
if (-not (Test-LibraryRoot $TargetRoot)) {
  throw "Not a skill library (needs skills\ and sets\common.txt): $TargetRoot"
}
# The whole library repo is excluded from scanning so it never imports itself.
$RepoRoot = $TargetRoot
if (-not $WorkspaceRoot) {
  $WorkspaceRoot = Split-Path -Parent $RepoRoot
}
$WorkspaceRoot = Resolve-FullPath $WorkspaceRoot

# Skills deliberately removed from the library. They still exist in older
# projects, so without this list every update would bring them back.
$retiredPath = Join-Path $TargetRoot 'sets\retired.txt'
$retiredSkills = @()
if (Test-Path -LiteralPath $retiredPath -PathType Leaf) {
  $retiredSkills = @(
    Get-Content -LiteralPath $retiredPath -Encoding UTF8 |
      ForEach-Object { ($_ -replace '#.*$', '').Trim() } |
      Where-Object { $_ }
  )
}

if (-not (Test-Path -LiteralPath $WorkspaceRoot -PathType Container)) {
  throw "WorkspaceRoot does not exist: $WorkspaceRoot"
}
if ($Apply -and -not (Test-Path -LiteralPath $TargetRoot -PathType Container)) {
  New-Item -ItemType Directory -Force -Path $TargetRoot | Out-Null
}

# The library keeps one copy of each skill under skills/. Agent-specific folders
# (.agents/.claude/.github) are created only in projects by setup_script/install-skills.mjs.
$targetAgents = Join-Path $TargetRoot 'skills'
$variantsRoot = Join-Path $TargetRoot '.skill-variants'

$sourceRoots = @(Find-SkillsRoots $WorkspaceRoot $RepoRoot)
$candidates = @()
$retiredSeen = @{}

foreach ($root in $sourceRoots) {
  $projectRoot = Get-ProjectRoot $root.FullName $WorkspaceRoot
  $project = Split-Path -Leaf $projectRoot
  $kind = Split-Path -Leaf (Split-Path -Parent $root.FullName)

  foreach ($skill in Get-ChildItem -Path $root.FullName -Directory -Force -ErrorAction SilentlyContinue) {
    if ($retiredSkills -contains $skill.Name) {
      $retiredSeen[$skill.Name] = $true
      continue
    }
    foreach ($file in Get-ChildItem -Path $skill.FullName -File -Recurse -Force -ErrorAction SilentlyContinue) {
      if ($file.FullName -match '[\\/]__pycache__[\\/]') {
        continue
      }
      $rel = $file.FullName.Substring($skill.FullName.Length + 1)
      $candidates += [pscustomobject]@{
        Skill = $skill.Name
        Rel = $rel
        Hash = (Get-ContentHash $file.FullName)
        Path = $file.FullName
        Length = $file.Length
        MTime = $file.LastWriteTime
        GitDate = (Get-GitDate $projectRoot $file.FullName)
        Project = $project
        Kind = $kind
        Source = "$project/$kind"
      }
    }
  }
}

$summary = [ordered]@{
  WorkspaceRoot = $WorkspaceRoot
  TargetRoot = $TargetRoot
  Apply = [bool]$Apply
  SourceRoots = @($sourceRoots).Count
  SourceSkillCopies = 0
  SourceSkillNames = 0
  CanonicalFiles = 0
  ConflictingFiles = 0
  Added = 0
  Updated = 0
  Unchanged = 0
  VariantFiles = 0
  KeptNewerTarget = @()
  SkippedRetired = @()
  TargetOnlySkills = @()
}
$summary.SkippedRetired = @($retiredSeen.Keys | Sort-Object)

if (@($candidates).Count -eq 0) {
  if ($Json) {
    $summary | ConvertTo-Json -Depth 6
  } else {
    Write-Host "No source skills found."
  }
  exit 0
}

$summary.SourceSkillCopies = @(($candidates | Group-Object Skill, Source)).Count
$skillNames = @($candidates | Select-Object -ExpandProperty Skill -Unique | Sort-Object)
$summary.SourceSkillNames = $skillNames.Count

if ($Apply) {
  New-Item -ItemType Directory -Force -Path $targetAgents | Out-Null
  if (-not $NoVariants) {
    New-Item -ItemType Directory -Force -Path $variantsRoot | Out-Null
  }
}

$manifest = [ordered]@{
  generatedAt = (Get-Date).ToString('o')
  workspace = $WorkspaceRoot
  target = $TargetRoot
  canonicalSkills = 'skills'
  sourceRoots = @($sourceRoots | ForEach-Object { $_.FullName })
  sourceSkillCount = $skillNames.Count
  targetOnlySkills = @()
  conflictCount = 0
  skills = @()
}

foreach ($skillName in $skillNames) {
  $skillFiles = @($candidates | Where-Object Skill -eq $skillName)
  $skillEntry = [ordered]@{
    name = $skillName
    sourceCount = @(($skillFiles | Group-Object Source)).Count
    keptTarget = $false
    files = @()
  }

  # Skill-level freshness gate: when the library copy is at least as new as
  # every project copy (it was edited, merged or slimmed down here), leave it
  # alone instead of re-adding old files or overwriting it with older text.
  $targetDate = Get-TargetSkillDate $RepoRoot (Join-Path $targetAgents $skillName)
  if ($null -ne $targetDate) {
    $sourceDate = [DateTimeOffset]::MinValue
    $targetSkillDir = Join-Path $targetAgents $skillName
    foreach ($candidate in $skillFiles) {
      # A project copy that equals the library file (for example one written by install-skills)
      # is not a newer version, even if it is uncommitted and has a fresh timestamp.
      $libraryHash = Get-HashOrNull (Join-Path $targetSkillDir $candidate.Rel)
      if ($libraryHash -and $libraryHash -eq $candidate.Hash) {
        continue
      }
      $candidateDate = Get-CandidateDate $candidate
      if ($candidateDate -gt $sourceDate) {
        $sourceDate = $candidateDate
      }
    }
    if ($targetDate -ge $sourceDate) {
      $summary.KeptNewerTarget += $skillName
      $skillEntry.keptTarget = $true
      $manifest.skills += $skillEntry
      continue
    }
  }

  foreach ($rel in @($skillFiles | Select-Object -ExpandProperty Rel -Unique | Sort-Object)) {
    $relCandidates = @($skillFiles | Where-Object Rel -eq $rel)
    $hashGroups = @($relCandidates | Group-Object Hash)
    $groupChoices = @()

    foreach ($group in $hashGroups) {
      $bestCandidate = $null
      $bestRank = $null
      foreach ($candidate in @($group.Group)) {
        $rank = Get-VariantRank $candidate $group.Count
        if (Is-RankBetter $rank $bestRank) {
          $bestCandidate = $candidate
          $bestRank = $rank
        }
      }
      $groupChoices += [pscustomobject]@{
        Hash = $group.Name
        Count = $group.Count
        Candidate = $bestCandidate
        Rank = $bestRank
        Sources = @($group.Group | Select-Object -ExpandProperty Source -Unique | Sort-Object)
      }
    }

    $chosen = $null
    foreach ($choice in $groupChoices) {
      if ($null -eq $chosen -or (Is-RankBetter $choice.Rank $chosen.Rank)) {
        $chosen = $choice
      }
    }

    $targetFile = Join-Path (Join-Path $targetAgents $skillName) $rel
    $currentHash = Get-HashOrNull $targetFile
    if ($null -eq $currentHash) {
      $summary.Added += 1
    } elseif ($currentHash -ne $chosen.Hash) {
      $summary.Updated += 1
    } else {
      $summary.Unchanged += 1
    }

    if ($Apply -and $currentHash -ne $chosen.Hash) {
      Ensure-Parent $targetFile
      Copy-Item -LiteralPath $chosen.Candidate.Path -Destination $targetFile -Force
    }

    $variantEntries = @()
    foreach ($choice in @($groupChoices | Where-Object { $_.Hash -ne $chosen.Hash })) {
      $variantTarget = Join-Path (Join-Path (Join-Path $variantsRoot $skillName) $choice.Hash.Substring(0, 12)) $rel
      if (-not $NoVariants) {
        $summary.VariantFiles += 1
        if ($Apply) {
          Ensure-Parent $variantTarget
          Copy-Item -LiteralPath $choice.Candidate.Path -Destination $variantTarget -Force
        }
      }
      $variantEntries += [ordered]@{
        hash = $choice.Hash
        representative = $choice.Candidate.Path
        sources = @($choice.Sources)
        storedAt = if ($NoVariants) { $null } else { $variantTarget.Substring($TargetRoot.Length + 1) }
      }
    }

    if ($hashGroups.Count -gt 1) {
      $summary.ConflictingFiles += 1
      $manifest.conflictCount += 1
    }

    $summary.CanonicalFiles += 1
    $skillEntry.files += [ordered]@{
      path = $rel.Replace('\', '/')
      chosenHash = $chosen.Hash
      chosenSource = $chosen.Candidate.Source
      chosenPath = $chosen.Candidate.Path
      chosenGitDate = if ($chosen.Candidate.GitDate -eq [DateTimeOffset]::MinValue) { $null } else { $chosen.Candidate.GitDate.ToString('o') }
      variants = $variantEntries
    }
  }

  $manifest.skills += $skillEntry
}

if (Test-Path -LiteralPath $targetAgents -PathType Container) {
  $targetSkillNames = @(Get-ChildItem -Path $targetAgents -Directory -Force -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
  $summary.TargetOnlySkills = @($targetSkillNames | Where-Object { $skillNames -notcontains $_ } | Sort-Object)
  $manifest.targetOnlySkills = $summary.TargetOnlySkills
}

if ($Apply) {
  $manifestPath = Join-Path $TargetRoot '.skills-aggregation-manifest.json'
  # Write UTF-8 without BOM so the JSON parses cleanly (a leading BOM breaks JSON.parse).
  $manifestJson = $manifest | ConvertTo-Json -Depth 30
  [System.IO.File]::WriteAllText($manifestPath, $manifestJson, (New-Object System.Text.UTF8Encoding($false)))
}

if ($Json) {
  $summary | ConvertTo-Json -Depth 8
} else {
  Write-Host "Skill update summary:"
  foreach ($key in $summary.Keys) {
    $value = $summary[$key]
    if ($value -is [array]) {
      $value = if ($value.Count -eq 0) { '[]' } else { $value -join ', ' }
    }
    Write-Host ("  {0}: {1}" -f $key, $value)
  }
  if (-not $Apply) {
    Write-Host "Dry run only. Re-run with -Apply to update turtle-skills-neo."
  }
}
