set search_path=public,extensions;
set maintenance_work_mem='512MB';
\timing on
create index emb2_hnsw on public.chunk_embeddings using hnsw (embedding halfvec_cosine_ops) where model_id = 'gemini-embedding-2';
\timing off
analyze public.chunk_embeddings;
select pg_size_pretty(pg_relation_size('public.emb2_hnsw')) as hnsw_size;
