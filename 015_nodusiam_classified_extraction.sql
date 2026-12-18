-- Nodusiam AI-assisted extraction metadata; ordered migration only, not auto-applied.
begin;
alter table public.ril_entities add column if not exists classification text not null default 'SOURCE_ESTABLISHED' check (classification in ('SOURCE_ESTABLISHED','AI_INFERRED','AI_SUGGESTED_CONNECTION','CONFLICTING_EVIDENCE','INSUFFICIENT_EVIDENCE'));
alter table public.ril_entities add column if not exists ai_reasoning text;
alter table public.ril_entities add column if not exists limitations text;
alter table public.ril_entities add column if not exists suggested_action text;
alter table public.ril_claims add column if not exists classification text not null default 'SOURCE_ESTABLISHED' check (classification in ('SOURCE_ESTABLISHED','AI_INFERRED','AI_SUGGESTED_CONNECTION','CONFLICTING_EVIDENCE','INSUFFICIENT_EVIDENCE'));
alter table public.ril_claims add column if not exists ai_reasoning text;
alter table public.ril_claims add column if not exists limitations text;
alter table public.ril_claims add column if not exists suggested_action text;
alter table public.ril_relationships add column if not exists classification text not null default 'SOURCE_ESTABLISHED' check (classification in ('SOURCE_ESTABLISHED','AI_INFERRED','AI_SUGGESTED_CONNECTION','CONFLICTING_EVIDENCE','INSUFFICIENT_EVIDENCE'));
alter table public.ril_relationships add column if not exists ai_reasoning text;
alter table public.ril_relationships add column if not exists limitations text;
alter table public.ril_relationships add column if not exists suggested_action text;
create or replace function public.persist_ril_extraction(
 p_job uuid,p_token uuid,p_owner uuid,p_scope text,p_workspace uuid,
 p_entities jsonb,p_claims jsonb,p_relationships jsonb,p_evidence jsonb,p_result jsonb
) returns jsonb language plpgsql security definer set search_path = '' as $persist$
declare
  v_job public.processing_jobs;
begin
  select * into v_job from public.processing_jobs
   where id=p_job and owner_id=p_owner and job_type='ril_extract'
     and status='processing' and claim_token=p_token and locked_until>=now()
   for update;
  if not found then raise exception 'RIL extraction lease lost' using errcode = '55000'; end if;
  if p_scope is null or p_scope not in ('vault','workspace')
     or (p_scope='vault' and p_workspace is not null)
     or (p_scope='workspace' and p_workspace is null)
     or p_entities is null or jsonb_typeof(p_entities) is distinct from 'array'
     or p_claims is null or jsonb_typeof(p_claims) is distinct from 'array'
     or p_relationships is null or jsonb_typeof(p_relationships) is distinct from 'array'
     or p_evidence is null or jsonb_typeof(p_evidence) is distinct from 'array' then
    raise exception 'invalid RIL extraction payload' using errcode = '22023';
  end if;
  if jsonb_array_length(p_entities)>20 or jsonb_array_length(p_claims)>30
     or jsonb_array_length(p_relationships)>20 or jsonb_array_length(p_evidence)>150 then
    raise exception 'RIL extraction payload exceeds candidate limits' using errcode = '22023';
  end if;
  insert into public.ril_entities(id,owner_id,scope_type,workspace_id,canonical_name,entity_type,description,aliases,confidence_class,classification,ai_reasoning,limitations,suggested_action)
  select x.id,p_owner,p_scope,p_workspace,x.canonical_name,x.entity_type,x.description,
         coalesce(x.aliases,'{}'::text[]),coalesce(x.confidence_class,'unresolved'),coalesce(x.classification,'SOURCE_ESTABLISHED'),x.ai_reasoning,x.limitations,x.suggested_action
    from jsonb_to_recordset(p_entities) as x(id uuid,canonical_name text,entity_type text,description text,aliases text[],confidence_class text,classification text,ai_reasoning text,limitations text,suggested_action text);
  insert into public.ril_claims(id,owner_id,scope_type,workspace_id,subject_entity_id,claim_text,claim_type,temporal_expression,confidence_class,classification,ai_reasoning,limitations,suggested_action)
  select x.id,p_owner,p_scope,p_workspace,x.subject_entity_id,x.claim_text,x.claim_type,x.temporal_expression,coalesce(x.confidence_class,'unresolved'),coalesce(x.classification,'SOURCE_ESTABLISHED'),x.ai_reasoning,x.limitations,x.suggested_action
    from jsonb_to_recordset(p_claims) as x(id uuid,subject_entity_id uuid,claim_text text,claim_type text,temporal_expression text,confidence_class text,classification text,ai_reasoning text,limitations text,suggested_action text);
  insert into public.ril_relationships(id,owner_id,scope_type,workspace_id,source_entity_id,target_entity_id,relationship_type,description,temporal_expression,confidence_class,classification,ai_reasoning,limitations,suggested_action)
  select x.id,p_owner,p_scope,p_workspace,x.source_entity_id,x.target_entity_id,x.relationship_type,x.description,x.temporal_expression,coalesce(x.confidence_class,'unresolved'),coalesce(x.classification,'SOURCE_ESTABLISHED'),x.ai_reasoning,x.limitations,x.suggested_action
    from jsonb_to_recordset(p_relationships) as x(id uuid,source_entity_id uuid,target_entity_id uuid,relationship_type text,description text,temporal_expression text,confidence_class text,classification text,ai_reasoning text,limitations text,suggested_action text);
  insert into public.ril_evidence(id,owner_id,scope_type,workspace_id,target_kind,entity_id,claim_id,relationship_id,evidence_kind,origin,document_id,chunk_id,excerpt)
  select x.id,p_owner,p_scope,p_workspace,x.target_kind,x.entity_id,x.claim_id,x.relationship_id,x.evidence_kind,'document_source',x.document_id,x.chunk_id,x.excerpt
    from jsonb_to_recordset(p_evidence) as x(id uuid,target_kind text,entity_id uuid,claim_id uuid,relationship_id uuid,evidence_kind text,document_id uuid,chunk_id uuid,excerpt text);
  if exists (
    select 1 from public.ril_entities e where e.owner_id=p_owner and e.status='proposed'
      and e.id in (select (value->>'id')::uuid from jsonb_array_elements(p_entities))
      and not exists (select 1 from public.ril_evidence ev where ev.target_kind='entity' and ev.entity_id=e.id)
  ) or exists (
    select 1 from public.ril_claims c where c.owner_id=p_owner and c.status='proposed'
      and c.id in (select (value->>'id')::uuid from jsonb_array_elements(p_claims))
      and not exists (select 1 from public.ril_evidence ev where ev.target_kind='claim' and ev.claim_id=c.id)
  ) or exists (
    select 1 from public.ril_relationships r where r.owner_id=p_owner and r.status='proposed'
      and r.id in (select (value->>'id')::uuid from jsonb_array_elements(p_relationships))
      and not exists (select 1 from public.ril_evidence ev where ev.target_kind='relationship' and ev.relationship_id=r.id)
  ) then
    raise exception 'every RIL candidate requires evidence' using errcode = '55000';
  end if;
  update public.processing_jobs set status='completed',stage='completed',
    checkpoint=checkpoint || jsonb_build_object('result',coalesce(p_result,'{}'::jsonb)),
    claim_token=null,locked_by=null,locked_until=null,last_error=null,next_retry_at=now()
   where id=p_job and status='processing' and claim_token=p_token and locked_until>=now();
  if not found then raise exception 'RIL extraction lease lost during persistence' using errcode = '55000'; end if;
  return coalesce(p_result,'{}'::jsonb);
end;
$persist$;
commit;
