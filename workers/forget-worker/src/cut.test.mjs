import test from "node:test";
import assert from "node:assert/strict";
import { cutSegments } from "./cut.mjs";

test("removes exclusive source spans and remaps surviving citations", () => {
  const result = cutSegments("Alpha SECRET omega", [
    { segment_id: "a", start: 0, end: 5, cites_this_document: false, cites_only_this_document: false },
    { segment_id: "b", start: 6, end: 12, cites_this_document: true, cites_only_this_document: true },
    { segment_id: "c", start: 13, end: 18, cites_this_document: false, cites_only_this_document: false },
  ]);
  assert.equal(result.content, "Alpha  omega");
  assert.deepEqual(result.remap, [
    { segment_id: "a", start: 0, end: 5 },
    { segment_id: "c", start: 7, end: 12 },
  ]);
});

test("preserves segments also attributed to another document", () => {
  const result = cutSegments("keep shared", [
    { segment_id: "a", start: 0, end: 4, cites_this_document: false, cites_only_this_document: false },
    { segment_id: "b", start: 5, end: 11, cites_this_document: true, cites_only_this_document: false },
  ]);
  assert.equal(result.content, "keep shared");
  assert.deepEqual(result.remap, [
    { segment_id: "a", start: 0, end: 4 },
    { segment_id: "b", start: 5, end: 11 },
  ]);
});

test("uses Unicode code-point offsets", () => {
  const result = cutSegments("A🙂SECRETZ", [
    { segment_id: "a", start: 0, end: 2, cites_this_document: false, cites_only_this_document: false },
    { segment_id: "b", start: 2, end: 8, cites_this_document: true, cites_only_this_document: true },
    { segment_id: "c", start: 8, end: 9, cites_this_document: false, cites_only_this_document: false },
  ]);
  assert.equal(result.content, "A🙂Z");
  assert.deepEqual(result.remap, [
    { segment_id: "a", start: 0, end: 2 },
    { segment_id: "c", start: 2, end: 3 },
  ]);
});

test("fails closed on overlapping or invalid ranges", () => {
  assert.throws(() => cutSegments("abcdef", [
    { segment_id: "a", start: 0, end: 4, cites_this_document: true, cites_only_this_document: true },
    { segment_id: "b", start: 3, end: 5, cites_this_document: true, cites_only_this_document: true },
  ]), /Overlapping/);
  assert.throws(() => cutSegments("abc", [
    { segment_id: "a", start: 0, end: 9, cites_this_document: true, cites_only_this_document: true },
  ]), /invalid/);
});
