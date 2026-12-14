set search_path=public,extensions;
set hnsw.iterative_scan = strict_order; set hnsw.max_scan_tuples = 100000;
select 'strict_order max_scan 100k: '||count(*) from (select e.chunk_id from public.chunk_embeddings e where e.model_id='gemini-embedding-2' and e.document_id='10000000-0000-4000-8000-000000000042' order by e.embedding <=> (select v from qv) limit 8) s;
explain select e.chunk_id from public.chunk_embeddings e where e.model_id='gemini-embedding-2' and e.document_id='10000000-0000-4000-8000-000000000042' order by e.embedding <=> (select v from qv) limit 8;
