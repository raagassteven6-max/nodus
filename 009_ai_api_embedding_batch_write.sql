-- 009: atomically persist a bounded batch of Google 768-dimensional embeddings.
begin;
create or replace function public.write_embeddings_for_job(
  p_job uuid, p_token uuid, p_rows jsonb
) returns boolean
language plpgsql security invoker set search_path = '' as $$
declare
  j public.processing_jobs;
  n integer;
  expected integer;
begin
  select * into j from public.processing_jobs where id = p_job for update;
  if not found or j.job_type <> 'embed' or j.status <> 'processing'
     or j.claim_token is distinct from p_token or j.locked_until is null
     or j.locked_until <= clock_timestamp() then return false; end if;
  if jsonb_typeof(p_rows) is distinct from 'array' then
    raise exception 'embedding batch must be a JSON array' using errcode = '22023';
  end if;
  expected := jsonb_array_length(p_rows);
  if expected < 1 or expected > 50 then
    raise exception 'invalid embedding batch size' using errcode = '22023';
  end if;
  if exists (
    select 1
    from jsonb_to_recordset(p_rows) as x(
      chunk_id uuid, document_id uuid, owner_id uuid, model_id text,
      provider text, dimensions integer, input_format_version text, embedding text
    )
    where x.owner_id is distinct from j.owner_id
       or x.document_id is distinct from j.target_id
       or x.provider <> 'google'
       or x.model_id not in ('gemini-embedding-2','gemini-embedding-001')
       or x.dimensions <> 768
       or x.input_format_version <> 'nodus-embedding-v1'
       or x.embedding is null
  ) then
    raise exception 'embedding batch metadata or scope mismatch' using errcode = '22023';
  end if;
  if exists (
    select 1
    from jsonb_to_recordset(p_rows) as x(chunk_id uuid)
    left join public.chunks c
      on c.id = x.chunk_id and c.document_id = j.target_id and c.owner_id = j.owner_id
    where c.id is null
  ) then
    raise exception 'embedding batch contains an out-of-scope chunk' using errcode = 'P0002';
  end if;
  insert into public.chunk_embeddings(
    chunk_id, document_id, owner_id, model_id, provider, dimensions, input_format_version, embedding
  )
  select x.chunk_id, x.document_id, x.owner_id, x.model_id, x.provider,
         x.dimensions, x.input_format_version, x.embedding::extensions.halfvec
  from jsonb_to_recordset(p_rows) as x(
    chunk_id uuid, document_id uuid, owner_id uuid, model_id text,
    provider text, dimensions integer, input_format_version text, embedding text
  )
  on conflict (chunk_id, model_id) do update set
    provider = excluded.provider, dimensions = excluded.dimensions,
    input_format_version = excluded.input_format_version, embedding = excluded.embedding
  where public.chunk_embeddings.owner_id = excluded.owner_id
    and public.chunk_embeddings.document_id = excluded.document_id;
  get diagnostics n = row_count;
  if n <> expected then
    raise exception 'embedding batch upsert scope conflict' using errcode = '23505';
  end if;
  return true;
end;
$$;
revoke all on function public.write_embeddings_for_job(uuid,uuid,jsonb) from public, anon, authenticated;
grant execute on function public.write_embeddings_for_job(uuid,uuid,jsonb) to service_role;
commit;
