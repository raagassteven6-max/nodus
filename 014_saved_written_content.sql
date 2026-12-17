-- Nodus Written Content Save (migration 014)
-- Ordered one-time migration artifact; not applied to any live database by this PR.
-- Matches the explicit BEGIN/COMMIT pattern used by migrations 001-013. Run through
-- the repository's ordered migration process and record 014 only after COMMIT succeeds.
-- Do not split statements across independent transactions or auto-apply on app deploy.
-- A duplicate application intentionally fails fast instead of masking schema drift.
-- Saved pieces are independent records: no FK to Workspace, documents, or chunks.
-- Names and source lineage are snapshots so Workspace deletion / Vault Forget cannot erase them.

begin;

-- Fail before DDL if expected core/Auth dependencies are missing or this target
-- already exists. Transaction rollback protects against partial migration state.
do $$
begin
  if to_regclass('public.workspaces') is null
     or to_regclass('public.documents') is null
     or to_regclass('public.chunks') is null
     or to_regclass('public.workspace_documents') is null
     or to_regclass('auth.users') is null
     or to_regprocedure('auth.uid()') is null then
    raise exception 'saved_written_content requires Nodus migrations 001-013 and Supabase Auth';
  end if;
  if to_regclass('public.saved_written_content') is not null then
    raise exception 'saved_written_content already exists; verify migration ledger and schema drift';
  end if;
end
$$;

create table public.saved_written_content (
  id uuid primary key default gen_random_uuid(),
  content_id text not null default ('WC-' || upper(substr(gen_random_uuid()::text, 1, 12))),
  -- Auth-user deletion cascades saved content intentionally; user account lifecycle is the retention boundary.
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  title text not null check (char_length(title) between 1 and 300),
  content text not null check (char_length(content) > 0),
  content_format text not null default 'markdown' check (content_format in ('markdown','plain_text')),
  content_type text not null check (content_type in (
    'Article','Blog Post','Academic Writing','Report','Journalism / News','Custom Content'
  )),
  workspace_id uuid,
  workspace_name_snapshot text not null check (char_length(workspace_name_snapshot) between 1 and 120),
  source_snapshots jsonb not null default '[]'::jsonb
    check (jsonb_typeof(source_snapshots) = 'array'),
  provider text,
  model text,
  prompt_version text,
  saved_at timestamptz not null default now(),
  constraint saved_written_content_content_id_owner_uq unique (content_id, owner_id)
);

create index saved_written_content_owner_saved_idx
  on public.saved_written_content (owner_id, saved_at desc);

alter table public.saved_written_content enable row level security;
-- The Worker routes use the authenticated user JWT (PostgREST role: authenticated),
-- not the service-role credential. Keep service_role revoked and let RLS enforce owner_id.
revoke all on public.saved_written_content from anon, authenticated, service_role;
grant select, insert on public.saved_written_content to authenticated;

create policy saved_written_content_owner_read
  on public.saved_written_content for select to authenticated
  using (owner_id = (select auth.uid()));

create policy saved_written_content_owner_insert
  on public.saved_written_content for insert to authenticated
  with check (owner_id = (select auth.uid()));

commit;
