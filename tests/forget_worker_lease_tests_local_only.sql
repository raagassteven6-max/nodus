-- Local-only staging regression for migration 003.
-- Requires Supabase Auth/Storage roles plus migrations 001, 002, and 003.
-- Entire fixture is rolled back. Never run against a production project.

begin;

do $$
declare
  v_owner uuid := gen_random_uuid();
  v_doc uuid := gen_random_uuid();
  v_conversation uuid := gen_random_uuid();
  v_message uuid := gen_random_uuid();
  v_job uuid;
  v_task uuid;
  j1 public.processing_jobs;
  j2 public.processing_jobs;
  v_eval jsonb;
begin
  if not has_function_privilege('service_role',
       'public.evaluate_forget_leased(uuid,uuid,uuid,uuid,integer,integer,interval)', 'execute')
     or has_function_privilege('service_role',
       'public.evaluate_forget(uuid,uuid,integer,integer)', 'execute')
     or has_function_privilege('authenticated',
       'public.evaluate_forget_leased(uuid,uuid,uuid,uuid,integer,integer,interval)', 'execute')
     or not has_function_privilege('service_role',
       'public.complete_redaction_task_leased(uuid,uuid,uuid,uuid,text,text,jsonb,interval)', 'execute')
     or has_function_privilege('service_role',
       'public.complete_redaction_task(uuid,uuid,text,text,jsonb)', 'execute') then
    raise exception 'lease-fenced RPC grants are incorrect';
  end if;

  insert into auth.users (id, aud, role, email)
  values (v_owner, 'authenticated', 'authenticated', v_owner::text || '@example.invalid');

  insert into public.documents (id, owner_id, title, original_filename, file_size, sha256, status)
  values (v_doc, v_owner, 'Worker lease test', 'test.txt', 1, repeat('c', 64), 'uploading');

  insert into public.conversations (id, owner_id, title)
  values (v_conversation, v_owner, 'Worker lease test');

  insert into public.messages (id, owner_id, conversation_id, role, content, status)
  values (v_message, v_owner, v_conversation, 'assistant', 'Sensitive test answer', 'completed');

  insert into public.message_sources (message_id, owner_id, document_id, cited)
  values (v_message, v_owner, v_doc, true);

  v_job := public.begin_forget(v_doc, v_owner);
  j1 := public.claim_job('forget-lease-test-old', interval '5 minutes', array['forget']);
  if j1.id is distinct from v_job then
    raise exception 'initial worker did not claim the expected Forget job';
  end if;

  update public.processing_jobs
     set locked_until = now() - interval '1 second'
   where id = v_job;

  begin
    perform public.evaluate_forget_leased(v_doc, v_owner, j1.id, j1.claim_token, 6, 2, interval '5 minutes');
    raise exception 'stale lease unexpectedly evaluated Forget';
  exception when sqlstate '55000' then
    null;
  end;

  j2 := public.claim_job('forget-lease-test-current', interval '5 minutes', array['forget']);
  if j2.id is distinct from v_job or j2.claim_token is not distinct from j1.claim_token then
    raise exception 'replacement worker did not receive a fresh lease token';
  end if;

  v_eval := public.evaluate_forget_leased(v_doc, v_owner, j2.id, j2.claim_token, 6, 2, interval '5 minutes');
  select id into v_task
    from public.redaction_tasks
   where document_id = v_doc and status = 'pending'
   order by created_at
   limit 1;
  if v_task is null then
    raise exception 'Forget evaluation did not create the expected redaction task';
  end if;

  begin
    perform public.complete_redaction_task_leased(
      v_task, v_owner, j1.id, j1.claim_token, null, null, '[]'::jsonb, interval '5 minutes'
    );
    raise exception 'stale lease unexpectedly redacted the answer';
  exception when sqlstate '55000' then
    null;
  end;

  perform public.complete_redaction_task_leased(
    v_task, v_owner, j2.id, j2.claim_token, null, null, '[]'::jsonb, interval '5 minutes'
  );

  if not exists (select 1 from public.messages where id = v_message and fully_redacted) then
    raise exception 'current lease did not redact the answer';
  end if;

  if not public.mark_storage_purged(j2.id, j2.claim_token) then
    raise exception 'Storage purge checkpoint failed';
  end if;

  perform public.finish_forget(v_doc, v_owner, j2.id, j2.claim_token);
  if not public.complete_job(j2.id, j2.claim_token) then
    raise exception 'Forget job did not complete';
  end if;
end;
$$;

rollback;
