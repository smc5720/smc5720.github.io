#!/usr/bin/env pwsh
<#
.SYNOPSIS
Daily news automation: Dev.to + Google News Korea -> MDX -> git push

Usage:
  pwsh -File scripts\daily-news.ps1          # manual run
  pwsh -File scripts\register-task.ps1       # register scheduled task (once)
#>

$ErrorActionPreference = "Stop"

# UTF-8 for console and file I/O (required when running as a scheduled task)
[Console]::InputEncoding  = [System.Text.Encoding]::UTF8
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
# Encoding for strings piped into native commands (claude -p reads the prompt from stdin)
$OutputEncoding = [System.Text.Encoding]::UTF8

$ProjectRoot = Split-Path -Parent $PSScriptRoot
$LogDir  = Join-Path $ProjectRoot "logs"
$LogFile = Join-Path $LogDir "daily-news.log"
$TmpDir  = Join-Path $ProjectRoot "tmp"

if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir | Out-Null }
if (-not (Test-Path $TmpDir)) { New-Item -ItemType Directory -Path $TmpDir | Out-Null }

function Log {
    param([string]$Message, [string]$Level = "INFO")
    $ts   = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $line = "[$ts][$Level] $Message"
    [System.IO.File]::AppendAllText($LogFile, $line + [System.Environment]::NewLine, [System.Text.Encoding]::UTF8)
    Write-Host $line
}

. (Join-Path $PSScriptRoot "lib/invoke-claude.ps1")

# Generate MDX via claude -p.
# Primary path: claude outputs raw MDX to stdout → PowerShell writes the file.
# Fallback: if claude used the Write tool directly and succeeded, detect the new file.
function Invoke-ClaudeGenerate {
    param([string]$TempFile)

    # Snapshot existing posts so we can detect files claude may create via Write tool
    $postDir = Join-Path $ProjectRoot "content/posts"
    $before  = Get-ChildItem $postDir -Filter "*.mdx" | Select-Object -ExpandProperty Name

    # Read article data and template in PowerShell — claude needs no file-read permission
    $articleData = [System.IO.File]::ReadAllText($TempFile, [System.Text.Encoding]::UTF8)
    $templatePath = Join-Path $ProjectRoot "docs/news-post-template.md"
    $template = [System.IO.File]::ReadAllText($templatePath, [System.Text.Encoding]::UTF8)

    $prompt = @"
You are running in a non-interactive automation pipeline. You have NO tools available.
Do NOT call Write, Edit, Read, or Bash. Your only output channel is stdout.

CRITICAL: Your ENTIRE response must be raw MDX. Start with ---. No preamble. No code fences. No explanations.

Follow the template below EXACTLY:

=== NEWS POST TEMPLATE ===
$template
=== END TEMPLATE ===

== AUTOMATION-SPECIFIC RULES (override template where they conflict) ==
- readingTime: OMIT from frontmatter — the app calculates it automatically
- slug: ADD to frontmatter as a kebab-case English slug — used to determine the output filename
- description: ADD to frontmatter — 1-2 sentence Korean summary
- source_url: ADD to frontmatter — URL from the "url        :" line
- source_author: ADD to frontmatter — author name (Dev.to) or news outlet name (kr-news)
- source_published: ADD to frontmatter — date from the "published  :" line
- date: use the "published" date from article data (YYYY-MM-DD)
- Dev.to posts (article data contains "--- body_markdown ---"): use <LinkCard url="..." author="..." date="..." /> as the first body line
- kr-news posts (article data contains "--- 본문 ---"): use > **원문:** [제목](URL) — 언론사명 as the first body line
- cover (kr-news without cover_image): use the first Pexels suggestion URL; coverAlt = Pexels photo description in English

=== ARTICLE DATA ===
$articleData
=== END ===
"@

    $r = Invoke-ClaudeCli -Prompt $prompt
    if ($r.Stderr) { Log "  -> claude stderr: $($r.Stderr)" "WARN" }
    if ($r.ExitCode -ne 0) {
        Log "  -> claude exit $($r.ExitCode): $($r.Stdout)" "ERROR"
        return $false
    }
    $raw = $r.Stdout

    # Fallback: detect files claude wrote via Write tool (e.g. when --dangerously-skip-permissions auto-approved)
    $after  = Get-ChildItem $postDir -Filter "*.mdx" | Select-Object -ExpandProperty Name
    $newByTool = @($after | Where-Object { $before -notcontains $_ })
    if ($newByTool.Count -gt 0) {
        Log "  -> $($newByTool[0]) written (claude Write tool)"
        return $true
    }

    # Strip code fences if claude wrapped the output
    if ($raw -match '(?s)^```[a-z]*\r?\n(---[\s\S]+)\r?\n```\s*$') {
        $raw = $Matches[1].Trim()
    }

    # Drop any text before the frontmatter (a CLI notice or a stray preamble)
    # instead of discarding the whole post.
    if (-not $raw.StartsWith('---')) {
        $fm = [regex]::Match($raw, '(?m)^---\s*$')
        if ($fm.Success) {
            $pre = $raw.Substring(0, $fm.Index).Trim()
            Log "  -> dropped text before frontmatter: $pre" "WARN"
            $raw = $raw.Substring($fm.Index)
        }
    }

    # Validate: must look like MDX frontmatter
    if (-not $raw.StartsWith('---')) {
        $preview = if ($raw.Length -gt 200) { $raw.Substring(0, 200) + '...' } else { $raw }
        Log "  -> unexpected output (no frontmatter): $preview" "WARN"
        return $false
    }

    # Extract slug for filename
    if ($raw -match '(?m)^slug:\s*[''"]?([a-z0-9][a-z0-9-]*)[''"]?\s*$') {
        $slug = $Matches[1]
        $outFile = Join-Path $postDir "$slug.mdx"
        [System.IO.File]::WriteAllText($outFile, $raw + "`n", [System.Text.Encoding]::UTF8)
        Log "  -> $slug.mdx written"
        return $true
    }

    $preview = if ($raw.Length -gt 200) { $raw.Substring(0, 200) + '...' } else { $raw }
    Log "  -> slug not found: $preview" "WARN"
    return $false
}

# Native git failures don't throw in PowerShell, so check exit codes explicitly.
# Rebase onto origin first: a commit pushed from elsewhere made every push
# non-fast-forward on 2026-11-08/09 while the log still said "push complete".
function Push-Main {
    git pull --rebase --autostash origin main 2>&1 | ForEach-Object { Log "  $_" }
    if ($LASTEXITCODE -ne 0) {
        $code = $LASTEXITCODE
        git rebase --abort 2>&1 | Out-Null
        throw "git pull --rebase failed (exit $code)"
    }
    git push origin main 2>&1 | ForEach-Object { Log "  $_" }
    if ($LASTEXITCODE -ne 0) { throw "git push failed (exit $LASTEXITCODE)" }
    Log "push complete"
}

Set-Location $ProjectRoot
Log "=== daily news automation start ==="

$created   = 0
$attempted = 0

# ── Dev.to ────────────────────────────────────────────────────
Log "Dev.to: fetching list..."
try {
    $devtoList = (node scripts/fetch-news.mjs 2>&1) | Out-String
    $ids = [regex]::Matches($devtoList, '\[ID:\s*(\d+)\]') |
           ForEach-Object { $_.Groups[1].Value } |
           Select-Object -First 5

    if ($ids.Count -eq 0) {
        Log "Dev.to: no new articles"
    } else {
        Log "Dev.to: $($ids.Count) articles to process"
        foreach ($id in $ids) {
            Log "  Dev.to id=$id processing..."
            try {
                $content = (node scripts/fetch-news.mjs --id $id 2>&1) | Out-String
                $tmp = Join-Path $TmpDir "devto-$id.txt"
                [System.IO.File]::WriteAllText($tmp, $content, [System.Text.Encoding]::UTF8)
                $attempted++
                $ok = Invoke-ClaudeGenerate -TempFile $tmp
                Remove-Item $tmp -ErrorAction SilentlyContinue
                if ($ok) { $created++ }
                Log "  -> $(if ($ok) { 'done' } else { 'skipped' }) (devto-$id)"
            } catch {
                Log "  -> failed (devto-$id): $_" "ERROR"
            }
        }
    }
} catch {
    Log "Dev.to list fetch failed: $_" "ERROR"
}

# ── Google News Korea ─────────────────────────────────────────
Log "KR news: fetching list..."
try {
    $krList = (node scripts/fetch-kr-news.mjs 2>&1) | Out-String

    # Count numbered article lines — ASCII-only pattern, avoids encoding issues
    $total      = ([regex]::Matches($krList, '(?m)^\s+\d+\.')).Count
    $fetchCount = [Math]::Min($total, 5)

    if ($fetchCount -eq 0) {
        Log "KR news: no new articles"
    } else {
        Log "KR news: $fetchCount articles to process"
        for ($i = 1; $i -le $fetchCount; $i++) {
            Log "  KR news #$i processing..."
            try {
                $content = (node scripts/fetch-kr-news.mjs --fetch $i 2>&1) | Out-String
                $tmp = Join-Path $TmpDir "kr-news-$i.txt"
                [System.IO.File]::WriteAllText($tmp, $content, [System.Text.Encoding]::UTF8)
                $attempted++
                $ok = Invoke-ClaudeGenerate -TempFile $tmp
                Remove-Item $tmp -ErrorAction SilentlyContinue
                if ($ok) { $created++ }
                Log "  -> $(if ($ok) { 'done' } else { 'skipped' }) (kr-news #$i)"
            } catch {
                Log "  -> failed (kr-news #$i): $_" "ERROR"
            }
        }
    }
} catch {
    Log "KR news list fetch failed: $_" "ERROR"
}

# Every article failing is a pipeline problem, not bad luck — make it stand out.
# (2026-12-22..29 went unnoticed because each day only logged WARN + "0 articles".)
if ($attempted -gt 0 -and $created -eq 0) {
    Log "all $attempted articles failed to generate — check claude auth/output above" "ERROR"
}

# ── MDX validation ────────────────────────────────────────────
# A single post that fails to compile blocks every deploy (2026-09-17 incident:
# `<br>` in a table broke main for two weeks). Drop broken posts before commit;
# their source_id stays unused, so they're retried on the next run.
if ($created -gt 0) {
    Log "validating MDX..."
    node scripts/validate-mdx.mjs --changed --revert 2>&1 | ForEach-Object { Log "  $_" }
    if ($LASTEXITCODE -ne 0) { Log "MDX validation crashed, aborting before commit" "ERROR"; exit 1 }
}

# ── OG cache ──────────────────────────────────────────────────
# New posts add <LinkCard url="..."> entries. Scrape them here and commit the
# result so `next build` in CI never has to hit the network — an unseeded cache
# means 200+ live requests per build, which trips Next's 60s per-page limit.
if ($created -gt 0) {
    Log "refreshing OG cache..."
    try {
        node scripts/build-og-cache.mjs 2>&1 | ForEach-Object { Log "  $_" }
    } catch {
        Log "OG cache refresh failed (build will fall back to live fetch): $_" "WARN"
    }
}

# ── Git ───────────────────────────────────────────────────────
if ($created -gt 0) {
    Log "$created articles written. committing..."
    try {
        git add content/posts/ data/og-cache.json
        $staged = git diff --cached --name-only
        if ($staged) {
            $date = Get-Date -Format "yyyy-MM-dd"
            git commit -m "content: 뉴스 포스트 자동 추가 ($date)"
            if ($LASTEXITCODE -ne 0) { throw "git commit failed (exit $LASTEXITCODE)" }
            Push-Main
        } else {
            Log "nothing staged to commit"
        }
    } catch {
        Log "git error: $_" "ERROR"
    }
} else {
    Log "no new files, skipping commit"
}

Log "=== done ($created articles) ==="
