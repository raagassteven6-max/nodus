import { createClient, type SupabaseClient } from "@supabase/supabase-js";
import { withStorageUploadTimeout } from "./storage-fetch";

const url = import.meta.env.VITE_SUPABASE_URL as string | undefined;
const anon = import.meta.env.VITE_SUPABASE_ANON_KEY as string | undefined;
// Keep the deployed API reachable even when Cloudflare Builds omits this optional build-time variable.
const api = ((import.meta.env.VITE_NODUS_API_URL as string | undefined)?.trim() || "https://nodus-ai-api.stevenedwardraagas.workers.dev").replace(/\/$/, "");
export const configured = Boolean(url && anon && api);
export const supabase: SupabaseClient | null = url && anon ? createClient(url, anon, { auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true }, global: { fetch: withStorageUploadTimeout(globalThis.fetch.bind(globalThis)) } }) : null;

export type Workspace = { id: string; name: string; description?: string | null; created_at?: string };
export type DocumentRecord = { id: string; title: string; original_filename: string; file_size: number; status: string; status_detail?: string | null; created_at: string; mime_type?: string | null; deleted_at?: string | null };
export type ForgetStatus = { documentId: string; jobId: string; status: "queued" | "processing" | "retryable_failure" | "permanent_failure" | "completed" | "cancelled" | "needs_user_action"; stage: string | null; createdAt: string; updatedAt: string; storagePurged: boolean };
export type ForgetReview = { id: string; message_id: string; action: string; origin: "retrieved" | "derived"; status: "awaiting_review"; created_at: string; content: string };
export type Conversation = { id: string; title: string | null; workspace_id: string | null; created_at: string; last_activity_at?: string; former_workspace_name?: string | null; workspace_deleted_at?: string | null };
export type Message = { id: string; role: "user" | "assistant"; content: string; status: string; created_at: string; provider?: string | null; model?: string | null; citations?: Citation[] };
export type Citation = { citation: number; documentId: string; chunkId: string; pageStart: number | null; pageEnd: number | null; headingPath: string | null; documentTitle?: string; originalFilename?: string };

export async function requireClient() {
  if (!supabase) throw new Error("Connect Supabase using the public VITE_SUPABASE_URL and VITE_SUPABASE_ANON_KEY settings.");
  const { data: { session } } = await supabase.auth.getSession();
  if (!session) throw new Error("Sign in to continue.");
  return { client: supabase, session };
}
async function apiPost<T>(path: string, body: unknown, idempotencyKey?: string): Promise<T> {
  const { session } = await requireClient();
  const response = await fetch(`${api}${path}`, { method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${session.access_token}`, ...(idempotencyKey ? { "idempotency-key": idempotencyKey } : {}) }, body: JSON.stringify(body) });
  const payload = await response.json().catch(() => ({})) as T & { error?: string };
  if (!response.ok) throw new Error(payload.error ?? `Request failed (${response.status})`);
  return payload;
}
export const backend = {
  createConversation: (workspaceId: string | null, title?: string) => apiPost<{conversationId:string}>("/v1/conversations", { workspaceId, title }),
  chat: (conversationId: string, message: string, scope: "vault" | "workspace" | "workspace_plus_vault", workspaceId: string | null, key: string) => apiPost<{answer:string;messageId:string;sources:Citation[];provider:string;model:string}>("/v1/chat", { conversationId, message, scope, workspaceId }, key),
  ingest: (documentId: string) => apiPost<{documentId:string;status:string}>("/v1/documents/ingest", { documentId }),
  forgetDocument: (documentId: string) => apiPost<ForgetStatus>("/v1/documents/forget", { documentId }),
  forgetStatus: (documentId: string) => apiPost<ForgetStatus>("/v1/documents/forget-status", { documentId }),
  health: async () => { const r = await fetch(`${api}/health`); if (!r.ok) throw new Error("API unavailable"); return r.json(); }
};
export async function listDocuments() { const {client}=await requireClient(); const {data,error}=await client.from("documents").select("id,title,original_filename,file_size,status,status_detail,created_at,mime_type").is("deleted_at",null).order("created_at",{ascending:false}); if(error) throw error; return (data??[]) as DocumentRecord[]; }
export async function getDocumentById(id:string) { const {client}=await requireClient(); const {data,error}=await client.from("documents").select("id,title,original_filename,file_size,status,status_detail,created_at,mime_type,deleted_at").eq("id",id).maybeSingle(); if(error) throw error; return (data??null) as DocumentRecord|null; }
export async function listForgetReviews() {
  const {client}=await requireClient();
  const {data:tasks,error}=await client.from("redaction_tasks").select("id,message_id,action,origin,status,created_at").eq("status","awaiting_review").order("created_at",{ascending:false}).limit(100);
  if(error) throw error;
  const rows=tasks??[];
  if(!rows.length) return [] as ForgetReview[];
  const {data:messages,error:messageError}=await client.from("messages").select("id,content").in("id",rows.map(row=>row.message_id));
  if(messageError) throw messageError;
  const contentById=new Map((messages??[]).map(message=>[message.id,message.content]));
  return rows.map(row=>({...row,content:contentById.get(row.message_id)??"[Answer unavailable]"})) as ForgetReview[];
}
export async function resolveForgetReview(taskId:string,decision:"keep"|"remove") {
  const {client}=await requireClient();
  const {error}=await client.rpc(decision==="keep"?"review_keep_answer":"review_remove_answer",{p_task:taskId});
  if(error) throw error;
}

export async function listWorkspaces() { const {client}=await requireClient(); const {data,error}=await client.from("workspaces").select("id,name,description,created_at").order("created_at",{ascending:false}); if(error) throw error; return (data??[]) as Workspace[]; }
export async function createWorkspace(name:string,description:string) {
  const {client}=await requireClient();
  const {data,error}=await client.from("workspaces").insert({name:name.trim(),description:description.trim()||null}).select("id,name,description,created_at").single();
  if(error) throw error;
  return data as Workspace;
}
export async function updateWorkspace(id:string,name:string,description:string) {
  const {client}=await requireClient();
  const {data,error}=await client.from("workspaces").update({name:name.trim(),description:description.trim()||null}).eq("id",id).select("id,name,description,created_at").maybeSingle();
  if(error) throw error;
  if(!data) throw new Error("Workspace not found or access denied.");
  return data as Workspace;
}
export async function deleteWorkspace(id:string) {
  const {client}=await requireClient();
  const {data,error}=await client.from("workspaces").delete().eq("id",id).select("id").maybeSingle();
  if(error) throw error;
  if(!data) throw new Error("Workspace not found or access denied.");
}
export async function listWorkspaceDocumentIds(workspaceId:string) {
  const {client}=await requireClient();
  const {data,error}=await client.from("workspace_documents").select("document_id").eq("workspace_id",workspaceId).order("linked_at",{ascending:false});
  if(error) throw error;
  return (data??[]).map(row=>row.document_id as string);
}
export async function addWorkspaceDocument(workspaceId:string,documentId:string) {
  const {client}=await requireClient();
  const {error}=await client.from("workspace_documents").insert({workspace_id:workspaceId,document_id:documentId});
  if(error) throw error;
}
export async function removeWorkspaceDocument(workspaceId:string,documentId:string) {
  const {client}=await requireClient();
  const {error}=await client.from("workspace_documents").delete().eq("workspace_id",workspaceId).eq("document_id",documentId);
  if(error) throw error;
}
export async function listWorkspaceConversations(workspaceId:string) {
  const {client}=await requireClient();
  const {data,error}=await client.from("conversations").select("id,title,workspace_id,created_at,last_activity_at,former_workspace_name,workspace_deleted_at").eq("workspace_id",workspaceId).order("last_activity_at",{ascending:false}).limit(100);
  if(error) throw error;
  return (data??[]) as Conversation[];
}

export async function listConversations() { const {client}=await requireClient(); const {data,error}=await client.from("conversations").select("id,title,workspace_id,created_at,last_activity_at,former_workspace_name,workspace_deleted_at").order("last_activity_at",{ascending:false,nullsFirst:false}).limit(50); if(error) throw error; return (data??[]) as Conversation[]; }
export async function getConversation(id:string) { const {client}=await requireClient(); const {data,error}=await client.from("conversations").select("id,title,workspace_id,created_at,last_activity_at,former_workspace_name,workspace_deleted_at").eq("id",id).maybeSingle(); if(error) throw error; return (data??null) as Conversation|null; }
export async function getMessages(id:string) {
  const {client}=await requireClient();
  const {data,error}=await client.from("messages").select("id,role,content,status,created_at,provider,model").eq("conversation_id",id).order("created_at");
  if(error) throw error;
  const messages=(data??[]) as Message[];
  const messageIds=messages.filter(m=>m.role==="assistant").map(m=>m.id);
  if(!messageIds.length) return messages;
  const {data:sourceRows,error:sourceError}=await client.from("message_sources").select("message_id,document_id,chunk_id,citation_order").in("message_id",messageIds).eq("cited",true).order("citation_order",{ascending:true});
  if(sourceError) throw sourceError;
  const sources=sourceRows??[];
  const documentIds=[...new Set(sources.map(s=>s.document_id))];
  const chunkIds=[...new Set(sources.map(s=>s.chunk_id).filter((v):v is string=>Boolean(v)))];
  const [{data:documents,error:documentError},{data:chunks,error:chunkError}]=await Promise.all([
    documentIds.length?client.from("documents").select("id,title,original_filename").in("id",documentIds):Promise.resolve({data:[],error:null}),
    chunkIds.length?client.from("chunks").select("id,page_start,page_end,heading_path").in("id",chunkIds):Promise.resolve({data:[],error:null})
  ]);
  if(documentError) throw documentError;
  if(chunkError) throw chunkError;
  const docMap=new Map((documents??[]).map(d=>[d.id,d]));
  const chunkMap=new Map((chunks??[]).map(c=>[c.id,c]));
  return messages.map(message=>({...message,citations:sources.filter(s=>s.message_id===message.id).map((source,index)=>{
    const doc=docMap.get(source.document_id);
    const chunk=chunkMap.get(source.chunk_id);
    return {citation:source.citation_order??index+1,documentId:source.document_id,chunkId:source.chunk_id??source.document_id,pageStart:chunk?.page_start??null,pageEnd:chunk?.page_end??null,headingPath:chunk?.heading_path??null,documentTitle:doc?.title??"Source unavailable",originalFilename:doc?.original_filename??""};
  })}));
}
export type UploadStage = "preparing" | "uploading" | "indexing";
export async function uploadDocument(file:File,onStage?:(stage:UploadStage)=>void) {
  const {session}=await requireClient();
  const ext=file.name.split(".").pop()?.toLowerCase()??"";
  const mime:Record<string,string>={pdf:"application/pdf",docx:"application/vnd.openxmlformats-officedocument.wordprocessingml.document",txt:"text/plain",md:"text/markdown"};
  if(!mime[ext]) throw new Error("Supported formats: PDF, DOCX, TXT and Markdown.");
  if(file.size<=0||file.size>25*1024*1024) throw new Error("File must be between 1 byte and 25 MiB.");
  onStage?.("preparing");
  const form=new FormData();
  form.append("file",file,file.name);
  onStage?.("uploading");
  const response=await fetch(`${api}/v1/documents/upload`,{
    method:"POST",
    headers:{authorization:`Bearer ${session.access_token}`},
    body:form,
  });
  const payload=await response.json().catch(()=>({})) as {documentId?:string;status?:string;error?:string};
  if(!response.ok||!payload.documentId) throw new Error(payload.error??`Upload failed (${response.status})`);
  onStage?.("indexing");
  try { return await backend.ingest(payload.documentId); }
  catch(error) {
    const detail=error instanceof Error?error.message.slice(0,500):"Could not start document indexing.";
    await supabase?.from("documents").update({status_detail:"Original file uploaded; indexing could not be started: "+detail}).eq("id",payload.documentId).eq("owner_id",session.user.id).eq("status","uploading");
    throw new Error("File uploaded, but indexing could not be started: "+detail);
  }
}
