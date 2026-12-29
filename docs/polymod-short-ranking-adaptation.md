# PolyMod → OpenScene: Shorts ranking adaptation

## Scope and pinned source

This change adapts the structural reranking concept from `gimlen/PolyMod` at
`bc0f1380447c2ac1771556841fe3324743f61281`, principally
`docs/SEMANTIC_RANKER_V0.md` and
`polymod/semantic_ranker/application/structural.py`.

OpenScene already owns the relevant Shorts workflow:
local whisper.cpp transcription, evidence-ID proposals from the selected model,
source-boundary validation, duplicate/overlap rejection, explicit review,
approved materialization into separate projects, and normal timeline editing.
This change extends that flow; it does not add a second pipeline or a new
project/workspace.

## Adapted in this slice

- The configured model's proposal order is retained as the initial ranking
  (`modelRank`). The existing local Ollama model route remains supported; this
  reranker itself performs no provider request.
- A deterministic structural pass inspects the transcript text between each
  already validated pair of evidence boundaries.
- It records three separate signals: possible opening/ending boundary weakness,
  possible closing call-to-action, and a weak text-completeness proxy.
- Candidates are reordered by those signals, with the original model order as
  the final tie-breaker. CTA penalty is considered first, then boundary quality,
  then the completeness proxy.
- Structural flags are advisory only: they never reject a candidate on their own.
  The existing requested-count limit is applied as top-K after structural ranking
  and temporal de-duplication. No timestamp is generated or moved, and exact
  source evidence IDs/ranges remain unchanged.
- Ranking metadata is optional on the shared candidate type so saved jobs created
  before this change remain readable.

The rules recognize common English and Russian continuation and CTA phrases.
They are lightweight heuristics, not a trained quality, relevance, or virality
model. They must be evaluated against representative Russian and English
transcripts before expanding the phrase lists or changing their priority.

## Intentionally not ported yet

### Multilingual-E5 embeddings

PolyMod's E5 stage uses supplied ONNX and tokenizer files; its current adapter
selects `CPUExecutionProvider` and does not download the model. OpenScene does
not currently declare an equivalent tokenizer/ONNX runtime or a managed local
embedding-model contract. This slice therefore does not add a native runtime,
download model files, bundle weights, or claim to reproduce E5 semantic scores.
A later E5/Ollama-embedding adapter needs a separate cross-platform packaging
and model-availability decision, with local-only fallback behavior.

### CandidateWindow generation

OpenScene currently gives the selected model existing transcript cue IDs and
derives candidate times from the cited first/last cues. This already protects
timestamp ownership and avoids model-generated timecodes. Replacing it with
PolyMod's word-level overlapping CandidateWindow generator needs a deliberate
contract for cue granularity, window geometry, speech gaps, and timestamp
provenance; it is not silently introduced here.

### Other PolyMod stages

Audio scoring, VLM review, text adaptation, boundary repair, TTS, and rendering
are outside this slice. OpenScene's existing editor, project storage, timeline
compiler, and export service remain the owners of materialization and output.

## Verification boundary

Unit tests cover ordering, RU/EN CTA detection, advisory flags, and unchanged
source ranges. The ranking layer is deterministic and does not call the network.
A local Ollama HTTP fixture in the existing candidate-selection suite verifies
the configured local provider path; it does not measure live model quality.
No live media, native packaging, macOS/Linux runtime, or real transcript quality
claim follows from synthetic fixtures or a TypeScript check alone.
