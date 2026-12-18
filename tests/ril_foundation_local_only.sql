-- Local-only RIL foundation integration tests.
-- Run against a disposable PostgreSQL 16 + pgvector database:
--   psql -v ON_ERROR_STOP=1 "$DATABASE_URL" -f tests/ril_foundation_local_only.sql
-- This script builds a scratch Supabase-compatible stub and applies migrations 001–012 in order.
-- Never point it at a production database.

\set ON_ERROR_STOP on

do $$
begin
  if not exists (select 1 from pg_roles where rolname='anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname='authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname='service_role') then create role service_role nologin bypassrls; end if;
end
$$;

create schema auth;
create schema storage;
create table auth.users (id uuid primary key default gen_random_uuid(), email text);
create function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('request.jwt.claim.sub', true),'')::uuid
$$;
create table storage.buckets (id text primary key, name text, public boolean, file_size_limit bigint);
create table storage.objects (
  id uuid primary key default gen_random_uuid(),
  bucket_id text,
  name text,
  created_at timestamptz not null default now()
);
alter table storage.objects enable row level security;
create function storage.foldername(name text) returns text[] language sql as $$
  select string_to_array(name,'/')
$$;
grant usage on schema auth, storage, public to anon, authenticated;
grant execute on function auth.uid() to anon, authenticated;
grant select, insert, update, delete on storage.objects to authenticated;
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant execute on functions to anon, authenticated, service_role;
grant usage on schema public, auth, storage to service_role;
grant all on all tables in schema storage to service_role;

\ir ../001_core_schema.sql
\ir ../002_message_context.sql
\ir ../003_forget_worker_leases.sql
\ir ../004_foreign_key_indexes.sql
\ir ../005_worker_batch_continuation.sql
\ir ../006_restore_intended_column_level_api_grants.sql
\ir ../007_owner_scoped_vector_retrieval.sql
\ir ../008_ai_api_job_fenced_writes.sql
\ir ../009_ai_api_embedding_batch_write.sql
\ir ../010_content_addressed_extraction_objects.sql
\ir ../011_keyword_search_or_fallback.sql
\ir ../012_ril_foundation.sql
\ir ../013_ril_extraction_lease_renewal.sql
\ir ../015_nodusiam_classified_extraction.sql

-- Stable fixtures: two owners, two Workspaces, and two ready Vault documents.
insert into auth.users(id,email) values
 ('10000000-0000-4000-8000-000000000001','owner-a@example.test'),
 ('20000000-0000-4000-8000-000000000002','owner-b@example.test');

insert into public.documents(
 id,owner_id,title,original_filename,mime_type,file_size,storage_object_key,sha256,status
) values
 ('a1000000-0000-4000-8000-000000000001','10000000-0000-4000-8000-000000000001',
  'Forget source','forget.txt','text/plain',10,
  '10000000-0000-4000-8000-000000000001/original/a1000000-0000-4000-8000-000000000001.txt',
  repeat('a',64),'ready'),
 ('a2000000-0000-4000-8000-000000000002','10000000-0000-4000-8000-000000000001',
  'Workspace source','workspace.txt','text/plain',10,
  '10000000-0000-4000-8000-000000000001/original/a2000000-0000-4000-8000-000000000002.txt',
  repeat('b',64),'ready'),
 ('b1000000-0000-4000-8000-000000000001','20000000-0000-4000-8000-000000000002',
  'Other owner source','other.txt','text/plain',10,
  '20000000-0000-4000-8000-000000000002/original/b1000000-0000-4000-8000-000000000001.txt',
  repeat('c',64),'ready');

insert into public.chunks(id,owner_id,document_id,ordinal,content,chunker_version)
values
 ('c1000000-0000-4000-8000-000000000001','10000000-0000-4000-8000-000000000001',
  'a1000000-0000-4000-8000-000000000001',0,
  'The first hunter founded the guild and changed the industry forever.','test-v1'),
 ('c2000000-0000-4000-8000-000000000002','10000000-0000-4000-8000-000000000001',
  'a2000000-0000-4000-8000-000000000002',0,
  'Workspace-only source states that the guild expanded into trade.','test-v1'),
 ('c3000000-0000-4000-8000-000000000003','20000000-0000-4000-8000-000000000002',
  'b1000000-0000-4000-8000-000000000001',0,
  'Other owner private material.','test-v1');

insert into public.workspaces(id,owner_id,name)
values
 ('d1000000-0000-4000-8000-000000000001','10000000-0000-4000-8000-000000000001','Workspace A'),
 ('d2000000-0000-4000-8000-000000000002','10000000-0000-4000-8000-000000000001','Workspace B');

insert into public.workspace_documents(workspace_id,document_id,owner_id)
values
 ('d1000000-0000-4000-8000-000000000001','a1000000-0000-4000-8000-000000000001','10000000-0000-4000-8000-000000000001'),
 ('d1000000-0000-4000-8000-000000000001','a2000000-0000-4000-8000-000000000002','10000000-0000-4000-8000-000000000001'),
 ('d2000000-0000-4000-8000-000000000002','a2000000-0000-4000-8000-000000000002','10000000-0000-4000-8000-000000000001');

-- Vault-scoped records and a separate Workspace-scoped record.
insert into public.ril_entities(
 id,owner_id,scope_type,workspace_id,canonical_name,entity_type,status
) values
 ('e1000000-0000-4000-8000-000000000001','10000000-0000-4000-8000-000000000001',
  'vault',null,'First Hunter','person','proposed'),
 ('e2000000-0000-4000-8000-000000000002','10000000-0000-4000-8000-000000000001',
  'vault',null,'Guild','organization','proposed'),
 ('e3000000-0000-4000-8000-000000000003','10000000-0000-4000-8000-000000000001',
  'workspace','d1000000-0000-4000-8000-000000000001','Trade Network','organization','proposed'),
 ('e4000000-0000-4000-8000-000000000004','10000000-0000-4000-8000-000000000001',
  'workspace','d2000000-0000-4000-8000-000000000002','Merchant Network','organization','proposed');

insert into public.ril_claims(
 id,owner_id,scope_type,workspace_id,claim_text,claim_type,status
) values
 ('f1000000-0000-4000-8000-000000000001','10000000-0000-4000-8000-000000000001',
  'vault',null,'The first hunter founded the guild.','historical_fact','proposed'),
 ('f2000000-0000-4000-8000-000000000002','10000000-0000-4000-8000-000000000001',
  'vault',null,'The founder influenced the trade network.','interpretation','proposed'),
 ('f3000000-0000-4000-8000-000000000003','10000000-0000-4000-8000-000000000001',
  'workspace','d1000000-0000-4000-8000-000000000001','The guild expanded into trade.','historical_fact','proposed'),
 ('f4000000-0000-4000-8000-000000000004','10000000-0000-4000-8000-000000000001',
  'workspace','d2000000-0000-4000-8000-000000000002','The trade network attracted merchants.','historical_fact','proposed');

update public.ril_claims
   set subject_entity_id='e3000000-0000-4000-8000-000000000003'
 where id='f3000000-0000-4000-8000-000000000003';

update public.ril_claims
   set subject_entity_id='e4000000-0000-4000-8000-000000000004'
 where id='f4000000-0000-4000-8000-000000000004';

insert into public.ril_relationships(
 id,owner_id,scope_type,source_entity_id,target_entity_id,relationship_type,status
) values
 ('91000000-0000-4000-8000-000000000001','10000000-0000-4000-8000-000000000001',
  'vault','e1000000-0000-4000-8000-000000000001','e2000000-0000-4000-8000-000000000002',
  'founded','proposed');

insert into public.ril_evidence(
 id,owner_id,scope_type,target_kind,claim_id,evidence_kind,origin,document_id,chunk_id,excerpt
) values (
 'a3000000-0000-4000-8000-000000000003','10000000-0000-4000-8000-000000000001',
  'vault','claim','f1000000-0000-4000-8000-000000000001','supports','document_source',
  'a1000000-0000-4000-8000-000000000001','c1000000-0000-4000-8000-000000000001',
  'The first hunter founded the guild');

insert into public.ril_evidence(
 id,owner_id,scope_type,target_kind,entity_id,evidence_kind,origin,document_id,chunk_id,excerpt
) values (
 'a4000000-0000-4000-8000-000000000004','10000000-0000-4000-8000-000000000001',
  'vault','entity','e1000000-0000-4000-8000-000000000001','mention','document_source',
  'a1000000-0000-4000-8000-000000000001','c1000000-0000-4000-8000-000000000001',
  'The first hunter');

insert into public.ril_evidence(
 id,owner_id,scope_type,target_kind,relationship_id,evidence_kind,origin,document_id,chunk_id,excerpt
) values (
 'a5000000-0000-4000-8000-000000000005','10000000-0000-4000-8000-000000000001',
  'vault','relationship','91000000-0000-4000-8000-000000000001','supports','document_source',
  'a1000000-0000-4000-8000-000000000001','c1000000-0000-4000-8000-000000000001',
  'founded the guild');

-- A direct user-confirmed assertion is independent evidence, not a promotion
-- of the document-derived row. It survives Forget but still requires review.
insert into public.ril_evidence(
 id,owner_id,scope_type,target_kind,claim_id,evidence_kind,origin,user_assertion
) values
 ('a6000000-0000-4000-8000-000000000006','10000000-0000-4000-8000-000000000001',
  'vault','claim','f1000000-0000-4000-8000-000000000001','supports','user_confirmed',
  'I independently confirm this fact from my own knowledge.');

-- A model-inference evidence row must derive from same-scope evidence.
insert into public.ril_evidence(
 id,owner_id,scope_type,target_kind,claim_id,evidence_kind,origin,inference_rationale,derived_from_evidence_id
) values
 ('a7000000-0000-4000-8000-000000000007','10000000-0000-4000-8000-000000000001',
  'vault','claim','f2000000-0000-4000-8000-000000000002','supports','model_inference',
  'This interpretation is inferred from the source-backed founder claim.',
  'a3000000-0000-4000-8000-000000000003');

-- Approving a candidate must never rewrite the origin of its evidence.
do $provenancetest$
begin
  begin
    update public.ril_evidence set origin='user_confirmed'
     where id='a3000000-0000-4000-8000-000000000003';
    raise exception 'evidence provenance was unexpectedly mutable';
  exception when sqlstate '55000' then
    null;
  end;
end
$provenancetest$;

insert into public.ril_evidence(
 id,owner_id,scope_type,workspace_id,target_kind,claim_id,evidence_kind,origin,document_id,chunk_id,excerpt
) values
 ('a8000000-0000-4000-8000-000000000008','10000000-0000-4000-8000-000000000001',
  'workspace','d1000000-0000-4000-8000-000000000001','claim',
  'f3000000-0000-4000-8000-000000000003','supports','document_source',
  'a2000000-0000-4000-8000-000000000002','c2000000-0000-4000-8000-000000000002',
  'Workspace-only source states that the guild expanded into trade');

insert into public.ril_evidence(
 id,owner_id,scope_type,workspace_id,target_kind,claim_id,evidence_kind,origin,document_id,chunk_id,excerpt
) values
 ('a9000000-0000-4000-8000-000000000009','10000000-0000-4000-8000-000000000001',
  'workspace','d2000000-0000-4000-8000-000000000002','claim',
  'f4000000-0000-4000-8000-000000000004','supports','document_source',
  'a2000000-0000-4000-8000-000000000002','c2000000-0000-4000-8000-000000000002',
  'Workspace-only source states that the guild expanded into trade');

-- Quote validation rejects invented excerpts.
do $$
begin
  begin
    insert into public.ril_evidence(
      owner_id,scope_type,target_kind,claim_id,evidence_kind,origin,document_id,chunk_id,excerpt
    ) values (
      '10000000-0000-4000-8000-000000000001','vault','claim',
      'f1000000-0000-4000-8000-000000000001','supports','document_source',
      'a1000000-0000-4000-8000-000000000001','c1000000-0000-4000-8000-000000000001',
      'This fabricated quote is not in the source.'
    );
    raise exception 'expected invented excerpt to be rejected';
  exception when sqlstate '22023' then
    null;
  end;
end
$$;

-- Cross-owner and cross-Workspace references are rejected.
do $$
begin
  begin
    insert into public.ril_claims(owner_id,scope_type,claim_text,claim_type,subject_entity_id)
    values ('20000000-0000-4000-8000-000000000002','vault','cross-owner','test',
            'e1000000-0000-4000-8000-000000000001');
    raise exception 'expected cross-owner reference to be rejected';
  exception when foreign_key_violation or insufficient_privilege then
    null;
  end;

  begin
    insert into public.ril_claims(owner_id,scope_type,workspace_id,claim_text,claim_type,subject_entity_id)
    values ('10000000-0000-4000-8000-000000000001','workspace',
            'd2000000-0000-4000-8000-000000000002','cross-workspace','test',
            'e3000000-0000-4000-8000-000000000003');
    raise exception 'expected cross-Workspace reference to be rejected';
  exception when insufficient_privilege then
    null;
  end;
end
$$;

-- Backend can insert proposed candidates, but cannot set status, edit, delete,
-- truncate, write audit history, or invoke lifecycle invalidation directly.
set role service_role;
do $servicetest$
declare v_status text;
begin
  insert into public.ril_claims(owner_id,scope_type,claim_text,claim_type)
  values ('10000000-0000-4000-8000-000000000001','vault','service-created candidate','test')
  returning status into v_status;
  if v_status <> 'proposed' then
    raise exception 'backend candidate insert did not default to proposed';
  end if;

  begin
    update public.ril_claims set status='approved'
     where id='f1000000-0000-4000-8000-000000000001';
    raise exception 'service role unexpectedly changed knowledge status';
  exception when insufficient_privilege then
    null;
  end;
  begin
    insert into public.ril_claims(owner_id,scope_type,claim_text,claim_type,status)
    values ('10000000-0000-4000-8000-000000000001','vault','forced approval','test','approved');
    raise exception 'service role unexpectedly inserted an approved candidate';
  exception when insufficient_privilege then
    null;
  end;
  begin
    delete from public.ril_evidence where id='a3000000-0000-4000-8000-000000000003';
    raise exception 'service role unexpectedly deleted evidence outside Forget';
  exception when insufficient_privilege then
    null;
  end;
  begin
    insert into public.ril_reviews(owner_id,scope_type,target_kind,target_id,action)
    values ('10000000-0000-4000-8000-000000000001','vault','claim',
            'f1000000-0000-4000-8000-000000000001','approved');
    raise exception 'service role unexpectedly wrote review history directly';
  exception when insufficient_privilege then
    null;
  end;
  begin
    perform public.invalidate_ril_document_evidence(
      'a1000000-0000-4000-8000-000000000001',
      '10000000-0000-4000-8000-000000000001',
      null,
      'forget_invalidated'
    );
    raise exception 'service role unexpectedly invoked internal invalidation directly';
  exception when insufficient_privilege then
    null;
  end;
  begin
    execute 'truncate public.ril_entities';
    raise exception 'service role unexpectedly received TRUNCATE on knowledge tables';
  exception when insufficient_privilege then
    null;
  end;
end
$servicetest$;
reset role;

-- Extraction idempotency uses the existing processing_jobs ledger.
-- A retry with the same key/hash replays; a changed payload conflicts.
set role service_role;
do $extracttest$
declare
  v_started jsonb;
  v_again jsonb;
  v_completed jsonb;
  v_job uuid;
  v_token uuid;
begin
  v_started := public.begin_ril_extraction(
    '10000000-0000-4000-8000-000000000001',
    'a1000000-0000-4000-8000-000000000001',
    'ril-test-key-0001',
    repeat('a',64)
  );
  if v_started->>'state' <> 'started' then
    raise exception 'first extraction reservation did not start';
  end if;
  v_job := (v_started->>'jobId')::uuid;
  v_token := (v_started->>'claimToken')::uuid;

  v_again := public.begin_ril_extraction(
    '10000000-0000-4000-8000-000000000001',
    'a1000000-0000-4000-8000-000000000001',
    'ril-test-key-0001',
    repeat('a',64)
  );
  if v_again->>'state' <> 'in_progress' then
    raise exception 'duplicate extraction did not report in-progress';
  end if;

  begin
    perform public.begin_ril_extraction(
      '10000000-0000-4000-8000-000000000001',
      'a1000000-0000-4000-8000-000000000001',
      'ril-test-key-0001',
      repeat('b',64)
    );
    raise exception 'reused extraction key with a different payload was accepted';
  exception when unique_violation then
    null;
  end;

  v_completed := public.persist_ril_extraction(
    v_job,v_token,
    '10000000-0000-4000-8000-000000000001',
    'vault',null,
    jsonb_build_array(jsonb_build_object(
      'id','e5100000-0000-4000-8000-000000000015',
      'canonical_name','Extracted Entity','entity_type','person',
      'description',null,'aliases',jsonb_build_array('Test Alias'),'confidence_class','direct','classification','SOURCE_ESTABLISHED','ai_reasoning',null,'limitations',null,'suggested_action','Review source evidence'
    )),
    jsonb_build_array(jsonb_build_object(
      'id','f5100000-0000-4000-8000-000000000015',
      'subject_entity_id','e5100000-0000-4000-8000-000000000015',
      'claim_text','The first hunter founded the guild.','claim_type','historical_fact',
      'temporal_expression',null,'confidence_class','direct','classification','AI_INFERRED','ai_reasoning','The cited passage suggests this, but does not state it directly.','limitations','Causality is not established.','suggested_action','Review and seek corroboration'
    )),
    '[]'::jsonb,
    jsonb_build_array(
      jsonb_build_object('id','ab800000-0000-4000-8000-000000000008',
        'target_kind','entity','entity_id','e5100000-0000-4000-8000-000000000015',
        'evidence_kind','mention','document_id','a1000000-0000-4000-8000-000000000001',
        'chunk_id','c1000000-0000-4000-8000-000000000001','excerpt','The first hunter'),
      jsonb_build_object('id','ab900000-0000-4000-8000-000000000009',
        'target_kind','claim','claim_id','f5100000-0000-4000-8000-000000000015',
        'evidence_kind','supports','document_id','a1000000-0000-4000-8000-000000000001',
        'chunk_id','c1000000-0000-4000-8000-000000000001',
        'excerpt','The first hunter founded the guild')
    ),
    '{"candidateCounts":{"entities":1,"claims":1,"relationships":0}}'::jsonb
  );
  if v_completed->'candidateCounts' is null then
    raise exception 'atomic extraction completion did not return its result';
  end if;
  if (select status from public.ril_entities where id='e5100000-0000-4000-8000-000000000015') <> 'proposed' then
    raise exception 'extracted entity did not remain proposed';
  end if;
  if (select status from public.ril_claims where id='f5100000-0000-4000-8000-000000000015') <> 'proposed' then
    raise exception 'extracted claim did not remain proposed';
  end if;
  if (select classification from public.ril_claims where id='f5100000-0000-4000-8000-000000000015') <> 'AI_INFERRED'
     or (select ai_reasoning from public.ril_claims where id='f5100000-0000-4000-8000-000000000015') is null
     or (select suggested_action from public.ril_claims where id='f5100000-0000-4000-8000-000000000015') is null then
    raise exception 'classified AI inference metadata was not persisted on the proposed claim';
  end if;
  if (select count(*) from public.ril_evidence where id in (
    'ab800000-0000-4000-8000-000000000008','ab900000-0000-4000-8000-000000000009'
  )) <> 2 then
    raise exception 'extraction did not persist its exact source evidence';
  end if;

  v_again := public.begin_ril_extraction(
    '10000000-0000-4000-8000-000000000001',
    'a1000000-0000-4000-8000-000000000001',
    'ril-test-key-0001',
    repeat('a',64)
  );
  if v_again->>'state' <> 'completed' or v_again->'result'->'candidateCounts' is null then
    raise exception 'completed extraction was not replayable';
  end if;
end
$extracttest$;
reset role;

-- Browser review batches are atomic: a later invalid target rolls back earlier decisions.
set role authenticated;
select set_config('request.jwt.claim.sub','10000000-0000-4000-8000-000000000001',false);
do $reviewbatch$
begin
  begin
    perform public.review_ril_records(jsonb_build_array(
      jsonb_build_object('kind','claim','id','f1000000-0000-4000-8000-000000000001','action','approve'),
      jsonb_build_object('kind','claim','id','f9999999-0000-4000-8000-000000000099','action','approve')
    ));
    raise exception 'invalid second decision should fail the entire review batch';
  exception when no_data_found then
    null;
  end;
  if (select status from public.ril_claims where id='f1000000-0000-4000-8000-000000000001') <> 'proposed' then
    raise exception 'failed review batch partially approved its first target';
  end if;
  if exists (select 1 from public.ril_reviews where target_id='f1000000-0000-4000-8000-000000000001') then
    raise exception 'failed review batch left an audit event behind';
  end if;
end
$reviewbatch$;
select public.review_ril_records(jsonb_build_array(
  jsonb_build_object('kind','claim','id','f1000000-0000-4000-8000-000000000001','action','approve')
));

-- Browser can review through the owner-checked RPC, but cannot write tables.
select set_config('request.jwt.claim.sub','10000000-0000-4000-8000-000000000001',false);
-- The batch review above has already approved this evidenced claim.
do $$
begin
  if (select count(*) from public.ril_entities) <> 5 then
    raise exception 'owner should see only their own five entities';
  end if;
  if (select count(*) from public.ril_reviews where target_id='f1000000-0000-4000-8000-000000000001') <> 1 then
    raise exception 'review event was not recorded';
  end if;
  if (select confidence_class from public.ril_claims where id='f1000000-0000-4000-8000-000000000001') <> 'unresolved' then
    raise exception 'approval must not upgrade epistemic confidence';
  end if;
  if (select origin from public.ril_evidence where id='a3000000-0000-4000-8000-000000000003') <> 'document_source' then
    raise exception 'approval must not rewrite evidence origin';
  end if;
  begin
    perform public.review_ril_record('entity','e3000000-0000-4000-8000-000000000003','approve');
    raise exception 'entity without evidence was unexpectedly approved';
  exception when sqlstate '55000' then
    null;
  end;
  begin
    perform public.review_ril_record('claim','f3000000-0000-4000-8000-000000000003','approve');
    raise exception 'claim with an unapproved subject entity was unexpectedly approved';
  exception when sqlstate '55000' then
    null;
  end;
  begin
    insert into public.ril_entities(owner_id,scope_type,canonical_name,entity_type)
    values (auth.uid(),'vault','browser write','test');
    raise exception 'authenticated browser unexpectedly inserted an entity';
  exception when insufficient_privilege then
    null;
  end;
end
$$;
reset role;

-- Review events cannot be edited or manually deleted, including by privileged app code.
do $reviewtest$
begin
  begin
    update public.ril_reviews set action='rejected'
     where target_id='f1000000-0000-4000-8000-000000000001';
    raise exception 'expected review update to be rejected';
  exception when sqlstate '55000' then
    null;
  end;
  begin
    delete from public.ril_reviews
     where target_id='f1000000-0000-4000-8000-000000000001';
    raise exception 'expected review deletion to be rejected';
  exception when sqlstate '55000' then
    null;
  end;
  begin
    execute 'truncate public.ril_reviews';
    raise exception 'expected review truncate to be rejected';
  exception when sqlstate '55000' then
    null;
  end;
end
$reviewtest$;

-- Removing one Workspace membership invalidates only that Workspace's evidence;
-- the Vault document and its chunks remain available.
delete from public.workspace_documents
 where workspace_id='d1000000-0000-4000-8000-000000000001'
   and document_id='a2000000-0000-4000-8000-000000000002';
do $$
begin
  if exists (select 1 from public.documents where id='a2000000-0000-4000-8000-000000000002') then
    null;
  else
    raise exception 'Workspace unlink must not delete the Vault document';
  end if;
  if exists (select 1 from public.ril_evidence where id='a8000000-0000-4000-8000-000000000008') then
    raise exception 'Workspace unlink left detached source evidence';
  end if;
  if not exists (
    select 1 from public.workspace_documents
     where workspace_id='d2000000-0000-4000-8000-000000000002'
       and document_id='a2000000-0000-4000-8000-000000000002'
  ) then
    raise exception 'unlinking one Workspace removed the document from another Workspace';
  end if;
  if not exists (select 1 from public.ril_evidence where id='a9000000-0000-4000-8000-000000000009') then
    raise exception 'unlinking one Workspace removed evidence belonging to another Workspace';
  end if;
  if (select status from public.ril_claims where id='f4000000-0000-4000-8000-000000000004') <> 'proposed' then
    raise exception 'unlinking one Workspace changed another Workspace claim';
  end if;
  if (select status from public.ril_entities where id='e3000000-0000-4000-8000-000000000003') <> 'invalidated' then
    raise exception 'Workspace entity linked to an invalidated claim was not invalidated';
  end if;
  if (select status from public.ril_claims where id='f3000000-0000-4000-8000-000000000003') <> 'invalidated' then
    raise exception 'Workspace-only claim should be invalidated after its only evidence is detached';
  end if;
  if (select claim_text from public.ril_claims where id='f3000000-0000-4000-8000-000000000003') <> '[requires review]' then
    raise exception 'Workspace unlink did not scrub source-derived claim text';
  end if;
end
$$;


-- Fixed-point regression: a direct source-backed claim reaches records several
-- typed edges away. Two relationships form a dependency cycle. A surviving
-- second-document context excerpt is ambiguous support and must remain review-only.
insert into public.ril_entities(id,owner_id,scope_type,canonical_name,entity_type,status) values
 ('e8100000-0000-4000-8000-000000000015','10000000-0000-4000-8000-000000000001','vault','Chain A','test','proposed'),
 ('e8200000-0000-4000-8000-000000000016','10000000-0000-4000-8000-000000000001','vault','Chain B','test','proposed'),
 ('e8300000-0000-4000-8000-000000000017','10000000-0000-4000-8000-000000000001','vault','Chain C','test','proposed');
insert into public.ril_claims(id,owner_id,scope_type,subject_entity_id,claim_text,claim_type,status) values
 ('f8100000-0000-4000-8000-000000000015','10000000-0000-4000-8000-000000000001','vault','e8100000-0000-4000-8000-000000000015','Chain source claim','test','proposed'),
 ('f8200000-0000-4000-8000-000000000016','10000000-0000-4000-8000-000000000001','vault','e8200000-0000-4000-8000-000000000016','Chain dependent claim','test','proposed'),
 ('f8300000-0000-4000-8000-000000000017','10000000-0000-4000-8000-000000000001','vault','e8300000-0000-4000-8000-000000000017','Ambiguously supported claim','test','proposed');
insert into public.ril_relationships(id,owner_id,scope_type,source_entity_id,target_entity_id,relationship_type,status) values
 ('94000000-0000-4000-8000-000000000002','10000000-0000-4000-8000-000000000001','vault','e8300000-0000-4000-8000-000000000017','e8100000-0000-4000-8000-000000000015','cycle_a','proposed'),
 ('95000000-0000-4000-8000-000000000003','10000000-0000-4000-8000-000000000001','vault','e8200000-0000-4000-8000-000000000016','e8300000-0000-4000-8000-000000000017','cycle_b','proposed');
insert into public.ril_evidence(id,owner_id,scope_type,target_kind,claim_id,evidence_kind,origin,document_id,chunk_id,excerpt) values
 ('a5100000-0000-4000-8000-000000000015','10000000-0000-4000-8000-000000000001','vault','claim','f8100000-0000-4000-8000-000000000015','supports','document_source','a1000000-0000-4000-8000-000000000001','c1000000-0000-4000-8000-000000000001','The first hunter founded the guild'),
 ('a5100000-0000-4000-8000-000000000016','10000000-0000-4000-8000-000000000001','vault','claim','f8300000-0000-4000-8000-000000000017','context','document_source','a2000000-0000-4000-8000-000000000002','c2000000-0000-4000-8000-000000000002','Workspace-only source states that the guild expanded into trade');

-- The first invalidation must reach the complete multi-hop closure. Repeating
-- it with no forgotten-source evidence left must not append duplicate reviews.
select public.invalidate_ril_document_evidence(
 'a1000000-0000-4000-8000-000000000001',
 '10000000-0000-4000-8000-000000000001', null, 'forget_invalidated'
);
do $fixedpoint$
declare before_count bigint;
begin
  if (select status from public.ril_claims where id='f8200000-0000-4000-8000-000000000016') <> 'invalidated'
     or (select claim_text from public.ril_claims where id='f8200000-0000-4000-8000-000000000016') <> '[requires review]' then
    raise exception 'multi-hop claim dependency was not redacted';
  end if;
  if (select status from public.ril_entities where id='e8200000-0000-4000-8000-000000000016') <> 'invalidated' then
    raise exception 'multi-hop subject entity was not invalidated';
  end if;
  if (select status from public.ril_claims where id='f8300000-0000-4000-8000-000000000017') <> 'needs_review'
     or (select claim_text from public.ril_claims where id='f8300000-0000-4000-8000-000000000017') <> 'Ambiguously supported claim' then
    raise exception 'ambiguous surviving context evidence was not retained as needs_review';
  end if;
  if (select status from public.ril_entities where id='e8300000-0000-4000-8000-000000000017') <> 'needs_review' then
    raise exception 'entity with surviving ambiguous support was not retained for review';
  end if;
  if (select status from public.ril_relationships where id='94000000-0000-4000-8000-000000000002') <> 'invalidated'
     or (select status from public.ril_relationships where id='95000000-0000-4000-8000-000000000003') <> 'invalidated' then
    raise exception 'cyclic relationship dependencies were not invalidated';
  end if;
  if exists (select 1 from public.ril_evidence where document_id='a1000000-0000-4000-8000-000000000001') then
    raise exception 'forgotten document evidence was not fully removed';
  end if;
  select count(*) into before_count from public.ril_reviews;
  perform public.invalidate_ril_document_evidence(
    'a1000000-0000-4000-8000-000000000001',
    '10000000-0000-4000-8000-000000000001', null, 'forget_invalidated'
  );
  if (select count(*) from public.ril_reviews) <> before_count then
    raise exception 'repeated Forget invalidation appended duplicate review events';
  end if;
  if exists (select 1 from public.ril_evidence where id='a5100000-0000-4000-8000-000000000016' and origin <> 'document_source') then
    raise exception 'surviving evidence provenance changed';
  end if;
end
$fixedpoint$;

-- Exercise the real existing Forget completion RPC with a synthetic valid lease.
-- No Storage API call is made; storage_purged_at is set only in this disposable DB fixture.
select public.begin_forget(
 'a1000000-0000-4000-8000-000000000001',
 '10000000-0000-4000-8000-000000000001'
);
update public.processing_jobs
   set status='processing',
       claim_token='f0000000-0000-4000-8000-000000000000',
       locked_until=clock_timestamp() + interval '5 minutes',
       storage_purged_at=clock_timestamp()
 where owner_id='10000000-0000-4000-8000-000000000001'
   and idempotency_key='forget:a1000000-0000-4000-8000-000000000001';

select public.finish_forget(
 'a1000000-0000-4000-8000-000000000001',
 '10000000-0000-4000-8000-000000000001',
 (select id from public.processing_jobs where idempotency_key='forget:a1000000-0000-4000-8000-000000000001'),
 'f0000000-0000-4000-8000-000000000000'
);

do $$
begin
  if exists (select 1 from public.documents where id='a1000000-0000-4000-8000-000000000001') then
    raise exception 'Forget did not delete the document';
  end if;
  if exists (select 1 from public.ril_evidence where document_id='a1000000-0000-4000-8000-000000000001') then
    raise exception 'Forget left source evidence behind';
  end if;
  if exists (select 1 from public.ril_evidence where id='a7000000-0000-4000-8000-000000000007') then
    raise exception 'Forget left derived inference evidence behind';
  end if;
  if (select status from public.ril_entities where id='e1000000-0000-4000-8000-000000000001') <> 'invalidated' then
    raise exception 'source-only entity was not invalidated';
  end if;
  if (select canonical_name from public.ril_entities where id='e1000000-0000-4000-8000-000000000001') <> '[requires review]' then
    raise exception 'source-derived entity name was not scrubbed';
  end if;
  if (select status from public.ril_claims where id='f1000000-0000-4000-8000-000000000001') <> 'needs_review' then
    raise exception 'claim with surviving user-confirmed evidence must require review';
  end if;
  if (select claim_text from public.ril_claims where id='f1000000-0000-4000-8000-000000000001') <> 'The first hunter founded the guild.' then
    raise exception 'Forget must preserve claim text supported by independent user-confirmed evidence';
  end if;
  if (select status from public.ril_claims where id='f2000000-0000-4000-8000-000000000002') <> 'invalidated' then
    raise exception 'inference-only claim should be invalidated';
  end if;
  if (select status from public.ril_relationships where id='91000000-0000-4000-8000-000000000001') <> 'invalidated' then
    raise exception 'source-only relationship should be invalidated';
  end if;
  if not exists (
    select 1 from public.ril_reviews
     where target_kind='claim'
       and target_id='f1000000-0000-4000-8000-000000000001'
       and action='forget_invalidated'
       and new_status='needs_review'
  ) then
    raise exception 'Forget invalidation audit event is missing';
  end if;
end
$$;

-- The second owner cannot read the first owner's knowledge.
set role authenticated;
select set_config('request.jwt.claim.sub','20000000-0000-4000-8000-000000000002',false);
do $$
begin
  if (select count(*) from public.ril_entities) <> 0 then
    raise exception 'RLS leaked another owner''s RIL entities';
  end if;
  if (select count(*) from public.ril_claims) <> 0 then
    raise exception 'RLS leaked another owner''s RIL claims';
  end if;
end
$$;
reset role;


-- Migration 011 ACL and the five-table RIL contract are checked in the same
-- isolated database that applies migration 012. No live database is involved.
do $migration_contract$
declare
  v_name text;
begin
  foreach v_name in array array['ril_entities','ril_claims','ril_relationships','ril_evidence','ril_reviews'] loop
    if to_regclass('public.' || v_name) is null then
      raise exception 'migration 012 missing RIL table %', v_name;
    end if;
    if not (select relrowsecurity from pg_class where oid = to_regclass('public.' || v_name)) then
      raise exception 'RLS is not enabled on %', v_name;
    end if;
  end loop;
  if to_regprocedure('public.search_chunks_keyword(text,text,uuid,integer)') is null then
    raise exception 'migration 011 keyword RPC signature is missing';
  end if;
  if has_function_privilege('anon','public.search_chunks_keyword(text,text,uuid,integer)','EXECUTE')
     or has_function_privilege('service_role','public.search_chunks_keyword(text,text,uuid,integer)','EXECUTE')
     or not has_function_privilege('authenticated','public.search_chunks_keyword(text,text,uuid,integer)','EXECUTE') then
    raise exception 'migration 011 keyword RPC ACL is not authenticated-only';
  end if;
  if not has_function_privilege('service_role','public.persist_ril_extraction(uuid,uuid,uuid,text,uuid,jsonb,jsonb,jsonb,jsonb,jsonb)','EXECUTE') then
    raise exception 'migration 012 persist RPC is not granted to service_role';
  end if;
  if has_function_privilege('authenticated','public.persist_ril_extraction(uuid,uuid,uuid,text,uuid,jsonb,jsonb,jsonb,jsonb,jsonb)','EXECUTE')
     or has_function_privilege('anon','public.persist_ril_extraction(uuid,uuid,uuid,text,uuid,jsonb,jsonb,jsonb,jsonb,jsonb)','EXECUTE') then
    raise exception 'migration 012 persist RPC is exposed to browser roles';
  end if;
end
$migration_contract$;

\echo 'RIL foundation integration tests passed.'

do $$ declare v jsonb;j uuid;t uuid;begin v:=public.begin_ril_extraction('10000000-0000-4000-8000-000000000001','a1000000-0000-4000-8000-000000000001','lease-renewal-test-001',repeat('a',64));j:=(v->>'jobId')::uuid;t:=(v->>'claimToken')::uuid;if public.renew_ril_extraction_lease(j,t,interval '5 minutes') is distinct from true then raise exception 'valid renewal failed';end if;if public.renew_ril_extraction_lease(j,gen_random_uuid(),interval '5 minutes') is distinct from false then raise exception 'stale token renewed';end if;update public.processing_jobs set locked_until=clock_timestamp()-interval '1 second' where id=j;if public.renew_ril_extraction_lease(j,t,interval '5 minutes') is distinct from false then raise exception 'expired lease resurrected';end if;if has_function_privilege('authenticated','public.renew_ril_extraction_lease(uuid,uuid,interval)','EXECUTE') then raise exception 'authenticated can renew lease';end if;end $$;

\echo 'RIL foundation and lease renewal integration tests passed.'

-- Upgrade migration 015 adds classification/reasoning fields and updates the
-- atomic persistence RPC while keeping candidate status proposed by default.
do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema='public' and table_name='ril_claims' and column_name='classification')
     or not exists (select 1 from information_schema.columns where table_schema='public' and table_name='ril_relationships' and column_name='ai_reasoning')
     or to_regprocedure('public.persist_ril_extraction(uuid,uuid,uuid,text,uuid,jsonb,jsonb,jsonb,jsonb,jsonb)') is null then
    raise exception 'Nodusiam classified extraction migration 015 was not applied';
  end if;
end
$$;
