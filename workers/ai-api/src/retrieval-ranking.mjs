export function reciprocalRankFusion(resultSets, limit = 8, rankConstant = 60) {
  if (!Array.isArray(resultSets) || !Number.isInteger(limit) || limit < 1 ||
      !Number.isFinite(rankConstant) || rankConstant < 1) {
    throw new TypeError("invalid_rrf_arguments");
  }
  const candidates = new Map();
  for (const [sourceIndex, results] of resultSets.entries()) {
    if (!Array.isArray(results)) continue;
    const seenInSource = new Set();
    results.forEach((item, index) => {
      const id = item?.chunk_id ?? item?.id;
      if (typeof id !== "string" || !id || seenInSource.has(id)) return;
      seenInSource.add(id);
      const entry = candidates.get(id) ?? { item, id, score: 0, sources: [], bestRank: index + 1 };
      entry.score += 1 / (rankConstant + index + 1);
      entry.sources.push(sourceIndex);
      entry.bestRank = Math.min(entry.bestRank, index + 1);
      if (!entry.item || item.score > entry.item.score) entry.item = item;
      candidates.set(id, entry);
    });
  }
  return [...candidates.values()]
    .sort((a, b) => b.score - a.score || a.bestRank - b.bestRank || a.id.localeCompare(b.id))
    .slice(0, limit)
    .map(entry => ({ ...entry.item, retrieval_score: entry.score, retrieval_sources: entry.sources }));
}
