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

do $
begin
  if current_setting('server_version_num')::int < 150000 then
    raise exception 'Postgres 15+ required (composite ON DELETE SET NULL (column)); this server is %', current_setting('server_version');
  end if;
end $;

create schema if not exists extensions;
create extension if not exists vector with schema extensions;

-- The vector type must live in schema "extensions" (the table below refers to extensions.halfvec) and the roles
-- that use it need USAGE on that schema. We grant it ourselves (idempotent; Supabase already does) and then CHECK it,
-- so nothing depends on privileges that happened to be there already.
do $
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
end $;

-- ---------- version guard ----------
do $
begin
  if current_setting('server_version_num')::int < 150000 then
    raise exception 'Postgres 15+ required (this is %)', current_setting('server_version');
  end if;
  if (select string_to_array(extversion, '.')::int[] from pg_extension where extname = 'vector') < array[0,7] then
    raise exception 'pgvector 0.7+ required for halfvec';
  end if;
end $;

-- ---------- helper: keep updated_at fresh ----------
create or replace function public.set_updated_at()
returns trigger language plpgsql set search_path = '' as $
begin new.updated_at = now(); return new; end; $;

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
  sha256             text not null check (sha256 ~ '^[0-9a-f]{64}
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

do $
begin
  if to_regclass('public.redaction_tasks') is null or to_regprocedure('public.evaluate_forget(uuid,uuid,int,int)') is null then
    raise exception 'migration 001 (revised) must be applied first';
  end if;
end $;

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
language plpgsql security definer set search_path = '' as $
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
end $;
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
language plpgsql security definer set search_path = '' as $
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
end $;

-- The last N COMPLETE exchanges before p_message (a user message): a user message plus its completed reply.
-- N = conversations.history_exchanges unless p_limit overrides it. Looks at nothing but the conversation:
-- retrieval scope and retrieved passages cannot change the result. Exchanges whose answer is awaiting
-- redaction or the owner's review are skipped (they cannot be used as context).
create function public.select_history(p_message uuid, p_limit int default null)
returns table (message_id uuid, role text, "position" int)
language plpgsql stable security definer set search_path = '' as $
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
end $;

-- ---------- Forget: follow the context chain ----------
-- Evidence for a follow-up answer = the ORIGINAL text of the upstream redacted answers it was built on
-- (cited segments for a cut answer, the whole text for a wholly redacted one). Redaction has not happened
-- yet at this point: complete_redaction_task refuses to run before evaluate_forget has finished.
create or replace function public._task_evidence(p_task uuid) returns text[]
language plpgsql stable security definer set search_path = '' as $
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
end $;

-- New tasks for answers whose prompt contained an answer that is being redacted.
create or replace function public._extend_chain(p_document uuid) returns int
language plpgsql security definer set search_path = '' as $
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
end $;

-- Supabase's default privileges give anon, authenticated AND service_role EXECUTE on new functions: revoke from all four
-- by name, then grant only what the Worker needs. The helpers and the trigger function stay callable by nobody.
revoke execute on function
  public.check_message_context(), public.record_message_context(uuid, uuid[]), public.select_history(uuid, int),
  public._task_evidence(uuid), public._extend_chain(uuid)
  from public, anon, authenticated, service_role;
grant execute on function public.record_message_context(uuid, uuid[]), public.select_history(uuid, int) to service_role;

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
-- LEGACY SHORTCUT for the pre-existing suites only: marks the Storage step as done without a lease. The new repair suite
-- uses the real mark_storage_purged() with a claimed job instead.
create function t.purge(doc text) returns void language sql as $$ update public.processing_jobs set storage_purged_at = now() where target_id = t.id(doc) and job_type = 'forget' $$;

-- ===== test_policy.sql =====
\set ON_ERROR_STOP off
-- =====================================================================
-- Tiered Forget policy + message_context + history: regression and adversarial tests
-- (run on a fresh DB after 001 + 002 + helpers.sql)
-- =====================================================================
insert into auth.users(id,email) select t.id(n), n||'@x' from unnest(array['A','B']) n;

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

-- ===================== PART 1: history + message_context =====================
select t.works('A conversation for history','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvH}','hist')$q$);
select t.mk_ans('h1','cvH','answer one');
select t.mk_ans('h2','cvH','answer two');
select t.mk_ans('h3','cvH','answer three');
select t.mk_ans('h4','cvH','answer four');
select t.mk_ans('hFail','cvH','broken answer','failed');                    -- reply did not complete: not a complete exchange
insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status,created_at)
  values (t.id('hOrphan'), t.id('A'), t.id('cvH'), null, 'assistant', 'orphan reply', 'completed', clock_timestamp()); -- parent deleted: not an exchange
select t.works('new question Q','authenticated','A',$q$insert into public.messages(id,conversation_id,role,content,retrieval_scope) values ('{hQ}','{cvH}','user','next question','vault')$q$);
select t.chk('default history = last 2 complete exchanges (h3,h4), in order','service_role',null,
  $q$select string_agg(left(content,12), ' | ' order by "position") from public.select_history('{hQ}') h join public.messages m on m.id = h.message_id$q$,
  'question for | answer three | question for | answer four');
select t.chk('history rows = 4 with positions 1..4','service_role',null,$q$select count(*)||':'||min("position")||'-'||max("position") from public.select_history('{hQ}')$q$,'4:1-4');
select t.chk('explicit limit 3','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 3)$q$,'6');
select t.chk('limit 0 returns nothing','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 0)$q$,'0');
select t.chk('failed/orphan exchanges never appear','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 10) where message_id in ('{hFail}','{hFail_q}','{hOrphan}')$q$,'0');
select t.works('A raises the limit to 3 (configurable)','authenticated','A',$q$update public.conversations set history_exchanges = 3 where id='{cvH}'$q$);
select t.chk('default now follows the conversation setting','service_role',null,$q$select count(*)::text from public.select_history('{hQ}')$q$,'6');
select t.fails('limit above 10 rejected','authenticated','A',$q$update public.conversations set history_exchanges = 11 where id='{cvH}'$q$);
select t.fails('negative limit rejected','authenticated','A',$q$update public.conversations set history_exchanges = -1 where id='{cvH}'$q$);
select t.works('B cannot change A history limit (silent no-op)','authenticated','B',$q$update public.conversations set history_exchanges = 0 where id='{cvH}'$q$);
select t.chk('A limit unchanged','service_role',null,$q$select history_exchanges::text from public.conversations where id='{cvH}'$q$,'3');
-- independence from retrieval scope and retrieved passages
select t.works('doc + passages for scope test','service_role',null,$q$select 1$q$);
select t.mk_doc('dH','A','e');
select t.mk_chunk('cH1','dH',0,'some retrieved passage');
select t.mk_src('sH1','h4','cH1',true);
select t.works('change Q scope to workspace-less value','service_role',null,$q$update public.messages set retrieval_scope='workspace' where id='{hQ}'$q$);
select t.chk('history unchanged by scope and retrieved passages','service_role',null,$q$select string_agg(message_id::text, ',' order by "position")  from public.select_history('{hQ}')$q$,
  (select string_agg(t.id(x)::text, ',' order by o) from unnest(array['h2_q','h2','h3_q','h3','h4_q','h4']) with ordinality u(x,o)));
-- message_context
select t.works('answer for Q (processing)','service_role',null,$q$insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status) values ('{hA}','{A}','{cvH}','{hQ}','assistant','','processing')$q$);
select t.works('record the prompt context','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 context rows, prompt order kept','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('recording the identical list again is a no-op','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('still 4 rows','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'4');
-- CHANGED ASSERTION (was: a different list was silently ignored). Now: while the answer is still processing a different list
-- REPLACES the old one atomically; positions restart at 0.
select t.works('different list while processing replaces it','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}']::uuid[])$q$);
select t.chk('replaced: 2 rows, positions 0,1','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'2:0,1');
select t.works('restore the original 4-entry list','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 rows again, positions 0..3','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('B conversation + answer','service_role',null,$q$with c as (insert into public.conversations(id,owner_id) values ('{cvHB}','{B}') returning 1) select 1$q$);
select t.mk_ans('bAns','cvHB','b answer');
select t.fails('context from another conversation','service_role',null,$q$select public.record_message_context('{hA}', array['{bAns}']::uuid[])$q$);
select t.fails('context row with mismatched owner','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{h1}','{cvH}','{B}',9)$q$);
select t.fails('context recorded for a USER message','service_role',null,$q$select public.record_message_context('{hQ}', array['{h1}']::uuid[])$q$);
select t.fails('context newer than the answer','service_role',null,$q$select public.record_message_context('{h1}', array['{h4}']::uuid[])$q$);
select t.fails('message cannot be its own context','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{hA}','{cvH}','{A}',8)$q$);
select t.fails('browser cannot read message_context','authenticated','A',$q$select count(*) from public.message_context$q$);
select t.fails('browser cannot write message_context','authenticated','A',$q$insert into public.message_context(message_id,context_message_id,conversation_id,position) values ('{hA}','{h1}','{cvH}',7)$q$);
select t.fails('browser cannot call record_message_context','authenticated','A',$q$select public.record_message_context('{hA}', array['{h1}']::uuid[])$q$);
select t.fails('browser cannot call select_history','authenticated','A',$q$select * from public.select_history('{hQ}')$q$);
select t.works('deleting a context message removes only its row','service_role',null,$q$delete from public.messages where id='{h3}'$q$);
select t.chk('3 context rows remain','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'3');
select t.works('deleting the answer removes its context','service_role',null,$q$delete from public.messages where id='{hA}'$q$);
select t.chk('no context rows left','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'0');
select t.fails('overlap_hits is internal (service role cannot call)','service_role',null,$q$select public.overlap_hits('x y z a b c d', '{dH}', '{A}')$q$);

-- ===================== PART 2: Forget fixture =====================
select t.works('A conversation cvP','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvP}','policy')$q$);
select t.mk_doc('X','A','1'); select t.mk_doc('Y','A','2');
select t.mk_chunk('cX1','X',0,'the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing');
select t.mk_chunk('cX2','X',1,'project nightingale budget approved at four million two hundred thousand pesos');
select t.mk_chunk('cX3','X',2,'once upon a time in a land far away the auditors gathered');
select t.mk_chunk('cX4','X',3,'of the and in to it is a an the');
select t.mk_chunk('cY1','Y',0,'once upon a time in a land far away there lived a dragon who loved spreadsheets');
select t.mk_chunk('cY2','Y',1,'yangtze river dolphins prefer calm brackish estuaries during spring migration');

select t.mk_ans('aCopy','cvP','According to your notes, the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing, so plan ahead.');
select t.mk_src('s_aCopy','aCopy','cX1',false);
select t.mk_ans('aPara','cvP','Your notes say that reconciling ledger entries every quarter is mandatory prior to a signature under the zanzibar procedure.');
select t.mk_src('s_aPara','aPara','cX1',false);
select t.mk_ans('aShort','cvP','The nightingale budget was four million.');
select t.mk_src('s_aShort','aShort','cX2',false);
select t.mk_ans('aSix','cvP','Note: project nightingale budget approved at four, as I said.');
select t.mk_src('s_aSix','aSix','cX2',false);
select t.mk_ans('aSeven','cvP','Note: project nightingale budget approved at four million, as I said.');
select t.mk_src('s_aSeven','aSeven','cX2',false);
select t.mk_ans('aCommon','cvP','Once upon a time in a land far away, as the saying goes, accountants reconcile.');
select t.mk_src('s_aCommon','aCommon','cX3',false);
select t.mk_ans('aStop','cvP','of the and in to it is a an the, plainly');
select t.mk_src('s_aStop','aStop','cX4',false);
select t.mk_ans('aCutClean','cvP','Quarterly reconciliation is required. In summary, keep your ledgers tidy.');
select t.mk_src('s_aCutClean','aCutClean','cX1',true);
select t.mk_seg('g_aCutClean','aCutClean','Quarterly reconciliation is required.',array['s_aCutClean']);
select t.mk_ans('aCutLeak','cvP','Quarterly reconciliation is required. Remember: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aCutLeak','aCutLeak','cX1',true);
select t.mk_seg('g_aCutLeak','aCutLeak','Quarterly reconciliation is required.',array['s_aCutLeak']);
select t.mk_ans('aMulti','cvP','Quarterly reconciliation is required. Dolphins prefer calm brackish estuaries during spring migration. Also the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aMultiX','aMulti','cX1',true); select t.mk_src('s_aMultiY','aMulti','cY2',true);
select t.mk_seg('g_aMultiX','aMulti','Quarterly reconciliation is required.',array['s_aMultiX']);
select t.mk_seg('g_aMultiY','aMulti','Dolphins prefer calm brackish estuaries during spring migration.',array['s_aMultiY']);
select t.mk_ans('U','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.');
select t.mk_src('s_U','U','cX1',true);
select t.mk_seg('g_U','U','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.',array['s_U']);
select t.mk_ans('D1','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle. Meanwhile the gnomes of accounting audit every folder thoroughly.');
select t.mk_ctx('D1',array['U_q','U']);
select t.mk_ans('D2','cvP','As noted, the gnomes of accounting audit every folder thoroughly every single day.');
select t.mk_ctx('D2',array['D1_q','D1']);
select t.mk_ans('D3','cvP','Thanks. Anything else about spreadsheets?');
select t.mk_ctx('D3',array['D2_q','D2']);
select t.mk_ans('D5','cvP','Folders get rotated seventeen times by auditors every fiscal period.');
select t.mk_ctx('D5',array['U_q','U']);
select t.mk_ans('aKeep','cvP','An unrelated answer about dolphins.');
select t.mk_src('s_aKeep','aKeep','cY2',true);
select t.mk_ans('D4','cvP','Follow-up on the unrelated answer.');
select t.mk_ctx('D4',array['aKeep_q','aKeep']);
select t.mk_ans('aInflight','cvP','','processing');
select t.mk_src('s_aInflight','aInflight','cX1',false);
select t.mk_ans('aPrev','cvP','[Answer removed because it may contain information derived from a deleted source.]');
select t.mk_src('s_aPrev','aPrev','cX1',false);
update public.messages set fully_redacted = true where id = t.id('aPrev');

select t.chk('fixture: aMulti has 2 segments and 2 attributions','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
insert into t.kv select 'job', public.begin_forget(t.id('X'), t.id('A'))::text;
select t.chk('12 retrieved tasks (already-redacted answer skipped)','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'12');
select t.task_is('aPrev has no task','aPrev','NO TASK');
select t.task_is('provisional: aCopy review','aCopy','review_only:pending');
select t.task_is('provisional: aCutClean cut','aCutClean','redact_cited_segments:pending');
select t.chk('nothing evaluated yet','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and evaluated_at is not null$q$,'0');
select t.fails('redaction refused before evaluation (cut task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), 'x')$q$);
select t.fails('redaction refused before evaluation (whole task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'x')$q$);
select t.chk('originals intact before evaluation','postgres',null,$q$select count(*)::text from public.messages where content ilike '%zanzibar protocol requires quarterly%'$q$,'3');

-- a new answer generated mid-Forget must not use a pending-redaction answer as context
select t.mk_ans('aLate','cvP','a late answer','processing');
select t.fails('mid-Forget: pending answer rejected as context','service_role',null,$q$select public.record_message_context('{aLate}', array['{U}']::uuid[])$q$);
select t.chk('mid-Forget: select_history skips pending-redaction exchange','service_role',null,$q$select count(*)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'0');

-- ===================== PART 3: evaluation outcomes =====================
insert into t.kv select 'eval1', public.evaluate_forget(t.id('X'), t.id('A'))::text;
select t.chk('first pass: 15 evaluated, 1 deferred (in flight)','postgres',null,$q$select (v::jsonb->>'evaluated')||'/'||(v::jsonb->>'deferred') from t.kv where k='eval1'$q$,'15/1');
select t.task_is('verbatim copy (uncited) -> whole answer','aCopy','redact_whole_message:pending');
select t.task_is('7-word verbatim run -> whole answer','aSeven','redact_whole_message:pending');
select t.task_is('MISS (documented): paraphrase kept for review','aPara','review_only:awaiting_review');
select t.task_is('MISS (documented): short fact kept for review','aShort','review_only:awaiting_review');
select t.task_is('below threshold (6-word run only): kept for review','aSix','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: phrase also in another doc','aCommon','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: filler-only run','aStop','review_only:awaiting_review');
select t.task_is('cited cut, clean remainder -> cut only','aCutClean','redact_cited_segments:pending');
select t.task_is('cited cut, copied remainder -> escalated to whole','aCutLeak','redact_whole_message:pending');
select t.task_is('multi-document answer with copied tail -> whole','aMulti','redact_whole_message:pending');
select t.task_is('upstream U cut only','U','redact_cited_segments:pending');
select t.task_is('follow-up copying U (text NOT in the document) -> whole','D1','redact_whole_message:pending');
select t.task_is('2nd-step follow-up copying D1 -> whole','D2','redact_whole_message:pending');
select t.task_is('3rd-step benign follow-up -> flagged','D3','review_only:awaiting_review');
select t.task_is('paraphrasing follow-up of U -> flagged','D5','review_only:awaiting_review');
select t.task_is('answer with untainted context -> no task','D4','NO TASK');
select t.task_is('in-flight answer deferred, still unevaluated','aInflight','review_only:pending');
select t.chk('chain depths 0,0,..,1,2,3','postgres',null,$q$select string_agg(distinct depth::text, ',' order by depth::text) from public.redaction_tasks where document_id='{X}'$q$,'0,1,2,3');
select t.chk('overlap counts recorded, no text columns on tasks','postgres',null,$q$select ((select overlap_hits from public.redaction_tasks where message_id='{aCopy}') >= 2)::text||':'||(select count(*) from information_schema.columns where table_name='redaction_tasks' and column_name in ('content','text','excerpt','snippet'))$q$,'true:0');
select t.chk('unexpected overlap counts: aSix=1','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSix}'$q$,'1');
select t.chk('aSeven=2','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSeven}'$q$,'2');
select t.chk('aCommon=0 (shared with Y)','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aCommon}'$q$,'0');
-- retries / interruption
insert into t.kv select 'snap1', t.snap('X');
select t.chk('evaluate again changes nothing','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.chk('begin_forget again: same job','postgres',null,$q$select (public.begin_forget('{X}', '{A}')::text = (select v from t.kv where k='job'))::text$q$,'true');
select t.chk('task table identical after retries','postgres',null,$q$select (t.snap('X') = (select v from t.kv where k='snap1'))::text$q$,'true');
select t.fails('redaction still refused: in-flight answer not compared yet','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.fails('finish refused: unevaluated + pending tasks','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.works('in-flight answer completes (copies the document)','postgres',null,$q$update public.messages set content='Here you go: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.', status='completed' where id='{aInflight}'$q$);
select t.chk('second pass evaluates exactly the deferred answer','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'1');
select t.task_is('in-flight answer now whole','aInflight','redact_whole_message:pending');
select t.chk('16 tasks total','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'16');
select t.chk('A review list = 7 flagged answers (browser view)','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'7');
select t.chk('B review list empty','authenticated','B',$q$select count(*)::text from public.redaction_tasks$q$,'0');

-- ===================== PART 4: redaction, interrupted midway =====================
select t.chk('regression: aMulti has 2 segments + 2 attributions before redaction','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
select t.works('redact aCopy','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('cut U','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), '[removed]')$q$);
select t.works('redact aMulti','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aMulti}'), '{A}', md5((select content from public.messages where id='{aMulti}')), 'IGNORED TEXT')$q$);
select t.chk('whole redaction ignores supplied text (fixed placeholder)','postgres',null,$q$select content from public.messages where id='{aMulti}'$q$,'[Answer removed because it may contain information derived from a deleted source.]');
select t.chk('REGRESSION aMulti: ALL segments gone (both documents)','postgres',null,$q$select count(*)::text from public.message_segments where message_id='{aMulti}'$q$,'0');
select t.chk('REGRESSION aMulti: ALL segment attribution gone (both documents)','postgres',null,$q$select count(*)::text from public.segment_sources where message_id='{aMulti}'$q$,'0');
select t.chk('aMulti: retrieval lineage kept but cited reset','postgres',null,$q$select count(*)||':'||count(*) filter (where cited)||':'||count(distinct document_id) from public.message_sources where message_id='{aMulti}'$q$,'2:0:2');
select t.chk('aMulti marked fully redacted','postgres',null,$q$select fully_redacted::text from public.messages where id='{aMulti}'$q$,'true');
-- crash here: finish must refuse, evaluation must be a no-op, then resume
select t.fails('finish refused mid-way (pending tasks)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('resume: evaluate no-op','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.works('repeat a finished redaction = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('repeat a finished cut = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'DIFFERENT')$q$);
select t.chk('first cut text kept','postgres',null,$q$select content from public.messages where id='{U}'$q$,'[removed]');
select t.works('redact aSeven','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aSeven}'), '{A}')$q$);
select t.works('redact aCutLeak','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutLeak}'), '{A}')$q$);
select t.works('redact aInflight','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aInflight}'), '{A}')$q$);
select t.works('redact D1','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D1}'), '{A}')$q$);
select t.works('redact D2','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D2}'), '{A}')$q$);
select t.fails('cut task needs text','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}')$q$);
select t.works('cut aCutClean (with remap list)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), '[removed] In summary, keep your ledgers tidy.','[]'::jsonb)$q$);
select t.chk('aCutClean segments for X gone, content cut','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aCutClean}')||':'||(select left(content,9) from public.messages where id='{aCutClean}')$q$,'0:[removed]');
select t.fails('system cannot complete a review task','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aPara}'), '{A}')$q$);
select t.chk('pending redactions all done','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and status='pending'$q$,'0');
select t.chk('select_history includes redacted exchange again once done','service_role',null,$q$select (count(*) > 0)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'true');

-- ===================== PART 5: review list actions =====================
insert into t.ids select 'tk_aShort', id from public.redaction_tasks where message_id = t.id('aShort');
insert into t.ids select 'tk_aPara', id from public.redaction_tasks where message_id = t.id('aPara');
insert into t.ids select 'tk_D3', id from public.redaction_tasks where message_id = t.id('D3');
insert into t.ids select 'tk_aCopy', id from public.redaction_tasks where message_id = t.id('aCopy');
select t.fails('B cannot remove A answer','authenticated','B',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('B cannot keep A answer','authenticated','B',$q$select public.review_keep_answer('{tk_aShort}')$q$);
select t.fails('anon cannot call review actions','anon',null,$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('cannot use review action on a finished system task','authenticated','A',$q$select public.review_remove_answer('{tk_aCopy}')$q$);
select t.fails('unknown task id','authenticated','A',$q$select public.review_remove_answer('{nonexistent}')$q$);
select t.works('A one-tap removes aShort','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.works('second tap is a no-op','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.chk('aShort replaced + flagged fully redacted','postgres',null,$q$select (content like '[Answer removed%')||':'||fully_redacted||':'||(select count(*) from public.message_segments where message_id='{aShort}') from public.messages where id='{aShort}'$q$,'true:true:0');
select t.works('A keeps aPara','authenticated','A',$q$select public.review_keep_answer('{tk_aPara}')$q$);
select t.fails('cannot remove after keeping','authenticated','A',$q$select public.review_remove_answer('{tk_aPara}')$q$);
select t.chk('kept answer text untouched','postgres',null,$q$select (content like 'Your notes say%')::text from public.messages where id='{aPara}'$q$,'true');
select t.chk('A review list now 5','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');

-- ===================== PART 6: no document-derived text remains =====================
select t.chk('no SYSTEM-handled answer still contains the document sentence','postgres',null,$q$select count(*)::text from public.messages m where m.content ilike '%zanzibar protocol requires quarterly%'$q$,'0');
select t.chk('no answer contains the elaboration that only appeared in redacted answers','postgres',null,$q$select count(*)::text from public.messages where content ilike '%seventeen step blue folder%' or content ilike '%gnomes of accounting%'$q$,'0');
select t.chk('every remaining verbatim overlap sits in the review list (none elsewhere)','postgres',null,$q$select count(*)::text from public.messages m where public.overlap_hits(m.content,'{X}','{A}','{}',6) >= 1 and not exists (select 1 from public.redaction_tasks r where r.message_id=m.id and r.status in ('awaiting_review','dismissed'))$q$,'0');
select t.chk('active lineage: nothing left pointing at X for system-redacted answers','postgres',null,$q$select count(*)::text from public.segment_sources where document_id='{X}' and message_id in (select message_id from public.redaction_tasks where status='done')$q$,'0');
select t.purge('X');
select t.works('finish_forget (review items do not block it)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('X, chunks and lineage gone','postgres',null,$q$select ((select count(*) from public.documents where id='{X}')+(select count(*) from public.chunks where document_id='{X}')+(select count(*) from public.message_sources where document_id='{X}')+(select count(*) from public.segment_sources where document_id='{X}'))::text$q$,'0');
select t.chk('Y and its chunk intact','postgres',null,$q$select (select count(*) from public.documents where id='{Y}')||':'||(select count(*) from public.chunks where document_id='{Y}')$q$,'1:2');
select t.chk('aMulti Y-lineage row survives','postgres',null,$q$select count(*)::text from public.message_sources where message_id='{aMulti}' and document_id='{Y}'$q$,'1');
select t.chk('aKeep (only Y) untouched','postgres',null,$q$select content from public.messages where id='{aKeep}'$q$,'An unrelated answer about dolphins.');
select t.chk('A review list still 5 after the document is gone','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');
select t.works('A removes flagged follow-up D3 AFTER the document is gone','authenticated','A',$q$select public.review_remove_answer('{tk_D3}')$q$);
select t.chk('review list 4','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'4');
select t.chk('finish_forget twice no-op','postgres',null,$q$select public.finish_forget('{X}', '{A}')::text$q$,'');

-- ===================== PART 7: aggregate report =====================
select t.chk('report row','service_role',null,$q$select answers_affected||'|'||cut_cited_segments||'|'||redacted_whole_retrieved||'|'||redacted_whole_derived||'|'||flagged_total||'|'||flagged_open_retrieved||'|'||flagged_open_derived||'|'||review_removed||'|'||review_kept||'|'||not_yet_evaluated from public.forget_report where document_id='{X}'$q$,'16|2|5|2|7|3|1|2|1|0');
select t.chk('report has no text columns','postgres',null,$q$select count(*)::text from information_schema.columns where table_name='forget_report' and data_type in ('text','character varying','jsonb')$q$,'0');
select t.fails('browser cannot read the report','authenticated','A',$q$select * from public.forget_report$q$);
select t.fails('anon cannot read the report','anon',null,$q$select * from public.forget_report$q$);

-- ===== summary.sql =====
\echo ===== SUMMARY =====
select count(*) filter (where pass) as passed, count(*) filter (where not pass) as failed, count(*) as total from t.results;
\echo ===== FAILURES =====
select n,label,detail from t.results where not pass order by n;

),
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
    or storage_object_key ~ ('^' || owner_id::text || '/original/' || id::text || '\.[a-z0-9]{1,8}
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
-- LEGACY SHORTCUT for the pre-existing suites only: marks the Storage step as done without a lease. The new repair suite
-- uses the real mark_storage_purged() with a claimed job instead.
create function t.purge(doc text) returns void language sql as $$ update public.processing_jobs set storage_purged_at = now() where target_id = t.id(doc) and job_type = 'forget' $$;

-- ===== test_policy.sql =====
\set ON_ERROR_STOP off
-- =====================================================================
-- Tiered Forget policy + message_context + history: regression and adversarial tests
-- (run on a fresh DB after 001 + 002 + helpers.sql)
-- =====================================================================
insert into auth.users(id,email) select t.id(n), n||'@x' from unnest(array['A','B']) n;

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

-- ===================== PART 1: history + message_context =====================
select t.works('A conversation for history','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvH}','hist')$q$);
select t.mk_ans('h1','cvH','answer one');
select t.mk_ans('h2','cvH','answer two');
select t.mk_ans('h3','cvH','answer three');
select t.mk_ans('h4','cvH','answer four');
select t.mk_ans('hFail','cvH','broken answer','failed');                    -- reply did not complete: not a complete exchange
insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status,created_at)
  values (t.id('hOrphan'), t.id('A'), t.id('cvH'), null, 'assistant', 'orphan reply', 'completed', clock_timestamp()); -- parent deleted: not an exchange
select t.works('new question Q','authenticated','A',$q$insert into public.messages(id,conversation_id,role,content,retrieval_scope) values ('{hQ}','{cvH}','user','next question','vault')$q$);
select t.chk('default history = last 2 complete exchanges (h3,h4), in order','service_role',null,
  $q$select string_agg(left(content,12), ' | ' order by "position") from public.select_history('{hQ}') h join public.messages m on m.id = h.message_id$q$,
  'question for | answer three | question for | answer four');
select t.chk('history rows = 4 with positions 1..4','service_role',null,$q$select count(*)||':'||min("position")||'-'||max("position") from public.select_history('{hQ}')$q$,'4:1-4');
select t.chk('explicit limit 3','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 3)$q$,'6');
select t.chk('limit 0 returns nothing','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 0)$q$,'0');
select t.chk('failed/orphan exchanges never appear','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 10) where message_id in ('{hFail}','{hFail_q}','{hOrphan}')$q$,'0');
select t.works('A raises the limit to 3 (configurable)','authenticated','A',$q$update public.conversations set history_exchanges = 3 where id='{cvH}'$q$);
select t.chk('default now follows the conversation setting','service_role',null,$q$select count(*)::text from public.select_history('{hQ}')$q$,'6');
select t.fails('limit above 10 rejected','authenticated','A',$q$update public.conversations set history_exchanges = 11 where id='{cvH}'$q$);
select t.fails('negative limit rejected','authenticated','A',$q$update public.conversations set history_exchanges = -1 where id='{cvH}'$q$);
select t.works('B cannot change A history limit (silent no-op)','authenticated','B',$q$update public.conversations set history_exchanges = 0 where id='{cvH}'$q$);
select t.chk('A limit unchanged','service_role',null,$q$select history_exchanges::text from public.conversations where id='{cvH}'$q$,'3');
-- independence from retrieval scope and retrieved passages
select t.works('doc + passages for scope test','service_role',null,$q$select 1$q$);
select t.mk_doc('dH','A','e');
select t.mk_chunk('cH1','dH',0,'some retrieved passage');
select t.mk_src('sH1','h4','cH1',true);
select t.works('change Q scope to workspace-less value','service_role',null,$q$update public.messages set retrieval_scope='workspace' where id='{hQ}'$q$);
select t.chk('history unchanged by scope and retrieved passages','service_role',null,$q$select string_agg(message_id::text, ',' order by "position")  from public.select_history('{hQ}')$q$,
  (select string_agg(t.id(x)::text, ',' order by o) from unnest(array['h2_q','h2','h3_q','h3','h4_q','h4']) with ordinality u(x,o)));
-- message_context
select t.works('answer for Q (processing)','service_role',null,$q$insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status) values ('{hA}','{A}','{cvH}','{hQ}','assistant','','processing')$q$);
select t.works('record the prompt context','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 context rows, prompt order kept','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('recording the identical list again is a no-op','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('still 4 rows','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'4');
-- CHANGED ASSERTION (was: a different list was silently ignored). Now: while the answer is still processing a different list
-- REPLACES the old one atomically; positions restart at 0.
select t.works('different list while processing replaces it','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}']::uuid[])$q$);
select t.chk('replaced: 2 rows, positions 0,1','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'2:0,1');
select t.works('restore the original 4-entry list','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 rows again, positions 0..3','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('B conversation + answer','service_role',null,$q$with c as (insert into public.conversations(id,owner_id) values ('{cvHB}','{B}') returning 1) select 1$q$);
select t.mk_ans('bAns','cvHB','b answer');
select t.fails('context from another conversation','service_role',null,$q$select public.record_message_context('{hA}', array['{bAns}']::uuid[])$q$);
select t.fails('context row with mismatched owner','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{h1}','{cvH}','{B}',9)$q$);
select t.fails('context recorded for a USER message','service_role',null,$q$select public.record_message_context('{hQ}', array['{h1}']::uuid[])$q$);
select t.fails('context newer than the answer','service_role',null,$q$select public.record_message_context('{h1}', array['{h4}']::uuid[])$q$);
select t.fails('message cannot be its own context','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{hA}','{cvH}','{A}',8)$q$);
select t.fails('browser cannot read message_context','authenticated','A',$q$select count(*) from public.message_context$q$);
select t.fails('browser cannot write message_context','authenticated','A',$q$insert into public.message_context(message_id,context_message_id,conversation_id,position) values ('{hA}','{h1}','{cvH}',7)$q$);
select t.fails('browser cannot call record_message_context','authenticated','A',$q$select public.record_message_context('{hA}', array['{h1}']::uuid[])$q$);
select t.fails('browser cannot call select_history','authenticated','A',$q$select * from public.select_history('{hQ}')$q$);
select t.works('deleting a context message removes only its row','service_role',null,$q$delete from public.messages where id='{h3}'$q$);
select t.chk('3 context rows remain','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'3');
select t.works('deleting the answer removes its context','service_role',null,$q$delete from public.messages where id='{hA}'$q$);
select t.chk('no context rows left','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'0');
select t.fails('overlap_hits is internal (service role cannot call)','service_role',null,$q$select public.overlap_hits('x y z a b c d', '{dH}', '{A}')$q$);

-- ===================== PART 2: Forget fixture =====================
select t.works('A conversation cvP','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvP}','policy')$q$);
select t.mk_doc('X','A','1'); select t.mk_doc('Y','A','2');
select t.mk_chunk('cX1','X',0,'the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing');
select t.mk_chunk('cX2','X',1,'project nightingale budget approved at four million two hundred thousand pesos');
select t.mk_chunk('cX3','X',2,'once upon a time in a land far away the auditors gathered');
select t.mk_chunk('cX4','X',3,'of the and in to it is a an the');
select t.mk_chunk('cY1','Y',0,'once upon a time in a land far away there lived a dragon who loved spreadsheets');
select t.mk_chunk('cY2','Y',1,'yangtze river dolphins prefer calm brackish estuaries during spring migration');

select t.mk_ans('aCopy','cvP','According to your notes, the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing, so plan ahead.');
select t.mk_src('s_aCopy','aCopy','cX1',false);
select t.mk_ans('aPara','cvP','Your notes say that reconciling ledger entries every quarter is mandatory prior to a signature under the zanzibar procedure.');
select t.mk_src('s_aPara','aPara','cX1',false);
select t.mk_ans('aShort','cvP','The nightingale budget was four million.');
select t.mk_src('s_aShort','aShort','cX2',false);
select t.mk_ans('aSix','cvP','Note: project nightingale budget approved at four, as I said.');
select t.mk_src('s_aSix','aSix','cX2',false);
select t.mk_ans('aSeven','cvP','Note: project nightingale budget approved at four million, as I said.');
select t.mk_src('s_aSeven','aSeven','cX2',false);
select t.mk_ans('aCommon','cvP','Once upon a time in a land far away, as the saying goes, accountants reconcile.');
select t.mk_src('s_aCommon','aCommon','cX3',false);
select t.mk_ans('aStop','cvP','of the and in to it is a an the, plainly');
select t.mk_src('s_aStop','aStop','cX4',false);
select t.mk_ans('aCutClean','cvP','Quarterly reconciliation is required. In summary, keep your ledgers tidy.');
select t.mk_src('s_aCutClean','aCutClean','cX1',true);
select t.mk_seg('g_aCutClean','aCutClean','Quarterly reconciliation is required.',array['s_aCutClean']);
select t.mk_ans('aCutLeak','cvP','Quarterly reconciliation is required. Remember: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aCutLeak','aCutLeak','cX1',true);
select t.mk_seg('g_aCutLeak','aCutLeak','Quarterly reconciliation is required.',array['s_aCutLeak']);
select t.mk_ans('aMulti','cvP','Quarterly reconciliation is required. Dolphins prefer calm brackish estuaries during spring migration. Also the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aMultiX','aMulti','cX1',true); select t.mk_src('s_aMultiY','aMulti','cY2',true);
select t.mk_seg('g_aMultiX','aMulti','Quarterly reconciliation is required.',array['s_aMultiX']);
select t.mk_seg('g_aMultiY','aMulti','Dolphins prefer calm brackish estuaries during spring migration.',array['s_aMultiY']);
select t.mk_ans('U','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.');
select t.mk_src('s_U','U','cX1',true);
select t.mk_seg('g_U','U','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.',array['s_U']);
select t.mk_ans('D1','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle. Meanwhile the gnomes of accounting audit every folder thoroughly.');
select t.mk_ctx('D1',array['U_q','U']);
select t.mk_ans('D2','cvP','As noted, the gnomes of accounting audit every folder thoroughly every single day.');
select t.mk_ctx('D2',array['D1_q','D1']);
select t.mk_ans('D3','cvP','Thanks. Anything else about spreadsheets?');
select t.mk_ctx('D3',array['D2_q','D2']);
select t.mk_ans('D5','cvP','Folders get rotated seventeen times by auditors every fiscal period.');
select t.mk_ctx('D5',array['U_q','U']);
select t.mk_ans('aKeep','cvP','An unrelated answer about dolphins.');
select t.mk_src('s_aKeep','aKeep','cY2',true);
select t.mk_ans('D4','cvP','Follow-up on the unrelated answer.');
select t.mk_ctx('D4',array['aKeep_q','aKeep']);
select t.mk_ans('aInflight','cvP','','processing');
select t.mk_src('s_aInflight','aInflight','cX1',false);
select t.mk_ans('aPrev','cvP','[Answer removed because it may contain information derived from a deleted source.]');
select t.mk_src('s_aPrev','aPrev','cX1',false);
update public.messages set fully_redacted = true where id = t.id('aPrev');

select t.chk('fixture: aMulti has 2 segments and 2 attributions','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
insert into t.kv select 'job', public.begin_forget(t.id('X'), t.id('A'))::text;
select t.chk('12 retrieved tasks (already-redacted answer skipped)','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'12');
select t.task_is('aPrev has no task','aPrev','NO TASK');
select t.task_is('provisional: aCopy review','aCopy','review_only:pending');
select t.task_is('provisional: aCutClean cut','aCutClean','redact_cited_segments:pending');
select t.chk('nothing evaluated yet','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and evaluated_at is not null$q$,'0');
select t.fails('redaction refused before evaluation (cut task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), 'x')$q$);
select t.fails('redaction refused before evaluation (whole task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'x')$q$);
select t.chk('originals intact before evaluation','postgres',null,$q$select count(*)::text from public.messages where content ilike '%zanzibar protocol requires quarterly%'$q$,'3');

-- a new answer generated mid-Forget must not use a pending-redaction answer as context
select t.mk_ans('aLate','cvP','a late answer','processing');
select t.fails('mid-Forget: pending answer rejected as context','service_role',null,$q$select public.record_message_context('{aLate}', array['{U}']::uuid[])$q$);
select t.chk('mid-Forget: select_history skips pending-redaction exchange','service_role',null,$q$select count(*)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'0');

-- ===================== PART 3: evaluation outcomes =====================
insert into t.kv select 'eval1', public.evaluate_forget(t.id('X'), t.id('A'))::text;
select t.chk('first pass: 15 evaluated, 1 deferred (in flight)','postgres',null,$q$select (v::jsonb->>'evaluated')||'/'||(v::jsonb->>'deferred') from t.kv where k='eval1'$q$,'15/1');
select t.task_is('verbatim copy (uncited) -> whole answer','aCopy','redact_whole_message:pending');
select t.task_is('7-word verbatim run -> whole answer','aSeven','redact_whole_message:pending');
select t.task_is('MISS (documented): paraphrase kept for review','aPara','review_only:awaiting_review');
select t.task_is('MISS (documented): short fact kept for review','aShort','review_only:awaiting_review');
select t.task_is('below threshold (6-word run only): kept for review','aSix','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: phrase also in another doc','aCommon','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: filler-only run','aStop','review_only:awaiting_review');
select t.task_is('cited cut, clean remainder -> cut only','aCutClean','redact_cited_segments:pending');
select t.task_is('cited cut, copied remainder -> escalated to whole','aCutLeak','redact_whole_message:pending');
select t.task_is('multi-document answer with copied tail -> whole','aMulti','redact_whole_message:pending');
select t.task_is('upstream U cut only','U','redact_cited_segments:pending');
select t.task_is('follow-up copying U (text NOT in the document) -> whole','D1','redact_whole_message:pending');
select t.task_is('2nd-step follow-up copying D1 -> whole','D2','redact_whole_message:pending');
select t.task_is('3rd-step benign follow-up -> flagged','D3','review_only:awaiting_review');
select t.task_is('paraphrasing follow-up of U -> flagged','D5','review_only:awaiting_review');
select t.task_is('answer with untainted context -> no task','D4','NO TASK');
select t.task_is('in-flight answer deferred, still unevaluated','aInflight','review_only:pending');
select t.chk('chain depths 0,0,..,1,2,3','postgres',null,$q$select string_agg(distinct depth::text, ',' order by depth::text) from public.redaction_tasks where document_id='{X}'$q$,'0,1,2,3');
select t.chk('overlap counts recorded, no text columns on tasks','postgres',null,$q$select ((select overlap_hits from public.redaction_tasks where message_id='{aCopy}') >= 2)::text||':'||(select count(*) from information_schema.columns where table_name='redaction_tasks' and column_name in ('content','text','excerpt','snippet'))$q$,'true:0');
select t.chk('unexpected overlap counts: aSix=1','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSix}'$q$,'1');
select t.chk('aSeven=2','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSeven}'$q$,'2');
select t.chk('aCommon=0 (shared with Y)','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aCommon}'$q$,'0');
-- retries / interruption
insert into t.kv select 'snap1', t.snap('X');
select t.chk('evaluate again changes nothing','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.chk('begin_forget again: same job','postgres',null,$q$select (public.begin_forget('{X}', '{A}')::text = (select v from t.kv where k='job'))::text$q$,'true');
select t.chk('task table identical after retries','postgres',null,$q$select (t.snap('X') = (select v from t.kv where k='snap1'))::text$q$,'true');
select t.fails('redaction still refused: in-flight answer not compared yet','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.fails('finish refused: unevaluated + pending tasks','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.works('in-flight answer completes (copies the document)','postgres',null,$q$update public.messages set content='Here you go: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.', status='completed' where id='{aInflight}'$q$);
select t.chk('second pass evaluates exactly the deferred answer','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'1');
select t.task_is('in-flight answer now whole','aInflight','redact_whole_message:pending');
select t.chk('16 tasks total','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'16');
select t.chk('A review list = 7 flagged answers (browser view)','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'7');
select t.chk('B review list empty','authenticated','B',$q$select count(*)::text from public.redaction_tasks$q$,'0');

-- ===================== PART 4: redaction, interrupted midway =====================
select t.chk('regression: aMulti has 2 segments + 2 attributions before redaction','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
select t.works('redact aCopy','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('cut U','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), '[removed]')$q$);
select t.works('redact aMulti','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aMulti}'), '{A}', md5((select content from public.messages where id='{aMulti}')), 'IGNORED TEXT')$q$);
select t.chk('whole redaction ignores supplied text (fixed placeholder)','postgres',null,$q$select content from public.messages where id='{aMulti}'$q$,'[Answer removed because it may contain information derived from a deleted source.]');
select t.chk('REGRESSION aMulti: ALL segments gone (both documents)','postgres',null,$q$select count(*)::text from public.message_segments where message_id='{aMulti}'$q$,'0');
select t.chk('REGRESSION aMulti: ALL segment attribution gone (both documents)','postgres',null,$q$select count(*)::text from public.segment_sources where message_id='{aMulti}'$q$,'0');
select t.chk('aMulti: retrieval lineage kept but cited reset','postgres',null,$q$select count(*)||':'||count(*) filter (where cited)||':'||count(distinct document_id) from public.message_sources where message_id='{aMulti}'$q$,'2:0:2');
select t.chk('aMulti marked fully redacted','postgres',null,$q$select fully_redacted::text from public.messages where id='{aMulti}'$q$,'true');
-- crash here: finish must refuse, evaluation must be a no-op, then resume
select t.fails('finish refused mid-way (pending tasks)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('resume: evaluate no-op','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.works('repeat a finished redaction = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('repeat a finished cut = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'DIFFERENT')$q$);
select t.chk('first cut text kept','postgres',null,$q$select content from public.messages where id='{U}'$q$,'[removed]');
select t.works('redact aSeven','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aSeven}'), '{A}')$q$);
select t.works('redact aCutLeak','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutLeak}'), '{A}')$q$);
select t.works('redact aInflight','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aInflight}'), '{A}')$q$);
select t.works('redact D1','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D1}'), '{A}')$q$);
select t.works('redact D2','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D2}'), '{A}')$q$);
select t.fails('cut task needs text','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}')$q$);
select t.works('cut aCutClean (with remap list)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), '[removed] In summary, keep your ledgers tidy.','[]'::jsonb)$q$);
select t.chk('aCutClean segments for X gone, content cut','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aCutClean}')||':'||(select left(content,9) from public.messages where id='{aCutClean}')$q$,'0:[removed]');
select t.fails('system cannot complete a review task','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aPara}'), '{A}')$q$);
select t.chk('pending redactions all done','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and status='pending'$q$,'0');
select t.chk('select_history includes redacted exchange again once done','service_role',null,$q$select (count(*) > 0)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'true');

-- ===================== PART 5: review list actions =====================
insert into t.ids select 'tk_aShort', id from public.redaction_tasks where message_id = t.id('aShort');
insert into t.ids select 'tk_aPara', id from public.redaction_tasks where message_id = t.id('aPara');
insert into t.ids select 'tk_D3', id from public.redaction_tasks where message_id = t.id('D3');
insert into t.ids select 'tk_aCopy', id from public.redaction_tasks where message_id = t.id('aCopy');
select t.fails('B cannot remove A answer','authenticated','B',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('B cannot keep A answer','authenticated','B',$q$select public.review_keep_answer('{tk_aShort}')$q$);
select t.fails('anon cannot call review actions','anon',null,$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('cannot use review action on a finished system task','authenticated','A',$q$select public.review_remove_answer('{tk_aCopy}')$q$);
select t.fails('unknown task id','authenticated','A',$q$select public.review_remove_answer('{nonexistent}')$q$);
select t.works('A one-tap removes aShort','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.works('second tap is a no-op','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.chk('aShort replaced + flagged fully redacted','postgres',null,$q$select (content like '[Answer removed%')||':'||fully_redacted||':'||(select count(*) from public.message_segments where message_id='{aShort}') from public.messages where id='{aShort}'$q$,'true:true:0');
select t.works('A keeps aPara','authenticated','A',$q$select public.review_keep_answer('{tk_aPara}')$q$);
select t.fails('cannot remove after keeping','authenticated','A',$q$select public.review_remove_answer('{tk_aPara}')$q$);
select t.chk('kept answer text untouched','postgres',null,$q$select (content like 'Your notes say%')::text from public.messages where id='{aPara}'$q$,'true');
select t.chk('A review list now 5','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');

-- ===================== PART 6: no document-derived text remains =====================
select t.chk('no SYSTEM-handled answer still contains the document sentence','postgres',null,$q$select count(*)::text from public.messages m where m.content ilike '%zanzibar protocol requires quarterly%'$q$,'0');
select t.chk('no answer contains the elaboration that only appeared in redacted answers','postgres',null,$q$select count(*)::text from public.messages where content ilike '%seventeen step blue folder%' or content ilike '%gnomes of accounting%'$q$,'0');
select t.chk('every remaining verbatim overlap sits in the review list (none elsewhere)','postgres',null,$q$select count(*)::text from public.messages m where public.overlap_hits(m.content,'{X}','{A}','{}',6) >= 1 and not exists (select 1 from public.redaction_tasks r where r.message_id=m.id and r.status in ('awaiting_review','dismissed'))$q$,'0');
select t.chk('active lineage: nothing left pointing at X for system-redacted answers','postgres',null,$q$select count(*)::text from public.segment_sources where document_id='{X}' and message_id in (select message_id from public.redaction_tasks where status='done')$q$,'0');
select t.purge('X');
select t.works('finish_forget (review items do not block it)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('X, chunks and lineage gone','postgres',null,$q$select ((select count(*) from public.documents where id='{X}')+(select count(*) from public.chunks where document_id='{X}')+(select count(*) from public.message_sources where document_id='{X}')+(select count(*) from public.segment_sources where document_id='{X}'))::text$q$,'0');
select t.chk('Y and its chunk intact','postgres',null,$q$select (select count(*) from public.documents where id='{Y}')||':'||(select count(*) from public.chunks where document_id='{Y}')$q$,'1:2');
select t.chk('aMulti Y-lineage row survives','postgres',null,$q$select count(*)::text from public.message_sources where message_id='{aMulti}' and document_id='{Y}'$q$,'1');
select t.chk('aKeep (only Y) untouched','postgres',null,$q$select content from public.messages where id='{aKeep}'$q$,'An unrelated answer about dolphins.');
select t.chk('A review list still 5 after the document is gone','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');
select t.works('A removes flagged follow-up D3 AFTER the document is gone','authenticated','A',$q$select public.review_remove_answer('{tk_D3}')$q$);
select t.chk('review list 4','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'4');
select t.chk('finish_forget twice no-op','postgres',null,$q$select public.finish_forget('{X}', '{A}')::text$q$,'');

-- ===================== PART 7: aggregate report =====================
select t.chk('report row','service_role',null,$q$select answers_affected||'|'||cut_cited_segments||'|'||redacted_whole_retrieved||'|'||redacted_whole_derived||'|'||flagged_total||'|'||flagged_open_retrieved||'|'||flagged_open_derived||'|'||review_removed||'|'||review_kept||'|'||not_yet_evaluated from public.forget_report where document_id='{X}'$q$,'16|2|5|2|7|3|1|2|1|0');
select t.chk('report has no text columns','postgres',null,$q$select count(*)::text from information_schema.columns where table_name='forget_report' and data_type in ('text','character varying','jsonb')$q$,'0');
select t.fails('browser cannot read the report','authenticated','A',$q$select * from public.forget_report$q$);
select t.fails('anon cannot read the report','anon',null,$q$select * from public.forget_report$q$);

-- ===== summary.sql =====
\echo ===== SUMMARY =====
select count(*) filter (where pass) as passed, count(*) filter (where not pass) as failed, count(*) as total from t.results;
\echo ===== FAILURES =====
select n,label,detail from t.results where not pass order by n;

))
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
    or text_object_key ~ ('^' || owner_id::text || '/extracted/' || document_id::text || '\.txt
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
-- LEGACY SHORTCUT for the pre-existing suites only: marks the Storage step as done without a lease. The new repair suite
-- uses the real mark_storage_purged() with a claimed job instead.
create function t.purge(doc text) returns void language sql as $$ update public.processing_jobs set storage_purged_at = now() where target_id = t.id(doc) and job_type = 'forget' $$;

-- ===== test_policy.sql =====
\set ON_ERROR_STOP off
-- =====================================================================
-- Tiered Forget policy + message_context + history: regression and adversarial tests
-- (run on a fresh DB after 001 + 002 + helpers.sql)
-- =====================================================================
insert into auth.users(id,email) select t.id(n), n||'@x' from unnest(array['A','B']) n;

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

-- ===================== PART 1: history + message_context =====================
select t.works('A conversation for history','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvH}','hist')$q$);
select t.mk_ans('h1','cvH','answer one');
select t.mk_ans('h2','cvH','answer two');
select t.mk_ans('h3','cvH','answer three');
select t.mk_ans('h4','cvH','answer four');
select t.mk_ans('hFail','cvH','broken answer','failed');                    -- reply did not complete: not a complete exchange
insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status,created_at)
  values (t.id('hOrphan'), t.id('A'), t.id('cvH'), null, 'assistant', 'orphan reply', 'completed', clock_timestamp()); -- parent deleted: not an exchange
select t.works('new question Q','authenticated','A',$q$insert into public.messages(id,conversation_id,role,content,retrieval_scope) values ('{hQ}','{cvH}','user','next question','vault')$q$);
select t.chk('default history = last 2 complete exchanges (h3,h4), in order','service_role',null,
  $q$select string_agg(left(content,12), ' | ' order by "position") from public.select_history('{hQ}') h join public.messages m on m.id = h.message_id$q$,
  'question for | answer three | question for | answer four');
select t.chk('history rows = 4 with positions 1..4','service_role',null,$q$select count(*)||':'||min("position")||'-'||max("position") from public.select_history('{hQ}')$q$,'4:1-4');
select t.chk('explicit limit 3','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 3)$q$,'6');
select t.chk('limit 0 returns nothing','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 0)$q$,'0');
select t.chk('failed/orphan exchanges never appear','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 10) where message_id in ('{hFail}','{hFail_q}','{hOrphan}')$q$,'0');
select t.works('A raises the limit to 3 (configurable)','authenticated','A',$q$update public.conversations set history_exchanges = 3 where id='{cvH}'$q$);
select t.chk('default now follows the conversation setting','service_role',null,$q$select count(*)::text from public.select_history('{hQ}')$q$,'6');
select t.fails('limit above 10 rejected','authenticated','A',$q$update public.conversations set history_exchanges = 11 where id='{cvH}'$q$);
select t.fails('negative limit rejected','authenticated','A',$q$update public.conversations set history_exchanges = -1 where id='{cvH}'$q$);
select t.works('B cannot change A history limit (silent no-op)','authenticated','B',$q$update public.conversations set history_exchanges = 0 where id='{cvH}'$q$);
select t.chk('A limit unchanged','service_role',null,$q$select history_exchanges::text from public.conversations where id='{cvH}'$q$,'3');
-- independence from retrieval scope and retrieved passages
select t.works('doc + passages for scope test','service_role',null,$q$select 1$q$);
select t.mk_doc('dH','A','e');
select t.mk_chunk('cH1','dH',0,'some retrieved passage');
select t.mk_src('sH1','h4','cH1',true);
select t.works('change Q scope to workspace-less value','service_role',null,$q$update public.messages set retrieval_scope='workspace' where id='{hQ}'$q$);
select t.chk('history unchanged by scope and retrieved passages','service_role',null,$q$select string_agg(message_id::text, ',' order by "position")  from public.select_history('{hQ}')$q$,
  (select string_agg(t.id(x)::text, ',' order by o) from unnest(array['h2_q','h2','h3_q','h3','h4_q','h4']) with ordinality u(x,o)));
-- message_context
select t.works('answer for Q (processing)','service_role',null,$q$insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status) values ('{hA}','{A}','{cvH}','{hQ}','assistant','','processing')$q$);
select t.works('record the prompt context','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 context rows, prompt order kept','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('recording the identical list again is a no-op','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('still 4 rows','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'4');
-- CHANGED ASSERTION (was: a different list was silently ignored). Now: while the answer is still processing a different list
-- REPLACES the old one atomically; positions restart at 0.
select t.works('different list while processing replaces it','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}']::uuid[])$q$);
select t.chk('replaced: 2 rows, positions 0,1','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'2:0,1');
select t.works('restore the original 4-entry list','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 rows again, positions 0..3','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('B conversation + answer','service_role',null,$q$with c as (insert into public.conversations(id,owner_id) values ('{cvHB}','{B}') returning 1) select 1$q$);
select t.mk_ans('bAns','cvHB','b answer');
select t.fails('context from another conversation','service_role',null,$q$select public.record_message_context('{hA}', array['{bAns}']::uuid[])$q$);
select t.fails('context row with mismatched owner','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{h1}','{cvH}','{B}',9)$q$);
select t.fails('context recorded for a USER message','service_role',null,$q$select public.record_message_context('{hQ}', array['{h1}']::uuid[])$q$);
select t.fails('context newer than the answer','service_role',null,$q$select public.record_message_context('{h1}', array['{h4}']::uuid[])$q$);
select t.fails('message cannot be its own context','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{hA}','{cvH}','{A}',8)$q$);
select t.fails('browser cannot read message_context','authenticated','A',$q$select count(*) from public.message_context$q$);
select t.fails('browser cannot write message_context','authenticated','A',$q$insert into public.message_context(message_id,context_message_id,conversation_id,position) values ('{hA}','{h1}','{cvH}',7)$q$);
select t.fails('browser cannot call record_message_context','authenticated','A',$q$select public.record_message_context('{hA}', array['{h1}']::uuid[])$q$);
select t.fails('browser cannot call select_history','authenticated','A',$q$select * from public.select_history('{hQ}')$q$);
select t.works('deleting a context message removes only its row','service_role',null,$q$delete from public.messages where id='{h3}'$q$);
select t.chk('3 context rows remain','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'3');
select t.works('deleting the answer removes its context','service_role',null,$q$delete from public.messages where id='{hA}'$q$);
select t.chk('no context rows left','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'0');
select t.fails('overlap_hits is internal (service role cannot call)','service_role',null,$q$select public.overlap_hits('x y z a b c d', '{dH}', '{A}')$q$);

-- ===================== PART 2: Forget fixture =====================
select t.works('A conversation cvP','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvP}','policy')$q$);
select t.mk_doc('X','A','1'); select t.mk_doc('Y','A','2');
select t.mk_chunk('cX1','X',0,'the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing');
select t.mk_chunk('cX2','X',1,'project nightingale budget approved at four million two hundred thousand pesos');
select t.mk_chunk('cX3','X',2,'once upon a time in a land far away the auditors gathered');
select t.mk_chunk('cX4','X',3,'of the and in to it is a an the');
select t.mk_chunk('cY1','Y',0,'once upon a time in a land far away there lived a dragon who loved spreadsheets');
select t.mk_chunk('cY2','Y',1,'yangtze river dolphins prefer calm brackish estuaries during spring migration');

select t.mk_ans('aCopy','cvP','According to your notes, the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing, so plan ahead.');
select t.mk_src('s_aCopy','aCopy','cX1',false);
select t.mk_ans('aPara','cvP','Your notes say that reconciling ledger entries every quarter is mandatory prior to a signature under the zanzibar procedure.');
select t.mk_src('s_aPara','aPara','cX1',false);
select t.mk_ans('aShort','cvP','The nightingale budget was four million.');
select t.mk_src('s_aShort','aShort','cX2',false);
select t.mk_ans('aSix','cvP','Note: project nightingale budget approved at four, as I said.');
select t.mk_src('s_aSix','aSix','cX2',false);
select t.mk_ans('aSeven','cvP','Note: project nightingale budget approved at four million, as I said.');
select t.mk_src('s_aSeven','aSeven','cX2',false);
select t.mk_ans('aCommon','cvP','Once upon a time in a land far away, as the saying goes, accountants reconcile.');
select t.mk_src('s_aCommon','aCommon','cX3',false);
select t.mk_ans('aStop','cvP','of the and in to it is a an the, plainly');
select t.mk_src('s_aStop','aStop','cX4',false);
select t.mk_ans('aCutClean','cvP','Quarterly reconciliation is required. In summary, keep your ledgers tidy.');
select t.mk_src('s_aCutClean','aCutClean','cX1',true);
select t.mk_seg('g_aCutClean','aCutClean','Quarterly reconciliation is required.',array['s_aCutClean']);
select t.mk_ans('aCutLeak','cvP','Quarterly reconciliation is required. Remember: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aCutLeak','aCutLeak','cX1',true);
select t.mk_seg('g_aCutLeak','aCutLeak','Quarterly reconciliation is required.',array['s_aCutLeak']);
select t.mk_ans('aMulti','cvP','Quarterly reconciliation is required. Dolphins prefer calm brackish estuaries during spring migration. Also the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aMultiX','aMulti','cX1',true); select t.mk_src('s_aMultiY','aMulti','cY2',true);
select t.mk_seg('g_aMultiX','aMulti','Quarterly reconciliation is required.',array['s_aMultiX']);
select t.mk_seg('g_aMultiY','aMulti','Dolphins prefer calm brackish estuaries during spring migration.',array['s_aMultiY']);
select t.mk_ans('U','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.');
select t.mk_src('s_U','U','cX1',true);
select t.mk_seg('g_U','U','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.',array['s_U']);
select t.mk_ans('D1','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle. Meanwhile the gnomes of accounting audit every folder thoroughly.');
select t.mk_ctx('D1',array['U_q','U']);
select t.mk_ans('D2','cvP','As noted, the gnomes of accounting audit every folder thoroughly every single day.');
select t.mk_ctx('D2',array['D1_q','D1']);
select t.mk_ans('D3','cvP','Thanks. Anything else about spreadsheets?');
select t.mk_ctx('D3',array['D2_q','D2']);
select t.mk_ans('D5','cvP','Folders get rotated seventeen times by auditors every fiscal period.');
select t.mk_ctx('D5',array['U_q','U']);
select t.mk_ans('aKeep','cvP','An unrelated answer about dolphins.');
select t.mk_src('s_aKeep','aKeep','cY2',true);
select t.mk_ans('D4','cvP','Follow-up on the unrelated answer.');
select t.mk_ctx('D4',array['aKeep_q','aKeep']);
select t.mk_ans('aInflight','cvP','','processing');
select t.mk_src('s_aInflight','aInflight','cX1',false);
select t.mk_ans('aPrev','cvP','[Answer removed because it may contain information derived from a deleted source.]');
select t.mk_src('s_aPrev','aPrev','cX1',false);
update public.messages set fully_redacted = true where id = t.id('aPrev');

select t.chk('fixture: aMulti has 2 segments and 2 attributions','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
insert into t.kv select 'job', public.begin_forget(t.id('X'), t.id('A'))::text;
select t.chk('12 retrieved tasks (already-redacted answer skipped)','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'12');
select t.task_is('aPrev has no task','aPrev','NO TASK');
select t.task_is('provisional: aCopy review','aCopy','review_only:pending');
select t.task_is('provisional: aCutClean cut','aCutClean','redact_cited_segments:pending');
select t.chk('nothing evaluated yet','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and evaluated_at is not null$q$,'0');
select t.fails('redaction refused before evaluation (cut task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), 'x')$q$);
select t.fails('redaction refused before evaluation (whole task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'x')$q$);
select t.chk('originals intact before evaluation','postgres',null,$q$select count(*)::text from public.messages where content ilike '%zanzibar protocol requires quarterly%'$q$,'3');

-- a new answer generated mid-Forget must not use a pending-redaction answer as context
select t.mk_ans('aLate','cvP','a late answer','processing');
select t.fails('mid-Forget: pending answer rejected as context','service_role',null,$q$select public.record_message_context('{aLate}', array['{U}']::uuid[])$q$);
select t.chk('mid-Forget: select_history skips pending-redaction exchange','service_role',null,$q$select count(*)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'0');

-- ===================== PART 3: evaluation outcomes =====================
insert into t.kv select 'eval1', public.evaluate_forget(t.id('X'), t.id('A'))::text;
select t.chk('first pass: 15 evaluated, 1 deferred (in flight)','postgres',null,$q$select (v::jsonb->>'evaluated')||'/'||(v::jsonb->>'deferred') from t.kv where k='eval1'$q$,'15/1');
select t.task_is('verbatim copy (uncited) -> whole answer','aCopy','redact_whole_message:pending');
select t.task_is('7-word verbatim run -> whole answer','aSeven','redact_whole_message:pending');
select t.task_is('MISS (documented): paraphrase kept for review','aPara','review_only:awaiting_review');
select t.task_is('MISS (documented): short fact kept for review','aShort','review_only:awaiting_review');
select t.task_is('below threshold (6-word run only): kept for review','aSix','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: phrase also in another doc','aCommon','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: filler-only run','aStop','review_only:awaiting_review');
select t.task_is('cited cut, clean remainder -> cut only','aCutClean','redact_cited_segments:pending');
select t.task_is('cited cut, copied remainder -> escalated to whole','aCutLeak','redact_whole_message:pending');
select t.task_is('multi-document answer with copied tail -> whole','aMulti','redact_whole_message:pending');
select t.task_is('upstream U cut only','U','redact_cited_segments:pending');
select t.task_is('follow-up copying U (text NOT in the document) -> whole','D1','redact_whole_message:pending');
select t.task_is('2nd-step follow-up copying D1 -> whole','D2','redact_whole_message:pending');
select t.task_is('3rd-step benign follow-up -> flagged','D3','review_only:awaiting_review');
select t.task_is('paraphrasing follow-up of U -> flagged','D5','review_only:awaiting_review');
select t.task_is('answer with untainted context -> no task','D4','NO TASK');
select t.task_is('in-flight answer deferred, still unevaluated','aInflight','review_only:pending');
select t.chk('chain depths 0,0,..,1,2,3','postgres',null,$q$select string_agg(distinct depth::text, ',' order by depth::text) from public.redaction_tasks where document_id='{X}'$q$,'0,1,2,3');
select t.chk('overlap counts recorded, no text columns on tasks','postgres',null,$q$select ((select overlap_hits from public.redaction_tasks where message_id='{aCopy}') >= 2)::text||':'||(select count(*) from information_schema.columns where table_name='redaction_tasks' and column_name in ('content','text','excerpt','snippet'))$q$,'true:0');
select t.chk('unexpected overlap counts: aSix=1','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSix}'$q$,'1');
select t.chk('aSeven=2','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSeven}'$q$,'2');
select t.chk('aCommon=0 (shared with Y)','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aCommon}'$q$,'0');
-- retries / interruption
insert into t.kv select 'snap1', t.snap('X');
select t.chk('evaluate again changes nothing','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.chk('begin_forget again: same job','postgres',null,$q$select (public.begin_forget('{X}', '{A}')::text = (select v from t.kv where k='job'))::text$q$,'true');
select t.chk('task table identical after retries','postgres',null,$q$select (t.snap('X') = (select v from t.kv where k='snap1'))::text$q$,'true');
select t.fails('redaction still refused: in-flight answer not compared yet','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.fails('finish refused: unevaluated + pending tasks','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.works('in-flight answer completes (copies the document)','postgres',null,$q$update public.messages set content='Here you go: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.', status='completed' where id='{aInflight}'$q$);
select t.chk('second pass evaluates exactly the deferred answer','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'1');
select t.task_is('in-flight answer now whole','aInflight','redact_whole_message:pending');
select t.chk('16 tasks total','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'16');
select t.chk('A review list = 7 flagged answers (browser view)','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'7');
select t.chk('B review list empty','authenticated','B',$q$select count(*)::text from public.redaction_tasks$q$,'0');

-- ===================== PART 4: redaction, interrupted midway =====================
select t.chk('regression: aMulti has 2 segments + 2 attributions before redaction','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
select t.works('redact aCopy','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('cut U','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), '[removed]')$q$);
select t.works('redact aMulti','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aMulti}'), '{A}', md5((select content from public.messages where id='{aMulti}')), 'IGNORED TEXT')$q$);
select t.chk('whole redaction ignores supplied text (fixed placeholder)','postgres',null,$q$select content from public.messages where id='{aMulti}'$q$,'[Answer removed because it may contain information derived from a deleted source.]');
select t.chk('REGRESSION aMulti: ALL segments gone (both documents)','postgres',null,$q$select count(*)::text from public.message_segments where message_id='{aMulti}'$q$,'0');
select t.chk('REGRESSION aMulti: ALL segment attribution gone (both documents)','postgres',null,$q$select count(*)::text from public.segment_sources where message_id='{aMulti}'$q$,'0');
select t.chk('aMulti: retrieval lineage kept but cited reset','postgres',null,$q$select count(*)||':'||count(*) filter (where cited)||':'||count(distinct document_id) from public.message_sources where message_id='{aMulti}'$q$,'2:0:2');
select t.chk('aMulti marked fully redacted','postgres',null,$q$select fully_redacted::text from public.messages where id='{aMulti}'$q$,'true');
-- crash here: finish must refuse, evaluation must be a no-op, then resume
select t.fails('finish refused mid-way (pending tasks)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('resume: evaluate no-op','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.works('repeat a finished redaction = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('repeat a finished cut = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'DIFFERENT')$q$);
select t.chk('first cut text kept','postgres',null,$q$select content from public.messages where id='{U}'$q$,'[removed]');
select t.works('redact aSeven','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aSeven}'), '{A}')$q$);
select t.works('redact aCutLeak','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutLeak}'), '{A}')$q$);
select t.works('redact aInflight','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aInflight}'), '{A}')$q$);
select t.works('redact D1','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D1}'), '{A}')$q$);
select t.works('redact D2','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D2}'), '{A}')$q$);
select t.fails('cut task needs text','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}')$q$);
select t.works('cut aCutClean (with remap list)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), '[removed] In summary, keep your ledgers tidy.','[]'::jsonb)$q$);
select t.chk('aCutClean segments for X gone, content cut','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aCutClean}')||':'||(select left(content,9) from public.messages where id='{aCutClean}')$q$,'0:[removed]');
select t.fails('system cannot complete a review task','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aPara}'), '{A}')$q$);
select t.chk('pending redactions all done','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and status='pending'$q$,'0');
select t.chk('select_history includes redacted exchange again once done','service_role',null,$q$select (count(*) > 0)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'true');

-- ===================== PART 5: review list actions =====================
insert into t.ids select 'tk_aShort', id from public.redaction_tasks where message_id = t.id('aShort');
insert into t.ids select 'tk_aPara', id from public.redaction_tasks where message_id = t.id('aPara');
insert into t.ids select 'tk_D3', id from public.redaction_tasks where message_id = t.id('D3');
insert into t.ids select 'tk_aCopy', id from public.redaction_tasks where message_id = t.id('aCopy');
select t.fails('B cannot remove A answer','authenticated','B',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('B cannot keep A answer','authenticated','B',$q$select public.review_keep_answer('{tk_aShort}')$q$);
select t.fails('anon cannot call review actions','anon',null,$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('cannot use review action on a finished system task','authenticated','A',$q$select public.review_remove_answer('{tk_aCopy}')$q$);
select t.fails('unknown task id','authenticated','A',$q$select public.review_remove_answer('{nonexistent}')$q$);
select t.works('A one-tap removes aShort','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.works('second tap is a no-op','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.chk('aShort replaced + flagged fully redacted','postgres',null,$q$select (content like '[Answer removed%')||':'||fully_redacted||':'||(select count(*) from public.message_segments where message_id='{aShort}') from public.messages where id='{aShort}'$q$,'true:true:0');
select t.works('A keeps aPara','authenticated','A',$q$select public.review_keep_answer('{tk_aPara}')$q$);
select t.fails('cannot remove after keeping','authenticated','A',$q$select public.review_remove_answer('{tk_aPara}')$q$);
select t.chk('kept answer text untouched','postgres',null,$q$select (content like 'Your notes say%')::text from public.messages where id='{aPara}'$q$,'true');
select t.chk('A review list now 5','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');

-- ===================== PART 6: no document-derived text remains =====================
select t.chk('no SYSTEM-handled answer still contains the document sentence','postgres',null,$q$select count(*)::text from public.messages m where m.content ilike '%zanzibar protocol requires quarterly%'$q$,'0');
select t.chk('no answer contains the elaboration that only appeared in redacted answers','postgres',null,$q$select count(*)::text from public.messages where content ilike '%seventeen step blue folder%' or content ilike '%gnomes of accounting%'$q$,'0');
select t.chk('every remaining verbatim overlap sits in the review list (none elsewhere)','postgres',null,$q$select count(*)::text from public.messages m where public.overlap_hits(m.content,'{X}','{A}','{}',6) >= 1 and not exists (select 1 from public.redaction_tasks r where r.message_id=m.id and r.status in ('awaiting_review','dismissed'))$q$,'0');
select t.chk('active lineage: nothing left pointing at X for system-redacted answers','postgres',null,$q$select count(*)::text from public.segment_sources where document_id='{X}' and message_id in (select message_id from public.redaction_tasks where status='done')$q$,'0');
select t.purge('X');
select t.works('finish_forget (review items do not block it)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('X, chunks and lineage gone','postgres',null,$q$select ((select count(*) from public.documents where id='{X}')+(select count(*) from public.chunks where document_id='{X}')+(select count(*) from public.message_sources where document_id='{X}')+(select count(*) from public.segment_sources where document_id='{X}'))::text$q$,'0');
select t.chk('Y and its chunk intact','postgres',null,$q$select (select count(*) from public.documents where id='{Y}')||':'||(select count(*) from public.chunks where document_id='{Y}')$q$,'1:2');
select t.chk('aMulti Y-lineage row survives','postgres',null,$q$select count(*)::text from public.message_sources where message_id='{aMulti}' and document_id='{Y}'$q$,'1');
select t.chk('aKeep (only Y) untouched','postgres',null,$q$select content from public.messages where id='{aKeep}'$q$,'An unrelated answer about dolphins.');
select t.chk('A review list still 5 after the document is gone','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');
select t.works('A removes flagged follow-up D3 AFTER the document is gone','authenticated','A',$q$select public.review_remove_answer('{tk_D3}')$q$);
select t.chk('review list 4','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'4');
select t.chk('finish_forget twice no-op','postgres',null,$q$select public.finish_forget('{X}', '{A}')::text$q$,'');

-- ===================== PART 7: aggregate report =====================
select t.chk('report row','service_role',null,$q$select answers_affected||'|'||cut_cited_segments||'|'||redacted_whole_retrieved||'|'||redacted_whole_derived||'|'||flagged_total||'|'||flagged_open_retrieved||'|'||flagged_open_derived||'|'||review_removed||'|'||review_kept||'|'||not_yet_evaluated from public.forget_report where document_id='{X}'$q$,'16|2|5|2|7|3|1|2|1|0');
select t.chk('report has no text columns','postgres',null,$q$select count(*)::text from information_schema.columns where table_name='forget_report' and data_type in ('text','character varying','jsonb')$q$,'0');
select t.fails('browser cannot read the report','authenticated','A',$q$select * from public.forget_report$q$);
select t.fails('anon cannot read the report','anon',null,$q$select * from public.forget_report$q$);

-- ===== summary.sql =====
\echo ===== SUMMARY =====
select count(*) filter (where pass) as passed, count(*) filter (where not pass) as failed, count(*) as total from t.results;
\echo ===== FAILURES =====
select n,label,detail from t.results where not pass order by n;

))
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
language plpgsql security definer set search_path = '' as $
begin
  update public.conversations
     set former_workspace_name = old.name, workspace_deleted_at = now()
   where workspace_id = old.id and owner_id = old.owner_id;
  return old;
end $;
create trigger workspaces_remember_name before delete on public.workspaces
  for each row execute function public._workspace_remember_name();
create trigger processing_jobs_updated_at before update on public.processing_jobs for each row execute function public.set_updated_at();

-- Conversation activity: one mechanism. New message, or a message's status change, moves it.
-- Content-only edits (redaction) deliberately do not.
create function public.bump_conversation_activity()
returns trigger language plpgsql security definer set search_path = '' as $
begin
  update public.conversations
     set last_activity_at = greatest(last_activity_at, now())
   where id = new.conversation_id;
  return new;
end; $;
create trigger messages_activity_ins after insert on public.messages
  for each row execute function public.bump_conversation_activity();
create trigger messages_activity_upd after update of status on public.messages
  for each row when (old.status is distinct from new.status)
  execute function public.bump_conversation_activity();

-- Nothing may attach to a document that is being forgotten. Taking a share lock on the document row
-- makes this race-free against begin_forget (which locks the same row to tombstone it).
create function public.assert_document_live()
returns trigger language plpgsql security definer set search_path = '' as $
declare ok boolean;
begin
  select true into ok from public.documents where id = new.document_id and deleted_at is null for share;
  if ok is null then
    raise exception 'document % is gone or being forgotten', new.document_id using errcode = '55000';
  end if;
  return new;
end; $;
create trigger chunks_doc_live              before insert on public.chunks              for each row execute function public.assert_document_live();
create trigger chunk_embeddings_doc_live    before insert on public.chunk_embeddings    for each row execute function public.assert_document_live();
create trigger document_contents_doc_live   before insert on public.document_contents   for each row execute function public.assert_document_live();
create trigger workspace_documents_doc_live before insert on public.workspace_documents for each row execute function public.assert_document_live();
create trigger message_sources_doc_live     before insert on public.message_sources     for each row execute function public.assert_document_live();
create trigger segment_sources_doc_live     before insert on public.segment_sources     for each row execute function public.assert_document_live();

-- A document cannot be hard-deleted while answers still await redaction
-- (unless the whole account is being deleted, which removes those answers too).
create function public.block_delete_pending_redaction()
returns trigger language plpgsql security definer set search_path = '' as $
begin
  if exists (select 1 from auth.users where id = old.owner_id)
     and exists (select 1 from public.redaction_tasks where document_id = old.id and status = 'pending') then
    raise exception 'document % still has answers awaiting redaction', old.id using errcode = '55000';
  end if;
  return old;
end; $;
create trigger documents_block_delete before delete on public.documents
  for each row execute function public.block_delete_pending_redaction();

-- Browser-side status moves are limited to the early pipeline steps. ready / deleting belong to the backend.
create function public.guard_document_status()
returns trigger language plpgsql set search_path = '' as $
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
end; $;
create trigger documents_guard_status before update on public.documents
  for each row execute function public.guard_document_status();

-- =====================================================================
-- JOB LEASE FUNCTIONS (backend only)
-- =====================================================================

create function public.claim_job(p_worker text, p_lease interval default interval '5 minutes', p_types text[] default null)
returns public.processing_jobs language plpgsql security definer set search_path = '' as $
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
end; $;

-- Renew the lease and save progress. Returns false if someone else now owns the job: stop working.
create function public.checkpoint_job(p_job uuid, p_token uuid, p_stage text, p_checkpoint jsonb, p_lease interval default interval '5 minutes')
returns boolean language plpgsql security definer set search_path = '' as $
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
end; $;

create function public.complete_job(p_job uuid, p_token uuid)
returns boolean language plpgsql security definer set search_path = '' as $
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
end; $;

create function public.fail_job(p_job uuid, p_token uuid, p_error text, p_permanent boolean default false)
returns boolean language plpgsql security definer set search_path = '' as $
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
end; $;

-- =====================================================================
-- FORGET FUNCTIONS (backend only)
-- =====================================================================

-- Serialises evaluate_forget() against record_message_context() (migration 002) per conversation: the evaluation takes
-- the lock exclusively, recording an answer's context takes it shared. Transaction-scoped; always taken in sorted order.
-- begin_forget needs no such lock: an answer recorded around it is either refused (its upstream already has a pending
-- task) or committed before evaluate_forget runs, and evaluate_forget waits for any open recording before it reads context.
create function public._lock_chains(p_document uuid) returns void
language plpgsql security definer set search_path = '' as $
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
end $;

-- Lock order used everywhere an answer is rewritten: the message row first, then ALL redaction tasks of that
-- message in id order. Two Forgets that share an answer therefore queue up instead of deadlocking.
create function public._lock_message_tasks(p_task uuid) returns public.redaction_tasks
language plpgsql security definer set search_path = '' as $
declare v_msg uuid; t public.redaction_tasks;
begin
  select message_id into v_msg from public.redaction_tasks where id = p_task;
  if v_msg is null then raise exception 'task not found' using errcode = 'P0002'; end if;
  perform 1 from public.messages where id = v_msg for update;
  perform 1 from public.redaction_tasks where message_id = v_msg order by id for update;
  select * into t from public.redaction_tasks where id = p_task;
  if not found then raise exception 'task not found' using errcode = 'P0002'; end if;
  return t;
end $;

create function public.begin_forget(p_document_id uuid, p_owner uuid)
returns uuid language plpgsql security definer set search_path = '' as $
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
end; $;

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
create function public._stopwords() returns text[] language sql immutable set search_path = '' as $
  select array['the','a','an','and','or','of','to','in','on','at','is','are','was','were','be','been','it','its',
    'this','that','these','those','for','with','as','by','from','not','but','if','so','than','then','there',
    'their','they','them','he','she','we','you','i','my','your','our','his','her','do','does','did','has','have',
    'had','will','would','can','could','should','may','might','which','who','what','when','where','how','also',
    'just','into','about','over','under','out','up','down','all','any','some','such',
    'ang','ng','sa','na','ay','mga','ito','iyon','ni','para','may','mayroon','hindi','po','ba','din','rin','lang',
    'naman','kung','kay','si','sina','nang','pa','pang','ko','mo','niya','namin','natin','nila','yung']::text[]
$;

-- all k-word windows of a text that carry enough real content
create function public._windows(p_text text, p_k int) returns setof text
language plpgsql immutable set search_path = '' as $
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
end $;

-- the answer text with the characters of the deleted document's cited segments blanked out
create function public._mask_segments(p_message uuid, p_document uuid) returns text
language plpgsql stable security definer set search_path = '' as $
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
end $;

create function public.overlap_hits(p_text text, p_document uuid, p_owner uuid, p_evidence text[] default '{}', p_k int default 6)
returns int language plpgsql stable security definer set search_path = '' as $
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
end $;

-- Extension points. Migration 002 replaces these two so follow-up answers (built on a redacted answer)
-- are evaluated too. Here (001 alone) there is no context lineage, so they do nothing.
create function public._task_evidence(p_task uuid) returns text[]
language sql stable security definer set search_path = '' as $ select '{}'::text[] $;
create function public._extend_chain(p_document uuid) returns int
language sql security definer set search_path = '' as $ select 0 $;

-- COMPARE step. Decides, for every task, whether the answer must be redacted as a whole,
-- cut at the cited segments only, or kept and offered for review. Writes counts, never text.
-- Answers still being generated are skipped (deferred) and picked up by the next call.
create function public.evaluate_forget(p_document_id uuid, p_owner uuid, p_k int default 6, p_min_hits int default 2)
returns jsonb language plpgsql security definer set search_path = '' as $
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
end $;

-- Replace an answer completely and remove ALL of its attribution, including attribution to other documents.
-- The caller has already locked the message and all its tasks via _lock_message_tasks (fixed lock order).
create function public._redact_whole(p_task uuid, p_by text) returns void
language plpgsql security definer set search_path = '' as $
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
end $;

-- What the Worker needs to compute a cut: the CURRENT text, its hash, and the segments (ids and offsets only).
create function public.task_cut_input(p_task uuid, p_owner uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $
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
end $;

-- A cut answer: p_new_content is what the Worker computed FROM the text it read via task_cut_input; p_expected_hash is that
-- text's hash. If the answer changed in between (another Forget cut it), the call is refused with 40001 and the Worker
-- must read again and recompute. Stale text can therefore never overwrite a newer cut.
-- p_remap = [{"segment_id":..,"start":..,"end":..}] must list EVERY segment that survives the cut, with in-range positions.
-- Whole-answer tasks ignore p_new_content: the placeholder is fixed so no text can leak through this call.
create function public.complete_redaction_task(p_task uuid, p_owner uuid, p_expected_hash text default null,
                                               p_new_content text default null, p_remap jsonb default '[]'::jsonb)
returns void language plpgsql security definer set search_path = '' as $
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
                 or e->>'segment_id' !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}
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
-- LEGACY SHORTCUT for the pre-existing suites only: marks the Storage step as done without a lease. The new repair suite
-- uses the real mark_storage_purged() with a claimed job instead.
create function t.purge(doc text) returns void language sql as $$ update public.processing_jobs set storage_purged_at = now() where target_id = t.id(doc) and job_type = 'forget' $$;

-- ===== test_policy.sql =====
\set ON_ERROR_STOP off
-- =====================================================================
-- Tiered Forget policy + message_context + history: regression and adversarial tests
-- (run on a fresh DB after 001 + 002 + helpers.sql)
-- =====================================================================
insert into auth.users(id,email) select t.id(n), n||'@x' from unnest(array['A','B']) n;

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

-- ===================== PART 1: history + message_context =====================
select t.works('A conversation for history','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvH}','hist')$q$);
select t.mk_ans('h1','cvH','answer one');
select t.mk_ans('h2','cvH','answer two');
select t.mk_ans('h3','cvH','answer three');
select t.mk_ans('h4','cvH','answer four');
select t.mk_ans('hFail','cvH','broken answer','failed');                    -- reply did not complete: not a complete exchange
insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status,created_at)
  values (t.id('hOrphan'), t.id('A'), t.id('cvH'), null, 'assistant', 'orphan reply', 'completed', clock_timestamp()); -- parent deleted: not an exchange
select t.works('new question Q','authenticated','A',$q$insert into public.messages(id,conversation_id,role,content,retrieval_scope) values ('{hQ}','{cvH}','user','next question','vault')$q$);
select t.chk('default history = last 2 complete exchanges (h3,h4), in order','service_role',null,
  $q$select string_agg(left(content,12), ' | ' order by "position") from public.select_history('{hQ}') h join public.messages m on m.id = h.message_id$q$,
  'question for | answer three | question for | answer four');
select t.chk('history rows = 4 with positions 1..4','service_role',null,$q$select count(*)||':'||min("position")||'-'||max("position") from public.select_history('{hQ}')$q$,'4:1-4');
select t.chk('explicit limit 3','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 3)$q$,'6');
select t.chk('limit 0 returns nothing','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 0)$q$,'0');
select t.chk('failed/orphan exchanges never appear','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 10) where message_id in ('{hFail}','{hFail_q}','{hOrphan}')$q$,'0');
select t.works('A raises the limit to 3 (configurable)','authenticated','A',$q$update public.conversations set history_exchanges = 3 where id='{cvH}'$q$);
select t.chk('default now follows the conversation setting','service_role',null,$q$select count(*)::text from public.select_history('{hQ}')$q$,'6');
select t.fails('limit above 10 rejected','authenticated','A',$q$update public.conversations set history_exchanges = 11 where id='{cvH}'$q$);
select t.fails('negative limit rejected','authenticated','A',$q$update public.conversations set history_exchanges = -1 where id='{cvH}'$q$);
select t.works('B cannot change A history limit (silent no-op)','authenticated','B',$q$update public.conversations set history_exchanges = 0 where id='{cvH}'$q$);
select t.chk('A limit unchanged','service_role',null,$q$select history_exchanges::text from public.conversations where id='{cvH}'$q$,'3');
-- independence from retrieval scope and retrieved passages
select t.works('doc + passages for scope test','service_role',null,$q$select 1$q$);
select t.mk_doc('dH','A','e');
select t.mk_chunk('cH1','dH',0,'some retrieved passage');
select t.mk_src('sH1','h4','cH1',true);
select t.works('change Q scope to workspace-less value','service_role',null,$q$update public.messages set retrieval_scope='workspace' where id='{hQ}'$q$);
select t.chk('history unchanged by scope and retrieved passages','service_role',null,$q$select string_agg(message_id::text, ',' order by "position")  from public.select_history('{hQ}')$q$,
  (select string_agg(t.id(x)::text, ',' order by o) from unnest(array['h2_q','h2','h3_q','h3','h4_q','h4']) with ordinality u(x,o)));
-- message_context
select t.works('answer for Q (processing)','service_role',null,$q$insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status) values ('{hA}','{A}','{cvH}','{hQ}','assistant','','processing')$q$);
select t.works('record the prompt context','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 context rows, prompt order kept','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('recording the identical list again is a no-op','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('still 4 rows','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'4');
-- CHANGED ASSERTION (was: a different list was silently ignored). Now: while the answer is still processing a different list
-- REPLACES the old one atomically; positions restart at 0.
select t.works('different list while processing replaces it','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}']::uuid[])$q$);
select t.chk('replaced: 2 rows, positions 0,1','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'2:0,1');
select t.works('restore the original 4-entry list','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 rows again, positions 0..3','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('B conversation + answer','service_role',null,$q$with c as (insert into public.conversations(id,owner_id) values ('{cvHB}','{B}') returning 1) select 1$q$);
select t.mk_ans('bAns','cvHB','b answer');
select t.fails('context from another conversation','service_role',null,$q$select public.record_message_context('{hA}', array['{bAns}']::uuid[])$q$);
select t.fails('context row with mismatched owner','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{h1}','{cvH}','{B}',9)$q$);
select t.fails('context recorded for a USER message','service_role',null,$q$select public.record_message_context('{hQ}', array['{h1}']::uuid[])$q$);
select t.fails('context newer than the answer','service_role',null,$q$select public.record_message_context('{h1}', array['{h4}']::uuid[])$q$);
select t.fails('message cannot be its own context','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{hA}','{cvH}','{A}',8)$q$);
select t.fails('browser cannot read message_context','authenticated','A',$q$select count(*) from public.message_context$q$);
select t.fails('browser cannot write message_context','authenticated','A',$q$insert into public.message_context(message_id,context_message_id,conversation_id,position) values ('{hA}','{h1}','{cvH}',7)$q$);
select t.fails('browser cannot call record_message_context','authenticated','A',$q$select public.record_message_context('{hA}', array['{h1}']::uuid[])$q$);
select t.fails('browser cannot call select_history','authenticated','A',$q$select * from public.select_history('{hQ}')$q$);
select t.works('deleting a context message removes only its row','service_role',null,$q$delete from public.messages where id='{h3}'$q$);
select t.chk('3 context rows remain','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'3');
select t.works('deleting the answer removes its context','service_role',null,$q$delete from public.messages where id='{hA}'$q$);
select t.chk('no context rows left','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'0');
select t.fails('overlap_hits is internal (service role cannot call)','service_role',null,$q$select public.overlap_hits('x y z a b c d', '{dH}', '{A}')$q$);

-- ===================== PART 2: Forget fixture =====================
select t.works('A conversation cvP','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvP}','policy')$q$);
select t.mk_doc('X','A','1'); select t.mk_doc('Y','A','2');
select t.mk_chunk('cX1','X',0,'the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing');
select t.mk_chunk('cX2','X',1,'project nightingale budget approved at four million two hundred thousand pesos');
select t.mk_chunk('cX3','X',2,'once upon a time in a land far away the auditors gathered');
select t.mk_chunk('cX4','X',3,'of the and in to it is a an the');
select t.mk_chunk('cY1','Y',0,'once upon a time in a land far away there lived a dragon who loved spreadsheets');
select t.mk_chunk('cY2','Y',1,'yangtze river dolphins prefer calm brackish estuaries during spring migration');

select t.mk_ans('aCopy','cvP','According to your notes, the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing, so plan ahead.');
select t.mk_src('s_aCopy','aCopy','cX1',false);
select t.mk_ans('aPara','cvP','Your notes say that reconciling ledger entries every quarter is mandatory prior to a signature under the zanzibar procedure.');
select t.mk_src('s_aPara','aPara','cX1',false);
select t.mk_ans('aShort','cvP','The nightingale budget was four million.');
select t.mk_src('s_aShort','aShort','cX2',false);
select t.mk_ans('aSix','cvP','Note: project nightingale budget approved at four, as I said.');
select t.mk_src('s_aSix','aSix','cX2',false);
select t.mk_ans('aSeven','cvP','Note: project nightingale budget approved at four million, as I said.');
select t.mk_src('s_aSeven','aSeven','cX2',false);
select t.mk_ans('aCommon','cvP','Once upon a time in a land far away, as the saying goes, accountants reconcile.');
select t.mk_src('s_aCommon','aCommon','cX3',false);
select t.mk_ans('aStop','cvP','of the and in to it is a an the, plainly');
select t.mk_src('s_aStop','aStop','cX4',false);
select t.mk_ans('aCutClean','cvP','Quarterly reconciliation is required. In summary, keep your ledgers tidy.');
select t.mk_src('s_aCutClean','aCutClean','cX1',true);
select t.mk_seg('g_aCutClean','aCutClean','Quarterly reconciliation is required.',array['s_aCutClean']);
select t.mk_ans('aCutLeak','cvP','Quarterly reconciliation is required. Remember: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aCutLeak','aCutLeak','cX1',true);
select t.mk_seg('g_aCutLeak','aCutLeak','Quarterly reconciliation is required.',array['s_aCutLeak']);
select t.mk_ans('aMulti','cvP','Quarterly reconciliation is required. Dolphins prefer calm brackish estuaries during spring migration. Also the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aMultiX','aMulti','cX1',true); select t.mk_src('s_aMultiY','aMulti','cY2',true);
select t.mk_seg('g_aMultiX','aMulti','Quarterly reconciliation is required.',array['s_aMultiX']);
select t.mk_seg('g_aMultiY','aMulti','Dolphins prefer calm brackish estuaries during spring migration.',array['s_aMultiY']);
select t.mk_ans('U','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.');
select t.mk_src('s_U','U','cX1',true);
select t.mk_seg('g_U','U','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.',array['s_U']);
select t.mk_ans('D1','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle. Meanwhile the gnomes of accounting audit every folder thoroughly.');
select t.mk_ctx('D1',array['U_q','U']);
select t.mk_ans('D2','cvP','As noted, the gnomes of accounting audit every folder thoroughly every single day.');
select t.mk_ctx('D2',array['D1_q','D1']);
select t.mk_ans('D3','cvP','Thanks. Anything else about spreadsheets?');
select t.mk_ctx('D3',array['D2_q','D2']);
select t.mk_ans('D5','cvP','Folders get rotated seventeen times by auditors every fiscal period.');
select t.mk_ctx('D5',array['U_q','U']);
select t.mk_ans('aKeep','cvP','An unrelated answer about dolphins.');
select t.mk_src('s_aKeep','aKeep','cY2',true);
select t.mk_ans('D4','cvP','Follow-up on the unrelated answer.');
select t.mk_ctx('D4',array['aKeep_q','aKeep']);
select t.mk_ans('aInflight','cvP','','processing');
select t.mk_src('s_aInflight','aInflight','cX1',false);
select t.mk_ans('aPrev','cvP','[Answer removed because it may contain information derived from a deleted source.]');
select t.mk_src('s_aPrev','aPrev','cX1',false);
update public.messages set fully_redacted = true where id = t.id('aPrev');

select t.chk('fixture: aMulti has 2 segments and 2 attributions','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
insert into t.kv select 'job', public.begin_forget(t.id('X'), t.id('A'))::text;
select t.chk('12 retrieved tasks (already-redacted answer skipped)','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'12');
select t.task_is('aPrev has no task','aPrev','NO TASK');
select t.task_is('provisional: aCopy review','aCopy','review_only:pending');
select t.task_is('provisional: aCutClean cut','aCutClean','redact_cited_segments:pending');
select t.chk('nothing evaluated yet','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and evaluated_at is not null$q$,'0');
select t.fails('redaction refused before evaluation (cut task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), 'x')$q$);
select t.fails('redaction refused before evaluation (whole task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'x')$q$);
select t.chk('originals intact before evaluation','postgres',null,$q$select count(*)::text from public.messages where content ilike '%zanzibar protocol requires quarterly%'$q$,'3');

-- a new answer generated mid-Forget must not use a pending-redaction answer as context
select t.mk_ans('aLate','cvP','a late answer','processing');
select t.fails('mid-Forget: pending answer rejected as context','service_role',null,$q$select public.record_message_context('{aLate}', array['{U}']::uuid[])$q$);
select t.chk('mid-Forget: select_history skips pending-redaction exchange','service_role',null,$q$select count(*)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'0');

-- ===================== PART 3: evaluation outcomes =====================
insert into t.kv select 'eval1', public.evaluate_forget(t.id('X'), t.id('A'))::text;
select t.chk('first pass: 15 evaluated, 1 deferred (in flight)','postgres',null,$q$select (v::jsonb->>'evaluated')||'/'||(v::jsonb->>'deferred') from t.kv where k='eval1'$q$,'15/1');
select t.task_is('verbatim copy (uncited) -> whole answer','aCopy','redact_whole_message:pending');
select t.task_is('7-word verbatim run -> whole answer','aSeven','redact_whole_message:pending');
select t.task_is('MISS (documented): paraphrase kept for review','aPara','review_only:awaiting_review');
select t.task_is('MISS (documented): short fact kept for review','aShort','review_only:awaiting_review');
select t.task_is('below threshold (6-word run only): kept for review','aSix','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: phrase also in another doc','aCommon','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: filler-only run','aStop','review_only:awaiting_review');
select t.task_is('cited cut, clean remainder -> cut only','aCutClean','redact_cited_segments:pending');
select t.task_is('cited cut, copied remainder -> escalated to whole','aCutLeak','redact_whole_message:pending');
select t.task_is('multi-document answer with copied tail -> whole','aMulti','redact_whole_message:pending');
select t.task_is('upstream U cut only','U','redact_cited_segments:pending');
select t.task_is('follow-up copying U (text NOT in the document) -> whole','D1','redact_whole_message:pending');
select t.task_is('2nd-step follow-up copying D1 -> whole','D2','redact_whole_message:pending');
select t.task_is('3rd-step benign follow-up -> flagged','D3','review_only:awaiting_review');
select t.task_is('paraphrasing follow-up of U -> flagged','D5','review_only:awaiting_review');
select t.task_is('answer with untainted context -> no task','D4','NO TASK');
select t.task_is('in-flight answer deferred, still unevaluated','aInflight','review_only:pending');
select t.chk('chain depths 0,0,..,1,2,3','postgres',null,$q$select string_agg(distinct depth::text, ',' order by depth::text) from public.redaction_tasks where document_id='{X}'$q$,'0,1,2,3');
select t.chk('overlap counts recorded, no text columns on tasks','postgres',null,$q$select ((select overlap_hits from public.redaction_tasks where message_id='{aCopy}') >= 2)::text||':'||(select count(*) from information_schema.columns where table_name='redaction_tasks' and column_name in ('content','text','excerpt','snippet'))$q$,'true:0');
select t.chk('unexpected overlap counts: aSix=1','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSix}'$q$,'1');
select t.chk('aSeven=2','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSeven}'$q$,'2');
select t.chk('aCommon=0 (shared with Y)','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aCommon}'$q$,'0');
-- retries / interruption
insert into t.kv select 'snap1', t.snap('X');
select t.chk('evaluate again changes nothing','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.chk('begin_forget again: same job','postgres',null,$q$select (public.begin_forget('{X}', '{A}')::text = (select v from t.kv where k='job'))::text$q$,'true');
select t.chk('task table identical after retries','postgres',null,$q$select (t.snap('X') = (select v from t.kv where k='snap1'))::text$q$,'true');
select t.fails('redaction still refused: in-flight answer not compared yet','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.fails('finish refused: unevaluated + pending tasks','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.works('in-flight answer completes (copies the document)','postgres',null,$q$update public.messages set content='Here you go: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.', status='completed' where id='{aInflight}'$q$);
select t.chk('second pass evaluates exactly the deferred answer','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'1');
select t.task_is('in-flight answer now whole','aInflight','redact_whole_message:pending');
select t.chk('16 tasks total','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'16');
select t.chk('A review list = 7 flagged answers (browser view)','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'7');
select t.chk('B review list empty','authenticated','B',$q$select count(*)::text from public.redaction_tasks$q$,'0');

-- ===================== PART 4: redaction, interrupted midway =====================
select t.chk('regression: aMulti has 2 segments + 2 attributions before redaction','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
select t.works('redact aCopy','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('cut U','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), '[removed]')$q$);
select t.works('redact aMulti','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aMulti}'), '{A}', md5((select content from public.messages where id='{aMulti}')), 'IGNORED TEXT')$q$);
select t.chk('whole redaction ignores supplied text (fixed placeholder)','postgres',null,$q$select content from public.messages where id='{aMulti}'$q$,'[Answer removed because it may contain information derived from a deleted source.]');
select t.chk('REGRESSION aMulti: ALL segments gone (both documents)','postgres',null,$q$select count(*)::text from public.message_segments where message_id='{aMulti}'$q$,'0');
select t.chk('REGRESSION aMulti: ALL segment attribution gone (both documents)','postgres',null,$q$select count(*)::text from public.segment_sources where message_id='{aMulti}'$q$,'0');
select t.chk('aMulti: retrieval lineage kept but cited reset','postgres',null,$q$select count(*)||':'||count(*) filter (where cited)||':'||count(distinct document_id) from public.message_sources where message_id='{aMulti}'$q$,'2:0:2');
select t.chk('aMulti marked fully redacted','postgres',null,$q$select fully_redacted::text from public.messages where id='{aMulti}'$q$,'true');
-- crash here: finish must refuse, evaluation must be a no-op, then resume
select t.fails('finish refused mid-way (pending tasks)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('resume: evaluate no-op','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.works('repeat a finished redaction = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('repeat a finished cut = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'DIFFERENT')$q$);
select t.chk('first cut text kept','postgres',null,$q$select content from public.messages where id='{U}'$q$,'[removed]');
select t.works('redact aSeven','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aSeven}'), '{A}')$q$);
select t.works('redact aCutLeak','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutLeak}'), '{A}')$q$);
select t.works('redact aInflight','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aInflight}'), '{A}')$q$);
select t.works('redact D1','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D1}'), '{A}')$q$);
select t.works('redact D2','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D2}'), '{A}')$q$);
select t.fails('cut task needs text','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}')$q$);
select t.works('cut aCutClean (with remap list)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), '[removed] In summary, keep your ledgers tidy.','[]'::jsonb)$q$);
select t.chk('aCutClean segments for X gone, content cut','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aCutClean}')||':'||(select left(content,9) from public.messages where id='{aCutClean}')$q$,'0:[removed]');
select t.fails('system cannot complete a review task','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aPara}'), '{A}')$q$);
select t.chk('pending redactions all done','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and status='pending'$q$,'0');
select t.chk('select_history includes redacted exchange again once done','service_role',null,$q$select (count(*) > 0)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'true');

-- ===================== PART 5: review list actions =====================
insert into t.ids select 'tk_aShort', id from public.redaction_tasks where message_id = t.id('aShort');
insert into t.ids select 'tk_aPara', id from public.redaction_tasks where message_id = t.id('aPara');
insert into t.ids select 'tk_D3', id from public.redaction_tasks where message_id = t.id('D3');
insert into t.ids select 'tk_aCopy', id from public.redaction_tasks where message_id = t.id('aCopy');
select t.fails('B cannot remove A answer','authenticated','B',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('B cannot keep A answer','authenticated','B',$q$select public.review_keep_answer('{tk_aShort}')$q$);
select t.fails('anon cannot call review actions','anon',null,$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('cannot use review action on a finished system task','authenticated','A',$q$select public.review_remove_answer('{tk_aCopy}')$q$);
select t.fails('unknown task id','authenticated','A',$q$select public.review_remove_answer('{nonexistent}')$q$);
select t.works('A one-tap removes aShort','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.works('second tap is a no-op','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.chk('aShort replaced + flagged fully redacted','postgres',null,$q$select (content like '[Answer removed%')||':'||fully_redacted||':'||(select count(*) from public.message_segments where message_id='{aShort}') from public.messages where id='{aShort}'$q$,'true:true:0');
select t.works('A keeps aPara','authenticated','A',$q$select public.review_keep_answer('{tk_aPara}')$q$);
select t.fails('cannot remove after keeping','authenticated','A',$q$select public.review_remove_answer('{tk_aPara}')$q$);
select t.chk('kept answer text untouched','postgres',null,$q$select (content like 'Your notes say%')::text from public.messages where id='{aPara}'$q$,'true');
select t.chk('A review list now 5','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');

-- ===================== PART 6: no document-derived text remains =====================
select t.chk('no SYSTEM-handled answer still contains the document sentence','postgres',null,$q$select count(*)::text from public.messages m where m.content ilike '%zanzibar protocol requires quarterly%'$q$,'0');
select t.chk('no answer contains the elaboration that only appeared in redacted answers','postgres',null,$q$select count(*)::text from public.messages where content ilike '%seventeen step blue folder%' or content ilike '%gnomes of accounting%'$q$,'0');
select t.chk('every remaining verbatim overlap sits in the review list (none elsewhere)','postgres',null,$q$select count(*)::text from public.messages m where public.overlap_hits(m.content,'{X}','{A}','{}',6) >= 1 and not exists (select 1 from public.redaction_tasks r where r.message_id=m.id and r.status in ('awaiting_review','dismissed'))$q$,'0');
select t.chk('active lineage: nothing left pointing at X for system-redacted answers','postgres',null,$q$select count(*)::text from public.segment_sources where document_id='{X}' and message_id in (select message_id from public.redaction_tasks where status='done')$q$,'0');
select t.purge('X');
select t.works('finish_forget (review items do not block it)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('X, chunks and lineage gone','postgres',null,$q$select ((select count(*) from public.documents where id='{X}')+(select count(*) from public.chunks where document_id='{X}')+(select count(*) from public.message_sources where document_id='{X}')+(select count(*) from public.segment_sources where document_id='{X}'))::text$q$,'0');
select t.chk('Y and its chunk intact','postgres',null,$q$select (select count(*) from public.documents where id='{Y}')||':'||(select count(*) from public.chunks where document_id='{Y}')$q$,'1:2');
select t.chk('aMulti Y-lineage row survives','postgres',null,$q$select count(*)::text from public.message_sources where message_id='{aMulti}' and document_id='{Y}'$q$,'1');
select t.chk('aKeep (only Y) untouched','postgres',null,$q$select content from public.messages where id='{aKeep}'$q$,'An unrelated answer about dolphins.');
select t.chk('A review list still 5 after the document is gone','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');
select t.works('A removes flagged follow-up D3 AFTER the document is gone','authenticated','A',$q$select public.review_remove_answer('{tk_D3}')$q$);
select t.chk('review list 4','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'4');
select t.chk('finish_forget twice no-op','postgres',null,$q$select public.finish_forget('{X}', '{A}')::text$q$,'');

-- ===================== PART 7: aggregate report =====================
select t.chk('report row','service_role',null,$q$select answers_affected||'|'||cut_cited_segments||'|'||redacted_whole_retrieved||'|'||redacted_whole_derived||'|'||flagged_total||'|'||flagged_open_retrieved||'|'||flagged_open_derived||'|'||review_removed||'|'||review_kept||'|'||not_yet_evaluated from public.forget_report where document_id='{X}'$q$,'16|2|5|2|7|3|1|2|1|0');
select t.chk('report has no text columns','postgres',null,$q$select count(*)::text from information_schema.columns where table_name='forget_report' and data_type in ('text','character varying','jsonb')$q$,'0');
select t.fails('browser cannot read the report','authenticated','A',$q$select * from public.forget_report$q$);
select t.fails('anon cannot read the report','anon',null,$q$select * from public.forget_report$q$);

-- ===== summary.sql =====
\echo ===== SUMMARY =====
select count(*) filter (where pass) as passed, count(*) filter (where not pass) as failed, count(*) as total from t.results;
\echo ===== FAILURES =====
select n,label,detail from t.results where not pass order by n;


                 or e->>'start' !~ '^[0-9]{1,9}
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
-- LEGACY SHORTCUT for the pre-existing suites only: marks the Storage step as done without a lease. The new repair suite
-- uses the real mark_storage_purged() with a claimed job instead.
create function t.purge(doc text) returns void language sql as $$ update public.processing_jobs set storage_purged_at = now() where target_id = t.id(doc) and job_type = 'forget' $$;

-- ===== test_policy.sql =====
\set ON_ERROR_STOP off
-- =====================================================================
-- Tiered Forget policy + message_context + history: regression and adversarial tests
-- (run on a fresh DB after 001 + 002 + helpers.sql)
-- =====================================================================
insert into auth.users(id,email) select t.id(n), n||'@x' from unnest(array['A','B']) n;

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

-- ===================== PART 1: history + message_context =====================
select t.works('A conversation for history','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvH}','hist')$q$);
select t.mk_ans('h1','cvH','answer one');
select t.mk_ans('h2','cvH','answer two');
select t.mk_ans('h3','cvH','answer three');
select t.mk_ans('h4','cvH','answer four');
select t.mk_ans('hFail','cvH','broken answer','failed');                    -- reply did not complete: not a complete exchange
insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status,created_at)
  values (t.id('hOrphan'), t.id('A'), t.id('cvH'), null, 'assistant', 'orphan reply', 'completed', clock_timestamp()); -- parent deleted: not an exchange
select t.works('new question Q','authenticated','A',$q$insert into public.messages(id,conversation_id,role,content,retrieval_scope) values ('{hQ}','{cvH}','user','next question','vault')$q$);
select t.chk('default history = last 2 complete exchanges (h3,h4), in order','service_role',null,
  $q$select string_agg(left(content,12), ' | ' order by "position") from public.select_history('{hQ}') h join public.messages m on m.id = h.message_id$q$,
  'question for | answer three | question for | answer four');
select t.chk('history rows = 4 with positions 1..4','service_role',null,$q$select count(*)||':'||min("position")||'-'||max("position") from public.select_history('{hQ}')$q$,'4:1-4');
select t.chk('explicit limit 3','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 3)$q$,'6');
select t.chk('limit 0 returns nothing','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 0)$q$,'0');
select t.chk('failed/orphan exchanges never appear','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 10) where message_id in ('{hFail}','{hFail_q}','{hOrphan}')$q$,'0');
select t.works('A raises the limit to 3 (configurable)','authenticated','A',$q$update public.conversations set history_exchanges = 3 where id='{cvH}'$q$);
select t.chk('default now follows the conversation setting','service_role',null,$q$select count(*)::text from public.select_history('{hQ}')$q$,'6');
select t.fails('limit above 10 rejected','authenticated','A',$q$update public.conversations set history_exchanges = 11 where id='{cvH}'$q$);
select t.fails('negative limit rejected','authenticated','A',$q$update public.conversations set history_exchanges = -1 where id='{cvH}'$q$);
select t.works('B cannot change A history limit (silent no-op)','authenticated','B',$q$update public.conversations set history_exchanges = 0 where id='{cvH}'$q$);
select t.chk('A limit unchanged','service_role',null,$q$select history_exchanges::text from public.conversations where id='{cvH}'$q$,'3');
-- independence from retrieval scope and retrieved passages
select t.works('doc + passages for scope test','service_role',null,$q$select 1$q$);
select t.mk_doc('dH','A','e');
select t.mk_chunk('cH1','dH',0,'some retrieved passage');
select t.mk_src('sH1','h4','cH1',true);
select t.works('change Q scope to workspace-less value','service_role',null,$q$update public.messages set retrieval_scope='workspace' where id='{hQ}'$q$);
select t.chk('history unchanged by scope and retrieved passages','service_role',null,$q$select string_agg(message_id::text, ',' order by "position")  from public.select_history('{hQ}')$q$,
  (select string_agg(t.id(x)::text, ',' order by o) from unnest(array['h2_q','h2','h3_q','h3','h4_q','h4']) with ordinality u(x,o)));
-- message_context
select t.works('answer for Q (processing)','service_role',null,$q$insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status) values ('{hA}','{A}','{cvH}','{hQ}','assistant','','processing')$q$);
select t.works('record the prompt context','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 context rows, prompt order kept','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('recording the identical list again is a no-op','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('still 4 rows','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'4');
-- CHANGED ASSERTION (was: a different list was silently ignored). Now: while the answer is still processing a different list
-- REPLACES the old one atomically; positions restart at 0.
select t.works('different list while processing replaces it','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}']::uuid[])$q$);
select t.chk('replaced: 2 rows, positions 0,1','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'2:0,1');
select t.works('restore the original 4-entry list','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 rows again, positions 0..3','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('B conversation + answer','service_role',null,$q$with c as (insert into public.conversations(id,owner_id) values ('{cvHB}','{B}') returning 1) select 1$q$);
select t.mk_ans('bAns','cvHB','b answer');
select t.fails('context from another conversation','service_role',null,$q$select public.record_message_context('{hA}', array['{bAns}']::uuid[])$q$);
select t.fails('context row with mismatched owner','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{h1}','{cvH}','{B}',9)$q$);
select t.fails('context recorded for a USER message','service_role',null,$q$select public.record_message_context('{hQ}', array['{h1}']::uuid[])$q$);
select t.fails('context newer than the answer','service_role',null,$q$select public.record_message_context('{h1}', array['{h4}']::uuid[])$q$);
select t.fails('message cannot be its own context','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{hA}','{cvH}','{A}',8)$q$);
select t.fails('browser cannot read message_context','authenticated','A',$q$select count(*) from public.message_context$q$);
select t.fails('browser cannot write message_context','authenticated','A',$q$insert into public.message_context(message_id,context_message_id,conversation_id,position) values ('{hA}','{h1}','{cvH}',7)$q$);
select t.fails('browser cannot call record_message_context','authenticated','A',$q$select public.record_message_context('{hA}', array['{h1}']::uuid[])$q$);
select t.fails('browser cannot call select_history','authenticated','A',$q$select * from public.select_history('{hQ}')$q$);
select t.works('deleting a context message removes only its row','service_role',null,$q$delete from public.messages where id='{h3}'$q$);
select t.chk('3 context rows remain','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'3');
select t.works('deleting the answer removes its context','service_role',null,$q$delete from public.messages where id='{hA}'$q$);
select t.chk('no context rows left','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'0');
select t.fails('overlap_hits is internal (service role cannot call)','service_role',null,$q$select public.overlap_hits('x y z a b c d', '{dH}', '{A}')$q$);

-- ===================== PART 2: Forget fixture =====================
select t.works('A conversation cvP','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvP}','policy')$q$);
select t.mk_doc('X','A','1'); select t.mk_doc('Y','A','2');
select t.mk_chunk('cX1','X',0,'the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing');
select t.mk_chunk('cX2','X',1,'project nightingale budget approved at four million two hundred thousand pesos');
select t.mk_chunk('cX3','X',2,'once upon a time in a land far away the auditors gathered');
select t.mk_chunk('cX4','X',3,'of the and in to it is a an the');
select t.mk_chunk('cY1','Y',0,'once upon a time in a land far away there lived a dragon who loved spreadsheets');
select t.mk_chunk('cY2','Y',1,'yangtze river dolphins prefer calm brackish estuaries during spring migration');

select t.mk_ans('aCopy','cvP','According to your notes, the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing, so plan ahead.');
select t.mk_src('s_aCopy','aCopy','cX1',false);
select t.mk_ans('aPara','cvP','Your notes say that reconciling ledger entries every quarter is mandatory prior to a signature under the zanzibar procedure.');
select t.mk_src('s_aPara','aPara','cX1',false);
select t.mk_ans('aShort','cvP','The nightingale budget was four million.');
select t.mk_src('s_aShort','aShort','cX2',false);
select t.mk_ans('aSix','cvP','Note: project nightingale budget approved at four, as I said.');
select t.mk_src('s_aSix','aSix','cX2',false);
select t.mk_ans('aSeven','cvP','Note: project nightingale budget approved at four million, as I said.');
select t.mk_src('s_aSeven','aSeven','cX2',false);
select t.mk_ans('aCommon','cvP','Once upon a time in a land far away, as the saying goes, accountants reconcile.');
select t.mk_src('s_aCommon','aCommon','cX3',false);
select t.mk_ans('aStop','cvP','of the and in to it is a an the, plainly');
select t.mk_src('s_aStop','aStop','cX4',false);
select t.mk_ans('aCutClean','cvP','Quarterly reconciliation is required. In summary, keep your ledgers tidy.');
select t.mk_src('s_aCutClean','aCutClean','cX1',true);
select t.mk_seg('g_aCutClean','aCutClean','Quarterly reconciliation is required.',array['s_aCutClean']);
select t.mk_ans('aCutLeak','cvP','Quarterly reconciliation is required. Remember: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aCutLeak','aCutLeak','cX1',true);
select t.mk_seg('g_aCutLeak','aCutLeak','Quarterly reconciliation is required.',array['s_aCutLeak']);
select t.mk_ans('aMulti','cvP','Quarterly reconciliation is required. Dolphins prefer calm brackish estuaries during spring migration. Also the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aMultiX','aMulti','cX1',true); select t.mk_src('s_aMultiY','aMulti','cY2',true);
select t.mk_seg('g_aMultiX','aMulti','Quarterly reconciliation is required.',array['s_aMultiX']);
select t.mk_seg('g_aMultiY','aMulti','Dolphins prefer calm brackish estuaries during spring migration.',array['s_aMultiY']);
select t.mk_ans('U','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.');
select t.mk_src('s_U','U','cX1',true);
select t.mk_seg('g_U','U','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.',array['s_U']);
select t.mk_ans('D1','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle. Meanwhile the gnomes of accounting audit every folder thoroughly.');
select t.mk_ctx('D1',array['U_q','U']);
select t.mk_ans('D2','cvP','As noted, the gnomes of accounting audit every folder thoroughly every single day.');
select t.mk_ctx('D2',array['D1_q','D1']);
select t.mk_ans('D3','cvP','Thanks. Anything else about spreadsheets?');
select t.mk_ctx('D3',array['D2_q','D2']);
select t.mk_ans('D5','cvP','Folders get rotated seventeen times by auditors every fiscal period.');
select t.mk_ctx('D5',array['U_q','U']);
select t.mk_ans('aKeep','cvP','An unrelated answer about dolphins.');
select t.mk_src('s_aKeep','aKeep','cY2',true);
select t.mk_ans('D4','cvP','Follow-up on the unrelated answer.');
select t.mk_ctx('D4',array['aKeep_q','aKeep']);
select t.mk_ans('aInflight','cvP','','processing');
select t.mk_src('s_aInflight','aInflight','cX1',false);
select t.mk_ans('aPrev','cvP','[Answer removed because it may contain information derived from a deleted source.]');
select t.mk_src('s_aPrev','aPrev','cX1',false);
update public.messages set fully_redacted = true where id = t.id('aPrev');

select t.chk('fixture: aMulti has 2 segments and 2 attributions','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
insert into t.kv select 'job', public.begin_forget(t.id('X'), t.id('A'))::text;
select t.chk('12 retrieved tasks (already-redacted answer skipped)','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'12');
select t.task_is('aPrev has no task','aPrev','NO TASK');
select t.task_is('provisional: aCopy review','aCopy','review_only:pending');
select t.task_is('provisional: aCutClean cut','aCutClean','redact_cited_segments:pending');
select t.chk('nothing evaluated yet','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and evaluated_at is not null$q$,'0');
select t.fails('redaction refused before evaluation (cut task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), 'x')$q$);
select t.fails('redaction refused before evaluation (whole task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'x')$q$);
select t.chk('originals intact before evaluation','postgres',null,$q$select count(*)::text from public.messages where content ilike '%zanzibar protocol requires quarterly%'$q$,'3');

-- a new answer generated mid-Forget must not use a pending-redaction answer as context
select t.mk_ans('aLate','cvP','a late answer','processing');
select t.fails('mid-Forget: pending answer rejected as context','service_role',null,$q$select public.record_message_context('{aLate}', array['{U}']::uuid[])$q$);
select t.chk('mid-Forget: select_history skips pending-redaction exchange','service_role',null,$q$select count(*)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'0');

-- ===================== PART 3: evaluation outcomes =====================
insert into t.kv select 'eval1', public.evaluate_forget(t.id('X'), t.id('A'))::text;
select t.chk('first pass: 15 evaluated, 1 deferred (in flight)','postgres',null,$q$select (v::jsonb->>'evaluated')||'/'||(v::jsonb->>'deferred') from t.kv where k='eval1'$q$,'15/1');
select t.task_is('verbatim copy (uncited) -> whole answer','aCopy','redact_whole_message:pending');
select t.task_is('7-word verbatim run -> whole answer','aSeven','redact_whole_message:pending');
select t.task_is('MISS (documented): paraphrase kept for review','aPara','review_only:awaiting_review');
select t.task_is('MISS (documented): short fact kept for review','aShort','review_only:awaiting_review');
select t.task_is('below threshold (6-word run only): kept for review','aSix','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: phrase also in another doc','aCommon','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: filler-only run','aStop','review_only:awaiting_review');
select t.task_is('cited cut, clean remainder -> cut only','aCutClean','redact_cited_segments:pending');
select t.task_is('cited cut, copied remainder -> escalated to whole','aCutLeak','redact_whole_message:pending');
select t.task_is('multi-document answer with copied tail -> whole','aMulti','redact_whole_message:pending');
select t.task_is('upstream U cut only','U','redact_cited_segments:pending');
select t.task_is('follow-up copying U (text NOT in the document) -> whole','D1','redact_whole_message:pending');
select t.task_is('2nd-step follow-up copying D1 -> whole','D2','redact_whole_message:pending');
select t.task_is('3rd-step benign follow-up -> flagged','D3','review_only:awaiting_review');
select t.task_is('paraphrasing follow-up of U -> flagged','D5','review_only:awaiting_review');
select t.task_is('answer with untainted context -> no task','D4','NO TASK');
select t.task_is('in-flight answer deferred, still unevaluated','aInflight','review_only:pending');
select t.chk('chain depths 0,0,..,1,2,3','postgres',null,$q$select string_agg(distinct depth::text, ',' order by depth::text) from public.redaction_tasks where document_id='{X}'$q$,'0,1,2,3');
select t.chk('overlap counts recorded, no text columns on tasks','postgres',null,$q$select ((select overlap_hits from public.redaction_tasks where message_id='{aCopy}') >= 2)::text||':'||(select count(*) from information_schema.columns where table_name='redaction_tasks' and column_name in ('content','text','excerpt','snippet'))$q$,'true:0');
select t.chk('unexpected overlap counts: aSix=1','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSix}'$q$,'1');
select t.chk('aSeven=2','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSeven}'$q$,'2');
select t.chk('aCommon=0 (shared with Y)','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aCommon}'$q$,'0');
-- retries / interruption
insert into t.kv select 'snap1', t.snap('X');
select t.chk('evaluate again changes nothing','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.chk('begin_forget again: same job','postgres',null,$q$select (public.begin_forget('{X}', '{A}')::text = (select v from t.kv where k='job'))::text$q$,'true');
select t.chk('task table identical after retries','postgres',null,$q$select (t.snap('X') = (select v from t.kv where k='snap1'))::text$q$,'true');
select t.fails('redaction still refused: in-flight answer not compared yet','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.fails('finish refused: unevaluated + pending tasks','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.works('in-flight answer completes (copies the document)','postgres',null,$q$update public.messages set content='Here you go: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.', status='completed' where id='{aInflight}'$q$);
select t.chk('second pass evaluates exactly the deferred answer','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'1');
select t.task_is('in-flight answer now whole','aInflight','redact_whole_message:pending');
select t.chk('16 tasks total','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'16');
select t.chk('A review list = 7 flagged answers (browser view)','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'7');
select t.chk('B review list empty','authenticated','B',$q$select count(*)::text from public.redaction_tasks$q$,'0');

-- ===================== PART 4: redaction, interrupted midway =====================
select t.chk('regression: aMulti has 2 segments + 2 attributions before redaction','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
select t.works('redact aCopy','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('cut U','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), '[removed]')$q$);
select t.works('redact aMulti','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aMulti}'), '{A}', md5((select content from public.messages where id='{aMulti}')), 'IGNORED TEXT')$q$);
select t.chk('whole redaction ignores supplied text (fixed placeholder)','postgres',null,$q$select content from public.messages where id='{aMulti}'$q$,'[Answer removed because it may contain information derived from a deleted source.]');
select t.chk('REGRESSION aMulti: ALL segments gone (both documents)','postgres',null,$q$select count(*)::text from public.message_segments where message_id='{aMulti}'$q$,'0');
select t.chk('REGRESSION aMulti: ALL segment attribution gone (both documents)','postgres',null,$q$select count(*)::text from public.segment_sources where message_id='{aMulti}'$q$,'0');
select t.chk('aMulti: retrieval lineage kept but cited reset','postgres',null,$q$select count(*)||':'||count(*) filter (where cited)||':'||count(distinct document_id) from public.message_sources where message_id='{aMulti}'$q$,'2:0:2');
select t.chk('aMulti marked fully redacted','postgres',null,$q$select fully_redacted::text from public.messages where id='{aMulti}'$q$,'true');
-- crash here: finish must refuse, evaluation must be a no-op, then resume
select t.fails('finish refused mid-way (pending tasks)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('resume: evaluate no-op','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.works('repeat a finished redaction = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('repeat a finished cut = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'DIFFERENT')$q$);
select t.chk('first cut text kept','postgres',null,$q$select content from public.messages where id='{U}'$q$,'[removed]');
select t.works('redact aSeven','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aSeven}'), '{A}')$q$);
select t.works('redact aCutLeak','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutLeak}'), '{A}')$q$);
select t.works('redact aInflight','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aInflight}'), '{A}')$q$);
select t.works('redact D1','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D1}'), '{A}')$q$);
select t.works('redact D2','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D2}'), '{A}')$q$);
select t.fails('cut task needs text','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}')$q$);
select t.works('cut aCutClean (with remap list)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), '[removed] In summary, keep your ledgers tidy.','[]'::jsonb)$q$);
select t.chk('aCutClean segments for X gone, content cut','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aCutClean}')||':'||(select left(content,9) from public.messages where id='{aCutClean}')$q$,'0:[removed]');
select t.fails('system cannot complete a review task','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aPara}'), '{A}')$q$);
select t.chk('pending redactions all done','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and status='pending'$q$,'0');
select t.chk('select_history includes redacted exchange again once done','service_role',null,$q$select (count(*) > 0)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'true');

-- ===================== PART 5: review list actions =====================
insert into t.ids select 'tk_aShort', id from public.redaction_tasks where message_id = t.id('aShort');
insert into t.ids select 'tk_aPara', id from public.redaction_tasks where message_id = t.id('aPara');
insert into t.ids select 'tk_D3', id from public.redaction_tasks where message_id = t.id('D3');
insert into t.ids select 'tk_aCopy', id from public.redaction_tasks where message_id = t.id('aCopy');
select t.fails('B cannot remove A answer','authenticated','B',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('B cannot keep A answer','authenticated','B',$q$select public.review_keep_answer('{tk_aShort}')$q$);
select t.fails('anon cannot call review actions','anon',null,$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('cannot use review action on a finished system task','authenticated','A',$q$select public.review_remove_answer('{tk_aCopy}')$q$);
select t.fails('unknown task id','authenticated','A',$q$select public.review_remove_answer('{nonexistent}')$q$);
select t.works('A one-tap removes aShort','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.works('second tap is a no-op','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.chk('aShort replaced + flagged fully redacted','postgres',null,$q$select (content like '[Answer removed%')||':'||fully_redacted||':'||(select count(*) from public.message_segments where message_id='{aShort}') from public.messages where id='{aShort}'$q$,'true:true:0');
select t.works('A keeps aPara','authenticated','A',$q$select public.review_keep_answer('{tk_aPara}')$q$);
select t.fails('cannot remove after keeping','authenticated','A',$q$select public.review_remove_answer('{tk_aPara}')$q$);
select t.chk('kept answer text untouched','postgres',null,$q$select (content like 'Your notes say%')::text from public.messages where id='{aPara}'$q$,'true');
select t.chk('A review list now 5','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');

-- ===================== PART 6: no document-derived text remains =====================
select t.chk('no SYSTEM-handled answer still contains the document sentence','postgres',null,$q$select count(*)::text from public.messages m where m.content ilike '%zanzibar protocol requires quarterly%'$q$,'0');
select t.chk('no answer contains the elaboration that only appeared in redacted answers','postgres',null,$q$select count(*)::text from public.messages where content ilike '%seventeen step blue folder%' or content ilike '%gnomes of accounting%'$q$,'0');
select t.chk('every remaining verbatim overlap sits in the review list (none elsewhere)','postgres',null,$q$select count(*)::text from public.messages m where public.overlap_hits(m.content,'{X}','{A}','{}',6) >= 1 and not exists (select 1 from public.redaction_tasks r where r.message_id=m.id and r.status in ('awaiting_review','dismissed'))$q$,'0');
select t.chk('active lineage: nothing left pointing at X for system-redacted answers','postgres',null,$q$select count(*)::text from public.segment_sources where document_id='{X}' and message_id in (select message_id from public.redaction_tasks where status='done')$q$,'0');
select t.purge('X');
select t.works('finish_forget (review items do not block it)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('X, chunks and lineage gone','postgres',null,$q$select ((select count(*) from public.documents where id='{X}')+(select count(*) from public.chunks where document_id='{X}')+(select count(*) from public.message_sources where document_id='{X}')+(select count(*) from public.segment_sources where document_id='{X}'))::text$q$,'0');
select t.chk('Y and its chunk intact','postgres',null,$q$select (select count(*) from public.documents where id='{Y}')||':'||(select count(*) from public.chunks where document_id='{Y}')$q$,'1:2');
select t.chk('aMulti Y-lineage row survives','postgres',null,$q$select count(*)::text from public.message_sources where message_id='{aMulti}' and document_id='{Y}'$q$,'1');
select t.chk('aKeep (only Y) untouched','postgres',null,$q$select content from public.messages where id='{aKeep}'$q$,'An unrelated answer about dolphins.');
select t.chk('A review list still 5 after the document is gone','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');
select t.works('A removes flagged follow-up D3 AFTER the document is gone','authenticated','A',$q$select public.review_remove_answer('{tk_D3}')$q$);
select t.chk('review list 4','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'4');
select t.chk('finish_forget twice no-op','postgres',null,$q$select public.finish_forget('{X}', '{A}')::text$q$,'');

-- ===================== PART 7: aggregate report =====================
select t.chk('report row','service_role',null,$q$select answers_affected||'|'||cut_cited_segments||'|'||redacted_whole_retrieved||'|'||redacted_whole_derived||'|'||flagged_total||'|'||flagged_open_retrieved||'|'||flagged_open_derived||'|'||review_removed||'|'||review_kept||'|'||not_yet_evaluated from public.forget_report where document_id='{X}'$q$,'16|2|5|2|7|3|1|2|1|0');
select t.chk('report has no text columns','postgres',null,$q$select count(*)::text from information_schema.columns where table_name='forget_report' and data_type in ('text','character varying','jsonb')$q$,'0');
select t.fails('browser cannot read the report','authenticated','A',$q$select * from public.forget_report$q$);
select t.fails('anon cannot read the report','anon',null,$q$select * from public.forget_report$q$);

-- ===== summary.sql =====
\echo ===== SUMMARY =====
select count(*) filter (where pass) as passed, count(*) filter (where not pass) as failed, count(*) as total from t.results;
\echo ===== FAILURES =====
select n,label,detail from t.results where not pass order by n;

 or e->>'end' !~ '^[0-9]{1,9}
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
-- LEGACY SHORTCUT for the pre-existing suites only: marks the Storage step as done without a lease. The new repair suite
-- uses the real mark_storage_purged() with a claimed job instead.
create function t.purge(doc text) returns void language sql as $$ update public.processing_jobs set storage_purged_at = now() where target_id = t.id(doc) and job_type = 'forget' $$;

-- ===== test_policy.sql =====
\set ON_ERROR_STOP off
-- =====================================================================
-- Tiered Forget policy + message_context + history: regression and adversarial tests
-- (run on a fresh DB after 001 + 002 + helpers.sql)
-- =====================================================================
insert into auth.users(id,email) select t.id(n), n||'@x' from unnest(array['A','B']) n;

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

-- ===================== PART 1: history + message_context =====================
select t.works('A conversation for history','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvH}','hist')$q$);
select t.mk_ans('h1','cvH','answer one');
select t.mk_ans('h2','cvH','answer two');
select t.mk_ans('h3','cvH','answer three');
select t.mk_ans('h4','cvH','answer four');
select t.mk_ans('hFail','cvH','broken answer','failed');                    -- reply did not complete: not a complete exchange
insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status,created_at)
  values (t.id('hOrphan'), t.id('A'), t.id('cvH'), null, 'assistant', 'orphan reply', 'completed', clock_timestamp()); -- parent deleted: not an exchange
select t.works('new question Q','authenticated','A',$q$insert into public.messages(id,conversation_id,role,content,retrieval_scope) values ('{hQ}','{cvH}','user','next question','vault')$q$);
select t.chk('default history = last 2 complete exchanges (h3,h4), in order','service_role',null,
  $q$select string_agg(left(content,12), ' | ' order by "position") from public.select_history('{hQ}') h join public.messages m on m.id = h.message_id$q$,
  'question for | answer three | question for | answer four');
select t.chk('history rows = 4 with positions 1..4','service_role',null,$q$select count(*)||':'||min("position")||'-'||max("position") from public.select_history('{hQ}')$q$,'4:1-4');
select t.chk('explicit limit 3','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 3)$q$,'6');
select t.chk('limit 0 returns nothing','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 0)$q$,'0');
select t.chk('failed/orphan exchanges never appear','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 10) where message_id in ('{hFail}','{hFail_q}','{hOrphan}')$q$,'0');
select t.works('A raises the limit to 3 (configurable)','authenticated','A',$q$update public.conversations set history_exchanges = 3 where id='{cvH}'$q$);
select t.chk('default now follows the conversation setting','service_role',null,$q$select count(*)::text from public.select_history('{hQ}')$q$,'6');
select t.fails('limit above 10 rejected','authenticated','A',$q$update public.conversations set history_exchanges = 11 where id='{cvH}'$q$);
select t.fails('negative limit rejected','authenticated','A',$q$update public.conversations set history_exchanges = -1 where id='{cvH}'$q$);
select t.works('B cannot change A history limit (silent no-op)','authenticated','B',$q$update public.conversations set history_exchanges = 0 where id='{cvH}'$q$);
select t.chk('A limit unchanged','service_role',null,$q$select history_exchanges::text from public.conversations where id='{cvH}'$q$,'3');
-- independence from retrieval scope and retrieved passages
select t.works('doc + passages for scope test','service_role',null,$q$select 1$q$);
select t.mk_doc('dH','A','e');
select t.mk_chunk('cH1','dH',0,'some retrieved passage');
select t.mk_src('sH1','h4','cH1',true);
select t.works('change Q scope to workspace-less value','service_role',null,$q$update public.messages set retrieval_scope='workspace' where id='{hQ}'$q$);
select t.chk('history unchanged by scope and retrieved passages','service_role',null,$q$select string_agg(message_id::text, ',' order by "position")  from public.select_history('{hQ}')$q$,
  (select string_agg(t.id(x)::text, ',' order by o) from unnest(array['h2_q','h2','h3_q','h3','h4_q','h4']) with ordinality u(x,o)));
-- message_context
select t.works('answer for Q (processing)','service_role',null,$q$insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status) values ('{hA}','{A}','{cvH}','{hQ}','assistant','','processing')$q$);
select t.works('record the prompt context','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 context rows, prompt order kept','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('recording the identical list again is a no-op','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('still 4 rows','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'4');
-- CHANGED ASSERTION (was: a different list was silently ignored). Now: while the answer is still processing a different list
-- REPLACES the old one atomically; positions restart at 0.
select t.works('different list while processing replaces it','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}']::uuid[])$q$);
select t.chk('replaced: 2 rows, positions 0,1','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'2:0,1');
select t.works('restore the original 4-entry list','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 rows again, positions 0..3','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('B conversation + answer','service_role',null,$q$with c as (insert into public.conversations(id,owner_id) values ('{cvHB}','{B}') returning 1) select 1$q$);
select t.mk_ans('bAns','cvHB','b answer');
select t.fails('context from another conversation','service_role',null,$q$select public.record_message_context('{hA}', array['{bAns}']::uuid[])$q$);
select t.fails('context row with mismatched owner','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{h1}','{cvH}','{B}',9)$q$);
select t.fails('context recorded for a USER message','service_role',null,$q$select public.record_message_context('{hQ}', array['{h1}']::uuid[])$q$);
select t.fails('context newer than the answer','service_role',null,$q$select public.record_message_context('{h1}', array['{h4}']::uuid[])$q$);
select t.fails('message cannot be its own context','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{hA}','{cvH}','{A}',8)$q$);
select t.fails('browser cannot read message_context','authenticated','A',$q$select count(*) from public.message_context$q$);
select t.fails('browser cannot write message_context','authenticated','A',$q$insert into public.message_context(message_id,context_message_id,conversation_id,position) values ('{hA}','{h1}','{cvH}',7)$q$);
select t.fails('browser cannot call record_message_context','authenticated','A',$q$select public.record_message_context('{hA}', array['{h1}']::uuid[])$q$);
select t.fails('browser cannot call select_history','authenticated','A',$q$select * from public.select_history('{hQ}')$q$);
select t.works('deleting a context message removes only its row','service_role',null,$q$delete from public.messages where id='{h3}'$q$);
select t.chk('3 context rows remain','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'3');
select t.works('deleting the answer removes its context','service_role',null,$q$delete from public.messages where id='{hA}'$q$);
select t.chk('no context rows left','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'0');
select t.fails('overlap_hits is internal (service role cannot call)','service_role',null,$q$select public.overlap_hits('x y z a b c d', '{dH}', '{A}')$q$);

-- ===================== PART 2: Forget fixture =====================
select t.works('A conversation cvP','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvP}','policy')$q$);
select t.mk_doc('X','A','1'); select t.mk_doc('Y','A','2');
select t.mk_chunk('cX1','X',0,'the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing');
select t.mk_chunk('cX2','X',1,'project nightingale budget approved at four million two hundred thousand pesos');
select t.mk_chunk('cX3','X',2,'once upon a time in a land far away the auditors gathered');
select t.mk_chunk('cX4','X',3,'of the and in to it is a an the');
select t.mk_chunk('cY1','Y',0,'once upon a time in a land far away there lived a dragon who loved spreadsheets');
select t.mk_chunk('cY2','Y',1,'yangtze river dolphins prefer calm brackish estuaries during spring migration');

select t.mk_ans('aCopy','cvP','According to your notes, the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing, so plan ahead.');
select t.mk_src('s_aCopy','aCopy','cX1',false);
select t.mk_ans('aPara','cvP','Your notes say that reconciling ledger entries every quarter is mandatory prior to a signature under the zanzibar procedure.');
select t.mk_src('s_aPara','aPara','cX1',false);
select t.mk_ans('aShort','cvP','The nightingale budget was four million.');
select t.mk_src('s_aShort','aShort','cX2',false);
select t.mk_ans('aSix','cvP','Note: project nightingale budget approved at four, as I said.');
select t.mk_src('s_aSix','aSix','cX2',false);
select t.mk_ans('aSeven','cvP','Note: project nightingale budget approved at four million, as I said.');
select t.mk_src('s_aSeven','aSeven','cX2',false);
select t.mk_ans('aCommon','cvP','Once upon a time in a land far away, as the saying goes, accountants reconcile.');
select t.mk_src('s_aCommon','aCommon','cX3',false);
select t.mk_ans('aStop','cvP','of the and in to it is a an the, plainly');
select t.mk_src('s_aStop','aStop','cX4',false);
select t.mk_ans('aCutClean','cvP','Quarterly reconciliation is required. In summary, keep your ledgers tidy.');
select t.mk_src('s_aCutClean','aCutClean','cX1',true);
select t.mk_seg('g_aCutClean','aCutClean','Quarterly reconciliation is required.',array['s_aCutClean']);
select t.mk_ans('aCutLeak','cvP','Quarterly reconciliation is required. Remember: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aCutLeak','aCutLeak','cX1',true);
select t.mk_seg('g_aCutLeak','aCutLeak','Quarterly reconciliation is required.',array['s_aCutLeak']);
select t.mk_ans('aMulti','cvP','Quarterly reconciliation is required. Dolphins prefer calm brackish estuaries during spring migration. Also the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aMultiX','aMulti','cX1',true); select t.mk_src('s_aMultiY','aMulti','cY2',true);
select t.mk_seg('g_aMultiX','aMulti','Quarterly reconciliation is required.',array['s_aMultiX']);
select t.mk_seg('g_aMultiY','aMulti','Dolphins prefer calm brackish estuaries during spring migration.',array['s_aMultiY']);
select t.mk_ans('U','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.');
select t.mk_src('s_U','U','cX1',true);
select t.mk_seg('g_U','U','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.',array['s_U']);
select t.mk_ans('D1','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle. Meanwhile the gnomes of accounting audit every folder thoroughly.');
select t.mk_ctx('D1',array['U_q','U']);
select t.mk_ans('D2','cvP','As noted, the gnomes of accounting audit every folder thoroughly every single day.');
select t.mk_ctx('D2',array['D1_q','D1']);
select t.mk_ans('D3','cvP','Thanks. Anything else about spreadsheets?');
select t.mk_ctx('D3',array['D2_q','D2']);
select t.mk_ans('D5','cvP','Folders get rotated seventeen times by auditors every fiscal period.');
select t.mk_ctx('D5',array['U_q','U']);
select t.mk_ans('aKeep','cvP','An unrelated answer about dolphins.');
select t.mk_src('s_aKeep','aKeep','cY2',true);
select t.mk_ans('D4','cvP','Follow-up on the unrelated answer.');
select t.mk_ctx('D4',array['aKeep_q','aKeep']);
select t.mk_ans('aInflight','cvP','','processing');
select t.mk_src('s_aInflight','aInflight','cX1',false);
select t.mk_ans('aPrev','cvP','[Answer removed because it may contain information derived from a deleted source.]');
select t.mk_src('s_aPrev','aPrev','cX1',false);
update public.messages set fully_redacted = true where id = t.id('aPrev');

select t.chk('fixture: aMulti has 2 segments and 2 attributions','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
insert into t.kv select 'job', public.begin_forget(t.id('X'), t.id('A'))::text;
select t.chk('12 retrieved tasks (already-redacted answer skipped)','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'12');
select t.task_is('aPrev has no task','aPrev','NO TASK');
select t.task_is('provisional: aCopy review','aCopy','review_only:pending');
select t.task_is('provisional: aCutClean cut','aCutClean','redact_cited_segments:pending');
select t.chk('nothing evaluated yet','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and evaluated_at is not null$q$,'0');
select t.fails('redaction refused before evaluation (cut task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), 'x')$q$);
select t.fails('redaction refused before evaluation (whole task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'x')$q$);
select t.chk('originals intact before evaluation','postgres',null,$q$select count(*)::text from public.messages where content ilike '%zanzibar protocol requires quarterly%'$q$,'3');

-- a new answer generated mid-Forget must not use a pending-redaction answer as context
select t.mk_ans('aLate','cvP','a late answer','processing');
select t.fails('mid-Forget: pending answer rejected as context','service_role',null,$q$select public.record_message_context('{aLate}', array['{U}']::uuid[])$q$);
select t.chk('mid-Forget: select_history skips pending-redaction exchange','service_role',null,$q$select count(*)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'0');

-- ===================== PART 3: evaluation outcomes =====================
insert into t.kv select 'eval1', public.evaluate_forget(t.id('X'), t.id('A'))::text;
select t.chk('first pass: 15 evaluated, 1 deferred (in flight)','postgres',null,$q$select (v::jsonb->>'evaluated')||'/'||(v::jsonb->>'deferred') from t.kv where k='eval1'$q$,'15/1');
select t.task_is('verbatim copy (uncited) -> whole answer','aCopy','redact_whole_message:pending');
select t.task_is('7-word verbatim run -> whole answer','aSeven','redact_whole_message:pending');
select t.task_is('MISS (documented): paraphrase kept for review','aPara','review_only:awaiting_review');
select t.task_is('MISS (documented): short fact kept for review','aShort','review_only:awaiting_review');
select t.task_is('below threshold (6-word run only): kept for review','aSix','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: phrase also in another doc','aCommon','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: filler-only run','aStop','review_only:awaiting_review');
select t.task_is('cited cut, clean remainder -> cut only','aCutClean','redact_cited_segments:pending');
select t.task_is('cited cut, copied remainder -> escalated to whole','aCutLeak','redact_whole_message:pending');
select t.task_is('multi-document answer with copied tail -> whole','aMulti','redact_whole_message:pending');
select t.task_is('upstream U cut only','U','redact_cited_segments:pending');
select t.task_is('follow-up copying U (text NOT in the document) -> whole','D1','redact_whole_message:pending');
select t.task_is('2nd-step follow-up copying D1 -> whole','D2','redact_whole_message:pending');
select t.task_is('3rd-step benign follow-up -> flagged','D3','review_only:awaiting_review');
select t.task_is('paraphrasing follow-up of U -> flagged','D5','review_only:awaiting_review');
select t.task_is('answer with untainted context -> no task','D4','NO TASK');
select t.task_is('in-flight answer deferred, still unevaluated','aInflight','review_only:pending');
select t.chk('chain depths 0,0,..,1,2,3','postgres',null,$q$select string_agg(distinct depth::text, ',' order by depth::text) from public.redaction_tasks where document_id='{X}'$q$,'0,1,2,3');
select t.chk('overlap counts recorded, no text columns on tasks','postgres',null,$q$select ((select overlap_hits from public.redaction_tasks where message_id='{aCopy}') >= 2)::text||':'||(select count(*) from information_schema.columns where table_name='redaction_tasks' and column_name in ('content','text','excerpt','snippet'))$q$,'true:0');
select t.chk('unexpected overlap counts: aSix=1','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSix}'$q$,'1');
select t.chk('aSeven=2','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSeven}'$q$,'2');
select t.chk('aCommon=0 (shared with Y)','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aCommon}'$q$,'0');
-- retries / interruption
insert into t.kv select 'snap1', t.snap('X');
select t.chk('evaluate again changes nothing','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.chk('begin_forget again: same job','postgres',null,$q$select (public.begin_forget('{X}', '{A}')::text = (select v from t.kv where k='job'))::text$q$,'true');
select t.chk('task table identical after retries','postgres',null,$q$select (t.snap('X') = (select v from t.kv where k='snap1'))::text$q$,'true');
select t.fails('redaction still refused: in-flight answer not compared yet','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.fails('finish refused: unevaluated + pending tasks','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.works('in-flight answer completes (copies the document)','postgres',null,$q$update public.messages set content='Here you go: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.', status='completed' where id='{aInflight}'$q$);
select t.chk('second pass evaluates exactly the deferred answer','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'1');
select t.task_is('in-flight answer now whole','aInflight','redact_whole_message:pending');
select t.chk('16 tasks total','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'16');
select t.chk('A review list = 7 flagged answers (browser view)','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'7');
select t.chk('B review list empty','authenticated','B',$q$select count(*)::text from public.redaction_tasks$q$,'0');

-- ===================== PART 4: redaction, interrupted midway =====================
select t.chk('regression: aMulti has 2 segments + 2 attributions before redaction','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
select t.works('redact aCopy','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('cut U','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), '[removed]')$q$);
select t.works('redact aMulti','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aMulti}'), '{A}', md5((select content from public.messages where id='{aMulti}')), 'IGNORED TEXT')$q$);
select t.chk('whole redaction ignores supplied text (fixed placeholder)','postgres',null,$q$select content from public.messages where id='{aMulti}'$q$,'[Answer removed because it may contain information derived from a deleted source.]');
select t.chk('REGRESSION aMulti: ALL segments gone (both documents)','postgres',null,$q$select count(*)::text from public.message_segments where message_id='{aMulti}'$q$,'0');
select t.chk('REGRESSION aMulti: ALL segment attribution gone (both documents)','postgres',null,$q$select count(*)::text from public.segment_sources where message_id='{aMulti}'$q$,'0');
select t.chk('aMulti: retrieval lineage kept but cited reset','postgres',null,$q$select count(*)||':'||count(*) filter (where cited)||':'||count(distinct document_id) from public.message_sources where message_id='{aMulti}'$q$,'2:0:2');
select t.chk('aMulti marked fully redacted','postgres',null,$q$select fully_redacted::text from public.messages where id='{aMulti}'$q$,'true');
-- crash here: finish must refuse, evaluation must be a no-op, then resume
select t.fails('finish refused mid-way (pending tasks)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('resume: evaluate no-op','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.works('repeat a finished redaction = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('repeat a finished cut = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'DIFFERENT')$q$);
select t.chk('first cut text kept','postgres',null,$q$select content from public.messages where id='{U}'$q$,'[removed]');
select t.works('redact aSeven','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aSeven}'), '{A}')$q$);
select t.works('redact aCutLeak','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutLeak}'), '{A}')$q$);
select t.works('redact aInflight','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aInflight}'), '{A}')$q$);
select t.works('redact D1','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D1}'), '{A}')$q$);
select t.works('redact D2','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D2}'), '{A}')$q$);
select t.fails('cut task needs text','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}')$q$);
select t.works('cut aCutClean (with remap list)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), '[removed] In summary, keep your ledgers tidy.','[]'::jsonb)$q$);
select t.chk('aCutClean segments for X gone, content cut','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aCutClean}')||':'||(select left(content,9) from public.messages where id='{aCutClean}')$q$,'0:[removed]');
select t.fails('system cannot complete a review task','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aPara}'), '{A}')$q$);
select t.chk('pending redactions all done','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and status='pending'$q$,'0');
select t.chk('select_history includes redacted exchange again once done','service_role',null,$q$select (count(*) > 0)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'true');

-- ===================== PART 5: review list actions =====================
insert into t.ids select 'tk_aShort', id from public.redaction_tasks where message_id = t.id('aShort');
insert into t.ids select 'tk_aPara', id from public.redaction_tasks where message_id = t.id('aPara');
insert into t.ids select 'tk_D3', id from public.redaction_tasks where message_id = t.id('D3');
insert into t.ids select 'tk_aCopy', id from public.redaction_tasks where message_id = t.id('aCopy');
select t.fails('B cannot remove A answer','authenticated','B',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('B cannot keep A answer','authenticated','B',$q$select public.review_keep_answer('{tk_aShort}')$q$);
select t.fails('anon cannot call review actions','anon',null,$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('cannot use review action on a finished system task','authenticated','A',$q$select public.review_remove_answer('{tk_aCopy}')$q$);
select t.fails('unknown task id','authenticated','A',$q$select public.review_remove_answer('{nonexistent}')$q$);
select t.works('A one-tap removes aShort','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.works('second tap is a no-op','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.chk('aShort replaced + flagged fully redacted','postgres',null,$q$select (content like '[Answer removed%')||':'||fully_redacted||':'||(select count(*) from public.message_segments where message_id='{aShort}') from public.messages where id='{aShort}'$q$,'true:true:0');
select t.works('A keeps aPara','authenticated','A',$q$select public.review_keep_answer('{tk_aPara}')$q$);
select t.fails('cannot remove after keeping','authenticated','A',$q$select public.review_remove_answer('{tk_aPara}')$q$);
select t.chk('kept answer text untouched','postgres',null,$q$select (content like 'Your notes say%')::text from public.messages where id='{aPara}'$q$,'true');
select t.chk('A review list now 5','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');

-- ===================== PART 6: no document-derived text remains =====================
select t.chk('no SYSTEM-handled answer still contains the document sentence','postgres',null,$q$select count(*)::text from public.messages m where m.content ilike '%zanzibar protocol requires quarterly%'$q$,'0');
select t.chk('no answer contains the elaboration that only appeared in redacted answers','postgres',null,$q$select count(*)::text from public.messages where content ilike '%seventeen step blue folder%' or content ilike '%gnomes of accounting%'$q$,'0');
select t.chk('every remaining verbatim overlap sits in the review list (none elsewhere)','postgres',null,$q$select count(*)::text from public.messages m where public.overlap_hits(m.content,'{X}','{A}','{}',6) >= 1 and not exists (select 1 from public.redaction_tasks r where r.message_id=m.id and r.status in ('awaiting_review','dismissed'))$q$,'0');
select t.chk('active lineage: nothing left pointing at X for system-redacted answers','postgres',null,$q$select count(*)::text from public.segment_sources where document_id='{X}' and message_id in (select message_id from public.redaction_tasks where status='done')$q$,'0');
select t.purge('X');
select t.works('finish_forget (review items do not block it)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('X, chunks and lineage gone','postgres',null,$q$select ((select count(*) from public.documents where id='{X}')+(select count(*) from public.chunks where document_id='{X}')+(select count(*) from public.message_sources where document_id='{X}')+(select count(*) from public.segment_sources where document_id='{X}'))::text$q$,'0');
select t.chk('Y and its chunk intact','postgres',null,$q$select (select count(*) from public.documents where id='{Y}')||':'||(select count(*) from public.chunks where document_id='{Y}')$q$,'1:2');
select t.chk('aMulti Y-lineage row survives','postgres',null,$q$select count(*)::text from public.message_sources where message_id='{aMulti}' and document_id='{Y}'$q$,'1');
select t.chk('aKeep (only Y) untouched','postgres',null,$q$select content from public.messages where id='{aKeep}'$q$,'An unrelated answer about dolphins.');
select t.chk('A review list still 5 after the document is gone','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');
select t.works('A removes flagged follow-up D3 AFTER the document is gone','authenticated','A',$q$select public.review_remove_answer('{tk_D3}')$q$);
select t.chk('review list 4','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'4');
select t.chk('finish_forget twice no-op','postgres',null,$q$select public.finish_forget('{X}', '{A}')::text$q$,'');

-- ===================== PART 7: aggregate report =====================
select t.chk('report row','service_role',null,$q$select answers_affected||'|'||cut_cited_segments||'|'||redacted_whole_retrieved||'|'||redacted_whole_derived||'|'||flagged_total||'|'||flagged_open_retrieved||'|'||flagged_open_derived||'|'||review_removed||'|'||review_kept||'|'||not_yet_evaluated from public.forget_report where document_id='{X}'$q$,'16|2|5|2|7|3|1|2|1|0');
select t.chk('report has no text columns','postgres',null,$q$select count(*)::text from information_schema.columns where table_name='forget_report' and data_type in ('text','character varying','jsonb')$q$,'0');
select t.fails('browser cannot read the report','authenticated','A',$q$select * from public.forget_report$q$);
select t.fails('anon cannot read the report','anon',null,$q$select * from public.forget_report$q$);

-- ===== summary.sql =====
\echo ===== SUMMARY =====
select count(*) filter (where pass) as passed, count(*) filter (where not pass) as failed, count(*) as total from t.results;
\echo ===== FAILURES =====
select n,label,detail from t.results where not pass order by n;

) then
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
end $;

-- One-tap review actions, callable by the signed-in owner (checked against the JWT inside).
create function public.review_remove_answer(p_task uuid) returns void
language plpgsql security definer set search_path = '' as $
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
end $;

create function public.review_keep_answer(p_task uuid) returns void
language plpgsql security definer set search_path = '' as $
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
end $;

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
language plpgsql security definer set search_path = '' as $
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
end $;

create function public.finish_forget(p_document_id uuid, p_owner uuid)
returns void language plpgsql security definer set search_path = '' as $
declare d public.documents;
begin
  if p_owner is null then raise exception 'owner id required' using errcode = '22023'; end if;
  select * into d from public.documents where id = p_document_id and owner_id = p_owner for update;
  if not found then return; end if;                       -- already finished: safe to repeat
  if d.deleted_at is null then raise exception 'document is not tombstoned' using errcode = '55000'; end if;
  if exists (select 1 from public.redaction_tasks where document_id = d.id and status = 'pending') then
    raise exception 'redaction tasks still pending' using errcode = '55000';
  end if;
  if not exists (select 1 from public.processing_jobs j
                  where j.job_type = 'forget' and j.target_id = d.id and j.owner_id = d.owner_id and j.storage_purged_at is not null) then
    raise exception 'Storage deletion has not been recorded for this document (mark_storage_purged)' using errcode = '55000';
  end if;
  delete from public.segment_sources where document_id = d.id;
  delete from public.message_sources where document_id = d.id;
  delete from public.documents where id = d.id;           -- cascades chunks, vectors, contents, links
end; $;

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
do $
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
end $;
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
language plpgsql stable security invoker set search_path = public as $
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
end; $;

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
  public.finish_forget(uuid, uuid)
  to service_role;
-- the one-tap review actions and search are the only functions the browser may call (owner-checked inside / RLS applies)
grant execute on function public.review_remove_answer(uuid), public.review_keep_answer(uuid),
                          public.search_chunks_keyword(text, text, uuid, int) to authenticated;

-- =====================================================================
-- STORAGE: private bucket, verified (not assumed), one folder per user
-- =====================================================================
do $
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
end $;

-- Browser can read its own files and upload new ones at a well-formed path. No update/delete from the browser:
-- overwriting or removing files is a backend job (Forget must use the Storage API).
-- Files are readable/uploadable only while their document is live: once Forget tombstones a document, the browser can
-- neither read its file nor re-upload one to the same key (an upload in flight when Forget starts would otherwise leave
-- an orphan file after the document row is gone).
create policy vault_select_own on storage.objects for select to authenticated
  using (bucket_id = 'vault' and (storage.foldername(name))[1] = (select auth.uid())::text
    and exists (select 1 from public.documents d where d.owner_id = (select auth.uid()) and d.deleted_at is null
                and d.id::text = substring(name from '/(?:original|extracted)/([0-9a-f-]{36})\.[a-z0-9]{1,8}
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
-- LEGACY SHORTCUT for the pre-existing suites only: marks the Storage step as done without a lease. The new repair suite
-- uses the real mark_storage_purged() with a claimed job instead.
create function t.purge(doc text) returns void language sql as $$ update public.processing_jobs set storage_purged_at = now() where target_id = t.id(doc) and job_type = 'forget' $$;

-- ===== test_policy.sql =====
\set ON_ERROR_STOP off
-- =====================================================================
-- Tiered Forget policy + message_context + history: regression and adversarial tests
-- (run on a fresh DB after 001 + 002 + helpers.sql)
-- =====================================================================
insert into auth.users(id,email) select t.id(n), n||'@x' from unnest(array['A','B']) n;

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

-- ===================== PART 1: history + message_context =====================
select t.works('A conversation for history','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvH}','hist')$q$);
select t.mk_ans('h1','cvH','answer one');
select t.mk_ans('h2','cvH','answer two');
select t.mk_ans('h3','cvH','answer three');
select t.mk_ans('h4','cvH','answer four');
select t.mk_ans('hFail','cvH','broken answer','failed');                    -- reply did not complete: not a complete exchange
insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status,created_at)
  values (t.id('hOrphan'), t.id('A'), t.id('cvH'), null, 'assistant', 'orphan reply', 'completed', clock_timestamp()); -- parent deleted: not an exchange
select t.works('new question Q','authenticated','A',$q$insert into public.messages(id,conversation_id,role,content,retrieval_scope) values ('{hQ}','{cvH}','user','next question','vault')$q$);
select t.chk('default history = last 2 complete exchanges (h3,h4), in order','service_role',null,
  $q$select string_agg(left(content,12), ' | ' order by "position") from public.select_history('{hQ}') h join public.messages m on m.id = h.message_id$q$,
  'question for | answer three | question for | answer four');
select t.chk('history rows = 4 with positions 1..4','service_role',null,$q$select count(*)||':'||min("position")||'-'||max("position") from public.select_history('{hQ}')$q$,'4:1-4');
select t.chk('explicit limit 3','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 3)$q$,'6');
select t.chk('limit 0 returns nothing','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 0)$q$,'0');
select t.chk('failed/orphan exchanges never appear','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 10) where message_id in ('{hFail}','{hFail_q}','{hOrphan}')$q$,'0');
select t.works('A raises the limit to 3 (configurable)','authenticated','A',$q$update public.conversations set history_exchanges = 3 where id='{cvH}'$q$);
select t.chk('default now follows the conversation setting','service_role',null,$q$select count(*)::text from public.select_history('{hQ}')$q$,'6');
select t.fails('limit above 10 rejected','authenticated','A',$q$update public.conversations set history_exchanges = 11 where id='{cvH}'$q$);
select t.fails('negative limit rejected','authenticated','A',$q$update public.conversations set history_exchanges = -1 where id='{cvH}'$q$);
select t.works('B cannot change A history limit (silent no-op)','authenticated','B',$q$update public.conversations set history_exchanges = 0 where id='{cvH}'$q$);
select t.chk('A limit unchanged','service_role',null,$q$select history_exchanges::text from public.conversations where id='{cvH}'$q$,'3');
-- independence from retrieval scope and retrieved passages
select t.works('doc + passages for scope test','service_role',null,$q$select 1$q$);
select t.mk_doc('dH','A','e');
select t.mk_chunk('cH1','dH',0,'some retrieved passage');
select t.mk_src('sH1','h4','cH1',true);
select t.works('change Q scope to workspace-less value','service_role',null,$q$update public.messages set retrieval_scope='workspace' where id='{hQ}'$q$);
select t.chk('history unchanged by scope and retrieved passages','service_role',null,$q$select string_agg(message_id::text, ',' order by "position")  from public.select_history('{hQ}')$q$,
  (select string_agg(t.id(x)::text, ',' order by o) from unnest(array['h2_q','h2','h3_q','h3','h4_q','h4']) with ordinality u(x,o)));
-- message_context
select t.works('answer for Q (processing)','service_role',null,$q$insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status) values ('{hA}','{A}','{cvH}','{hQ}','assistant','','processing')$q$);
select t.works('record the prompt context','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 context rows, prompt order kept','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('recording the identical list again is a no-op','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('still 4 rows','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'4');
-- CHANGED ASSERTION (was: a different list was silently ignored). Now: while the answer is still processing a different list
-- REPLACES the old one atomically; positions restart at 0.
select t.works('different list while processing replaces it','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}']::uuid[])$q$);
select t.chk('replaced: 2 rows, positions 0,1','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'2:0,1');
select t.works('restore the original 4-entry list','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 rows again, positions 0..3','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('B conversation + answer','service_role',null,$q$with c as (insert into public.conversations(id,owner_id) values ('{cvHB}','{B}') returning 1) select 1$q$);
select t.mk_ans('bAns','cvHB','b answer');
select t.fails('context from another conversation','service_role',null,$q$select public.record_message_context('{hA}', array['{bAns}']::uuid[])$q$);
select t.fails('context row with mismatched owner','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{h1}','{cvH}','{B}',9)$q$);
select t.fails('context recorded for a USER message','service_role',null,$q$select public.record_message_context('{hQ}', array['{h1}']::uuid[])$q$);
select t.fails('context newer than the answer','service_role',null,$q$select public.record_message_context('{h1}', array['{h4}']::uuid[])$q$);
select t.fails('message cannot be its own context','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{hA}','{cvH}','{A}',8)$q$);
select t.fails('browser cannot read message_context','authenticated','A',$q$select count(*) from public.message_context$q$);
select t.fails('browser cannot write message_context','authenticated','A',$q$insert into public.message_context(message_id,context_message_id,conversation_id,position) values ('{hA}','{h1}','{cvH}',7)$q$);
select t.fails('browser cannot call record_message_context','authenticated','A',$q$select public.record_message_context('{hA}', array['{h1}']::uuid[])$q$);
select t.fails('browser cannot call select_history','authenticated','A',$q$select * from public.select_history('{hQ}')$q$);
select t.works('deleting a context message removes only its row','service_role',null,$q$delete from public.messages where id='{h3}'$q$);
select t.chk('3 context rows remain','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'3');
select t.works('deleting the answer removes its context','service_role',null,$q$delete from public.messages where id='{hA}'$q$);
select t.chk('no context rows left','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'0');
select t.fails('overlap_hits is internal (service role cannot call)','service_role',null,$q$select public.overlap_hits('x y z a b c d', '{dH}', '{A}')$q$);

-- ===================== PART 2: Forget fixture =====================
select t.works('A conversation cvP','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvP}','policy')$q$);
select t.mk_doc('X','A','1'); select t.mk_doc('Y','A','2');
select t.mk_chunk('cX1','X',0,'the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing');
select t.mk_chunk('cX2','X',1,'project nightingale budget approved at four million two hundred thousand pesos');
select t.mk_chunk('cX3','X',2,'once upon a time in a land far away the auditors gathered');
select t.mk_chunk('cX4','X',3,'of the and in to it is a an the');
select t.mk_chunk('cY1','Y',0,'once upon a time in a land far away there lived a dragon who loved spreadsheets');
select t.mk_chunk('cY2','Y',1,'yangtze river dolphins prefer calm brackish estuaries during spring migration');

select t.mk_ans('aCopy','cvP','According to your notes, the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing, so plan ahead.');
select t.mk_src('s_aCopy','aCopy','cX1',false);
select t.mk_ans('aPara','cvP','Your notes say that reconciling ledger entries every quarter is mandatory prior to a signature under the zanzibar procedure.');
select t.mk_src('s_aPara','aPara','cX1',false);
select t.mk_ans('aShort','cvP','The nightingale budget was four million.');
select t.mk_src('s_aShort','aShort','cX2',false);
select t.mk_ans('aSix','cvP','Note: project nightingale budget approved at four, as I said.');
select t.mk_src('s_aSix','aSix','cX2',false);
select t.mk_ans('aSeven','cvP','Note: project nightingale budget approved at four million, as I said.');
select t.mk_src('s_aSeven','aSeven','cX2',false);
select t.mk_ans('aCommon','cvP','Once upon a time in a land far away, as the saying goes, accountants reconcile.');
select t.mk_src('s_aCommon','aCommon','cX3',false);
select t.mk_ans('aStop','cvP','of the and in to it is a an the, plainly');
select t.mk_src('s_aStop','aStop','cX4',false);
select t.mk_ans('aCutClean','cvP','Quarterly reconciliation is required. In summary, keep your ledgers tidy.');
select t.mk_src('s_aCutClean','aCutClean','cX1',true);
select t.mk_seg('g_aCutClean','aCutClean','Quarterly reconciliation is required.',array['s_aCutClean']);
select t.mk_ans('aCutLeak','cvP','Quarterly reconciliation is required. Remember: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aCutLeak','aCutLeak','cX1',true);
select t.mk_seg('g_aCutLeak','aCutLeak','Quarterly reconciliation is required.',array['s_aCutLeak']);
select t.mk_ans('aMulti','cvP','Quarterly reconciliation is required. Dolphins prefer calm brackish estuaries during spring migration. Also the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aMultiX','aMulti','cX1',true); select t.mk_src('s_aMultiY','aMulti','cY2',true);
select t.mk_seg('g_aMultiX','aMulti','Quarterly reconciliation is required.',array['s_aMultiX']);
select t.mk_seg('g_aMultiY','aMulti','Dolphins prefer calm brackish estuaries during spring migration.',array['s_aMultiY']);
select t.mk_ans('U','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.');
select t.mk_src('s_U','U','cX1',true);
select t.mk_seg('g_U','U','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.',array['s_U']);
select t.mk_ans('D1','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle. Meanwhile the gnomes of accounting audit every folder thoroughly.');
select t.mk_ctx('D1',array['U_q','U']);
select t.mk_ans('D2','cvP','As noted, the gnomes of accounting audit every folder thoroughly every single day.');
select t.mk_ctx('D2',array['D1_q','D1']);
select t.mk_ans('D3','cvP','Thanks. Anything else about spreadsheets?');
select t.mk_ctx('D3',array['D2_q','D2']);
select t.mk_ans('D5','cvP','Folders get rotated seventeen times by auditors every fiscal period.');
select t.mk_ctx('D5',array['U_q','U']);
select t.mk_ans('aKeep','cvP','An unrelated answer about dolphins.');
select t.mk_src('s_aKeep','aKeep','cY2',true);
select t.mk_ans('D4','cvP','Follow-up on the unrelated answer.');
select t.mk_ctx('D4',array['aKeep_q','aKeep']);
select t.mk_ans('aInflight','cvP','','processing');
select t.mk_src('s_aInflight','aInflight','cX1',false);
select t.mk_ans('aPrev','cvP','[Answer removed because it may contain information derived from a deleted source.]');
select t.mk_src('s_aPrev','aPrev','cX1',false);
update public.messages set fully_redacted = true where id = t.id('aPrev');

select t.chk('fixture: aMulti has 2 segments and 2 attributions','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
insert into t.kv select 'job', public.begin_forget(t.id('X'), t.id('A'))::text;
select t.chk('12 retrieved tasks (already-redacted answer skipped)','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'12');
select t.task_is('aPrev has no task','aPrev','NO TASK');
select t.task_is('provisional: aCopy review','aCopy','review_only:pending');
select t.task_is('provisional: aCutClean cut','aCutClean','redact_cited_segments:pending');
select t.chk('nothing evaluated yet','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and evaluated_at is not null$q$,'0');
select t.fails('redaction refused before evaluation (cut task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), 'x')$q$);
select t.fails('redaction refused before evaluation (whole task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'x')$q$);
select t.chk('originals intact before evaluation','postgres',null,$q$select count(*)::text from public.messages where content ilike '%zanzibar protocol requires quarterly%'$q$,'3');

-- a new answer generated mid-Forget must not use a pending-redaction answer as context
select t.mk_ans('aLate','cvP','a late answer','processing');
select t.fails('mid-Forget: pending answer rejected as context','service_role',null,$q$select public.record_message_context('{aLate}', array['{U}']::uuid[])$q$);
select t.chk('mid-Forget: select_history skips pending-redaction exchange','service_role',null,$q$select count(*)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'0');

-- ===================== PART 3: evaluation outcomes =====================
insert into t.kv select 'eval1', public.evaluate_forget(t.id('X'), t.id('A'))::text;
select t.chk('first pass: 15 evaluated, 1 deferred (in flight)','postgres',null,$q$select (v::jsonb->>'evaluated')||'/'||(v::jsonb->>'deferred') from t.kv where k='eval1'$q$,'15/1');
select t.task_is('verbatim copy (uncited) -> whole answer','aCopy','redact_whole_message:pending');
select t.task_is('7-word verbatim run -> whole answer','aSeven','redact_whole_message:pending');
select t.task_is('MISS (documented): paraphrase kept for review','aPara','review_only:awaiting_review');
select t.task_is('MISS (documented): short fact kept for review','aShort','review_only:awaiting_review');
select t.task_is('below threshold (6-word run only): kept for review','aSix','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: phrase also in another doc','aCommon','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: filler-only run','aStop','review_only:awaiting_review');
select t.task_is('cited cut, clean remainder -> cut only','aCutClean','redact_cited_segments:pending');
select t.task_is('cited cut, copied remainder -> escalated to whole','aCutLeak','redact_whole_message:pending');
select t.task_is('multi-document answer with copied tail -> whole','aMulti','redact_whole_message:pending');
select t.task_is('upstream U cut only','U','redact_cited_segments:pending');
select t.task_is('follow-up copying U (text NOT in the document) -> whole','D1','redact_whole_message:pending');
select t.task_is('2nd-step follow-up copying D1 -> whole','D2','redact_whole_message:pending');
select t.task_is('3rd-step benign follow-up -> flagged','D3','review_only:awaiting_review');
select t.task_is('paraphrasing follow-up of U -> flagged','D5','review_only:awaiting_review');
select t.task_is('answer with untainted context -> no task','D4','NO TASK');
select t.task_is('in-flight answer deferred, still unevaluated','aInflight','review_only:pending');
select t.chk('chain depths 0,0,..,1,2,3','postgres',null,$q$select string_agg(distinct depth::text, ',' order by depth::text) from public.redaction_tasks where document_id='{X}'$q$,'0,1,2,3');
select t.chk('overlap counts recorded, no text columns on tasks','postgres',null,$q$select ((select overlap_hits from public.redaction_tasks where message_id='{aCopy}') >= 2)::text||':'||(select count(*) from information_schema.columns where table_name='redaction_tasks' and column_name in ('content','text','excerpt','snippet'))$q$,'true:0');
select t.chk('unexpected overlap counts: aSix=1','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSix}'$q$,'1');
select t.chk('aSeven=2','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSeven}'$q$,'2');
select t.chk('aCommon=0 (shared with Y)','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aCommon}'$q$,'0');
-- retries / interruption
insert into t.kv select 'snap1', t.snap('X');
select t.chk('evaluate again changes nothing','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.chk('begin_forget again: same job','postgres',null,$q$select (public.begin_forget('{X}', '{A}')::text = (select v from t.kv where k='job'))::text$q$,'true');
select t.chk('task table identical after retries','postgres',null,$q$select (t.snap('X') = (select v from t.kv where k='snap1'))::text$q$,'true');
select t.fails('redaction still refused: in-flight answer not compared yet','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.fails('finish refused: unevaluated + pending tasks','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.works('in-flight answer completes (copies the document)','postgres',null,$q$update public.messages set content='Here you go: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.', status='completed' where id='{aInflight}'$q$);
select t.chk('second pass evaluates exactly the deferred answer','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'1');
select t.task_is('in-flight answer now whole','aInflight','redact_whole_message:pending');
select t.chk('16 tasks total','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'16');
select t.chk('A review list = 7 flagged answers (browser view)','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'7');
select t.chk('B review list empty','authenticated','B',$q$select count(*)::text from public.redaction_tasks$q$,'0');

-- ===================== PART 4: redaction, interrupted midway =====================
select t.chk('regression: aMulti has 2 segments + 2 attributions before redaction','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
select t.works('redact aCopy','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('cut U','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), '[removed]')$q$);
select t.works('redact aMulti','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aMulti}'), '{A}', md5((select content from public.messages where id='{aMulti}')), 'IGNORED TEXT')$q$);
select t.chk('whole redaction ignores supplied text (fixed placeholder)','postgres',null,$q$select content from public.messages where id='{aMulti}'$q$,'[Answer removed because it may contain information derived from a deleted source.]');
select t.chk('REGRESSION aMulti: ALL segments gone (both documents)','postgres',null,$q$select count(*)::text from public.message_segments where message_id='{aMulti}'$q$,'0');
select t.chk('REGRESSION aMulti: ALL segment attribution gone (both documents)','postgres',null,$q$select count(*)::text from public.segment_sources where message_id='{aMulti}'$q$,'0');
select t.chk('aMulti: retrieval lineage kept but cited reset','postgres',null,$q$select count(*)||':'||count(*) filter (where cited)||':'||count(distinct document_id) from public.message_sources where message_id='{aMulti}'$q$,'2:0:2');
select t.chk('aMulti marked fully redacted','postgres',null,$q$select fully_redacted::text from public.messages where id='{aMulti}'$q$,'true');
-- crash here: finish must refuse, evaluation must be a no-op, then resume
select t.fails('finish refused mid-way (pending tasks)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('resume: evaluate no-op','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.works('repeat a finished redaction = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('repeat a finished cut = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'DIFFERENT')$q$);
select t.chk('first cut text kept','postgres',null,$q$select content from public.messages where id='{U}'$q$,'[removed]');
select t.works('redact aSeven','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aSeven}'), '{A}')$q$);
select t.works('redact aCutLeak','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutLeak}'), '{A}')$q$);
select t.works('redact aInflight','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aInflight}'), '{A}')$q$);
select t.works('redact D1','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D1}'), '{A}')$q$);
select t.works('redact D2','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D2}'), '{A}')$q$);
select t.fails('cut task needs text','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}')$q$);
select t.works('cut aCutClean (with remap list)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), '[removed] In summary, keep your ledgers tidy.','[]'::jsonb)$q$);
select t.chk('aCutClean segments for X gone, content cut','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aCutClean}')||':'||(select left(content,9) from public.messages where id='{aCutClean}')$q$,'0:[removed]');
select t.fails('system cannot complete a review task','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aPara}'), '{A}')$q$);
select t.chk('pending redactions all done','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and status='pending'$q$,'0');
select t.chk('select_history includes redacted exchange again once done','service_role',null,$q$select (count(*) > 0)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'true');

-- ===================== PART 5: review list actions =====================
insert into t.ids select 'tk_aShort', id from public.redaction_tasks where message_id = t.id('aShort');
insert into t.ids select 'tk_aPara', id from public.redaction_tasks where message_id = t.id('aPara');
insert into t.ids select 'tk_D3', id from public.redaction_tasks where message_id = t.id('D3');
insert into t.ids select 'tk_aCopy', id from public.redaction_tasks where message_id = t.id('aCopy');
select t.fails('B cannot remove A answer','authenticated','B',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('B cannot keep A answer','authenticated','B',$q$select public.review_keep_answer('{tk_aShort}')$q$);
select t.fails('anon cannot call review actions','anon',null,$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('cannot use review action on a finished system task','authenticated','A',$q$select public.review_remove_answer('{tk_aCopy}')$q$);
select t.fails('unknown task id','authenticated','A',$q$select public.review_remove_answer('{nonexistent}')$q$);
select t.works('A one-tap removes aShort','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.works('second tap is a no-op','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.chk('aShort replaced + flagged fully redacted','postgres',null,$q$select (content like '[Answer removed%')||':'||fully_redacted||':'||(select count(*) from public.message_segments where message_id='{aShort}') from public.messages where id='{aShort}'$q$,'true:true:0');
select t.works('A keeps aPara','authenticated','A',$q$select public.review_keep_answer('{tk_aPara}')$q$);
select t.fails('cannot remove after keeping','authenticated','A',$q$select public.review_remove_answer('{tk_aPara}')$q$);
select t.chk('kept answer text untouched','postgres',null,$q$select (content like 'Your notes say%')::text from public.messages where id='{aPara}'$q$,'true');
select t.chk('A review list now 5','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');

-- ===================== PART 6: no document-derived text remains =====================
select t.chk('no SYSTEM-handled answer still contains the document sentence','postgres',null,$q$select count(*)::text from public.messages m where m.content ilike '%zanzibar protocol requires quarterly%'$q$,'0');
select t.chk('no answer contains the elaboration that only appeared in redacted answers','postgres',null,$q$select count(*)::text from public.messages where content ilike '%seventeen step blue folder%' or content ilike '%gnomes of accounting%'$q$,'0');
select t.chk('every remaining verbatim overlap sits in the review list (none elsewhere)','postgres',null,$q$select count(*)::text from public.messages m where public.overlap_hits(m.content,'{X}','{A}','{}',6) >= 1 and not exists (select 1 from public.redaction_tasks r where r.message_id=m.id and r.status in ('awaiting_review','dismissed'))$q$,'0');
select t.chk('active lineage: nothing left pointing at X for system-redacted answers','postgres',null,$q$select count(*)::text from public.segment_sources where document_id='{X}' and message_id in (select message_id from public.redaction_tasks where status='done')$q$,'0');
select t.purge('X');
select t.works('finish_forget (review items do not block it)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('X, chunks and lineage gone','postgres',null,$q$select ((select count(*) from public.documents where id='{X}')+(select count(*) from public.chunks where document_id='{X}')+(select count(*) from public.message_sources where document_id='{X}')+(select count(*) from public.segment_sources where document_id='{X}'))::text$q$,'0');
select t.chk('Y and its chunk intact','postgres',null,$q$select (select count(*) from public.documents where id='{Y}')||':'||(select count(*) from public.chunks where document_id='{Y}')$q$,'1:2');
select t.chk('aMulti Y-lineage row survives','postgres',null,$q$select count(*)::text from public.message_sources where message_id='{aMulti}' and document_id='{Y}'$q$,'1');
select t.chk('aKeep (only Y) untouched','postgres',null,$q$select content from public.messages where id='{aKeep}'$q$,'An unrelated answer about dolphins.');
select t.chk('A review list still 5 after the document is gone','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');
select t.works('A removes flagged follow-up D3 AFTER the document is gone','authenticated','A',$q$select public.review_remove_answer('{tk_D3}')$q$);
select t.chk('review list 4','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'4');
select t.chk('finish_forget twice no-op','postgres',null,$q$select public.finish_forget('{X}', '{A}')::text$q$,'');

-- ===================== PART 7: aggregate report =====================
select t.chk('report row','service_role',null,$q$select answers_affected||'|'||cut_cited_segments||'|'||redacted_whole_retrieved||'|'||redacted_whole_derived||'|'||flagged_total||'|'||flagged_open_retrieved||'|'||flagged_open_derived||'|'||review_removed||'|'||review_kept||'|'||not_yet_evaluated from public.forget_report where document_id='{X}'$q$,'16|2|5|2|7|3|1|2|1|0');
select t.chk('report has no text columns','postgres',null,$q$select count(*)::text from information_schema.columns where table_name='forget_report' and data_type in ('text','character varying','jsonb')$q$,'0');
select t.fails('browser cannot read the report','authenticated','A',$q$select * from public.forget_report$q$);
select t.fails('anon cannot read the report','anon',null,$q$select * from public.forget_report$q$);

-- ===== summary.sql =====
\echo ===== SUMMARY =====
select count(*) filter (where pass) as passed, count(*) filter (where not pass) as failed, count(*) as total from t.results;
\echo ===== FAILURES =====
select n,label,detail from t.results where not pass order by n;

)));
create policy vault_insert_own on storage.objects for insert to authenticated
  with check (bucket_id = 'vault'
    and name ~ ('^' || (select auth.uid())::text || '/(original|extracted)/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.[a-z0-9]{1,8}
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
-- LEGACY SHORTCUT for the pre-existing suites only: marks the Storage step as done without a lease. The new repair suite
-- uses the real mark_storage_purged() with a claimed job instead.
create function t.purge(doc text) returns void language sql as $$ update public.processing_jobs set storage_purged_at = now() where target_id = t.id(doc) and job_type = 'forget' $$;

-- ===== test_policy.sql =====
\set ON_ERROR_STOP off
-- =====================================================================
-- Tiered Forget policy + message_context + history: regression and adversarial tests
-- (run on a fresh DB after 001 + 002 + helpers.sql)
-- =====================================================================
insert into auth.users(id,email) select t.id(n), n||'@x' from unnest(array['A','B']) n;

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

-- ===================== PART 1: history + message_context =====================
select t.works('A conversation for history','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvH}','hist')$q$);
select t.mk_ans('h1','cvH','answer one');
select t.mk_ans('h2','cvH','answer two');
select t.mk_ans('h3','cvH','answer three');
select t.mk_ans('h4','cvH','answer four');
select t.mk_ans('hFail','cvH','broken answer','failed');                    -- reply did not complete: not a complete exchange
insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status,created_at)
  values (t.id('hOrphan'), t.id('A'), t.id('cvH'), null, 'assistant', 'orphan reply', 'completed', clock_timestamp()); -- parent deleted: not an exchange
select t.works('new question Q','authenticated','A',$q$insert into public.messages(id,conversation_id,role,content,retrieval_scope) values ('{hQ}','{cvH}','user','next question','vault')$q$);
select t.chk('default history = last 2 complete exchanges (h3,h4), in order','service_role',null,
  $q$select string_agg(left(content,12), ' | ' order by "position") from public.select_history('{hQ}') h join public.messages m on m.id = h.message_id$q$,
  'question for | answer three | question for | answer four');
select t.chk('history rows = 4 with positions 1..4','service_role',null,$q$select count(*)||':'||min("position")||'-'||max("position") from public.select_history('{hQ}')$q$,'4:1-4');
select t.chk('explicit limit 3','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 3)$q$,'6');
select t.chk('limit 0 returns nothing','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 0)$q$,'0');
select t.chk('failed/orphan exchanges never appear','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 10) where message_id in ('{hFail}','{hFail_q}','{hOrphan}')$q$,'0');
select t.works('A raises the limit to 3 (configurable)','authenticated','A',$q$update public.conversations set history_exchanges = 3 where id='{cvH}'$q$);
select t.chk('default now follows the conversation setting','service_role',null,$q$select count(*)::text from public.select_history('{hQ}')$q$,'6');
select t.fails('limit above 10 rejected','authenticated','A',$q$update public.conversations set history_exchanges = 11 where id='{cvH}'$q$);
select t.fails('negative limit rejected','authenticated','A',$q$update public.conversations set history_exchanges = -1 where id='{cvH}'$q$);
select t.works('B cannot change A history limit (silent no-op)','authenticated','B',$q$update public.conversations set history_exchanges = 0 where id='{cvH}'$q$);
select t.chk('A limit unchanged','service_role',null,$q$select history_exchanges::text from public.conversations where id='{cvH}'$q$,'3');
-- independence from retrieval scope and retrieved passages
select t.works('doc + passages for scope test','service_role',null,$q$select 1$q$);
select t.mk_doc('dH','A','e');
select t.mk_chunk('cH1','dH',0,'some retrieved passage');
select t.mk_src('sH1','h4','cH1',true);
select t.works('change Q scope to workspace-less value','service_role',null,$q$update public.messages set retrieval_scope='workspace' where id='{hQ}'$q$);
select t.chk('history unchanged by scope and retrieved passages','service_role',null,$q$select string_agg(message_id::text, ',' order by "position")  from public.select_history('{hQ}')$q$,
  (select string_agg(t.id(x)::text, ',' order by o) from unnest(array['h2_q','h2','h3_q','h3','h4_q','h4']) with ordinality u(x,o)));
-- message_context
select t.works('answer for Q (processing)','service_role',null,$q$insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status) values ('{hA}','{A}','{cvH}','{hQ}','assistant','','processing')$q$);
select t.works('record the prompt context','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 context rows, prompt order kept','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('recording the identical list again is a no-op','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('still 4 rows','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'4');
-- CHANGED ASSERTION (was: a different list was silently ignored). Now: while the answer is still processing a different list
-- REPLACES the old one atomically; positions restart at 0.
select t.works('different list while processing replaces it','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}']::uuid[])$q$);
select t.chk('replaced: 2 rows, positions 0,1','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'2:0,1');
select t.works('restore the original 4-entry list','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 rows again, positions 0..3','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('B conversation + answer','service_role',null,$q$with c as (insert into public.conversations(id,owner_id) values ('{cvHB}','{B}') returning 1) select 1$q$);
select t.mk_ans('bAns','cvHB','b answer');
select t.fails('context from another conversation','service_role',null,$q$select public.record_message_context('{hA}', array['{bAns}']::uuid[])$q$);
select t.fails('context row with mismatched owner','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{h1}','{cvH}','{B}',9)$q$);
select t.fails('context recorded for a USER message','service_role',null,$q$select public.record_message_context('{hQ}', array['{h1}']::uuid[])$q$);
select t.fails('context newer than the answer','service_role',null,$q$select public.record_message_context('{h1}', array['{h4}']::uuid[])$q$);
select t.fails('message cannot be its own context','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{hA}','{cvH}','{A}',8)$q$);
select t.fails('browser cannot read message_context','authenticated','A',$q$select count(*) from public.message_context$q$);
select t.fails('browser cannot write message_context','authenticated','A',$q$insert into public.message_context(message_id,context_message_id,conversation_id,position) values ('{hA}','{h1}','{cvH}',7)$q$);
select t.fails('browser cannot call record_message_context','authenticated','A',$q$select public.record_message_context('{hA}', array['{h1}']::uuid[])$q$);
select t.fails('browser cannot call select_history','authenticated','A',$q$select * from public.select_history('{hQ}')$q$);
select t.works('deleting a context message removes only its row','service_role',null,$q$delete from public.messages where id='{h3}'$q$);
select t.chk('3 context rows remain','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'3');
select t.works('deleting the answer removes its context','service_role',null,$q$delete from public.messages where id='{hA}'$q$);
select t.chk('no context rows left','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'0');
select t.fails('overlap_hits is internal (service role cannot call)','service_role',null,$q$select public.overlap_hits('x y z a b c d', '{dH}', '{A}')$q$);

-- ===================== PART 2: Forget fixture =====================
select t.works('A conversation cvP','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvP}','policy')$q$);
select t.mk_doc('X','A','1'); select t.mk_doc('Y','A','2');
select t.mk_chunk('cX1','X',0,'the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing');
select t.mk_chunk('cX2','X',1,'project nightingale budget approved at four million two hundred thousand pesos');
select t.mk_chunk('cX3','X',2,'once upon a time in a land far away the auditors gathered');
select t.mk_chunk('cX4','X',3,'of the and in to it is a an the');
select t.mk_chunk('cY1','Y',0,'once upon a time in a land far away there lived a dragon who loved spreadsheets');
select t.mk_chunk('cY2','Y',1,'yangtze river dolphins prefer calm brackish estuaries during spring migration');

select t.mk_ans('aCopy','cvP','According to your notes, the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing, so plan ahead.');
select t.mk_src('s_aCopy','aCopy','cX1',false);
select t.mk_ans('aPara','cvP','Your notes say that reconciling ledger entries every quarter is mandatory prior to a signature under the zanzibar procedure.');
select t.mk_src('s_aPara','aPara','cX1',false);
select t.mk_ans('aShort','cvP','The nightingale budget was four million.');
select t.mk_src('s_aShort','aShort','cX2',false);
select t.mk_ans('aSix','cvP','Note: project nightingale budget approved at four, as I said.');
select t.mk_src('s_aSix','aSix','cX2',false);
select t.mk_ans('aSeven','cvP','Note: project nightingale budget approved at four million, as I said.');
select t.mk_src('s_aSeven','aSeven','cX2',false);
select t.mk_ans('aCommon','cvP','Once upon a time in a land far away, as the saying goes, accountants reconcile.');
select t.mk_src('s_aCommon','aCommon','cX3',false);
select t.mk_ans('aStop','cvP','of the and in to it is a an the, plainly');
select t.mk_src('s_aStop','aStop','cX4',false);
select t.mk_ans('aCutClean','cvP','Quarterly reconciliation is required. In summary, keep your ledgers tidy.');
select t.mk_src('s_aCutClean','aCutClean','cX1',true);
select t.mk_seg('g_aCutClean','aCutClean','Quarterly reconciliation is required.',array['s_aCutClean']);
select t.mk_ans('aCutLeak','cvP','Quarterly reconciliation is required. Remember: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aCutLeak','aCutLeak','cX1',true);
select t.mk_seg('g_aCutLeak','aCutLeak','Quarterly reconciliation is required.',array['s_aCutLeak']);
select t.mk_ans('aMulti','cvP','Quarterly reconciliation is required. Dolphins prefer calm brackish estuaries during spring migration. Also the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aMultiX','aMulti','cX1',true); select t.mk_src('s_aMultiY','aMulti','cY2',true);
select t.mk_seg('g_aMultiX','aMulti','Quarterly reconciliation is required.',array['s_aMultiX']);
select t.mk_seg('g_aMultiY','aMulti','Dolphins prefer calm brackish estuaries during spring migration.',array['s_aMultiY']);
select t.mk_ans('U','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.');
select t.mk_src('s_U','U','cX1',true);
select t.mk_seg('g_U','U','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.',array['s_U']);
select t.mk_ans('D1','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle. Meanwhile the gnomes of accounting audit every folder thoroughly.');
select t.mk_ctx('D1',array['U_q','U']);
select t.mk_ans('D2','cvP','As noted, the gnomes of accounting audit every folder thoroughly every single day.');
select t.mk_ctx('D2',array['D1_q','D1']);
select t.mk_ans('D3','cvP','Thanks. Anything else about spreadsheets?');
select t.mk_ctx('D3',array['D2_q','D2']);
select t.mk_ans('D5','cvP','Folders get rotated seventeen times by auditors every fiscal period.');
select t.mk_ctx('D5',array['U_q','U']);
select t.mk_ans('aKeep','cvP','An unrelated answer about dolphins.');
select t.mk_src('s_aKeep','aKeep','cY2',true);
select t.mk_ans('D4','cvP','Follow-up on the unrelated answer.');
select t.mk_ctx('D4',array['aKeep_q','aKeep']);
select t.mk_ans('aInflight','cvP','','processing');
select t.mk_src('s_aInflight','aInflight','cX1',false);
select t.mk_ans('aPrev','cvP','[Answer removed because it may contain information derived from a deleted source.]');
select t.mk_src('s_aPrev','aPrev','cX1',false);
update public.messages set fully_redacted = true where id = t.id('aPrev');

select t.chk('fixture: aMulti has 2 segments and 2 attributions','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
insert into t.kv select 'job', public.begin_forget(t.id('X'), t.id('A'))::text;
select t.chk('12 retrieved tasks (already-redacted answer skipped)','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'12');
select t.task_is('aPrev has no task','aPrev','NO TASK');
select t.task_is('provisional: aCopy review','aCopy','review_only:pending');
select t.task_is('provisional: aCutClean cut','aCutClean','redact_cited_segments:pending');
select t.chk('nothing evaluated yet','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and evaluated_at is not null$q$,'0');
select t.fails('redaction refused before evaluation (cut task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), 'x')$q$);
select t.fails('redaction refused before evaluation (whole task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'x')$q$);
select t.chk('originals intact before evaluation','postgres',null,$q$select count(*)::text from public.messages where content ilike '%zanzibar protocol requires quarterly%'$q$,'3');

-- a new answer generated mid-Forget must not use a pending-redaction answer as context
select t.mk_ans('aLate','cvP','a late answer','processing');
select t.fails('mid-Forget: pending answer rejected as context','service_role',null,$q$select public.record_message_context('{aLate}', array['{U}']::uuid[])$q$);
select t.chk('mid-Forget: select_history skips pending-redaction exchange','service_role',null,$q$select count(*)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'0');

-- ===================== PART 3: evaluation outcomes =====================
insert into t.kv select 'eval1', public.evaluate_forget(t.id('X'), t.id('A'))::text;
select t.chk('first pass: 15 evaluated, 1 deferred (in flight)','postgres',null,$q$select (v::jsonb->>'evaluated')||'/'||(v::jsonb->>'deferred') from t.kv where k='eval1'$q$,'15/1');
select t.task_is('verbatim copy (uncited) -> whole answer','aCopy','redact_whole_message:pending');
select t.task_is('7-word verbatim run -> whole answer','aSeven','redact_whole_message:pending');
select t.task_is('MISS (documented): paraphrase kept for review','aPara','review_only:awaiting_review');
select t.task_is('MISS (documented): short fact kept for review','aShort','review_only:awaiting_review');
select t.task_is('below threshold (6-word run only): kept for review','aSix','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: phrase also in another doc','aCommon','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: filler-only run','aStop','review_only:awaiting_review');
select t.task_is('cited cut, clean remainder -> cut only','aCutClean','redact_cited_segments:pending');
select t.task_is('cited cut, copied remainder -> escalated to whole','aCutLeak','redact_whole_message:pending');
select t.task_is('multi-document answer with copied tail -> whole','aMulti','redact_whole_message:pending');
select t.task_is('upstream U cut only','U','redact_cited_segments:pending');
select t.task_is('follow-up copying U (text NOT in the document) -> whole','D1','redact_whole_message:pending');
select t.task_is('2nd-step follow-up copying D1 -> whole','D2','redact_whole_message:pending');
select t.task_is('3rd-step benign follow-up -> flagged','D3','review_only:awaiting_review');
select t.task_is('paraphrasing follow-up of U -> flagged','D5','review_only:awaiting_review');
select t.task_is('answer with untainted context -> no task','D4','NO TASK');
select t.task_is('in-flight answer deferred, still unevaluated','aInflight','review_only:pending');
select t.chk('chain depths 0,0,..,1,2,3','postgres',null,$q$select string_agg(distinct depth::text, ',' order by depth::text) from public.redaction_tasks where document_id='{X}'$q$,'0,1,2,3');
select t.chk('overlap counts recorded, no text columns on tasks','postgres',null,$q$select ((select overlap_hits from public.redaction_tasks where message_id='{aCopy}') >= 2)::text||':'||(select count(*) from information_schema.columns where table_name='redaction_tasks' and column_name in ('content','text','excerpt','snippet'))$q$,'true:0');
select t.chk('unexpected overlap counts: aSix=1','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSix}'$q$,'1');
select t.chk('aSeven=2','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSeven}'$q$,'2');
select t.chk('aCommon=0 (shared with Y)','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aCommon}'$q$,'0');
-- retries / interruption
insert into t.kv select 'snap1', t.snap('X');
select t.chk('evaluate again changes nothing','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.chk('begin_forget again: same job','postgres',null,$q$select (public.begin_forget('{X}', '{A}')::text = (select v from t.kv where k='job'))::text$q$,'true');
select t.chk('task table identical after retries','postgres',null,$q$select (t.snap('X') = (select v from t.kv where k='snap1'))::text$q$,'true');
select t.fails('redaction still refused: in-flight answer not compared yet','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.fails('finish refused: unevaluated + pending tasks','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.works('in-flight answer completes (copies the document)','postgres',null,$q$update public.messages set content='Here you go: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.', status='completed' where id='{aInflight}'$q$);
select t.chk('second pass evaluates exactly the deferred answer','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'1');
select t.task_is('in-flight answer now whole','aInflight','redact_whole_message:pending');
select t.chk('16 tasks total','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'16');
select t.chk('A review list = 7 flagged answers (browser view)','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'7');
select t.chk('B review list empty','authenticated','B',$q$select count(*)::text from public.redaction_tasks$q$,'0');

-- ===================== PART 4: redaction, interrupted midway =====================
select t.chk('regression: aMulti has 2 segments + 2 attributions before redaction','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
select t.works('redact aCopy','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('cut U','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), '[removed]')$q$);
select t.works('redact aMulti','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aMulti}'), '{A}', md5((select content from public.messages where id='{aMulti}')), 'IGNORED TEXT')$q$);
select t.chk('whole redaction ignores supplied text (fixed placeholder)','postgres',null,$q$select content from public.messages where id='{aMulti}'$q$,'[Answer removed because it may contain information derived from a deleted source.]');
select t.chk('REGRESSION aMulti: ALL segments gone (both documents)','postgres',null,$q$select count(*)::text from public.message_segments where message_id='{aMulti}'$q$,'0');
select t.chk('REGRESSION aMulti: ALL segment attribution gone (both documents)','postgres',null,$q$select count(*)::text from public.segment_sources where message_id='{aMulti}'$q$,'0');
select t.chk('aMulti: retrieval lineage kept but cited reset','postgres',null,$q$select count(*)||':'||count(*) filter (where cited)||':'||count(distinct document_id) from public.message_sources where message_id='{aMulti}'$q$,'2:0:2');
select t.chk('aMulti marked fully redacted','postgres',null,$q$select fully_redacted::text from public.messages where id='{aMulti}'$q$,'true');
-- crash here: finish must refuse, evaluation must be a no-op, then resume
select t.fails('finish refused mid-way (pending tasks)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('resume: evaluate no-op','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.works('repeat a finished redaction = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('repeat a finished cut = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'DIFFERENT')$q$);
select t.chk('first cut text kept','postgres',null,$q$select content from public.messages where id='{U}'$q$,'[removed]');
select t.works('redact aSeven','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aSeven}'), '{A}')$q$);
select t.works('redact aCutLeak','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutLeak}'), '{A}')$q$);
select t.works('redact aInflight','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aInflight}'), '{A}')$q$);
select t.works('redact D1','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D1}'), '{A}')$q$);
select t.works('redact D2','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D2}'), '{A}')$q$);
select t.fails('cut task needs text','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}')$q$);
select t.works('cut aCutClean (with remap list)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), '[removed] In summary, keep your ledgers tidy.','[]'::jsonb)$q$);
select t.chk('aCutClean segments for X gone, content cut','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aCutClean}')||':'||(select left(content,9) from public.messages where id='{aCutClean}')$q$,'0:[removed]');
select t.fails('system cannot complete a review task','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aPara}'), '{A}')$q$);
select t.chk('pending redactions all done','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and status='pending'$q$,'0');
select t.chk('select_history includes redacted exchange again once done','service_role',null,$q$select (count(*) > 0)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'true');

-- ===================== PART 5: review list actions =====================
insert into t.ids select 'tk_aShort', id from public.redaction_tasks where message_id = t.id('aShort');
insert into t.ids select 'tk_aPara', id from public.redaction_tasks where message_id = t.id('aPara');
insert into t.ids select 'tk_D3', id from public.redaction_tasks where message_id = t.id('D3');
insert into t.ids select 'tk_aCopy', id from public.redaction_tasks where message_id = t.id('aCopy');
select t.fails('B cannot remove A answer','authenticated','B',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('B cannot keep A answer','authenticated','B',$q$select public.review_keep_answer('{tk_aShort}')$q$);
select t.fails('anon cannot call review actions','anon',null,$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('cannot use review action on a finished system task','authenticated','A',$q$select public.review_remove_answer('{tk_aCopy}')$q$);
select t.fails('unknown task id','authenticated','A',$q$select public.review_remove_answer('{nonexistent}')$q$);
select t.works('A one-tap removes aShort','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.works('second tap is a no-op','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.chk('aShort replaced + flagged fully redacted','postgres',null,$q$select (content like '[Answer removed%')||':'||fully_redacted||':'||(select count(*) from public.message_segments where message_id='{aShort}') from public.messages where id='{aShort}'$q$,'true:true:0');
select t.works('A keeps aPara','authenticated','A',$q$select public.review_keep_answer('{tk_aPara}')$q$);
select t.fails('cannot remove after keeping','authenticated','A',$q$select public.review_remove_answer('{tk_aPara}')$q$);
select t.chk('kept answer text untouched','postgres',null,$q$select (content like 'Your notes say%')::text from public.messages where id='{aPara}'$q$,'true');
select t.chk('A review list now 5','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');

-- ===================== PART 6: no document-derived text remains =====================
select t.chk('no SYSTEM-handled answer still contains the document sentence','postgres',null,$q$select count(*)::text from public.messages m where m.content ilike '%zanzibar protocol requires quarterly%'$q$,'0');
select t.chk('no answer contains the elaboration that only appeared in redacted answers','postgres',null,$q$select count(*)::text from public.messages where content ilike '%seventeen step blue folder%' or content ilike '%gnomes of accounting%'$q$,'0');
select t.chk('every remaining verbatim overlap sits in the review list (none elsewhere)','postgres',null,$q$select count(*)::text from public.messages m where public.overlap_hits(m.content,'{X}','{A}','{}',6) >= 1 and not exists (select 1 from public.redaction_tasks r where r.message_id=m.id and r.status in ('awaiting_review','dismissed'))$q$,'0');
select t.chk('active lineage: nothing left pointing at X for system-redacted answers','postgres',null,$q$select count(*)::text from public.segment_sources where document_id='{X}' and message_id in (select message_id from public.redaction_tasks where status='done')$q$,'0');
select t.purge('X');
select t.works('finish_forget (review items do not block it)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('X, chunks and lineage gone','postgres',null,$q$select ((select count(*) from public.documents where id='{X}')+(select count(*) from public.chunks where document_id='{X}')+(select count(*) from public.message_sources where document_id='{X}')+(select count(*) from public.segment_sources where document_id='{X}'))::text$q$,'0');
select t.chk('Y and its chunk intact','postgres',null,$q$select (select count(*) from public.documents where id='{Y}')||':'||(select count(*) from public.chunks where document_id='{Y}')$q$,'1:2');
select t.chk('aMulti Y-lineage row survives','postgres',null,$q$select count(*)::text from public.message_sources where message_id='{aMulti}' and document_id='{Y}'$q$,'1');
select t.chk('aKeep (only Y) untouched','postgres',null,$q$select content from public.messages where id='{aKeep}'$q$,'An unrelated answer about dolphins.');
select t.chk('A review list still 5 after the document is gone','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');
select t.works('A removes flagged follow-up D3 AFTER the document is gone','authenticated','A',$q$select public.review_remove_answer('{tk_D3}')$q$);
select t.chk('review list 4','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'4');
select t.chk('finish_forget twice no-op','postgres',null,$q$select public.finish_forget('{X}', '{A}')::text$q$,'');

-- ===================== PART 7: aggregate report =====================
select t.chk('report row','service_role',null,$q$select answers_affected||'|'||cut_cited_segments||'|'||redacted_whole_retrieved||'|'||redacted_whole_derived||'|'||flagged_total||'|'||flagged_open_retrieved||'|'||flagged_open_derived||'|'||review_removed||'|'||review_kept||'|'||not_yet_evaluated from public.forget_report where document_id='{X}'$q$,'16|2|5|2|7|3|1|2|1|0');
select t.chk('report has no text columns','postgres',null,$q$select count(*)::text from information_schema.columns where table_name='forget_report' and data_type in ('text','character varying','jsonb')$q$,'0');
select t.fails('browser cannot read the report','authenticated','A',$q$select * from public.forget_report$q$);
select t.fails('anon cannot read the report','anon',null,$q$select * from public.forget_report$q$);

-- ===== summary.sql =====
\echo ===== SUMMARY =====
select count(*) filter (where pass) as passed, count(*) filter (where not pass) as failed, count(*) as total from t.results;
\echo ===== FAILURES =====
select n,label,detail from t.results where not pass order by n;

)
    and exists (select 1 from public.documents d where d.owner_id = (select auth.uid()) and d.deleted_at is null
                and d.id::text = substring(name from '/(?:original|extracted)/([0-9a-f-]{36})\.[a-z0-9]{1,8}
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
-- LEGACY SHORTCUT for the pre-existing suites only: marks the Storage step as done without a lease. The new repair suite
-- uses the real mark_storage_purged() with a claimed job instead.
create function t.purge(doc text) returns void language sql as $$ update public.processing_jobs set storage_purged_at = now() where target_id = t.id(doc) and job_type = 'forget' $$;

-- ===== test_policy.sql =====
\set ON_ERROR_STOP off
-- =====================================================================
-- Tiered Forget policy + message_context + history: regression and adversarial tests
-- (run on a fresh DB after 001 + 002 + helpers.sql)
-- =====================================================================
insert into auth.users(id,email) select t.id(n), n||'@x' from unnest(array['A','B']) n;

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

-- ===================== PART 1: history + message_context =====================
select t.works('A conversation for history','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvH}','hist')$q$);
select t.mk_ans('h1','cvH','answer one');
select t.mk_ans('h2','cvH','answer two');
select t.mk_ans('h3','cvH','answer three');
select t.mk_ans('h4','cvH','answer four');
select t.mk_ans('hFail','cvH','broken answer','failed');                    -- reply did not complete: not a complete exchange
insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status,created_at)
  values (t.id('hOrphan'), t.id('A'), t.id('cvH'), null, 'assistant', 'orphan reply', 'completed', clock_timestamp()); -- parent deleted: not an exchange
select t.works('new question Q','authenticated','A',$q$insert into public.messages(id,conversation_id,role,content,retrieval_scope) values ('{hQ}','{cvH}','user','next question','vault')$q$);
select t.chk('default history = last 2 complete exchanges (h3,h4), in order','service_role',null,
  $q$select string_agg(left(content,12), ' | ' order by "position") from public.select_history('{hQ}') h join public.messages m on m.id = h.message_id$q$,
  'question for | answer three | question for | answer four');
select t.chk('history rows = 4 with positions 1..4','service_role',null,$q$select count(*)||':'||min("position")||'-'||max("position") from public.select_history('{hQ}')$q$,'4:1-4');
select t.chk('explicit limit 3','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 3)$q$,'6');
select t.chk('limit 0 returns nothing','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 0)$q$,'0');
select t.chk('failed/orphan exchanges never appear','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 10) where message_id in ('{hFail}','{hFail_q}','{hOrphan}')$q$,'0');
select t.works('A raises the limit to 3 (configurable)','authenticated','A',$q$update public.conversations set history_exchanges = 3 where id='{cvH}'$q$);
select t.chk('default now follows the conversation setting','service_role',null,$q$select count(*)::text from public.select_history('{hQ}')$q$,'6');
select t.fails('limit above 10 rejected','authenticated','A',$q$update public.conversations set history_exchanges = 11 where id='{cvH}'$q$);
select t.fails('negative limit rejected','authenticated','A',$q$update public.conversations set history_exchanges = -1 where id='{cvH}'$q$);
select t.works('B cannot change A history limit (silent no-op)','authenticated','B',$q$update public.conversations set history_exchanges = 0 where id='{cvH}'$q$);
select t.chk('A limit unchanged','service_role',null,$q$select history_exchanges::text from public.conversations where id='{cvH}'$q$,'3');
-- independence from retrieval scope and retrieved passages
select t.works('doc + passages for scope test','service_role',null,$q$select 1$q$);
select t.mk_doc('dH','A','e');
select t.mk_chunk('cH1','dH',0,'some retrieved passage');
select t.mk_src('sH1','h4','cH1',true);
select t.works('change Q scope to workspace-less value','service_role',null,$q$update public.messages set retrieval_scope='workspace' where id='{hQ}'$q$);
select t.chk('history unchanged by scope and retrieved passages','service_role',null,$q$select string_agg(message_id::text, ',' order by "position")  from public.select_history('{hQ}')$q$,
  (select string_agg(t.id(x)::text, ',' order by o) from unnest(array['h2_q','h2','h3_q','h3','h4_q','h4']) with ordinality u(x,o)));
-- message_context
select t.works('answer for Q (processing)','service_role',null,$q$insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status) values ('{hA}','{A}','{cvH}','{hQ}','assistant','','processing')$q$);
select t.works('record the prompt context','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 context rows, prompt order kept','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('recording the identical list again is a no-op','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('still 4 rows','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'4');
-- CHANGED ASSERTION (was: a different list was silently ignored). Now: while the answer is still processing a different list
-- REPLACES the old one atomically; positions restart at 0.
select t.works('different list while processing replaces it','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}']::uuid[])$q$);
select t.chk('replaced: 2 rows, positions 0,1','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'2:0,1');
select t.works('restore the original 4-entry list','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 rows again, positions 0..3','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('B conversation + answer','service_role',null,$q$with c as (insert into public.conversations(id,owner_id) values ('{cvHB}','{B}') returning 1) select 1$q$);
select t.mk_ans('bAns','cvHB','b answer');
select t.fails('context from another conversation','service_role',null,$q$select public.record_message_context('{hA}', array['{bAns}']::uuid[])$q$);
select t.fails('context row with mismatched owner','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{h1}','{cvH}','{B}',9)$q$);
select t.fails('context recorded for a USER message','service_role',null,$q$select public.record_message_context('{hQ}', array['{h1}']::uuid[])$q$);
select t.fails('context newer than the answer','service_role',null,$q$select public.record_message_context('{h1}', array['{h4}']::uuid[])$q$);
select t.fails('message cannot be its own context','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{hA}','{cvH}','{A}',8)$q$);
select t.fails('browser cannot read message_context','authenticated','A',$q$select count(*) from public.message_context$q$);
select t.fails('browser cannot write message_context','authenticated','A',$q$insert into public.message_context(message_id,context_message_id,conversation_id,position) values ('{hA}','{h1}','{cvH}',7)$q$);
select t.fails('browser cannot call record_message_context','authenticated','A',$q$select public.record_message_context('{hA}', array['{h1}']::uuid[])$q$);
select t.fails('browser cannot call select_history','authenticated','A',$q$select * from public.select_history('{hQ}')$q$);
select t.works('deleting a context message removes only its row','service_role',null,$q$delete from public.messages where id='{h3}'$q$);
select t.chk('3 context rows remain','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'3');
select t.works('deleting the answer removes its context','service_role',null,$q$delete from public.messages where id='{hA}'$q$);
select t.chk('no context rows left','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'0');
select t.fails('overlap_hits is internal (service role cannot call)','service_role',null,$q$select public.overlap_hits('x y z a b c d', '{dH}', '{A}')$q$);

-- ===================== PART 2: Forget fixture =====================
select t.works('A conversation cvP','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvP}','policy')$q$);
select t.mk_doc('X','A','1'); select t.mk_doc('Y','A','2');
select t.mk_chunk('cX1','X',0,'the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing');
select t.mk_chunk('cX2','X',1,'project nightingale budget approved at four million two hundred thousand pesos');
select t.mk_chunk('cX3','X',2,'once upon a time in a land far away the auditors gathered');
select t.mk_chunk('cX4','X',3,'of the and in to it is a an the');
select t.mk_chunk('cY1','Y',0,'once upon a time in a land far away there lived a dragon who loved spreadsheets');
select t.mk_chunk('cY2','Y',1,'yangtze river dolphins prefer calm brackish estuaries during spring migration');

select t.mk_ans('aCopy','cvP','According to your notes, the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing, so plan ahead.');
select t.mk_src('s_aCopy','aCopy','cX1',false);
select t.mk_ans('aPara','cvP','Your notes say that reconciling ledger entries every quarter is mandatory prior to a signature under the zanzibar procedure.');
select t.mk_src('s_aPara','aPara','cX1',false);
select t.mk_ans('aShort','cvP','The nightingale budget was four million.');
select t.mk_src('s_aShort','aShort','cX2',false);
select t.mk_ans('aSix','cvP','Note: project nightingale budget approved at four, as I said.');
select t.mk_src('s_aSix','aSix','cX2',false);
select t.mk_ans('aSeven','cvP','Note: project nightingale budget approved at four million, as I said.');
select t.mk_src('s_aSeven','aSeven','cX2',false);
select t.mk_ans('aCommon','cvP','Once upon a time in a land far away, as the saying goes, accountants reconcile.');
select t.mk_src('s_aCommon','aCommon','cX3',false);
select t.mk_ans('aStop','cvP','of the and in to it is a an the, plainly');
select t.mk_src('s_aStop','aStop','cX4',false);
select t.mk_ans('aCutClean','cvP','Quarterly reconciliation is required. In summary, keep your ledgers tidy.');
select t.mk_src('s_aCutClean','aCutClean','cX1',true);
select t.mk_seg('g_aCutClean','aCutClean','Quarterly reconciliation is required.',array['s_aCutClean']);
select t.mk_ans('aCutLeak','cvP','Quarterly reconciliation is required. Remember: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aCutLeak','aCutLeak','cX1',true);
select t.mk_seg('g_aCutLeak','aCutLeak','Quarterly reconciliation is required.',array['s_aCutLeak']);
select t.mk_ans('aMulti','cvP','Quarterly reconciliation is required. Dolphins prefer calm brackish estuaries during spring migration. Also the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aMultiX','aMulti','cX1',true); select t.mk_src('s_aMultiY','aMulti','cY2',true);
select t.mk_seg('g_aMultiX','aMulti','Quarterly reconciliation is required.',array['s_aMultiX']);
select t.mk_seg('g_aMultiY','aMulti','Dolphins prefer calm brackish estuaries during spring migration.',array['s_aMultiY']);
select t.mk_ans('U','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.');
select t.mk_src('s_U','U','cX1',true);
select t.mk_seg('g_U','U','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.',array['s_U']);
select t.mk_ans('D1','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle. Meanwhile the gnomes of accounting audit every folder thoroughly.');
select t.mk_ctx('D1',array['U_q','U']);
select t.mk_ans('D2','cvP','As noted, the gnomes of accounting audit every folder thoroughly every single day.');
select t.mk_ctx('D2',array['D1_q','D1']);
select t.mk_ans('D3','cvP','Thanks. Anything else about spreadsheets?');
select t.mk_ctx('D3',array['D2_q','D2']);
select t.mk_ans('D5','cvP','Folders get rotated seventeen times by auditors every fiscal period.');
select t.mk_ctx('D5',array['U_q','U']);
select t.mk_ans('aKeep','cvP','An unrelated answer about dolphins.');
select t.mk_src('s_aKeep','aKeep','cY2',true);
select t.mk_ans('D4','cvP','Follow-up on the unrelated answer.');
select t.mk_ctx('D4',array['aKeep_q','aKeep']);
select t.mk_ans('aInflight','cvP','','processing');
select t.mk_src('s_aInflight','aInflight','cX1',false);
select t.mk_ans('aPrev','cvP','[Answer removed because it may contain information derived from a deleted source.]');
select t.mk_src('s_aPrev','aPrev','cX1',false);
update public.messages set fully_redacted = true where id = t.id('aPrev');

select t.chk('fixture: aMulti has 2 segments and 2 attributions','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
insert into t.kv select 'job', public.begin_forget(t.id('X'), t.id('A'))::text;
select t.chk('12 retrieved tasks (already-redacted answer skipped)','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'12');
select t.task_is('aPrev has no task','aPrev','NO TASK');
select t.task_is('provisional: aCopy review','aCopy','review_only:pending');
select t.task_is('provisional: aCutClean cut','aCutClean','redact_cited_segments:pending');
select t.chk('nothing evaluated yet','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and evaluated_at is not null$q$,'0');
select t.fails('redaction refused before evaluation (cut task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), 'x')$q$);
select t.fails('redaction refused before evaluation (whole task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'x')$q$);
select t.chk('originals intact before evaluation','postgres',null,$q$select count(*)::text from public.messages where content ilike '%zanzibar protocol requires quarterly%'$q$,'3');

-- a new answer generated mid-Forget must not use a pending-redaction answer as context
select t.mk_ans('aLate','cvP','a late answer','processing');
select t.fails('mid-Forget: pending answer rejected as context','service_role',null,$q$select public.record_message_context('{aLate}', array['{U}']::uuid[])$q$);
select t.chk('mid-Forget: select_history skips pending-redaction exchange','service_role',null,$q$select count(*)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'0');

-- ===================== PART 3: evaluation outcomes =====================
insert into t.kv select 'eval1', public.evaluate_forget(t.id('X'), t.id('A'))::text;
select t.chk('first pass: 15 evaluated, 1 deferred (in flight)','postgres',null,$q$select (v::jsonb->>'evaluated')||'/'||(v::jsonb->>'deferred') from t.kv where k='eval1'$q$,'15/1');
select t.task_is('verbatim copy (uncited) -> whole answer','aCopy','redact_whole_message:pending');
select t.task_is('7-word verbatim run -> whole answer','aSeven','redact_whole_message:pending');
select t.task_is('MISS (documented): paraphrase kept for review','aPara','review_only:awaiting_review');
select t.task_is('MISS (documented): short fact kept for review','aShort','review_only:awaiting_review');
select t.task_is('below threshold (6-word run only): kept for review','aSix','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: phrase also in another doc','aCommon','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: filler-only run','aStop','review_only:awaiting_review');
select t.task_is('cited cut, clean remainder -> cut only','aCutClean','redact_cited_segments:pending');
select t.task_is('cited cut, copied remainder -> escalated to whole','aCutLeak','redact_whole_message:pending');
select t.task_is('multi-document answer with copied tail -> whole','aMulti','redact_whole_message:pending');
select t.task_is('upstream U cut only','U','redact_cited_segments:pending');
select t.task_is('follow-up copying U (text NOT in the document) -> whole','D1','redact_whole_message:pending');
select t.task_is('2nd-step follow-up copying D1 -> whole','D2','redact_whole_message:pending');
select t.task_is('3rd-step benign follow-up -> flagged','D3','review_only:awaiting_review');
select t.task_is('paraphrasing follow-up of U -> flagged','D5','review_only:awaiting_review');
select t.task_is('answer with untainted context -> no task','D4','NO TASK');
select t.task_is('in-flight answer deferred, still unevaluated','aInflight','review_only:pending');
select t.chk('chain depths 0,0,..,1,2,3','postgres',null,$q$select string_agg(distinct depth::text, ',' order by depth::text) from public.redaction_tasks where document_id='{X}'$q$,'0,1,2,3');
select t.chk('overlap counts recorded, no text columns on tasks','postgres',null,$q$select ((select overlap_hits from public.redaction_tasks where message_id='{aCopy}') >= 2)::text||':'||(select count(*) from information_schema.columns where table_name='redaction_tasks' and column_name in ('content','text','excerpt','snippet'))$q$,'true:0');
select t.chk('unexpected overlap counts: aSix=1','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSix}'$q$,'1');
select t.chk('aSeven=2','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSeven}'$q$,'2');
select t.chk('aCommon=0 (shared with Y)','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aCommon}'$q$,'0');
-- retries / interruption
insert into t.kv select 'snap1', t.snap('X');
select t.chk('evaluate again changes nothing','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.chk('begin_forget again: same job','postgres',null,$q$select (public.begin_forget('{X}', '{A}')::text = (select v from t.kv where k='job'))::text$q$,'true');
select t.chk('task table identical after retries','postgres',null,$q$select (t.snap('X') = (select v from t.kv where k='snap1'))::text$q$,'true');
select t.fails('redaction still refused: in-flight answer not compared yet','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.fails('finish refused: unevaluated + pending tasks','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.works('in-flight answer completes (copies the document)','postgres',null,$q$update public.messages set content='Here you go: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.', status='completed' where id='{aInflight}'$q$);
select t.chk('second pass evaluates exactly the deferred answer','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'1');
select t.task_is('in-flight answer now whole','aInflight','redact_whole_message:pending');
select t.chk('16 tasks total','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'16');
select t.chk('A review list = 7 flagged answers (browser view)','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'7');
select t.chk('B review list empty','authenticated','B',$q$select count(*)::text from public.redaction_tasks$q$,'0');

-- ===================== PART 4: redaction, interrupted midway =====================
select t.chk('regression: aMulti has 2 segments + 2 attributions before redaction','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
select t.works('redact aCopy','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('cut U','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), '[removed]')$q$);
select t.works('redact aMulti','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aMulti}'), '{A}', md5((select content from public.messages where id='{aMulti}')), 'IGNORED TEXT')$q$);
select t.chk('whole redaction ignores supplied text (fixed placeholder)','postgres',null,$q$select content from public.messages where id='{aMulti}'$q$,'[Answer removed because it may contain information derived from a deleted source.]');
select t.chk('REGRESSION aMulti: ALL segments gone (both documents)','postgres',null,$q$select count(*)::text from public.message_segments where message_id='{aMulti}'$q$,'0');
select t.chk('REGRESSION aMulti: ALL segment attribution gone (both documents)','postgres',null,$q$select count(*)::text from public.segment_sources where message_id='{aMulti}'$q$,'0');
select t.chk('aMulti: retrieval lineage kept but cited reset','postgres',null,$q$select count(*)||':'||count(*) filter (where cited)||':'||count(distinct document_id) from public.message_sources where message_id='{aMulti}'$q$,'2:0:2');
select t.chk('aMulti marked fully redacted','postgres',null,$q$select fully_redacted::text from public.messages where id='{aMulti}'$q$,'true');
-- crash here: finish must refuse, evaluation must be a no-op, then resume
select t.fails('finish refused mid-way (pending tasks)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('resume: evaluate no-op','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.works('repeat a finished redaction = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('repeat a finished cut = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'DIFFERENT')$q$);
select t.chk('first cut text kept','postgres',null,$q$select content from public.messages where id='{U}'$q$,'[removed]');
select t.works('redact aSeven','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aSeven}'), '{A}')$q$);
select t.works('redact aCutLeak','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutLeak}'), '{A}')$q$);
select t.works('redact aInflight','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aInflight}'), '{A}')$q$);
select t.works('redact D1','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D1}'), '{A}')$q$);
select t.works('redact D2','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D2}'), '{A}')$q$);
select t.fails('cut task needs text','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}')$q$);
select t.works('cut aCutClean (with remap list)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), '[removed] In summary, keep your ledgers tidy.','[]'::jsonb)$q$);
select t.chk('aCutClean segments for X gone, content cut','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aCutClean}')||':'||(select left(content,9) from public.messages where id='{aCutClean}')$q$,'0:[removed]');
select t.fails('system cannot complete a review task','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aPara}'), '{A}')$q$);
select t.chk('pending redactions all done','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and status='pending'$q$,'0');
select t.chk('select_history includes redacted exchange again once done','service_role',null,$q$select (count(*) > 0)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'true');

-- ===================== PART 5: review list actions =====================
insert into t.ids select 'tk_aShort', id from public.redaction_tasks where message_id = t.id('aShort');
insert into t.ids select 'tk_aPara', id from public.redaction_tasks where message_id = t.id('aPara');
insert into t.ids select 'tk_D3', id from public.redaction_tasks where message_id = t.id('D3');
insert into t.ids select 'tk_aCopy', id from public.redaction_tasks where message_id = t.id('aCopy');
select t.fails('B cannot remove A answer','authenticated','B',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('B cannot keep A answer','authenticated','B',$q$select public.review_keep_answer('{tk_aShort}')$q$);
select t.fails('anon cannot call review actions','anon',null,$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('cannot use review action on a finished system task','authenticated','A',$q$select public.review_remove_answer('{tk_aCopy}')$q$);
select t.fails('unknown task id','authenticated','A',$q$select public.review_remove_answer('{nonexistent}')$q$);
select t.works('A one-tap removes aShort','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.works('second tap is a no-op','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.chk('aShort replaced + flagged fully redacted','postgres',null,$q$select (content like '[Answer removed%')||':'||fully_redacted||':'||(select count(*) from public.message_segments where message_id='{aShort}') from public.messages where id='{aShort}'$q$,'true:true:0');
select t.works('A keeps aPara','authenticated','A',$q$select public.review_keep_answer('{tk_aPara}')$q$);
select t.fails('cannot remove after keeping','authenticated','A',$q$select public.review_remove_answer('{tk_aPara}')$q$);
select t.chk('kept answer text untouched','postgres',null,$q$select (content like 'Your notes say%')::text from public.messages where id='{aPara}'$q$,'true');
select t.chk('A review list now 5','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');

-- ===================== PART 6: no document-derived text remains =====================
select t.chk('no SYSTEM-handled answer still contains the document sentence','postgres',null,$q$select count(*)::text from public.messages m where m.content ilike '%zanzibar protocol requires quarterly%'$q$,'0');
select t.chk('no answer contains the elaboration that only appeared in redacted answers','postgres',null,$q$select count(*)::text from public.messages where content ilike '%seventeen step blue folder%' or content ilike '%gnomes of accounting%'$q$,'0');
select t.chk('every remaining verbatim overlap sits in the review list (none elsewhere)','postgres',null,$q$select count(*)::text from public.messages m where public.overlap_hits(m.content,'{X}','{A}','{}',6) >= 1 and not exists (select 1 from public.redaction_tasks r where r.message_id=m.id and r.status in ('awaiting_review','dismissed'))$q$,'0');
select t.chk('active lineage: nothing left pointing at X for system-redacted answers','postgres',null,$q$select count(*)::text from public.segment_sources where document_id='{X}' and message_id in (select message_id from public.redaction_tasks where status='done')$q$,'0');
select t.purge('X');
select t.works('finish_forget (review items do not block it)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('X, chunks and lineage gone','postgres',null,$q$select ((select count(*) from public.documents where id='{X}')+(select count(*) from public.chunks where document_id='{X}')+(select count(*) from public.message_sources where document_id='{X}')+(select count(*) from public.segment_sources where document_id='{X}'))::text$q$,'0');
select t.chk('Y and its chunk intact','postgres',null,$q$select (select count(*) from public.documents where id='{Y}')||':'||(select count(*) from public.chunks where document_id='{Y}')$q$,'1:2');
select t.chk('aMulti Y-lineage row survives','postgres',null,$q$select count(*)::text from public.message_sources where message_id='{aMulti}' and document_id='{Y}'$q$,'1');
select t.chk('aKeep (only Y) untouched','postgres',null,$q$select content from public.messages where id='{aKeep}'$q$,'An unrelated answer about dolphins.');
select t.chk('A review list still 5 after the document is gone','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');
select t.works('A removes flagged follow-up D3 AFTER the document is gone','authenticated','A',$q$select public.review_remove_answer('{tk_D3}')$q$);
select t.chk('review list 4','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'4');
select t.chk('finish_forget twice no-op','postgres',null,$q$select public.finish_forget('{X}', '{A}')::text$q$,'');

-- ===================== PART 7: aggregate report =====================
select t.chk('report row','service_role',null,$q$select answers_affected||'|'||cut_cited_segments||'|'||redacted_whole_retrieved||'|'||redacted_whole_derived||'|'||flagged_total||'|'||flagged_open_retrieved||'|'||flagged_open_derived||'|'||review_removed||'|'||review_kept||'|'||not_yet_evaluated from public.forget_report where document_id='{X}'$q$,'16|2|5|2|7|3|1|2|1|0');
select t.chk('report has no text columns','postgres',null,$q$select count(*)::text from information_schema.columns where table_name='forget_report' and data_type in ('text','character varying','jsonb')$q$,'0');
select t.fails('browser cannot read the report','authenticated','A',$q$select * from public.forget_report$q$);
select t.fails('anon cannot read the report','anon',null,$q$select * from public.forget_report$q$);

-- ===== summary.sql =====
\echo ===== SUMMARY =====
select count(*) filter (where pass) as passed, count(*) filter (where not pass) as failed, count(*) as total from t.results;
\echo ===== FAILURES =====
select n,label,detail from t.results where not pass order by n;

)));

-- Orphan sweep support (backend only). Lists vault files whose document row no longer exists: the leftover of an upload that
-- was in flight when Forget deleted the document (policies cannot lock the document row, so this race cannot be closed in SQL).
-- SQL only NAMES candidates. The Worker deletes them through the Storage API (deleting storage.objects rows in SQL would leave
-- the bytes behind), then calls this again; an empty list means the sweep is done. Safe to repeat.
-- A file is listed only if ALL hold: bucket 'vault'; name is exactly <owner uuid>/(original|extracted)/<doc uuid>.<ext>;
-- no documents row with that id AND that owner (live OR tombstoned: a tombstoned document is the Forget job's business);
-- older than p_min_age (default 1 hour, never under 10 minutes). Files with any other name are never listed or touched.
create function public.orphan_vault_objects(p_min_age interval default interval '1 hour', p_limit int default 200)
returns table (object_name text, owner_id uuid, document_id uuid, created_at timestamptz)
language plpgsql stable security definer set search_path = '' as $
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
                   substring(x.name from '/(?:original|extracted)/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.[a-z0-9]{1,8}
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
-- LEGACY SHORTCUT for the pre-existing suites only: marks the Storage step as done without a lease. The new repair suite
-- uses the real mark_storage_purged() with a claimed job instead.
create function t.purge(doc text) returns void language sql as $$ update public.processing_jobs set storage_purged_at = now() where target_id = t.id(doc) and job_type = 'forget' $$;

-- ===== test_policy.sql =====
\set ON_ERROR_STOP off
-- =====================================================================
-- Tiered Forget policy + message_context + history: regression and adversarial tests
-- (run on a fresh DB after 001 + 002 + helpers.sql)
-- =====================================================================
insert into auth.users(id,email) select t.id(n), n||'@x' from unnest(array['A','B']) n;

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

-- ===================== PART 1: history + message_context =====================
select t.works('A conversation for history','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvH}','hist')$q$);
select t.mk_ans('h1','cvH','answer one');
select t.mk_ans('h2','cvH','answer two');
select t.mk_ans('h3','cvH','answer three');
select t.mk_ans('h4','cvH','answer four');
select t.mk_ans('hFail','cvH','broken answer','failed');                    -- reply did not complete: not a complete exchange
insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status,created_at)
  values (t.id('hOrphan'), t.id('A'), t.id('cvH'), null, 'assistant', 'orphan reply', 'completed', clock_timestamp()); -- parent deleted: not an exchange
select t.works('new question Q','authenticated','A',$q$insert into public.messages(id,conversation_id,role,content,retrieval_scope) values ('{hQ}','{cvH}','user','next question','vault')$q$);
select t.chk('default history = last 2 complete exchanges (h3,h4), in order','service_role',null,
  $q$select string_agg(left(content,12), ' | ' order by "position") from public.select_history('{hQ}') h join public.messages m on m.id = h.message_id$q$,
  'question for | answer three | question for | answer four');
select t.chk('history rows = 4 with positions 1..4','service_role',null,$q$select count(*)||':'||min("position")||'-'||max("position") from public.select_history('{hQ}')$q$,'4:1-4');
select t.chk('explicit limit 3','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 3)$q$,'6');
select t.chk('limit 0 returns nothing','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 0)$q$,'0');
select t.chk('failed/orphan exchanges never appear','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 10) where message_id in ('{hFail}','{hFail_q}','{hOrphan}')$q$,'0');
select t.works('A raises the limit to 3 (configurable)','authenticated','A',$q$update public.conversations set history_exchanges = 3 where id='{cvH}'$q$);
select t.chk('default now follows the conversation setting','service_role',null,$q$select count(*)::text from public.select_history('{hQ}')$q$,'6');
select t.fails('limit above 10 rejected','authenticated','A',$q$update public.conversations set history_exchanges = 11 where id='{cvH}'$q$);
select t.fails('negative limit rejected','authenticated','A',$q$update public.conversations set history_exchanges = -1 where id='{cvH}'$q$);
select t.works('B cannot change A history limit (silent no-op)','authenticated','B',$q$update public.conversations set history_exchanges = 0 where id='{cvH}'$q$);
select t.chk('A limit unchanged','service_role',null,$q$select history_exchanges::text from public.conversations where id='{cvH}'$q$,'3');
-- independence from retrieval scope and retrieved passages
select t.works('doc + passages for scope test','service_role',null,$q$select 1$q$);
select t.mk_doc('dH','A','e');
select t.mk_chunk('cH1','dH',0,'some retrieved passage');
select t.mk_src('sH1','h4','cH1',true);
select t.works('change Q scope to workspace-less value','service_role',null,$q$update public.messages set retrieval_scope='workspace' where id='{hQ}'$q$);
select t.chk('history unchanged by scope and retrieved passages','service_role',null,$q$select string_agg(message_id::text, ',' order by "position")  from public.select_history('{hQ}')$q$,
  (select string_agg(t.id(x)::text, ',' order by o) from unnest(array['h2_q','h2','h3_q','h3','h4_q','h4']) with ordinality u(x,o)));
-- message_context
select t.works('answer for Q (processing)','service_role',null,$q$insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status) values ('{hA}','{A}','{cvH}','{hQ}','assistant','','processing')$q$);
select t.works('record the prompt context','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 context rows, prompt order kept','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('recording the identical list again is a no-op','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('still 4 rows','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'4');
-- CHANGED ASSERTION (was: a different list was silently ignored). Now: while the answer is still processing a different list
-- REPLACES the old one atomically; positions restart at 0.
select t.works('different list while processing replaces it','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}']::uuid[])$q$);
select t.chk('replaced: 2 rows, positions 0,1','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'2:0,1');
select t.works('restore the original 4-entry list','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 rows again, positions 0..3','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('B conversation + answer','service_role',null,$q$with c as (insert into public.conversations(id,owner_id) values ('{cvHB}','{B}') returning 1) select 1$q$);
select t.mk_ans('bAns','cvHB','b answer');
select t.fails('context from another conversation','service_role',null,$q$select public.record_message_context('{hA}', array['{bAns}']::uuid[])$q$);
select t.fails('context row with mismatched owner','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{h1}','{cvH}','{B}',9)$q$);
select t.fails('context recorded for a USER message','service_role',null,$q$select public.record_message_context('{hQ}', array['{h1}']::uuid[])$q$);
select t.fails('context newer than the answer','service_role',null,$q$select public.record_message_context('{h1}', array['{h4}']::uuid[])$q$);
select t.fails('message cannot be its own context','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{hA}','{cvH}','{A}',8)$q$);
select t.fails('browser cannot read message_context','authenticated','A',$q$select count(*) from public.message_context$q$);
select t.fails('browser cannot write message_context','authenticated','A',$q$insert into public.message_context(message_id,context_message_id,conversation_id,position) values ('{hA}','{h1}','{cvH}',7)$q$);
select t.fails('browser cannot call record_message_context','authenticated','A',$q$select public.record_message_context('{hA}', array['{h1}']::uuid[])$q$);
select t.fails('browser cannot call select_history','authenticated','A',$q$select * from public.select_history('{hQ}')$q$);
select t.works('deleting a context message removes only its row','service_role',null,$q$delete from public.messages where id='{h3}'$q$);
select t.chk('3 context rows remain','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'3');
select t.works('deleting the answer removes its context','service_role',null,$q$delete from public.messages where id='{hA}'$q$);
select t.chk('no context rows left','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'0');
select t.fails('overlap_hits is internal (service role cannot call)','service_role',null,$q$select public.overlap_hits('x y z a b c d', '{dH}', '{A}')$q$);

-- ===================== PART 2: Forget fixture =====================
select t.works('A conversation cvP','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvP}','policy')$q$);
select t.mk_doc('X','A','1'); select t.mk_doc('Y','A','2');
select t.mk_chunk('cX1','X',0,'the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing');
select t.mk_chunk('cX2','X',1,'project nightingale budget approved at four million two hundred thousand pesos');
select t.mk_chunk('cX3','X',2,'once upon a time in a land far away the auditors gathered');
select t.mk_chunk('cX4','X',3,'of the and in to it is a an the');
select t.mk_chunk('cY1','Y',0,'once upon a time in a land far away there lived a dragon who loved spreadsheets');
select t.mk_chunk('cY2','Y',1,'yangtze river dolphins prefer calm brackish estuaries during spring migration');

select t.mk_ans('aCopy','cvP','According to your notes, the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing, so plan ahead.');
select t.mk_src('s_aCopy','aCopy','cX1',false);
select t.mk_ans('aPara','cvP','Your notes say that reconciling ledger entries every quarter is mandatory prior to a signature under the zanzibar procedure.');
select t.mk_src('s_aPara','aPara','cX1',false);
select t.mk_ans('aShort','cvP','The nightingale budget was four million.');
select t.mk_src('s_aShort','aShort','cX2',false);
select t.mk_ans('aSix','cvP','Note: project nightingale budget approved at four, as I said.');
select t.mk_src('s_aSix','aSix','cX2',false);
select t.mk_ans('aSeven','cvP','Note: project nightingale budget approved at four million, as I said.');
select t.mk_src('s_aSeven','aSeven','cX2',false);
select t.mk_ans('aCommon','cvP','Once upon a time in a land far away, as the saying goes, accountants reconcile.');
select t.mk_src('s_aCommon','aCommon','cX3',false);
select t.mk_ans('aStop','cvP','of the and in to it is a an the, plainly');
select t.mk_src('s_aStop','aStop','cX4',false);
select t.mk_ans('aCutClean','cvP','Quarterly reconciliation is required. In summary, keep your ledgers tidy.');
select t.mk_src('s_aCutClean','aCutClean','cX1',true);
select t.mk_seg('g_aCutClean','aCutClean','Quarterly reconciliation is required.',array['s_aCutClean']);
select t.mk_ans('aCutLeak','cvP','Quarterly reconciliation is required. Remember: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aCutLeak','aCutLeak','cX1',true);
select t.mk_seg('g_aCutLeak','aCutLeak','Quarterly reconciliation is required.',array['s_aCutLeak']);
select t.mk_ans('aMulti','cvP','Quarterly reconciliation is required. Dolphins prefer calm brackish estuaries during spring migration. Also the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aMultiX','aMulti','cX1',true); select t.mk_src('s_aMultiY','aMulti','cY2',true);
select t.mk_seg('g_aMultiX','aMulti','Quarterly reconciliation is required.',array['s_aMultiX']);
select t.mk_seg('g_aMultiY','aMulti','Dolphins prefer calm brackish estuaries during spring migration.',array['s_aMultiY']);
select t.mk_ans('U','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.');
select t.mk_src('s_U','U','cX1',true);
select t.mk_seg('g_U','U','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.',array['s_U']);
select t.mk_ans('D1','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle. Meanwhile the gnomes of accounting audit every folder thoroughly.');
select t.mk_ctx('D1',array['U_q','U']);
select t.mk_ans('D2','cvP','As noted, the gnomes of accounting audit every folder thoroughly every single day.');
select t.mk_ctx('D2',array['D1_q','D1']);
select t.mk_ans('D3','cvP','Thanks. Anything else about spreadsheets?');
select t.mk_ctx('D3',array['D2_q','D2']);
select t.mk_ans('D5','cvP','Folders get rotated seventeen times by auditors every fiscal period.');
select t.mk_ctx('D5',array['U_q','U']);
select t.mk_ans('aKeep','cvP','An unrelated answer about dolphins.');
select t.mk_src('s_aKeep','aKeep','cY2',true);
select t.mk_ans('D4','cvP','Follow-up on the unrelated answer.');
select t.mk_ctx('D4',array['aKeep_q','aKeep']);
select t.mk_ans('aInflight','cvP','','processing');
select t.mk_src('s_aInflight','aInflight','cX1',false);
select t.mk_ans('aPrev','cvP','[Answer removed because it may contain information derived from a deleted source.]');
select t.mk_src('s_aPrev','aPrev','cX1',false);
update public.messages set fully_redacted = true where id = t.id('aPrev');

select t.chk('fixture: aMulti has 2 segments and 2 attributions','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
insert into t.kv select 'job', public.begin_forget(t.id('X'), t.id('A'))::text;
select t.chk('12 retrieved tasks (already-redacted answer skipped)','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'12');
select t.task_is('aPrev has no task','aPrev','NO TASK');
select t.task_is('provisional: aCopy review','aCopy','review_only:pending');
select t.task_is('provisional: aCutClean cut','aCutClean','redact_cited_segments:pending');
select t.chk('nothing evaluated yet','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and evaluated_at is not null$q$,'0');
select t.fails('redaction refused before evaluation (cut task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), 'x')$q$);
select t.fails('redaction refused before evaluation (whole task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'x')$q$);
select t.chk('originals intact before evaluation','postgres',null,$q$select count(*)::text from public.messages where content ilike '%zanzibar protocol requires quarterly%'$q$,'3');

-- a new answer generated mid-Forget must not use a pending-redaction answer as context
select t.mk_ans('aLate','cvP','a late answer','processing');
select t.fails('mid-Forget: pending answer rejected as context','service_role',null,$q$select public.record_message_context('{aLate}', array['{U}']::uuid[])$q$);
select t.chk('mid-Forget: select_history skips pending-redaction exchange','service_role',null,$q$select count(*)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'0');

-- ===================== PART 3: evaluation outcomes =====================
insert into t.kv select 'eval1', public.evaluate_forget(t.id('X'), t.id('A'))::text;
select t.chk('first pass: 15 evaluated, 1 deferred (in flight)','postgres',null,$q$select (v::jsonb->>'evaluated')||'/'||(v::jsonb->>'deferred') from t.kv where k='eval1'$q$,'15/1');
select t.task_is('verbatim copy (uncited) -> whole answer','aCopy','redact_whole_message:pending');
select t.task_is('7-word verbatim run -> whole answer','aSeven','redact_whole_message:pending');
select t.task_is('MISS (documented): paraphrase kept for review','aPara','review_only:awaiting_review');
select t.task_is('MISS (documented): short fact kept for review','aShort','review_only:awaiting_review');
select t.task_is('below threshold (6-word run only): kept for review','aSix','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: phrase also in another doc','aCommon','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: filler-only run','aStop','review_only:awaiting_review');
select t.task_is('cited cut, clean remainder -> cut only','aCutClean','redact_cited_segments:pending');
select t.task_is('cited cut, copied remainder -> escalated to whole','aCutLeak','redact_whole_message:pending');
select t.task_is('multi-document answer with copied tail -> whole','aMulti','redact_whole_message:pending');
select t.task_is('upstream U cut only','U','redact_cited_segments:pending');
select t.task_is('follow-up copying U (text NOT in the document) -> whole','D1','redact_whole_message:pending');
select t.task_is('2nd-step follow-up copying D1 -> whole','D2','redact_whole_message:pending');
select t.task_is('3rd-step benign follow-up -> flagged','D3','review_only:awaiting_review');
select t.task_is('paraphrasing follow-up of U -> flagged','D5','review_only:awaiting_review');
select t.task_is('answer with untainted context -> no task','D4','NO TASK');
select t.task_is('in-flight answer deferred, still unevaluated','aInflight','review_only:pending');
select t.chk('chain depths 0,0,..,1,2,3','postgres',null,$q$select string_agg(distinct depth::text, ',' order by depth::text) from public.redaction_tasks where document_id='{X}'$q$,'0,1,2,3');
select t.chk('overlap counts recorded, no text columns on tasks','postgres',null,$q$select ((select overlap_hits from public.redaction_tasks where message_id='{aCopy}') >= 2)::text||':'||(select count(*) from information_schema.columns where table_name='redaction_tasks' and column_name in ('content','text','excerpt','snippet'))$q$,'true:0');
select t.chk('unexpected overlap counts: aSix=1','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSix}'$q$,'1');
select t.chk('aSeven=2','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSeven}'$q$,'2');
select t.chk('aCommon=0 (shared with Y)','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aCommon}'$q$,'0');
-- retries / interruption
insert into t.kv select 'snap1', t.snap('X');
select t.chk('evaluate again changes nothing','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.chk('begin_forget again: same job','postgres',null,$q$select (public.begin_forget('{X}', '{A}')::text = (select v from t.kv where k='job'))::text$q$,'true');
select t.chk('task table identical after retries','postgres',null,$q$select (t.snap('X') = (select v from t.kv where k='snap1'))::text$q$,'true');
select t.fails('redaction still refused: in-flight answer not compared yet','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.fails('finish refused: unevaluated + pending tasks','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.works('in-flight answer completes (copies the document)','postgres',null,$q$update public.messages set content='Here you go: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.', status='completed' where id='{aInflight}'$q$);
select t.chk('second pass evaluates exactly the deferred answer','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'1');
select t.task_is('in-flight answer now whole','aInflight','redact_whole_message:pending');
select t.chk('16 tasks total','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'16');
select t.chk('A review list = 7 flagged answers (browser view)','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'7');
select t.chk('B review list empty','authenticated','B',$q$select count(*)::text from public.redaction_tasks$q$,'0');

-- ===================== PART 4: redaction, interrupted midway =====================
select t.chk('regression: aMulti has 2 segments + 2 attributions before redaction','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
select t.works('redact aCopy','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('cut U','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), '[removed]')$q$);
select t.works('redact aMulti','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aMulti}'), '{A}', md5((select content from public.messages where id='{aMulti}')), 'IGNORED TEXT')$q$);
select t.chk('whole redaction ignores supplied text (fixed placeholder)','postgres',null,$q$select content from public.messages where id='{aMulti}'$q$,'[Answer removed because it may contain information derived from a deleted source.]');
select t.chk('REGRESSION aMulti: ALL segments gone (both documents)','postgres',null,$q$select count(*)::text from public.message_segments where message_id='{aMulti}'$q$,'0');
select t.chk('REGRESSION aMulti: ALL segment attribution gone (both documents)','postgres',null,$q$select count(*)::text from public.segment_sources where message_id='{aMulti}'$q$,'0');
select t.chk('aMulti: retrieval lineage kept but cited reset','postgres',null,$q$select count(*)||':'||count(*) filter (where cited)||':'||count(distinct document_id) from public.message_sources where message_id='{aMulti}'$q$,'2:0:2');
select t.chk('aMulti marked fully redacted','postgres',null,$q$select fully_redacted::text from public.messages where id='{aMulti}'$q$,'true');
-- crash here: finish must refuse, evaluation must be a no-op, then resume
select t.fails('finish refused mid-way (pending tasks)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('resume: evaluate no-op','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.works('repeat a finished redaction = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('repeat a finished cut = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'DIFFERENT')$q$);
select t.chk('first cut text kept','postgres',null,$q$select content from public.messages where id='{U}'$q$,'[removed]');
select t.works('redact aSeven','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aSeven}'), '{A}')$q$);
select t.works('redact aCutLeak','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutLeak}'), '{A}')$q$);
select t.works('redact aInflight','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aInflight}'), '{A}')$q$);
select t.works('redact D1','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D1}'), '{A}')$q$);
select t.works('redact D2','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D2}'), '{A}')$q$);
select t.fails('cut task needs text','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}')$q$);
select t.works('cut aCutClean (with remap list)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), '[removed] In summary, keep your ledgers tidy.','[]'::jsonb)$q$);
select t.chk('aCutClean segments for X gone, content cut','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aCutClean}')||':'||(select left(content,9) from public.messages where id='{aCutClean}')$q$,'0:[removed]');
select t.fails('system cannot complete a review task','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aPara}'), '{A}')$q$);
select t.chk('pending redactions all done','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and status='pending'$q$,'0');
select t.chk('select_history includes redacted exchange again once done','service_role',null,$q$select (count(*) > 0)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'true');

-- ===================== PART 5: review list actions =====================
insert into t.ids select 'tk_aShort', id from public.redaction_tasks where message_id = t.id('aShort');
insert into t.ids select 'tk_aPara', id from public.redaction_tasks where message_id = t.id('aPara');
insert into t.ids select 'tk_D3', id from public.redaction_tasks where message_id = t.id('D3');
insert into t.ids select 'tk_aCopy', id from public.redaction_tasks where message_id = t.id('aCopy');
select t.fails('B cannot remove A answer','authenticated','B',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('B cannot keep A answer','authenticated','B',$q$select public.review_keep_answer('{tk_aShort}')$q$);
select t.fails('anon cannot call review actions','anon',null,$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('cannot use review action on a finished system task','authenticated','A',$q$select public.review_remove_answer('{tk_aCopy}')$q$);
select t.fails('unknown task id','authenticated','A',$q$select public.review_remove_answer('{nonexistent}')$q$);
select t.works('A one-tap removes aShort','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.works('second tap is a no-op','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.chk('aShort replaced + flagged fully redacted','postgres',null,$q$select (content like '[Answer removed%')||':'||fully_redacted||':'||(select count(*) from public.message_segments where message_id='{aShort}') from public.messages where id='{aShort}'$q$,'true:true:0');
select t.works('A keeps aPara','authenticated','A',$q$select public.review_keep_answer('{tk_aPara}')$q$);
select t.fails('cannot remove after keeping','authenticated','A',$q$select public.review_remove_answer('{tk_aPara}')$q$);
select t.chk('kept answer text untouched','postgres',null,$q$select (content like 'Your notes say%')::text from public.messages where id='{aPara}'$q$,'true');
select t.chk('A review list now 5','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');

-- ===================== PART 6: no document-derived text remains =====================
select t.chk('no SYSTEM-handled answer still contains the document sentence','postgres',null,$q$select count(*)::text from public.messages m where m.content ilike '%zanzibar protocol requires quarterly%'$q$,'0');
select t.chk('no answer contains the elaboration that only appeared in redacted answers','postgres',null,$q$select count(*)::text from public.messages where content ilike '%seventeen step blue folder%' or content ilike '%gnomes of accounting%'$q$,'0');
select t.chk('every remaining verbatim overlap sits in the review list (none elsewhere)','postgres',null,$q$select count(*)::text from public.messages m where public.overlap_hits(m.content,'{X}','{A}','{}',6) >= 1 and not exists (select 1 from public.redaction_tasks r where r.message_id=m.id and r.status in ('awaiting_review','dismissed'))$q$,'0');
select t.chk('active lineage: nothing left pointing at X for system-redacted answers','postgres',null,$q$select count(*)::text from public.segment_sources where document_id='{X}' and message_id in (select message_id from public.redaction_tasks where status='done')$q$,'0');
select t.purge('X');
select t.works('finish_forget (review items do not block it)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('X, chunks and lineage gone','postgres',null,$q$select ((select count(*) from public.documents where id='{X}')+(select count(*) from public.chunks where document_id='{X}')+(select count(*) from public.message_sources where document_id='{X}')+(select count(*) from public.segment_sources where document_id='{X}'))::text$q$,'0');
select t.chk('Y and its chunk intact','postgres',null,$q$select (select count(*) from public.documents where id='{Y}')||':'||(select count(*) from public.chunks where document_id='{Y}')$q$,'1:2');
select t.chk('aMulti Y-lineage row survives','postgres',null,$q$select count(*)::text from public.message_sources where message_id='{aMulti}' and document_id='{Y}'$q$,'1');
select t.chk('aKeep (only Y) untouched','postgres',null,$q$select content from public.messages where id='{aKeep}'$q$,'An unrelated answer about dolphins.');
select t.chk('A review list still 5 after the document is gone','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');
select t.works('A removes flagged follow-up D3 AFTER the document is gone','authenticated','A',$q$select public.review_remove_answer('{tk_D3}')$q$);
select t.chk('review list 4','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'4');
select t.chk('finish_forget twice no-op','postgres',null,$q$select public.finish_forget('{X}', '{A}')::text$q$,'');

-- ===================== PART 7: aggregate report =====================
select t.chk('report row','service_role',null,$q$select answers_affected||'|'||cut_cited_segments||'|'||redacted_whole_retrieved||'|'||redacted_whole_derived||'|'||flagged_total||'|'||flagged_open_retrieved||'|'||flagged_open_derived||'|'||review_removed||'|'||review_kept||'|'||not_yet_evaluated from public.forget_report where document_id='{X}'$q$,'16|2|5|2|7|3|1|2|1|0');
select t.chk('report has no text columns','postgres',null,$q$select count(*)::text from information_schema.columns where table_name='forget_report' and data_type in ('text','character varying','jsonb')$q$,'0');
select t.fails('browser cannot read the report','authenticated','A',$q$select * from public.forget_report$q$);
select t.fails('anon cannot read the report','anon',null,$q$select * from public.forget_report$q$);

-- ===== summary.sql =====
\echo ===== SUMMARY =====
select count(*) filter (where pass) as passed, count(*) filter (where not pass) as failed, count(*) as total from t.results;
\echo ===== FAILURES =====
select n,label,detail from t.results where not pass order by n;

)::uuid as o_doc
              from storage.objects x
             where x.bucket_id = 'vault'
               and x.name ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/(original|extracted)/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.[a-z0-9]{1,8}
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
-- LEGACY SHORTCUT for the pre-existing suites only: marks the Storage step as done without a lease. The new repair suite
-- uses the real mark_storage_purged() with a claimed job instead.
create function t.purge(doc text) returns void language sql as $$ update public.processing_jobs set storage_purged_at = now() where target_id = t.id(doc) and job_type = 'forget' $$;

-- ===== test_policy.sql =====
\set ON_ERROR_STOP off
-- =====================================================================
-- Tiered Forget policy + message_context + history: regression and adversarial tests
-- (run on a fresh DB after 001 + 002 + helpers.sql)
-- =====================================================================
insert into auth.users(id,email) select t.id(n), n||'@x' from unnest(array['A','B']) n;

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

-- ===================== PART 1: history + message_context =====================
select t.works('A conversation for history','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvH}','hist')$q$);
select t.mk_ans('h1','cvH','answer one');
select t.mk_ans('h2','cvH','answer two');
select t.mk_ans('h3','cvH','answer three');
select t.mk_ans('h4','cvH','answer four');
select t.mk_ans('hFail','cvH','broken answer','failed');                    -- reply did not complete: not a complete exchange
insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status,created_at)
  values (t.id('hOrphan'), t.id('A'), t.id('cvH'), null, 'assistant', 'orphan reply', 'completed', clock_timestamp()); -- parent deleted: not an exchange
select t.works('new question Q','authenticated','A',$q$insert into public.messages(id,conversation_id,role,content,retrieval_scope) values ('{hQ}','{cvH}','user','next question','vault')$q$);
select t.chk('default history = last 2 complete exchanges (h3,h4), in order','service_role',null,
  $q$select string_agg(left(content,12), ' | ' order by "position") from public.select_history('{hQ}') h join public.messages m on m.id = h.message_id$q$,
  'question for | answer three | question for | answer four');
select t.chk('history rows = 4 with positions 1..4','service_role',null,$q$select count(*)||':'||min("position")||'-'||max("position") from public.select_history('{hQ}')$q$,'4:1-4');
select t.chk('explicit limit 3','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 3)$q$,'6');
select t.chk('limit 0 returns nothing','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 0)$q$,'0');
select t.chk('failed/orphan exchanges never appear','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 10) where message_id in ('{hFail}','{hFail_q}','{hOrphan}')$q$,'0');
select t.works('A raises the limit to 3 (configurable)','authenticated','A',$q$update public.conversations set history_exchanges = 3 where id='{cvH}'$q$);
select t.chk('default now follows the conversation setting','service_role',null,$q$select count(*)::text from public.select_history('{hQ}')$q$,'6');
select t.fails('limit above 10 rejected','authenticated','A',$q$update public.conversations set history_exchanges = 11 where id='{cvH}'$q$);
select t.fails('negative limit rejected','authenticated','A',$q$update public.conversations set history_exchanges = -1 where id='{cvH}'$q$);
select t.works('B cannot change A history limit (silent no-op)','authenticated','B',$q$update public.conversations set history_exchanges = 0 where id='{cvH}'$q$);
select t.chk('A limit unchanged','service_role',null,$q$select history_exchanges::text from public.conversations where id='{cvH}'$q$,'3');
-- independence from retrieval scope and retrieved passages
select t.works('doc + passages for scope test','service_role',null,$q$select 1$q$);
select t.mk_doc('dH','A','e');
select t.mk_chunk('cH1','dH',0,'some retrieved passage');
select t.mk_src('sH1','h4','cH1',true);
select t.works('change Q scope to workspace-less value','service_role',null,$q$update public.messages set retrieval_scope='workspace' where id='{hQ}'$q$);
select t.chk('history unchanged by scope and retrieved passages','service_role',null,$q$select string_agg(message_id::text, ',' order by "position")  from public.select_history('{hQ}')$q$,
  (select string_agg(t.id(x)::text, ',' order by o) from unnest(array['h2_q','h2','h3_q','h3','h4_q','h4']) with ordinality u(x,o)));
-- message_context
select t.works('answer for Q (processing)','service_role',null,$q$insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status) values ('{hA}','{A}','{cvH}','{hQ}','assistant','','processing')$q$);
select t.works('record the prompt context','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 context rows, prompt order kept','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('recording the identical list again is a no-op','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('still 4 rows','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'4');
-- CHANGED ASSERTION (was: a different list was silently ignored). Now: while the answer is still processing a different list
-- REPLACES the old one atomically; positions restart at 0.
select t.works('different list while processing replaces it','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}']::uuid[])$q$);
select t.chk('replaced: 2 rows, positions 0,1','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'2:0,1');
select t.works('restore the original 4-entry list','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 rows again, positions 0..3','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('B conversation + answer','service_role',null,$q$with c as (insert into public.conversations(id,owner_id) values ('{cvHB}','{B}') returning 1) select 1$q$);
select t.mk_ans('bAns','cvHB','b answer');
select t.fails('context from another conversation','service_role',null,$q$select public.record_message_context('{hA}', array['{bAns}']::uuid[])$q$);
select t.fails('context row with mismatched owner','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{h1}','{cvH}','{B}',9)$q$);
select t.fails('context recorded for a USER message','service_role',null,$q$select public.record_message_context('{hQ}', array['{h1}']::uuid[])$q$);
select t.fails('context newer than the answer','service_role',null,$q$select public.record_message_context('{h1}', array['{h4}']::uuid[])$q$);
select t.fails('message cannot be its own context','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{hA}','{cvH}','{A}',8)$q$);
select t.fails('browser cannot read message_context','authenticated','A',$q$select count(*) from public.message_context$q$);
select t.fails('browser cannot write message_context','authenticated','A',$q$insert into public.message_context(message_id,context_message_id,conversation_id,position) values ('{hA}','{h1}','{cvH}',7)$q$);
select t.fails('browser cannot call record_message_context','authenticated','A',$q$select public.record_message_context('{hA}', array['{h1}']::uuid[])$q$);
select t.fails('browser cannot call select_history','authenticated','A',$q$select * from public.select_history('{hQ}')$q$);
select t.works('deleting a context message removes only its row','service_role',null,$q$delete from public.messages where id='{h3}'$q$);
select t.chk('3 context rows remain','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'3');
select t.works('deleting the answer removes its context','service_role',null,$q$delete from public.messages where id='{hA}'$q$);
select t.chk('no context rows left','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'0');
select t.fails('overlap_hits is internal (service role cannot call)','service_role',null,$q$select public.overlap_hits('x y z a b c d', '{dH}', '{A}')$q$);

-- ===================== PART 2: Forget fixture =====================
select t.works('A conversation cvP','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvP}','policy')$q$);
select t.mk_doc('X','A','1'); select t.mk_doc('Y','A','2');
select t.mk_chunk('cX1','X',0,'the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing');
select t.mk_chunk('cX2','X',1,'project nightingale budget approved at four million two hundred thousand pesos');
select t.mk_chunk('cX3','X',2,'once upon a time in a land far away the auditors gathered');
select t.mk_chunk('cX4','X',3,'of the and in to it is a an the');
select t.mk_chunk('cY1','Y',0,'once upon a time in a land far away there lived a dragon who loved spreadsheets');
select t.mk_chunk('cY2','Y',1,'yangtze river dolphins prefer calm brackish estuaries during spring migration');

select t.mk_ans('aCopy','cvP','According to your notes, the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing, so plan ahead.');
select t.mk_src('s_aCopy','aCopy','cX1',false);
select t.mk_ans('aPara','cvP','Your notes say that reconciling ledger entries every quarter is mandatory prior to a signature under the zanzibar procedure.');
select t.mk_src('s_aPara','aPara','cX1',false);
select t.mk_ans('aShort','cvP','The nightingale budget was four million.');
select t.mk_src('s_aShort','aShort','cX2',false);
select t.mk_ans('aSix','cvP','Note: project nightingale budget approved at four, as I said.');
select t.mk_src('s_aSix','aSix','cX2',false);
select t.mk_ans('aSeven','cvP','Note: project nightingale budget approved at four million, as I said.');
select t.mk_src('s_aSeven','aSeven','cX2',false);
select t.mk_ans('aCommon','cvP','Once upon a time in a land far away, as the saying goes, accountants reconcile.');
select t.mk_src('s_aCommon','aCommon','cX3',false);
select t.mk_ans('aStop','cvP','of the and in to it is a an the, plainly');
select t.mk_src('s_aStop','aStop','cX4',false);
select t.mk_ans('aCutClean','cvP','Quarterly reconciliation is required. In summary, keep your ledgers tidy.');
select t.mk_src('s_aCutClean','aCutClean','cX1',true);
select t.mk_seg('g_aCutClean','aCutClean','Quarterly reconciliation is required.',array['s_aCutClean']);
select t.mk_ans('aCutLeak','cvP','Quarterly reconciliation is required. Remember: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aCutLeak','aCutLeak','cX1',true);
select t.mk_seg('g_aCutLeak','aCutLeak','Quarterly reconciliation is required.',array['s_aCutLeak']);
select t.mk_ans('aMulti','cvP','Quarterly reconciliation is required. Dolphins prefer calm brackish estuaries during spring migration. Also the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aMultiX','aMulti','cX1',true); select t.mk_src('s_aMultiY','aMulti','cY2',true);
select t.mk_seg('g_aMultiX','aMulti','Quarterly reconciliation is required.',array['s_aMultiX']);
select t.mk_seg('g_aMultiY','aMulti','Dolphins prefer calm brackish estuaries during spring migration.',array['s_aMultiY']);
select t.mk_ans('U','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.');
select t.mk_src('s_U','U','cX1',true);
select t.mk_seg('g_U','U','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.',array['s_U']);
select t.mk_ans('D1','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle. Meanwhile the gnomes of accounting audit every folder thoroughly.');
select t.mk_ctx('D1',array['U_q','U']);
select t.mk_ans('D2','cvP','As noted, the gnomes of accounting audit every folder thoroughly every single day.');
select t.mk_ctx('D2',array['D1_q','D1']);
select t.mk_ans('D3','cvP','Thanks. Anything else about spreadsheets?');
select t.mk_ctx('D3',array['D2_q','D2']);
select t.mk_ans('D5','cvP','Folders get rotated seventeen times by auditors every fiscal period.');
select t.mk_ctx('D5',array['U_q','U']);
select t.mk_ans('aKeep','cvP','An unrelated answer about dolphins.');
select t.mk_src('s_aKeep','aKeep','cY2',true);
select t.mk_ans('D4','cvP','Follow-up on the unrelated answer.');
select t.mk_ctx('D4',array['aKeep_q','aKeep']);
select t.mk_ans('aInflight','cvP','','processing');
select t.mk_src('s_aInflight','aInflight','cX1',false);
select t.mk_ans('aPrev','cvP','[Answer removed because it may contain information derived from a deleted source.]');
select t.mk_src('s_aPrev','aPrev','cX1',false);
update public.messages set fully_redacted = true where id = t.id('aPrev');

select t.chk('fixture: aMulti has 2 segments and 2 attributions','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
insert into t.kv select 'job', public.begin_forget(t.id('X'), t.id('A'))::text;
select t.chk('12 retrieved tasks (already-redacted answer skipped)','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'12');
select t.task_is('aPrev has no task','aPrev','NO TASK');
select t.task_is('provisional: aCopy review','aCopy','review_only:pending');
select t.task_is('provisional: aCutClean cut','aCutClean','redact_cited_segments:pending');
select t.chk('nothing evaluated yet','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and evaluated_at is not null$q$,'0');
select t.fails('redaction refused before evaluation (cut task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), 'x')$q$);
select t.fails('redaction refused before evaluation (whole task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'x')$q$);
select t.chk('originals intact before evaluation','postgres',null,$q$select count(*)::text from public.messages where content ilike '%zanzibar protocol requires quarterly%'$q$,'3');

-- a new answer generated mid-Forget must not use a pending-redaction answer as context
select t.mk_ans('aLate','cvP','a late answer','processing');
select t.fails('mid-Forget: pending answer rejected as context','service_role',null,$q$select public.record_message_context('{aLate}', array['{U}']::uuid[])$q$);
select t.chk('mid-Forget: select_history skips pending-redaction exchange','service_role',null,$q$select count(*)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'0');

-- ===================== PART 3: evaluation outcomes =====================
insert into t.kv select 'eval1', public.evaluate_forget(t.id('X'), t.id('A'))::text;
select t.chk('first pass: 15 evaluated, 1 deferred (in flight)','postgres',null,$q$select (v::jsonb->>'evaluated')||'/'||(v::jsonb->>'deferred') from t.kv where k='eval1'$q$,'15/1');
select t.task_is('verbatim copy (uncited) -> whole answer','aCopy','redact_whole_message:pending');
select t.task_is('7-word verbatim run -> whole answer','aSeven','redact_whole_message:pending');
select t.task_is('MISS (documented): paraphrase kept for review','aPara','review_only:awaiting_review');
select t.task_is('MISS (documented): short fact kept for review','aShort','review_only:awaiting_review');
select t.task_is('below threshold (6-word run only): kept for review','aSix','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: phrase also in another doc','aCommon','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: filler-only run','aStop','review_only:awaiting_review');
select t.task_is('cited cut, clean remainder -> cut only','aCutClean','redact_cited_segments:pending');
select t.task_is('cited cut, copied remainder -> escalated to whole','aCutLeak','redact_whole_message:pending');
select t.task_is('multi-document answer with copied tail -> whole','aMulti','redact_whole_message:pending');
select t.task_is('upstream U cut only','U','redact_cited_segments:pending');
select t.task_is('follow-up copying U (text NOT in the document) -> whole','D1','redact_whole_message:pending');
select t.task_is('2nd-step follow-up copying D1 -> whole','D2','redact_whole_message:pending');
select t.task_is('3rd-step benign follow-up -> flagged','D3','review_only:awaiting_review');
select t.task_is('paraphrasing follow-up of U -> flagged','D5','review_only:awaiting_review');
select t.task_is('answer with untainted context -> no task','D4','NO TASK');
select t.task_is('in-flight answer deferred, still unevaluated','aInflight','review_only:pending');
select t.chk('chain depths 0,0,..,1,2,3','postgres',null,$q$select string_agg(distinct depth::text, ',' order by depth::text) from public.redaction_tasks where document_id='{X}'$q$,'0,1,2,3');
select t.chk('overlap counts recorded, no text columns on tasks','postgres',null,$q$select ((select overlap_hits from public.redaction_tasks where message_id='{aCopy}') >= 2)::text||':'||(select count(*) from information_schema.columns where table_name='redaction_tasks' and column_name in ('content','text','excerpt','snippet'))$q$,'true:0');
select t.chk('unexpected overlap counts: aSix=1','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSix}'$q$,'1');
select t.chk('aSeven=2','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSeven}'$q$,'2');
select t.chk('aCommon=0 (shared with Y)','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aCommon}'$q$,'0');
-- retries / interruption
insert into t.kv select 'snap1', t.snap('X');
select t.chk('evaluate again changes nothing','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.chk('begin_forget again: same job','postgres',null,$q$select (public.begin_forget('{X}', '{A}')::text = (select v from t.kv where k='job'))::text$q$,'true');
select t.chk('task table identical after retries','postgres',null,$q$select (t.snap('X') = (select v from t.kv where k='snap1'))::text$q$,'true');
select t.fails('redaction still refused: in-flight answer not compared yet','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.fails('finish refused: unevaluated + pending tasks','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.works('in-flight answer completes (copies the document)','postgres',null,$q$update public.messages set content='Here you go: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.', status='completed' where id='{aInflight}'$q$);
select t.chk('second pass evaluates exactly the deferred answer','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'1');
select t.task_is('in-flight answer now whole','aInflight','redact_whole_message:pending');
select t.chk('16 tasks total','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'16');
select t.chk('A review list = 7 flagged answers (browser view)','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'7');
select t.chk('B review list empty','authenticated','B',$q$select count(*)::text from public.redaction_tasks$q$,'0');

-- ===================== PART 4: redaction, interrupted midway =====================
select t.chk('regression: aMulti has 2 segments + 2 attributions before redaction','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
select t.works('redact aCopy','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('cut U','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), '[removed]')$q$);
select t.works('redact aMulti','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aMulti}'), '{A}', md5((select content from public.messages where id='{aMulti}')), 'IGNORED TEXT')$q$);
select t.chk('whole redaction ignores supplied text (fixed placeholder)','postgres',null,$q$select content from public.messages where id='{aMulti}'$q$,'[Answer removed because it may contain information derived from a deleted source.]');
select t.chk('REGRESSION aMulti: ALL segments gone (both documents)','postgres',null,$q$select count(*)::text from public.message_segments where message_id='{aMulti}'$q$,'0');
select t.chk('REGRESSION aMulti: ALL segment attribution gone (both documents)','postgres',null,$q$select count(*)::text from public.segment_sources where message_id='{aMulti}'$q$,'0');
select t.chk('aMulti: retrieval lineage kept but cited reset','postgres',null,$q$select count(*)||':'||count(*) filter (where cited)||':'||count(distinct document_id) from public.message_sources where message_id='{aMulti}'$q$,'2:0:2');
select t.chk('aMulti marked fully redacted','postgres',null,$q$select fully_redacted::text from public.messages where id='{aMulti}'$q$,'true');
-- crash here: finish must refuse, evaluation must be a no-op, then resume
select t.fails('finish refused mid-way (pending tasks)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('resume: evaluate no-op','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.works('repeat a finished redaction = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('repeat a finished cut = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'DIFFERENT')$q$);
select t.chk('first cut text kept','postgres',null,$q$select content from public.messages where id='{U}'$q$,'[removed]');
select t.works('redact aSeven','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aSeven}'), '{A}')$q$);
select t.works('redact aCutLeak','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutLeak}'), '{A}')$q$);
select t.works('redact aInflight','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aInflight}'), '{A}')$q$);
select t.works('redact D1','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D1}'), '{A}')$q$);
select t.works('redact D2','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D2}'), '{A}')$q$);
select t.fails('cut task needs text','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}')$q$);
select t.works('cut aCutClean (with remap list)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), '[removed] In summary, keep your ledgers tidy.','[]'::jsonb)$q$);
select t.chk('aCutClean segments for X gone, content cut','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aCutClean}')||':'||(select left(content,9) from public.messages where id='{aCutClean}')$q$,'0:[removed]');
select t.fails('system cannot complete a review task','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aPara}'), '{A}')$q$);
select t.chk('pending redactions all done','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and status='pending'$q$,'0');
select t.chk('select_history includes redacted exchange again once done','service_role',null,$q$select (count(*) > 0)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'true');

-- ===================== PART 5: review list actions =====================
insert into t.ids select 'tk_aShort', id from public.redaction_tasks where message_id = t.id('aShort');
insert into t.ids select 'tk_aPara', id from public.redaction_tasks where message_id = t.id('aPara');
insert into t.ids select 'tk_D3', id from public.redaction_tasks where message_id = t.id('D3');
insert into t.ids select 'tk_aCopy', id from public.redaction_tasks where message_id = t.id('aCopy');
select t.fails('B cannot remove A answer','authenticated','B',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('B cannot keep A answer','authenticated','B',$q$select public.review_keep_answer('{tk_aShort}')$q$);
select t.fails('anon cannot call review actions','anon',null,$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('cannot use review action on a finished system task','authenticated','A',$q$select public.review_remove_answer('{tk_aCopy}')$q$);
select t.fails('unknown task id','authenticated','A',$q$select public.review_remove_answer('{nonexistent}')$q$);
select t.works('A one-tap removes aShort','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.works('second tap is a no-op','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.chk('aShort replaced + flagged fully redacted','postgres',null,$q$select (content like '[Answer removed%')||':'||fully_redacted||':'||(select count(*) from public.message_segments where message_id='{aShort}') from public.messages where id='{aShort}'$q$,'true:true:0');
select t.works('A keeps aPara','authenticated','A',$q$select public.review_keep_answer('{tk_aPara}')$q$);
select t.fails('cannot remove after keeping','authenticated','A',$q$select public.review_remove_answer('{tk_aPara}')$q$);
select t.chk('kept answer text untouched','postgres',null,$q$select (content like 'Your notes say%')::text from public.messages where id='{aPara}'$q$,'true');
select t.chk('A review list now 5','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');

-- ===================== PART 6: no document-derived text remains =====================
select t.chk('no SYSTEM-handled answer still contains the document sentence','postgres',null,$q$select count(*)::text from public.messages m where m.content ilike '%zanzibar protocol requires quarterly%'$q$,'0');
select t.chk('no answer contains the elaboration that only appeared in redacted answers','postgres',null,$q$select count(*)::text from public.messages where content ilike '%seventeen step blue folder%' or content ilike '%gnomes of accounting%'$q$,'0');
select t.chk('every remaining verbatim overlap sits in the review list (none elsewhere)','postgres',null,$q$select count(*)::text from public.messages m where public.overlap_hits(m.content,'{X}','{A}','{}',6) >= 1 and not exists (select 1 from public.redaction_tasks r where r.message_id=m.id and r.status in ('awaiting_review','dismissed'))$q$,'0');
select t.chk('active lineage: nothing left pointing at X for system-redacted answers','postgres',null,$q$select count(*)::text from public.segment_sources where document_id='{X}' and message_id in (select message_id from public.redaction_tasks where status='done')$q$,'0');
select t.purge('X');
select t.works('finish_forget (review items do not block it)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('X, chunks and lineage gone','postgres',null,$q$select ((select count(*) from public.documents where id='{X}')+(select count(*) from public.chunks where document_id='{X}')+(select count(*) from public.message_sources where document_id='{X}')+(select count(*) from public.segment_sources where document_id='{X}'))::text$q$,'0');
select t.chk('Y and its chunk intact','postgres',null,$q$select (select count(*) from public.documents where id='{Y}')||':'||(select count(*) from public.chunks where document_id='{Y}')$q$,'1:2');
select t.chk('aMulti Y-lineage row survives','postgres',null,$q$select count(*)::text from public.message_sources where message_id='{aMulti}' and document_id='{Y}'$q$,'1');
select t.chk('aKeep (only Y) untouched','postgres',null,$q$select content from public.messages where id='{aKeep}'$q$,'An unrelated answer about dolphins.');
select t.chk('A review list still 5 after the document is gone','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');
select t.works('A removes flagged follow-up D3 AFTER the document is gone','authenticated','A',$q$select public.review_remove_answer('{tk_D3}')$q$);
select t.chk('review list 4','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'4');
select t.chk('finish_forget twice no-op','postgres',null,$q$select public.finish_forget('{X}', '{A}')::text$q$,'');

-- ===================== PART 7: aggregate report =====================
select t.chk('report row','service_role',null,$q$select answers_affected||'|'||cut_cited_segments||'|'||redacted_whole_retrieved||'|'||redacted_whole_derived||'|'||flagged_total||'|'||flagged_open_retrieved||'|'||flagged_open_derived||'|'||review_removed||'|'||review_kept||'|'||not_yet_evaluated from public.forget_report where document_id='{X}'$q$,'16|2|5|2|7|3|1|2|1|0');
select t.chk('report has no text columns','postgres',null,$q$select count(*)::text from information_schema.columns where table_name='forget_report' and data_type in ('text','character varying','jsonb')$q$,'0');
select t.fails('browser cannot read the report','authenticated','A',$q$select * from public.forget_report$q$);
select t.fails('anon cannot read the report','anon',null,$q$select * from public.forget_report$q$);

-- ===== summary.sql =====
\echo ===== SUMMARY =====
select count(*) filter (where pass) as passed, count(*) filter (where not pass) as failed, count(*) as total from t.results;
\echo ===== FAILURES =====
select n,label,detail from t.results where not pass order by n;


               and x.created_at < now() - p_min_age) o
     where not exists (select 1 from public.documents d where d.id = o.o_doc and d.owner_id = o.o_owner)
     order by o.created_at, o.name
     limit p_limit;
end $;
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
-- LEGACY SHORTCUT for the pre-existing suites only: marks the Storage step as done without a lease. The new repair suite
-- uses the real mark_storage_purged() with a claimed job instead.
create function t.purge(doc text) returns void language sql as $$ update public.processing_jobs set storage_purged_at = now() where target_id = t.id(doc) and job_type = 'forget' $$;

-- ===== test_policy.sql =====
\set ON_ERROR_STOP off
-- =====================================================================
-- Tiered Forget policy + message_context + history: regression and adversarial tests
-- (run on a fresh DB after 001 + 002 + helpers.sql)
-- =====================================================================
insert into auth.users(id,email) select t.id(n), n||'@x' from unnest(array['A','B']) n;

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

-- ===================== PART 1: history + message_context =====================
select t.works('A conversation for history','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvH}','hist')$q$);
select t.mk_ans('h1','cvH','answer one');
select t.mk_ans('h2','cvH','answer two');
select t.mk_ans('h3','cvH','answer three');
select t.mk_ans('h4','cvH','answer four');
select t.mk_ans('hFail','cvH','broken answer','failed');                    -- reply did not complete: not a complete exchange
insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status,created_at)
  values (t.id('hOrphan'), t.id('A'), t.id('cvH'), null, 'assistant', 'orphan reply', 'completed', clock_timestamp()); -- parent deleted: not an exchange
select t.works('new question Q','authenticated','A',$q$insert into public.messages(id,conversation_id,role,content,retrieval_scope) values ('{hQ}','{cvH}','user','next question','vault')$q$);
select t.chk('default history = last 2 complete exchanges (h3,h4), in order','service_role',null,
  $q$select string_agg(left(content,12), ' | ' order by "position") from public.select_history('{hQ}') h join public.messages m on m.id = h.message_id$q$,
  'question for | answer three | question for | answer four');
select t.chk('history rows = 4 with positions 1..4','service_role',null,$q$select count(*)||':'||min("position")||'-'||max("position") from public.select_history('{hQ}')$q$,'4:1-4');
select t.chk('explicit limit 3','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 3)$q$,'6');
select t.chk('limit 0 returns nothing','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 0)$q$,'0');
select t.chk('failed/orphan exchanges never appear','service_role',null,$q$select count(*)::text from public.select_history('{hQ}', 10) where message_id in ('{hFail}','{hFail_q}','{hOrphan}')$q$,'0');
select t.works('A raises the limit to 3 (configurable)','authenticated','A',$q$update public.conversations set history_exchanges = 3 where id='{cvH}'$q$);
select t.chk('default now follows the conversation setting','service_role',null,$q$select count(*)::text from public.select_history('{hQ}')$q$,'6');
select t.fails('limit above 10 rejected','authenticated','A',$q$update public.conversations set history_exchanges = 11 where id='{cvH}'$q$);
select t.fails('negative limit rejected','authenticated','A',$q$update public.conversations set history_exchanges = -1 where id='{cvH}'$q$);
select t.works('B cannot change A history limit (silent no-op)','authenticated','B',$q$update public.conversations set history_exchanges = 0 where id='{cvH}'$q$);
select t.chk('A limit unchanged','service_role',null,$q$select history_exchanges::text from public.conversations where id='{cvH}'$q$,'3');
-- independence from retrieval scope and retrieved passages
select t.works('doc + passages for scope test','service_role',null,$q$select 1$q$);
select t.mk_doc('dH','A','e');
select t.mk_chunk('cH1','dH',0,'some retrieved passage');
select t.mk_src('sH1','h4','cH1',true);
select t.works('change Q scope to workspace-less value','service_role',null,$q$update public.messages set retrieval_scope='workspace' where id='{hQ}'$q$);
select t.chk('history unchanged by scope and retrieved passages','service_role',null,$q$select string_agg(message_id::text, ',' order by "position")  from public.select_history('{hQ}')$q$,
  (select string_agg(t.id(x)::text, ',' order by o) from unnest(array['h2_q','h2','h3_q','h3','h4_q','h4']) with ordinality u(x,o)));
-- message_context
select t.works('answer for Q (processing)','service_role',null,$q$insert into public.messages(id,owner_id,conversation_id,in_reply_to,role,content,status) values ('{hA}','{A}','{cvH}','{hQ}','assistant','','processing')$q$);
select t.works('record the prompt context','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 context rows, prompt order kept','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('recording the identical list again is a no-op','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('still 4 rows','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'4');
-- CHANGED ASSERTION (was: a different list was silently ignored). Now: while the answer is still processing a different list
-- REPLACES the old one atomically; positions restart at 0.
select t.works('different list while processing replaces it','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}']::uuid[])$q$);
select t.chk('replaced: 2 rows, positions 0,1','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'2:0,1');
select t.works('restore the original 4-entry list','service_role',null,$q$select public.record_message_context('{hA}', array['{h3_q}','{h3}','{h4_q}','{h4}']::uuid[])$q$);
select t.chk('4 rows again, positions 0..3','service_role',null,$q$select count(*)||':'||string_agg("position"::text, ',' order by "position") from public.message_context where message_id='{hA}'$q$,'4:0,1,2,3');
select t.works('B conversation + answer','service_role',null,$q$with c as (insert into public.conversations(id,owner_id) values ('{cvHB}','{B}') returning 1) select 1$q$);
select t.mk_ans('bAns','cvHB','b answer');
select t.fails('context from another conversation','service_role',null,$q$select public.record_message_context('{hA}', array['{bAns}']::uuid[])$q$);
select t.fails('context row with mismatched owner','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{h1}','{cvH}','{B}',9)$q$);
select t.fails('context recorded for a USER message','service_role',null,$q$select public.record_message_context('{hQ}', array['{h1}']::uuid[])$q$);
select t.fails('context newer than the answer','service_role',null,$q$select public.record_message_context('{h1}', array['{h4}']::uuid[])$q$);
select t.fails('message cannot be its own context','service_role',null,$q$insert into public.message_context(message_id,context_message_id,conversation_id,owner_id,position) values ('{hA}','{hA}','{cvH}','{A}',8)$q$);
select t.fails('browser cannot read message_context','authenticated','A',$q$select count(*) from public.message_context$q$);
select t.fails('browser cannot write message_context','authenticated','A',$q$insert into public.message_context(message_id,context_message_id,conversation_id,position) values ('{hA}','{h1}','{cvH}',7)$q$);
select t.fails('browser cannot call record_message_context','authenticated','A',$q$select public.record_message_context('{hA}', array['{h1}']::uuid[])$q$);
select t.fails('browser cannot call select_history','authenticated','A',$q$select * from public.select_history('{hQ}')$q$);
select t.works('deleting a context message removes only its row','service_role',null,$q$delete from public.messages where id='{h3}'$q$);
select t.chk('3 context rows remain','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'3');
select t.works('deleting the answer removes its context','service_role',null,$q$delete from public.messages where id='{hA}'$q$);
select t.chk('no context rows left','service_role',null,$q$select count(*)::text from public.message_context where message_id='{hA}'$q$,'0');
select t.fails('overlap_hits is internal (service role cannot call)','service_role',null,$q$select public.overlap_hits('x y z a b c d', '{dH}', '{A}')$q$);

-- ===================== PART 2: Forget fixture =====================
select t.works('A conversation cvP','authenticated','A',$q$insert into public.conversations(id,title) values ('{cvP}','policy')$q$);
select t.mk_doc('X','A','1'); select t.mk_doc('Y','A','2');
select t.mk_chunk('cX1','X',0,'the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing');
select t.mk_chunk('cX2','X',1,'project nightingale budget approved at four million two hundred thousand pesos');
select t.mk_chunk('cX3','X',2,'once upon a time in a land far away the auditors gathered');
select t.mk_chunk('cX4','X',3,'of the and in to it is a an the');
select t.mk_chunk('cY1','Y',0,'once upon a time in a land far away there lived a dragon who loved spreadsheets');
select t.mk_chunk('cY2','Y',1,'yangtze river dolphins prefer calm brackish estuaries during spring migration');

select t.mk_ans('aCopy','cvP','According to your notes, the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing, so plan ahead.');
select t.mk_src('s_aCopy','aCopy','cX1',false);
select t.mk_ans('aPara','cvP','Your notes say that reconciling ledger entries every quarter is mandatory prior to a signature under the zanzibar procedure.');
select t.mk_src('s_aPara','aPara','cX1',false);
select t.mk_ans('aShort','cvP','The nightingale budget was four million.');
select t.mk_src('s_aShort','aShort','cX2',false);
select t.mk_ans('aSix','cvP','Note: project nightingale budget approved at four, as I said.');
select t.mk_src('s_aSix','aSix','cX2',false);
select t.mk_ans('aSeven','cvP','Note: project nightingale budget approved at four million, as I said.');
select t.mk_src('s_aSeven','aSeven','cX2',false);
select t.mk_ans('aCommon','cvP','Once upon a time in a land far away, as the saying goes, accountants reconcile.');
select t.mk_src('s_aCommon','aCommon','cX3',false);
select t.mk_ans('aStop','cvP','of the and in to it is a an the, plainly');
select t.mk_src('s_aStop','aStop','cX4',false);
select t.mk_ans('aCutClean','cvP','Quarterly reconciliation is required. In summary, keep your ledgers tidy.');
select t.mk_src('s_aCutClean','aCutClean','cX1',true);
select t.mk_seg('g_aCutClean','aCutClean','Quarterly reconciliation is required.',array['s_aCutClean']);
select t.mk_ans('aCutLeak','cvP','Quarterly reconciliation is required. Remember: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aCutLeak','aCutLeak','cX1',true);
select t.mk_seg('g_aCutLeak','aCutLeak','Quarterly reconciliation is required.',array['s_aCutLeak']);
select t.mk_ans('aMulti','cvP','Quarterly reconciliation is required. Dolphins prefer calm brackish estuaries during spring migration. Also the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.');
select t.mk_src('s_aMultiX','aMulti','cX1',true); select t.mk_src('s_aMultiY','aMulti','cY2',true);
select t.mk_seg('g_aMultiX','aMulti','Quarterly reconciliation is required.',array['s_aMultiX']);
select t.mk_seg('g_aMultiY','aMulti','Dolphins prefer calm brackish estuaries during spring migration.',array['s_aMultiY']);
select t.mk_ans('U','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.');
select t.mk_src('s_U','U','cX1',true);
select t.mk_seg('g_U','U','The auditors insist on a seventeen step blue folder rotation each fiscal cycle.',array['s_U']);
select t.mk_ans('D1','cvP','The auditors insist on a seventeen step blue folder rotation each fiscal cycle. Meanwhile the gnomes of accounting audit every folder thoroughly.');
select t.mk_ctx('D1',array['U_q','U']);
select t.mk_ans('D2','cvP','As noted, the gnomes of accounting audit every folder thoroughly every single day.');
select t.mk_ctx('D2',array['D1_q','D1']);
select t.mk_ans('D3','cvP','Thanks. Anything else about spreadsheets?');
select t.mk_ctx('D3',array['D2_q','D2']);
select t.mk_ans('D5','cvP','Folders get rotated seventeen times by auditors every fiscal period.');
select t.mk_ctx('D5',array['U_q','U']);
select t.mk_ans('aKeep','cvP','An unrelated answer about dolphins.');
select t.mk_src('s_aKeep','aKeep','cY2',true);
select t.mk_ans('D4','cvP','Follow-up on the unrelated answer.');
select t.mk_ctx('D4',array['aKeep_q','aKeep']);
select t.mk_ans('aInflight','cvP','','processing');
select t.mk_src('s_aInflight','aInflight','cX1',false);
select t.mk_ans('aPrev','cvP','[Answer removed because it may contain information derived from a deleted source.]');
select t.mk_src('s_aPrev','aPrev','cX1',false);
update public.messages set fully_redacted = true where id = t.id('aPrev');

select t.chk('fixture: aMulti has 2 segments and 2 attributions','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
insert into t.kv select 'job', public.begin_forget(t.id('X'), t.id('A'))::text;
select t.chk('12 retrieved tasks (already-redacted answer skipped)','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'12');
select t.task_is('aPrev has no task','aPrev','NO TASK');
select t.task_is('provisional: aCopy review','aCopy','review_only:pending');
select t.task_is('provisional: aCutClean cut','aCutClean','redact_cited_segments:pending');
select t.chk('nothing evaluated yet','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and evaluated_at is not null$q$,'0');
select t.fails('redaction refused before evaluation (cut task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), 'x')$q$);
select t.fails('redaction refused before evaluation (whole task)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'x')$q$);
select t.chk('originals intact before evaluation','postgres',null,$q$select count(*)::text from public.messages where content ilike '%zanzibar protocol requires quarterly%'$q$,'3');

-- a new answer generated mid-Forget must not use a pending-redaction answer as context
select t.mk_ans('aLate','cvP','a late answer','processing');
select t.fails('mid-Forget: pending answer rejected as context','service_role',null,$q$select public.record_message_context('{aLate}', array['{U}']::uuid[])$q$);
select t.chk('mid-Forget: select_history skips pending-redaction exchange','service_role',null,$q$select count(*)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'0');

-- ===================== PART 3: evaluation outcomes =====================
insert into t.kv select 'eval1', public.evaluate_forget(t.id('X'), t.id('A'))::text;
select t.chk('first pass: 15 evaluated, 1 deferred (in flight)','postgres',null,$q$select (v::jsonb->>'evaluated')||'/'||(v::jsonb->>'deferred') from t.kv where k='eval1'$q$,'15/1');
select t.task_is('verbatim copy (uncited) -> whole answer','aCopy','redact_whole_message:pending');
select t.task_is('7-word verbatim run -> whole answer','aSeven','redact_whole_message:pending');
select t.task_is('MISS (documented): paraphrase kept for review','aPara','review_only:awaiting_review');
select t.task_is('MISS (documented): short fact kept for review','aShort','review_only:awaiting_review');
select t.task_is('below threshold (6-word run only): kept for review','aSix','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: phrase also in another doc','aCommon','review_only:awaiting_review');
select t.task_is('FALSE POSITIVE guard: filler-only run','aStop','review_only:awaiting_review');
select t.task_is('cited cut, clean remainder -> cut only','aCutClean','redact_cited_segments:pending');
select t.task_is('cited cut, copied remainder -> escalated to whole','aCutLeak','redact_whole_message:pending');
select t.task_is('multi-document answer with copied tail -> whole','aMulti','redact_whole_message:pending');
select t.task_is('upstream U cut only','U','redact_cited_segments:pending');
select t.task_is('follow-up copying U (text NOT in the document) -> whole','D1','redact_whole_message:pending');
select t.task_is('2nd-step follow-up copying D1 -> whole','D2','redact_whole_message:pending');
select t.task_is('3rd-step benign follow-up -> flagged','D3','review_only:awaiting_review');
select t.task_is('paraphrasing follow-up of U -> flagged','D5','review_only:awaiting_review');
select t.task_is('answer with untainted context -> no task','D4','NO TASK');
select t.task_is('in-flight answer deferred, still unevaluated','aInflight','review_only:pending');
select t.chk('chain depths 0,0,..,1,2,3','postgres',null,$q$select string_agg(distinct depth::text, ',' order by depth::text) from public.redaction_tasks where document_id='{X}'$q$,'0,1,2,3');
select t.chk('overlap counts recorded, no text columns on tasks','postgres',null,$q$select ((select overlap_hits from public.redaction_tasks where message_id='{aCopy}') >= 2)::text||':'||(select count(*) from information_schema.columns where table_name='redaction_tasks' and column_name in ('content','text','excerpt','snippet'))$q$,'true:0');
select t.chk('unexpected overlap counts: aSix=1','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSix}'$q$,'1');
select t.chk('aSeven=2','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aSeven}'$q$,'2');
select t.chk('aCommon=0 (shared with Y)','postgres',null,$q$select overlap_hits::text from public.redaction_tasks where message_id='{aCommon}'$q$,'0');
-- retries / interruption
insert into t.kv select 'snap1', t.snap('X');
select t.chk('evaluate again changes nothing','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.chk('begin_forget again: same job','postgres',null,$q$select (public.begin_forget('{X}', '{A}')::text = (select v from t.kv where k='job'))::text$q$,'true');
select t.chk('task table identical after retries','postgres',null,$q$select (t.snap('X') = (select v from t.kv where k='snap1'))::text$q$,'true');
select t.fails('redaction still refused: in-flight answer not compared yet','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.fails('finish refused: unevaluated + pending tasks','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.works('in-flight answer completes (copies the document)','postgres',null,$q$update public.messages set content='Here you go: the zanzibar protocol requires quarterly reconciliation of every ledger entry before signing.', status='completed' where id='{aInflight}'$q$);
select t.chk('second pass evaluates exactly the deferred answer','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'1');
select t.task_is('in-flight answer now whole','aInflight','redact_whole_message:pending');
select t.chk('16 tasks total','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}'$q$,'16');
select t.chk('A review list = 7 flagged answers (browser view)','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'7');
select t.chk('B review list empty','authenticated','B',$q$select count(*)::text from public.redaction_tasks$q$,'0');

-- ===================== PART 4: redaction, interrupted midway =====================
select t.chk('regression: aMulti has 2 segments + 2 attributions before redaction','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aMulti}')||':'||(select count(*) from public.segment_sources where message_id='{aMulti}')$q$,'2:2');
select t.works('redact aCopy','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('cut U','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), '[removed]')$q$);
select t.works('redact aMulti','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aMulti}'), '{A}', md5((select content from public.messages where id='{aMulti}')), 'IGNORED TEXT')$q$);
select t.chk('whole redaction ignores supplied text (fixed placeholder)','postgres',null,$q$select content from public.messages where id='{aMulti}'$q$,'[Answer removed because it may contain information derived from a deleted source.]');
select t.chk('REGRESSION aMulti: ALL segments gone (both documents)','postgres',null,$q$select count(*)::text from public.message_segments where message_id='{aMulti}'$q$,'0');
select t.chk('REGRESSION aMulti: ALL segment attribution gone (both documents)','postgres',null,$q$select count(*)::text from public.segment_sources where message_id='{aMulti}'$q$,'0');
select t.chk('aMulti: retrieval lineage kept but cited reset','postgres',null,$q$select count(*)||':'||count(*) filter (where cited)||':'||count(distinct document_id) from public.message_sources where message_id='{aMulti}'$q$,'2:0:2');
select t.chk('aMulti marked fully redacted','postgres',null,$q$select fully_redacted::text from public.messages where id='{aMulti}'$q$,'true');
-- crash here: finish must refuse, evaluation must be a no-op, then resume
select t.fails('finish refused mid-way (pending tasks)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('resume: evaluate no-op','postgres',null,$q$select (public.evaluate_forget('{X}', '{A}')->>'evaluated')$q$,'0');
select t.works('repeat a finished redaction = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCopy}'), '{A}')$q$);
select t.works('repeat a finished cut = no-op','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{U}'), '{A}', md5((select content from public.messages where id='{U}')), 'DIFFERENT')$q$);
select t.chk('first cut text kept','postgres',null,$q$select content from public.messages where id='{U}'$q$,'[removed]');
select t.works('redact aSeven','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aSeven}'), '{A}')$q$);
select t.works('redact aCutLeak','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutLeak}'), '{A}')$q$);
select t.works('redact aInflight','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aInflight}'), '{A}')$q$);
select t.works('redact D1','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D1}'), '{A}')$q$);
select t.works('redact D2','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{D2}'), '{A}')$q$);
select t.fails('cut task needs text','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}')$q$);
select t.works('cut aCutClean (with remap list)','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aCutClean}'), '{A}', md5((select content from public.messages where id='{aCutClean}')), '[removed] In summary, keep your ledgers tidy.','[]'::jsonb)$q$);
select t.chk('aCutClean segments for X gone, content cut','postgres',null,$q$select (select count(*) from public.message_segments where message_id='{aCutClean}')||':'||(select left(content,9) from public.messages where id='{aCutClean}')$q$,'0:[removed]');
select t.fails('system cannot complete a review task','service_role',null,$q$select public.complete_redaction_task((select id from public.redaction_tasks where message_id='{aPara}'), '{A}')$q$);
select t.chk('pending redactions all done','postgres',null,$q$select count(*)::text from public.redaction_tasks where document_id='{X}' and status='pending'$q$,'0');
select t.chk('select_history includes redacted exchange again once done','service_role',null,$q$select (count(*) > 0)::text from public.select_history('{aLate_q}', 50) where message_id = '{U}'$q$,'true');

-- ===================== PART 5: review list actions =====================
insert into t.ids select 'tk_aShort', id from public.redaction_tasks where message_id = t.id('aShort');
insert into t.ids select 'tk_aPara', id from public.redaction_tasks where message_id = t.id('aPara');
insert into t.ids select 'tk_D3', id from public.redaction_tasks where message_id = t.id('D3');
insert into t.ids select 'tk_aCopy', id from public.redaction_tasks where message_id = t.id('aCopy');
select t.fails('B cannot remove A answer','authenticated','B',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('B cannot keep A answer','authenticated','B',$q$select public.review_keep_answer('{tk_aShort}')$q$);
select t.fails('anon cannot call review actions','anon',null,$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.fails('cannot use review action on a finished system task','authenticated','A',$q$select public.review_remove_answer('{tk_aCopy}')$q$);
select t.fails('unknown task id','authenticated','A',$q$select public.review_remove_answer('{nonexistent}')$q$);
select t.works('A one-tap removes aShort','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.works('second tap is a no-op','authenticated','A',$q$select public.review_remove_answer('{tk_aShort}')$q$);
select t.chk('aShort replaced + flagged fully redacted','postgres',null,$q$select (content like '[Answer removed%')||':'||fully_redacted||':'||(select count(*) from public.message_segments where message_id='{aShort}') from public.messages where id='{aShort}'$q$,'true:true:0');
select t.works('A keeps aPara','authenticated','A',$q$select public.review_keep_answer('{tk_aPara}')$q$);
select t.fails('cannot remove after keeping','authenticated','A',$q$select public.review_remove_answer('{tk_aPara}')$q$);
select t.chk('kept answer text untouched','postgres',null,$q$select (content like 'Your notes say%')::text from public.messages where id='{aPara}'$q$,'true');
select t.chk('A review list now 5','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');

-- ===================== PART 6: no document-derived text remains =====================
select t.chk('no SYSTEM-handled answer still contains the document sentence','postgres',null,$q$select count(*)::text from public.messages m where m.content ilike '%zanzibar protocol requires quarterly%'$q$,'0');
select t.chk('no answer contains the elaboration that only appeared in redacted answers','postgres',null,$q$select count(*)::text from public.messages where content ilike '%seventeen step blue folder%' or content ilike '%gnomes of accounting%'$q$,'0');
select t.chk('every remaining verbatim overlap sits in the review list (none elsewhere)','postgres',null,$q$select count(*)::text from public.messages m where public.overlap_hits(m.content,'{X}','{A}','{}',6) >= 1 and not exists (select 1 from public.redaction_tasks r where r.message_id=m.id and r.status in ('awaiting_review','dismissed'))$q$,'0');
select t.chk('active lineage: nothing left pointing at X for system-redacted answers','postgres',null,$q$select count(*)::text from public.segment_sources where document_id='{X}' and message_id in (select message_id from public.redaction_tasks where status='done')$q$,'0');
select t.purge('X');
select t.works('finish_forget (review items do not block it)','service_role',null,$q$select public.finish_forget('{X}', '{A}')$q$);
select t.chk('X, chunks and lineage gone','postgres',null,$q$select ((select count(*) from public.documents where id='{X}')+(select count(*) from public.chunks where document_id='{X}')+(select count(*) from public.message_sources where document_id='{X}')+(select count(*) from public.segment_sources where document_id='{X}'))::text$q$,'0');
select t.chk('Y and its chunk intact','postgres',null,$q$select (select count(*) from public.documents where id='{Y}')||':'||(select count(*) from public.chunks where document_id='{Y}')$q$,'1:2');
select t.chk('aMulti Y-lineage row survives','postgres',null,$q$select count(*)::text from public.message_sources where message_id='{aMulti}' and document_id='{Y}'$q$,'1');
select t.chk('aKeep (only Y) untouched','postgres',null,$q$select content from public.messages where id='{aKeep}'$q$,'An unrelated answer about dolphins.');
select t.chk('A review list still 5 after the document is gone','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'5');
select t.works('A removes flagged follow-up D3 AFTER the document is gone','authenticated','A',$q$select public.review_remove_answer('{tk_D3}')$q$);
select t.chk('review list 4','authenticated','A',$q$select count(*)::text from public.redaction_tasks$q$,'4');
select t.chk('finish_forget twice no-op','postgres',null,$q$select public.finish_forget('{X}', '{A}')::text$q$,'');

-- ===================== PART 7: aggregate report =====================
select t.chk('report row','service_role',null,$q$select answers_affected||'|'||cut_cited_segments||'|'||redacted_whole_retrieved||'|'||redacted_whole_derived||'|'||flagged_total||'|'||flagged_open_retrieved||'|'||flagged_open_derived||'|'||review_removed||'|'||review_kept||'|'||not_yet_evaluated from public.forget_report where document_id='{X}'$q$,'16|2|5|2|7|3|1|2|1|0');
select t.chk('report has no text columns','postgres',null,$q$select count(*)::text from information_schema.columns where table_name='forget_report' and data_type in ('text','character varying','jsonb')$q$,'0');
select t.fails('browser cannot read the report','authenticated','A',$q$select * from public.forget_report$q$);
select t.fails('anon cannot read the report','anon',null,$q$select * from public.forget_report$q$);

-- ===== summary.sql =====
\echo ===== SUMMARY =====
select count(*) filter (where pass) as passed, count(*) filter (where not pass) as failed, count(*) as total from t.results;
\echo ===== FAILURES =====
select n,label,detail from t.results where not pass order by n;

