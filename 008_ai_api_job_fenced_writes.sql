-- 008: atomic claim-token-fenced writes for the Nodus AI ingestion worker.
-- Each write locks its processing_jobs row and verifies the current, unexpired claim token
-- in the same transaction as the data mutation. A stale worker cannot commit DB output.
begin;

create or replace function public.write_document_contents_for_job(
  p_job uuid, p_token uuid, p_row jsonb
) returns boolean
language plpgsql security invoker set search_path = '' as $$
declare j public.processing_jobs; r record;
begin
  select * into j from public.processing_jobs where id = p_job for update;
  if not found or j.job_type <> 'extract' or j.status <> 'processing'
     or j.claim_token is distinct from p_token or j.locked_until is null
     or j.locked_until <= clock_timestamp() then return false; end if;
  select * into r from jsonb_to_record(p_row) as x(
    owner_id uuid, document_id uuid, text_object_key text, structure jsonb,
    content_sha256 text, warnings jsonb, parser_name text, parser_version text
  );
  if r.owner_id is distinct from j.owner_id or r.document_id is distinct from j.target_id
     or r.text_object_key is distinct from (j.owner_id::text || '/extracted/' || j.target_id::text || '.txt') then
    raise exception 'job document-content scope mismatch' using errcode = '22023';
  end if;
  insert into public.document_contents(
    document_id, owner_id, text_object_key, structure, content_sha256, warnings, parser_name, parser_version
  ) values (
    r.document_id, r.owner_id, r.text_object_key, coalesce(r.structure, '{}'::jsonb),
    r.content_sha256, coalesce(r.warnings, '[]'::jsonb), r.parser_name, r.parser_version
  )
  on conflict (document_id) do update set
    owner_id = excluded.owner_id, text_object_key = excluded.text_object_key,
    structure = excluded.structure, content_sha256 = excluded.content_sha256,
    warnings = excluded.warnings, parser_name = excluded.parser_name,
    parser_version = excluded.parser_version, extracted_at = clock_timestamp()
  where public.document_contents.owner_id = excluded.owner_id;
  if not found then raise exception 'document-content upsert conflict' using errcode = '23505'; end if;
  return true;
end;
$$;

create or replace function public.write_chunks_for_job(
  p_job uuid, p_token uuid, p_rows jsonb
) returns boolean
language plpgsql security invoker set search_path = '' as $$
declare j public.processing_jobs; n integer;
begin
  select * into j from public.processing_jobs where id = p_job for update;
  if not found or j.job_type <> 'chunk' or j.status <> 'processing'
     or j.claim_token is distinct from p_token or j.locked_until is null
     or j.locked_until <= clock_timestamp() then return false; end if;
  if jsonb_typeof(p_rows) is distinct from 'array' then
    raise exception 'chunk batch must be a JSON array' using errcode = '22023';
  end if;
  if jsonb_array_length(p_rows) < 1 or jsonb_array_length(p_rows) > 50 then
    raise exception 'invalid chunk batch size' using errcode = '22023';
  end if;
  if exists (
    select 1 from jsonb_to_recordset(p_rows) as x(owner_id uuid, document_id uuid)
    where x.owner_id is distinct from j.owner_id or x.document_id is distinct from j.target_id
  ) then raise exception 'job chunk scope mismatch' using errcode = '22023'; end if;
  insert into public.chunks(
    owner_id, document_id, ordinal, content, page_start, page_end,
    heading_path, token_count, chunker_version, content_sha256
  )
  select x.owner_id, x.document_id, x.ordinal, x.content, x.page_start, x.page_end,
         x.heading_path, x.token_count, x.chunker_version, x.content_sha256
  from jsonb_to_recordset(p_rows) as x(
    owner_id uuid, document_id uuid, ordinal integer, content text, page_start integer,
    page_end integer, heading_path text, token_count integer, chunker_version text, content_sha256 text
  )
  on conflict (document_id, ordinal) do update set
    content = excluded.content, page_start = excluded.page_start, page_end = excluded.page_end,
    heading_path = excluded.heading_path, token_count = excluded.token_count,
    chunker_version = excluded.chunker_version, content_sha256 = excluded.content_sha256
  where public.chunks.owner_id = excluded.owner_id;
  get diagnostics n = row_count;
  if n <> jsonb_array_length(p_rows) then
    raise exception 'chunk upsert scope conflict' using errcode = '23505';
  end if;
  return true;
end;
$$;

create or replace function public.write_embedding_for_job(
  p_job uuid, p_token uuid, p_row jsonb
) returns boolean
language plpgsql security invoker set search_path = '' as $$
declare j public.processing_jobs; r record;
begin
  select * into j from public.processing_jobs where id = p_job for update;
  if not found or j.job_type <> 'embed' or j.status <> 'processing'
     or j.claim_token is distinct from p_token or j.locked_until is null
     or j.locked_until <= clock_timestamp() then return false; end if;
  select * into r from jsonb_to_record(p_row) as x(
    chunk_id uuid, document_id uuid, owner_id uuid, model_id text, provider text,
    dimensions integer, input_format_version text, embedding text
  );
  if r.owner_id is distinct from j.owner_id or r.document_id is distinct from j.target_id
     or r.provider <> 'google' or r.model_id not in ('gemini-embedding-2','gemini-embedding-001')
     or r.dimensions <> 768 or r.input_format_version <> 'nodus-embedding-v1' then
    raise exception 'job embedding metadata or scope mismatch' using errcode = '22023';
  end if;
  if not exists (
    select 1 from public.chunks c where c.id = r.chunk_id
      and c.document_id = j.target_id and c.owner_id = j.owner_id
  ) then raise exception 'job embedding chunk not found' using errcode = 'P0002'; end if;
  insert into public.chunk_embeddings(
    chunk_id, document_id, owner_id, model_id, provider, dimensions, input_format_version, embedding
  ) values (
    r.chunk_id, r.document_id, r.owner_id, r.model_id, r.provider, r.dimensions,
    r.input_format_version, r.embedding::extensions.halfvec
  )
  on conflict (chunk_id, model_id) do update set
    provider = excluded.provider, dimensions = excluded.dimensions,
    input_format_version = excluded.input_format_version, embedding = excluded.embedding
  where public.chunk_embeddings.owner_id = excluded.owner_id
    and public.chunk_embeddings.document_id = excluded.document_id;
  if not found then raise exception 'embedding upsert scope conflict' using errcode = '23505'; end if;
  return true;
end;
$$;

create or replace function public.set_document_status_for_job(
  p_job uuid, p_token uuid, p_status text, p_detail text default null,
  p_parser_name text default null, p_parser_version text default null
) returns boolean
language plpgsql security invoker set search_path = '' as $$
declare j public.processing_jobs;
begin
  select * into j from public.processing_jobs where id = p_job for update;
  if not found or j.status <> 'processing' or j.claim_token is distinct from p_token
     or j.locked_until is null or j.locked_until <= clock_timestamp() then return false; end if;
  if p_status is null or p_status not in ('indexing','ready','ready_keyword_only','failed') then
    raise exception 'invalid job document status' using errcode = '22023';
  end if;
  update public.documents set status = p_status, status_detail = left(p_detail,120),
    parser_name = coalesce(p_parser_name, parser_name),
    parser_version = coalesce(p_parser_version, parser_version)
  where id = j.target_id and owner_id = j.owner_id and deleted_at is null;
  return found;
end;
$$;

create or replace function public.enqueue_job_for_job(
  p_job uuid, p_token uuid, p_type text, p_idempotency_key text, p_checkpoint jsonb default '{}'::jsonb
) returns boolean
language plpgsql security invoker set search_path = '' as $$
declare j public.processing_jobs; inserted_id uuid; existing public.processing_jobs;
begin
  select * into j from public.processing_jobs where id = p_job for update;
  if not found or j.status <> 'processing' or j.claim_token is distinct from p_token
     or j.locked_until is null or j.locked_until <= clock_timestamp() then return false; end if;
  if not (
    (j.job_type = 'extract' and p_type = 'chunk') or
    (j.job_type = 'chunk' and p_type = 'embed') or
    (j.job_type = 'embed' and p_type in ('embed','verify'))
  ) then raise exception 'invalid job transition' using errcode = '22023'; end if;
  insert into public.processing_jobs(owner_id,job_type,target_id,status,checkpoint,attempt_count,max_attempts,idempotency_key)
  values (j.owner_id,p_type,j.target_id,'queued',coalesce(p_checkpoint,'{}'::jsonb),0,8,p_idempotency_key)
  on conflict (owner_id,idempotency_key) do nothing
  returning id into inserted_id;
  if inserted_id is null then
    select * into existing from public.processing_jobs
      where owner_id=j.owner_id and idempotency_key=p_idempotency_key;
    if not found or existing.job_type <> p_type or existing.target_id <> j.target_id then
      raise exception 'job idempotency key conflict' using errcode = '23505';
    end if;
  end if;
  return true;
end;
$$;

revoke all on function public.write_document_contents_for_job(uuid,uuid,jsonb) from public, anon, authenticated;
revoke all on function public.write_chunks_for_job(uuid,uuid,jsonb) from public, anon, authenticated;
revoke all on function public.write_embedding_for_job(uuid,uuid,jsonb) from public, anon, authenticated;
revoke all on function public.set_document_status_for_job(uuid,uuid,text,text,text,text) from public, anon, authenticated;
revoke all on function public.enqueue_job_for_job(uuid,uuid,text,text,jsonb) from public, anon, authenticated;
grant execute on function public.write_document_contents_for_job(uuid,uuid,jsonb) to service_role;
grant execute on function public.write_chunks_for_job(uuid,uuid,jsonb) to service_role;
grant execute on function public.write_embedding_for_job(uuid,uuid,jsonb) to service_role;
grant execute on function public.set_document_status_for_job(uuid,uuid,text,text,text,text) to service_role;
grant execute on function public.enqueue_job_for_job(uuid,uuid,text,text,jsonb) to service_role;

commit;
