# Shared `claude -p` wrapper for the automation scripts (dot-source it).
#
# Keeps stdout and stderr apart. Both scripts used `2>&1 | Out-String`, so a CLI
# warning ("this sign-in ends between ...") landed in front of the generated MDX
# and every post failed the frontmatter check from 2026-12-22 to 12-29.
#
# The prompt goes in on stdin: passed as an argument, a long article exceeds
# Windows' ~32K command-line limit.
function Invoke-ClaudeCli {
    param([Parameter(Mandatory)][string]$Prompt)

    $lines = $Prompt | claude -p --dangerously-skip-permissions 2>&1
    $exit  = $LASTEXITCODE

    $isErr  = { $_ -is [System.Management.Automation.ErrorRecord] }
    $stdout = ($lines | Where-Object { -not (& $isErr) } | Out-String).Trim()
    $stderr = ($lines | Where-Object $isErr | ForEach-Object { $_.ToString() } | Out-String).Trim()

    [pscustomobject]@{ Stdout = $stdout; Stderr = $stderr; ExitCode = $exit }
}
