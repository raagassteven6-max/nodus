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
