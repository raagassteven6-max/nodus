import { createClient, type SupabaseClient } from "@supabase/supabase-js";
import { withStorageUploadTimeout } from "./storage-fetch";

const url = import.meta.env.VITE_SUPABASE_URL as string | undefined;
const anon = import.meta.env.VITE_SUPABASE_ANON_KEY as string | undefined;
const api = (import.meta.env.VITE_NODUS_API_URL as string | undefined)?.replace(/\/$/, "") ?? "";
export const configured = Boolean(url && anon && api);
export const supabase: SupabaseClient | null = url && anon ? createClient(url, anon, { auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true }, global: { fetch: withStorageUploadTimeout(globalThis.fetch.bind(globalThis)) } }) : null;

export type Workspace = { id: string; name: string; description?: string | null; created_at?: string };
export type DocumentRecord = { id: string; title: string; original_filename: string; file_size: number; status: string; status_detail?: string | null; created_at: string; mime_type?: string | null };
export type Conversation = { id: string; title: string | null; workspace_id: string | null; created_at: string; last_activity_at?: string };
export type Message = { id: string; role: "user" | "assistant"; content: string; status: string; created_at: string; provider?: string | null; model?: string | null };
export type Citation = { citation: number; documentId: string; chunkId: string; pageStart: number | null; pageEnd: number | null; headingPath: string | null };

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
  health: async () => { const r = await fetch(`${api}/health`); if (!r.ok) throw new Error("API unavailable"); return r.json(); }
};
export async function listDocuments() { const {client}=await requireClient(); const {data,error}=await client.from("documents").select("id,title,original_filename,file_size,status,status_detail,created_at,mime_type").is("deleted_at",null).order("created_at",{ascending:false}); if(error) throw error; return (data??[]) as DocumentRecord[]; }
export async function listWorkspaces() { const {client}=await requireClient(); const {data,error}=await client.from("workspaces").select("id,name,description,created_at").order("created_at",{ascending:false}); if(error) throw error; return (data??[]) as Workspace[]; }
export async function listConversations() { const {client}=await requireClient(); const {data,error}=await client.from("conversations").select("id,title,workspace_id,created_at,last_activity_at").order("last_activity_at",{ascending:false,nullsFirst:false}).limit(50); if(error) throw error; return (data??[]) as Conversation[]; }
export async function getMessages(id:string) { const {client}=await requireClient(); const {data,error}=await client.from("messages").select("id,role,content,status,created_at,provider,model").eq("conversation_id",id).order("created_at"); if(error) throw error; return (data??[]) as Message[]; }
export type UploadStage = "preparing" | "uploading" | "indexing";
export async function uploadDocument(file:File,onStage?:(stage:UploadStage)=>void) {
  const {client,session}=await requireClient();
  const ext=file.name.split(".").pop()?.toLowerCase()??"";
  const mime:Record<string,string>={pdf:"application/pdf",docx:"application/vnd.openxmlformats-officedocument.wordprocessingml.document",txt:"text/plain",md:"text/markdown"};
  if(!mime[ext]) throw new Error("Supported formats: PDF, DOCX, TXT and Markdown.");
  if(file.size<=0||file.size>25*1024*1024) throw new Error("File must be between 1 byte and 25 MiB.");
  onStage?.("preparing");
  const bytes=await file.arrayBuffer(); const hash=Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256",bytes))).map(x=>x.toString(16).padStart(2,"0")).join("");
  const id=crypto.randomUUID(); const key=session.user.id+"/original/"+id+"."+ext;
  const {error:insertError}=await client.from("documents").insert({id,owner_id:session.user.id,title:file.name.replace(/\.[^.]+$/,"").slice(0,300)||file.name,original_filename:file.name,mime_type:mime[ext],file_size:file.size,storage_object_key:key,sha256:hash,status:"uploading"});
  if(insertError) throw insertError;
  onStage?.("uploading");
  const {error:uploadError}=await client.storage.from("vault").upload(key,file,{contentType:mime[ext],upsert:false});
  if(uploadError) {
    const timedOut=/abort|timeout/i.test(uploadError.message);\n    const detail=(timedOut?"Storage upload timed out after 120 seconds. Check your connection and try again.":uploadError.message).slice(0,500);
    const {error:statusError}=await client.from("documents").update({status:"failed",status_detail:detail}).eq("id",id).eq("owner_id",session.user.id).eq("status","uploading");
    if(statusError) throw new Error("Storage upload failed: "+detail+". The document status could not be updated: "+statusError.message);
    throw new Error("Storage upload failed: "+detail);
  }
  onStage?.("indexing");
  try { return await backend.ingest(id); }
  catch(error) {
    const detail=error instanceof Error?error.message.slice(0,500):"Could not start document indexing.";
    await client.from("documents").update({status_detail:"Original file uploaded; indexing could not be started: "+detail}).eq("id",id).eq("owner_id",session.user.id).eq("status","uploading");
    throw new Error("File uploaded, but indexing could not be started: "+detail);
  }
}
