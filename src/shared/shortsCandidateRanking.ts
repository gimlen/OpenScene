/**
 * Local, deterministic structural reranking for evidence-grounded Shorts candidates.
 *
 * The configured model's response order remains the semantic preference signal.
 * This module only adjusts that order using cheap transcript structure checks;
 * it never creates candidates, changes source times, or removes a candidate.
 */
export type ShortsStructuralFlag =
  | 'possible-open-boundary'
  | 'possible-outro'
  | 'weak-text-completeness';

export type ShortsCandidateStructure = {
  /** Heuristic boundary signal in [-1, 1]. */
  readonly boundaryScore: number;
  /** Heuristic CTA/outro penalty in [-1, 0]. */
  readonly outroPenalty: number;
  /** Language-neutral text completeness proxy in [-1, 1]. */
  readonly completenessScore: number;
  readonly flags: readonly ShortsStructuralFlag[];
};

export type ShortsCandidateRanking = {
  /** One-based order returned by the configured model, before local reranking. */
  readonly modelRank: number;
  /** One-based order after local structural reranking. */
  readonly rank: number;
  readonly structure: ShortsCandidateStructure;
};

const TOKEN_PATTERN = /[\p{L}\p{N}]+(?:['’][\p{L}\p{N}]+)*/gu;

const CONTINUATION_STARTS = new Set([
  'and', 'also', 'but', 'because', 'so', 'then', 'that', 'this', 'it', 'worth',
  'а', 'и', 'но', 'потому', 'что', 'если', 'когда', 'чтобы', 'хотя', 'который', 'которая', 'которые'
]);

const CONTINUATION_ENDS = new Set([
  'and', 'or', 'but', 'because', 'to', 'with', 'for', 'of', 'in', 'on', 'from', 'as', 'if', 'when',
  'и', 'а', 'но', 'потому', 'что', 'с', 'со', 'на', 'из', 'для', 'к', 'от', 'если', 'когда', 'чтобы'
]);

const EXPLICIT_CTA_PHRASES = [
  'like and subscribe',
  'make sure you are subscribed',
  'make sure youre subscribed',
  'thanks for watching',
  'thank you for watching',
  'see you in the next',
  'hit the bell',
  'comment below',
  'put them down in the comments',
  'let me know in the comments',
  'leave a comment',
  'tell me in the comments',
  'check out my other',
  'make sure to subscribe',
  'subscribe for more',
  'ставьте лайк',
  'поставьте лайк',
  'не забудьте подписаться',
  'подпишитесь на канал',
  'подписывайтесь на канал',
  'спасибо за просмотр',
  'увидимся в следующем',
  'пишите в комментариях',
  'напишите в комментариях',
  'оставьте комментарий',
  'нажмите на колокольчик',
  'жмите на колокольчик',
  'поставьте колокольчик',
  'всем пока'
] as const;

function clamp(value: number, min: number, max: number): number {
  return Math.max(min, Math.min(max, value));
}

function tokensOf(value: string): string[] {
  return value.normalize('NFKC').match(TOKEN_PATTERN) ?? [];
}

function hasTerminalPunctuation(value: string): boolean {
  return /[.!?…][\s"'»”’)]*$/u.test(value.trim());
}

function phraseMatches(words: readonly string[], phrase: string): boolean {
  const haystack = ` ${words.join(' ')} `;
  const needle = ` ${tokensOf(phrase).map(word => word.toLowerCase()).join(' ')} `;
  return needle.length > 2 && haystack.includes(needle);
}

/** Scores only transcript shape; these are review signals, not measured quality or virality. */
export function scoreShortsCandidateStructure(text: string): ShortsCandidateStructure {
  const rawWords = tokensOf(text);
  const words = rawWords.map(word => word.toLowerCase());
  const terminal = hasTerminalPunctuation(text);

  let boundaryScore = 0;
  const firstRaw = rawWords[0] ?? '';
  const first = words[0] ?? '';
  const last = words.at(-1) ?? '';

  // A lowercase connector is a stronger continuation cue than a capitalized sentence start.
  if (firstRaw.length > 0 && firstRaw === first && CONTINUATION_STARTS.has(first)) boundaryScore -= 0.5;
  if (CONTINUATION_ENDS.has(last)) boundaryScore -= 0.4;
  if (terminal) boundaryScore += 0.25;
  boundaryScore = clamp(boundaryScore, -1, 1);

  const normalizedText = words.join(' ');
  const explicitCtaMatches = EXPLICIT_CTA_PHRASES.filter(phrase => phraseMatches(words, phrase)).length;
  let outroPenalty = 0;
  if (explicitCtaMatches > 0) {
    outroPenalty = -Math.min(1, 0.7 + 0.1 * (explicitCtaMatches - 1));
  } else {
    const subscriptionIndex = words.findIndex(word =>
      word === 'subscribe' || word === 'subscribed' || word.startsWith('subscrib') ||
      word.startsWith('подпиш') || word.startsWith('подписыва')
    );
    if (subscriptionIndex >= 0) {
      outroPenalty = subscriptionIndex / Math.max(1, words.length) >= 0.55 ? -0.45 : -0.2;
    }
  }

  let completenessScore = 0;
  if (words.length < 5) completenessScore -= 0.35;
  else if (words.length >= 20) completenessScore += 0.35;
  else if (words.length >= 10) completenessScore += 0.2;
  else completenessScore += 0.05;
  completenessScore += terminal ? 0.2 : -0.15;
  if ((normalizedText.match(/[.!?…]/gu) ?? []).length >= 2) completenessScore += 0.1;
  completenessScore = clamp(completenessScore, -1, 1);

  const flags: ShortsStructuralFlag[] = [];
  if (boundaryScore < 0) flags.push('possible-open-boundary');
  if (outroPenalty < 0) flags.push('possible-outro');
  if (completenessScore < 0) flags.push('weak-text-completeness');

  return { boundaryScore, outroPenalty, completenessScore, flags };
}

type CandidateText<T extends object> = {
  readonly candidate: T;
  readonly text: string;
};

/**
 * Keeps the model's order as the final tie-breaker. CTA detection has priority,
 * followed by boundary completeness and the weak text-completeness proxy.
 * No weighted total is used, so PolyMod's domain-specific weights are not
 * treated as universal constants.
 */
export function rankShortsCandidates<T extends object>(
  input: readonly CandidateText<T>[]
): readonly (T & { readonly ranking: ShortsCandidateRanking })[] {
  const scored = input.map((item, index) => ({
    candidate: item.candidate,
    modelRank: index + 1,
    structure: scoreShortsCandidateStructure(item.text)
  }));

  scored.sort((left, right) =>
    right.structure.outroPenalty - left.structure.outroPenalty ||
    right.structure.boundaryScore - left.structure.boundaryScore ||
    right.structure.completenessScore - left.structure.completenessScore ||
    left.modelRank - right.modelRank
  );

  return scored.map(({ candidate, modelRank, structure }, index) => ({
    ...candidate,
    ranking: { modelRank, rank: index + 1, structure }
  }));
}
