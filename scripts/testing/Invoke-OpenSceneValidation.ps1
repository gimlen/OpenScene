[CmdletBinding()]
param(
    [ValidateSet('Preflight', 'Shorts', 'Full', 'All', 'CI')]
    [string]$Profile = 'All',
    [ValidateRange(1, 8)]
    [int]$MaxWorkers = 2,
    [switch]$InstallDependencies,
    [switch]$RunWindowsSupervisor,
    [switch]$RunShortsProductIntegration,
    [string]$ArtifactRoot
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$started = [DateTime]::UtcNow
$stages = New-Object 'System.Collections.Generic.List[object]'

function Find-CommandPath([string]$Name) {
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($null -eq $cmd) { return $null }
    if ($cmd.Source) { return $cmd.Source }
    if ($cmd.Path) { return $cmd.Path }
    return $cmd.Name
}

function Add-Result([string]$Name, [string]$Status, [int]$Code, [double]$Seconds, [string]$Log, [string]$Note) {
    [void]$stages.Add([ordered]@{
        name = $Name
        status = $Status
        exitCode = $Code
        durationSeconds = [Math]::Round($Seconds, 2)
        log = $Log
        note = $Note
    })
    Write-Host ("[{0}] {1} ({2}s)" -f $Status, $Name, [Math]::Round($Seconds, 2))
    if ($Note) { Write-Host ('  ' + $Note) }
}


function Write-RunnerTrace([string]$Message) {
    $line = "[{0}] {1}" -f [DateTime]::UtcNow.ToString('o'), $Message
    try {
        Add-Content -LiteralPath (Join-Path $runDir 'runner-trace.log') -Value $line -Encoding UTF8
    }
    catch {
        Write-Host ('RUNNER_TRACE_WRITE_FAILED=' + $_.Exception.Message)
    }
}

function Invoke-Step([string]$Name, [string]$Executable, [string[]]$Arguments, [string]$LogName, [string]$Note = '') {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $logPath = Join-Path $runDir $LogName
    $output = @()
    $code = 127
    $stepStarted = [DateTime]::UtcNow
    @(
        "Stage: $Name",
        "Executable: $Executable",
        "StartedAtUtc: $($stepStarted.ToString('o'))",
        "Arguments: $($Arguments -join ' ')",
        ''
    ) | Set-Content -LiteralPath $logPath -Encoding UTF8
    Write-RunnerTrace "stage_start name='$Name' executable='$Executable'"

    $previousErrorActionPreference = $ErrorActionPreference
    try {
        # Native tools may write normal diagnostics or progress to stderr. With
        # ErrorActionPreference=Stop, PowerShell can promote that stream to a
        # terminating NativeCommandError before the process exit code is captured.
        # Keep invocation errors non-terminating while still capturing both streams.
        $ErrorActionPreference = 'Continue'
        $output = @(& $Executable @Arguments 2>&1 | ForEach-Object { $_.ToString() })
        $code = $LASTEXITCODE
        if ($null -eq $code) { $code = 0 }
    }
    catch {
        $output += ("PowerShell invocation exception: " + $_.Exception.Message)
        $output += ($_ | Format-List * -Force | Out-String)
        $code = 127
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
        $watch.Stop()
    }

    if ($output.Count -gt 0) {
        $output | Add-Content -LiteralPath $logPath -Encoding UTF8
    }
    @(
        '',
        "ExitCode: $code",
        "DurationSeconds: $([Math]::Round($watch.Elapsed.TotalSeconds, 2))",
        "FinishedAtUtc: $([DateTime]::UtcNow.ToString('o'))"
    ) | Add-Content -LiteralPath $logPath -Encoding UTF8

    Write-Host ''
    Write-Host ('--- ' + $Name + ' ---')
    $output | Select-Object -Last 25 | ForEach-Object { Write-Host $_ }
    $status = if ($code -eq 0) { 'PASSED' } else { 'FAILED' }
    Add-Result $Name $status ([int]$code) $watch.Elapsed.TotalSeconds $LogName $Note
    Write-RunnerTrace "stage_finish name='$Name' status='$status' exitCode=$code"
    return [int]$code
}

function Add-Blocked([string]$Name, [string]$Command, [string]$LogName, [string]$Reason) {
    @($Reason) | Set-Content -LiteralPath (Join-Path $runDir $LogName) -Encoding UTF8
    Add-Result $Name 'BLOCKED' 2 0 $LogName $Reason
}

$git = Find-CommandPath 'git'
$node = Find-CommandPath 'node'
$npm = Find-CommandPath 'npm'
$ffmpeg = if ($env:FFMPEG_PATH) { $env:FFMPEG_PATH } else { Find-CommandPath 'ffmpeg' }
$ffprobe = if ($env:FFPROBE_PATH) { $env:FFPROBE_PATH } else { Find-CommandPath 'ffprobe' }

$head = 'unknown'
$branch = 'unknown'
$gitDirty = $false
$untrackedCount = 0
$submoduleLines = @()
if ($git) {
    $headResult = @(& $git rev-parse HEAD 2>&1)
    if ($LASTEXITCODE -eq 0) { $head = ($headResult -join '').Trim() }
    $branchResult = @(& $git branch --show-current 2>&1)
    if ($LASTEXITCODE -eq 0 -and $branchResult.Count -gt 0) { $branch = ($branchResult -join '').Trim() }
    $statusLines = @(& $git status --porcelain --untracked-files=all 2>&1)
    if ($LASTEXITCODE -eq 0) {
        $statusLines = @($statusLines | ForEach-Object { $_.ToString() } | Where-Object { $_ })
        $gitDirty = @($statusLines | Where-Object { $_ -notmatch '^\?\?' }).Count -gt 0
        $untrackedCount = @($statusLines | Where-Object { $_ -match '^\?\?' }).Count
    }
    if (Test-Path -LiteralPath (Join-Path $root '.gitmodules')) {
        $submoduleLines = @(& $git submodule status --recursive 2>&1 | ForEach-Object { $_.ToString() })
    }
}
$shortSha = if ($head -ne 'unknown') { $head.Substring(0, [Math]::Min(8, $head.Length)) } else { 'unknown' }
if ([string]::IsNullOrWhiteSpace($ArtifactRoot)) {
    $artifactBase = Join-Path $root 'artifacts\validation'
}
elseif ([IO.Path]::IsPathRooted($ArtifactRoot)) {
    $artifactBase = $ArtifactRoot
}
else {
    $artifactBase = Join-Path $root $ArtifactRoot
}
New-Item -ItemType Directory -Path $artifactBase -Force | Out-Null
$runId = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss') + '-' + $shortSha
$runDir = Join-Path $artifactBase $runId
if (Test-Path -LiteralPath $runDir) {
    $runId += '-' + (Get-Random -Minimum 1000 -Maximum 9999)
    $runDir = Join-Path $artifactBase $runId
}
New-Item -ItemType Directory -Path $runDir -Force | Out-Null

Write-Host 'OpenScene validation runner'
Write-Host ('Profile: ' + $Profile)
Write-Host ('Branch: ' + $branch)
Write-Host ('HEAD: ' + $head)
Write-Host ('Artifacts: ' + $runDir)

$nodeVersion = if ($node) { ((& $node --version 2>&1) -join '').Trim() } else { 'missing' }
$npmVersion = if ($npm) { ((& $npm --version 2>&1) -join '').Trim() } else { 'missing' }
$gitVersion = if ($git) { ((& $git --version 2>&1) -join '').Trim() } else { 'missing' }
$ffmpegVersion = 'missing'
if ($ffmpeg) {
    $ffmpegCommand = if (Test-Path -LiteralPath $ffmpeg) { $ffmpeg } else { Find-CommandPath 'ffmpeg' }
    if ($ffmpegCommand) { $ffmpegVersion = ((& $ffmpegCommand -version 2>&1 | Select-Object -First 1) -join '').Trim() }
}

$vsPath = $null
$arm64Libcpmt = $false
$programFilesX86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
if ($programFilesX86) {
    $vswhere = Join-Path $programFilesX86 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path -LiteralPath $vswhere) {
        $found = @(& $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath 2>&1)
        if ($LASTEXITCODE -eq 0 -and $found.Count -gt 0) {
            $vsPath = ($found -join '').Trim()
            $msvcRoot = Join-Path $vsPath 'VC\Tools\MSVC'
            if (Test-Path -LiteralPath $msvcRoot) {
                $arm64Libcpmt = @(
                    Get-ChildItem -LiteralPath $msvcRoot -Directory -ErrorAction SilentlyContinue |
                    Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'lib\arm64\libcpmt.lib') }
                ).Count -gt 0
            }
        }
    }
}

$submodulesReady = $true
if (Test-Path -LiteralPath (Join-Path $root '.gitmodules')) {
    if ($submoduleLines.Count -eq 0) { $submodulesReady = $false }
    foreach ($line in $submoduleLines) {
        if ($line -match '^[\+\-U]') { $submodulesReady = $false }
    }
}
$dependenciesReady = (Test-Path -LiteralPath (Join-Path $root 'node_modules\vitest\vitest.mjs')) -and
    (Test-Path -LiteralPath (Join-Path $root 'node_modules\electron\dist\electron.exe'))

if ($InstallDependencies -and $npm -and -not $dependenciesReady) {
    [void](Invoke-Step 'Install locked dependencies' $npm @('ci') 'npm-ci.log' 'Runs npm ci; installs the committed lockfile into node_modules.')
    $dependenciesReady = (Test-Path -LiteralPath (Join-Path $root 'node_modules\vitest\vitest.mjs')) -and
        (Test-Path -LiteralPath (Join-Path $root 'node_modules\electron\dist\electron.exe'))
}

$preflightNotes = @()
if (-not $git) { $preflightNotes += 'Git executable not found.' }
if (-not $node -or -not $npm) { $preflightNotes += 'Node.js or npm is unavailable.' }
if (-not $submodulesReady) { $preflightNotes += 'Submodules are missing, mismatched or conflicted. Run git -c core.autocrlf=false submodule update --init --recursive.' }
if (-not $dependenciesReady) { $preflightNotes += 'Root dependencies are absent. Rerun with -InstallDependencies.' }
if ($gitDirty) { $preflightNotes += 'Tracked working-tree changes exist; evidence is not an exact clean-commit run.' }
if ($untrackedCount -gt 0) { $preflightNotes += "$untrackedCount untracked path(s) exist; names are deliberately omitted." }
if ($env:OS -eq 'Windows_NT' -and -not $arm64Libcpmt) { $preflightNotes += 'ARM64 libcpmt.lib is missing; the native Windows supervisor hook may fail.' }

$preflightStatus = if (-not $git -or -not $node -or -not $npm -or -not $submodulesReady -or -not $dependenciesReady) { 'BLOCKED' } else { 'PASSED' }
$preflightLogLines = @(
    "Repository: $root",
    "Branch: $branch",
    "HEAD: $head",
    "Tracked working tree dirty: $gitDirty",
    "Untracked path count: $untrackedCount",
    "Submodules ready: $submodulesReady",
    ($submoduleLines -join [Environment]::NewLine),
    "Node: $nodeVersion",
    "npm: $npmVersion",
    "Git: $gitVersion",
    "FFmpeg: $ffmpegVersion",
    "FFprobe available: $([bool]($ffprobe -and (Test-Path -LiteralPath $ffprobe)))",
    "Visual Studio detected: $([bool]$vsPath)",
    "ARM64 libcpmt.lib: $arm64Libcpmt"
)
$preflightLogLines | Set-Content -LiteralPath (Join-Path $runDir 'preflight.log') -Encoding UTF8
Add-Result 'Preflight' $preflightStatus $(if ($preflightStatus -eq 'PASSED') { 0 } else { 2 }) 0 'preflight.log' ($preflightNotes -join ' ')

$environment = [ordered]@{
    capturedAtUtc = [DateTime]::UtcNow.ToString('o')
    powershell = $PSVersionTable.PSVersion.ToString()
    powershellEdition = $PSVersionTable.PSEdition
    operatingSystem = [Environment]::OSVersion.VersionString
    node = $nodeVersion
    npm = $npmVersion
    git = $gitVersion
    ffmpegVersion = $ffmpegVersion
    ffmpegAvailable = [bool]($ffmpeg -and (Test-Path -LiteralPath $ffmpeg))
    ffprobeAvailable = [bool]($ffprobe -and (Test-Path -LiteralPath $ffprobe))
    visualStudioDetected = [bool]$vsPath
    arm64LibcpmtAvailable = $arm64Libcpmt
}
$preflight = [ordered]@{
    gitHead = $head
    branch = $branch
    trackedWorkingTreeDirty = $gitDirty
    untrackedPathCount = $untrackedCount
    submodulesReady = $submodulesReady
    submoduleStatus = $submoduleLines
    dependenciesInstalled = $dependenciesReady
}

$canRun = [bool]$node -and [bool]$npm -and $dependenciesReady
$runShorts = $Profile -in @('Shorts', 'All')
$runFull = $Profile -in @('Full', 'All')
$runCi = $Profile -eq 'CI'

Push-Location $root
try {
    if ($Profile -ne 'Preflight' -and -not $canRun) {
        Add-Blocked 'Application verification' 'npm / Vitest' 'application.blocked.log' 'Install Node.js, npm and root dependencies first.'
    }
    elseif ($Profile -ne 'Preflight') {
        if ($runShorts -or $runFull) {
            [void](Invoke-Step 'TypeScript typecheck' $npm @('run', 'typecheck') 'typecheck.log')
        }

        if ($runShorts) {
            $shortsTests = @(
                'tests/shortsCandidateSelection.test.ts',
                'tests/shortsService.test.ts',
                'tests/shortsRecipe.test.ts',
                'tests/shortsReviewState.test.ts',
                'tests/shortsReviewRendererIntegration.test.ts',
                'tests/shortsWorkspaceProjectBoundary.test.ts',
                'tests/requestedShortsHost.test.ts',
                'tests/requestedShortsOwnedEditor.test.ts',
                'tests/shortsAgentTools.test.ts',
                'tests/shortsAgentWait.test.ts',
                'tests/nlFirstShortsEntry.test.ts'
            )
            $testArgs = @('exec', '--', 'vitest', 'run', '--maxWorkers=1') + $shortsTests
            [void](Invoke-Step 'Shorts-focused tests' $npm $testArgs 'shorts-focused-tests.log' 'Evidence selection, service lifecycle, review/materialization, editing boundaries and chat entry integration.')

            if ($ffmpeg -and $ffprobe) {
                $mediaDir = Join-Path $runDir 'media-smoke'
                $oldFfmpeg = $env:FFMPEG_PATH
                $oldFfprobe = $env:FFPROBE_PATH
                try {
                    if (-not $env:FFMPEG_PATH) { $env:FFMPEG_PATH = $ffmpeg }
                    if (-not $env:FFPROBE_PATH) { $env:FFPROBE_PATH = $ffprobe }
                    [void](Invoke-Step 'Synthetic media smoke harness' $node @('scripts/shorts-media.mjs', 'self-test', $mediaDir, 'smoke') 'media-smoke.log' 'Independent H264/AAC/portrait/SRT harness only; it does not execute ShortsService.')
                }
                finally {
                    $env:FFMPEG_PATH = $oldFfmpeg
                    $env:FFPROBE_PATH = $oldFfprobe
                }
            }
            else {
                Add-Blocked 'Synthetic media smoke harness' 'node scripts/shorts-media.mjs self-test' 'media-smoke.blocked.log' 'FFmpeg or FFprobe is unavailable. Configure them in PATH or FFMPEG_PATH / FFPROBE_PATH.'
            }
        }

        if ($runFull) {
            [void](Invoke-Step 'Full Vitest suite' $npm @('exec', '--', 'vitest', 'run', "--maxWorkers=$MaxWorkers") 'full-vitest.log' 'Direct Vitest invocation bypasses npm pretest; the Windows supervisor build is separate.')
            [void](Invoke-Step 'Electron production build' $npm @('--ignore-scripts', 'run', 'build') 'electron-build.log' 'Runs typecheck and electron-vite while suppressing lifecycle prebuild/postbuild hooks.')
        }

        if ($runCi) {
            [void](Invoke-Step 'Standard npm test lifecycle' $npm @('test', '--', "--maxWorkers=$MaxWorkers") 'npm-test-ci.log' 'Runs pretest, including native Windows supervisor compilation.')
            [void](Invoke-Step 'Standard npm build lifecycle' $npm @('run', 'build') 'npm-build-ci.log' 'Runs prebuild, typecheck, Electron build and postbuild package verification.')
        }

        if ($RunWindowsSupervisor -and -not $runCi) {
            if ($env:OS -eq 'Windows_NT') {
                [void](Invoke-Step 'Windows process supervisor build' $npm @('run', 'build:windows-supervisor') 'windows-supervisor.log' 'Builds x64 and ARM64 supervisor/test-host native binaries.')
            }
            else {
                Add-Blocked 'Windows process supervisor build' 'npm run build:windows-supervisor' 'windows-supervisor.blocked.log' 'This native build only runs on Windows.'
            }
        }

        if ($RunShortsProductIntegration) {
            Write-RunnerTrace 'product_integration_requested=true; validating executable paths.'
            $requiredPaths = [ordered]@{
                VIDEO_TOOL_FFMPEG_PATH = $env:VIDEO_TOOL_FFMPEG_PATH
                FFMPEG_PATH = $env:FFMPEG_PATH
                FFPROBE_PATH = $env:FFPROBE_PATH
            }
            $missingPaths = New-Object 'System.Collections.Generic.List[string]'
            foreach ($entry in $requiredPaths.GetEnumerator()) {
                $candidate = [string]$entry.Value
                if ([string]::IsNullOrWhiteSpace($candidate)) {
                    [void]$missingPaths.Add("$($entry.Key) is empty")
                    continue
                }
                if (-not [IO.Path]::IsPathRooted($candidate)) {
                    [void]$missingPaths.Add("$($entry.Key) is not an absolute path")
                    continue
                }
                if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
                    [void]$missingPaths.Add("$($entry.Key) does not identify a file")
                }
            }
            if ($env:VIDEO_TOOL_FFMPEG_PATH -ne $env:FFMPEG_PATH) {
                [void]$missingPaths.Add('VIDEO_TOOL_FFMPEG_PATH and FFMPEG_PATH do not match')
            }
            $ready = $missingPaths.Count -eq 0
            Write-RunnerTrace "product_integration_paths_ready=$ready missing_count=$($missingPaths.Count)"

            if (-not $ready) {
                $reason = 'Configure absolute FFmpeg/FFprobe executable paths. ' + ($missingPaths -join '; ')
                Add-Blocked 'Shorts product service/media integration' 'node scripts/verify-shorts-product.mjs' 'shorts-product.blocked.log' $reason
                Write-RunnerTrace 'product_integration_blocked=true'
            }
            else {
                $oldTemp = $env:TEMP
                $oldTmp = $env:TMP
                $controlledTemp = Join-Path $runDir 'product-temp'
                Write-RunnerTrace 'creating controlled product integration temp directory.'
                New-Item -ItemType Directory -Path $controlledTemp -Force | Out-Null
                try {
                    $env:TEMP = $controlledTemp
                    $env:TMP = $controlledTemp
                    Write-Host ''
                    Write-Host 'Starting Shorts product service/media integration...'
                    Write-RunnerTrace 'launching scripts/verify-shorts-product.mjs.'
                    [void](Invoke-Step 'Shorts product service/media integration' $node @('scripts/verify-shorts-product.mjs') 'shorts-product-integration.log' 'Real local stores/service/export and FFmpeg with deterministic transcript/provider fixtures; no live ASR or model quality claim.')
                }
                finally {
                    $env:TEMP = $oldTemp
                    $env:TMP = $oldTmp
                    Write-RunnerTrace 'restored TEMP and TMP after product integration.'
                }
            }
        }
        elseif ($runShorts) {
            Add-Result 'Shorts product service/media integration' 'SKIPPED' 0 0 '' 'Opt-in; rerun with -RunShortsProductIntegration and configured FFmpeg/FFprobe paths.'
        }
    }
}
catch {
    $runnerError = $_
    $runnerErrorText = ($_ | Format-List * -Force | Out-String)
    try {
        $runnerErrorText | Set-Content -LiteralPath (Join-Path $runDir 'runner-orchestration.error.log') -Encoding UTF8
        Write-RunnerTrace ('orchestration_error=' + $runnerError.Exception.Message)
    }
    catch {
        Write-Host ('RUNNER_ERROR_LOG_WRITE_FAILED=' + $_.Exception.Message)
    }
    Write-Host ('RUNNER_ORCHESTRATION_ERROR=' + $runnerError.Exception.Message)
    Add-Result 'Runner orchestration' 'FAILED' 1 0 'runner-orchestration.error.log' $runnerError.Exception.Message
}
finally {
    Pop-Location
}

Write-RunnerTrace 'execution_phase_finished; generating summary.'
$reportGenerationError = $null
$finished = [DateTime]::UtcNow
$failed = 0
$blocked = 0
$overall = 'FAILED'
$summary = $null

try {
    Write-RunnerTrace 'report_step=count_failed_begin'
    $failed = @($stages | Where-Object { $_['status'] -eq 'FAILED' }).Count
    Write-RunnerTrace "report_step=count_failed_end value=$failed"

    Write-RunnerTrace 'report_step=count_blocked_begin'
    $blocked = @($stages | Where-Object { $_['status'] -eq 'BLOCKED' }).Count
    Write-RunnerTrace "report_step=count_blocked_end value=$blocked"

    $overall = if ($failed -gt 0) { 'FAILED' } elseif ($blocked -gt 0) { 'BLOCKED' } else { 'PASSED' }
    Write-RunnerTrace "report_step=overall_status_end value='$overall'"

    Write-RunnerTrace 'report_step=summary_object_begin'
    $summary = [ordered]@{
        schemaVersion = 1
        runId = $runId
        profile = $Profile
        status = $overall
        startedAtUtc = $started.ToString('o')
        finishedAtUtc = $finished.ToString('o')
        durationSeconds = [Math]::Round(($finished - $started).TotalSeconds, 2)
        repository = 'gimlen/OpenScene'
        repositoryRoot = $root
        branch = $branch
        head = $head
        environment = $environment
        preflight = $preflight
        stages = $stages.ToArray()
        artifactDirectory = $runDir
        notes = @(
            'Synthetic media checks validate the independent FFmpeg harness, not the application Shorts workflow.',
            'The Full profile bypasses npm pretest/prebuild/postbuild hooks; use the CI profile to exercise standard lifecycle scripts.',
            'Shorts product integration uses deterministic transcript/provider fixtures; it does not measure live Whisper or model quality.',
            'All screenshots, traces, media fixtures and logs belong under this run directory. The artifacts/validation tree is Git-ignored.'
        )
    }
    Write-RunnerTrace 'report_step=summary_object_end'

    Write-RunnerTrace 'report_step=json_convert_begin'
    $summaryJson = ConvertTo-Json -InputObject $summary -Depth 10
    Write-RunnerTrace "report_step=json_convert_end chars=$($summaryJson.Length)"

    Write-RunnerTrace 'report_step=json_write_begin'
    Set-Content -LiteralPath (Join-Path $runDir 'summary.json') -Value $summaryJson -Encoding UTF8
    Write-RunnerTrace 'summary_json_written=true'
}
catch {
    $reportGenerationError = $_
    $reportErrorText = ($_ | Format-List * -Force | Out-String)
    try {
        $reportErrorText | Set-Content -LiteralPath (Join-Path $runDir 'runner-report.error.log') -Encoding UTF8
        Write-RunnerTrace ('report_generation_error=' + $reportGenerationError.Exception.Message)
    }
    catch {
        Write-Host ('RUNNER_REPORT_ERROR_LOG_WRITE_FAILED=' + $_.Exception.Message)
    }

    Write-Host ('RUNNER_REPORT_GENERATION_ERROR=' + $reportGenerationError.Exception.Message)
    Add-Result 'JSON report generation' 'FAILED' 1 0 'runner-report.error.log' $reportGenerationError.Exception.Message
    $overall = 'FAILED'
    $finished = [DateTime]::UtcNow
    $summary = [ordered]@{
        schemaVersion = 1
        runId = $runId
        profile = $Profile
        status = 'FAILED'
        startedAtUtc = $started.ToString('o')
        finishedAtUtc = $finished.ToString('o')
        durationSeconds = [Math]::Round(($finished - $started).TotalSeconds, 2)
        repository = 'gimlen/OpenScene'
        repositoryRoot = $root
        branch = $branch
        head = $head
        environment = $environment
        preflight = $preflight
        stages = $stages.ToArray()
        artifactDirectory = $runDir
        reportGenerationError = $reportGenerationError.Exception.Message
        notes = @('The primary JSON report generation failed. See runner-report.error.log and runner-trace.log.')
    }
    try {
        $fallbackJson = ConvertTo-Json -InputObject $summary -Depth 10
        Set-Content -LiteralPath (Join-Path $runDir 'summary.json') -Value $fallbackJson -Encoding UTF8
        Write-RunnerTrace 'fallback_summary_json_written=true'
    }
    catch {
        Write-Host ('RUNNER_FALLBACK_JSON_WRITE_FAILED=' + $_.Exception.Message)
        try {
            $_ | Format-List * -Force | Out-String | Set-Content -LiteralPath (Join-Path $runDir 'runner-fallback-json.error.log') -Encoding UTF8
        }
        catch { Write-Host ('RUNNER_FALLBACK_ERROR_LOG_WRITE_FAILED=' + $_.Exception.Message) }
    }
}

$md = New-Object 'System.Collections.Generic.List[string]'
try {
    Write-RunnerTrace 'report_step=markdown_build_begin'
    [void]$md.Add('# OpenScene validation report')
    [void]$md.Add('')
    [void]$md.Add(('- Status: **{0}**' -f $overall))
    [void]$md.Add(('- Profile: {0}' -f $Profile))
    [void]$md.Add(('- Run ID: {0}' -f $runId))
    [void]$md.Add(('- Branch: {0}' -f $branch))
    [void]$md.Add(('- HEAD: {0}' -f $head))
    [void]$md.Add(('- Duration: {0}s' -f $summary.durationSeconds))
    [void]$md.Add('')
    [void]$md.Add('## Environment')
    [void]$md.Add('')
    [void]$md.Add(('- PowerShell: {0} ({1})' -f $environment.powershell, $environment.powershellEdition))
    [void]$md.Add(('- OS: {0}' -f $environment.operatingSystem))
    [void]$md.Add(('- Node: {0}' -f $environment.node))
    [void]$md.Add(('- npm: {0}' -f $environment.npm))
    [void]$md.Add(('- FFmpeg: {0}' -f $environment.ffmpegVersion))
    [void]$md.Add(('- FFprobe available: {0}' -f $environment.ffprobeAvailable))
    [void]$md.Add(('- ARM64 libcpmt.lib: {0}' -f $environment.arm64LibcpmtAvailable))
    [void]$md.Add('')
    [void]$md.Add('## Stages')
    [void]$md.Add('')
    [void]$md.Add('| Stage | Status | Exit | Duration | Log |')
    [void]$md.Add('|---|---:|---:|---:|---|')
    foreach ($stage in $stages) {
        $logLink = if ($stage['log']) { "[$($stage['log'])]($($stage['log']))" } else { '-' }
        [void]$md.Add("| $($stage['name']) | **$($stage['status'])** | $($stage['exitCode']) | $($stage['durationSeconds'])s | $logLink |")
    }
    [void]$md.Add('')
    [void]$md.Add('## Notes')
    [void]$md.Add('')
    foreach ($note in $summary.notes) { [void]$md.Add('- ' + $note) }
    foreach ($stage in $stages) { if ($stage['note']) { [void]$md.Add('- **' + $stage['name'] + ':** ' + $stage['note']) } }
    Set-Content -LiteralPath (Join-Path $runDir 'summary.md') -Value @($md) -Encoding UTF8
    Write-RunnerTrace 'summary_markdown_written=true'
}
catch {
    $markdownError = $_
    try {
        ($_ | Format-List * -Force | Out-String) | Set-Content -LiteralPath (Join-Path $runDir 'runner-markdown.error.log') -Encoding UTF8
        Write-RunnerTrace ('markdown_generation_error=' + $markdownError.Exception.Message)
    }
    catch { Write-Host ('RUNNER_MARKDOWN_ERROR_LOG_WRITE_FAILED=' + $_.Exception.Message) }
    Write-Host ('RUNNER_MARKDOWN_GENERATION_ERROR=' + $markdownError.Exception.Message)
    Add-Result 'Markdown report generation' 'FAILED' 1 0 'runner-markdown.error.log' $markdownError.Exception.Message
    $overall = 'FAILED'
    $summary.status = 'FAILED'
    $summary.stages = $stages.ToArray()
    try {
        ConvertTo-Json -InputObject $summary -Depth 10 | Set-Content -LiteralPath (Join-Path $runDir 'summary.json') -Encoding UTF8
    }
    catch { Write-Host ('RUNNER_STATUS_JSON_REFRESH_FAILED=' + $_.Exception.Message) }
}

$archive = Join-Path $runDir 'validation-evidence.zip'
try {
    $items = @(Get-ChildItem -LiteralPath $runDir -Force | Where-Object { $_.Name -ne 'validation-evidence.zip' })
    if ($items.Count -gt 0) { Compress-Archive -LiteralPath $items.FullName -DestinationPath $archive -CompressionLevel Optimal -Force }
}
catch {
    $archiveError = $_
    try {
        ($_ | Format-List * -Force | Out-String) | Set-Content -LiteralPath (Join-Path $runDir 'runner-archive.error.log') -Encoding UTF8
        Write-RunnerTrace ('archive_generation_error=' + $archiveError.Exception.Message)
    }
    catch { Write-Host ('RUNNER_ARCHIVE_ERROR_LOG_WRITE_FAILED=' + $_.Exception.Message) }
    Add-Result 'Evidence archive' 'FAILED' 1 0 'runner-archive.error.log' $archiveError.Exception.Message
    $overall = 'FAILED'
    $summary.status = $overall
    $summary.stages = $stages.ToArray()
    try {
        ConvertTo-Json -InputObject $summary -Depth 10 | Set-Content -LiteralPath (Join-Path $runDir 'summary.json') -Encoding UTF8
    }
    catch { Write-Host ('RUNNER_ARCHIVE_STATUS_JSON_REFRESH_FAILED=' + $_.Exception.Message) }
}

Write-Host ''
Write-Host ('OPENSCENE_VALIDATION_STATUS=' + $overall)
Write-Host ('OPENSCENE_VALIDATION_REPORT=' + (Join-Path $runDir 'summary.md'))
if (Test-Path -LiteralPath $archive) { Write-Host ('OPENSCENE_VALIDATION_ARCHIVE=' + $archive) }
Write-Host ('Passed: ' + @($stages | Where-Object { $_['status'] -eq 'PASSED' }).Count)
Write-Host ('Failed: ' + @($stages | Where-Object { $_['status'] -eq 'FAILED' }).Count)
Write-Host ('Blocked: ' + @($stages | Where-Object { $_['status'] -eq 'BLOCKED' }).Count)
Write-Host ('Skipped: ' + @($stages | Where-Object { $_['status'] -eq 'SKIPPED' }).Count)

Write-RunnerTrace "runner_finished overall='$overall'"
if ($overall -eq 'FAILED') { exit 1 }
if ($overall -eq 'BLOCKED') { exit 2 }
exit 0
