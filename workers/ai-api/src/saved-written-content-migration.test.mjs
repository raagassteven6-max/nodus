import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, resolve } from "node:path";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../../..");
const migration = readFileSync(resolve(root, "014_saved_written_content.sql"), "utf8");

test("migration 014 is a single ordered transaction with fail-fast dependencies", () => {
  assert.match(migration, /\\bbegin;/i);
  assert.match(migration, /commit;\s*$/i);
  for (const dependency of ["public.workspaces", "public.documents", "public.chunks", "public.workspace_documents", "auth.users", "auth.uid()"]) {
    assert.ok(migration.includes(dependency), `missing dependency guard: ${dependency}`);
  }
  assert.match(migration, /saved_written_content already exists/);
});

test("migration 014 adds an isolated owner-scoped table without modifying source tables", () => {
  assert.match(migration, /create table public\.saved_written_content/i);
  assert.match(migration, /owner_id uuid not null default auth\.uid\(\) references auth\.users\(id\) on delete cascade/i);
  assert.match(migration, /enable row level security/i);
  assert.match(migration, /grant select, insert on public\.saved_written_content to authenticated/i);
  assert.match(migration, /saved_written_content_owner_read[\s\S]*using \(owner_id = \(select auth\.uid\(\)\)\)/i);
  assert.match(migration, /saved_written_content_owner_insert[\s\S]*with check \(owner_id = \(select auth\.uid\(\)\)\)/i);
  assert.match(migration, /revoke all on public\.saved_written_content from anon, authenticated, service_role/i);
  assert.doesNotMatch(migration, /alter table public\.(documents|chunks|workspaces|workspace_documents)\b/i);
  assert.doesNotMatch(migration, /references public\.(documents|chunks|workspaces)\b/i);
  assert.doesNotMatch(migration, /\bdrop\s+(table|schema)\b/i);
});

test("migration 014 documents intentional auth deletion cascade and snapshot retention", () => {
  assert.match(migration, /Auth-user deletion cascades saved content intentionally/i);
  assert.match(migration, /no FK to Workspace, documents, or chunks/i);
});
