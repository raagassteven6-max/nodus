-- =====================================================================
-- Nodus RIL Foundation (proposed SQL; migration number unassigned)
-- STATUS: PROPOSED. Do not apply to a live database until the live
-- migration ledger and release prerequisites are independently verified.
--
-- Five relational primitives: entities, claims, relationships, evidence,
-- and append-only review history. No graph database or vector index.
--
-- Forget and Workspace unlink both invalidate source-dependent evidence
-- through the existing transactional lifecycle. The Forget Worker itself
-- remains unchanged and continues to call finish_forget().
-- =====================================================================

begin;

do $$
begin
  if to_regclass('public.documents') is null
     or to_regclass('public.chunks') is null
     or to_regclass('public.workspaces') is null
     or to_regclass('public.workspace_documents') is null
     or to_regprocedure('public.finish_forget(uuid,uuid,uuid,uuid)') is null
     or to_regprocedure('auth.uid()') is null then
    raise exception 'RIL foundation requires the current Nodus core schema and Forget contract';
  end if;
end
$$;

-- A composite key is required so Workspace evidence can only cite a document
-- that is currently a member of that exact Workspace.
create unique index if not exists workspace_documents_scope_uq
  on public.workspace_documents (workspace_id, document_id, owner_id);

-- ---------------------------------------------------------------------
-- 1. Entities
-- ---------------------------------------------------------------------
create table public.ril_entities (
  id                 uuid primary key default gen_random_uuid(),
  owner_id           uuid not null references auth.users(id) on delete cascade,
  scope_type         text not null check (scope_type in ('vault','workspace')),
  workspace_id       uuid,
  canonical_name     text not null check (char_length(canonical_name) between 1 and 240),
  entity_type        text not null check (char_length(entity_type) between 1 and 80),
  description        text check (description is null or char_length(description) <= 4000),
  aliases            text[] not null default '{}'::text[],
  status             text not null default 'proposed'
                     check (status in ('proposed','approved','rejected','disputed','needs_review','invalidated','superseded')),
  confidence_class   text not null default 'unresolved'
                     check (confidence_class in ('direct','corroborated','strong_inference','tentative','unresolved')),
  supersedes_entity_id uuid,
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  constraint ril_entities_scope_ck check (
    (scope_type = 'vault' and workspace_id is null) or
    (scope_type = 'workspace' and workspace_id is not null)
  ),
  constraint ril_entities_id_scope_uq unique (id, owner_id, scope_type, workspace_id),
  constraint ril_entities_id_scope3_uq unique (id, owner_id, scope_type),
  constraint ril_entities_not_self_superseded_ck check (supersedes_entity_id is null or supersedes_entity_id <> id),
  constraint ril_entities_workspace_fk foreign key (workspace_id, owner_id)
    references public.workspaces(id, owner_id) on delete cascade,
  constraint ril_entities_supersedes_fk foreign key (supersedes_entity_id, owner_id, scope_type, workspace_id)
    references public.ril_entities(id, owner_id, scope_type, workspace_id)
    on delete set null (supersedes_entity_id),
  constraint ril_entities_supersedes_scope_fk foreign key (supersedes_entity_id, owner_id, scope_type)
    references public.ril_entities(id, owner_id, scope_type) on delete set null (supersedes_entity_id)
);

create index ril_entities_owner_scope_status_idx
  on public.ril_entities (owner_id, scope_type, workspace_id, status);
create index ril_entities_name_idx
  on public.ril_entities (owner_id, lower(canonical_name));

-- ---------------------------------------------------------------------
-- 2. Claims
-- ---------------------------------------------------------------------
create table public.ril_claims (
  id                   uuid primary key default gen_random_uuid(),
  owner_id             uuid not null references auth.users(id) on delete cascade,
  scope_type           text not null check (scope_type in ('vault','workspace')),
  workspace_id         uuid,
  subject_entity_id    uuid,
  claim_text           text not null check (char_length(claim_text) between 1 and 5000),
  claim_type           text not null check (char_length(claim_type) between 1 and 80),
  temporal_expression  text check (temporal_expression is null or char_length(temporal_expression) <= 300),
  status               text not null default 'proposed'
                       check (status in ('proposed','approved','rejected','disputed','needs_review','invalidated','superseded')),
  confidence_class     text not null default 'unresolved'
                       check (confidence_class in ('direct','corroborated','strong_inference','tentative','unresolved')),
  supersedes_claim_id  uuid,
  created_at           timestamptz not null default now(),
  updated_at           timestamptz not null default now(),
  constraint ril_claims_scope_ck check (
    (scope_type = 'vault' and workspace_id is null) or
    (scope_type = 'workspace' and workspace_id is not null)
  ),
  constraint ril_claims_id_scope_uq unique (id, owner_id, scope_type, workspace_id),
  constraint ril_claims_id_scope3_uq unique (id, owner_id, scope_type),
  constraint ril_claims_not_self_superseded_ck check (supersedes_claim_id is null or supersedes_claim_id <> id),
  constraint ril_claims_workspace_fk foreign key (workspace_id, owner_id)
    references public.workspaces(id, owner_id) on delete cascade,
  constraint ril_claims_subject_fk foreign key (subject_entity_id, owner_id, scope_type, workspace_id)
    references public.ril_entities(id, owner_id, scope_type, workspace_id)
    on delete set null (subject_entity_id),
  constraint ril_claims_subject_scope_fk foreign key (subject_entity_id, owner_id, scope_type)
    references public.ril_entities(id, owner_id, scope_type) on delete set null (subject_entity_id),
  constraint ril_claims_supersedes_fk foreign key (supersedes_claim_id, owner_id, scope_type, workspace_id)
    references public.ril_claims(id, owner_id, scope_type, workspace_id)
    on delete set null (supersedes_claim_id),
  constraint ril_claims_supersedes_scope_fk foreign key (supersedes_claim_id, owner_id, scope_type)
    references public.ril_claims(id, owner_id, scope_type) on delete set null (supersedes_claim_id)
);

create index ril_claims_owner_scope_status_idx
  on public.ril_claims (owner_id, scope_type, workspace_id, status);
create index ril_claims_subject_idx on public.ril_claims (subject_entity_id);

-- ---------------------------------------------------------------------
-- 3. Relationships
-- ---------------------------------------------------------------------
create table public.ril_relationships (
  id                       uuid primary key default gen_random_uuid(),
  owner_id                 uuid not null references auth.users(id) on delete cascade,
  scope_type               text not null check (scope_type in ('vault','workspace')),
  workspace_id             uuid,
  source_entity_id         uuid not null,
  target_entity_id         uuid not null,
  relationship_type        text not null check (char_length(relationship_type) between 1 and 100),
  description              text check (description is null or char_length(description) <= 3000),
  temporal_expression      text check (temporal_expression is null or char_length(temporal_expression) <= 300),
  status                   text not null default 'proposed'
                           check (status in ('proposed','approved','rejected','disputed','needs_review','invalidated','superseded')),
  confidence_class         text not null default 'unresolved'
                           check (confidence_class in ('direct','corroborated','strong_inference','tentative','unresolved')),
  supersedes_relationship_id uuid,
  created_at               timestamptz not null default now(),
  updated_at               timestamptz not null default now(),
  constraint ril_relationships_scope_ck check (
    (scope_type = 'vault' and workspace_id is null) or
    (scope_type = 'workspace' and workspace_id is not null)
  ),
  constraint ril_relationships_not_self_ck check (source_entity_id <> target_entity_id),
  constraint ril_relationships_id_scope_uq unique (id, owner_id, scope_type, workspace_id),
  constraint ril_relationships_id_scope3_uq unique (id, owner_id, scope_type),
  constraint ril_relationships_not_self_superseded_ck check (supersedes_relationship_id is null or supersedes_relationship_id <> id),
  constraint ril_relationships_workspace_fk foreign key (workspace_id, owner_id)
    references public.workspaces(id, owner_id) on delete cascade,
  constraint ril_relationships_source_fk foreign key (source_entity_id, owner_id, scope_type, workspace_id)
    references public.ril_entities(id, owner_id, scope_type, workspace_id) on delete cascade,
  constraint ril_relationships_source_scope_fk foreign key (source_entity_id, owner_id, scope_type)
    references public.ril_entities(id, owner_id, scope_type) on delete cascade,
  constraint ril_relationships_target_fk foreign key (target_entity_id, owner_id, scope_type, workspace_id)
    references public.ril_entities(id, owner_id, scope_type, workspace_id) on delete cascade,
  constraint ril_relationships_target_scope_fk foreign key (target_entity_id, owner_id, scope_type)
    references public.ril_entities(id, owner_id, scope_type) on delete cascade,
  constraint ril_relationships_supersedes_fk foreign key (supersedes_relationship_id, owner_id, scope_type, workspace_id)
    references public.ril_relationships(id, owner_id, scope_type, workspace_id)
    on delete set null (supersedes_relationship_id),
  constraint ril_relationships_supersedes_scope_fk foreign key (supersedes_relationship_id, owner_id, scope_type)
    references public.ril_relationships(id, owner_id, scope_type) on delete set null (supersedes_relationship_id)
);

create index ril_relationships_owner_scope_status_idx
  on public.ril_relationships (owner_id, scope_type, workspace_id, status);
create index ril_relationships_source_idx on public.ril_relationships (source_entity_id);
create index ril_relationships_target_idx on public.ril_relationships (target_entity_id);

-- ---------------------------------------------------------------------
-- 4. Evidence
-- origin and evidence role are deliberately separate dimensions.
-- A user-confirmed assertion means a fact directly entered by the user;
-- approving a document-derived candidate does NOT change its origin.
-- Model-inference evidence must point to an existing same-scope evidence row.
-- ---------------------------------------------------------------------
create table public.ril_evidence (
  id                       uuid primary key default gen_random_uuid(),
  owner_id                 uuid not null references auth.users(id) on delete cascade,
  scope_type               text not null check (scope_type in ('vault','workspace')),
  workspace_id             uuid,
  target_kind              text not null check (target_kind in ('entity','claim','relationship')),
  entity_id                uuid,
  claim_id                 uuid,
  relationship_id          uuid,
  evidence_kind            text not null default 'supports'
                           check (evidence_kind in ('mention','supports','challenges','context')),
  origin                   text not null
                           check (origin in ('document_source','user_confirmed','model_inference')),
  document_id              uuid,
  chunk_id                 uuid,
  excerpt                  text check (excerpt is null or char_length(excerpt) <= 1200),
  user_assertion           text check (user_assertion is null or char_length(user_assertion) between 1 and 2000),
  inference_rationale      text check (inference_rationale is null or char_length(inference_rationale) between 1 and 2000),
  derived_from_evidence_id uuid,
  created_at               timestamptz not null default now(),
  constraint ril_evidence_scope_ck check (
    (scope_type = 'vault' and workspace_id is null) or
    (scope_type = 'workspace' and workspace_id is not null)
  ),
  constraint ril_evidence_target_ck check (
    (target_kind = 'entity' and entity_id is not null and claim_id is null and relationship_id is null) or
    (target_kind = 'claim' and entity_id is null and claim_id is not null and relationship_id is null) or
    (target_kind = 'relationship' and entity_id is null and claim_id is null and relationship_id is not null)
  ),
  constraint ril_evidence_origin_ck check (
    (origin = 'document_source' and document_id is not null and chunk_id is not null
      and excerpt is not null and char_length(excerpt) > 0
      and user_assertion is null and inference_rationale is null and derived_from_evidence_id is null) or
    (origin = 'user_confirmed' and document_id is null and chunk_id is null
      and excerpt is null and user_assertion is not null
      and inference_rationale is null and derived_from_evidence_id is null) or
    (origin = 'model_inference' and document_id is null and chunk_id is null
      and excerpt is null and user_assertion is null
      and inference_rationale is not null and derived_from_evidence_id is not null)
  ),
  constraint ril_evidence_id_scope_uq unique (id, owner_id, scope_type, workspace_id),
  constraint ril_evidence_id_scope3_uq unique (id, owner_id, scope_type),
  constraint ril_evidence_workspace_fk foreign key (workspace_id, owner_id)
    references public.workspaces(id, owner_id) on delete cascade,
  constraint ril_evidence_entity_fk foreign key (entity_id, owner_id, scope_type, workspace_id)
    references public.ril_entities(id, owner_id, scope_type, workspace_id) on delete cascade,
  constraint ril_evidence_entity_scope_fk foreign key (entity_id, owner_id, scope_type)
    references public.ril_entities(id, owner_id, scope_type) on delete cascade,
  constraint ril_evidence_claim_fk foreign key (claim_id, owner_id, scope_type, workspace_id)
    references public.ril_claims(id, owner_id, scope_type, workspace_id) on delete cascade,
  constraint ril_evidence_claim_scope_fk foreign key (claim_id, owner_id, scope_type)
    references public.ril_claims(id, owner_id, scope_type) on delete cascade,
  constraint ril_evidence_relationship_fk foreign key (relationship_id, owner_id, scope_type, workspace_id)
    references public.ril_relationships(id, owner_id, scope_type, workspace_id) on delete cascade,
  constraint ril_evidence_relationship_scope_fk foreign key (relationship_id, owner_id, scope_type)
    references public.ril_relationships(id, owner_id, scope_type) on delete cascade,
  constraint ril_evidence_document_fk foreign key (document_id, owner_id)
    references public.documents(id, owner_id) on delete cascade,
  constraint ril_evidence_chunk_fk foreign key (chunk_id, document_id, owner_id)
    references public.chunks(id, document_id, owner_id) on delete cascade,
  constraint ril_evidence_workspace_document_fk foreign key (workspace_id, document_id, owner_id)
    references public.workspace_documents(workspace_id, document_id, owner_id) on delete cascade,
  constraint ril_evidence_derived_fk foreign key (derived_from_evidence_id, owner_id, scope_type, workspace_id)
    references public.ril_evidence(id, owner_id, scope_type, workspace_id) on delete cascade,
  constraint ril_evidence_derived_scope_fk foreign key (derived_from_evidence_id, owner_id, scope_type)
    references public.ril_evidence(id, owner_id, scope_type) on delete cascade,
  constraint ril_evidence_not_self_derived_ck check (derived_from_evidence_id is null or derived_from_evidence_id <> id)
);

create index ril_evidence_target_entity_idx on public.ril_evidence (entity_id) where entity_id is not null;
create index ril_evidence_target_claim_idx on public.ril_evidence (claim_id) where claim_id is not null;
create index ril_evidence_target_relationship_idx on public.ril_evidence (relationship_id) where relationship_id is not null;
create index ril_evidence_document_idx on public.ril_evidence (document_id) where document_id is not null;
create index ril_evidence_derived_idx on public.ril_evidence (derived_from_evidence_id) where derived_from_evidence_id is not null;
create index ril_evidence_owner_scope_idx on public.ril_evidence (owner_id, scope_type, workspace_id);

-- ---------------------------------------------------------------------
-- 5. Append-only review history.
-- No free-text notes or copied source content are stored here. The log
-- preserves decisions and lifecycle transitions, not forgotten material.
-- target_id deliberately has no FK so audit metadata survives target cleanup.
-- ---------------------------------------------------------------------
create table public.ril_reviews (
  id             uuid primary key default gen_random_uuid(),
  owner_id       uuid not null references auth.users(id) on delete cascade,
  scope_type     text not null check (scope_type in ('vault','workspace')),
  workspace_id   uuid,
  target_kind    text not null check (target_kind in ('entity','claim','relationship')),
  target_id      uuid not null,
  action         text not null check (action in (
                   'approved','rejected','deferred','disputed',
                   'forget_invalidated','scope_detached')),
  previous_status text,
  new_status      text,
  actor_id       uuid, -- owner-only actor in the single-user review model; no secondary FK mutation
  created_at     timestamptz not null default now(),
  constraint ril_reviews_scope_ck check (
    (scope_type = 'vault' and workspace_id is null) or
    (scope_type = 'workspace' and workspace_id is not null)
  ),
  constraint ril_reviews_actor_owner_ck check (actor_id is null or actor_id = owner_id)
);

create index ril_reviews_target_history_idx
  on public.ril_reviews (owner_id, target_kind, target_id, created_at desc);

-- Review history is immutable even to the backend role. Owner/account deletion
-- may still cascade through the auth.users FK (nested FK trigger execution).
create function public.ril_reviews_append_only()
returns trigger language plpgsql set search_path = '' as $review$
begin
  if tg_op = 'TRUNCATE' then
    raise exception 'RIL review history is append-only' using errcode = '55000';
  end if;
  if tg_op = 'UPDATE' then
    raise exception 'RIL review history is append-only' using errcode = '55000';
  end if;
  if tg_op = 'DELETE' and pg_trigger_depth() <= 1 then
    raise exception 'RIL review history is append-only' using errcode = '55000';
  end if;
  return old;
end;
$review$;
create trigger ril_reviews_no_mutation before update or delete on public.ril_reviews
  for each row execute function public.ril_reviews_append_only();
create trigger ril_reviews_no_truncate before truncate on public.ril_reviews
  for each statement execute function public.ril_reviews_append_only();

-- Keep provenance immutable. A future correction creates a new evidence/knowledge
-- record and review event; it does not rewrite where existing evidence came from.
create function public.ril_evidence_immutable()
returns trigger language plpgsql set search_path = '' as $$
begin
  raise exception 'RIL evidence provenance is immutable; create a new evidence record' using errcode = '55000';
end;
$$;
create trigger ril_evidence_no_update before update on public.ril_evidence
  for each row execute function public.ril_evidence_immutable();

create trigger ril_entities_updated_at before update on public.ril_entities
  for each row execute function public.set_updated_at();
create trigger ril_claims_updated_at before update on public.ril_claims
  for each row execute function public.set_updated_at();
create trigger ril_relationships_updated_at before update on public.ril_relationships
  for each row execute function public.set_updated_at();

-- Evidence is accepted only for a live, ready source. Excerpts must be exact
-- substrings of the cited chunk; normalization rules can be added explicitly later.
create function public.assert_ril_evidence_source()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  d public.documents;
  c public.chunks;
begin
  if new.origin = 'model_inference' then
    if not exists (
      select 1 from public.ril_evidence parent
       where parent.id = new.derived_from_evidence_id
         and parent.owner_id = new.owner_id
         and parent.scope_type = new.scope_type
         and parent.workspace_id is not distinct from new.workspace_id
    ) then
      raise exception 'model-inference evidence must derive from evidence in the exact same scope' using errcode = '42501';
    end if;
  end if;
  if new.origin <> 'document_source' then return new; end if;

  select * into d from public.documents
   where id = new.document_id and owner_id = new.owner_id
   for share;
  if not found or d.deleted_at is not null or d.status not in ('ready','ready_keyword_only') then
    raise exception 'RIL evidence requires a live, ready source document' using errcode = '55000';
  end if;

  select * into c from public.chunks
   where id = new.chunk_id and document_id = new.document_id and owner_id = new.owner_id;
  if not found or position(new.excerpt in c.content) = 0 then
    raise exception 'RIL excerpt is not an exact substring of the cited chunk' using errcode = '22023';
  end if;

  if new.scope_type = 'workspace' and not exists (
    select 1 from public.workspace_documents wd
     where wd.workspace_id = new.workspace_id
       and wd.document_id = new.document_id
       and wd.owner_id = new.owner_id
  ) then
    raise exception 'RIL source document is not a member of the selected Workspace' using errcode = '42501';
  end if;
  return new;
end;
$$;
create trigger ril_evidence_source_live before insert on public.ril_evidence
  for each row execute function public.assert_ril_evidence_source();

-- Nullable workspace_id cannot participate in a MATCH SIMPLE composite FK for Vault scope.
-- These checks close that NULL-key gap for every same-scope reference.
create function public.assert_ril_reference_scope()
returns trigger language plpgsql security definer set search_path = '' as $ril$
declare v_workspace uuid;
begin
  if tg_table_name = 'ril_entities' then
    if new.supersedes_entity_id is not null then
      select workspace_id into v_workspace from public.ril_entities
       where id = new.supersedes_entity_id and owner_id = new.owner_id and scope_type = new.scope_type;
      if not found or v_workspace is distinct from new.workspace_id then
        raise exception 'superseded entity must belong to the exact same owner and scope' using errcode = '42501';
      end if;
    end if;
  elsif tg_table_name = 'ril_claims' then
    if new.subject_entity_id is not null then
      select workspace_id into v_workspace from public.ril_entities
       where id = new.subject_entity_id and owner_id = new.owner_id and scope_type = new.scope_type;
      if not found or v_workspace is distinct from new.workspace_id then
        raise exception 'claim subject must belong to the exact same owner and scope' using errcode = '42501';
      end if;
    end if;
    if new.supersedes_claim_id is not null then
      select workspace_id into v_workspace from public.ril_claims
       where id = new.supersedes_claim_id and owner_id = new.owner_id and scope_type = new.scope_type;
      if not found or v_workspace is distinct from new.workspace_id then
        raise exception 'superseded claim must belong to the exact same owner and scope' using errcode = '42501';
      end if;
    end if;
  elsif tg_table_name = 'ril_relationships' then
    select workspace_id into v_workspace from public.ril_entities
     where id = new.source_entity_id and owner_id = new.owner_id and scope_type = new.scope_type;
    if not found or v_workspace is distinct from new.workspace_id then
      raise exception 'relationship source entity must belong to the exact same owner and scope' using errcode = '42501';
    end if;
    select workspace_id into v_workspace from public.ril_entities
     where id = new.target_entity_id and owner_id = new.owner_id and scope_type = new.scope_type;
    if not found or v_workspace is distinct from new.workspace_id then
      raise exception 'relationship target entity must belong to the exact same owner and scope' using errcode = '42501';
    end if;
    if new.supersedes_relationship_id is not null then
      select workspace_id into v_workspace from public.ril_relationships
       where id = new.supersedes_relationship_id and owner_id = new.owner_id and scope_type = new.scope_type;
      if not found or v_workspace is distinct from new.workspace_id then
        raise exception 'superseded relationship must belong to the exact same owner and scope' using errcode = '42501';
      end if;
    end if;
  elsif tg_table_name = 'ril_evidence' then
    if new.target_kind = 'entity' then
      select workspace_id into v_workspace from public.ril_entities
       where id = new.entity_id and owner_id = new.owner_id and scope_type = new.scope_type;
    elsif new.target_kind = 'claim' then
      select workspace_id into v_workspace from public.ril_claims
       where id = new.claim_id and owner_id = new.owner_id and scope_type = new.scope_type;
    else
      select workspace_id into v_workspace from public.ril_relationships
       where id = new.relationship_id and owner_id = new.owner_id and scope_type = new.scope_type;
    end if;
    if not found or v_workspace is distinct from new.workspace_id then
      raise exception 'RIL evidence target must belong to the exact same owner and scope' using errcode = '42501';
    end if;
    if new.derived_from_evidence_id is not null then
      select workspace_id into v_workspace from public.ril_evidence
       where id = new.derived_from_evidence_id and owner_id = new.owner_id and scope_type = new.scope_type;
      if not found or v_workspace is distinct from new.workspace_id then
        raise exception 'derived evidence must belong to the exact same owner and scope' using errcode = '42501';
      end if;
    end if;
  end if;
  return new;
end;
$ril$;
create trigger ril_entities_reference_scope before insert or update on public.ril_entities
  for each row execute function public.assert_ril_reference_scope();
create trigger ril_claims_reference_scope before insert or update on public.ril_claims
  for each row execute function public.assert_ril_reference_scope();
create trigger ril_relationships_reference_scope before insert or update on public.ril_relationships
  for each row execute function public.assert_ril_reference_scope();
create trigger ril_evidence_reference_scope before insert or update on public.ril_evidence
  for each row execute function public.assert_ril_reference_scope();

-- ---------------------------------------------------------------------
-- Review operation: browser can append an owner-checked decision, but
-- cannot directly update knowledge rows or edit/delete review history.
-- ---------------------------------------------------------------------
create function public.review_ril_record(
  p_record_kind text,
  p_record_id uuid,
  p_action text
) returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_owner uuid;
  v_scope text;
  v_workspace uuid;
  v_old_status text;
  v_new_status text;
  v_event text;
  v_actor uuid := auth.uid();
begin
  if v_actor is null then
    raise exception 'authenticated owner required' using errcode = '42501';
  end if;
  if p_record_id is null or p_record_kind is null or p_action is null
     or p_record_kind not in ('entity','claim','relationship')
     or p_action not in ('approve','reject','defer','dispute') then
    raise exception 'invalid RIL review request' using errcode = '22023';
  end if;

  if p_record_kind = 'entity' then
    select owner_id, scope_type, workspace_id, status
      into v_owner, v_scope, v_workspace, v_old_status
      from public.ril_entities where id = p_record_id for update;
  elsif p_record_kind = 'claim' then
    select owner_id, scope_type, workspace_id, status
      into v_owner, v_scope, v_workspace, v_old_status
      from public.ril_claims where id = p_record_id for update;
  else
    select owner_id, scope_type, workspace_id, status
      into v_owner, v_scope, v_workspace, v_old_status
      from public.ril_relationships where id = p_record_id for update;
  end if;

  if not found or v_owner is distinct from v_actor then
    raise exception 'RIL record not found' using errcode = 'P0002';
  end if;

  if p_action = 'defer' then
    if v_old_status not in ('proposed','disputed','needs_review') then
      raise exception 'record cannot be deferred from status %', v_old_status using errcode = '55000';
    end if;
    v_new_status := v_old_status;
    v_event := 'deferred';
  elsif p_action = 'approve' then
    if v_old_status not in ('proposed','disputed','needs_review') then
      raise exception 'record cannot be approved from status %', v_old_status using errcode = '55000';
    end if;
    v_new_status := 'approved';
    v_event := 'approved';
  elsif p_action = 'reject' then
    if v_old_status not in ('proposed','disputed','needs_review') then
      raise exception 'record cannot be rejected from status %', v_old_status using errcode = '55000';
    end if;
    v_new_status := 'rejected';
    v_event := 'rejected';
  else
    if v_old_status not in ('proposed','approved','needs_review') then
      raise exception 'record cannot be disputed from status %', v_old_status using errcode = '55000';
    end if;
    v_new_status := 'disputed';
    v_event := 'disputed';
  end if;

  if p_action = 'approve' then
    if p_record_kind = 'entity' and not exists (
      select 1 from public.ril_evidence e
       where e.target_kind = 'entity' and e.entity_id = p_record_id and e.owner_id = v_owner
    ) then
      raise exception 'entity cannot be approved without traceable evidence' using errcode = '55000';
    elsif p_record_kind = 'claim' and not exists (
      select 1 from public.ril_evidence e
       where e.target_kind = 'claim' and e.claim_id = p_record_id and e.owner_id = v_owner
    ) then
      raise exception 'claim cannot be approved without traceable evidence' using errcode = '55000';
    elsif p_record_kind = 'relationship' and not exists (
      select 1 from public.ril_evidence e
       where e.target_kind = 'relationship' and e.relationship_id = p_record_id and e.owner_id = v_owner
    ) then
      raise exception 'relationship cannot be approved without traceable evidence' using errcode = '55000';
    end if;

    if p_record_kind = 'claim' and exists (
      select 1 from public.ril_claims c
      join public.ril_entities e on e.id = c.subject_entity_id
       where c.id = p_record_id and c.subject_entity_id is not null and e.status <> 'approved'
    ) then
      raise exception 'claim subject entity must be approved first' using errcode = '55000';
    end if;
    if p_record_kind = 'relationship' and exists (
      select 1 from public.ril_relationships r
      join public.ril_entities e on e.id in (r.source_entity_id, r.target_entity_id)
       where r.id = p_record_id and e.status <> 'approved'
    ) then
      raise exception 'relationship endpoint entities must be approved first' using errcode = '55000';
    end if;
  end if;

  if p_record_kind = 'entity' then
    update public.ril_entities set status = v_new_status where id = p_record_id;
  elsif p_record_kind = 'claim' then
    update public.ril_claims set status = v_new_status where id = p_record_id;
  else
    update public.ril_relationships set status = v_new_status where id = p_record_id;
  end if;

  insert into public.ril_reviews (
    owner_id, scope_type, workspace_id, target_kind, target_id,
    action, previous_status, new_status, actor_id
  ) values (
    v_owner, v_scope, v_workspace, p_record_kind, p_record_id,
    v_event, v_old_status, v_new_status, v_actor
  );

  return v_new_status;
end;
$$;

-- Batch review is one transaction. If any decision fails, the entire batch rolls back.
create function public.review_ril_records(p_decisions jsonb)
returns jsonb
language plpgsql security definer set search_path = '' as $batch$
declare
  v_decision jsonb;
  v_results jsonb := '[]'::jsonb;
  v_status text;
  v_kind text;
  v_id uuid;
  v_action text;
  v_seen text[] := array[]::text[];
begin
  if auth.uid() is null then
    raise exception 'authenticated owner required' using errcode = '42501';
  end if;
  if p_decisions is null or jsonb_typeof(p_decisions) is distinct from 'array' then
    raise exception 'review decisions must be an array' using errcode = '22023';
  end if;
  if jsonb_array_length(p_decisions) < 1 or jsonb_array_length(p_decisions) > 25 then
    raise exception 'review batch must contain 1 to 25 decisions' using errcode = '22023';
  end if;

  for v_decision in select value from jsonb_array_elements(p_decisions) loop
    v_kind := v_decision->>'kind';
    v_id := (v_decision->>'id')::uuid;
    v_action := v_decision->>'action';
    if v_kind not in ('entity','claim','relationship')
       or v_action not in ('approve','reject','defer','dispute')
       or v_id is null then
      raise exception 'invalid RIL review decision' using errcode = '22023';
    end if;
    if (v_kind || ':' || v_id::text) = any(v_seen) then
      raise exception 'duplicate target in review batch' using errcode = '22023';
    end if;
    v_seen := array_append(v_seen, v_kind || ':' || v_id::text);
    v_status := public.review_ril_record(v_kind, v_id, v_action);
    v_results := v_results || jsonb_build_array(jsonb_build_object(
      'kind', v_kind, 'id', v_id, 'action', v_action, 'status', v_status
    ));
  end loop;
  return v_results;
end;
$batch$;

-- Reuse the existing processing_jobs idempotency ledger. No sixth RIL table,
-- report artifact, or separate extraction queue is introduced.
alter table public.processing_jobs drop constraint processing_jobs_job_type_check;
alter table public.processing_jobs add constraint processing_jobs_job_type_check
  check (job_type in ('extract','chunk','embed','verify','forget','export','restore','ril_extract'));

create function public.begin_ril_extraction(
  p_owner uuid,
  p_target uuid,
  p_idempotency_key text,
  p_request_hash text
) returns jsonb
language plpgsql security definer set search_path = '' as $begin$
declare
  v_job public.processing_jobs;
  v_key text := 'ril-extract:' || coalesce(p_idempotency_key, '');
begin
  if p_owner is null or p_target is null
     or p_idempotency_key is null or char_length(p_idempotency_key) not between 8 and 128
     or p_request_hash is null or char_length(p_request_hash) <> 64
     or p_request_hash !~ '^[0-9a-f]+$' then
    raise exception 'invalid RIL extraction reservation' using errcode = '22023';
  end if;

  insert into public.processing_jobs(
    owner_id, job_type, target_id, status, stage, checkpoint,
    attempt_count, max_attempts, idempotency_key, claim_token, locked_by, locked_until
  ) values (
    p_owner, 'ril_extract', p_target, 'processing', 'extracting',
    jsonb_build_object('request_hash', p_request_hash),
    1, 3, v_key, gen_random_uuid(), 'ril-extract-api', now() + interval '5 minutes'
  )
  on conflict (owner_id, idempotency_key) do nothing
  returning * into v_job;

  if found then
    return jsonb_build_object('state','started','jobId',v_job.id,'claimToken',v_job.claim_token);
  end if;

  select * into v_job
    from public.processing_jobs
   where owner_id = p_owner and idempotency_key = v_key
   for update;

  if not found or v_job.job_type <> 'ril_extract'
     or v_job.target_id <> p_target
     or v_job.checkpoint->>'request_hash' <> p_request_hash then
    raise exception 'idempotency key reused with a different extraction request' using errcode = '23505';
  end if;

  if v_job.status = 'completed' then
    return jsonb_build_object('state','completed','jobId',v_job.id,'result',v_job.checkpoint->'result');
  end if;
  if v_job.status = 'processing' and v_job.locked_until >= now() then
    return jsonb_build_object('state','in_progress','jobId',v_job.id);
  end if;
  if v_job.attempt_count >= v_job.max_attempts
     or v_job.status in ('permanent_failure','cancelled','needs_user_action') then
    return jsonb_build_object('state','failed','jobId',v_job.id);
  end if;

  update public.processing_jobs
     set status = 'processing', stage = 'extracting',
         attempt_count = attempt_count + 1,
         claim_token = gen_random_uuid(), locked_by = 'ril-extract-api',
         locked_until = now() + interval '5 minutes', last_error = null
   where id = v_job.id
   returning * into v_job;
  return jsonb_build_object('state','started','jobId',v_job.id,'claimToken',v_job.claim_token);
end;
$begin$;

create function public.fail_ril_extraction(p_job uuid, p_token uuid, p_error text)
returns boolean
language plpgsql security definer set search_path = '' as $fail$
begin
  update public.processing_jobs
     set status = case when attempt_count >= max_attempts then 'permanent_failure' else 'retryable_failure' end,
         stage = 'failed', last_error = left(coalesce(p_error,'extraction_failed'),120),
         claim_token = null, locked_by = null, locked_until = null, next_retry_at = now()
   where id = p_job and job_type = 'ril_extract' and status = 'processing'
     and claim_token = p_token and locked_until >= now();
  return found;
end;
$fail$;

create function public.persist_ril_extraction(
  p_job uuid,
  p_token uuid,
  p_owner uuid,
  p_scope text,
  p_workspace uuid,
  p_entities jsonb,
  p_claims jsonb,
  p_relationships jsonb,
  p_evidence jsonb,
  p_result jsonb
) returns jsonb
language plpgsql security definer set search_path = '' as $persist$
declare
  v_job public.processing_jobs;
begin
  select * into v_job from public.processing_jobs
   where id = p_job and owner_id = p_owner and job_type = 'ril_extract'
     and status = 'processing' and claim_token = p_token and locked_until >= now()
   for update;
  if not found then
    raise exception 'RIL extraction lease lost' using errcode = '55000';
  end if;
  if p_scope is null or p_scope not in ('vault','workspace')
     or (p_scope = 'vault' and p_workspace is not null)
     or (p_scope = 'workspace' and p_workspace is null)
     or p_entities is null or jsonb_typeof(p_entities) is distinct from 'array'
     or p_claims is null or jsonb_typeof(p_claims) is distinct from 'array'
     or p_relationships is null or jsonb_typeof(p_relationships) is distinct from 'array'
     or p_evidence is null or jsonb_typeof(p_evidence) is distinct from 'array' then
    raise exception 'invalid RIL extraction payload' using errcode = '22023';
  end if;
  if jsonb_array_length(p_entities) > 20
     or jsonb_array_length(p_claims) > 30
     or jsonb_array_length(p_relationships) > 20
     or jsonb_array_length(p_evidence) > 150 then
    raise exception 'RIL extraction payload exceeds candidate limits' using errcode = '22023';
  end if;

  insert into public.ril_entities(
    id,owner_id,scope_type,workspace_id,canonical_name,entity_type,description,aliases,confidence_class
  )
  select x.id,p_owner,p_scope,p_workspace,x.canonical_name,x.entity_type,x.description,
         coalesce(x.aliases,'{}'::text[]),coalesce(x.confidence_class,'unresolved')
    from jsonb_to_recordset(p_entities) as x(
      id uuid, canonical_name text, entity_type text, description text,
      aliases text[], confidence_class text
    );

  insert into public.ril_claims(
    id,owner_id,scope_type,workspace_id,subject_entity_id,claim_text,claim_type,temporal_expression,confidence_class
  )
  select x.id,p_owner,p_scope,p_workspace,x.subject_entity_id,x.claim_text,x.claim_type,
         x.temporal_expression,coalesce(x.confidence_class,'unresolved')
    from jsonb_to_recordset(p_claims) as x(
      id uuid, subject_entity_id uuid, claim_text text, claim_type text,
      temporal_expression text, confidence_class text
    );

  insert into public.ril_relationships(
    id,owner_id,scope_type,workspace_id,source_entity_id,target_entity_id,
    relationship_type,description,temporal_expression,confidence_class
  )
  select x.id,p_owner,p_scope,p_workspace,x.source_entity_id,x.target_entity_id,
         x.relationship_type,x.description,x.temporal_expression,coalesce(x.confidence_class,'unresolved')
    from jsonb_to_recordset(p_relationships) as x(
      id uuid, source_entity_id uuid, target_entity_id uuid,
      relationship_type text, description text, temporal_expression text,
      confidence_class text
    );

  insert into public.ril_evidence(
    id,owner_id,scope_type,workspace_id,target_kind,entity_id,claim_id,relationship_id,
    evidence_kind,origin,document_id,chunk_id,excerpt
  )
  select x.id,p_owner,p_scope,p_workspace,x.target_kind,x.entity_id,x.claim_id,x.relationship_id,
         x.evidence_kind,'document_source',x.document_id,x.chunk_id,x.excerpt
    from jsonb_to_recordset(p_evidence) as x(
      id uuid, target_kind text, entity_id uuid, claim_id uuid, relationship_id uuid,
      evidence_kind text, document_id uuid, chunk_id uuid, excerpt text
    );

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

  update public.processing_jobs
     set status='completed', stage='completed',
         checkpoint=checkpoint || jsonb_build_object('result',coalesce(p_result,'{}'::jsonb)),
         claim_token=null, locked_by=null, locked_until=null,
         last_error=null, next_retry_at=now()
   where id=p_job and status='processing' and claim_token=p_token and locked_until >= now();
  if not found then
    raise exception 'RIL extraction lease lost during persistence' using errcode = '55000';
  end if;
  return coalesce(p_result,'{}'::jsonb);
end;
$persist$;

-- ---------------------------------------------------------------------
-- Invalidate source-dependent knowledge. p_workspace_id NULL means all
-- scopes for this document (Forget); otherwise only that Workspace's
-- evidence is detached (removing a Workspace membership).
--
-- Source-derived content is scrubbed even when independent evidence remains:
-- the record becomes needs_review and must be reconstructed from surviving
-- evidence. No copied name, claim text, description, alias or paraphrase is
-- retained as an unreviewed shadow of the removed source.
-- ---------------------------------------------------------------------
create function public.invalidate_ril_document_evidence(
  p_document_id uuid,
  p_owner uuid,
  p_workspace_id uuid default null,
  p_action text default 'forget_invalidated'
) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_entity_ids uuid[] := '{}'::uuid[];
  v_claim_ids uuid[] := '{}'::uuid[];
  v_relationship_ids uuid[] := '{}'::uuid[];
  v_claim_direct_ids uuid[] := '{}'::uuid[];
  v_relationship_direct_ids uuid[] := '{}'::uuid[];
  v_row record;
  v_has_evidence boolean;
  v_new_status text;
begin
  if p_document_id is null or p_owner is null
     or p_action not in ('forget_invalidated','scope_detached') then
    raise exception 'invalid RIL invalidation request' using errcode = '22023';
  end if;

  with recursive tainted(id) as (
    select e.id
      from public.ril_evidence e
     where e.owner_id = p_owner
       and e.document_id = p_document_id
       and (p_workspace_id is null or e.workspace_id = p_workspace_id)
    union
    select child.id
      from public.ril_evidence child
      join tainted parent on child.derived_from_evidence_id = parent.id
     where child.owner_id = p_owner
       and (p_workspace_id is null or child.workspace_id = p_workspace_id)
  )
  select
    coalesce(array_agg(distinct e.entity_id) filter (where e.entity_id is not null), '{}'::uuid[]),
    coalesce(array_agg(distinct e.claim_id) filter (where e.claim_id is not null), '{}'::uuid[]),
    coalesce(array_agg(distinct e.relationship_id) filter (where e.relationship_id is not null), '{}'::uuid[])
    into v_entity_ids, v_claim_direct_ids, v_relationship_direct_ids
    from public.ril_evidence e join tainted t on t.id = e.id;

  if cardinality(v_entity_ids) = 0 and cardinality(v_claim_direct_ids) = 0
     and cardinality(v_relationship_direct_ids) = 0 then
    return;
  end if;

  with recursive tainted(id) as (
    select e.id
      from public.ril_evidence e
     where e.owner_id = p_owner
       and e.document_id = p_document_id
       and (p_workspace_id is null or e.workspace_id = p_workspace_id)
    union
    select child.id
      from public.ril_evidence child
      join tainted parent on child.derived_from_evidence_id = parent.id
     where child.owner_id = p_owner
       and (p_workspace_id is null or child.workspace_id = p_workspace_id)
  )
  delete from public.ril_evidence e using tainted t where e.id = t.id;

  -- A directly affected claim or relationship also puts its linked entities
  -- into the impact set. This prevents an entity from remaining apparently
  -- established after the only evidence for its defining relationship vanished.
  select coalesce(array_agg(distinct e.id), '{}'::uuid[])
    into v_entity_ids
    from public.ril_entities e
   where e.owner_id = p_owner
     and (
       e.id = any(v_entity_ids)
       or exists (
         select 1 from public.ril_claims c
          where c.id = any(v_claim_direct_ids) and c.subject_entity_id = e.id
       )
       or exists (
         select 1 from public.ril_relationships r
          where r.id = any(v_relationship_direct_ids)
            and (r.source_entity_id = e.id or r.target_entity_id = e.id)
       )
     );

  -- A claim or relationship that refers to an invalidated entity also needs
  -- review, even if its own evidence did not directly cite the forgotten file.
  select coalesce(array_agg(distinct c.id), '{}'::uuid[])
    into v_claim_ids
    from public.ril_claims c
   where c.owner_id = p_owner and c.subject_entity_id = any(v_entity_ids);
  v_claim_ids := v_claim_ids || v_claim_direct_ids;

  select coalesce(array_agg(distinct r.id), '{}'::uuid[])
    into v_relationship_ids
    from public.ril_relationships r
   where r.owner_id = p_owner
     and (r.source_entity_id = any(v_entity_ids) or r.target_entity_id = any(v_entity_ids));
  v_relationship_ids := v_relationship_ids || v_relationship_direct_ids;

  for v_row in
    select id, owner_id, scope_type, workspace_id, status
      from public.ril_entities where id = any(v_entity_ids) and owner_id = p_owner
  loop
    select (
      exists(select 1 from public.ril_evidence e where e.entity_id = v_row.id)
      or exists(
        select 1 from public.ril_claims c
        join public.ril_evidence e on e.claim_id = c.id
        where c.subject_entity_id = v_row.id
      )
      or exists(
        select 1 from public.ril_relationships r
        join public.ril_evidence e on e.relationship_id = r.id
        where r.source_entity_id = v_row.id or r.target_entity_id = v_row.id
      )
    ) into v_has_evidence;
    v_new_status := case when v_has_evidence then 'needs_review' else 'invalidated' end;
    update public.ril_entities
       set canonical_name = '[requires review]',
           entity_type = 'unknown',
           description = null,
           aliases = '{}'::text[],
           confidence_class = 'unresolved',
           status = v_new_status
     where id = v_row.id;
    insert into public.ril_reviews(owner_id,scope_type,workspace_id,target_kind,target_id,action,previous_status,new_status)
    values (v_row.owner_id,v_row.scope_type,v_row.workspace_id,'entity',v_row.id,p_action,v_row.status,v_new_status);
  end loop;

  for v_row in
    select id, owner_id, scope_type, workspace_id, status
      from public.ril_claims where id = any(v_claim_ids) and owner_id = p_owner
  loop
    select exists(select 1 from public.ril_evidence e where e.claim_id = v_row.id)
      into v_has_evidence;
    v_new_status := case when v_has_evidence then 'needs_review' else 'invalidated' end;
    update public.ril_claims
       set claim_text = '[requires review]',
           claim_type = 'unknown',
           temporal_expression = null,
           confidence_class = 'unresolved',
           status = v_new_status
     where id = v_row.id;
    insert into public.ril_reviews(owner_id,scope_type,workspace_id,target_kind,target_id,action,previous_status,new_status)
    values (v_row.owner_id,v_row.scope_type,v_row.workspace_id,'claim',v_row.id,p_action,v_row.status,v_new_status);
  end loop;

  for v_row in
    select id, owner_id, scope_type, workspace_id, status
      from public.ril_relationships where id = any(v_relationship_ids) and owner_id = p_owner
  loop
    select exists(select 1 from public.ril_evidence e where e.relationship_id = v_row.id)
      into v_has_evidence;
    v_new_status := case when v_has_evidence then 'needs_review' else 'invalidated' end;
    update public.ril_relationships
       set relationship_type = 'unknown',
           description = null,
           temporal_expression = null,
           confidence_class = 'unresolved',
           status = v_new_status
     where id = v_row.id;
    insert into public.ril_reviews(owner_id,scope_type,workspace_id,target_kind,target_id,action,previous_status,new_status)
    values (v_row.owner_id,v_row.scope_type,v_row.workspace_id,'relationship',v_row.id,p_action,v_row.status,v_new_status);
  end loop;
end;
$$;

-- Workspace membership removal must invalidate Workspace-scoped evidence
-- before the membership row disappears. Vault sources remain untouched.
create function public.ril_workspace_document_unlink()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  perform public.invalidate_ril_document_evidence(
    old.document_id, old.owner_id, old.workspace_id, 'scope_detached'
  );
  return old;
end;
$$;
create trigger workspace_documents_ril_unlink
  before delete on public.workspace_documents
  for each row execute function public.ril_workspace_document_unlink();

-- ---------------------------------------------------------------------
-- Extend the existing Forget completion transaction. RIL invalidation is
-- performed only after Storage purge and redaction completion have already
-- been confirmed by the existing lease-fenced Worker.
-- ---------------------------------------------------------------------
create or replace function public.finish_forget(
  p_document_id uuid, p_owner uuid, p_job_id uuid, p_token uuid
) returns void
language plpgsql security definer set search_path = '' as $$
declare
  d public.documents;
  j public.processing_jobs;
begin
  if p_owner is null or p_job_id is null or p_token is null then
    raise exception 'owner, job id and lease token are required' using errcode = '22023';
  end if;

  -- Preserve the established document -> job lock order and lease fencing.
  select * into d from public.documents
   where id = p_document_id and owner_id = p_owner for update;
  if not found then return; end if;
  if d.deleted_at is null then
    raise exception 'document is not tombstoned' using errcode = '55000';
  end if;

  select * into j from public.processing_jobs where id = p_job_id for update;
  if not found
     or j.owner_id is distinct from p_owner
     or j.target_id is distinct from d.id
     or j.job_type <> 'forget'
     or j.status <> 'processing'
     or j.claim_token is distinct from p_token
     or j.locked_until is null
     or j.locked_until <= clock_timestamp() then
    raise exception 'Forget job lease is missing, expired, or no longer owned' using errcode = '55000';
  end if;
  if j.storage_purged_at is null then
    raise exception 'Storage deletion has not been recorded for this document (mark_storage_purged)' using errcode = '55000';
  end if;
  if exists (select 1 from public.redaction_tasks where document_id = d.id and status = 'pending') then
    raise exception 'redaction tasks still pending' using errcode = '55000';
  end if;

  -- This and the hard delete below are in the same transaction. If anything
  -- fails, evidence and all RIL changes roll back together.
  perform public.invalidate_ril_document_evidence(d.id, d.owner_id, null, 'forget_invalidated');

  delete from public.segment_sources where document_id = d.id;
  delete from public.message_sources where document_id = d.id;
  delete from public.documents where id = d.id;
end;
$$;

-- ---------------------------------------------------------------------
-- RLS: browser reads only its own records; all writes except the review RPC
-- remain backend-only. The model cannot promote its own candidates.
-- ---------------------------------------------------------------------
alter table public.ril_entities enable row level security;
alter table public.ril_claims enable row level security;
alter table public.ril_relationships enable row level security;
alter table public.ril_evidence enable row level security;
alter table public.ril_reviews enable row level security;

revoke all on public.ril_entities, public.ril_claims, public.ril_relationships,
              public.ril_evidence, public.ril_reviews from anon, authenticated;

grant select on public.ril_entities, public.ril_claims, public.ril_relationships,
                public.ril_evidence, public.ril_reviews to authenticated;
revoke all on public.ril_entities, public.ril_claims, public.ril_relationships,
  public.ril_evidence from service_role;
grant select on public.ril_entities, public.ril_claims, public.ril_relationships,
  public.ril_evidence to service_role;
-- Backend extraction may create proposed records, but cannot set lifecycle status,
-- edit existing knowledge, delete evidence, or truncate any RIL table.
grant insert (owner_id,scope_type,workspace_id,canonical_name,entity_type,description,aliases,confidence_class,supersedes_entity_id)
  on public.ril_entities to service_role;
grant insert (owner_id,scope_type,workspace_id,subject_entity_id,claim_text,claim_type,temporal_expression,confidence_class,supersedes_claim_id)
  on public.ril_claims to service_role;
grant insert (owner_id,scope_type,workspace_id,source_entity_id,target_entity_id,relationship_type,description,temporal_expression,confidence_class,supersedes_relationship_id)
  on public.ril_relationships to service_role;
grant insert (owner_id,scope_type,workspace_id,target_kind,entity_id,claim_id,relationship_id,evidence_kind,origin,document_id,chunk_id,excerpt,user_assertion,inference_rationale,derived_from_evidence_id)
  on public.ril_evidence to service_role;
revoke all on public.ril_reviews from service_role;
grant select on public.ril_reviews to service_role;

create policy ril_entities_owner_read on public.ril_entities for select to authenticated
  using (owner_id = (select auth.uid()) and
    (scope_type = 'vault' or exists (
      select 1 from public.workspaces w
       where w.id = workspace_id and w.owner_id = (select auth.uid())
    )));
create policy ril_claims_owner_read on public.ril_claims for select to authenticated
  using (owner_id = (select auth.uid()) and
    (scope_type = 'vault' or exists (
      select 1 from public.workspaces w
       where w.id = workspace_id and w.owner_id = (select auth.uid())
    )));
create policy ril_relationships_owner_read on public.ril_relationships for select to authenticated
  using (owner_id = (select auth.uid()) and
    (scope_type = 'vault' or exists (
      select 1 from public.workspaces w
       where w.id = workspace_id and w.owner_id = (select auth.uid())
    )));
create policy ril_evidence_owner_read on public.ril_evidence for select to authenticated
  using (owner_id = (select auth.uid()) and
    (scope_type = 'vault' or exists (
      select 1 from public.workspaces w
       where w.id = workspace_id and w.owner_id = (select auth.uid())
    )));
create policy ril_reviews_owner_read on public.ril_reviews for select to authenticated
  using (owner_id = (select auth.uid()));

-- Every newly-created SECURITY DEFINER function is closed by default.
revoke all on function public.ril_evidence_immutable() from public, anon, authenticated, service_role;
revoke all on function public.ril_reviews_append_only() from public, anon, authenticated, service_role;
revoke all on function public.assert_ril_reference_scope() from public, anon, authenticated, service_role;
revoke all on function public.assert_ril_evidence_source() from public, anon, authenticated, service_role;
revoke all on function public.ril_workspace_document_unlink() from public, anon, authenticated, service_role;
revoke all on function public.invalidate_ril_document_evidence(uuid,uuid,uuid,text) from public, anon, authenticated, service_role;
revoke all on function public.review_ril_record(text,uuid,text) from public, anon, authenticated, service_role;
revoke all on function public.review_ril_records(jsonb) from public, anon, authenticated, service_role;
revoke all on function public.begin_ril_extraction(uuid,uuid,text,text) from public, anon, authenticated, service_role;
revoke all on function public.fail_ril_extraction(uuid,uuid,text) from public, anon, authenticated, service_role;
revoke all on function public.persist_ril_extraction(uuid,uuid,uuid,text,uuid,jsonb,jsonb,jsonb,jsonb,jsonb) from public, anon, authenticated, service_role;
grant execute on function public.review_ril_record(text,uuid,text) to authenticated;
grant execute on function public.review_ril_records(jsonb) to authenticated;
grant execute on function public.begin_ril_extraction(uuid,uuid,text,text) to service_role;
grant execute on function public.fail_ril_extraction(uuid,uuid,text) to service_role;
grant execute on function public.persist_ril_extraction(uuid,uuid,uuid,text,uuid,jsonb,jsonb,jsonb,jsonb,jsonb) to service_role;
-- The invalidation helper is internal to finish_forget() and the Workspace unlink trigger;
-- do not expose it as a direct service-role RPC.

commit;
 then
    raise exception 'invalid RIL extraction reservation' using errcode = '22023';
  end if;

  insert into public.processing_jobs(
    owner_id, job_type, target_id, status, stage, checkpoint,
    attempt_count, max_attempts, idempotency_key, claim_token, locked_by, locked_until
  ) values (
    p_owner, 'ril_extract', p_target, 'processing', 'extracting',
    jsonb_build_object('request_hash', p_request_hash),
    1, 3, v_key, gen_random_uuid(), 'ril-extract-api', now() + interval '5 minutes'
  )
  on conflict (owner_id, idempotency_key) do nothing
  returning * into v_job;

  if found then
    return jsonb_build_object('state','started','jobId',v_job.id,'claimToken',v_job.claim_token);
  end if;

  select * into v_job
    from public.processing_jobs
   where owner_id = p_owner and idempotency_key = v_key
   for update;

  if not found or v_job.job_type <> 'ril_extract'
     or v_job.target_id <> p_target
     or v_job.checkpoint->>'request_hash' <> p_request_hash then
    raise exception 'idempotency key reused with a different extraction request' using errcode = '23505';
  end if;

  if v_job.status = 'completed' then
    return jsonb_build_object('state','completed','jobId',v_job.id,'result',v_job.checkpoint->'result');
  end if;
  if v_job.status = 'processing' and v_job.locked_until >= now() then
    return jsonb_build_object('state','in_progress','jobId',v_job.id);
  end if;
  if v_job.attempt_count >= v_job.max_attempts
     or v_job.status in ('permanent_failure','cancelled','needs_user_action') then
    return jsonb_build_object('state','failed','jobId',v_job.id);
  end if;

  update public.processing_jobs
     set status = 'processing', stage = 'extracting',
         attempt_count = attempt_count + 1,
         claim_token = gen_random_uuid(), locked_by = 'ril-extract-api',
         locked_until = now() + interval '5 minutes', last_error = null
   where id = v_job.id
   returning * into v_job;
  return jsonb_build_object('state','started','jobId',v_job.id,'claimToken',v_job.claim_token);
end;
$begin$;

create function public.fail_ril_extraction(p_job uuid, p_token uuid, p_error text)
returns boolean
language plpgsql security definer set search_path = '' as $fail$
begin
  update public.processing_jobs
     set status = case when attempt_count >= max_attempts then 'permanent_failure' else 'retryable_failure' end,
         stage = 'failed', last_error = left(coalesce(p_error,'extraction_failed'),120),
         claim_token = null, locked_by = null, locked_until = null, next_retry_at = now()
   where id = p_job and job_type = 'ril_extract' and status = 'processing'
     and claim_token = p_token and locked_until >= now();
  return found;
end;
$fail$;

create function public.persist_ril_extraction(
  p_job uuid,
  p_token uuid,
  p_owner uuid,
  p_scope text,
  p_workspace uuid,
  p_entities jsonb,
  p_claims jsonb,
  p_relationships jsonb,
  p_evidence jsonb,
  p_result jsonb
) returns jsonb
language plpgsql security definer set search_path = '' as $persist$
declare
  v_job public.processing_jobs;
begin
  select * into v_job from public.processing_jobs
   where id = p_job and owner_id = p_owner and job_type = 'ril_extract'
     and status = 'processing' and claim_token = p_token and locked_until >= now()
   for update;
  if not found then
    raise exception 'RIL extraction lease lost' using errcode = '55000';
  end if;
  if p_scope is null or p_scope not in ('vault','workspace')
     or (p_scope = 'vault' and p_workspace is not null)
     or (p_scope = 'workspace' and p_workspace is null)
     or p_entities is null or jsonb_typeof(p_entities) is distinct from 'array'
     or p_claims is null or jsonb_typeof(p_claims) is distinct from 'array'
     or p_relationships is null or jsonb_typeof(p_relationships) is distinct from 'array'
     or p_evidence is null or jsonb_typeof(p_evidence) is distinct from 'array' then
    raise exception 'invalid RIL extraction payload' using errcode = '22023';
  end if;
  if jsonb_array_length(p_entities) > 20
     or jsonb_array_length(p_claims) > 30
     or jsonb_array_length(p_relationships) > 20
     or jsonb_array_length(p_evidence) > 150 then
    raise exception 'RIL extraction payload exceeds candidate limits' using errcode = '22023';
  end if;

  insert into public.ril_entities(
    id,owner_id,scope_type,workspace_id,canonical_name,entity_type,description,aliases,confidence_class
  )
  select x.id,p_owner,p_scope,p_workspace,x.canonical_name,x.entity_type,x.description,
         coalesce(x.aliases,'{}'::text[]),coalesce(x.confidence_class,'unresolved')
    from jsonb_to_recordset(p_entities) as x(
      id uuid, canonical_name text, entity_type text, description text,
      aliases text[], confidence_class text
    );

  insert into public.ril_claims(
    id,owner_id,scope_type,workspace_id,subject_entity_id,claim_text,claim_type,temporal_expression,confidence_class
  )
  select x.id,p_owner,p_scope,p_workspace,x.subject_entity_id,x.claim_text,x.claim_type,
         x.temporal_expression,coalesce(x.confidence_class,'unresolved')
    from jsonb_to_recordset(p_claims) as x(
      id uuid, subject_entity_id uuid, claim_text text, claim_type text,
      temporal_expression text, confidence_class text
    );

  insert into public.ril_relationships(
    id,owner_id,scope_type,workspace_id,source_entity_id,target_entity_id,
    relationship_type,description,temporal_expression,confidence_class
  )
  select x.id,p_owner,p_scope,p_workspace,x.source_entity_id,x.target_entity_id,
         x.relationship_type,x.description,x.temporal_expression,coalesce(x.confidence_class,'unresolved')
    from jsonb_to_recordset(p_relationships) as x(
      id uuid, source_entity_id uuid, target_entity_id uuid,
      relationship_type text, description text, temporal_expression text,
      confidence_class text
    );

  insert into public.ril_evidence(
    id,owner_id,scope_type,workspace_id,target_kind,entity_id,claim_id,relationship_id,
    evidence_kind,origin,document_id,chunk_id,excerpt
  )
  select x.id,p_owner,p_scope,p_workspace,x.target_kind,x.entity_id,x.claim_id,x.relationship_id,
         x.evidence_kind,'document_source',x.document_id,x.chunk_id,x.excerpt
    from jsonb_to_recordset(p_evidence) as x(
      id uuid, target_kind text, entity_id uuid, claim_id uuid, relationship_id uuid,
      evidence_kind text, document_id uuid, chunk_id uuid, excerpt text
    );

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

  update public.processing_jobs
     set status='completed', stage='completed',
         checkpoint=checkpoint || jsonb_build_object('result',coalesce(p_result,'{}'::jsonb)),
         claim_token=null, locked_by=null, locked_until=null,
         last_error=null, next_retry_at=now()
   where id=p_job and status='processing' and claim_token=p_token and locked_until >= now();
  if not found then
    raise exception 'RIL extraction lease lost during persistence' using errcode = '55000';
  end if;
  return coalesce(p_result,'{}'::jsonb);
end;
$persist$;

-- ---------------------------------------------------------------------
-- Invalidate source-dependent knowledge. p_workspace_id NULL means all
-- scopes for this document (Forget); otherwise only that Workspace's
-- evidence is detached (removing a Workspace membership).
--
-- Source-derived content is scrubbed even when independent evidence remains:
-- the record becomes needs_review and must be reconstructed from surviving
-- evidence. No copied name, claim text, description, alias or paraphrase is
-- retained as an unreviewed shadow of the removed source.
-- ---------------------------------------------------------------------
create function public.invalidate_ril_document_evidence(
  p_document_id uuid,
  p_owner uuid,
  p_workspace_id uuid default null,
  p_action text default 'forget_invalidated'
) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_entity_ids uuid[] := '{}'::uuid[];
  v_claim_ids uuid[] := '{}'::uuid[];
  v_relationship_ids uuid[] := '{}'::uuid[];
  v_claim_direct_ids uuid[] := '{}'::uuid[];
  v_relationship_direct_ids uuid[] := '{}'::uuid[];
  v_row record;
  v_has_evidence boolean;
  v_new_status text;
begin
  if p_document_id is null or p_owner is null
     or p_action not in ('forget_invalidated','scope_detached') then
    raise exception 'invalid RIL invalidation request' using errcode = '22023';
  end if;

  with recursive tainted(id) as (
    select e.id
      from public.ril_evidence e
     where e.owner_id = p_owner
       and e.document_id = p_document_id
       and (p_workspace_id is null or e.workspace_id = p_workspace_id)
    union
    select child.id
      from public.ril_evidence child
      join tainted parent on child.derived_from_evidence_id = parent.id
     where child.owner_id = p_owner
       and (p_workspace_id is null or child.workspace_id = p_workspace_id)
  )
  select
    coalesce(array_agg(distinct e.entity_id) filter (where e.entity_id is not null), '{}'::uuid[]),
    coalesce(array_agg(distinct e.claim_id) filter (where e.claim_id is not null), '{}'::uuid[]),
    coalesce(array_agg(distinct e.relationship_id) filter (where e.relationship_id is not null), '{}'::uuid[])
    into v_entity_ids, v_claim_direct_ids, v_relationship_direct_ids
    from public.ril_evidence e join tainted t on t.id = e.id;

  if cardinality(v_entity_ids) = 0 and cardinality(v_claim_direct_ids) = 0
     and cardinality(v_relationship_direct_ids) = 0 then
    return;
  end if;

  with recursive tainted(id) as (
    select e.id
      from public.ril_evidence e
     where e.owner_id = p_owner
       and e.document_id = p_document_id
       and (p_workspace_id is null or e.workspace_id = p_workspace_id)
    union
    select child.id
      from public.ril_evidence child
      join tainted parent on child.derived_from_evidence_id = parent.id
     where child.owner_id = p_owner
       and (p_workspace_id is null or child.workspace_id = p_workspace_id)
  )
  delete from public.ril_evidence e using tainted t where e.id = t.id;

  -- A directly affected claim or relationship also puts its linked entities
  -- into the impact set. This prevents an entity from remaining apparently
  -- established after the only evidence for its defining relationship vanished.
  select coalesce(array_agg(distinct e.id), '{}'::uuid[])
    into v_entity_ids
    from public.ril_entities e
   where e.owner_id = p_owner
     and (
       e.id = any(v_entity_ids)
       or exists (
         select 1 from public.ril_claims c
          where c.id = any(v_claim_direct_ids) and c.subject_entity_id = e.id
       )
       or exists (
         select 1 from public.ril_relationships r
          where r.id = any(v_relationship_direct_ids)
            and (r.source_entity_id = e.id or r.target_entity_id = e.id)
       )
     );

  -- A claim or relationship that refers to an invalidated entity also needs
  -- review, even if its own evidence did not directly cite the forgotten file.
  select coalesce(array_agg(distinct c.id), '{}'::uuid[])
    into v_claim_ids
    from public.ril_claims c
   where c.owner_id = p_owner and c.subject_entity_id = any(v_entity_ids);
  v_claim_ids := v_claim_ids || v_claim_direct_ids;

  select coalesce(array_agg(distinct r.id), '{}'::uuid[])
    into v_relationship_ids
    from public.ril_relationships r
   where r.owner_id = p_owner
     and (r.source_entity_id = any(v_entity_ids) or r.target_entity_id = any(v_entity_ids));
  v_relationship_ids := v_relationship_ids || v_relationship_direct_ids;

  for v_row in
    select id, owner_id, scope_type, workspace_id, status
      from public.ril_entities where id = any(v_entity_ids) and owner_id = p_owner
  loop
    select (
      exists(select 1 from public.ril_evidence e where e.entity_id = v_row.id)
      or exists(
        select 1 from public.ril_claims c
        join public.ril_evidence e on e.claim_id = c.id
        where c.subject_entity_id = v_row.id
      )
      or exists(
        select 1 from public.ril_relationships r
        join public.ril_evidence e on e.relationship_id = r.id
        where r.source_entity_id = v_row.id or r.target_entity_id = v_row.id
      )
    ) into v_has_evidence;
    v_new_status := case when v_has_evidence then 'needs_review' else 'invalidated' end;
    update public.ril_entities
       set canonical_name = '[requires review]',
           entity_type = 'unknown',
           description = null,
           aliases = '{}'::text[],
           confidence_class = 'unresolved',
           status = v_new_status
     where id = v_row.id;
    insert into public.ril_reviews(owner_id,scope_type,workspace_id,target_kind,target_id,action,previous_status,new_status)
    values (v_row.owner_id,v_row.scope_type,v_row.workspace_id,'entity',v_row.id,p_action,v_row.status,v_new_status);
  end loop;

  for v_row in
    select id, owner_id, scope_type, workspace_id, status
      from public.ril_claims where id = any(v_claim_ids) and owner_id = p_owner
  loop
    select exists(select 1 from public.ril_evidence e where e.claim_id = v_row.id)
      into v_has_evidence;
    v_new_status := case when v_has_evidence then 'needs_review' else 'invalidated' end;
    update public.ril_claims
       set claim_text = '[requires review]',
           claim_type = 'unknown',
           temporal_expression = null,
           confidence_class = 'unresolved',
           status = v_new_status
     where id = v_row.id;
    insert into public.ril_reviews(owner_id,scope_type,workspace_id,target_kind,target_id,action,previous_status,new_status)
    values (v_row.owner_id,v_row.scope_type,v_row.workspace_id,'claim',v_row.id,p_action,v_row.status,v_new_status);
  end loop;

  for v_row in
    select id, owner_id, scope_type, workspace_id, status
      from public.ril_relationships where id = any(v_relationship_ids) and owner_id = p_owner
  loop
    select exists(select 1 from public.ril_evidence e where e.relationship_id = v_row.id)
      into v_has_evidence;
    v_new_status := case when v_has_evidence then 'needs_review' else 'invalidated' end;
    update public.ril_relationships
       set relationship_type = 'unknown',
           description = null,
           temporal_expression = null,
           confidence_class = 'unresolved',
           status = v_new_status
     where id = v_row.id;
    insert into public.ril_reviews(owner_id,scope_type,workspace_id,target_kind,target_id,action,previous_status,new_status)
    values (v_row.owner_id,v_row.scope_type,v_row.workspace_id,'relationship',v_row.id,p_action,v_row.status,v_new_status);
  end loop;
end;
$$;

-- Workspace membership removal must invalidate Workspace-scoped evidence
-- before the membership row disappears. Vault sources remain untouched.
create function public.ril_workspace_document_unlink()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  perform public.invalidate_ril_document_evidence(
    old.document_id, old.owner_id, old.workspace_id, 'scope_detached'
  );
  return old;
end;
$$;
create trigger workspace_documents_ril_unlink
  before delete on public.workspace_documents
  for each row execute function public.ril_workspace_document_unlink();

-- ---------------------------------------------------------------------
-- Extend the existing Forget completion transaction. RIL invalidation is
-- performed only after Storage purge and redaction completion have already
-- been confirmed by the existing lease-fenced Worker.
-- ---------------------------------------------------------------------
create or replace function public.finish_forget(
  p_document_id uuid, p_owner uuid, p_job_id uuid, p_token uuid
) returns void
language plpgsql security definer set search_path = '' as $$
declare
  d public.documents;
  j public.processing_jobs;
begin
  if p_owner is null or p_job_id is null or p_token is null then
    raise exception 'owner, job id and lease token are required' using errcode = '22023';
  end if;

  -- Preserve the established document -> job lock order and lease fencing.
  select * into d from public.documents
   where id = p_document_id and owner_id = p_owner for update;
  if not found then return; end if;
  if d.deleted_at is null then
    raise exception 'document is not tombstoned' using errcode = '55000';
  end if;

  select * into j from public.processing_jobs where id = p_job_id for update;
  if not found
     or j.owner_id is distinct from p_owner
     or j.target_id is distinct from d.id
     or j.job_type <> 'forget'
     or j.status <> 'processing'
     or j.claim_token is distinct from p_token
     or j.locked_until is null
     or j.locked_until <= clock_timestamp() then
    raise exception 'Forget job lease is missing, expired, or no longer owned' using errcode = '55000';
  end if;
  if j.storage_purged_at is null then
    raise exception 'Storage deletion has not been recorded for this document (mark_storage_purged)' using errcode = '55000';
  end if;
  if exists (select 1 from public.redaction_tasks where document_id = d.id and status = 'pending') then
    raise exception 'redaction tasks still pending' using errcode = '55000';
  end if;

  -- This and the hard delete below are in the same transaction. If anything
  -- fails, evidence and all RIL changes roll back together.
  perform public.invalidate_ril_document_evidence(d.id, d.owner_id, null, 'forget_invalidated');

  delete from public.segment_sources where document_id = d.id;
  delete from public.message_sources where document_id = d.id;
  delete from public.documents where id = d.id;
end;
$$;

-- ---------------------------------------------------------------------
-- RLS: browser reads only its own records; all writes except the review RPC
-- remain backend-only. The model cannot promote its own candidates.
-- ---------------------------------------------------------------------
alter table public.ril_entities enable row level security;
alter table public.ril_claims enable row level security;
alter table public.ril_relationships enable row level security;
alter table public.ril_evidence enable row level security;
alter table public.ril_reviews enable row level security;

revoke all on public.ril_entities, public.ril_claims, public.ril_relationships,
              public.ril_evidence, public.ril_reviews from anon, authenticated;

grant select on public.ril_entities, public.ril_claims, public.ril_relationships,
                public.ril_evidence, public.ril_reviews to authenticated;
revoke all on public.ril_entities, public.ril_claims, public.ril_relationships,
  public.ril_evidence from service_role;
grant select on public.ril_entities, public.ril_claims, public.ril_relationships,
  public.ril_evidence to service_role;
-- Backend extraction may create proposed records, but cannot set lifecycle status,
-- edit existing knowledge, delete evidence, or truncate any RIL table.
grant insert (owner_id,scope_type,workspace_id,canonical_name,entity_type,description,aliases,confidence_class,supersedes_entity_id)
  on public.ril_entities to service_role;
grant insert (owner_id,scope_type,workspace_id,subject_entity_id,claim_text,claim_type,temporal_expression,confidence_class,supersedes_claim_id)
  on public.ril_claims to service_role;
grant insert (owner_id,scope_type,workspace_id,source_entity_id,target_entity_id,relationship_type,description,temporal_expression,confidence_class,supersedes_relationship_id)
  on public.ril_relationships to service_role;
grant insert (owner_id,scope_type,workspace_id,target_kind,entity_id,claim_id,relationship_id,evidence_kind,origin,document_id,chunk_id,excerpt,user_assertion,inference_rationale,derived_from_evidence_id)
  on public.ril_evidence to service_role;
revoke all on public.ril_reviews from service_role;
grant select on public.ril_reviews to service_role;

create policy ril_entities_owner_read on public.ril_entities for select to authenticated
  using (owner_id = (select auth.uid()) and
    (scope_type = 'vault' or exists (
      select 1 from public.workspaces w
       where w.id = workspace_id and w.owner_id = (select auth.uid())
    )));
create policy ril_claims_owner_read on public.ril_claims for select to authenticated
  using (owner_id = (select auth.uid()) and
    (scope_type = 'vault' or exists (
      select 1 from public.workspaces w
       where w.id = workspace_id and w.owner_id = (select auth.uid())
    )));
create policy ril_relationships_owner_read on public.ril_relationships for select to authenticated
  using (owner_id = (select auth.uid()) and
    (scope_type = 'vault' or exists (
      select 1 from public.workspaces w
       where w.id = workspace_id and w.owner_id = (select auth.uid())
    )));
create policy ril_evidence_owner_read on public.ril_evidence for select to authenticated
  using (owner_id = (select auth.uid()) and
    (scope_type = 'vault' or exists (
      select 1 from public.workspaces w
       where w.id = workspace_id and w.owner_id = (select auth.uid())
    )));
create policy ril_reviews_owner_read on public.ril_reviews for select to authenticated
  using (owner_id = (select auth.uid()));

-- Every newly-created SECURITY DEFINER function is closed by default.
revoke all on function public.ril_evidence_immutable() from public, anon, authenticated, service_role;
revoke all on function public.ril_reviews_append_only() from public, anon, authenticated, service_role;
revoke all on function public.assert_ril_reference_scope() from public, anon, authenticated, service_role;
revoke all on function public.assert_ril_evidence_source() from public, anon, authenticated, service_role;
revoke all on function public.ril_workspace_document_unlink() from public, anon, authenticated, service_role;
revoke all on function public.invalidate_ril_document_evidence(uuid,uuid,uuid,text) from public, anon, authenticated, service_role;
revoke all on function public.review_ril_record(text,uuid,text) from public, anon, authenticated, service_role;
grant execute on function public.review_ril_record(text,uuid,text) to authenticated;
-- The invalidation helper is internal to finish_forget() and the Workspace unlink trigger;
-- do not expose it as a direct service-role RPC.

commit;
