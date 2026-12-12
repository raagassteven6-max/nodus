-- Migration 005: bounded Worker continuation for Cloudflare's per-invocation subrequest budget.
-- Forget jobs may have up to 100 evaluated redaction tasks, but a single Worker invocation
-- processes only a smaller slice. A continuation is normal progress, not a backoff-worthy failure.
begin;

do $$
begin
  if to_regprocedure('public.fail_job(uuid,uuid,text,boolean)') is null then
    raise exception 'migration 001 must be applied before migration 005';
  end if;
end $$;

create or replace function public.fail_job(
  p_job uuid,
  p_token uuid,
  p_error text,
  p_permanent boolean default false
) returns boolean
language plpgsql security definer set search_path = '' as $$
declare jj public.processing_jobs;
begin
  select * into jj from public.processing_jobs where id = p_job for update;
  if not found or jj.claim_token is distinct from p_token or jj.status <> 'processing'
     or jj.locked_until is null or jj.locked_until <= clock_timestamp() then
    return false;
  end if;

  update public.processing_jobs
     set status = case
           when p_permanent or attempt_count >= max_attempts then 'permanent_failure'
           else 'retryable_failure'
         end,
         last_error = left(p_error, 2000),
         next_retry_at = case
           when p_error like 'Forget batch continuation:%' then clock_timestamp()
           else clock_timestamp()
             + (least(3600, 30 * power(2, attempt_count)) * (0.5 + random())) * interval '1 second'
         end,
         claim_token = null,
         locked_until = null,
         locked_by = null
   where id = p_job and claim_token = p_token and status = 'processing';
  return found;
end;
$$;

revoke all on function public.fail_job(uuid,uuid,text,boolean) from public, anon, authenticated;
grant execute on function public.fail_job(uuid,uuid,text,boolean) to service_role;

commit;
