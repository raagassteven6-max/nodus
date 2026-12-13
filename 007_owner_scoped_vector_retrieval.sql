-- 007: owner-scoped semantic chunk retrieval for the authenticated AI API.
-- SECURITY DEFINER is used because chunk_embeddings is intentionally backend-only.
-- Every result is explicitly bound to auth.uid(); clients cannot supply an owner id.
begin;

create or replace function public.search_chunks_vector(
  p_query_embedding extensions.halfvec(768),
  p_model_id text,
  p_scope text default 'vault',
  p_workspace_id uuid default null,
  p_match_count integer default 8
)
returns table(
  chunk_id uuid,
  document_id uuid,
  ordinal integer,
  page_start integer,
  page_end integer,
  heading_path text,
  content text,
  similarity real
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_owner uuid := auth.uid();
begin
  if v_owner is null then
    raise exception 'authentication required' using errcode = '42501';
  end if;
  if p_model_id not in ('gemini-embedding-2', 'gemini-embedding-001') then
    raise exception 'unsupported embedding model' using errcode = '22023';
  end if;
  if p_scope not in ('workspace', 'vault', 'workspace_plus_vault') then
    raise exception 'unsupported retrieval scope' using errcode = '22023';
  end if;
  if p_scope in ('workspace', 'workspace_plus_vault') and p_workspace_id is null then
    raise exception 'workspace scope requires a workspace id' using errcode = '22023';
  end if;
  if p_workspace_id is not null and not exists (
    select 1 from public.workspaces w where w.id = p_workspace_id and w.owner_id = v_owner
  ) then
    raise exception 'workspace not found' using errcode = 'P0002';
  end if;
  if extensions.vector_dims(p_query_embedding) <> 768 then
    raise exception 'embedding dimension mismatch' using errcode = '22023';
  end if;

  return query
  select c.id, c.document_id, c.ordinal, c.page_start, c.page_end, c.heading_path, c.content,
         (1 - (e.embedding <=> p_query_embedding))::real as similarity
    from public.chunk_embeddings e
    join public.chunks c
      on c.id = e.chunk_id and c.document_id = e.document_id and c.owner_id = e.owner_id
    join public.documents d
      on d.id = c.document_id and d.owner_id = c.owner_id
    left join public.workspace_documents wd
      on wd.document_id = c.document_id and wd.workspace_id = p_workspace_id
   where e.owner_id = v_owner
     and d.owner_id = v_owner
     and e.model_id = p_model_id
     and d.deleted_at is null
     and d.status in ('ready', 'ready_keyword_only')
     and (p_scope = 'vault'
          or (p_scope = 'workspace' and wd.document_id is not null)
          or (p_scope = 'workspace_plus_vault'))
   order by e.embedding <=> p_query_embedding
   limit least(greatest(coalesce(p_match_count, 8), 1), 30);
end;
$$;

revoke all on function public.search_chunks_vector(extensions.halfvec, text, text, uuid, integer)
  from public, anon, service_role;
grant execute on function public.search_chunks_vector(extensions.halfvec, text, text, uuid, integer)
  to authenticated;

commit;
