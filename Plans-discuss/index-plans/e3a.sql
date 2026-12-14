\set ON_ERROR_STOP on
create table vecs as select g as k, (select array_agg((random()*2-1)::real) from generate_series(1,768))::real[]::extensions.halfvec as v from generate_series(1,400) g;
create table qv as select (select array_agg((random()*2-1)::real) from generate_series(1,768))::real[]::extensions.halfvec as v;
create function public.fill(p_from int, p_to int) returns void language plpgsql as $$
declare n int; d uuid; u uuid := '00000000-0000-4000-8000-0000000000a1';
begin
  for n in p_from..p_to loop
    d := ('10000000-0000-4000-8000-'||lpad((n/1000)::text,12,'0'))::uuid;
    if n % 1000 = 0 then
      insert into public.documents(id,owner_id,title,original_filename,mime_type,file_size,storage_object_key,sha256,status)
      values (d,u,'D'||n,'d.txt','text/plain',1000,u||'/original/'||d||'.txt',md5('doc'||n)||md5('x'||n),'ready') on conflict do nothing;
    end if;
    insert into public.chunks(id,owner_id,document_id,ordinal,content,chunker_version)
    values (('20000000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid,u,d,n%1000,repeat(md5(n::text),60),'nodus-chunker-v1') on conflict do nothing;
  end loop;
  insert into public.chunk_embeddings(chunk_id,document_id,owner_id,model_id,provider,dimensions,input_format_version,embedding)
  select c.id,c.document_id,c.owner_id,'gemini-embedding-2','google',768,'nodus-embedding-v1',v.v
    from public.chunks c join public.vecs v on v.k = (c.ordinal % 400)+1
   where c.id >= ('20000000-0000-4000-8000-'||lpad(p_from::text,12,'0'))::uuid and c.id <= ('20000000-0000-4000-8000-'||lpad(p_to::text,12,'0'))::uuid
  on conflict do nothing;
end $$;
