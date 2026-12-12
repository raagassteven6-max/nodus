-- Nodus Forget Worker lease fencing (migration 003)
-- All Worker mutations that may outlive a separate checkpoint are fenced in the same
-- database transaction as the mutation. Lock order is document -> job -> message/tasks,
-- matching finish_forget() and begin_forget().

begin;

create function public.evaluate_forget_leased(
  p_document_id uuid,
  p_owner uuid,
  p_job_id uuid,
  p_token uuid,
  p_k int default 6,
  p_min_hits int default 2,
  p_lease interval default interval '5 minutes'
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  d public.documents;
  j public.processing_jobs;
begin
  if p_lease is null or p_lease < interval '1 minute' or p_lease > interval '15 minutes' then
    raise exception 'lease must be between 1 and 15 minutes' using errcode = '22023';
  end if;

  select * into d
    from public.documents
   where id = p_document_id and owner_id = p_owner
   for update;
  if not found or d.deleted_at is null then
    raise exception 'tombstoned document not found' using errcode = 'P0002';
  end if;

  select * into j
    from public.processing_jobs
   where id = p_job_id
   for update;
  if not found
     or j.owner_id is distinct from p_owner
     or j.target_id is distinct from p_document_id
     or j.job_type <> 'forget'
     or j.status <> 'processing'
     or j.claim_token is distinct from p_token
     or j.locked_until is null
     or j.locked_until <= clock_timestamp() then
    raise exception 'Forget job lease is missing, expired, or no longer owned' using errcode = '55000';
  end if;

  update public.processing_jobs
     set locked_until = clock_timestamp() + p_lease
   where id = p_job_id;

  return public.evaluate_forget(p_document_id, p_owner, p_k, p_min_hits);
end;
$$;

create function public.complete_redaction_task_leased(
  p_task uuid,
  p_owner uuid,
  p_job_id uuid,
  p_token uuid,
  p_expected_hash text default null,
  p_new_content text default null,
  p_remap jsonb default '[]'::jsonb,
  p_lease interval default interval '5 minutes'
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  t public.redaction_tasks;
  j public.processing_jobs;
  d public.documents;
begin
  if p_lease is null or p_lease < interval '1 minute' or p_lease > interval '15 minutes' then
    raise exception 'lease must be between 1 and 15 minutes' using errcode = '22023';
  end if;

  select * into t from public.redaction_tasks where id = p_task and owner_id = p_owner;
  if not found then
    raise exception 'redaction task not found' using errcode = 'P0002';
  end if;

  select * into d
    from public.documents
   where id = t.document_id and owner_id = p_owner
   for update;
  if not found or d.deleted_at is null then
    raise exception 'tombstoned document not found' using errcode = 'P0002';
  end if;

  select * into j
    from public.processing_jobs
   where id = p_job_id
   for update;
  if not found
     or j.owner_id is distinct from p_owner
     or j.target_id is distinct from t.document_id
     or j.job_type <> 'forget'
     or j.status <> 'processing'
     or j.claim_token is distinct from p_token
     or j.locked_until is null
     or j.locked_until <= clock_timestamp() then
    raise exception 'Forget job lease is missing, expired, or no longer owned' using errcode = '55000';
  end if;

  update public.processing_jobs
     set locked_until = clock_timestamp() + p_lease
   where id = p_job_id;

  perform public.complete_redaction_task(
    p_task, p_owner, p_expected_hash, p_new_content, p_remap
  );
end;
$$;

-- Keep the unfenced internal entry points out of the service-role RPC surface.
-- The SECURITY DEFINER wrappers above invoke them as their owner.
revoke all on function public.evaluate_forget(uuid, uuid, int, int) from public, anon, authenticated, service_role;
revoke all on function public.complete_redaction_task(uuid, uuid, text, text, jsonb) from public, anon, authenticated, service_role;

revoke all on function public.evaluate_forget_leased(uuid, uuid, uuid, uuid, int, int, interval)
  from public, anon, authenticated, service_role;
revoke all on function public.complete_redaction_task_leased(uuid, uuid, uuid, uuid, text, text, jsonb, interval)
  from public, anon, authenticated, service_role;

grant execute on function public.evaluate_forget_leased(uuid, uuid, uuid, uuid, int, int, interval)
  to service_role;
grant execute on function public.complete_redaction_task_leased(uuid, uuid, uuid, uuid, text, text, jsonb, interval)
  to service_role;

commit;
