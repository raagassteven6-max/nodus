-- Nodus migration 006: restore the least-privilege client grants expected by 001_core_schema.sql.
-- Staging drift was detected: the RLS policies existed, but the corresponding column-level
-- grants were absent, making the intended review-list and document metadata/status APIs unreachable.
begin;

grant select (id, message_id, action, origin, status, created_at)
  on public.redaction_tasks to authenticated;

grant update (title, status, status_detail)
  on public.documents to authenticated;

commit;
