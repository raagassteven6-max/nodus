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
export type ChatModel = { id: string; provider: string; name?: string; paid?: boolean; costClass?: "free_tier" | "credit_backed"; price?: string; tasks: string[]; available?: boolean; unavailableReason?: string };
export type ResearchRequest = {
  instruction: string; modelId: string; groqAccountId?: "GQ-KEY1" | "GQ-KEY2" | "GQ-KEY3"; scope: "vault" | "workspace"; workspaceId?: string | null;
  format?: "analytical_report" | "briefing" | "timeline" | "comparison" | "dossier";
  length?: "concise" | "standard" | "long"; audience?: string; tone?: string; includeSuggestions?: boolean;
};
export type ResearchSource = {
  citation: number; documentId: string; documentTitle: string; chunkId: string;
  pageStart: number | null; pageEnd: number | null; headingPath: string | null;
  sourceType: "retrieved_chunk" | "approved_ril_evidence";
};
export type ResearchResult = {
  status: "completed"; report: string; partial?: boolean; sources: ResearchSource[];
  model: string; provider: string; costClass: string; scope: "vault" | "workspace";
  workspaceId: string | null; promptVersion: string;
  retrieval: { strategy: string; maxEvidence: number; retrievedCount: number };
  rilContextCount: number; warnings: string[];
};
export type Citation = { citation: number; documentId: string; chunkId: string; pageStart: number | null; pageEnd: number | null; headingPath: string | null; documentTitle?: string; originalFilename?: string };

export async function requireClient() {
  if (!supabase) throw new Error("Connect Supabase using the public VITE_SUPABASE_URL and VITE_SUPABASE_ANON_KEY settings.");
  const { data: { session } } = await supabase.auth.getSession();
  if (!session) throw new Error("Sign in to continue.");
  return { client: supabase, session };
}
export function formatRilErrorMessage(error: unknown): string | null {
  const value = error && typeof error === "object" ? error as { message?: unknown; code?: unknown; status?: unknown } : null;
  const message = typeof error === "string" ? error : typeof value?.message === "string" ? value.message : "";
  const code = typeof value?.code === "string" ? value.code : "";
  const combined = `${code} ${message} ${String(value?.status ?? "")}`.toLowerCase();
  if (combined.includes("pgrst202")) {
    return "Knowledge Review cannot find a required RIL database function in the connected Supabase API schema. This is a schema/RPC availability mismatch, not a document-size problem. The ordered migrations and API schema cache must be reconciled before retrying.";
  }
  if (combined.includes("pgrst205")) {
    return "Knowledge Review cannot find a required RIL table or view in the connected Supabase API schema. This is a schema availability mismatch, not a document-size problem. Verify migrations 012–013 and the exposed schema before retrying.";
  }
  if (combined.includes("42501") || combined.includes("permission denied") || combined.includes("not allowed")) {
    return "Knowledge Review reached the database, but the connected role was denied access. Check the RIL table policies, function EXECUTE grants, and authenticated Worker review path; do not treat this as a missing migration.";
  }
  if (combined.includes("ril_rpc_missing")) {
    return "The deployed RIL Worker route is present, but its required database RPC is missing from the connected Supabase API. The RIL foundation migration (012) is not fully available to PostgREST; verify the migration ledger, function signature/grants, and schema cache before retrying.";
  }
  if (combined.includes("route_not_found")) {
    return "The connected AI API Worker does not recognize this RIL route. Its deployed bundle is older than the repository contract; the owner must deploy the reviewed AI API Worker before extraction or review can work.";
  }
  if (combined.includes("supabase_http_404")) {
    return "The RIL Worker route was reached, but a required Supabase REST resource returned HTTP 404. This is a backend database/API resource mismatch, not a document-size limit. Verify migrations 012–013, the required table or RPC, and PostgREST schema exposure/cache.";
  }
  if (combined.includes("ril_source_budget_exceeded_select_fewer_sources")) {
    return "One extraction batch exceeded its provider-call budget (30 chunks or 48,000 source characters). The coordinator normally splits larger selections into bounded calls; a single oversized chunk or an outdated Worker can still trigger this response. Check the deployed Worker version before reducing the whole document.";
  }
  return null;
}
function throwRilError(error: unknown): never {
  const message = formatRilErrorMessage(error);
  if (message) throw new Error(message);
  throw error;
}
async function apiPost<T>(path: string, body: unknown, idempotencyKey?: string): Promise<T> {
  const { session } = await requireClient();
  const response = await fetch(`${api}${path}`, { method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${session.access_token}`, ...(idempotencyKey ? { "idempotency-key": idempotencyKey } : {}) }, body: JSON.stringify(body) });
  const payload = await response.json().catch(() => ({})) as T & { error?: string };
  if (!response.ok) throw new Error((path.startsWith("/v1/ril/") ? formatRilErrorMessage(payload.error) : null) ?? payload.error ?? `Request failed (${response.status})`);
  return payload;
}
export type WrittenContentRequest = { workspaceId:string; contentType:"Article"|"Blog Post"|"Academic Writing"|"Report"|"Journalism / News"|"Custom Content"; instruction:string; modelId:string; groqAccountId?:"GQ-KEY1"|"GQ-KEY2"|"GQ-KEY3" };
export type SavedWrittenContentSummary = {id:string;content_id:string;title:string;content_type:string;workspace_name_snapshot:string;saved_at:string;provider:string|null;model:string|null};
export type SavedWrittenContent = SavedWrittenContentSummary & {content:string;content_format:"markdown"|"plain_text";source_snapshots:Array<{citation:number;documentId:string;documentTitle:string;originalFilename:string|null;chunkId:string|null;pageStart:number|null;pageEnd:number|null;headingPath:string|null}>;prompt_version:string|null};
export type WrittenContentResult = { status:"completed"; draft:string; partial?:boolean; sources:ResearchSource[]; provider:string; model:string; costClass:string; workspaceId:string; contentType:WrittenContentRequest["contentType"]; promptVersion:string; retrieval:{strategy:string;queryCount:number;candidateCount:number;selectedCount:number}; warnings:string[] };
export const backend = {
  createConversation: (workspaceId: string | null, title?: string) => apiPost<{conversationId:string}>("/v1/conversations", { workspaceId, title }),
  models: () => apiPost<{models:ChatModel[]}>("/v1/models", {}),
  chat: (conversationId: string, message: string, scope: "vault" | "workspace" | "workspace_plus_vault", workspaceId: string | null, key: string, modelId = "auto", groqAccountId?: "GQ-KEY1" | "GQ-KEY2" | "GQ-KEY3") => apiPost<{answer:string;messageId:string;sources:Citation[];provider:string;model:string}>("/v1/chat", { conversationId, message, scope, workspaceId, modelId, ...(groqAccountId ? { groqAccountId } : {}) }, key),
  ingest: (documentId: string) => apiPost<{documentId:string;status:string}>("/v1/documents/ingest", { documentId }),
  forgetDocument: (documentId: string) => apiPost<ForgetStatus>("/v1/documents/forget", { documentId }),
  forgetStatus: (documentId: string) => apiPost<ForgetStatus>("/v1/documents/forget-status", { documentId }),
  extractRilCandidates: (request: RilExtractionRequest, key: string) => apiPost<RilExtractionResult>("/v1/ril/extract", request, key),
  reviewRilCandidates: (decisions: Array<{kind:RilCandidate["kind"];id:string;action:RilReviewAction}>) =>
    apiPost<{status:"completed";results:Array<{kind:string;id:string;action:string;status:string}>}>("/v1/ril/review", { decisions }),
  runResearch: (request: ResearchRequest) => apiPost<ResearchResult>("/v1/research", request),
  runWrittenContent: (request: WrittenContentRequest) => apiPost<WrittenContentResult>("/v1/written-content", request),
  saveWrittenContent: (request: {workspaceId:string;title:string;content:string;contentType:WrittenContentRequest["contentType"];sources:ResearchSource[];provider:string;model:string;promptVersion:string}) => apiPost<{saved:SavedWrittenContent}>("/v1/written-content/save", request),
  listSavedWrittenContent: async () => { const {session}=await requireClient(); const r=await fetch(`${api}/v1/written-content/saved`,{headers:{authorization:`Bearer ${session.access_token}`}}); const p=await r.json(); if(!r.ok) throw new Error(p.error==="saved_content_schema_missing"?"Saved Content is not available yet: database migration 014 (saved_written_content table) has not been applied to this connected Supabase project.":p.error??"Saved content retrieval failed"); return p as {items:SavedWrittenContentSummary[]}; },
  getSavedWrittenContent: async (id:string) => { const {session}=await requireClient(); const r=await fetch(`${api}/v1/written-content/saved/${id}`,{headers:{authorization:`Bearer ${session.access_token}`}}); const p=await r.json(); if(!r.ok) throw new Error(p.error==="saved_content_schema_missing"?"Saved Content is not available yet: database migration 014 (saved_written_content table) has not been applied to this connected Supabase project.":p.error??"Saved content retrieval failed"); return p as {saved:SavedWrittenContent}; },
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
export type RilScope = "vault" | "workspace";
export type RilReviewAction = "approve" | "reject" | "defer" | "dispute";
export type RilCandidateEvidence = {
  id: string; evidence_kind: string; origin: string; excerpt?: string | null;
  user_assertion?: string | null; inference_rationale?: string | null;
  document_id?: string | null; chunk_id?: string | null;
  document_title?: string | null; page_start?: number | null; page_end?: number | null; heading_path?: string | null;
};
export type RilCandidate = {
  id: string; kind: "entity" | "claim" | "relationship"; status: string;
  classification?: string; ai_reasoning?: string | null; limitations?: string | null; suggested_action?: string | null;
  scope_type: RilScope; workspace_id: string | null; created_at: string; confidence_class?: string;
  canonical_name?: string; entity_type?: string; description?: string | null; aliases?: string[];
  claim_text?: string; claim_type?: string; subject_entity_id?: string | null; temporal_expression?: string | null;
  source_entity_id?: string; target_entity_id?: string; relationship_type?: string;
  evidence: RilCandidateEvidence[];
  reviews: Array<{action:string;previous_status:string|null;new_status:string|null;created_at:string}>;
  possibleMatches: Array<{id:string;canonical_name:string}>;
};
export type RilExtractionRequest = {
  scope: RilScope; workspaceId?: string | null; mode?: "selected" | "workspace_all";
  documentIds?: string[]; modelId?: string; groqAccountId?: "GQ-KEY1" | "GQ-KEY2" | "GQ-KEY3";
};
export type RilExtractionResult = {
  status: "completed"; candidateIds: {entities:string[];claims:string[];relationships:string[]};
  candidateCounts: {entities:number;claims:number;relationships:number};
  warnings: string[]; unresolvedCount: number; sourceCount: number; chunkCount: number;
  model: string; provider: string; promptVersion: string; replay?: boolean;
  sources?: Array<{documentId:string;title:string;status:string}>;
  sourceChunks?: Array<{chunkId:string;documentId:string;pageStart:number|null;pageEnd:number|null;headingPath:string|null}>;
  unresolved?: Array<{issue:string;chunkIds:string[]}>;
  possibleMatches?: Array<{candidateKey:string;existingEntityId:string;existingName:string;matchType:string}>;
};

export async function listRilCandidates(scope: RilScope, workspaceId: string | null = null) {
  if (scope === "workspace" && !workspaceId) throw new Error("Choose a workspace to inspect its knowledge.");
  const {client}=await requireClient();
  const scoped = <T extends {eq:(column:string,value:unknown)=>T;is:(column:string,value:null)=>T}>(query:T) =>
    workspaceId ? query.eq("workspace_id",workspaceId) : query.is("workspace_id",null);
  const [entityResult,claimResult,relationshipResult] = await Promise.all([
    scoped(client.from("ril_entities").select("id,scope_type,workspace_id,canonical_name,entity_type,description,aliases,confidence_class,classification,ai_reasoning,limitations,suggested_action,status,created_at").eq("scope_type",scope).order("created_at",{ascending:false}).limit(100)),
    scoped(client.from("ril_claims").select("id,scope_type,workspace_id,subject_entity_id,claim_text,claim_type,temporal_expression,confidence_class,classification,ai_reasoning,limitations,suggested_action,status,created_at").eq("scope_type",scope).order("created_at",{ascending:false}).limit(100)),
    scoped(client.from("ril_relationships").select("id,scope_type,workspace_id,source_entity_id,target_entity_id,relationship_type,description,temporal_expression,confidence_class,classification,ai_reasoning,limitations,suggested_action,status,created_at").eq("scope_type",scope).order("created_at",{ascending:false}).limit(100)),
  ]);
  if(entityResult.error) throwRilError(entityResult.error);
  if(claimResult.error) throwRilError(claimResult.error);
  if(relationshipResult.error) throwRilError(relationshipResult.error);
  const entities=entityResult.data??[], claims=claimResult.data??[], relationships=relationshipResult.data??[];
  const [entityEvidence,claimEvidence,relationshipEvidence] = await Promise.all([
    entities.length?client.from("ril_evidence").select("id,entity_id,evidence_kind,origin,excerpt,user_assertion,inference_rationale,document_id,chunk_id").eq("target_kind","entity").in("entity_id",entities.map(x=>x.id)):Promise.resolve({data:[],error:null}),
    claims.length?client.from("ril_evidence").select("id,claim_id,evidence_kind,origin,excerpt,user_assertion,inference_rationale,document_id,chunk_id").eq("target_kind","claim").in("claim_id",claims.map(x=>x.id)):Promise.resolve({data:[],error:null}),
    relationships.length?client.from("ril_evidence").select("id,relationship_id,evidence_kind,origin,excerpt,user_assertion,inference_rationale,document_id,chunk_id").eq("target_kind","relationship").in("relationship_id",relationships.map(x=>x.id)):Promise.resolve({data:[],error:null}),
  ]);
  if(entityEvidence.error) throwRilError(entityEvidence.error);
  if(claimEvidence.error) throwRilError(claimEvidence.error);
  if(relationshipEvidence.error) throwRilError(relationshipEvidence.error);
  type EvidenceRow = {id:string;entity_id?:string;claim_id?:string;relationship_id?:string;evidence_kind:string;origin:string;excerpt:string|null;user_assertion:string|null;inference_rationale:string|null;document_id:string|null;chunk_id:string|null};
  const evidenceRows=[
    ...(entityEvidence.data??[]),...(claimEvidence.data??[]),...(relationshipEvidence.data??[])
  ] as EvidenceRow[];
  const documentIds=[...new Set(evidenceRows.map(x=>x.document_id).filter((x):x is string=>Boolean(x)))];
  const chunkIds=[...new Set(evidenceRows.map(x=>x.chunk_id).filter((x):x is string=>Boolean(x)))];
  const [documents,chunks] = await Promise.all([
    documentIds.length?client.from("documents").select("id,title").in("id",documentIds):Promise.resolve({data:[],error:null}),
    chunkIds.length?client.from("chunks").select("id,page_start,page_end,heading_path").in("id",chunkIds):Promise.resolve({data:[],error:null}),
  ]);
  if(documents.error) throwRilError(documents.error);
  if(chunks.error) throwRilError(chunks.error);
  const docMap=new Map((documents.data??[]).map(x=>[x.id,x.title]));
  const chunkMap=new Map((chunks.data??[]).map(x=>[x.id,x]));
  const allIds=[...entities,...claims,...relationships].map(x=>x.id);
  const reviews=allIds.length?await client.from("ril_reviews").select("target_kind,target_id,action,previous_status,new_status,created_at").in("target_id",allIds).order("created_at",{ascending:false}).limit(500):{data:[],error:null};
  if(reviews.error) throwRilError(reviews.error);
  const evidenceFor=(kind:string,id:string):RilCandidateEvidence[]=>evidenceRows
    .filter(x=>kind==="entity"?x.entity_id===id:kind==="claim"?x.claim_id===id:x.relationship_id===id)
    .map(x=>({id:x.id,evidence_kind:x.evidence_kind,origin:x.origin,excerpt:x.excerpt,user_assertion:x.user_assertion,
      inference_rationale:x.inference_rationale,document_id:x.document_id,chunk_id:x.chunk_id,
      document_title:x.document_id?docMap.get(x.document_id)??"Source unavailable":null,
      page_start:x.chunk_id?chunkMap.get(x.chunk_id)?.page_start??null:null,
      page_end:x.chunk_id?chunkMap.get(x.chunk_id)?.page_end??null:null,
      heading_path:x.chunk_id?chunkMap.get(x.chunk_id)?.heading_path??null:null}));
  const historyFor=(kind:string,id:string)=>((reviews.data??[]).filter(x=>x.target_kind===kind&&x.target_id===id)
    .map(x=>({action:x.action,previous_status:x.previous_status,new_status:x.new_status,created_at:x.created_at})));
  const possibleMatches=(candidateName:string)=>entities.filter(x=>x.status==="approved"&&
    (x.canonical_name.normalize("NFKC").toLowerCase()===candidateName.normalize("NFKC").toLowerCase()||
     (x.aliases??[]).some((a:string)=>a.normalize("NFKC").toLowerCase()===candidateName.normalize("NFKC").toLowerCase())))
    .map(x=>({id:x.id,canonical_name:x.canonical_name}));
  return [
    ...entities.map(x=>({ ...x,kind:"entity" as const,evidence:evidenceFor("entity",x.id),reviews:historyFor("entity",x.id),possibleMatches:possibleMatches(x.canonical_name)})),
    ...claims.map(x=>({ ...x,kind:"claim" as const,evidence:evidenceFor("claim",x.id),reviews:historyFor("claim",x.id),possibleMatches:[]})),
    ...relationships.map(x=>({ ...x,kind:"relationship" as const,evidence:evidenceFor("relationship",x.id),reviews:historyFor("relationship",x.id),possibleMatches:[]})),
  ] as RilCandidate[];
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
