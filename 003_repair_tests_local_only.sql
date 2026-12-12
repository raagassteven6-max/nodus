-- ===== stub.sql =====
do $$ begin
 if not exists (select 1 from pg_roles where rolname='anon') then create role anon nologin; end if;
 if not exists (select 1 from pg_roles where rolname='authenticated') then create role authenticated nologin; end if;
 if not exists (select 1 from pg_roles where rolname='service_role') then create role service_role nologin bypassrls; end if;
end $$;
create schema auth; create schema storage;
create table auth.users (id uuid primary key default gen_random_uuid(), email text);
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('request.jwt.claim.sub', true),'')::uuid $$;
create table storage.buckets (id text primary key, name text, public boolean, file_size_limit bigint);
create table storage.objects (id uuid primary key default gen_random_uuid(), bucket_id text, name text, created_at timestamptz not null default now());
alter table storage.objects enable row level security;
create function storage.foldername(name text) returns text[] language sql as $$ select string_to_array(name,'/') $$;
grant usage on schema auth, storage, public to anon, authenticated;
grant execute on function auth.uid() to anon, authenticated;
grant select, insert, update, delete on storage.objects to authenticated;
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
-- Supabase also grants EXECUTE on every new function to these roles; the stub copies that so the migration must revoke it itself
alter default privileges in schema public grant execute on functions to anon, authenticated, service_role;
grant usage on schema public, auth, storage to service_role;
grant all on all tables in schema storage to service_role;

-- ===== 001_core_schema.sql =====
-- =====================================================================
-- Personal Notebook - Migration 001 (v2): core schema
-- STATUS: PROPOSED. Not approved. Tested only on a local scratch Postgres,
--         never on a live Supabase project.
--
-- Requires: Postgres >= 15 (composite "ON DELETE SET NULL (column)"), pgvector >= 0.7 (halfvec).
-- Run once in the Supabase SQL Editor. One transaction: any failure = nothing is created.
--
-- Who can do what (the core rule of this version):
--   BROWSER (role authenticated): read own data; create documents/chunks/user messages while a
--       document is still being prepared; rename things. It can NOT write answers, citations,
--       embeddings, jobs, deletion state, or hard-delete documents.
--   BACKEND (role service_role, Cloudflare Worker only): everything else, mostly through the
--       functions below (claim_job, begin_forget, finish_forget, ...).
--
-- Forget (deleting a document) order, enforced by the schema. Every step takes the owner id (taken from the
-- verified JWT, or from the job row for background steps) and refuses a document that is not that owner's:
--   1 begin_forget()     tombstone + snapshot which answers used it (one transaction)
--   2 evaluate_forget()  COMPARE: check uncited answers against the document's own chunks (and, once
--                        migration 002 is applied, follow-up answers against the answers they built on).
--                        Nothing is redacted until every task is evaluated: originals stay intact until then.
--   3 redact answers     complete_redaction_task() for each pending task
--                        (answers with no detected overlap are kept and offered to you in a review list)
--   4 delete Storage files via the Storage API (SQL deletes leave orphan files), then record the success with
--     mark_storage_purged() (only after the API answered OK or "not found"; SQL cannot verify Storage itself)
--   5 finish_forget()    refuses until step 4 is recorded; then deletes lineage ids, the document and its chunks/vectors
--   6 complete_job()     a forget job can only complete once the document is gone
-- Any step can be repeated safely after a crash.
-- =====================================================================

begin;

do $$
begin
  if current_setting('server_version_num')::int < 150000 then
    raise exception 'Postgres 15+ required (composite ON DELETE SET NULL (column)); this server is %', current_setting('server_version');
  end if;
end $$;

create schema if not exists extensions;
create extension if not exists vector with schema extensions;

-- The vector type must live in schema "extensions" (the table below refers to extensions.halfvec) and the roles
-- that use it need USAGE on that schema. We grant it ourselves (idempotent; Supabase already does) and then CHECK it,
-- so nothing depends on privileges that happened to be there already.
do $$
declare r text; v_schema text;
begin
  foreach r in array array['authenticated','service_role'] loop
    if exists (select 1 from pg_roles where rolname = r) then
      execute format('grant usage on schema extensions to %I', r);
    end if;
  end loop;
  select n.nspname into v_schema from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'vector';
  if v_schema is distinct from 'extensions' then
    raise exception 'pgvector is installed in schema "%" but this migration needs it in "extensions". Drop and re-create it there first.', v_schema;
  end if;
  foreach r in array array['authenticated','service_role'] loop
    if exists (select 1 from pg_roles where rolname = r) and not has_schema_privilege(r, 'extensions', 'USAGE') then
      raise exception 'role % has no USAGE on schema extensions', r;
    end if;
  end loop;
end $$;

-- ---------- version guard ----------
do $$
begin
  if current_setting('server_version_num')::int < 150000 then
    raise exception 'Postgres 15+ required (this is %)', current_setting('server_version');
  end if;
  if (select string_to_array(extversion, '.')::int[] from pg_extension where extname = 'vector') < array[0,7] then
    raise exception 'pgvector 0.7+ required for halfvec';
  end if;
end $$;

-- ---------- helper: keep updated_at fresh ----------
create or replace function public.set_updated_at()
returns trigger language plpgsql set search_path = '' as $$
begin new.updated_at = now(); return new; end; $$;

-- =====================================================================
-- TABLES
-- Every child carries owner_id and references its parent with (id, owner_id), so a row can
-- never point at another user's parent (foreign-key checks bypass RLS, composite keys don't).
-- =====================================================================

create table public.documents (
  id                 uuid primary key default gen_random_uuid(),  -- browser may supply it: the Storage key contains it
  owner_id           uuid not null default auth.uid() references auth.users(id) on delete cascade,
  title              text not null check (char_length(title) between 1 and 300),
  original_filename  text not null,
  mime_type          text,
  file_size          bigint not null check (file_size > 0 and file_size <= 26214400),
  storage_object_key text,
  sha256             text not null check (sha256 ~ '^[0-9a-f]{64}$'),
  status             text not null default 'uploading' check (status in (
                       'uploading','uploaded','extracting','indexing',
                       'ready','ready_keyword_only','failed','deleting')),
  status_detail      text,
  parser_name        text,
  parser_version     text,
  deleted_at         timestamptz,                                  -- tombstone; set only by begin_forget()
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  constraint documents_id_owner_uq unique (id, owner_id),
  -- tombstone and status always agree
  constraint documents_tombstone_consistent check ((status = 'deleting') = (deleted_at is not null)),
  -- a searchable document must have its file
  constraint documents_ready_has_file check (status not in ('ready','ready_keyword_only') or storage_object_key is not null),
  -- the key is pinned to this owner and this document: <owner>/original/<doc>.<ext>
  constraint documents_key_shape check (storage_object_key is null
    or storage_object_key ~ ('^' || owner_id::text || '/original/' || id::text || '\.[a-z0-9]{1,8}$'))
);
create unique index documents_owner_sha_uq on public.documents (owner_id, sha256) where deleted_at is null;
create index documents_owner_created_idx on public.documents (owner_id, created_at desc);

create table public.document_contents (
  document_id     uuid primary key,
  owner_id        uuid not null default auth.uid() references auth.users(id) on delete cascade,
  text_object_key text,
  structure       jsonb,
  content_sha256  text,
  warnings        jsonb not null default '[]'::jsonb,
  parser_name     text,
  parser_version  text,
  extracted_at    timestamptz not null default now(),
  foreign key (document_id, owner_id) references public.documents(id, owner_id) on delete cascade,
  constraint document_contents_key_shape check (text_object_key is null
    or text_object_key ~ ('^' || owner_id::text || '/extracted/' || document_id::text || '\.txt$'))
);

create table public.chunks (
  id             uuid primary key default gen_random_uuid(),
  owner_id       uuid not null default auth.uid() references auth.users(id) on delete cascade,
  document_id    uuid not null,
  ordinal        int  not null check (ordinal >= 0),
  content        text not null check (char_length(content) > 0),
  page_start     int,
  page_end       int,
  heading_path   text,
  token_count    int,
  chunker_version text not null,
  content_sha256 text,
  fts            tsvector generated always as (to_tsvector('simple', content)) stored,
  created_at     timestamptz not null default now(),
  foreign key (document_id, owner_id) references public.documents(id, owner_id) on delete cascade,
  constraint chunks_page_order check (page_end is null or page_start is null or page_end >= page_start),
  constraint chunks_doc_ordinal_uq unique (document_id, ordinal),
  constraint chunks_id_doc_owner_uq unique (id, document_id, owner_id)
);
create index chunks_fts_idx on public.chunks using gin (fts);
create index chunks_owner_idx on public.chunks (owner_id);

-- Vectors carry what produced them, so a model/format change never mixes silently.
create table public.chunk_embeddings (
  chunk_id             uuid not null,
  document_id          uuid not null,
  owner_id             uuid not null default auth.uid() references auth.users(id) on delete cascade,
  model_id             text not null,
  provider             text not null,
  dimensions           int  not null,
  input_format_version text not null,     -- e.g. the EmbeddingGemma "title: | text:" prefix format
  embedding            extensions.halfvec(768) not null,
  created_at           timestamptz not null default now(),
  primary key (chunk_id, model_id),
  foreign key (chunk_id, document_id, owner_id) references public.chunks(id, document_id, owner_id) on delete cascade,
  constraint chunk_embeddings_dims check (dimensions = extensions.vector_dims(embedding))
);
create index chunk_embeddings_gemma2_hnsw on public.chunk_embeddings
  using hnsw (embedding extensions.halfvec_cosine_ops)
  where model_id = '@cf/google/embeddinggemma-2';

create table public.workspaces (
  id          uuid primary key default gen_random_uuid(),
  owner_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  name        text not null check (char_length(name) between 1 and 120),
  description text,
  settings    jsonb not null default '{}'::jsonb,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  constraint workspaces_id_owner_uq unique (id, owner_id)
);

create table public.workspace_documents (
  workspace_id uuid not null,
  document_id  uuid not null,
  owner_id     uuid not null default auth.uid() references auth.users(id) on delete cascade,
  sort_order   int,
  linked_at    timestamptz not null default now(),
  primary key (workspace_id, document_id),
  foreign key (workspace_id, owner_id) references public.workspaces(id, owner_id) on delete cascade,
  foreign key (document_id, owner_id)  references public.documents(id, owner_id)  on delete cascade
);
create index workspace_documents_doc_idx on public.workspace_documents (document_id);

-- Durable to-do ledger with a fenced lease (see claim_job / checkpoint_job / complete_job / fail_job).
-- target_id is polymorphic (no foreign key); the backend validates it.
create table public.processing_jobs (
  id              uuid primary key default gen_random_uuid(),
  owner_id        uuid not null default auth.uid() references auth.users(id) on delete cascade,
  job_type        text not null check (job_type in ('extract','chunk','embed','verify','forget','export','restore')),
  target_id       uuid not null,
  status          text not null default 'queued' check (status in (
                    'queued','processing','retryable_failure','permanent_failure',
                    'completed','cancelled','needs_user_action')),
  stage           text,
  checkpoint      jsonb not null default '{}'::jsonb,
  attempt_count   int  not null default 0,
  max_attempts    int  not null default 5 check (max_attempts > 0),
  idempotency_key text not null,
  last_error      text,
  storage_purged_at timestamptz,              -- forget jobs: set by mark_storage_purged() after the Storage API confirmed deletion
  next_retry_at   timestamptz not null default now(),
  claim_token     uuid,                       -- changes on every claim; only the holder may update the job
  locked_by       text,
  locked_until    timestamptz,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  constraint processing_jobs_idem_uq unique (owner_id, idempotency_key),
  constraint processing_jobs_lease_present check (status <> 'processing' or (claim_token is not null and locked_until is not null))
);
create index processing_jobs_runnable_idx on public.processing_jobs (next_retry_at)
  where status in ('queued','retryable_failure','processing');
-- at most one live Forget per document
create unique index processing_jobs_one_active_forget on public.processing_jobs (target_id)
  where job_type = 'forget' and status in ('queued','processing','retryable_failure','needs_user_action');

create table public.conversations (
  id               uuid primary key default gen_random_uuid(),
  owner_id         uuid not null default auth.uid() references auth.users(id) on delete cascade,
  workspace_id     uuid,                      -- null = global chat
  title            text,
  session_status   text not null default 'open' check (session_status in ('open','ended')),
  last_activity_at timestamptz not null default now(),   -- moved only by new messages / message status changes
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),  -- any row change (rename, etc.)
  -- Set only by the workspace-delete trigger below: the conversation was detached from a workspace that no longer exists.
  former_workspace_name text,
  workspace_deleted_at  timestamptz,
  constraint conversations_id_owner_uq unique (id, owner_id),
  -- both or neither. (Not tied to workspace_id: the delete trigger writes them while the row still points at the workspace;
  -- the browser has no write access to either column and cannot change workspace_id.)
  constraint conversations_detached_state check ((former_workspace_name is null) = (workspace_deleted_at is null)),
  -- Deleting a workspace DETACHES its conversations (workspace_id -> null, owner_id kept). Messages, context, citations and
  -- Vault documents are untouched. This is not Forget and never redacts anything.
  foreign key (workspace_id, owner_id) references public.workspaces(id, owner_id) on delete set null (workspace_id)
);
create index conversations_owner_activity_idx on public.conversations (owner_id, last_activity_at desc);

create table public.messages (
  id              uuid primary key default gen_random_uuid(),
  owner_id        uuid not null default auth.uid() references auth.users(id) on delete cascade,
  conversation_id uuid not null,
  in_reply_to     uuid,
  role            text not null check (role in ('user','assistant','system')),
  content         text not null default '',
  status          text not null default 'pending' check (status in (
                    'pending','processing','completed','failed','interrupted','incomplete')),
  retrieval_scope text check (retrieval_scope in ('workspace','vault','workspace_plus_vault','approved_memories_only')),
  task_class      text,
  provider        text,
  model           text,
  usage           jsonb,
  error           text,
  idempotency_key text,
  redacted_at     timestamptz,
  fully_redacted  boolean not null default false,   -- whole answer was replaced by a placeholder
  created_at      timestamptz not null default now(),
  constraint messages_user_has_scope check (role <> 'user' or retrieval_scope is not null),
  constraint messages_idem_uq unique (conversation_id, idempotency_key),
  constraint messages_id_owner_uq unique (id, owner_id),
  constraint messages_id_conv_uq unique (id, conversation_id),
  foreign key (conversation_id, owner_id) references public.conversations(id, owner_id) on delete cascade,
  -- a reply must live in the same conversation as the message it answers
  foreign key (in_reply_to, conversation_id) references public.messages(id, conversation_id) on delete set null (in_reply_to)
);
create index messages_conv_created_idx on public.messages (conversation_id, created_at);

-- ---------- lineage (ids only; never quoted content) ----------
-- message_sources = the passages RETRIEVED for an answer.
-- document_id is NO ACTION on purpose: a document cannot be hard-deleted while lineage points at it,
-- so lineage cannot vanish before the answers are redacted. chunk_id may become null (re-chunking).
create table public.message_sources (
  id             uuid primary key default gen_random_uuid(),
  message_id     uuid not null,
  owner_id       uuid not null default auth.uid() references auth.users(id) on delete cascade,
  document_id    uuid not null,
  chunk_id       uuid,
  retrieval_rank int,
  cited          boolean not null default false,
  citation_order int,
  constraint message_sources_msg_chunk_uq unique (message_id, chunk_id),
  constraint message_sources_ref_uq unique (id, message_id, document_id, owner_id),
  foreign key (message_id, owner_id)  references public.messages(id, owner_id) on delete cascade,
  foreign key (document_id, owner_id) references public.documents(id, owner_id),
  foreign key (chunk_id, document_id, owner_id) references public.chunks(id, document_id, owner_id) on delete set null (chunk_id)
);
create index message_sources_doc_idx on public.message_sources (document_id);

-- message_segments = which character range of the answer rests on which sources.
-- Attribution is what the model CLAIMED; the backend only checks that the ids are real retrieved ones.
create table public.message_segments (
  id           uuid primary key default gen_random_uuid(),
  message_id   uuid not null,
  owner_id     uuid not null default auth.uid() references auth.users(id) on delete cascade,
  ordinal      int  not null check (ordinal >= 0),
  start_offset int  not null check (start_offset >= 0),
  end_offset   int  not null,
  constraint message_segments_range check (end_offset > start_offset),
  constraint message_segments_ord_uq unique (message_id, ordinal),
  constraint message_segments_ref_uq unique (id, message_id, owner_id),
  foreign key (message_id, owner_id) references public.messages(id, owner_id) on delete cascade
);

create table public.segment_sources (
  segment_id  uuid not null,
  source_id   uuid not null,
  message_id  uuid not null,
  document_id uuid not null,
  owner_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  primary key (segment_id, source_id),
  foreign key (segment_id, message_id, owner_id) references public.message_segments(id, message_id, owner_id) on delete cascade,
  foreign key (source_id, message_id, document_id, owner_id) references public.message_sources(id, message_id, document_id, owner_id) on delete cascade
);
create index segment_sources_doc_idx on public.segment_sources (document_id);

-- One row per (forgotten document, affected answer). No foreign key to the document on purpose:
-- the audit row must outlive the document. It holds ids only.
create table public.redaction_tasks (
  id            uuid primary key default gen_random_uuid(),
  owner_id      uuid not null default auth.uid() references auth.users(id) on delete cascade,
  document_id   uuid not null,
  message_id    uuid not null,
  action        text not null check (action in ('redact_cited_segments','redact_whole_message','review_only')),
  origin        text not null default 'retrieved' check (origin in ('retrieved','derived')),  -- derived = built on a redacted answer (migration 002)
  depth         int  not null default 0,
  -- pending         = work the backend must finish (blocks finish_forget)
  -- awaiting_review = kept, offered to the owner (does not block)
  -- done / dismissed = finished (dismissed = owner chose to keep the answer)
  status        text not null default 'pending' check (status in ('pending','awaiting_review','done','dismissed')),
  overlap_hits  int,                       -- a count only; never text
  evaluated_at  timestamptz,
  resolved_by   text check (resolved_by in ('system','user')),
  created_at    timestamptz not null default now(),
  done_at       timestamptz,
  constraint redaction_tasks_uq unique (document_id, message_id),
  constraint redaction_tasks_done_consistent check ((status in ('done','dismissed')) = (done_at is not null)),
  constraint redaction_tasks_resolver_consistent check ((done_at is null) = (resolved_by is null)),
  foreign key (message_id, owner_id) references public.messages(id, owner_id) on delete cascade
);
create index redaction_tasks_pending_idx on public.redaction_tasks (document_id) where status = 'pending';
create index redaction_tasks_review_idx on public.redaction_tasks (owner_id) where status = 'awaiting_review';

-- =====================================================================
-- TRIGGERS
-- =====================================================================

create trigger documents_updated_at       before update on public.documents       for each row execute function public.set_updated_at();
create trigger workspaces_updated_at      before update on public.workspaces      for each row execute function public.set_updated_at();
create trigger conversations_updated_at   before update on public.conversations   for each row execute function public.set_updated_at();

-- BEFORE DELETE fires before the foreign key's SET NULL, so the conversation still points at the workspace here:
-- remember its name and the moment it was deleted so the app can show "Workspace deleted: <name>".
create function public._workspace_remember_name() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  update public.conversations
     set former_workspace_name = old.name, workspace_deleted_at = now()
   where workspace_id = old.id and owner_id = old.owner_id;
  return old;
end $$;
create trigger workspaces_remember_name before delete on public.workspaces
  for each row execute function public._workspace_remember_name();
create trigger processing_jobs_updated_at before update on public.processing_jobs for each row execute function public.set_updated_at();

-- Conversation activity: one mechanism. New message, or a message's status change, moves it.
-- Content-only edits (redaction) deliberately do not.
create function public.bump_conversation_activity()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  update public.conversations
     set last_activity_at = greatest(last_activity_at, now())
   where id = new.conversation_id;
  return new;
end; $$;
create trigger messages_activity_ins after insert on public.messages
  for each row execute function public.bump_conversation_activity();
create trigger messages_activity_upd after update of status on public.messages
  for each row when (old.status is distinct from new.status)
  execute function public.bump_conversation_activity();

-- Nothing may attach to a document that is being forgotten. Taking a share lock on the document row
-- makes this race-free against begin_forget (which locks the same row to tombstone it).
create function public.assert_document_live()
returns trigger language plpgsql security definer set search_path = '' as $$
declare ok boolean;
begin
  select true into ok from public.documents where id = new.document_id and deleted_at is null for share;
  if ok is null then
    raise exception 'document % is gone or being forgotten', new.document_id using errcode = '55000';
  end if;
  return new;
end; $$;
create trigger chunks_doc_live              before insert on public.chunks              for each row execute function public.assert_document_live();
create trigger chunk_embeddings_doc_live    before insert on public.chunk_embeddings    for each row execute function public.assert_document_live();
create trigger document_contents_doc_live   before insert on public.document_contents   for each row execute function public.assert_document_live();
create trigger workspace_documents_doc_live before insert on public.workspace_documents for each row execute function public.assert_document_live();
create trigger message_sources_doc_live     before insert on public.message_sources     for each row execute function public.assert_document_live();
create trigger segment_sources_doc_live     before insert on public.segment_sources     for each row execute function public.assert_document_live();

-- A document cannot be hard-deleted while answers still await redaction
-- (unless the whole account is being deleted, which removes those answers too).
create function public.block_delete_pending_redaction()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from auth.users where id = old.owner_id)
     and exists (select 1 from public.redaction_tasks where document_id = old.id and status = 'pending') then
    raise exception 'document % still has answers awaiting redaction', old.id using errcode = '55000';
  end if;
  return old;
end; $$;
create trigger documents_block_delete before delete on public.documents
  for each row execute function public.block_delete_pending_redaction();

-- Browser-side status moves are limited to the early pipeline steps. ready / deleting belong to the backend.
create function public.guard_document_status()
returns trigger language plpgsql set search_path = '' as $$
begin
  if current_user = 'authenticated' and new.status is distinct from old.status then
    if not ( (old.status, new.status) in (
               ('uploading','uploaded'), ('uploaded','extracting'), ('extracting','indexing'),
               ('failed','uploaded'))
             or (new.status = 'failed' and old.status in ('uploading','uploaded','extracting','indexing')) ) then
      raise exception 'status change % -> % not allowed from the app', old.status, new.status using errcode = '42501';
    end if;
  end if;
  return new;
end; $$;
create trigger documents_guard_status before update on public.documents
  for each row execute function public.guard_document_status();

-- =====================================================================
-- JOB LEASE FUNCTIONS (backend only)
-- =====================================================================

create function public.claim_job(p_worker text, p_lease interval default interval '5 minutes', p_types text[] default null)
returns public.processing_jobs language plpgsql security definer set search_path = '' as $$
declare j public.processing_jobs;
begin
  -- jobs whose lease ran out with no attempts left are finished off, not retried forever
  update public.processing_jobs
     set status = 'permanent_failure', last_error = 'lease expired and attempts exhausted',
         claim_token = null, locked_until = null, locked_by = null
   where status = 'processing' and locked_until < now() and attempt_count >= max_attempts;

  for j in
    select * from public.processing_jobs
     where (p_types is null or job_type = any (p_types))
       and attempt_count < max_attempts
       and ((status in ('queued','retryable_failure') and next_retry_at <= now())
            or (status = 'processing' and locked_until < now()))
     order by next_retry_at
       for update skip locked
  loop
    -- Forget jobs of one owner run one at a time. The advisory lock makes the check below race-free:
    -- two workers claiming at once queue up here, and the second sees the first one's committed lease.
    if j.job_type = 'forget' then
      perform pg_advisory_xact_lock(hashtextextended('forget-owner:' || j.owner_id::text, 11));
      if exists (select 1 from public.processing_jobs f
                  where f.job_type = 'forget' and f.owner_id = j.owner_id and f.id <> j.id
                    and f.status = 'processing' and f.locked_until >= now()) then
        continue;
      end if;
    end if;
    update public.processing_jobs
       set status = 'processing', attempt_count = attempt_count + 1,
           claim_token = gen_random_uuid(), locked_by = p_worker, locked_until = now() + p_lease
     where id = j.id
     returning * into j;
    return j;
  end loop;
  return null;
end; $$;

-- Renew the lease and save progress. Returns false if someone else now owns the job: stop working.
create function public.checkpoint_job(p_job uuid, p_token uuid, p_stage text, p_checkpoint jsonb, p_lease interval default interval '5 minutes')
returns boolean language plpgsql security definer set search_path = '' as $$
declare jj public.processing_jobs;
begin
  select * into jj from public.processing_jobs where id = p_job for update;
  if not found or jj.claim_token is distinct from p_token or jj.status <> 'processing'
     or jj.locked_until is null or jj.locked_until <= clock_timestamp() then
    return false;
  end if;
  update public.processing_jobs
     set stage = p_stage, checkpoint = coalesce(p_checkpoint, checkpoint), locked_until = clock_timestamp() + p_lease
   where id = p_job and claim_token = p_token and status = 'processing';
  return found;
end; $$;

create function public.complete_job(p_job uuid, p_token uuid)
returns boolean language plpgsql security definer set search_path = '' as $$
declare jj public.processing_jobs;
begin
  select * into jj from public.processing_jobs where id = p_job for update;
  if not found or jj.claim_token is distinct from p_token or jj.status <> 'processing'
     or jj.locked_until is null or jj.locked_until <= clock_timestamp() then
    return false;
  end if;
  if jj.job_type = 'forget' and exists (select 1 from public.documents where id = jj.target_id) then
    raise exception 'forget job cannot complete: the document still exists (finish_forget has not run)' using errcode = '55000';
  end if;
  update public.processing_jobs
     set status = 'completed', claim_token = null, locked_until = null, locked_by = null
   where id = p_job and claim_token = p_token and status = 'processing';
  return found;
end; $$;

create function public.fail_job(p_job uuid, p_token uuid, p_error text, p_permanent boolean default false)
returns boolean language plpgsql security definer set search_path = '' as $$
declare jj public.processing_jobs;
begin
  select * into jj from public.processing_jobs where id = p_job for update;
  if not found or jj.claim_token is distinct from p_token or jj.status <> 'processing'
     or jj.locked_until is null or jj.locked_until <= clock_timestamp() then
    return false;
  end if;
  update public.processing_jobs
     set status = case when p_permanent or attempt_count >= max_attempts then 'permanent_failure' else 'retryable_failure' end,
         last_error = left(p_error, 2000),
         next_retry_at = clock_timestamp() + (least(3600, 30 * power(2, attempt_count)) * (0.5 + random())) * interval '1 second',
         claim_token = null, locked_until = null, locked_by = null
   where id = p_job and claim_token = p_token and status = 'processing';
  return found;
end; $$;

-- =====================================================================
-- FORGET FUNCTIONS (backend only)
-- =====================================================================

-- Serialises evaluate_forget() against record_message_context() (migration 002) per conversation: the evaluation takes
-- the lock exclusively, recording an answer's context takes it shared. Transaction-scoped; always taken in sorted order.
-- begin_forget needs no such lock: an answer recorded around it is either refused (its upstream already has a pending
-- task) or committed before evaluate_forget runs, and evaluate_forget waits for any open recording before it reads context.
create function public._lock_chains(p_document uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare c uuid;
begin
  for c in
    select x.cid from (
      select m.conversation_id as cid from public.message_sources ms join public.messages m on m.id = ms.message_id where ms.document_id = p_document
      union
      select m.conversation_id from public.redaction_tasks rt join public.messages m on m.id = rt.message_id where rt.document_id = p_document
    ) x order by x.cid
  loop
    perform pg_advisory_xact_lock(hashtextextended(c::text, 7));
  end loop;
end $$;

-- Lock order used everywhere an answer is rewritten: the message row first, then ALL redaction tasks of that
-- message in id order. Two Forgets that share an answer therefore queue up instead of deadlocking.
create function public._lock_message_tasks(p_task uuid) returns public.redaction_tasks
language plpgsql security definer set search_path = '' as $$
declare v_msg uuid; t public.redaction_tasks;
begin
  select message_id into v_msg from public.redaction_tasks where id = p_task;
  if v_msg is null then raise exception 'task not found' using errcode = 'P0002'; end if;
  perform 1 from public.messages where id = v_msg for update;
  perform 1 from public.redaction_tasks where message_id = v_msg order by id for update;
  select * into t from public.redaction_tasks where id = p_task;
  if not found then raise exception 'task not found' using errcode = 'P0002'; end if;
  return t;
end $$;

create function public.begin_forget(p_document_id uuid, p_owner uuid)
returns uuid language plpgsql security definer set search_path = '' as $$
declare d public.documents; v_job public.processing_jobs;
begin
  if p_owner is null then raise exception 'owner id required' using errcode = '22023'; end if;
  select * into d from public.documents where id = p_document_id and owner_id = p_owner for update;
  if not found then raise exception 'document not found' using errcode = 'P0002'; end if;

  if d.deleted_at is null then
    update public.documents set status = 'deleting', deleted_at = now() where id = d.id;
  end if;

  insert into public.redaction_tasks (owner_id, document_id, message_id, action)
  select d.owner_id, d.id, ms.message_id,
         case
           when exists (select 1 from public.segment_sources ss
                         where ss.message_id = ms.message_id and ss.document_id = d.id) then 'redact_cited_segments'
           when bool_or(ms.cited)
                and not exists (select 1 from public.message_segments sg where sg.message_id = ms.message_id)
                then 'redact_whole_message'
           else 'review_only'
         end
    from public.message_sources ms
   where ms.document_id = d.id
     and not exists (select 1 from public.messages mm where mm.id = ms.message_id and mm.fully_redacted)
   group by ms.message_id
  on conflict (document_id, message_id) do nothing;

  select * into v_job from public.processing_jobs where owner_id = d.owner_id and idempotency_key = 'forget:' || d.id::text for update;
  if not found then
    insert into public.processing_jobs (owner_id, job_type, target_id, idempotency_key, max_attempts, stage)
    values (d.owner_id, 'forget', d.id, 'forget:' || d.id::text, 20, 'tombstoned')
    returning * into v_job;
  elsif v_job.status in ('permanent_failure', 'cancelled') then
    -- Recovery: the document is still tombstoned, so the job must be able to run again. Only the retry state is
    -- reset; the last error and a revival counter stay in the record, and the Storage checkpoint is kept
    -- (deleting Storage files is idempotent).
    update public.processing_jobs
       set status = 'queued', attempt_count = 0, next_retry_at = now(), stage = 'revived',
           claim_token = null, locked_by = null, locked_until = null,
           checkpoint = checkpoint || jsonb_build_object(
             'revived_count', coalesce((checkpoint->>'revived_count')::int, 0) + 1,
             'revived_from', v_job.status, 'last_failure', v_job.last_error)
     where id = v_job.id
     returning * into v_job;
  end if;
  return v_job.id;
end; $$;

-- ---------------------------------------------------------------------
-- Overlap detection (internal helpers; the browser and backend never call them directly).
-- Idea: an answer that retrieved a deleted document but did not cite it may still have copied it.
-- We look for DISTINCTIVE verbatim runs: k consecutive words (default 6) that
--   * appear in the deleted document's chunks (or in the original text of an answer already known to be tainted),
--   * appear in NO other document of the same owner (so common phrases never count), and
--   * contain at least 3 non-filler words (so "of the and in to it" never counts).
-- An answer needs >= 2 such windows (a verbatim run of 7+ words, or two separate runs) to be redacted.
-- Honest limits: paraphrases and short facts (a bare number or name) are NOT detected; those answers are
-- kept and listed for the owner's review. Hyphenated or heavily punctuated text can also be missed.
-- Runs entirely inside Postgres so answer text never travels to the Worker.
-- ---------------------------------------------------------------------
create function public._stopwords() returns text[] language sql immutable set search_path = '' as $$
  select array['the','a','an','and','or','of','to','in','on','at','is','are','was','were','be','been','it','its',
    'this','that','these','those','for','with','as','by','from','not','but','if','so','than','then','there',
    'their','they','them','he','she','we','you','i','my','your','our','his','her','do','does','did','has','have',
    'had','will','would','can','could','should','may','might','which','who','what','when','where','how','also',
    'just','into','about','over','under','out','up','down','all','any','some','such',
    'ang','ng','sa','na','ay','mga','ito','iyon','ni','para','may','mayroon','hindi','po','ba','din','rin','lang',
    'naman','kung','kay','si','sina','nang','pa','pang','ko','mo','niya','namin','natin','nila','yung']::text[]
$$;

-- all k-word windows of a text that carry enough real content
create function public._windows(p_text text, p_k int) returns setof text
language plpgsql immutable set search_path = '' as $$
declare arr text[]; i int; win text[]; real_words int;
begin
  select coalesce(array_agg(lower(x.token) order by x.ord), '{}') into arr
    from pg_catalog.ts_parse('default', coalesce(p_text, '')) with ordinality as x(tokid, token, ord)
   where x.tokid not in (12, 9, 10, 11);           -- skip spaces/punctuation and the parts of hyphenated words
  for i in 1 .. coalesce(array_length(arr, 1), 0) - p_k + 1 loop
    win := arr[i : i + p_k - 1];
    select count(*) into real_words from unnest(win) u(w) where not (u.w = any (public._stopwords()));
    if real_words >= 3 then return next array_to_string(win, ' '); end if;
  end loop;
end $$;

-- the answer text with the characters of the deleted document's cited segments blanked out
create function public._mask_segments(p_message uuid, p_document uuid) returns text
language plpgsql stable security definer set search_path = '' as $$
declare txt text; r record; s int; e int;
begin
  select content into txt from public.messages where id = p_message;
  if txt is null then return ''; end if;
  for r in select distinct sg.start_offset, sg.end_offset
             from public.message_segments sg join public.segment_sources ss on ss.segment_id = sg.id
            where ss.message_id = p_message and ss.document_id = p_document loop
    s := least(r.start_offset, length(txt)); e := least(r.end_offset, length(txt));
    if e > s then txt := overlay(txt placing repeat(' ', e - s) from s + 1 for e - s); end if;
  end loop;
  return txt;
end $$;

create function public.overlap_hits(p_text text, p_document uuid, p_owner uuid, p_evidence text[] default '{}', p_k int default 6)
returns int language plpgsql stable security definer set search_path = '' as $$
declare w text; q tsquery; hits int := 0; ev text[] := '{}'; e text; hit boolean;
begin
  foreach e in array coalesce(p_evidence, '{}') loop
    ev := ev || array(select public._windows(e, p_k));
  end loop;
  for w in select distinct x from public._windows(p_text, p_k) x loop
    q := phraseto_tsquery('simple', w);
    continue when q::text = '';
    hit := (w = any (ev))
           or exists (select 1 from public.chunks c where c.document_id = p_document and c.fts @@ q);
    continue when not hit;
    -- another copy only counts if it SURVIVES: live and searchable (not tombstoned, not failed, not half-uploaded)
    continue when exists (select 1 from public.chunks c join public.documents od on od.id = c.document_id
                           where c.owner_id = p_owner and c.document_id <> p_document and c.fts @@ q
                             and od.deleted_at is null and od.status in ('ready','ready_keyword_only'));
    hits := hits + 1;
  end loop;
  return hits;
end $$;

-- Extension points. Migration 002 replaces these two so follow-up answers (built on a redacted answer)
-- are evaluated too. Here (001 alone) there is no context lineage, so they do nothing.
create function public._task_evidence(p_task uuid) returns text[]
language sql stable security definer set search_path = '' as $$ select '{}'::text[] $$;
create function public._extend_chain(p_document uuid) returns int
language sql security definer set search_path = '' as $$ select 0 $$;

-- COMPARE step. Decides, for every task, whether the answer must be redacted as a whole,
-- cut at the cited segments only, or kept and offered for review. Writes counts, never text.
-- Answers still being generated are skipped (deferred) and picked up by the next call.
create function public.evaluate_forget(p_document_id uuid, p_owner uuid, p_k int default 6, p_min_hits int default 2)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare d public.documents; t public.redaction_tasks; m public.messages;
        txt text; hits int; ev text[]; n_eval int := 0; round_eval int; n_new int; n_defer int := 0;
begin
  -- these two numbers decide what gets destroyed: p_min_hits = 0 would redact answers with no evidence at all
  if p_owner is null then raise exception 'owner id required' using errcode = '22023'; end if;
  if p_k is null or p_k not between 4 and 20 then
    raise exception 'p_k must be between 4 and 20 (got %)', p_k using errcode = '22023';
  end if;
  if p_min_hits is null or p_min_hits not between 1 and 20 then
    raise exception 'p_min_hits must be between 1 and 20 (got %)', p_min_hits using errcode = '22023';
  end if;
  select * into d from public.documents where id = p_document_id and owner_id = p_owner for update;
  if not found then
    -- finished earlier (retry): fine for the owner who owned it. A wrong owner must not learn anything.
    return jsonb_build_object('document', 'gone');
  end if;
  if d.deleted_at is null then raise exception 'document is not tombstoned' using errcode = '55000'; end if;
  perform public._lock_chains(d.id);

  loop
    round_eval := 0; n_defer := 0;
    for t in select * from public.redaction_tasks
              where document_id = d.id and evaluated_at is null and status = 'pending'
              order by depth, created_at for update loop
      select * into m from public.messages where id = t.message_id;
      if m.status in ('pending', 'processing') then n_defer := n_defer + 1; continue; end if;

      hits := null;
      if t.action <> 'redact_whole_message' then
        ev  := public._task_evidence(t.id);
        txt := case when t.action = 'redact_cited_segments' then public._mask_segments(m.id, d.id) else m.content end;
        hits := public.overlap_hits(txt, d.id, d.owner_id, ev, p_k);
      end if;

      update public.redaction_tasks set
        action = case when t.action <> 'redact_whole_message' and hits >= p_min_hits then 'redact_whole_message' else t.action end,
        status = case when t.action = 'review_only' and hits < p_min_hits then 'awaiting_review' else 'pending' end,
        overlap_hits = hits,
        evaluated_at = now()
      where id = t.id;
      round_eval := round_eval + 1;
    end loop;
    n_eval := n_eval + round_eval;
    n_new := public._extend_chain(d.id);
    exit when round_eval = 0 and n_new = 0;
  end loop;

  return jsonb_build_object('evaluated', n_eval, 'deferred', n_defer,
    'pending_redactions', (select count(*) from public.redaction_tasks where document_id = d.id and status = 'pending'),
    'awaiting_review',    (select count(*) from public.redaction_tasks where document_id = d.id and status = 'awaiting_review'));
end $$;

-- Replace an answer completely and remove ALL of its attribution, including attribution to other documents.
-- The caller has already locked the message and all its tasks via _lock_message_tasks (fixed lock order).
create function public._redact_whole(p_task uuid, p_by text) returns void
language plpgsql security definer set search_path = '' as $$
declare t public.redaction_tasks;
begin
  select * into t from public.redaction_tasks where id = p_task;
  update public.messages
     set content = '[Answer removed because it may contain information derived from a deleted source.]', redacted_at = now(), fully_redacted = true
   where id = t.message_id;
  delete from public.segment_sources where message_id = t.message_id;
  delete from public.message_segments where message_id = t.message_id;
  update public.message_sources set cited = false, citation_order = null where message_id = t.message_id;
  update public.redaction_tasks set action = 'redact_whole_message', status = 'done', done_at = now(), resolved_by = p_by
   where id = t.id;
  -- tasks from other deleted documents on the same answer are moot now
  update public.redaction_tasks set status = 'done', done_at = now(), resolved_by = p_by
   where message_id = t.message_id and id <> t.id and status in ('pending', 'awaiting_review');
end $$;

-- What the Worker needs to compute a cut: the CURRENT text, its hash, and the segments (ids and offsets only).
create function public.task_cut_input(p_task uuid, p_owner uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare t public.redaction_tasks; m public.messages;
begin
  select * into t from public.redaction_tasks where id = p_task and owner_id = p_owner;
  if not found then raise exception 'task not found' using errcode = 'P0002'; end if;
  select * into m from public.messages where id = t.message_id;
  return jsonb_build_object('content', m.content, 'content_hash', md5(m.content),
    'segments', coalesce((select jsonb_agg(jsonb_build_object('segment_id', sg.id, 'start', sg.start_offset, 'end', sg.end_offset,
        'cites_this_document', exists (select 1 from public.segment_sources ss where ss.segment_id = sg.id and ss.document_id = t.document_id),
        'cites_only_this_document', not exists (select 1 from public.segment_sources ss where ss.segment_id = sg.id and ss.document_id <> t.document_id))
        order by sg.ordinal) from public.message_segments sg where sg.message_id = m.id), '[]'::jsonb));
end $$;

-- A cut answer: p_new_content is what the Worker computed FROM the text it read via task_cut_input; p_expected_hash is that
-- text's hash. If the answer changed in between (another Forget cut it), the call is refused with 40001 and the Worker
-- must read again and recompute. Stale text can therefore never overwrite a newer cut.
-- p_remap = [{"segment_id":..,"start":..,"end":..}] must list EVERY segment that survives the cut, with in-range positions.
-- Whole-answer tasks ignore p_new_content: the placeholder is fixed so no text can leak through this call.
create function public.complete_redaction_task(p_task uuid, p_owner uuid, p_expected_hash text default null,
                                               p_new_content text default null, p_remap jsonb default '[]'::jsonb)
returns void language plpgsql security definer set search_path = '' as $$
declare t public.redaction_tasks; m public.messages; r jsonb; n_surv int; n_remap int; cutseg record;
begin
  t := public._lock_message_tasks(p_task);
  if t.owner_id is distinct from p_owner then raise exception 'task not found' using errcode = 'P0002'; end if;
  if t.status in ('done', 'dismissed') then return; end if;
  if t.status = 'awaiting_review' then
    raise exception 'task % awaits the owner''s review', p_task using errcode = '55000';
  end if;
  -- originals must stay intact until every comparison for this document has finished
  if exists (select 1 from public.redaction_tasks x where x.document_id = t.document_id and x.evaluated_at is null) then
    raise exception 'evaluate_forget has not finished for this document' using errcode = '55000';
  end if;

  if t.action = 'redact_whole_message' then
    perform public._redact_whole(t.id, 'system');
    return;
  end if;

  if p_new_content is null then
    raise exception 'task % needs the cut text', p_task using errcode = '22023';
  end if;
  select * into m from public.messages where id = t.message_id;
  if p_expected_hash is distinct from md5(m.content) then
    raise exception 'answer text changed since it was read: read it again with task_cut_input and recompute' using errcode = '40001';
  end if;

  -- surviving segments = those with a source other than this document
  select count(*) into n_surv from public.message_segments g where g.message_id = m.id
     and exists (select 1 from public.segment_sources x where x.segment_id = g.id and x.document_id <> t.document_id);
  if p_remap is null or jsonb_typeof(p_remap) <> 'array' then
    raise exception 'remap must be a JSON array' using errcode = '22023';
  end if;
  -- every entry well-formed: three integer fields, nothing missing (a missing field would make the range test NULL, not false)
  if exists (select 1 from jsonb_array_elements(p_remap) e
              where jsonb_typeof(e) <> 'object'
                 or e->>'segment_id' !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                 or e->>'start' !~ '^[0-9]{1,9}$' or e->>'end' !~ '^[0-9]{1,9}$') then
    raise exception 'remap entries must be {segment_id, start, end} with a uuid and non-negative integers' using errcode = '22023';
  end if;
  select count(*) into n_remap from jsonb_array_elements(p_remap);
  -- exactly the surviving set: no repeats, nothing missing, nothing extra, ranges inside the new text, and each range holds
  -- the SAME text the segment had before (a surviving citation must still point at the words it was written for)
  if n_remap <> n_surv
     or (select count(distinct e->>'segment_id') from jsonb_array_elements(p_remap) e) <> n_remap
     or exists (
       select 1 from jsonb_array_elements(p_remap) e
        where not exists (select 1 from public.message_segments g where g.id = (e->>'segment_id')::uuid and g.message_id = m.id
                            and exists (select 1 from public.segment_sources x where x.segment_id = g.id and x.document_id <> t.document_id))
           or (e->>'end')::int <= (e->>'start')::int or (e->>'end')::int > length(p_new_content)) then
    raise exception 'remap must list every surviving segment exactly once, inside the new text' using errcode = '22023';
  end if;
  if exists (
       select 1 from jsonb_array_elements(p_remap) e
         join public.message_segments g on g.id = (e->>'segment_id')::uuid
        where substr(p_new_content, (e->>'start')::int + 1, (e->>'end')::int - (e->>'start')::int)
              is distinct from substr(m.content, g.start_offset + 1, g.end_offset - g.start_offset)) then
    raise exception 'a surviving segment''s text changed: its new range must hold the same words' using errcode = '22023';
  end if;
  -- the passages being removed must really be gone from the new text
  for cutseg in select substr(m.content, g.start_offset + 1, g.end_offset - g.start_offset) as txt
              from public.message_segments g
             where g.message_id = m.id
               and exists (select 1 from public.segment_sources x where x.segment_id = g.id and x.document_id = t.document_id)
               and not exists (select 1 from public.segment_sources x where x.segment_id = g.id and x.document_id <> t.document_id) loop
    if length(cutseg.txt) >= 12 and position(cutseg.txt in p_new_content) > 0 then
      raise exception 'new text still contains a passage that must be removed' using errcode = '22023';
    end if;
  end loop;

  update public.messages set content = p_new_content, redacted_at = now() where id = t.message_id;
  delete from public.segment_sources where message_id = t.message_id and document_id = t.document_id;
  delete from public.message_segments sg
   where sg.message_id = t.message_id
     and not exists (select 1 from public.segment_sources ss where ss.segment_id = sg.id);
  for r in select * from jsonb_array_elements(p_remap) loop
    update public.message_segments
       set start_offset = (r->>'start')::int, end_offset = (r->>'end')::int
     where id = (r->>'segment_id')::uuid and message_id = t.message_id;
  end loop;
  update public.redaction_tasks set status = 'done', done_at = now(), resolved_by = 'system' where id = t.id;
end $$;

-- One-tap review actions, callable by the signed-in owner (checked against the JWT inside).
create function public.review_remove_answer(p_task uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare t public.redaction_tasks;
begin
  begin
    t := public._lock_message_tasks(p_task);
  exception when sqlstate 'P0002' then
    raise exception 'task not found' using errcode = 'P0002';
  end;
  if t.owner_id is distinct from auth.uid() then
    raise exception 'task not found' using errcode = 'P0002';
  end if;
  if t.status = 'done' and t.resolved_by = 'user' then return; end if;      -- repeat tap = no-op
  if t.status <> 'awaiting_review' then raise exception 'task is not awaiting review' using errcode = '55000'; end if;
  perform public._redact_whole(t.id, 'user');
end $$;

create function public.review_keep_answer(p_task uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare t public.redaction_tasks;
begin
  begin
    t := public._lock_message_tasks(p_task);
  exception when sqlstate 'P0002' then
    raise exception 'task not found' using errcode = 'P0002';
  end;
  if t.owner_id is distinct from auth.uid() then
    raise exception 'task not found' using errcode = 'P0002';
  end if;
  if t.status = 'dismissed' then return; end if;
  if t.status <> 'awaiting_review' then raise exception 'task is not awaiting review' using errcode = '55000'; end if;
  update public.redaction_tasks set status = 'dismissed', done_at = now(), resolved_by = 'user' where id = t.id;
end $$;

-- Aggregate outcomes only: counts per deleted document. No text, no titles. Backend/service role only.
create view public.forget_report with (security_invoker = true) as
select owner_id, document_id,
       count(*)                                                                                                   as answers_affected,
       count(*) filter (where origin = 'retrieved' and action = 'redact_cited_segments' and resolved_by is distinct from 'user') as cut_cited_segments,
       count(*) filter (where origin = 'retrieved' and action = 'redact_whole_message'  and resolved_by is distinct from 'user') as redacted_whole_retrieved,
       count(*) filter (where origin = 'derived'   and action = 'redact_whole_message'  and resolved_by is distinct from 'user') as redacted_whole_derived,
       count(*) filter (where status = 'awaiting_review' or status = 'dismissed' or (status = 'done' and resolved_by = 'user')) as flagged_total,
       count(*) filter (where status = 'awaiting_review' and origin = 'retrieved')                                 as flagged_open_retrieved,
       count(*) filter (where status = 'awaiting_review' and origin = 'derived')                                   as flagged_open_derived,
       count(*) filter (where status = 'done' and resolved_by = 'user')                                            as review_removed,
       count(*) filter (where status = 'dismissed')                                                                as review_kept,
       count(*) filter (where evaluated_at is null)                                                                as not_yet_evaluated
  from public.redaction_tasks
 group by owner_id, document_id;

-- The Worker calls this ONLY after the Storage API confirmed the files are gone (OK, or "not found").
-- Fenced by the job lease: a Worker that lost the lease cannot record anything. SQL cannot see Storage; this is the
-- durable record that the step happened, not proof.
create function public.mark_storage_purged(p_job uuid, p_token uuid) returns boolean
language plpgsql security definer set search_path = '' as $$
declare jj public.processing_jobs;
begin
  select * into jj from public.processing_jobs where id = p_job for update;
  if not found or jj.claim_token is distinct from p_token or jj.status <> 'processing'
     or jj.job_type <> 'forget' or jj.locked_until is null or jj.locked_until <= clock_timestamp() then
    return false;
  end if;
  if not exists (select 1 from public.documents where id = jj.target_id and owner_id = jj.owner_id and deleted_at is not null) then
    raise exception 'document is not tombstoned' using errcode = '55000';
  end if;
  update public.processing_jobs set storage_purged_at = coalesce(storage_purged_at, now()) where id = jj.id;
  return true;
end $$;

create function public.finish_forget(p_document_id uuid, p_owner uuid, p_job_id uuid, p_token uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare d public.documents; j public.processing_jobs;
begin
  if p_owner is null or p_job_id is null or p_token is null then
    raise exception 'owner, job id and lease token are required' using errcode = '22023';
  end if;

  -- Keep the same document -> job lock order as begin_forget(). The lease is
  -- checked only after the job row is locked, using wall-clock time.
  select * into d from public.documents
   where id = p_document_id and owner_id = p_owner for update;
  if not found then return; end if;
  if d.deleted_at is null then
    raise exception 'document is not tombstoned' using errcode = '55000';
  end if;

  select * into j from public.processing_jobs where id = p_job_id for update;
  if not found
     or j.owner_id is distinct from p_owner
     or j.target_id is distinct from d.id
     or j.job_type <> 'forget'
     or j.status <> 'processing'
     or j.claim_token is distinct from p_token
     or j.locked_until is null
     or j.locked_until <= clock_timestamp() then
    raise exception 'Forget job lease is missing, expired, or no longer owned' using errcode = '55000';
  end if;
  if j.storage_purged_at is null then
    raise exception 'Storage deletion has not been recorded for this document (mark_storage_purged)' using errcode = '55000';
  end if;
  if exists (select 1 from public.redaction_tasks where document_id = d.id and status = 'pending') then
    raise exception 'redaction tasks still pending' using errcode = '55000';
  end if;

  delete from public.segment_sources where document_id = d.id;
  delete from public.message_sources where document_id = d.id;
  delete from public.documents where id = d.id;           -- cascades chunks, vectors, contents, links
end; $$;

-- =====================================================================
-- ACCESS: table grants + Row Level Security
-- =====================================================================

revoke all on all tables in schema public from anon, authenticated;

alter table public.documents           enable row level security;
alter table public.document_contents   enable row level security;
alter table public.chunks              enable row level security;
alter table public.chunk_embeddings    enable row level security;
alter table public.workspaces          enable row level security;
alter table public.workspace_documents enable row level security;
alter table public.processing_jobs     enable row level security;
alter table public.conversations       enable row level security;
alter table public.messages            enable row level security;
alter table public.message_sources     enable row level security;
alter table public.message_segments    enable row level security;
alter table public.segment_sources     enable row level security;
alter table public.redaction_tasks     enable row level security;

-- read-only for the browser
do $$
declare t text;
begin
  foreach t in array array['documents','document_contents','chunks','workspaces','workspace_documents',
                           'processing_jobs','conversations','messages','message_sources','message_segments','segment_sources']
  loop
    execute format('grant select on public.%I to authenticated', t);
    -- chunks and extracted text of a document that is being forgotten are hidden from the browser at once
    execute format('create policy %I on public.%I for select to authenticated using (owner_id = (select auth.uid())%s)', t || '_sel', t,
      case when t in ('chunks','document_contents')
           then format(' and exists (select 1 from public.documents d where d.id = %I.document_id and d.deleted_at is null)', t)
           else '' end);
  end loop;
end $$;
-- chunk_embeddings: RLS on, no browser access at all.
-- redaction_tasks: the browser sees ONLY its own review items (kept answers awaiting a decision), and only ids/labels.
grant select (id, message_id, action, origin, status, created_at) on public.redaction_tasks to authenticated;
create policy redaction_tasks_review_sel on public.redaction_tasks for select to authenticated
  using (owner_id = (select auth.uid()) and status = 'awaiting_review');

-- documents: create (as 'uploading'), rename, limited status moves. No delete (Forget is backend-only).
grant insert on public.documents to authenticated;
grant update (title, status, status_detail) on public.documents to authenticated;
create policy documents_ins on public.documents for insert to authenticated
  with check (owner_id = (select auth.uid()) and status = 'uploading' and deleted_at is null);
create policy documents_upd on public.documents for update to authenticated
  using (owner_id = (select auth.uid()) and deleted_at is null)
  with check (owner_id = (select auth.uid()) and deleted_at is null);

-- chunks and document_contents: browser writes them only while the document is being prepared
grant insert, delete on public.chunks, public.document_contents to authenticated;
create policy chunks_ins on public.chunks for insert to authenticated
  with check (owner_id = (select auth.uid()) and exists (
    select 1 from public.documents d where d.id = chunks.document_id and d.owner_id = (select auth.uid())
      and d.status in ('extracting','indexing')));
create policy chunks_del on public.chunks for delete to authenticated
  using (owner_id = (select auth.uid()) and exists (
    select 1 from public.documents d where d.id = chunks.document_id and d.owner_id = (select auth.uid())
      and d.status in ('extracting','indexing')));
create policy document_contents_ins on public.document_contents for insert to authenticated
  with check (owner_id = (select auth.uid()) and exists (
    select 1 from public.documents d where d.id = document_contents.document_id and d.owner_id = (select auth.uid())
      and d.status in ('extracting','indexing')));
create policy document_contents_del on public.document_contents for delete to authenticated
  using (owner_id = (select auth.uid()) and exists (
    select 1 from public.documents d where d.id = document_contents.document_id and d.owner_id = (select auth.uid())
      and d.status in ('extracting','indexing')));

-- workspaces and links: full control by the owner (deleting a workspace with conversations is blocked by RESTRICT)
grant insert, update, delete on public.workspaces to authenticated;
grant insert, update (sort_order), delete on public.workspace_documents to authenticated;
create policy workspaces_ins on public.workspaces for insert to authenticated with check (owner_id = (select auth.uid()));
create policy workspaces_upd on public.workspaces for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy workspaces_del on public.workspaces for delete to authenticated using (owner_id = (select auth.uid()));
create policy workspace_documents_ins on public.workspace_documents for insert to authenticated with check (owner_id = (select auth.uid()));
create policy workspace_documents_upd on public.workspace_documents for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy workspace_documents_del on public.workspace_documents for delete to authenticated using (owner_id = (select auth.uid()));

-- conversations: create, rename/end, delete
grant insert (id, owner_id, workspace_id, title, session_status), delete on public.conversations to authenticated;
grant update (title, session_status) on public.conversations to authenticated;
create policy conversations_ins on public.conversations for insert to authenticated with check (owner_id = (select auth.uid()));
create policy conversations_upd on public.conversations for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy conversations_del on public.conversations for delete to authenticated using (owner_id = (select auth.uid()));

-- messages: the browser may only post a plain, pending USER message. Answers/system messages are backend-written.
grant insert on public.messages to authenticated;
create policy messages_ins_user on public.messages for insert to authenticated
  with check (owner_id = (select auth.uid()) and role = 'user' and status = 'pending'
              and provider is null and model is null and usage is null and error is null
              and redacted_at is null and fully_redacted = false and in_reply_to is null);

grant select on public.forget_report to service_role;

-- =====================================================================
-- KEYWORD SEARCH (runs as the caller, so RLS applies)
-- scope: 'workspace' | 'vault' | 'workspace_plus_vault'
--   workspace_plus_vault = whole Vault with a 1.25x ranking boost for the workspace's documents
-- =====================================================================
create function public.search_chunks_keyword(
  query_text     text,
  scope          text default 'vault',
  p_workspace_id uuid default null,
  match_count    int  default 8
)
returns table (
  chunk_id uuid, document_id uuid, ordinal int, page_start int, page_end int,
  heading_path text, content text, rank real
)
language plpgsql stable security invoker set search_path = public as $$
declare tsq tsquery;
begin
  if scope = 'approved_memories_only' then
    raise exception 'approved_memories_only is served by the memory feature, not document search' using errcode = '0A000';
  end if;
  if scope not in ('workspace','vault','workspace_plus_vault') then
    raise exception 'unsupported retrieval scope: %', scope using errcode = '22023';
  end if;
  if scope in ('workspace','workspace_plus_vault') and p_workspace_id is null then
    raise exception 'scope % needs a workspace id', scope using errcode = '22023';
  end if;
  -- a supplied workspace id must be one this caller can see (RLS), in every scope
  if p_workspace_id is not null and not exists (select 1 from public.workspaces w where w.id = p_workspace_id) then
    raise exception 'workspace not found' using errcode = '22023';
  end if;

  tsq := websearch_to_tsquery('simple', query_text);
  if tsq::text = '' then return; end if;

  return query
    select c.id, c.document_id, c.ordinal, c.page_start, c.page_end, c.heading_path, c.content,
           (ts_rank_cd(c.fts, tsq)
              * case when scope = 'workspace_plus_vault' and wd.document_id is not null then 1.25 else 1.0 end)::real as rank
    from public.chunks c
    join public.documents d on d.id = c.document_id
    left join public.workspace_documents wd
           on wd.document_id = c.document_id and wd.workspace_id = p_workspace_id
    where c.fts @@ tsq
      and d.deleted_at is null
      and d.status in ('ready','ready_keyword_only')
      and (scope in ('vault','workspace_plus_vault') or wd.document_id is not null)
    order by 8 desc
    limit least(greatest(match_count, 1), 30);
end; $$;

-- FUNCTION PRIVILEGES. Supabase's default privileges give anon, authenticated AND service_role EXECUTE on every new
-- function in public, so naming only a few roles to revoke from is not enough. Revoke from everyone, then grant exactly
-- what each role needs. (Assumes a blank project: this removes EXECUTE from every function in schema public.)
revoke execute on all functions in schema public from public, anon, authenticated, service_role;
grant execute on function
  public.claim_job(text, interval, text[]),
  public.checkpoint_job(uuid, uuid, text, jsonb, interval),
  public.complete_job(uuid, uuid),
  public.fail_job(uuid, uuid, text, boolean),
  public.begin_forget(uuid, uuid),
  public.evaluate_forget(uuid, uuid, int, int),
  public.task_cut_input(uuid, uuid),
  public.complete_redaction_task(uuid, uuid, text, text, jsonb),
  public.mark_storage_purged(uuid, uuid),
  public.finish_forget(uuid, uuid, uuid, uuid)
  to service_role;
-- the one-tap review actions and search are the only functions the browser may call (owner-checked inside / RLS applies)
grant execute on function public.review_remove_answer(uuid), public.review_keep_answer(uuid),
                          public.search_chunks_keyword(text, text, uuid, int) to authenticated;

-- =====================================================================
-- STORAGE: private bucket, verified (not assumed), one folder per user
-- =====================================================================
do $$
declare b record; p record;
begin
  select * into b from storage.buckets where id = 'vault';
  if not found then
    insert into storage.buckets (id, name, public, file_size_limit) values ('vault', 'vault', false, 26214400);
  else
    if b.public then
      raise exception 'bucket "vault" already exists and is PUBLIC. Fix or delete it in the dashboard, then re-run.';
    end if;
    if b.file_size_limit is distinct from 26214400 then
      raise exception 'bucket "vault" already exists with file_size_limit % (expected 26214400). Fix it, then re-run.', b.file_size_limit;
    end if;
  end if;

  -- any policy we did not write could silently widen access to storage.objects
  for p in select policyname from pg_policies where schemaname = 'storage' and tablename = 'objects' loop
    raise exception 'unexpected storage policy "%": review it before continuing', p.policyname;
  end loop;
end $$;

-- Browser can read its own files and upload new ones at a well-formed path. No update/delete from the browser:
-- overwriting or removing files is a backend job (Forget must use the Storage API).
-- Files are readable/uploadable only while their document is live: once Forget tombstones a document, the browser can
-- neither read its file nor re-upload one to the same key (an upload in flight when Forget starts would otherwise leave
-- an orphan file after the document row is gone).
create policy vault_select_own on storage.objects for select to authenticated
  using (bucket_id = 'vault' and (storage.foldername(name))[1] = (select auth.uid())::text
    and exists (select 1 from public.documents d where d.owner_id = (select auth.uid()) and d.deleted_at is null
                and d.id::text = substring(name from '/(?:original|extracted)/([0-9a-f-]{36})\.[a-z0-9]{1,8}$')));
create policy vault_insert_own on storage.objects for insert to authenticated
  with check (bucket_id = 'vault'
    and name ~ ('^' || (select auth.uid())::text || '/(original|extracted)/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.[a-z0-9]{1,8}$')
    and exists (select 1 from public.documents d where d.owner_id = (select auth.uid()) and d.deleted_at is null
                and d.id::text = substring(name from '/(?:original|extracted)/([0-9a-f-]{36})\.[a-z0-9]{1,8}$')));

-- Orphan sweep support (backend only). Lists vault files whose document row no longer exists: the leftover of an upload that
-- was in flight when Forget deleted the document (policies cannot lock the document row, so this race cannot be closed in SQL).
-- SQL only NAMES candidates. The Worker deletes them through the Storage API (deleting storage.objects rows in SQL would leave
-- the bytes behind), then calls this again; an empty list means the sweep is done. Safe to repeat.
-- A file is listed only if ALL hold: bucket 'vault'; name is exactly <owner uuid>/(original|extracted)/<doc uuid>.<ext>;
-- no documents row with that id AND that owner (live OR tombstoned: a tombstoned document is the Forget job's business);
-- older than p_min_age (default 1 hour, never under 10 minutes). Files with any other name are never listed or touched.
create function public.orphan_vault_objects(p_min_age interval default interval '1 hour', p_limit int default 200)
returns table (object_name text, owner_id uuid, document_id uuid, created_at timestamptz)
language plpgsql stable security definer set search_path = '' as $$
begin
  if p_min_age is null or p_min_age < interval '10 minutes' then
    raise exception 'p_min_age must be at least 10 minutes' using errcode = '22023';
  end if;
  if p_limit is null or p_limit not between 1 and 1000 then
    raise exception 'p_limit must be between 1 and 1000' using errcode = '22023';
  end if;
  return query
    select o.name, o.o_owner, o.o_doc, o.created_at
      from (select x.name, x.created_at,
                   substring(x.name from '^([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/')::uuid as o_owner,
                   substring(x.name from '/(?:original|extracted)/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.[a-z0-9]{1,8}$')::uuid as o_doc
              from storage.objects x
             where x.bucket_id = 'vault'
               and x.name ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/(original|extracted)/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.[a-z0-9]{1,8}$'
               and x.created_at < now() - p_min_age) o
     where not exists (select 1 from public.documents d where d.id = o.o_doc and d.owner_id = o.o_owner)
     order by o.created_at, o.name
     limit p_limit;
end $$;
-- defined after the blanket revoke above, so it gets its own (default privileges would otherwise open it to anon/authenticated)
revoke all on function public.orphan_vault_objects(interval, int) from public, anon, authenticated, service_role;
grant execute on function public.orphan_vault_objects(interval, int) to service_role;

commit;

-- ===== 002_message_context.sql =====
-- =====================================================================
-- Personal Notebook - Migration 002: answer-on-answer lineage + conversation history
-- STATUS: PROPOSED. Apply AFTER 001 and BEFORE the first AI answer is generated
-- (context cannot be reconstructed afterwards). Tested only on a local scratch Postgres.
--
-- What this adds:
--   message_context ........ the earlier messages that were ACTUALLY put into each answer's prompt (ids only)
--   conversations.history_exchanges  how many past exchanges go into a prompt (default 2, 0-10)
--   select_history() ....... which exchanges those are; independent of retrieval scope and retrieved passages
--   record_message_context() backend call that records what went into the prompt
--   _extend_chain / _task_evidence (replace the empty versions from 001) so Forget also evaluates
--       follow-up answers that were built on a redacted answer:
--         copied text  -> redacted as a whole
--         no overlap   -> kept and offered for review
--       Only answers that are actually redacted spread taint further, so a long chat is not wiped.
-- =====================================================================

begin;

do $$
begin
  if to_regclass('public.redaction_tasks') is null or to_regprocedure('public.evaluate_forget(uuid,uuid,int,int)') is null then
    raise exception 'migration 001 (revised) must be applied first';
  end if;
end $$;

-- ---------- "context was recorded" is a fact of its own ----------
-- An empty prompt context (first question of a chat) is a real recorded state but has no message_context rows, so the rows
-- alone cannot tell "never recorded" from "recorded as empty". This marker does. Set only by record_message_context().
alter table public.messages add column context_recorded_at timestamptz;

-- ---------- configurable history length (per conversation; the backend default is 2) ----------
alter table public.conversations
  add column history_exchanges int not null default 2 check (history_exchanges between 0 and 10);
grant update (history_exchanges) on public.conversations to authenticated;

-- ---------- message_context ----------
create table public.message_context (
  message_id         uuid not null,          -- the generated answer
  context_message_id uuid not null,          -- an earlier message that was in its prompt
  conversation_id    uuid not null,
  owner_id           uuid not null default auth.uid() references auth.users(id) on delete cascade,
  position           int  not null check (position >= 0),
  created_at         timestamptz not null default now(),
  primary key (message_id, context_message_id),
  constraint message_context_position_uq unique (message_id, position),
  constraint message_context_not_self check (message_id <> context_message_id),
  foreign key (message_id, conversation_id)         references public.messages(id, conversation_id) on delete cascade,
  foreign key (context_message_id, conversation_id) references public.messages(id, conversation_id) on delete cascade,
  foreign key (message_id, owner_id)                references public.messages(id, owner_id) on delete cascade,
  foreign key (context_message_id, owner_id)        references public.messages(id, owner_id) on delete cascade
);
create index message_context_ctx_idx on public.message_context (context_message_id);

alter table public.message_context enable row level security;
revoke all on public.message_context from anon, authenticated;   -- backend only; RLS on with no policies

-- Only generated answers have context; context must be older; and an answer that is awaiting redaction OR awaiting the
-- owner's review may not be fed into a NEW prompt. Pending: that would spread the very text being removed.
-- Awaiting review: the answer might still be removed by the owner later, and anything built on it in the meantime
-- would escape Forget; it is quarantined until the owner decides (keep -> usable again, remove -> placeholder).
create function public.check_message_context() returns trigger
language plpgsql security definer set search_path = '' as $$
declare a public.messages; c public.messages;
begin
  select * into a from public.messages where id = new.message_id;
  select * into c from public.messages where id = new.context_message_id;
  if a.role <> 'assistant' then
    raise exception 'only assistant answers record context' using errcode = '23514';
  end if;
  if c.created_at > a.created_at then
    raise exception 'context message must not be newer than the answer' using errcode = '23514';
  end if;
  if exists (select 1 from public.redaction_tasks rt where rt.message_id = c.id and rt.status in ('pending', 'awaiting_review')) then
    raise exception 'message % is awaiting redaction or review and cannot be used as context', c.id using errcode = '55000';
  end if;
  return new;
end $$;
create trigger message_context_check before insert on public.message_context
  for each row execute function public.check_message_context();

-- (rows that predate the marker count as recorded)
update public.messages m set context_recorded_at = now()
 where context_recorded_at is null and exists (select 1 from public.message_context c where c.message_id = m.id);

-- Backend records exactly what it put in the prompt. p_context is in prompt order.
-- Rules (the list is a fact about one prompt, so it is not editable after the fact):
--   * the same list again                      -> no-op (safe retry)
--   * first recording for this answer          -> stored
--   * a DIFFERENT list while the answer is still pending/processing -> replaces the old list atomically
--     (all old rows removed, new rows numbered from 0: no stale positions, no leftovers)
--   * a different list once the answer is completed/failed/...      -> refused (SQLSTATE NB001), also when the
--     recorded list was EMPTY (the marker messages.context_recorded_at remembers that a recording happened)
--   * nulls, duplicates, the answer itself in the list              -> refused
-- The conversation lock is taken SHARED; Forget takes it exclusively, so recording and Forget evaluation never interleave.
create function public.record_message_context(p_message uuid, p_context uuid[]) returns int
language plpgsql security definer set search_path = '' as $$
declare m public.messages; i int; existing uuid[]; want uuid[] := coalesce(p_context, '{}'::uuid[]);
begin
  select * into m from public.messages where id = p_message;
  if not found then raise exception 'message not found' using errcode = 'P0002'; end if;
  perform pg_advisory_xact_lock_shared(hashtextextended(m.conversation_id::text, 7));
  select * into m from public.messages where id = p_message for update;     -- serialises two recordings of one answer
  if not found then raise exception 'message not found' using errcode = 'P0002'; end if;

  if m.role <> 'assistant' then
    raise exception 'only assistant answers may record context' using errcode = '23514';
  end if;

  if exists (select 1 from unnest(want) u where u is null) then
    raise exception 'context list contains a null id' using errcode = '22023';
  end if;
  if (select count(distinct u) from unnest(want) u) <> coalesce(array_length(want, 1), 0) then
    raise exception 'context list contains a duplicate id' using errcode = '22023';
  end if;
  if m.id = any (want) then raise exception 'an answer cannot be its own context' using errcode = '22023'; end if;

  existing := coalesce((select array_agg(context_message_id order by position) from public.message_context where message_id = m.id), '{}'::uuid[]);
  -- recorded = the marker OR any row (rows can predate the marker); an empty list counts once the marker is set
  if m.context_recorded_at is not null or cardinality(existing) > 0 then
    if existing = want then
      if m.context_recorded_at is null then update public.messages set context_recorded_at = now() where id = m.id; end if;
      return coalesce(array_length(want, 1), 0);
    end if;
    if m.status not in ('pending', 'processing') then
      raise exception 'context of answer % was already recorded and cannot change after generation' , m.id using errcode = 'NB001';
    end if;
    delete from public.message_context where message_id = m.id;
  end if;
  for i in 1 .. coalesce(array_length(want, 1), 0) loop
    insert into public.message_context (message_id, context_message_id, conversation_id, owner_id, position)
    values (m.id, want[i], m.conversation_id, m.owner_id, i - 1);
  end loop;
  update public.messages set context_recorded_at = coalesce(context_recorded_at, now()) where id = m.id;
  return coalesce(array_length(want, 1), 0);
end $$;

-- The last N COMPLETE exchanges before p_message (a user message): a user message plus its completed reply.
-- N = conversations.history_exchanges unless p_limit overrides it. Looks at nothing but the conversation:
-- retrieval scope and retrieved passages cannot change the result. Exchanges whose answer is awaiting
-- redaction or the owner's review are skipped (they cannot be used as context).
create function public.select_history(p_message uuid, p_limit int default null)
returns table (message_id uuid, role text, "position" int)
language plpgsql stable security definer set search_path = '' as $$
declare m public.messages; n int;
begin
  select * into m from public.messages where id = p_message;
  if not found then raise exception 'message not found' using errcode = 'P0002'; end if;
  n := coalesce(p_limit, (select history_exchanges from public.conversations where id = m.conversation_id));
  return query
    with ex as (
      select u.id as u_id, a.id as a_id, a.created_at as a_at
        from public.messages a
        join public.messages u on u.id = a.in_reply_to and u.role = 'user'
       where a.conversation_id = m.conversation_id and a.role = 'assistant' and a.status = 'completed'
         and a.id <> m.id and a.created_at < m.created_at
         and not exists (select 1 from public.redaction_tasks rt where rt.message_id = a.id and rt.status in ('pending', 'awaiting_review'))
       order by a.created_at desc, a.id desc
       limit greatest(n, 0)),
    flat as (select u_id as mid, 'user'::text as r, a_at, 0 as o from ex
             union all select a_id, 'assistant', a_at, 1 from ex)
    select f.mid, f.r, (row_number() over (order by f.a_at, f.o))::int from flat f order by 3;
end $$;

-- ---------- Forget: follow the context chain ----------
-- Evidence for a follow-up answer = the ORIGINAL text of the upstream redacted answers it was built on
-- (cited segments for a cut answer, the whole text for a wholly redacted one). Redaction has not happened
-- yet at this point: complete_redaction_task refuses to run before evaluate_forget has finished.
create or replace function public._task_evidence(p_task uuid) returns text[]
language plpgsql stable security definer set search_path = '' as $$
declare t public.redaction_tasks; ev text[] := '{}'; r record;
begin
  select * into t from public.redaction_tasks where id = p_task;
  for r in
    select up.action, up.message_id as up_msg
      from public.message_context mc
      join public.redaction_tasks up on up.message_id = mc.context_message_id and up.document_id = t.document_id
     where mc.message_id = t.message_id and up.id <> t.id and up.evaluated_at is not null
       and up.action in ('redact_cited_segments', 'redact_whole_message')
  loop
    if r.action = 'redact_whole_message' then
      ev := ev || (select content from public.messages where id = r.up_msg);
    else
      ev := ev || coalesce((
        select string_agg(substr(m.content, sg.start_offset + 1, sg.end_offset - sg.start_offset), ' ')
          from public.message_segments sg
          join public.segment_sources ss on ss.segment_id = sg.id
          join public.messages m on m.id = sg.message_id
         where sg.message_id = r.up_msg and ss.document_id = t.document_id), '');
    end if;
  end loop;
  return ev;
end $$;

-- New tasks for answers whose prompt contained an answer that is being redacted.
create or replace function public._extend_chain(p_document uuid) returns int
language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  with new_tasks as (
    insert into public.redaction_tasks (owner_id, document_id, message_id, action, origin, depth)
    select mc.owner_id, p_document, mc.message_id, 'review_only', 'derived', max(up.depth) + 1
      from public.message_context mc
      join public.redaction_tasks up
        on up.message_id = mc.context_message_id and up.document_id = p_document
       and up.evaluated_at is not null and up.action in ('redact_cited_segments', 'redact_whole_message')
      join public.messages m on m.id = mc.message_id and not m.fully_redacted
     group by mc.owner_id, mc.message_id
    on conflict (document_id, message_id) do nothing
    returning 1)
  select count(*) into n from new_tasks;
  return n;
end $$;

-- Supabase's default privileges give anon, authenticated AND service_role EXECUTE on new functions: revoke from all four
-- by name, then grant only what the Worker needs. The helpers and the trigger function stay callable by nobody.
revoke execute on function
  public.check_message_context(), public.record_message_context(uuid, uuid[]), public.select_history(uuid, int),
  public._task_evidence(uuid), public._extend_chain(uuid)
  from public, anon, authenticated, service_role;
grant execute on function public.record_message_context(uuid, uuid[]), public.select_history(uuid, int) to service_role;


-- Propagate an owner's explicit review removal through every answer that used it as prompt context.
-- The message_context graph is acyclic (context must predate the answer) and remains after document deletion.
create function public._redact_review_descendants(p_root_task uuid) returns int
language plpgsql security definer set search_path = '' as $$
declare root public.redaction_tasks; v_msg uuid; v_task uuid; v_redacted boolean; v_depth int; n int := 0;
begin
  select * into root from public.redaction_tasks where id = p_root_task;
  if not found then raise exception 'task not found' using errcode = 'P0002'; end if;

  -- Serialize context recording and all Forget chain work in this conversation.
  perform pg_advisory_xact_lock(hashtextextended(
    (select conversation_id::text from public.messages where id = root.message_id), 7));

  -- Lock every descendant message in a stable order before changing any of them.
  for v_msg in
    with recursive walk(message_id, depth, path) as (
      select mc.message_id, 1, array[root.message_id, mc.message_id]
        from public.message_context mc
       where mc.context_message_id = root.message_id and mc.owner_id = root.owner_id
      union all
      select mc.message_id, w.depth + 1, w.path || mc.message_id
        from walk w
        join public.message_context mc on mc.context_message_id = w.message_id
       where mc.owner_id = root.owner_id and not mc.message_id = any(w.path)
    )
    select distinct message_id from walk order by message_id
  loop
    perform 1 from public.messages where id = v_msg for update;
  end loop;

  -- Every descendant is conservatively removed: its prompt included an answer
  -- the owner has now explicitly removed. Keep durable, document-independent
  -- audit tasks even if finish_forget already deleted the source document.
  for v_msg, v_depth in
    with recursive walk(message_id, depth, path) as (
      select mc.message_id, 1, array[root.message_id, mc.message_id]
        from public.message_context mc
       where mc.context_message_id = root.message_id and mc.owner_id = root.owner_id
      union all
      select mc.message_id, w.depth + 1, w.path || mc.message_id
        from walk w
        join public.message_context mc on mc.context_message_id = w.message_id
       where mc.owner_id = root.owner_id and not mc.message_id = any(w.path)
    )
    select message_id, min(depth) from walk group by message_id order by message_id
  loop
    select fully_redacted into v_redacted from public.messages where id = v_msg;
    if not coalesce(v_redacted, true) then
      insert into public.redaction_tasks
        (owner_id, document_id, message_id, action, origin, depth, status, evaluated_at)
      values
        (root.owner_id, root.document_id, v_msg, 'redact_whole_message', 'derived',
         v_depth, 'pending', clock_timestamp())
      on conflict (document_id, message_id) do update
        set action = 'redact_whole_message',
            origin = 'derived',
            depth = excluded.depth,
            status = 'pending',
            evaluated_at = clock_timestamp(),
            done_at = null,
            resolved_by = null
      returning id into v_task;

      perform public._redact_whole(v_task, 'system');
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;

-- Replace the original review action so its graph lock is acquired before
-- locking the root message, then propagate removal atomically.
create or replace function public.review_remove_answer(p_task uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare t public.redaction_tasks; v_conversation uuid;
begin
  select m.conversation_id into v_conversation
    from public.redaction_tasks rt join public.messages m on m.id = rt.message_id
   where rt.id = p_task;
  if v_conversation is null then raise exception 'task not found' using errcode = 'P0002'; end if;
  perform pg_advisory_xact_lock(hashtextextended(v_conversation::text, 7));

  begin
    t := public._lock_message_tasks(p_task);
  exception when sqlstate 'P0002' then
    raise exception 'task not found' using errcode = 'P0002';
  end;
  if t.owner_id is distinct from auth.uid() then
    raise exception 'task not found' using errcode = 'P0002';
  end if;
  if t.status = 'done' and t.resolved_by = 'user' then return; end if;
  if t.status <> 'awaiting_review' then
    raise exception 'task is not awaiting review' using errcode = '55000';
  end if;

  perform public._redact_whole(t.id, 'user');
  perform public._redact_review_descendants(t.id);
end $$;


revoke all on function public._redact_review_descendants(uuid) from public, anon, authenticated, service_role;

commit;

-- ===== helpers.sql =====
create schema t;
create table t.ids(name text primary key, id uuid not null);
create table t.kv(k text primary key, v text, v2 text);
create table t.results(n serial, label text, pass boolean, detail text);
create function t.id(p text) returns uuid language plpgsql as $$
declare v uuid; begin
  select id into v from t.ids where name=p;
  if v is null then v := gen_random_uuid(); insert into t.ids values (p, v); end if;
  return v; end $$;
create function t.sub(s text) returns text language plpgsql as $$
declare m text[]; r text := s; begin
  for m in select regexp_matches(s, '\{([A-Za-z0-9_]+)\}', 'g') loop
    r := replace(r, '{'||m[1]||'}', t.id(m[1])::text);
  end loop; return r; end $$;
create function t.run(p_role text, p_user text, p_sql text) returns text language plpgsql as $$
declare err text; s text := t.sub(p_sql); u uuid := case when p_user is null then null else t.id(p_user) end; begin
  perform set_config('request.jwt.claim.sub', coalesce(u::text,''), true);
  execute 'set local role '||quote_ident(p_role);
  begin execute s; err := null;
  exception when others then err := sqlstate||': '||sqlerrm; end;
  reset role; return err; end $$;
create function t.q(p_role text, p_user text, p_sql text) returns text language plpgsql as $$
declare v text; s text := t.sub(p_sql); u uuid := case when p_user is null then null else t.id(p_user) end; begin
  perform set_config('request.jwt.claim.sub', coalesce(u::text,''), true);
  execute 'set local role '||quote_ident(p_role);
  begin execute s into v; exception when others then v := 'ERR '||sqlstate||': '||sqlerrm; end;
  reset role; return v; end $$;
create function t.works(p_label text, p_role text, p_user text, p_sql text) returns void language plpgsql as $$
declare e text := t.run(p_role,p_user,p_sql); begin insert into t.results(label,pass,detail) values (p_label, e is null, coalesce(e,'ok')); end $$;
create function t.fails(p_label text, p_role text, p_user text, p_sql text) returns void language plpgsql as $$
declare e text := t.run(p_role,p_user,p_sql); begin insert into t.results(label,pass,detail) values (p_label, e is not null, coalesce(e,'NO ERROR (should have failed)')); end $$;
create function t.chk(p_label text, p_role text, p_user text, p_sql text, p_expected text) returns void language plpgsql as $$
declare v text := t.q(p_role,p_user,p_sql); begin insert into t.results(label,pass,detail) values (p_label, v is not distinct from p_expected, 'got '||coalesce(v,'NULL')||' expected '||p_expected); end $$;
create function t.ok(p_label text, p_cond boolean) returns void language plpgsql as $$
begin insert into t.results(label,pass,detail) values (p_label, coalesce(p_cond,false), 'cond='||coalesce(p_cond::text,'NULL')); end $$;
-- Test-only worker fixture: create a live lease and simulate confirmed Storage deletion.
create function t.lease(doc text) returns void language sql as $$
  update public.processing_jobs
     set status='processing', claim_token=coalesce(claim_token,gen_random_uuid()),
         locked_by='test-worker', locked_until=clock_timestamp()+interval '5 minutes'
   where target_id=t.id(doc) and job_type='forget'
$$;
create function t.purge(doc text) returns void language sql as $$
  update public.processing_jobs
     set status='processing', claim_token=coalesce(claim_token,gen_random_uuid()),
         locked_by='test-worker', locked_until=clock_timestamp()+interval '5 minutes',
         storage_purged_at=coalesce(storage_purged_at,now())
   where target_id=t.id(doc) and job_type='forget'
$$;
create function t.finish(doc text, owner_name text default null) returns void
language plpgsql as $$
declare j public.processing_jobs; o uuid;
begin
  select * into j from public.processing_jobs
   where target_id=t.id(doc) and job_type='forget' order by created_at desc limit 1;
  if not found then
    select owner_id into o from public.documents where id=t.id(doc);
    if not found then return; end if;
    if owner_name is not null then o := t.id(owner_name); end if;
    perform public.finish_forget(t.id(doc),o,gen_random_uuid(),gen_random_uuid());
    return;
  end if;
  if not exists (select 1 from public.documents where id=t.id(doc)) then return; end if;
  o := case when owner_name is null then j.owner_id else t.id(owner_name) end;
  perform public.finish_forget(t.id(doc),o,j.id,j.claim_token);
end $$;

grant usage on schema storage, auth, public to postgres;

-- ===== 005_worker_batch_continuation.sql =====
begin;
create or replace function public.fail_job(p_job uuid,p_token uuid,p_error text,p_permanent boolean default false)
returns boolean language plpgsql security definer set search_path = '' as $
declare jj public.processing_jobs;
begin
  select * into jj from public.processing_jobs where id=p_job for update;
  if not found or jj.claim_token is distinct from p_token or jj.status <> 'processing'
     or jj.locked_until is null or jj.locked_until <= clock_timestamp() then return false; end if;
  update public.processing_jobs
     set status=case when p_permanent or attempt_count >= max_attempts then 'permanent_failure' else 'retryable_failure' end,
         last_error=left(p_error,2000),
         next_retry_at=case when p_error like 'Forget batch continuation:%' then clock_timestamp()
           else clock_timestamp()+(least(3600,30*power(2,attempt_count))*(0.5+random()))*interval '1 second' end,
         claim_token=null,locked_until=null,locked_by=null
   where id=p_job and claim_token=p_token and status='processing';
  return found;
end; $;
revoke all on function public.fail_job(uuid,uuid,text,boolean) from public,anon,authenticated;
grant execute on function public.fail_job(uuid,uuid,text,boolean) to service_role;
commit;

-- ===== vhelpers.sql =====
create function t.mk_doc(n text, o text, ch text) returns void language plpgsql as $$ begin
  insert into public.documents(id,owner_id,title,original_filename,file_size,sha256,status,storage_object_key)
  values (t.id(n), t.id(o), n, n||'.pdf', 10, repeat(ch,64), 'ready', t.id(o)||'/original/'||t.id(n)||'.pdf'); end $$;
create function t.mk_chunk(n text, d text, ord int, c text) returns void language plpgsql as $$ begin
  insert into public.chunks(id,owner_id,document_id,ordinal,content,chunker_version)
  select t.id(n), owner_id, id, ord, c, 'v1' from public.documents where id = t.id(d); end $$;
create function t.mk_ans(n text, conv text, c text, st text default 'completed') returns void language plpgsql as $$
declare o uuid; begin
  select owner_id into o from public.conversations where id = t.id(conv);
  insert into public.messages(id,owner_id,conversation_id,role,content,status,retrieval_scope,created_at)
    values (t.id(n||'_q'), o, t.id(conv), 'user', 'question for '||n, 'completed', 'vault', clock_timestamp());
  insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status,created_at)
    values (t.id(n), o, t.id(conv), t.id(n||'_q'), 'assistant', c, st, clock_timestamp()); end $$;
create function t.mk_src(n text, m text, ch text, cited boolean) returns void language plpgsql as $$ begin
  insert into public.message_sources(id,message_id,owner_id,document_id,chunk_id,cited)
  select t.id(n), t.id(m), owner_id, document_id, id, cited from public.chunks where id = t.id(ch); end $$;
create function t.mk_seg(n text, m text, phrase text, srcs text[]) returns void language plpgsql as $$
declare c text; s int; x text; begin
  select content into c from public.messages where id = t.id(m);
  s := position(phrase in c) - 1;
  if s < 0 then raise exception 'phrase not in message'; end if;
  insert into public.message_segments(id,message_id,owner_id,ordinal,start_offset,end_offset)
  select t.id(n), id, owner_id, coalesce((select max(ordinal)+1 from public.message_segments where message_id = t.id(m)), 0), s, s + length(phrase)
    from public.messages where id = t.id(m);
  foreach x in array srcs loop
    insert into public.segment_sources(segment_id,source_id,message_id,document_id,owner_id)
    select t.id(n), id, message_id, document_id, owner_id from public.message_sources where id = t.id(x);
  end loop; end $$;
create function t.mk_ctx(m text, ctx text[]) returns void language plpgsql as $$ begin
  perform public.record_message_context(t.id(m), array(select t.id(x) from unnest(ctx) with ordinality u(x,o) order by o)); end $$;
create function t.task_is(label text, m text, expected text) returns void language plpgsql as $$
declare v text; begin
  select coalesce(action||':'||status, 'NO TASK') into v from (select action,status from public.redaction_tasks where message_id = t.id(m)
     union all select null,null where not exists (select 1 from public.redaction_tasks where message_id = t.id(m)) limit 1) x;
  insert into t.results(label,pass,detail) values (label, v is not distinct from expected, 'got '||coalesce(v,'NULL')||' expected '||expected); end $$;
create function t.snap(doc text) returns text language sql as $$
  select md5(string_agg(message_id::text||action||status||coalesce(overlap_hits::text,'-'), ',' order by message_id)) from public.redaction_tasks where document_id = t.id(doc) $$;


-- ===== repair_helpers.sql =====
-- fixture + worker-simulation helpers for the repair suite (run as postgres; the assertions call the real functions per role)
create function t.d(n text, o text, content text) returns void language plpgsql as $$ begin
  insert into public.documents(id,owner_id,title,original_filename,file_size,sha256,status,storage_object_key)
  values (t.id(n), t.id(o), n, n||'.pdf', 10, encode(sha256(n::bytea),'hex'), 'ready', t.id(o)||'/original/'||t.id(n)||'.pdf');
  insert into public.chunks(id,owner_id,document_id,ordinal,content,chunker_version) values (t.id('c'||n), t.id(o), t.id(n), 0, content, 'v1'); end $$;
-- begin + evaluate in one go (owner A)
create function t.be(doc text) returns text language plpgsql as $$ declare r text; begin
  perform public.begin_forget(t.id(doc), t.id('A'));
  r := public.evaluate_forget(t.id(doc), t.id('A'))::text; return r; end $$;
-- Worker simulation: read the CURRENT text via task_cut_input, cut `phrase`, remap survivors, complete the task.
-- p_content/p_hash let a test pretend the Worker read earlier (stale). Returns 'ok' or the error.
create function t.cut(p_doc text, p_msg text, p_phrase text, p_content text default null, p_hash text default null) returns text
language plpgsql as $$
declare tid uuid; inp jsonb; c text; h text; nc text; remap jsonb := '[]'::jsonb; s record; st int; begin
  select id into tid from public.redaction_tasks where document_id=t.id(p_doc) and message_id=t.id(p_msg);
  inp := public.task_cut_input(tid, t.id('A'));
  c := coalesce(p_content, inp->>'content'); h := coalesce(p_hash, inp->>'content_hash');
  nc := replace(c, p_phrase, '[removed]');
  for s in select (e->>'segment_id')::uuid id, (e->>'start')::int a, (e->>'end')::int b from jsonb_array_elements(inp->'segments') e
            where not (e->>'cites_only_this_document')::boolean or not (e->>'cites_this_document')::boolean loop
    st := position(substr(inp->>'content', s.a+1, s.b-s.a) in nc) - 1;
    remap := remap || jsonb_build_array(jsonb_build_object('segment_id', s.id, 'start', st, 'end', st + (s.b-s.a)));
  end loop;
  begin perform public.complete_redaction_task(tid, t.id('A'), h, nc, remap); return 'ok';
  exception when others then return sqlstate||': '||sqlerrm; end; end $$;
create function t.msg(m text) returns text language sql as $$ select content from public.messages where id = t.id(m) $$;
-- error text of an arbitrary call as a role (for sqlstate comparisons)
create function t.err(p_role text, p_sql text) returns text language sql as $$ select coalesce(t.run(p_role, null, p_sql), 'ok') $$;

-- ===== test_repair.sql =====
\set ON_ERROR_STOP off
insert into auth.users(id,email) select t.id(n), n||'@x' from unnest(array['A','B']) n;
select t.works('conv','authenticated','A',$q$insert into public.conversations(id,title) values ('{cv}','repair')$q$);
select t.works('conv2','authenticated','A',$q$insert into public.conversations(id,title) values ('{cv2}','repair2')$q$);

-- ================= F1: stale-content protection =================
select t.d('P1','A','pelican'); select t.d('Q1','A','quokka');
select t.mk_ans('M1','cv','Alpha sentence from P here. Beta sentence from Q here. Tail stays.');
select t.mk_src('sP1','M1','cP1',true); select t.mk_src('sQ1','M1','cQ1',true);
select t.mk_seg('gP1','M1','Alpha sentence from P here.',array['sP1']);
select t.mk_seg('gQ1','M1','Beta sentence from Q here.',array['sQ1']);
select t.be('P1'), t.be('Q1');
select t.task_is('F1 setup: P1 cut task pending','M1','redact_cited_segments:pending');
insert into t.kv select 'c0', t.msg('M1'), md5(t.msg('M1'));
select t.chk('F1 first cut applies','postgres',null,$q$select t.cut('P1','M1','Alpha sentence from P here.')$q$,'ok');
select t.chk('F1 STALE second cut (computed from the original) is refused with 40001','postgres',null,
  $q$select left(t.cut('Q1','M1','Beta sentence from Q here.', (select v from t.kv where k='c0'), (select v2 from t.kv where k='c0')),5)$q$,'40001');
select t.ok('F1 the first document text did NOT come back', position('Alpha sentence' in t.msg('M1')) = 0);
select t.chk('F1 re-read and recompute works','postgres',null,$q$select t.cut('Q1','M1','Beta sentence from Q here.')$q$,'ok');
select t.chk('F1 final text has neither passage','postgres',null,$q$select t.msg('M1')$q$,'[removed] [removed] Tail stays.');
select t.chk('F1 no segment left, both tasks done','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{M1}')||':'||(select string_agg(status,',') from public.redaction_tasks where message_id='{M1}')$q$,'0:done,done');
-- missing hash, bad remap, text left in
select t.d('P2','A','porcupine'); select t.mk_ans('M2','cv','Gamma sentence from P here. Delta from nobody. Keep this tail.');
select t.mk_src('sP2','M2','cP2',true); select t.mk_seg('gP2','M2','Gamma sentence from P here.',array['sP2']); select t.be('P2');
select t.fails('F1 null hash refused','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{M2}'),'{A}',null,'[removed] Delta from nobody. Keep this tail.','[]'::jsonb)$q$);
select t.fails('F1 text that still contains the removed passage is refused','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{M2}'),'{A}',md5((select content from public.messages where id='{M2}')),'Gamma sentence from P here. Keep this tail.','[]'::jsonb)$q$);
select t.chk('F1 the refused calls changed nothing','postgres',null,$q$select (t.msg('M2')='Gamma sentence from P here. Delta from nobody. Keep this tail.')::text||':'||(select status from public.redaction_tasks where message_id='{M2}')$q$,'true:pending');
select t.mk_ans('M3','cv','Epsilon from P3 here. Zeta from Q3 here. End.'); select t.d('P3','A','x1'); select t.d('Q3','A','x2');
select t.mk_src('sP3','M3','cP3',true); select t.mk_src('sQ3','M3','cQ3',true);
select t.mk_seg('gP3','M3','Epsilon from P3 here.',array['sP3']); select t.mk_seg('gQ3','M3','Zeta from Q3 here.',array['sQ3']);
select t.be('P3');
select t.fails('F1 remap that omits a surviving segment is refused','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{M3}' and document_id='{P3}'),'{A}',md5((select content from public.messages where id='{M3}')),'[removed] Zeta from Q3 here. End.','[]'::jsonb)$q$);
select t.fails('F1 remap outside the new text is refused','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{M3}' and document_id='{P3}'),'{A}',md5((select content from public.messages where id='{M3}')),'[removed] Zeta from Q3 here. End.',jsonb_build_array(jsonb_build_object('segment_id','{gQ3}','start',5,'end',500)))$q$);
select t.chk('F1 valid cut with correct remap works','postgres',null,$q$select t.cut('P3','M3','Epsilon from P3 here.')$q$,'ok');
select t.chk('F1 survivor segment points at its text','postgres',null,$q$select substr(m.content,g.start_offset+1,g.end_offset-g.start_offset) from public.message_segments g join public.messages m on m.id=g.message_id where g.id='{gQ3}'$q$,'Zeta from Q3 here.');

-- ================= validation of destructive parameters =================
select t.d('V1','A','velvet harbours measure nineteen copper lanterns beyond sleeping meadows tonight');
select t.mk_ans('MV1','cv','Unrelated answer about cooking rice and boiling eggs for breakfast today.'); select t.mk_src('sV1','MV1','cV1',false);
select public.begin_forget(t.id('V1'), t.id('A'));
select t.fails('PARAM p_min_hits = 0 refused','service_role',null,$q$select public.evaluate_forget('{V1}','{A}',6,0)$q$);
select t.fails('PARAM p_min_hits = -1 refused','service_role',null,$q$select public.evaluate_forget('{V1}','{A}',6,-1)$q$);
select t.fails('PARAM p_min_hits = 21 refused','service_role',null,$q$select public.evaluate_forget('{V1}','{A}',6,21)$q$);
select t.fails('PARAM p_min_hits NULL refused','service_role',null,$q$select public.evaluate_forget('{V1}','{A}',6,null)$q$);
select t.fails('PARAM p_k = 0 refused','service_role',null,$q$select public.evaluate_forget('{V1}','{A}',0,2)$q$);
select t.fails('PARAM p_k = 3 refused','service_role',null,$q$select public.evaluate_forget('{V1}','{A}',3,2)$q$);
select t.fails('PARAM p_k = 21 refused','service_role',null,$q$select public.evaluate_forget('{V1}','{A}',21,2)$q$);
select t.fails('PARAM p_k NULL refused','service_role',null,$q$select public.evaluate_forget('{V1}','{A}',null,2)$q$);
select t.chk('PARAM refused calls evaluated nothing','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{V1}' and evaluated_at is not null$q$,'0');
select t.chk('PARAM sqlstate is 22023','service_role',null,$q$select public.evaluate_forget('{V1}','{A}',6,0)$q$,'ERR 22023: p_min_hits must be between 1 and 20 (got 0)');
select t.works('PARAM boundary p_k=4,p_min_hits=1 accepted','service_role',null,$q$select public.evaluate_forget('{V1}','{A}',4,1)$q$);
select t.task_is('PARAM no-overlap answer is NOT redacted even with p_min_hits=1','MV1','review_only:awaiting_review');
select t.d('V2','A','kind yaks sort twelve ivory buttons under rainy bridges'); select t.mk_ans('MV2','cv','Another unrelated sentence about gardening tools.'); select t.mk_src('sV2','MV2','cV2',false);
select public.begin_forget(t.id('V2'), t.id('A'));
select t.works('PARAM boundary p_k=20,p_min_hits=20 accepted','service_role',null,$q$select public.evaluate_forget('{V2}','{A}',20,20)$q$);
select t.task_is('PARAM p_min_hits=20 keeps the unrelated answer','MV2','review_only:awaiting_review');

-- ================= F3: only SURVIVING documents count as alternate sources =================
select t.d('S1','A','emerald lighthouse keepers catalog thirty seven amber lanterns every winter morning');
select t.d('S2','A','emerald lighthouse keepers catalog thirty seven amber lanterns every winter morning');
select t.mk_ans('MS1','cv','Notes: emerald lighthouse keepers catalog thirty seven amber lanterns every winter morning.'); select t.mk_src('sS1','MS1','cS1',false);
select t.mk_ans('MS2','cv','Notes: emerald lighthouse keepers catalog thirty seven amber lanterns every winter morning.'); select t.mk_src('sS2','MS2','cS2',false);
select t.be('S1');
select t.task_is('F3 identical passage in a LIVE document -> flagged, not redacted','MS1','review_only:awaiting_review');
select t.be('S2');
select t.task_is('F3 second doc forgotten after the first was tombstoned -> redacted','MS2','redact_whole_message:pending');
select t.d('S3','A','crimson badgers polish twenty brass trumpets before every golden sunrise'); select t.d('S4','A','crimson badgers polish twenty brass trumpets before every golden sunrise');
select t.mk_ans('MS3','cv','Crimson badgers polish twenty brass trumpets before every golden sunrise indeed.'); select t.mk_src('sS3','MS3','cS3',false);
select t.mk_ans('MS4','cv','Crimson badgers polish twenty brass trumpets before every golden sunrise indeed.'); select t.mk_src('sS4','MS4','cS4',false);
select public.begin_forget(t.id('S3'), t.id('A')), public.begin_forget(t.id('S4'), t.id('A'));
select public.evaluate_forget(t.id('S3'), t.id('A')); select public.evaluate_forget(t.id('S4'), t.id('A'));
select t.task_is('F3 both tombstoned before either evaluated: first redacted','MS3','redact_whole_message:pending');
select t.task_is('F3 both tombstoned before either evaluated: second redacted','MS4','redact_whole_message:pending');
select t.d('S5','A','silver otters stack eighteen paper moons along quiet harbour piers'); select t.d('S6','A','silver otters stack eighteen paper moons along quiet harbour piers');
update public.documents set status='failed' where id=t.id('S6');
select t.mk_ans('MS5','cv','Silver otters stack eighteen paper moons along quiet harbour piers, they say.'); select t.mk_src('sS5','MS5','cS5',false);
select t.be('S5');
select t.task_is('F3 a failed (non-searchable) copy is not a survivor','MS5','redact_whole_message:pending');
select t.d('S7','A','plain heron weaves forty tidy baskets near southern lagoons nightly'); select t.d('S8','A','plain heron weaves forty tidy baskets near southern lagoons nightly');
update public.documents set status='uploading' where id=t.id('S8');
select t.mk_ans('MS7','cv','Plain heron weaves forty tidy baskets near southern lagoons nightly, apparently.'); select t.mk_src('sS7','MS7','cS7',false);
select t.be('S7');
select t.task_is('F3 a half-uploaded copy is not a survivor','MS7','redact_whole_message:pending');

-- ================= F2: failed-job recovery =================

-- ================= F2 + F6: failed-job recovery and the Storage checkpoint =================
update public.processing_jobs set status='cancelled', claim_token=null, locked_until=null where status in ('queued','processing','retryable_failure','needs_user_action');
select t.d('J1','A','jackal'); select t.mk_ans('MJ1','cv','About jackals.'); select t.mk_src('sJ1','MJ1','cJ1',false);
select t.be('J1');
insert into t.ids select 'jid', id from public.processing_jobs where target_id=t.id('J1') and job_type='forget';
update public.processing_jobs set status='permanent_failure', last_error='boom', attempt_count=20, stage='evaluating' where id=(select id from t.ids where name='jid');
select t.chk('F2 begin_forget after permanent_failure returns the SAME job','service_role',null,$q$select (public.begin_forget('{J1}','{A}') = '{jid}')::text$q$,'true');
select t.chk('F2 job is runnable again, retry state reset','postgres',null,$q$select status||':'||attempt_count||':'||stage from public.processing_jobs where id='{jid}'$q$,'queued:0:revived');
select t.chk('F2 diagnostics kept (last_error, revived_count, revived_from)','postgres',null,$q$select last_error||':'||(checkpoint->>'revived_count')||':'||(checkpoint->>'revived_from') from public.processing_jobs where id='{jid}'$q$,'boom:1:permanent_failure');
select t.chk('F2 document is still tombstoned, still exactly one forget job','postgres',null,$q$select (select (deleted_at is not null)::text from public.documents where id='{J1}')||':'||(select count(*) from public.processing_jobs where target_id='{J1}' and job_type='forget')$q$,'true:1');
select t.works('F2 repeated request while queued','service_role',null,$q$select public.begin_forget('{J1}','{A}')$q$);
select t.chk('F2 repeated request does NOT revive again','postgres',null,$q$select checkpoint->>'revived_count' from public.processing_jobs where id='{jid}'$q$,'1');
update public.processing_jobs set status='cancelled' where id=(select id from t.ids where name='jid');
select t.works('F2 begin_forget after cancelled','service_role',null,$q$select public.begin_forget('{J1}','{A}')$q$);
select t.chk('F2 cancelled job revived (count 2)','postgres',null,$q$select status||':'||(checkpoint->>'revived_count') from public.processing_jobs where id='{jid}'$q$,'queued:2');
select t.chk('F2 claim_job hands the revived job to a worker','service_role',null,$q$select ((public.claim_job('w1', interval '5 minutes', array['forget'])).id = '{jid}')::text$q$,'true');
insert into t.ids select 'tok', claim_token from public.processing_jobs where id=(select id from t.ids where name='jid');
select t.chk('F2 forget job cannot complete while the document exists','service_role',null,$q$select public.complete_job('{jid}','{tok}')::text$q$,'ERR 55000: forget job cannot complete: the document still exists (finish_forget has not run)');
select t.chk('F2 ...and stays processing','postgres',null,$q$select status from public.processing_jobs where id='{jid}'$q$,'processing');
select t.fails('F6 finish_forget refused: Storage deletion not recorded','service_role',null,$q$select t.finish('J1','A')$q$);
select t.chk('F6 ... with the right reason','service_role',null,$q$select t.finish('J1','A')::text$q$,'ERR 55000: Storage deletion has not been recorded for this document (mark_storage_purged)');
select t.chk('F6 wrong lease token cannot record the step','service_role',null,$q$select public.mark_storage_purged('{jid}', gen_random_uuid())::text$q$,'false');
select t.fails('F6 browser cannot call mark_storage_purged','authenticated','A',$q$select public.mark_storage_purged('{jid}', '{tok}')$q$);
select t.chk('F6 holder of the lease records it','service_role',null,$q$select public.mark_storage_purged('{jid}','{tok}')::text$q$,'true');
insert into t.kv select 'purged1', storage_purged_at::text from public.processing_jobs where id=(select id from t.ids where name='jid');
select t.works('F6 recording twice is accepted','service_role',null,$q$select public.mark_storage_purged('{jid}','{tok}')$q$);
select t.chk('F6 ...and keeps the first timestamp (retry-safe)','postgres',null,$q$select (storage_purged_at::text = (select v from t.kv where k='purged1'))::text from public.processing_jobs where id='{jid}'$q$,'true');
select t.works('F6 finish_forget now succeeds','service_role',null,$q$select t.finish('J1','A')$q$);
select t.works('F6 finish_forget again is a no-op','service_role',null,$q$select t.finish('J1','A')$q$);
select t.chk('F2 job can complete once the document is gone','service_role',null,$q$select public.complete_job('{jid}','{tok}')::text$q$,'true');
select t.chk('F2 completed job is NOT revived: begin_forget on a finished document errors','service_role',null,$q$select public.begin_forget('{J1}','{A}')::text$q$,'ERR P0002: document not found');
select t.chk('F2 job stays completed','postgres',null,$q$select status from public.processing_jobs where id='{jid}'$q$,'completed');
-- interrupted: purge recorded, then the job dies and is revived -> checkpoint survives
select t.d('J2','A','jaguar'); select t.mk_ans('MJ2','cv','About jaguars.'); select t.mk_src('sJ2','MJ2','cJ2',false); select t.be('J2');
select t.chk('F6 J2 claimed','service_role',null,$q$select ((public.claim_job('w2', interval '5 minutes', array['forget'])).target_id = '{J2}')::text$q$,'true');
select t.chk('F6 J2 purge recorded','service_role',null,$q$select public.mark_storage_purged(j.id, j.claim_token)::text from public.processing_jobs j where j.target_id='{J2}'$q$,'true');
update public.processing_jobs set status='permanent_failure', last_error='db down' where target_id=t.id('J2');
select public.begin_forget(t.id('J2'), t.id('A'));
select t.chk('F6 revived job keeps the Storage checkpoint','postgres',null,$q$select (storage_purged_at is not null)::text||':'||status from public.processing_jobs where target_id='{J2}'$q$,'true:queued');
select t.purge('J2');
select t.works('F6 finish_forget after revival','service_role',null,$q$select t.finish('J2','A')$q$);
update public.processing_jobs set status='completed', claim_token=null, locked_until=null where target_id=t.id('J2');  -- (J2's own job closed, so it does not hold the per-owner Forget slot)
-- lease lost: a stale worker cannot record the step
select t.d('J3','A','jay'); select t.mk_ans('MJ3','cv','About jays.'); select t.mk_src('sJ3','MJ3','cJ3',false); select t.be('J3');
select t.chk('F6 J3 claimed','service_role',null,$q$select ((public.claim_job('w3', interval '5 minutes', array['forget'])).target_id = '{J3}')::text$q$,'true');
insert into t.ids select 'oldtok', claim_token from public.processing_jobs where target_id=t.id('J3');
update public.processing_jobs set locked_until = now() - interval '1 minute' where target_id=t.id('J3');
select t.chk('F6 J3 reclaimed by another worker','service_role',null,$q$select ((public.claim_job('w4', interval '5 minutes', array['forget'])).target_id = '{J3}')::text$q$,'true');
select t.chk('F6 the worker that lost its lease cannot record Storage success','service_role',null,$q$select public.mark_storage_purged((select id from public.processing_jobs where target_id='{J3}'),'{oldtok}')::text$q$,'false');
select t.chk('F6 J3 not purged -> finish refused','service_role',null,$q$select t.finish('J3','A')::text$q$,'ERR 55000: Storage deletion has not been recorded for this document (mark_storage_purged)');

-- ================= claim_job: one Forget at a time per owner =================
update public.processing_jobs set status='cancelled', claim_token=null, locked_until=null where status in ('queued','processing','retryable_failure');
insert into public.processing_jobs(id,owner_id,job_type,target_id,idempotency_key,max_attempts,next_retry_at) values
  (t.id('fj1'),t.id('A'),'forget',gen_random_uuid(),'k-fj1',20,now()-interval '3 min'),
  (t.id('fj2'),t.id('A'),'forget',gen_random_uuid(),'k-fj2',20,now()-interval '2 min'),
  (t.id('fjB'),t.id('B'),'forget',gen_random_uuid(),'k-fjB',20,now()-interval '1 min'),
  (t.id('ex1'),t.id('A'),'extract',gen_random_uuid(),'k-ex1',5,now());
select t.chk('SER first claim: oldest forget (A)','service_role',null,$q$select (public.claim_job('w'))."id"::text = '{fj1}' ::text$q$,'true');
select t.chk('SER second claim skips A''s second forget, gets B''s','service_role',null,$q$select ((public.claim_job('w'))."id" = '{fjB}')::text$q$,'true');
select t.chk('SER third claim: other job types are unaffected','service_role',null,$q$select ((public.claim_job('w'))."id" = '{ex1}')::text$q$,'true');
select t.chk('SER fourth claim: nothing left (A forget #2 waits for #1)','service_role',null,$q$select (public.claim_job('w') is null or (public.claim_job('w')).id is null)::text$q$,'true');
update public.processing_jobs set locked_until = now() - interval '1 minute' where id = t.id('fj1');
select t.chk('SER once the lease of #1 expires, #2 is claimable (no dead lock-out)','service_role',null,$q$select ((public.claim_job('w'))."id" in ('{fj1}','{fj2}'))::text$q$,'true');

-- ================= F4: cross-owner destructive calls =================
select t.d('O1','A','otter'); select t.mk_ans('MO1','cv','Otter notes about nothing in particular here today.'); select t.mk_src('sO1','MO1','cO1',false);
select t.chk('F4 other owner cannot tombstone','service_role',null,$q$select public.begin_forget('{O1}','{B}')::text$q$,'ERR P0002: document not found');
select t.chk('F4 ...and the document is untouched','postgres',null,$q$select (deleted_at is null)::text||':'||status from public.documents where id='{O1}'$q$,'true:ready');
select t.fails('F4 null owner refused (begin)','service_role',null,$q$select public.begin_forget('{O1}',null)$q$);
select t.fails('F4 null owner refused (evaluate)','service_role',null,$q$select public.evaluate_forget('{O1}',null)$q$);
select t.fails('F4 null owner refused (finish)','service_role',null,$q$select public.finish_forget('{O1}',null,gen_random_uuid(),gen_random_uuid())$q$);
select public.begin_forget(t.id('O1'), t.id('A'));
select t.chk('F4 other owner cannot evaluate (learns nothing)','service_role',null,$q$select public.evaluate_forget('{O1}','{B}')::text$q$,'{"document": "gone"}');
select t.chk('F4 ...and nothing was evaluated','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{O1}' and evaluated_at is not null$q$,'0');
select public.evaluate_forget(t.id('O1'), t.id('A'));
select t.chk('F4 other owner cannot read cut input','service_role',null,$q$select public.task_cut_input((select id from public.redaction_tasks where document_id='{O1}'),'{B}')::text$q$,'ERR P0002: task not found');
select t.fails('F4 other owner cannot complete a task','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where document_id='{O1}'),'{B}')$q$);
select t.lease('O1');
select t.works('F4 other owner finish_forget is a silent no-op','service_role',null,$q$select t.finish('O1','B')$q$);
select t.chk('F4 ...and the document is still there','postgres',null,$q$select count(*)::text from public.documents where id='{O1}'$q$,'1');
select t.fails('F4 browser cannot call begin_forget','authenticated','A',$q$select public.begin_forget('{O1}','{A}')$q$);
select t.fails('F4 B cannot keep A''s review item','authenticated','B',$q$select public.review_keep_answer((select id from public.redaction_tasks where document_id='{O1}'))$q$);
select t.fails('F4 B cannot remove A''s review item','authenticated','B',$q$select public.review_remove_answer((select id from public.redaction_tasks where document_id='{O1}'))$q$);
select t.chk('F4 B sees no review items of A','authenticated','B',$q$select count(*)::text from public.redaction_tasks$q$,'0');
select t.chk('F4 A sees the review item','authenticated','A',$q$select count(*)::text from public.redaction_tasks where message_id='{MO1}'$q$,'1');
select t.works('review list: finish the document while the item stays open','service_role',null,$q$select 1$q$);
select t.purge('O1');
select t.works('review list: finish_forget','service_role',null,$q$select t.finish('O1','A')$q$);
select t.chk('review list: item survives document deletion and is still the owner''s','authenticated','A',$q$select count(*)::text||':'||min(status) from public.redaction_tasks where message_id='{MO1}'$q$,'1:awaiting_review');
select t.chk('review list: B still sees nothing','authenticated','B',$q$select count(*)::text from public.redaction_tasks$q$,'0');
select t.works('review list: A removes the answer after the document is gone','authenticated','A',$q$select public.review_remove_answer((select id from public.redaction_tasks where message_id='{MO1}'))$q$);
select t.chk('review list: answer replaced by the placeholder','postgres',null,$q$select (fully_redacted)::text||':'||left(content,15) from public.messages where id='{MO1}'$q$,'true:[Answer removed');

-- ================= review-pending answers are quarantined as context =================
select t.d('K1','A','kestrel lamps carry forty nine tin whistles beside harbour stairs'); 
select t.mk_ans('E1','cv2','First answer, flagged for review later.'); select t.mk_src('sK1','E1','cK1',false);
select t.mk_ans('E2','cv2','Second answer with nothing to do with it.');
select t.be('K1');
select t.task_is('REV E1 is awaiting review (kept)','E1','review_only:awaiting_review');
insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status,created_at) values (t.id('E3'),t.id('A'),t.id('cv2'),t.id('E2'),'assistant','','processing',clock_timestamp());
select t.fails('REV awaiting-review answer cannot be fed into a new prompt','service_role',null,$q$select public.record_message_context('{E3}', array['{E1}']::uuid[])$q$);
select t.chk('REV ...state unchanged','postgres',null,$q$select count(*)::text from public.message_context where message_id='{E3}'$q$,'0');
select t.works('REV a clean answer is accepted','service_role',null,$q$select public.record_message_context('{E3}', array['{E2}']::uuid[])$q$);
insert into public.messages(id,owner_id,conversation_id,role,content,status,retrieval_scope,created_at) values (t.id('E4q'),t.id('A'),t.id('cv2'),'user','next question','pending','vault',clock_timestamp());
select t.chk('REV select_history skips the quarantined exchange','service_role',null,$q$select coalesce(string_agg(message_id::text, ',' order by "position"),'') from public.select_history('{E4q}', 5) where message_id in ('{E1}','{E1_q}')$q$,'');
select t.chk('REV ...but keeps the clean one','service_role',null,$q$select count(*)::text from public.select_history('{E4q}', 5) where message_id in ('{E2}','{E2_q}')$q$,'2');
select t.works('REV owner keeps the answer','authenticated','A',$q$select public.review_keep_answer((select id from public.redaction_tasks where message_id='{E1}'))$q$);
select t.chk('REV after keep it is usable again in history','service_role',null,$q$select count(*)::text from public.select_history('{E4q}', 5) where message_id in ('{E1}','{E1_q}')$q$,'2');
select t.mk_ans('E5','cv2','Fifth answer, to be used as context.','processing');
select t.works('REV after keep it is accepted as context','service_role',null,$q$select public.record_message_context('{E5}', array['{E1}']::uuid[])$q$);

-- ================= record_message_context: idempotency / replacement =================
select t.mk_ans('C1a','cv2','one'); select t.mk_ans('C1b','cv2','two'); select t.mk_ans('C1c','cv2','three');
insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status,created_at) values (t.id('CX'),t.id('A'),t.id('cv2'),t.id('C1c_q'),'assistant','','processing',clock_timestamp());
select t.works('CTX first recording [a,b,c]','service_role',null,$q$select public.record_message_context('{CX}', array['{C1a}','{C1b}','{C1c}']::uuid[])$q$);
select t.chk('CTX identical retry: no-op, 3 rows','service_role',null,$q$select public.record_message_context('{CX}', array['{C1a}','{C1b}','{C1c}']::uuid[])::text||':'||(select count(*) from public.message_context where message_id='{CX}')$q$,'3:3');
select t.works('CTX reordered list while processing replaces atomically','service_role',null,$q$select public.record_message_context('{CX}', array['{C1c}','{C1a}','{C1b}']::uuid[])$q$);
select t.chk('CTX ...positions 0..2 in the new order','postgres',null,$q$select string_agg(context_message_id::text, ',' order by position) from public.message_context where message_id='{CX}'$q$,(select string_agg(t.id(x)::text, ',') from unnest(array['C1c','C1a','C1b']) x));
select t.works('CTX subset while processing replaces','service_role',null,$q$select public.record_message_context('{CX}', array['{C1b}']::uuid[])$q$);
select t.chk('CTX ...exactly 1 row at position 0','postgres',null,$q$select count(*)||':'||min(position)||':'||max(position) from public.message_context where message_id='{CX}'$q$,'1:0:0');
select t.works('CTX added entries while processing replaces','service_role',null,$q$select public.record_message_context('{CX}', array['{C1b}','{C1c}']::uuid[])$q$);
select t.chk('CTX ...2 rows, no leftovers','postgres',null,$q$select count(*)||':'||max(position) from public.message_context where message_id='{CX}'$q$,'2:1');
select t.fails('CTX duplicate id refused','service_role',null,$q$select public.record_message_context('{CX}', array['{C1a}','{C1a}']::uuid[])$q$);
select t.fails('CTX null id refused','service_role',null,$q$select public.record_message_context('{CX}', array['{C1a}',null]::uuid[])$q$);
select t.fails('CTX self in list refused','service_role',null,$q$select public.record_message_context('{CX}', array['{CX}']::uuid[])$q$);
select t.chk('CTX refused calls left the list untouched','postgres',null,$q$select count(*)::text from public.message_context where message_id='{CX}'$q$,'2');
update public.messages set status='completed' where id=t.id('CX');
select t.chk('CTX identical retry after completion is still a no-op','service_role',null,$q$select public.record_message_context('{CX}', array['{C1b}','{C1c}']::uuid[])::text$q$,'2');
select t.chk('CTX different list after completion refused (NB001)','service_role',null,$q$select public.record_message_context('{CX}', array['{C1a}']::uuid[])::text$q$,'ERR NB001: context of answer '||t.id('CX')||' was already recorded and cannot change after generation');
select t.chk('CTX ...list unchanged','postgres',null,$q$select count(*)::text from public.message_context where message_id='{CX}'$q$,'2');
select t.chk('CTX empty list is a valid first recording','service_role',null,$q$select public.record_message_context((select id from public.messages where id='{C1a}'), array[]::uuid[])::text$q$,'0');
select t.fails('CTX user message cannot record an empty context list','service_role',null,$q$select public.record_message_context('{C1a_q}', array[]::uuid[])$q$);
select t.fails('CTX user message cannot record a non-empty context list','service_role',null,$q$select public.record_message_context('{C1a_q}', array['{C1b}']::uuid[])$q$);
select t.chk('CTX rejected user-message recordings leave no marker or rows','postgres',null,$q$select (context_recorded_at is null)::text||':'||(select count(*) from public.message_context where message_id='{C1a_q}') from public.messages where id='{C1a_q}'$q$,'true:0');

-- ================= direct reads of a document that is being forgotten =================
select t.works('WSR workspace','authenticated','A',$q$insert into public.workspaces(id,name) values ('{wsr}','wsr')$q$); select t.d('R1','A','rook'); select t.mk_ans('MR1','cv2','About rooks.'); select t.mk_src('sR1','MR1','cR1',false);
insert into public.document_contents(document_id,owner_id,text_object_key) values (t.id('R1'),t.id('A'),t.id('A')||'/extracted/'||t.id('R1')||'.txt');
select t.chk('READ before Forget: owner reads chunks','authenticated','A',$q$select count(*)::text from public.chunks where document_id='{R1}'$q$,'1');
select t.chk('READ before Forget: owner reads extracted-text record','authenticated','A',$q$select count(*)::text from public.document_contents where document_id='{R1}'$q$,'1');
select t.chk('READ before Forget: keyword search finds it','authenticated','A',$q$select count(*)::text from public.search_chunks_keyword('rook','vault')$q$,'1');
select public.begin_forget(t.id('R1'), t.id('A'));
select t.chk('READ during Forget: owner can NOT read chunks any more','authenticated','A',$q$select count(*)::text from public.chunks where document_id='{R1}'$q$,'0');
select t.chk('READ during Forget: ...nor the extracted-text record','authenticated','A',$q$select count(*)::text from public.document_contents where document_id='{R1}'$q$,'0');
select t.chk('READ during Forget: keyword search hides it (vault)','authenticated','A',$q$select count(*)::text from public.search_chunks_keyword('rook','vault')$q$,'0');
select t.chk('READ during Forget: ...(workspace_plus_vault)','authenticated','A',$q$select count(*)::text from public.search_chunks_keyword('rook','workspace_plus_vault','{wsr}')$q$,'0');
select t.chk('READ during Forget: owner still sees the document row (status deleting)','authenticated','A',$q$select status from public.documents where id='{R1}'$q$,'deleting');
select t.chk('READ the chunk still exists for the backend comparison','postgres',null,$q$select count(*)::text from public.chunks where document_id='{R1}'$q$,'1');
select t.chk('READ B never saw it','authenticated','B',$q$select count(*)::text from public.chunks$q$,'0');
select public.evaluate_forget(t.id('R1'), t.id('A')); select t.purge('R1'); select t.finish('R1','A');
select t.chk('READ after Forget: nothing','authenticated','A',$q$select (select count(*) from public.chunks where document_id='{R1}')+(select count(*) from public.document_contents where document_id='{R1}')+(select count(*) from public.documents where id='{R1}')$q$,'0');

-- ================= Storage files only for live documents =================
select t.d('T1','A','tapir');
select t.works('STO upload for a live document','authenticated','A',$q$insert into storage.objects(bucket_id,name) values ('vault','{A}/original/{T1}.pdf')$q$);
select t.chk('STO owner reads own file of a live document','authenticated','A',$q$select count(*)::text from storage.objects where name='{A}/original/{T1}.pdf'$q$,'1');
select t.fails('STO upload for a document row that does not exist','authenticated','A',$q$insert into storage.objects(bucket_id,name) values ('vault','{A}/original/{T9}.pdf')$q$);
select t.fails('STO B cannot upload into A''s folder','authenticated','B',$q$insert into storage.objects(bucket_id,name) values ('vault','{A}/original/{T1}.pdf')$q$);
select public.begin_forget(t.id('T1'), t.id('A'));
select t.chk('STO during Forget the owner can no longer read the file','authenticated','A',$q$select count(*)::text from storage.objects where name='{A}/original/{T1}.pdf'$q$,'0');
select t.fails('STO during Forget a (re-)upload to the same key is refused','authenticated','A',$q$insert into storage.objects(bucket_id,name) values ('vault','{A}/extracted/{T1}.txt')$q$);

-- ================= function privileges: exact catalog check (F5) =================
with expected(fn, roles) as (values
  ('claim_job','service_role'),('checkpoint_job','service_role'),('complete_job','service_role'),('fail_job','service_role'),
  ('begin_forget','service_role'),('evaluate_forget','service_role'),('task_cut_input','service_role'),
  ('complete_redaction_task','service_role'),('mark_storage_purged','service_role'),('finish_forget','service_role'),
  ('record_message_context','service_role'),('select_history','service_role'),('orphan_vault_objects','service_role'),
  ('review_remove_answer','authenticated'),('review_keep_answer','authenticated'),('search_chunks_keyword','authenticated')),
actual as (
  select p.proname fn, r.rolname,
         has_function_privilege(r.oid, p.oid, 'execute') as ok
    from pg_proc p join pg_namespace n on n.oid=p.pronamespace and n.nspname='public', pg_roles r
   where r.rolname in ('anon','authenticated','service_role')),
bad as (
  select a.fn||' -> '||a.rolname as what from actual a
   where a.ok and not exists (select 1 from expected e where e.fn=a.fn and e.roles=a.rolname)
  union all
  select e.fn||' missing for '||e.roles from expected e
   where not exists (select 1 from actual a where a.fn=e.fn and a.rolname=e.roles and a.ok))
insert into t.results(label,pass,detail) select 'PRIV every function in public: exactly the intended roles (anon/authenticated/service_role)', count(*)=0, coalesce(string_agg(what,'; '),'ok') from bad;
insert into t.results(label,pass,detail) select 'PRIV no function in public is executable by PUBLIC', count(*)=0, coalesce(string_agg(p.proname,','),'ok')
  from pg_proc p join pg_namespace n on n.oid=p.pronamespace and n.nspname='public', aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where a.grantee=0 and a.privilege_type='EXECUTE';
insert into t.results(label,pass,detail) select 'PRIV every function in public is SECURITY DEFINER with search_path fixed, or intentionally INVOKER', count(*)=0, coalesce(string_agg(p.proname,','),'ok')
  from pg_proc p join pg_namespace n on n.oid=p.pronamespace and n.nspname='public'
 where p.prosecdef and not (p.proconfig is not null and exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%'));
insert into t.results(label,pass,detail) select 'PRIV only these functions are INVOKER (RLS applies): helpers + search', count(*)=0, coalesce(string_agg(p.proname,','),'ok')
  from pg_proc p join pg_namespace n on n.oid=p.pronamespace and n.nspname='public'
 where not p.prosecdef and p.proname not in ('search_chunks_keyword','_stopwords','_windows','_mask_segments','overlap_hits','set_updated_at','guard_document_status','bump_conversation_activity');

-- ================= every retrieval path must filter live documents (future vector search included) =================
insert into t.results(label,pass,detail) select 'LINT every function that reads chunks/embeddings/contents is on the reviewed list or filters deleted_at', count(*)=0, coalesce(string_agg(p.proname,','),'ok')
  from pg_proc p join pg_namespace n on n.oid=p.pronamespace and n.nspname='public'
 where p.prosrc ~* '(public\.)?(chunks|chunk_embeddings|document_contents)\M'
   and p.prosrc !~* 'deleted_at'
   and p.proname not in ('begin_forget','evaluate_forget','finish_forget','overlap_hits','_task_evidence','assert_document_live','_lock_chains','block_delete_pending_redaction');
insert into t.results(label,pass,detail) select 'LINT search_chunks_keyword filters tombstoned documents', position('deleted_at' in prosrc) > 0, 'checked source' from pg_proc where proname='search_chunks_keyword';
insert into t.results(label,pass,detail) select 'LINT no browser grant on chunk_embeddings (so semantic search must be backend-side)', not has_table_privilege('authenticated','public.chunk_embeddings','select'), 'checked';

-- ================= extension placement / privilege preflight =================
insert into t.results(label,pass,detail) select 'EXT pgvector lives in schema extensions', n.nspname='extensions', n.nspname from pg_extension e join pg_namespace n on n.oid=e.extnamespace where e.extname='vector';
insert into t.results(label,pass,detail) select 'EXT authenticated and service_role have USAGE on extensions (granted by the migration, not by the harness)', has_schema_privilege('authenticated','extensions','usage') and has_schema_privilege('service_role','extensions','usage'), 'checked';
insert into t.results(label,pass,detail) select 'EXT anon has NO usage on extensions in this harness (nothing pre-granted)', not has_schema_privilege('anon','extensions','usage'), 'checked';

-- ================= workspace deletion, conversation cascade, lineage =================
select t.works('WS workspace','authenticated','A',$q$insert into public.workspaces(id,name) values ('{wsx}','ws')$q$);
select t.works('WS conversation in it','authenticated','A',$q$insert into public.conversations(id,workspace_id,title) values ('{cvw}','{wsx}','c')$q$);
select t.d('W1','A','walrus seals gather fifty glass buoys near northern icebergs'); select t.mk_ans('MW1','cvw','Walrus seals gather fifty glass buoys near northern icebergs, they say.'); select t.mk_src('sW1','MW1','cW1',false);
select t.mk_ans('MW2','cvw','Follow-up.','processing'); select t.mk_ctx('MW2', array['MW1']);
-- R1: deleting a workspace DETACHES its conversations; nothing is lost, nothing is redacted
select t.works('WS link W1 into the workspace','authenticated','A',$q$insert into public.workspace_documents(workspace_id,document_id) values ('{wsx}','{W1}')$q$);
select t.works('WS second workspace + conversation (must stay attached)','authenticated','A',$q$insert into public.workspaces(id,name) values ('{wsy}','other')$q$);
select t.works('WS ...its conversation','authenticated','A',$q$insert into public.conversations(id,workspace_id,title) values ('{cvy}','{wsy}','c2')$q$);
select t.chk('WS before: citation rows for MW1','postgres',null,$q$select count(*)::text from public.message_sources where message_id='{MW1}'$q$,'1');
select t.fails('WS B cannot detach A''s conversation','authenticated','B',$q$update public.conversations set workspace_id = null where id='{cvw}'$q$);
select t.fails('WS A cannot forge the former-workspace label','authenticated','A',$q$update public.conversations set former_workspace_name='x', workspace_deleted_at=now() where id='{cvw}'$q$);
select t.fails('WS A cannot insert a conversation with a forged former-workspace label','authenticated','A',$q$insert into public.conversations(id,title,former_workspace_name,workspace_deleted_at) values ('{cvz}','z','x',now())$q$);
select t.chk('WS B''s delete of A''s workspace removes nothing','authenticated','B',$q$with d as (delete from public.workspaces where id='{wsx}' returning 1) select count(*)::text from d$q$,'0');
select t.chk('WS B did not delete it (1 row remains)','postgres',null,$q$select count(*)::text from public.workspaces where id='{wsx}'$q$,'1');
select t.works('WS owner deletes the workspace (conversation exists)','authenticated','A',$q$delete from public.workspaces where id='{wsx}'$q$);
select t.chk('WS R1 workspace is gone','postgres',null,$q$select count(*)::text from public.workspaces where id='{wsx}'$q$,'0');
select t.chk('WS R1 its document links are gone','postgres',null,$q$select count(*)::text from public.workspace_documents where workspace_id='{wsx}'$q$,'0');
select t.chk('WS R1 conversation survives, detached, same owner','postgres',null,$q$select (workspace_id is null)::text||':'||(owner_id='{A}')::text from public.conversations where id='{cvw}'$q$,'true:true');
select t.chk('WS R1 its messages and context survive intact','postgres',null,$q$select (select count(*) from public.messages where conversation_id='{cvw}')||':'||(select count(*) from public.message_context where conversation_id='{cvw}')$q$,'4:1');
select t.chk('WS R1 conversation text is not redacted by a workspace deletion','postgres',null,$q$select (content = 'Walrus seals gather fifty glass buoys near northern icebergs, they say.')::text||':'||coalesce(redacted_at::text,'none') from public.messages where id='{MW1}'$q$,'true:none');
select t.chk('WS R1 former workspace label and deletion time are kept','postgres',null,$q$select former_workspace_name||':'||(workspace_deleted_at is not null)::text from public.conversations where id='{cvw}'$q$,'ws:true');
select t.chk('WS R1 the owner can still read the detached conversation (browser view)','authenticated','A',$q$select (select count(*) from public.conversations where id='{cvw}')||':'||(select count(*) from public.messages where conversation_id='{cvw}')$q$,'1:4');
select t.chk('WS R1 another owner cannot see it','authenticated','B',$q$select (select count(*) from public.conversations where id='{cvw}')||':'||(select count(*) from public.messages where conversation_id='{cvw}')$q$,'0:0');
select t.chk('WS R1 the other workspace''s conversation stays attached, no label','postgres',null,$q$select (workspace_id='{wsy}')::text||':'||coalesce(former_workspace_name,'none') from public.conversations where id='{cvy}'$q$,'true:none');
select t.fails('WS R1 the deleted workspace can no longer be a retrieval scope','authenticated','A',$q$select count(*) from public.search_chunks_keyword('walrus','workspace_plus_vault','{wsx}')$q$);
select t.chk('WS R1 the Vault document is still searchable on its own','authenticated','A',$q$select count(*)::text from public.search_chunks_keyword('walrus','vault')$q$,'1');
select t.chk('WS R1 Vault document, text, chunk and embedding data survive','postgres',null,$q$select (select count(*) from public.documents where id='{W1}')||':'||(select count(*) from public.chunks where document_id='{W1}')$q$,'1:1');
select t.chk('WS R1 historical citation rows still point at the document','postgres',null,$q$select count(*)::text from public.message_sources where message_id='{MW1}' and document_id='{W1}'$q$,'1');
select t.be('W1');
select t.chk('WS the Forget still reaches the detached conversation: pending task + derived task for the follow-up','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{W1}'$q$,'2');
select t.works('WS delete the conversation','authenticated','A',$q$delete from public.conversations where id='{cvw}'$q$);
select t.chk('WS cascade removed messages, context, tasks','postgres',null,$q$select ((select count(*) from public.messages where conversation_id='{cvw}')+(select count(*) from public.message_context where conversation_id='{cvw}')+(select count(*) from public.redaction_tasks where document_id='{W1}'))::text$q$,'0');
select t.chk('WS the document survived the workspace deletion','postgres',null,$q$select count(*)::text from public.documents where id='{W1}'$q$,'1');
select t.purge('W1');
select t.works('WS finish_forget is not blocked by the vanished conversation','service_role',null,$q$select t.finish('W1','A')$q$);


-- ================= R2: an EMPTY recorded context is still a recorded context =================
select t.works('R2 conversation','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvr2}','r2')$q$);
select t.mk_ans('RP','cvr2','Earlier answer.'); 
select t.mk_ans('RC','cvr2','Answer being generated.','processing');
select t.chk('R2 never recorded: no marker','postgres',null,$q$select (context_recorded_at is null)::text from public.messages where id='{RC}'$q$,'true');
select t.chk('R2 first recording is the empty list','service_role',null,$q$select public.record_message_context('{RC}', array[]::uuid[])::text$q$,'0');
select t.chk('R2 ...marker set although there are 0 rows','postgres',null,$q$select (context_recorded_at is not null)::text||':'||(select count(*) from public.message_context where message_id='{RC}') from public.messages where id='{RC}'$q$,'true:0');
select t.chk('R2 identical empty retry while processing is a no-op','service_role',null,$q$select public.record_message_context('{RC}', array[]::uuid[])::text$q$,'0');
update public.messages set status='completed' where id = t.id('RC');
select t.chk('R2 identical empty retry after completion is a no-op','service_role',null,$q$select public.record_message_context('{RC}', array[]::uuid[])::text$q$,'0');
select t.chk('R2 non-empty list after completion is refused (NB001)','service_role',null,$q$select public.record_message_context('{RC}', array['{RP}']::uuid[])::text$q$,'ERR NB001: context of answer '||t.id('RC')||' was already recorded and cannot change after generation');
select t.chk('R2 ...stored context is still empty','postgres',null,$q$select count(*)::text from public.message_context where message_id='{RC}'$q$,'0');
select t.mk_ans('RD','cvr2','Second answer.','processing');
select t.chk('R2 RD: first recording is empty','service_role',null,$q$select public.record_message_context('{RD}', array[]::uuid[])::text$q$,'0');
select t.chk('R2 empty then non-empty WHILE processing replaces','service_role',null,$q$select public.record_message_context('{RD}', array['{RP}']::uuid[])::text$q$,'1');
select t.chk('R2 ...then back to empty while processing','service_role',null,$q$select public.record_message_context('{RD}', array[]::uuid[])::text$q$,'0');
select t.chk('R2 ...no rows left','postgres',null,$q$select count(*)::text from public.message_context where message_id='{RD}'$q$,'0');
update public.messages set status='failed' where id = t.id('RD');
select t.chk('R2 a failed answer also refuses a different list after an empty recording','service_role',null,$q$select public.record_message_context('{RD}', array['{RP}']::uuid[])::text$q$,'ERR NB001: context of answer '||t.id('RD')||' was already recorded and cannot change after generation');
select t.mk_ans('RE','cvr2','Completed and never recorded.');
select t.chk('R2 a completed answer with NO recording can still be recorded once (unchanged rule)','service_role',null,$q$select public.record_message_context('{RE}', array['{RP}']::uuid[])::text$q$,'1');
select t.works('R2 other conversation + message','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvr3}','r3')$q$);
select t.mk_ans('RX','cvr3','Elsewhere.');
select t.mk_ans('RF','cvr2','Fresh answer.','processing');
select t.fails('R2 a message from another conversation is refused as context','service_role',null,$q$select public.record_message_context('{RF}', array['{RX}']::uuid[])$q$);
select t.chk('R2 ...and nothing was recorded','postgres',null,$q$select (select count(*) from public.message_context where message_id='{RF}')||':'||(context_recorded_at is null)::text from public.messages where id='{RF}'$q$,'0:true');
select t.mk_ans('RG','cvr2','Marker survives a refused call.','processing');
select t.fails('R2 duplicate ids refused on a never-recorded answer','service_role',null,$q$select public.record_message_context('{RG}', array['{RP}','{RP}']::uuid[])$q$);
select t.chk('R2 ...still no marker','postgres',null,$q$select (context_recorded_at is null)::text from public.messages where id='{RG}'$q$,'true');

-- ================= R3: remap must be exactly the surviving set, with the same words =================
select t.d('RX1','A','xenon alpha'); select t.d('RY1','A','yttrium beta'); select t.d('RZ1','A','zinc gamma');
select t.mk_ans('MR3','cv','Alpha from X here. Beta from Y here. Gamma from Z here.');
select t.mk_src('sRX','MR3','cRX1',true); select t.mk_src('sRY','MR3','cRY1',true); select t.mk_src('sRZ','MR3','cRZ1',true);
select t.mk_seg('sega','MR3','Alpha from X here.',array['sRX']);
select t.mk_seg('segb','MR3','Beta from Y here.',array['sRY']);
select t.mk_seg('segc','MR3','Gamma from Z here.',array['sRZ']);
select t.mk_ans('MR3o','cv','Some other answer text here.'); select t.mk_src('sRO','MR3o','cRY1',true); select t.mk_seg('sego','MR3o','Some other answer text here.',array['sRO']);
select t.be('RX1');
select t.task_is('R3 setup: cut task pending for MR3','MR3','redact_cited_segments:pending');
-- snapshot of everything a refused call must leave alone
create function t.r3snap() returns text language sql as $$
  select md5(coalesce((select content from public.messages where id=t.id('MR3')),'')
    ||coalesce((select string_agg(id::text||':'||start_offset||'-'||end_offset||':'||ordinal, ',' order by id) from public.message_segments where message_id=t.id('MR3')),'')
    ||coalesce((select string_agg(segment_id::text||':'||document_id::text, ',' order by segment_id, document_id) from public.segment_sources where message_id=t.id('MR3')),'')
    ||coalesce((select string_agg(status, ',') from public.redaction_tasks where message_id=t.id('MR3') and document_id=t.id('RX1')),'')) $$;
create table t.r3 (k text primary key, v text);
insert into t.r3 values ('base', t.r3snap());
create function t.r3call(p_remap text, p_text text default '[removed] Beta from Y here. Gamma from Z here.') returns text language plpgsql as $$
begin return t.err('service_role', format($f$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{MR3}' and document_id='{RX1}'), '{A}', md5((select content from public.messages where id='{MR3}')), %L, %L::jsonb)$f$, p_text, p_remap)); end $$;
select t.ok('R3 duplicate id (right count, one survivor repeated, one omitted) is refused', t.r3call('[{"segment_id":"{segb}","start":10,"end":27},{"segment_id":"{segb}","start":28,"end":46}]') like '22023:%');
select t.ok('R3 ...nothing changed', t.r3snap() = (select v from t.r3 where k='base'));
select t.ok('R3 the SAME survivor twice with the SAME range (second survivor omitted) is refused', t.r3call('[{"segment_id":"{segb}","start":10,"end":27},{"segment_id":"{segb}","start":10,"end":27}]') like '22023:%');
select t.ok('R3 ...nothing changed (identical duplicate)', t.r3snap() = (select v from t.r3 where k='base'));
select t.ok('R3 omitted survivor refused', t.r3call('[{"segment_id":"{segb}","start":10,"end":27}]') like '22023:%');
select t.ok('R3 empty remap refused (two survivors)', t.r3call('[]') like '22023:%');
select t.ok('R3 extra: the segment being removed is not a survivor', t.r3call('[{"segment_id":"{segb}","start":10,"end":27},{"segment_id":"{segc}","start":28,"end":46},{"segment_id":"{sega}","start":0,"end":9}]') like '22023:%');
select t.ok('R3 a segment of another message is refused', t.r3call('[{"segment_id":"{segb}","start":10,"end":27},{"segment_id":"{sego}","start":28,"end":46}]') like '22023:%');
select t.ok('R3 an unknown segment id is refused', t.r3call('[{"segment_id":"{segb}","start":10,"end":27},{"segment_id":"00000000-0000-4000-8000-000000000000","start":28,"end":46}]') like '22023:%');
select t.ok('R3 end beyond the new text refused', t.r3call('[{"segment_id":"{segb}","start":10,"end":27},{"segment_id":"{segc}","start":28,"end":47}]') like '22023:%');
select t.ok('R3 empty range refused', t.r3call('[{"segment_id":"{segb}","start":10,"end":10},{"segment_id":"{segc}","start":28,"end":46}]') like '22023:%');
select t.ok('R3 reversed range refused', t.r3call('[{"segment_id":"{segb}","start":27,"end":10},{"segment_id":"{segc}","start":28,"end":46}]') like '22023:%');
select t.ok('R3 negative start refused', t.r3call('[{"segment_id":"{segb}","start":-1,"end":27},{"segment_id":"{segc}","start":28,"end":46}]') like '22023:%');
select t.ok('R3 missing field refused (not silently accepted)', t.r3call('[{"segment_id":"{segb}","end":27},{"segment_id":"{segc}","start":28,"end":46}]') like '22023:%');
select t.ok('R3 text instead of a number gives the clean error code', t.r3call('[{"segment_id":"{segb}","start":"abc","end":27},{"segment_id":"{segc}","start":28,"end":46}]') like '22023:%');
select t.ok('R3 a fractional offset gives the clean error code', t.r3call('[{"segment_id":"{segb}","start":10.5,"end":27},{"segment_id":"{segc}","start":28,"end":46}]') like '22023:%');
select t.ok('R3 a segment_id that is not a uuid gives the clean error code', t.r3call('[{"segment_id":"nope","start":10,"end":27},{"segment_id":"{segc}","start":28,"end":46}]') like '22023:%');
select t.ok('R3 non-array refused', t.r3call('{"segment_id":"{segb}","start":10,"end":27}') like '22023:%');
select t.ok('R3 ranges that swap the two survivors (valid ids, in range, WRONG words) are refused', t.r3call('[{"segment_id":"{segb}","start":28,"end":46},{"segment_id":"{segc}","start":10,"end":27}]') like '22023:%');
select t.ok('R3 a range that is one character off is refused', t.r3call('[{"segment_id":"{segb}","start":10,"end":26},{"segment_id":"{segc}","start":28,"end":46}]') like '22023:%');
select t.ok('R3 all refusals left message, segments, links and task untouched', t.r3snap() = (select v from t.r3 where k='base'));
select t.works('R3 the exact one-to-one mapping works','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{MR3}' and document_id='{RX1}'), '{A}', md5((select content from public.messages where id='{MR3}')), '[removed] Beta from Y here. Gamma from Z here.', '[{"segment_id":"{segb}","start":10,"end":27},{"segment_id":"{segc}","start":28,"end":46}]'::jsonb)$q$);
select t.chk('R3 ...survivors point at their own words','postgres',null,$q$select string_agg(substr(m.content, g.start_offset+1, g.end_offset-g.start_offset), ' | ' order by g.ordinal) from public.message_segments g join public.messages m on m.id=g.message_id where g.message_id='{MR3}'$q$,'Beta from Y here. | Gamma from Z here.');
select t.chk('R3 ...task done, removed passage gone','postgres',null,$q$select (select status from public.redaction_tasks where message_id='{MR3}' and document_id='{RX1}')||':'||(position('Alpha from X' in content)=0)::text from public.messages where id='{MR3}'$q$,'done:true');

-- ================= F2: review removal propagates through prompt descendants =================
select t.d('FD','A','a short unrelated source note');
select t.mk_ans('FROOT','cv','An answer kept for owner review.');
select t.mk_src('sFROOT','FROOT','cFD',false);
select t.mk_ans('FCH1','cv','A follow-up that used the first answer.');
select t.mk_ans('FCH2','cv','A second-generation follow-up.');
select t.mk_ans('FSIB','cv','An unrelated sibling answer.');
select t.works('F2 record first descendant context','service_role',null,$q$select public.record_message_context('{FCH1}',array['{FROOT}']::uuid[])$q$);
select t.works('F2 record second descendant context','service_role',null,$q$select public.record_message_context('{FCH2}',array['{FCH1}']::uuid[])$q$);
select t.be('FD');
select t.chk('F2 root is awaiting review','postgres',null,$q$select status from public.redaction_tasks where document_id='{FD}' and message_id='{FROOT}'$q$,'awaiting_review');
insert into t.ids select 'FROOT_TASK', id from public.redaction_tasks where document_id=t.id('FD') and message_id=t.id('FROOT');
select t.purge('FD');
select t.works('F2 source document can finish before review decision','service_role',null,$q$select t.finish('FD','A')$q$);
select t.chk('F2 source document is gone before review removal','postgres',null,$q$select count(*)::text from public.documents where id='{FD}'$q$,'0');
select t.works('F2 owner removes reviewed root answer','authenticated','A',$q$select public.review_remove_answer('{FROOT_TASK}')$q$);
select t.chk('F2 root answer redacted','postgres',null,$q$select fully_redacted::text from public.messages where id='{FROOT}'$q$,'true');
select t.chk('F2 first-generation descendant redacted','postgres',null,$q$select fully_redacted::text from public.messages where id='{FCH1}'$q$,'true');
select t.chk('F2 second-generation descendant redacted even through a redacted parent','postgres',null,$q$select fully_redacted::text from public.messages where id='{FCH2}'$q$,'true');
select t.chk('F2 unrelated sibling preserved','postgres',null,$q$select fully_redacted::text from public.messages where id='{FSIB}'$q$,'false');
select t.chk('F2 durable derived audit rows survive source deletion','postgres',null,$q$select count(*)::text||':'||min(status)||':'||max(status) from public.redaction_tasks where document_id='{FD}' and origin='derived' and message_id in ('{FCH1}','{FCH2}')$q$,'2:done:done');
select t.chk('F2 propagation records graph depth','postgres',null,$q$select string_agg(depth::text,',' order by depth) from public.redaction_tasks where document_id='{FD}' and origin='derived' and message_id in ('{FCH1}','{FCH2}')$q$,'1,2');
select t.works('F2 repeat owner removal is idempotent','authenticated','A',$q$select public.review_remove_answer('{FROOT_TASK}')$q$);
select t.chk('F2 repeat does not duplicate descendants','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{FD}' and origin='derived'$q$,'2');

-- ================= F5: a valid lease is required, not merely a matching job =================
select t.d('F5_BAD','A','a source used to test a stale worker token');
select t.be('F5_BAD');
select t.purge('F5_BAD');
select t.chk('F5 wrong token cannot finish Forget','service_role',null,$q$select public.finish_forget('{F5_BAD}','{A}',(select id from public.processing_jobs where target_id='{F5_BAD}'),gen_random_uuid())::text$q$,'ERR 55000: Forget job lease is missing, expired, or no longer owned');
select t.chk('F5 wrong token leaves document present','postgres',null,$q$select count(*)::text from public.documents where id='{F5_BAD}'$q$,'1');

-- ================= P1: approved placeholder wording, exact =================
select t.ok('P1 _redact_whole uses the approved wording', position('[Answer removed because it may contain information derived from a deleted source.]' in pg_get_functiondef('public._redact_whole(uuid,text)'::regprocedure)) > 0);
select t.ok('P1 the old wording is gone from every public function', not exists (select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace and n.nspname='public' where p.prosrc like '%it may have used a source you deleted%'));

-- ================= O1: orphan sweep candidates (names only; the Worker deletes through the Storage API) =================
select t.d('O1_OS1','A','live doc'); select t.d('O1_OS2','A','forgotten doc'); select t.d('O1_OS3','A','third doc');
select public.begin_forget(t.id('O1_OS2'), t.id('A'));
select t.works('O1 live document object (old)','postgres',null,$q$insert into storage.objects(bucket_id,name,created_at) values ('vault','{A}/original/{O1_OS1}.pdf', now()-interval '2 days')$q$);
select t.works('O1 tombstoned document object (old)','postgres',null,$q$insert into storage.objects(bucket_id,name,created_at) values ('vault','{A}/original/{O1_OS2}.pdf', now()-interval '2 days')$q$);
select t.works('O1 ORPHAN original (old, no document row)','postgres',null,$q$insert into storage.objects(bucket_id,name,created_at) values ('vault','{A}/original/{O1_orph1}.pdf', now()-interval '2 days')$q$);
select t.works('O1 ORPHAN extracted (old)','postgres',null,$q$insert into storage.objects(bucket_id,name,created_at) values ('vault','{B}/extracted/{O1_orph2}.txt', now()-interval '3 hours')$q$);
select t.works('O1 young orphan (5 minutes: could be an upload that just landed)','postgres',null,$q$insert into storage.objects(bucket_id,name,created_at) values ('vault','{A}/original/{O1_orph3}.pdf', now()-interval '5 minutes')$q$);
select t.works('O1 other bucket','postgres',null,$q$insert into storage.objects(bucket_id,name,created_at) values ('other','{A}/original/{O1_orph4}.pdf', now()-interval '2 days')$q$);
select t.works('O1 malformed name in vault','postgres',null,$q$insert into storage.objects(bucket_id,name,created_at) values ('vault','{A}/notes.txt', now()-interval '2 days')$q$);
select t.works('O1 owner folder differs from the document''s owner','postgres',null,$q$insert into storage.objects(bucket_id,name,created_at) values ('vault','{B}/original/{O1_OS3}.pdf', now()-interval '2 days')$q$);
select t.chk('O1 candidates: exactly the three old orphans','service_role',null,$q$select string_agg(object_name, ',' order by object_name) from public.orphan_vault_objects()$q$,(select string_agg(x, ',' order by x) from unnest(array[t.id('A')||'/original/'||t.id('O1_orph1')||'.pdf', t.id('B')||'/extracted/'||t.id('O1_orph2')||'.txt', t.id('B')||'/original/'||t.id('O1_OS3')||'.pdf']) x));
select t.chk('O1 owner and document ids are returned','service_role',null,$q$select (owner_id='{A}' and document_id='{O1_orph1}')::text from public.orphan_vault_objects() where object_name like '%{O1_orph1}%'$q$,'true');
select t.chk('O1 even the shortest allowed age (10 min) does not list a 5-minute-old file','service_role',null,$q$select count(*)::text from public.orphan_vault_objects(interval '10 minutes') where object_name like '%{O1_orph3}%'$q$,'0');
select t.chk('O1 limit is honoured','service_role',null,$q$select count(*)::text from public.orphan_vault_objects(interval '1 hour', 1)$q$,'1');
select t.fails('O1 age under 10 minutes refused','service_role',null,$q$select * from public.orphan_vault_objects(interval '1 minute')$q$);
select t.fails('O1 limit 0 refused','service_role',null,$q$select * from public.orphan_vault_objects(interval '1 hour', 0)$q$);
select t.fails('O1 limit above 1000 refused','service_role',null,$q$select * from public.orphan_vault_objects(interval '1 hour', 5000)$q$);
select t.fails('O1 signed-in users cannot call it','authenticated','A',$q$select * from public.orphan_vault_objects()$q$);
select t.fails('O1 anon cannot call it','anon',null,$q$select * from public.orphan_vault_objects()$q$);
-- the Worker removes the three through the Storage API; here that is a plain delete from the stand-in table
delete from storage.objects where bucket_id='vault' and name in (select object_name from public.orphan_vault_objects());
select t.chk('O1 after removal nothing is listed (idempotent)','service_role',null,$q$select count(*)::text from public.orphan_vault_objects()$q$,'0');
select t.chk('O1 repeated sweep lists nothing again','service_role',null,$q$select count(*)::text from public.orphan_vault_objects()$q$,'0');
select t.chk('O1 live, tombstoned, young, other-bucket and malformed objects were never listed (all five still present)','postgres',null,$q$select count(*)::text from storage.objects where (bucket_id,name) in (('vault','{A}/original/{O1_OS1}.pdf'),('vault','{A}/original/{O1_OS2}.pdf'),('vault','{A}/original/{O1_orph3}.pdf'),('other','{A}/original/{O1_orph4}.pdf'),('vault','{A}/notes.txt'))$q$,'5');
-- once the document row is gone (finish_forget) the tombstoned document's leftover file becomes a candidate
select public.begin_forget(t.id('O1_OS2'), t.id('A')); select t.be('O1_OS2'); select t.purge('O1_OS2');
select t.works('O1 finish_forget O1_OS2','service_role',null,$q$select t.finish('O1_OS2','A')$q$);
select t.chk('O1 ...now its leftover file is a candidate','service_role',null,$q$select count(*)::text from public.orphan_vault_objects() where object_name like '%{O1_OS2}%'$q$,'1');
select t.chk('O1 ...and the live document''s file still is not','service_role',null,$q$select count(*)::text from public.orphan_vault_objects() where object_name like '%{O1_OS1}%'$q$,'0');

-- ================= Q1: an expired lease is no authority, even if nobody reclaimed the job =================
select t.d('LQ','A','lynx'); select t.mk_ans('MLQ','cv','About lynxes.'); select t.mk_src('sLQ','MLQ','cLQ',false);
select t.be('LQ');
-- earlier sections left other forget jobs open; close them so claim_job can only hand out LQ's job
update public.processing_jobs set status='completed', claim_token=null, locked_until=null, locked_by=null where job_type='forget' and target_id <> t.id('LQ') and status in ('queued','processing','retryable_failure');
insert into t.ids select 'lqj', id from public.processing_jobs where target_id=t.id('LQ') and job_type='forget';
insert into t.ids select 'lqt', (public.claim_job('wq', interval '5 minutes', array['forget'])).claim_token;
select t.chk('Q1 a live lease renews','service_role',null,$q$select public.checkpoint_job('{lqj}','{lqt}','stage1','{"n":1}'::jsonb)::text$q$,'true');
select t.chk('Q1 a live lease can record the Storage step','service_role',null,$q$select public.mark_storage_purged('{lqj}','{lqt}')::text$q$,'true');
update public.processing_jobs set locked_until = now() - interval '1 minute', storage_purged_at = now() where id = t.id('lqj');
create table t.q1 (k text primary key, v text);
grant select on t.q1 to postgres;
insert into t.q1 select 'before', md5(row(stage, checkpoint, status, attempt_count, claim_token, locked_until, storage_purged_at)::text) from public.processing_jobs where id = t.id('lqj');
select t.chk('Q1 expired, not reclaimed: checkpoint refused (cannot resurrect the lease)','service_role',null,$q$select public.checkpoint_job('{lqj}','{lqt}','stage2','{"n":2}'::jsonb)::text$q$,'false');
select t.chk('Q1 expired: mark_storage_purged refused','service_role',null,$q$select public.mark_storage_purged('{lqj}','{lqt}')::text$q$,'false');
select t.chk('Q1 expired: fail_job refused','service_role',null,$q$select public.fail_job('{lqj}','{lqt}','late')::text$q$,'false');
select t.chk('Q1 expired: complete_job refused','service_role',null,$q$select public.complete_job('{lqj}','{lqt}')::text$q$,'false');
select t.chk('F5 expired lease cannot finish Forget','service_role',null,$q$select public.finish_forget('{LQ}','{A}','{lqj}','{lqt}')::text$q$,'ERR 55000: Forget job lease is missing, expired, or no longer owned');
select t.chk('F5 expired finish leaves document present','postgres',null,$q$select count(*)::text from public.documents where id='{LQ}'$q$,'1');
select t.chk('Q1 ...every refused call left the job exactly as it was','postgres',null,$q$select (md5(row(stage, checkpoint, status, attempt_count, claim_token, locked_until, storage_purged_at)::text) = (select v from t.q1 where k='before'))::text from public.processing_jobs where id='{lqj}'$q$,'true');
select t.chk('Q1 another worker can reclaim it (token changes, attempt counted)','service_role',null,$q$select ((public.claim_job('wr', interval '5 minutes', array['forget'])).id = '{lqj}')::text$q$,'true');
select t.chk('Q1 the old token stays dead after the reclaim','service_role',null,$q$select public.checkpoint_job('{lqj}','{lqt}','stage3','{}'::jsonb)::text$q$,'false');
select t.chk('Q1 the new owner of the lease works normally','service_role',null,$q$select public.checkpoint_job('{lqj}',(select claim_token from public.processing_jobs where id='{lqj}'),'stage4','{"n":4}'::jsonb)::text$q$,'true');

-- ================= Worker continuation: a bounded batch is immediately eligible =================
select t.d('BC','A','badger');
select public.begin_forget(t.id('BC'),t.id('A'));
select t.lease('BC');
select t.ok('BC fail_job accepts a continuation release',
  (select public.fail_job(id,claim_token,'Forget batch continuation: 5 pending redaction tasks remain',false)
     from public.processing_jobs where target_id=t.id('BC') and job_type='forget'));
select t.chk('BC continuation does not incur exponential retry delay','postgres',null,
  $q$select status||':'||(next_retry_at<=clock_timestamp())::text from public.processing_jobs where target_id='{BC}'$q$,
  'retryable_failure:true');
select t.purge('BC');
select t.works('BC continuation fixture can still finish after a fresh lease','service_role',null,
  $q$select t.finish('BC','A')$q$);

-- ===== summary.sql =====
\echo ===== SUMMARY =====
select count(*) filter (where pass) as passed, count(*) filter (where not pass) as failed, count(*) as total from t.results;
\echo ===== FAILURES =====
select n,label,detail from t.results where not pass order by n;

