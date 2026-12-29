[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [ValidateRange(1, 3650)]
    [int]$OlderThanDays = 14,
    [ValidateRange(0, 1000)]
    [int]$KeepLast = 10,
    [switch]$Delete
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$artifactRoot = Join-Path $root 'artifacts\validation'

if (-not (Test-Path -LiteralPath $artifactRoot)) {
    Write-Host 'No validation artifacts directory exists.'
    exit 0
}

$resolvedRoot = (Resolve-Path -LiteralPath $artifactRoot).Path
$expectedRoot = (Join-Path $root 'artifacts\validation')
if (-not $resolvedRoot.Equals($expectedRoot, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Refusing cleanup: validation artifact root did not resolve to the expected repository folder.'
}

$folders = @(Get-ChildItem -LiteralPath $resolvedRoot -Directory -Force | Sort-Object LastWriteTimeUtc -Descending)
$protected = @($folders | Select-Object -First $KeepLast | ForEach-Object { $_.FullName })
$cutoff = [DateTime]::UtcNow.AddDays(-$OlderThanDays)
$eligible = @($folders | Where-Object { $_.LastWriteTimeUtc -lt $cutoff -and $_.FullName -notin $protected })

Write-Host ('Validation artifact root: ' + $resolvedRoot)
Write-Host ('Run directories found: ' + $folders.Count)
Write-Host ('Directories older than ' + $OlderThanDays + ' days and outside the newest ' + $KeepLast + ': ' + $eligible.Count)

if (-not $Delete) {
    Write-Host 'Dry run only. Re-run with -Delete to remove the listed directories.'
    $eligible | ForEach-Object { Write-Host ('  ' + $_.FullName) }
    exit 0
}

foreach ($folder in $eligible) {
    $candidate = (Resolve-Path -LiteralPath $folder.FullName).Path
    $parent = Split-Path -Parent $candidate
    if (-not $parent.Equals($resolvedRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw ('Refusing to delete path outside validation root: ' + $candidate)
    }
    if ($PSCmdlet.ShouldProcess($candidate, 'Remove old OpenScene validation run')) {
        Remove-Item -LiteralPath $candidate -Recurse -Force
        Write-Host ('Removed: ' + $candidate)
    }
}
