-- 010: use content-addressed extraction objects so stale workers cannot overwrite active output.
begin;

-- Keep the table constraint aligned with the content-addressed extraction path.
-- The optional hash segment preserves compatibility with existing flat extraction keys.
alter table public.document_contents
  drop constraint if exists document_contents_key_shape;
alter table public.document_contents
  add constraint document_contents_key_shape check (
    text_object_key is null or text_object_key ~ (
      '^' || owner_id::text || '/extracted/' || document_id::text ||
      '(/[0-9a-f]{64})?[.]txt$'
    )
  );
create or replace function public.write_document_contents_for_job(
  p_job uuid, p_token uuid, p_row jsonb
) returns boolean
language plpgsql security invoker set search_path = '' as $$
declare
  j public.processing_jobs;
  r record;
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
     or r.content_sha256 is null
     or r.text_object_key !~ (
       '^' || j.owner_id::text || '/extracted/' || j.target_id::text || '/[0-9a-f]{64}[.]txt$'
     ) then
    raise exception 'job document-content scope or content-address mismatch' using errcode = '22023';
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
revoke all on function public.write_document_contents_for_job(uuid,uuid,jsonb) from public, anon, authenticated;
grant execute on function public.write_document_contents_for_job(uuid,uuid,jsonb) to service_role;
commit;
