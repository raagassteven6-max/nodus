-- 011: fall back to OR matching when a natural-language question is too restrictive.
begin;

create or replace function public.search_chunks_keyword(
  query_text text,
  scope text default 'vault',
  p_workspace_id uuid default null,
  match_count integer default 8
) returns table (
  chunk_id uuid, document_id uuid, ordinal integer, page_start integer,
  page_end integer, heading_path text, content text, rank real
)
language plpgsql stable set search_path = 'public' as $$
declare
  tsq tsquery;
  fallback_terms text;
  found_rows integer := 0;
begin
  if scope = 'approved_memories_only' then
    raise exception 'approved_memories_only is served by the memory feature, not document search' using errcode = '0A000';
  end if;
  if scope not in ('workspace','vault','workspace_plus_vault') then
    raise exception 'unsupported retrieval scope: %', scope using errcode = '22023';
  end if;
  if scope in ('workspace','workspace_plus_vault') and p_workspace_id is null then
    raise exception 'scope % needs a workspace id', scope using errcode = '22023';
  end if;
  if p_workspace_id is not null and not exists (select 1 from public.workspaces w where w.id = p_workspace_id) then
    raise exception 'workspace not found' using errcode = '22023';
  end if;

  tsq := websearch_to_tsquery('simple', query_text);
  return query
    select c.id, c.document_id, c.ordinal, c.page_start, c.page_end, c.heading_path, c.content,
           (ts_rank_cd(c.fts, tsq)
              * case when scope = 'workspace_plus_vault' and wd.document_id is not null then 1.25 else 1.0 end)::real
    from public.chunks c
    join public.documents d on d.id = c.document_id
    left join public.workspace_documents wd
           on wd.document_id = c.document_id and wd.workspace_id = p_workspace_id
    where c.fts @@ tsq
      and d.deleted_at is null
      and d.status in ('ready','ready_keyword_only')
      and (scope in ('vault','workspace_plus_vault') or wd.document_id is not null)
    order by 8 desc
    limit least(greatest(match_count, 1), 30);
  get diagnostics found_rows = row_count;

  if found_rows = 0 then
    select string_agg(lexeme, ' | ' order by lexeme)
      into fallback_terms
    from unnest(tsvector_to_array(to_tsvector('simple', query_text))) as lexeme
    where lexeme not in (
      'a','an','and','are','as','at','be','been','being','by','for','from','has','have','had',
      'how','i','in','into','is','it','its','of','on','or','that','the','their','them','there',
      'these','this','those','to','was','were','what','when','where','which','who','why','will',
      'with','according','about','document','documents','research','discovered'
    );
    if fallback_terms is not null then
      tsq := to_tsquery('simple', fallback_terms);
      return query
        select c.id, c.document_id, c.ordinal, c.page_start, c.page_end, c.heading_path, c.content,
               (ts_rank_cd(c.fts, tsq)
                  * case when scope = 'workspace_plus_vault' and wd.document_id is not null then 1.25 else 1.0 end)::real
        from public.chunks c
        join public.documents d on d.id = c.document_id
        left join public.workspace_documents wd
               on wd.document_id = c.document_id and wd.workspace_id = p_workspace_id
        where c.fts @@ tsq
          and d.deleted_at is null
          and d.status in ('ready','ready_keyword_only')
          and (scope in ('vault','workspace_plus_vault') or wd.document_id is not null)
        order by 8 desc
        limit least(greatest(match_count, 1), 30);
    end if;
  end if;
end;
$$;

-- Keyword retrieval is an authenticated, RLS-scoped browser RPC. The AI API
-- forwards the caller's user token; service_role and anonymous callers do not
-- receive direct execution rights. Revoke the default PUBLIC function grant.
revoke all on function public.search_chunks_keyword(text, text, uuid, integer)
  from public, anon, service_role;
grant execute on function public.search_chunks_keyword(text, text, uuid, integer)
  to authenticated;

commit;
