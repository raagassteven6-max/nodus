import test from "node:test";
import assert from "node:assert/strict";
import { reciprocalRankFusion } from "./retrieval-ranking.mjs";

test("RRF rewards candidates present in both semantic and keyword rankings", () => {
  const semantic = [{ chunk_id: "a", content: "semantic first" }, { chunk_id: "b", content: "semantic second" }];
  const keyword = [{ chunk_id: "b", content: "keyword first" }, { chunk_id: "c", content: "keyword second" }];
  const ranked = reciprocalRankFusion([semantic, keyword], 3);
  assert.deepEqual(ranked.map(item => item.chunk_id), ["b", "a", "c"]);
  assert.equal(ranked[0].retrieval_sources.length, 2);
});

test("RRF deduplicates IDs within a ranking and across rankings", () => {
  const ranked = reciprocalRankFusion([
    [{ chunk_id: "x", content: "original" }, { chunk_id: "x", content: "duplicate" }],
    [{ chunk_id: "x", content: "other" }, { chunk_id: "y", content: "unique" }],
  ], 5);
  assert.equal(ranked.length, 2);
  assert.equal(ranked[0].chunk_id, "x");
  assert.equal(ranked[0].retrieval_sources.length, 2);
});

test("RRF handles empty lists, malformed candidates, and bounded output", () => {
  assert.deepEqual(reciprocalRankFusion([[], [{ content: "missing ID" }]], 8), []);
  const ranked = reciprocalRankFusion([[{ chunk_id: "1" }, { chunk_id: "2" }, { chunk_id: "3" }]], 2);
  assert.deepEqual(ranked.map(item => item.chunk_id), ["1", "2"]);
});

test("RRF rejects invalid limits and rank constants", () => {
  assert.throws(() => reciprocalRankFusion([], 0), /invalid_rrf_arguments/);
  assert.throws(() => reciprocalRankFusion([], 2, 0), /invalid_rrf_arguments/);
});
