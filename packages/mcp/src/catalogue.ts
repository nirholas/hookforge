import {createRequire} from "node:module";

const require = createRequire(import.meta.url);

/** The generated catalogue index, loaded through `require` so the JSON ships with the package on every Node version. */
export const registry = require("@hookforge/registry/index.json") as {
  count: number;
  homepage: string;
  hooks: CatalogueEntry[];
};

export const chains = (require("@hookforge/registry/chains.json") as {chains: ChainRecord[]}).chains;

export interface ChainRecord {
  slug: string;
  chainId: number;
  poolManager: string;
}

export interface CatalogueEntry {
  slug: string;
  name: string;
  family: string;
  summary: string;
  tags: string[];
  docs: string;
  manifest: string;
  deployments: {chain: string; chainId: number; address: string}[];
}

export interface Manifest extends CatalogueEntry {
  contract: string;
  version: string;
  description: string;
  priorArt: string;
  limitation: string;
  recommendedChains: string[];
  source: string;
  permissions: Record<string, boolean> | null;
  properties: Record<string, unknown>;
  configure: {signature: string; fields: {name: string; type: string}[]} | null;
  errors: {signature: string; notice: string}[];
  abi: unknown[];
}

/** Loads one hook's full manifest, or `null` when the slug is unknown. */
export function loadManifest(slug: string): Manifest | null {
  try {
    return require(`@hookforge/registry/hooks/${slug}.json`) as Manifest;
  } catch {
    return null;
  }
}

/** The fourteen v4 permission bits, least significant first, in the order the protocol packs them into an address. */
const FLAG_BITS = [
  "afterRemoveLiquidityReturnsDelta",
  "afterAddLiquidityReturnsDelta",
  "afterSwapReturnsDelta",
  "beforeSwapReturnsDelta",
  "afterDonate",
  "beforeDonate",
  "afterSwap",
  "beforeSwap",
  "afterRemoveLiquidity",
  "beforeRemoveLiquidity",
  "afterAddLiquidity",
  "beforeAddLiquidity",
  "afterInitialize",
  "beforeInitialize",
] as const;

/**
 * Decodes which callbacks Uniswap v4 will invoke on a hook, from the hook's address alone.
 *
 * No network access and no source verification needed: the protocol masks the low fourteen bits of the address to
 * decide what to call, so this is authoritative for any hook anywhere.
 */
export function permissionsFromAddress(address: string): Record<string, boolean> {
  const low = BigInt(address) & 0x3fffn;
  const permissions: Record<string, boolean> = {};
  for (const [index, name] of FLAG_BITS.entries()) permissions[name] = ((low >> BigInt(index)) & 1n) === 1n;
  return permissions;
}

/** Filler words that appear in nearly every summary and so say nothing about what a hook does. */
const STOPWORDS = new Set([
  "the", "and", "for", "with", "from", "that", "this", "into", "how", "can", "not", "are", "was", "has", "have",
  "its", "any", "all", "but", "who", "why", "what", "when", "where", "which", "while", "will", "would", "should",
  "our", "your", "their", "than", "then", "them", "they", "you", "does", "make",
]);

/**
 * Reduces a query word to a stem by dropping a common English ending, so "snipers" finds a hook tagged "anti-snipe".
 * The stem is matched as a substring of the catalogue text, which is why a trailing "e"
 * is dropped too ("snipe" and "sniping" share "snip"). Stems never shrink below four characters.
 */
function stemOf(word: string): string {
  let stem = word;
  for (const ending of ["ers", "ing", "ies", "er", "ed", "es", "s"]) {
    if (stem.endsWith(ending) && stem.length - ending.length >= 4) {
      stem = stem.slice(0, -ending.length);
      break;
    }
  }
  return stem.length > 3 && stem.endsWith("e") ? stem.slice(0, -1) : stem;
}

/**
 * Ranks catalogue entries against a free-text problem statement.
 *
 * Deliberately a transparent keyword score rather than an embedding: an agent asking "how do I stop my pool being
 * drained on a depeg" should be able to see exactly why it got the answer it got, and the catalogue is small enough
 * that recall is not the constraint.
 */
export function searchHooks(query: string, limit = 5): {entry: CatalogueEntry; score: number; matched: string[]}[] {
  const words = query
    .toLowerCase()
    .split(/[^a-z0-9]+/)
    .filter((word) => word.length > 2 && !STOPWORDS.has(word));
  if (words.length === 0) return [];
  const terms = words.map((word) => ({word, stem: stemOf(word)}));

  const haystacks = registry.hooks.map((entry) => ({
    entry,
    name: entry.name.toLowerCase(),
    tags: entry.tags.join(" ").toLowerCase(),
    family: entry.family.toLowerCase(),
    summary: entry.summary.toLowerCase(),
  }));

  // A term that appears in most of the catalogue ("launch") tells an agent little about which hook it needs; one
  // that appears in a handful ("snipe") tells it a lot. Weight each term by the square of its rarity across the catalogue, so the rarest term decides the ranking.
  const weights = new Map(
    terms.map(({stem}) => {
      const holders = haystacks.filter((h) => `${h.name} ${h.tags} ${h.family} ${h.summary}`.includes(stem)).length;
      return [stem, holders === 0 ? 0 : Math.log(1 + haystacks.length / holders) ** 2];
    }),
  );

  const scored = haystacks.map((haystack) => {
    let score = 0;
    const matched: string[] = [];
    for (const {word, stem} of terms) {
      const weight = weights.get(stem) ?? 0;
      if (haystack.tags.includes(stem)) (score += 5 * weight), matched.push(`tag:${word}`);
      if (haystack.name.includes(stem)) (score += 4 * weight), matched.push(`name:${word}`);
      if (haystack.family.includes(stem)) (score += 2 * weight), matched.push(`family:${word}`);
      if (haystack.summary.includes(stem)) (score += 1 * weight), matched.push(`summary:${word}`);
    }
    return {entry: haystack.entry, score: Math.round(score * 10) / 10, matched};
  });

  return scored
    .filter((result) => result.score > 0)
    .sort((a, b) => b.score - a.score)
    .slice(0, limit);
}
