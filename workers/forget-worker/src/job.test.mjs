import test from "node:test";
import assert from "node:assert/strict";
import { normalizeClaimedJob, exceedsTaskLimit, selectTaskBatch } from "./job.mjs";

const valid = {
  id: "bffed61e-4d44-4064-a790-4fe68250ac4c",
  owner_id: "f2fae96b-56a6-4aab-9acd-11f83692494e",
  target_id: "b1d2b8d3-a4d5-4d69-9f5f-251debfbcba5",
  claim_token: "cfdc0b34-769e-47fc-b77a-6e91f3a0c07b",
  job_type: "forget",
  status: "processing",
};

test("null RPC response means no work", () => {
  assert.equal(normalizeClaimedJob(null), null);
  assert.equal(normalizeClaimedJob([]), null);
  assert.equal(normalizeClaimedJob([null]), null);
});

test("all-null composite RPC response means no work", () => {
  assert.equal(normalizeClaimedJob({ id: null, owner_id: null, target_id: null, claim_token: null }), null);
});

test("accepts a valid scalar or single-row RPC response", () => {
  assert.deepEqual(normalizeClaimedJob(valid), valid);
  assert.deepEqual(normalizeClaimedJob([valid]), valid);
  assert.deepEqual(normalizeClaimedJob({ claim_job: valid }), valid);
});

test("rejects partial-null and malformed claimed jobs", () => {
  assert.throws(() => normalizeClaimedJob({ ...valid, target_id: null }), /invalid target_id/);
  assert.throws(() => normalizeClaimedJob({ ...valid, status: "queued" }), /expected Forget processing state/);
  assert.throws(() => normalizeClaimedJob([valid, valid]), /more than one job/);
});

test("the configured task limit accepts exactly 100 and rejects 101", () => {
  assert.equal(exceedsTaskLimit(100, 100), false);
  assert.equal(exceedsTaskLimit(101, 100), true);
});

test("the 100-task document cap is processed in bounded invocation batches", () => {
  const tasks = Array.from({ length: 100 }, (_, id) => ({ id }));
  const first = selectTaskBatch(tasks, 15);
  assert.equal(first.length, 15);
  assert.equal(first[0].id, 0);
  assert.equal(first.at(-1).id, 14);
  assert.equal(selectTaskBatch(tasks.slice(15), 15).length, 15);
  assert.equal(selectTaskBatch(tasks.slice(90), 15).length, 10);
  assert.throws(() => selectTaskBatch(tasks, 0), /positive integer limit/);
});
