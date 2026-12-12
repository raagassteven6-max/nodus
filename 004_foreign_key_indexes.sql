-- Nodus foreign-key support indexes (migration 004)
-- Adds child-side indexes for foreign keys reported by Supabase's performance advisor.
-- No table data is changed.

begin;

create index if not exists fk_chunk_embeddings_chunk_doc_owner_idx on public.chunk_embeddings (chunk_id, document_id, owner_id);
create index if not exists fk_chunk_embeddings_owner_idx on public.chunk_embeddings (owner_id);
create index if not exists fk_chunks_document_owner_idx on public.chunks (document_id, owner_id);
create index if not exists fk_conversations_workspace_owner_idx on public.conversations (workspace_id, owner_id);
create index if not exists fk_document_contents_document_owner_idx on public.document_contents (document_id, owner_id);
create index if not exists fk_document_contents_owner_idx on public.document_contents (owner_id);
create index if not exists fk_message_context_context_conversation_idx on public.message_context (context_message_id, conversation_id);
create index if not exists fk_message_context_context_owner_idx on public.message_context (context_message_id, owner_id);
create index if not exists fk_message_context_message_conversation_idx on public.message_context (message_id, conversation_id);
create index if not exists fk_message_context_message_owner_idx on public.message_context (message_id, owner_id);
create index if not exists fk_message_context_owner_idx on public.message_context (owner_id);
create index if not exists fk_message_segments_message_owner_idx on public.message_segments (message_id, owner_id);
create index if not exists fk_message_segments_owner_idx on public.message_segments (owner_id);
create index if not exists fk_message_sources_chunk_doc_owner_idx on public.message_sources (chunk_id, document_id, owner_id);
create index if not exists fk_message_sources_document_owner_idx on public.message_sources (document_id, owner_id);
create index if not exists fk_message_sources_message_owner_idx on public.message_sources (message_id, owner_id);
create index if not exists fk_message_sources_owner_idx on public.message_sources (owner_id);
create index if not exists fk_messages_conversation_owner_idx on public.messages (conversation_id, owner_id);
create index if not exists fk_messages_reply_conversation_idx on public.messages (in_reply_to, conversation_id);
create index if not exists fk_messages_owner_idx on public.messages (owner_id);
create index if not exists fk_redaction_tasks_message_owner_idx on public.redaction_tasks (message_id, owner_id);
create index if not exists fk_segment_sources_owner_idx on public.segment_sources (owner_id);
create index if not exists fk_segment_sources_segment_message_owner_idx on public.segment_sources (segment_id, message_id, owner_id);
create index if not exists fk_segment_sources_source_message_doc_owner_idx on public.segment_sources (source_id, message_id, document_id, owner_id);
create index if not exists fk_workspace_documents_document_owner_idx on public.workspace_documents (document_id, owner_id);
create index if not exists fk_workspace_documents_owner_idx on public.workspace_documents (owner_id);
create index if not exists fk_workspace_documents_workspace_owner_idx on public.workspace_documents (workspace_id, owner_id);
create index if not exists fk_workspaces_owner_idx on public.workspaces (owner_id);

commit;
