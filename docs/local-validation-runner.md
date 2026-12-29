# Local validation runner

The repository already has focused test suites, a synthetic FFmpeg media harness, an opt-in Shorts product integration, and cross-platform GitHub Actions. This PowerShell entry point composes those checks; it does not replace them or claim that a harness-only pass proves live model quality.

Run from the repository root in PowerShell 7 or Windows PowerShell 5.1:

    .\scripts\testing\Invoke-OpenSceneValidation.ps1 -Profile Shorts

Every run receives a fresh directory under:

    artifacts\validation\<UTC timestamp>-<short Git SHA>\

The directory contains the preflight snapshot, one log per stage, a JSON report, a Markdown report, media fixtures when generated, and a ZIP of the run. The whole artifacts/validation folder is ignored by Git. It is safe to remove an individual run directory after its evidence is no longer needed.

## Profiles

| Profile | Checks |
| --- | --- |
| Preflight | Git SHA/branch/working tree, submodule pins/status, Node/npm, installed dependencies, FFmpeg/FFprobe, Visual Studio and ARM64 libcpmt.lib availability. No tests are run. |
| Shorts | TypeScript, the focused Shorts service/review/agent suites, and the existing synthetic FFmpeg media smoke harness. |
| Full | TypeScript, all Vitest tests, and Electron production build. Direct Vitest bypasses the native pretest hook; --ignore-scripts suppresses the build lifecycle hooks. |
| All | Shorts plus Full. |
| CI | Standard npm test and npm run build, including native supervisor pretest/prebuild and package-verification postbuild hooks. |

Optional switches:

- InstallDependencies runs npm ci only when root dependencies are missing.
- RunWindowsSupervisor explicitly runs npm run build:windows-supervisor outside the CI profile.
- RunShortsProductIntegration invokes the existing real service/media acceptance runner. It requires matching absolute VIDEO_TOOL_FFMPEG_PATH and FFMPEG_PATH, plus absolute FFPROBE_PATH, pointing to a suitable drawtext/libx264/AAC FFmpeg build. It uses deterministic transcript/provider fixtures; it does not call Whisper or a live model.
- MaxWorkers controls the full Vitest worker count.
- ArtifactRoot changes the artifact destination. The cleanup helper only manages the default artifacts/validation location.

Examples:

    .\scripts\testing\Invoke-OpenSceneValidation.ps1 -Profile Preflight
    .\scripts\testing\Invoke-OpenSceneValidation.ps1 -Profile Shorts -InstallDependencies
    .\scripts\testing\Invoke-OpenSceneValidation.ps1 -Profile Full -MaxWorkers 2
    .\scripts\testing\Invoke-OpenSceneValidation.ps1 -Profile CI -RunWindowsSupervisor

The runner returns exit code 0 for a pass, 1 for a failed check, and 2 when a required preflight/runtime condition is blocked. BLOCKED is not counted as a pass. A report records the full HEAD SHA and whether tracked local changes existed. A run with a dirty working tree is useful diagnostically but is not clean-commit acceptance evidence.

## Artifact cleanup

Preview which run folders are older than 14 days while keeping the newest 10:

    .\scripts\testing\Remove-OpenSceneValidationArtifacts.ps1

Delete only those eligible old run folders:

    .\scripts\testing\Remove-OpenSceneValidationArtifacts.ps1 -Delete

Override retention explicitly:

    .\scripts\testing\Remove-OpenSceneValidationArtifacts.ps1 -OlderThanDays 30 -KeepLast 5 -Delete

Cleanup never leaves artifacts/validation, never follows a run outside that directory, and does not delete recent runs by default.

## Evidence boundaries

- Shorts synthetic media smoke verifies the independent FFmpeg fixture harness. It does not execute ShortsService, validate real candidate selection, or assess editing quality.
- The focused Vitest group verifies the product service and review contracts with deterministic fixtures. It does not establish speech-recognition accuracy or live model ranking quality.
- RunShortsProductIntegration verifies local stores, ShortsService, export orchestration and measured media using deterministic transcripts/provider responses. It is not a real ASR/model test.
- Full deliberately skips Windows supervisor compilation and package-verification postbuild. Use CI or the explicit supervisor switch for those gates.
- The runner does not yet automate a full interactive desktop screenshot journey. UI interaction/screenshot smoke is a separate next slice; do not treat legacy CUA harness files as current product coverage without revalidating their runtime assumptions.
- Logs intentionally avoid dumping the process environment or credentials. Review an evidence ZIP before sharing it; do not add private source media, tokens, or provider payloads.

## Runner diagnostics

Each run also writes `runner-trace.log` with stage-dispatch, product-integration path-validation, temp-directory, and report-finalization markers. Stage logs are created before their process starts and include the executable, arguments, exit code, and timestamps. Unexpected orchestration exceptions are captured in `runner-orchestration.error.log` and recorded as a failed stage before report generation. The runner reports missing FFmpeg environment variables by name and reason without echoing their values.

When a run stops unexpectedly, inspect `runner-trace.log`, `runner-orchestration.error.log`, and the last stage log before retrying. Do not delete the run directory until its diagnostics have been reviewed.

Report finalization is guarded separately from test execution. The runner records checkpoints for stage counting, summary construction, JSON serialization, JSON/Markdown writes, and archive creation. A report-generation failure writes a dedicated `runner-report.error.log` or `runner-markdown.error.log`, adds a failed report stage, and attempts a minimal fallback JSON summary. Archive failures are recorded in `runner-archive.error.log` and reflected in the overall status. PowerShell 5.1 compatibility is kept in mind by passing the summary explicitly via `ConvertTo-Json -InputObject`.
