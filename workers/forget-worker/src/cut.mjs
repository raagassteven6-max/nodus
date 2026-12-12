/**
 * Deterministically removes only answer spans whose recorded attribution belongs
 * exclusively to the document being forgotten. PostgreSQL offsets are character
 * offsets, so operate on Unicode code points rather than UTF-16 code units.
 */
export function cutSegments(content, segments) {
  if (typeof content !== "string" || !Array.isArray(segments)) {
    throw new TypeError("Invalid task_cut_input payload");
  }

  const chars = Array.from(content);
  const normalized = segments.map((segment) => {
    const start = Number(segment.start);
    const end = Number(segment.end);
    if (!segment.segment_id || !Number.isInteger(start) || !Number.isInteger(end) ||
        start < 0 || end <= start || end > chars.length) {
      throw new Error("Segment offsets are invalid; refusing an unsafe cut");
    }
    return {
      segment_id: segment.segment_id,
      start,
      end,
      citesThisDocument: segment.cites_this_document === true,
      citesOnlyThisDocument: segment.cites_only_this_document === true,
    };
  });

  const removals = normalized
    .filter((segment) => segment.citesThisDocument && segment.citesOnlyThisDocument)
    .sort((a, b) => a.start - b.start || a.end - b.end);

  for (let i = 1; i < removals.length; i += 1) {
    if (removals[i].start < removals[i - 1].end) {
      throw new Error("Overlapping source-only segments; refusing an ambiguous cut");
    }
  }

  const survivors = normalized.filter((segment) => !segment.citesOnlyThisDocument);
  for (const survivor of survivors) {
    if (removals.some((removed) => survivor.start < removed.end && survivor.end > removed.start)) {
      throw new Error("A surviving citation overlaps a segment that must be removed");
    }
  }

  const kept = [];
  let cursor = 0;
  for (const removal of removals) {
    kept.push(...chars.slice(cursor, removal.start));
    cursor = removal.end;
  }
  kept.push(...chars.slice(cursor));

  const contentAfterCut = kept.join("");
  const remap = survivors
    .sort((a, b) => a.start - b.start)
    .map((segment) => {
      const removedBeforeStart = removals
        .filter((removed) => removed.end <= segment.start)
        .reduce((sum, removed) => sum + (removed.end - removed.start), 0);
      const removedBeforeEnd = removals
        .filter((removed) => removed.end <= segment.end)
        .reduce((sum, removed) => sum + (removed.end - removed.start), 0);
      return {
        segment_id: segment.segment_id,
        start: segment.start - removedBeforeStart,
        end: segment.end - removedBeforeEnd,
      };
    });

  return { content: contentAfterCut, remap };
}
