\set ON_ERROR_STOP on
insert into auth.users(id) values ('00000000-0000-4000-8000-0000000000a1');
insert into public.documents(id,owner_id,title,original_filename,mime_type,file_size,storage_object_key,sha256,status)
 values ('00000000-0000-4000-8000-0000000000d1','00000000-0000-4000-8000-0000000000a1','Doc','d.txt','text/plain',1000,
 '00000000-0000-4000-8000-0000000000a1/original/00000000-0000-4000-8000-0000000000d1.txt', repeat('a',64), 'indexing');
create function pg_temp.job(p_type text, p_key text, p_token uuid) returns uuid language sql as $$
 insert into public.processing_jobs(owner_id,job_type,target_id,status,idempotency_key,claim_token,locked_until,locked_by)
 values ('00000000-0000-4000-8000-0000000000a1',p_type,'00000000-0000-4000-8000-0000000000d1','processing',p_key,p_token,now()+interval '5 min','t') returning id $$;
create function pg_temp.vec(k int) returns text language sql as $$ select '['||(select string_agg((((i*k)%7)/10.0)::text,',') from generate_series(1,768) i)||']' $$;
\set tok '''11111111-1111-4111-8111-111111111111'''
-- ===== FIRST INDEX RUN (chunker v1): 10 chunks, then 10 embeddings
select pg_temp.job('chunk','k-chunk-1',:tok::uuid) as j1 \gset
select public.write_chunks_for_job(:'j1',:tok::uuid,(select jsonb_agg(jsonb_build_object('owner_id','00000000-0000-4000-8000-0000000000a1','document_id','00000000-0000-4000-8000-0000000000d1','ordinal',n,'content','OLD content of chunk '||n,'page_start',1,'page_end',1,'heading_path',null,'token_count',5,'chunker_version','nodus-chunker-v1','content_sha256',md5('OLD'||n))) from generate_series(0,9) n));
select pg_temp.job('embed','k-embed-1',:tok::uuid) as j2 \gset
select public.write_embeddings_for_job(:'j2',:tok::uuid,(select jsonb_agg(jsonb_build_object('chunk_id',c.id,'document_id',c.document_id,'owner_id',c.owner_id,'model_id','gemini-embedding-2','provider','google','dimensions',768,'input_format_version','nodus-embedding-v1','embedding',pg_temp.vec(c.ordinal+1))) from public.chunks c where c.document_id='00000000-0000-4000-8000-0000000000d1'));
update public.documents set status='ready' where id='00000000-0000-4000-8000-0000000000d1';
create temp table before as select id, ordinal, content from public.chunks;
-- ===== RE-INDEX with a new chunker: 6 chunks with different boundaries/content
select pg_temp.job('chunk','k-chunk-2',:tok::uuid) as j3 \gset
select public.write_chunks_for_job(:'j3',:tok::uuid,(select jsonb_agg(jsonb_build_object('owner_id','00000000-0000-4000-8000-0000000000a1','document_id','00000000-0000-4000-8000-0000000000d1','ordinal',n,'content','NEW structured content '||n,'page_start',1,'page_end',1,'heading_path','Section '||n,'token_count',5,'chunker_version','nodus-chunker-v2','content_sha256',md5('NEW'||n))) from generate_series(0,5) n));
\echo '--- RESULT after re-index to fewer chunks (10 old -> 6 new)'
select 'chunks rows now' as what, count(*) from public.chunks
union all select 'of which still chunker-v1 (stale trailing)', count(*) from public.chunks where chunker_version='nodus-chunker-v1'
union all select 'embeddings rows still present', count(*) from public.chunk_embeddings
union all select 'embeddings attached to CHANGED text (chunk id kept, content replaced)', count(*) from public.chunk_embeddings e join public.chunks c on c.id=e.chunk_id join before b on b.id=c.id where b.content <> c.content;
\echo '--- verify stage rule: every chunk has a valid embedding?'
select bool_and(exists(select 1 from public.chunk_embeddings e where e.chunk_id=c.id and e.model_id='gemini-embedding-2' and e.dimensions=768)) as verify_would_say_complete from public.chunks c;
\echo '--- what a vector search can return for the live (ready) document: ordinal / content'
select c.ordinal, c.chunker_version, c.content from public.chunk_embeddings e join public.chunks c on c.id=e.chunk_id join public.documents d on d.id=c.document_id where d.status='ready' and e.model_id='gemini-embedding-2' order by c.ordinal;
