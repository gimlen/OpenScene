import { describe, expect, it, vi } from 'vitest';
import { createServer } from 'node:http';
import { createAgentChatModel, AgentChatModelConfigurationError } from '../src/main/agentChatModel';
import type { AgentChatModelHandle } from '../src/main/agentChatGraph';
import { AIMessage } from '@langchain/core/messages';
import { selectShortsCandidates, type ShortsSelectionInput } from '../src/shared/shortsCandidateSelection';
import { scoreShortsCandidateStructure } from '../src/shared/shortsCandidateRanking';
import { createShortsCandidateProvider } from '../src/main/shortsCandidateProvider';

// Fixed source fixture: setup/conclusion, repeated passage, and an independent scene.
const fixture: ShortsSelectionInput = {
  sourceAssetId: 'source', sourceDurationMs: 90000,
  transcript: [
    { id: 'setup', startMs: 0, endMs: 10000, text: 'Why does bread rise?' },
    { id: 'answer', startMs: 10000, endMs: 20000, text: 'Yeast produces gas, expanding the dough.' },
    { id: 'repeat-setup', startMs: 30000, endMs: 40000, text: 'Why does bread rise?' },
    { id: 'repeat-answer', startMs: 40000, endMs: 50000, text: 'Yeast produces gas, expanding the dough.' }
  ], sceneClues: [{ id: 'scene', startMs: 60000, endMs: 80000, description: 'A complete before/after baking demonstration.' }]
};
function proposal(first = 'setup', last = 'answer') {
  return { firstEvidenceId: first, lastEvidenceId: last, reason: 'Question followed by the explanation of yeast producing gas.',
    evidenceIds: first === last ? [first] : [first, last], context: { completeThought: true, notes: 'Includes question and answer.' } };
}
const signal = () => new AbortController().signal;
describe('evidence-grounded shorts selection', () => {
  it('derives exact source ranges, keeps context and suppresses repeated passages', async () => {
    const original = JSON.stringify(fixture);
    const result = await selectShortsCandidates(fixture, async () => ({ candidates: [proposal(), proposal('repeat-setup', 'repeat-answer'), proposal('scene', 'scene')] }), signal());
    expect(result.status).toBe('insufficient-evidence');
    expect(result.candidates.map(c => [c.startMs, c.endMs])).toEqual([[0, 20000], [60000, 80000]]);
    expect(JSON.stringify(fixture)).toBe(original);
  });
  it('does not call provider for absent evidence or fill missing candidates', async () => {
    const provider = vi.fn();
    expect((await selectShortsCandidates({ ...fixture, transcript: [], sceneClues: [] }, provider, signal())).candidates).toEqual([]);
    expect(provider).not.toHaveBeenCalled();
    expect((await selectShortsCandidates(fixture, async () => ({ candidates: [] }), signal())).status).toBe('insufficient-evidence');
  });
  it('accepts a requested single complete candidate and omits incomplete thoughts', async () => {
    expect((await selectShortsCandidates({ ...fixture, requestedCount: 1 }, async () => ({ candidates: [proposal()] }), signal())).status).toBe('completed');
    expect((await selectShortsCandidates(fixture, async () => ({ candidates: [{ ...proposal(), context: { completeThought: false, notes: 'Needs setup' } }] }), signal())).candidates).toEqual([]);
  });
  it.each([NaN, Infinity, -1, 0.5, 90001])('rejects invalid source evidence end %s before provider invocation', async endMs => {
    const provider = vi.fn();
    await expect(selectShortsCandidates({ ...fixture, transcript: [{ ...fixture.transcript[0]!, endMs }] }, provider, signal())).rejects.toThrow();
    expect(provider).not.toHaveBeenCalled();
  });
  it.each([
    { candidates: [{ ...proposal(), startMs: 999 }] },
    { candidates: [proposal('missing', 'answer')] },
    { candidates: [proposal('answer', 'setup')] },
    { candidates: [{ ...proposal(), evidenceIds: ['setup', 'answer', 'scene'] }] },
    { candidates: [{ ...proposal(), context: {} }] },
    { candidates: [{ ...proposal(), reason: '' }] },
    { candidates: 'invalid' }, null
  ])('rejects malformed or invented provider evidence', async response => {
    await expect(selectShortsCandidates(fixture, async () => response, signal())).rejects.toThrow();
  });
  it('rejects duplicate evidence IDs and unordered cues', async () => {
    await expect(selectShortsCandidates({ ...fixture, sceneClues: [{ ...fixture.sceneClues[0]!, id: 'setup' }] }, vi.fn(), signal())).rejects.toThrow();
    await expect(selectShortsCandidates({ ...fixture, transcript: [...fixture.transcript].reverse() }, vi.fn(), signal())).rejects.toThrow();
  });
  it('suppresses overlap above half the shorter range', async () => {
    const result = await selectShortsCandidates({ ...fixture, minDurationMs: 1000 }, async () => ({ candidates: [proposal(), proposal('answer', 'answer')] }), signal());
    expect(result.candidates).toHaveLength(1);
  });
  it('propagates provider failure', async () => {
    await expect(selectShortsCandidates(fixture, async () => { throw new Error('provider offline'); }, signal())).rejects.toThrow('provider offline');
  });
  it('rejects cancellation before invocation', async () => {
    const controller = new AbortController(); controller.abort(); const provider = vi.fn();
    await expect(selectShortsCandidates(fixture, provider, controller.signal)).rejects.toMatchObject({ name: 'AbortError' });
    expect(provider).not.toHaveBeenCalled();
  });
  it('cancels an uncooperative provider and ignores its late result', async () => {
    const controller = new AbortController(); let resolve!: (value: unknown) => void;
    const pending = selectShortsCandidates(fixture, () => new Promise(r => { resolve = r; }), controller.signal);
    await Promise.resolve(); controller.abort();
    await expect(pending).rejects.toMatchObject({ name: 'AbortError' });
    resolve({ candidates: [proposal()] });
  });
  it('adapter invokes configured model with signal and parses real wire-shaped content', async () => {
    const invoke = vi.fn<AgentChatModelHandle["invoke"]>(async () => new AIMessage(JSON.stringify({ candidates: [proposal()] })));
    const currentSignal = signal();
    const result = await selectShortsCandidates(fixture, createShortsCandidateProvider({ invoke }), currentSignal);
    expect(result.candidates[0]?.startMs).toBe(0);
    expect(invoke.mock.calls[0]?.[1]?.signal).toBeInstanceOf(AbortSignal);
    expect(invoke.mock.calls[0]?.[1]?.signal?.aborted).toBe(false);
  });
  it('adapter rejects invalid JSON', async () => {
    const provider = createShortsCandidateProvider({ invoke: async () => new AIMessage('```json {} ```') });
    await expect(provider(fixture, signal())).rejects.toThrow('invalid JSON');
  });
  it('supports text blocks returned by configured provider clients', async () => {
    const provider = createShortsCandidateProvider({ invoke: async () => new AIMessage({ content: [{ type: 'text', text: JSON.stringify({ candidates: [] }) }] }) });
    expect(await provider(fixture, signal())).toEqual({ candidates: [] });
  });
  it('executes the existing Ollama client through local HTTP without binding tools or calling a paid model', async () => {
    let requestBody: Record<string, unknown> = {};
    const server = createServer(async (request, response) => {
      const chunks: Buffer[] = [];
      for await (const chunk of request) chunks.push(Buffer.from(chunk));
      requestBody = JSON.parse(Buffer.concat(chunks).toString()) as Record<string, unknown>;
      response.writeHead(200, { 'Content-Type': 'application/x-ndjson' });
      response.end(JSON.stringify({ model: 'fixture-model', created_at: new Date(0).toISOString(), message: { role: 'assistant', content: JSON.stringify({ candidates: [proposal()] }) }, done: true, prompt_eval_count: 1, eval_count: 1 }) + '\n');
    });
    await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve));
    try {
      const address = server.address();
      if (!address || typeof address === 'string') throw new Error('Missing local fixture address');
      const model = createAgentChatModel([])({ modelId: 'local_ollama/fixture-model', ollamaBaseUrl: `http://127.0.0.1:${address.port}`, openAiAuthMode: undefined, reasoningEffort: undefined });
      const result = await selectShortsCandidates(fixture, createShortsCandidateProvider(model), signal());
      expect(result.candidates[0]?.endMs).toBe(20000);
      expect(requestBody.tools).toBeUndefined();
      expect(requestBody.model).toBe('fixture-model');
      expect(requestBody.messages).toHaveLength(2);
    } finally { server.closeAllConnections(); await new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve())); }
  });
  it('classifies missing configured credentials as configuration errors', async () => {
    const model = createAgentChatModel([])({ modelId: 'openai/gpt-5', openAiAuthMode: undefined, ollamaBaseUrl: undefined, reasoningEffort: undefined });
    await expect(model.invoke([])).rejects.toBeInstanceOf(AgentChatModelConfigurationError);
  });
  it.each(['cancel', 'timeout', 'body-stall'] as const)('actually closes a stalled Ollama transport on %s', async mode => {
    let accepted!: () => void, closed!: () => void;
    const received = new Promise<void>(resolve => { accepted = resolve; });
    const disconnected = new Promise<void>(resolve => { closed = resolve; });
    const sockets = new Set<import('node:net').Socket>();
    const socketClosures: Promise<void>[] = [];
    const server = createServer(async (request, response) => {
      for await (const _chunk of request) { /* Consume body; deliberately never provide response content. */ }
      response.once('close', closed);
      if (mode === 'body-stall') { response.writeHead(200, { 'Content-Type': 'application/x-ndjson' }); response.flushHeaders(); }
      accepted();
    });
    server.on('connection', socket => {
      sockets.add(socket);
      socketClosures.push(new Promise<void>(resolve => socket.once('close', () => { sockets.delete(socket); resolve(); })));
    });
    await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve));
    try {
      const address = server.address();
      if (!address || typeof address === 'string') throw new Error('Missing fixture port');
      const model = createAgentChatModel([])({ modelId: 'local_ollama/fixture-model', ollamaBaseUrl: `http://127.0.0.1:${address.port}`, openAiAuthMode: undefined, reasoningEffort: undefined });
      const controller = new AbortController();
      const provider = createShortsCandidateProvider(model, { timeoutMs: mode === 'timeout' ? 100 : 2000 });
      // Await the actual provider promise, not selection's cancellation race.
      const work = provider(fixture, controller.signal);
      const rejected = expect(work).rejects.toThrow();
      await received;
      const started = Date.now();
      if (mode !== 'timeout') controller.abort();
      await rejected;
      await disconnected;
      expect(Date.now() - started).toBeLessThan(1500);
      // Closing the server must complete without force-destroying active requests.
      await new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve()));
      await Promise.all(socketClosures);
      expect(sockets.size).toBe(0);
    } finally { server.closeAllConnections(); server.close(); }
  }, 5000);

  it('locally reranks model proposals with structural signals without changing source ranges', async () => {
    const input: ShortsSelectionInput = {
      sourceAssetId: 'ranking-source',
      sourceDurationMs: 90000,
      requestedCount: 2,
      minDurationMs: 10000,
      maxDurationMs: 60000,
      transcript: [
        { id: 'cta-first', startMs: 0, endMs: 7000, text: 'This is the final result from the process.' },
        { id: 'cta-last', startMs: 7000, endMs: 15000, text: 'Thanks for watching. Please subscribe to the channel.' },
        { id: 'good-first', startMs: 30000, endMs: 37000, text: 'The key point is that the setup matters before the final step.' },
        { id: 'good-last', startMs: 37000, endMs: 45000, text: 'That is why this method works, even when the first attempt fails.' },
        { id: 'middle-first', startMs: 60000, endMs: 67000, text: 'A short but complete explanation is contained in this section.' },
        { id: 'middle-last', startMs: 67000, endMs: 75000, text: 'It ends with a useful result.' }
      ],
      sceneClues: []
    };
    const result = await selectShortsCandidates(input, async () => ({
      candidates: [proposal('cta-first', 'cta-last'), proposal('good-first', 'good-last'), proposal('middle-first', 'middle-last')]
    }), signal());

    expect(result.candidates.map(candidate => [candidate.startMs, candidate.endMs])).toEqual([
      [30000, 45000], [60000, 75000]
    ]);
    expect(result.candidates.map(candidate => candidate.ranking?.modelRank)).toEqual([2, 3]);
    expect(result.candidates.map(candidate => candidate.ranking?.rank)).toEqual([1, 2]);
    expect(result.candidates.every(candidate => !candidate.ranking?.structure.flags.includes('possible-outro'))).toBe(true);
    expect(input.transcript.map(cue => [cue.startMs, cue.endMs])).toEqual([
      [0, 7000], [7000, 15000], [30000, 37000], [37000, 45000], [60000, 67000], [67000, 75000]
    ]);
  });
  it('recognizes Russian closing calls to action and avoids penalizing capitalized sentence starts', () => {
    const russian = scoreShortsCandidateStructure('Пишите в комментариях. Спасибо за просмотр. Подпишитесь на канал.');
    expect(russian.outroPenalty).toBeLessThan(0);
    expect(russian.flags).toContain('possible-outro');
    expect(scoreShortsCandidateStructure('Подписаться стоит каждому.').outroPenalty).toBeLessThan(0);

    const plainSentence = scoreShortsCandidateStructure('The result matters because this process is complete');
    const punctuatedSentence = scoreShortsCandidateStructure('The result matters because this process is complete.');
    expect(punctuatedSentence.completenessScore).toBeGreaterThan(plainSentence.completenessScore);

    const continuation = scoreShortsCandidateStructure('это произошло потому что');
    expect(continuation.boundaryScore).toBeLessThan(0);
    expect(continuation.flags).toContain('possible-open-boundary');

    const sentenceStart = scoreShortsCandidateStructure('But the result is clear.');
    expect(sentenceStart.boundaryScore).toBeGreaterThan(0);
    expect(sentenceStart.flags).not.toContain('possible-open-boundary');
  });
  it('respects configurable short fixtures without expanding into invented source time', async () => {
    const input = { ...fixture, minDurationMs: 500, maxDurationMs: 1000, transcript: [{ id: 'tiny', startMs: 250, endMs: 1000, text: 'A complete short thought.' }] };
    const result = await selectShortsCandidates(input, async () => ({ candidates: [proposal('tiny', 'tiny')] }), signal());
    expect(result.candidates.map(c => [c.startMs, c.endMs])).toEqual([[250, 1000]]);
  });
});
