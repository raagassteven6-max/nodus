import { useEffect, useRef, useState, type FormEvent, type ReactNode } from "react";
import { Link, NavLink, Navigate, Route, Routes, useLocation, useNavigate, useParams } from "react-router-dom";
import { Activity, ArrowLeft, ArrowUpRight, BookOpen, Brain, Check, ChevronDown, CircleHelp, FileText, FolderKanban, Layers3, LoaderCircle, MessageSquare, Plus, Search, Send, Settings as SettingsIcon, ShieldCheck, Sparkles, Upload } from "lucide-react";
import { addWorkspaceDocument, backend, configured, createWorkspace, deleteWorkspace, getConversation, getDocumentById, getMessages, listConversations, listDocuments, listForgetReviews, listRilCandidates, listWorkspaceConversations, listWorkspaceDocumentIds, listWorkspaces, removeWorkspaceDocument, resolveForgetReview, supabase, updateWorkspace, uploadDocument, type DocumentRecord, type ForgetReview, type ForgetStatus, type Message, type RilCandidate, type RilReviewAction, type RilScope, type UploadStage } from "./lib/backend";
import { MessageMarkdown } from "./components/MessageMarkdown";
import { CustomPicker } from "./components/CustomPicker";
import { formatModelDisplayName } from "./lib/model-label";
import { ResearchPage } from "./components/ResearchPage";

function useData<T>(load:()=>Promise<T>,deps:unknown[]=[]){const [data,setData]=useState<T|null>(null);const [error,setError]=useState("");const [busy,setBusy]=useState(true);const refresh=async()=>{setBusy(true);setError("");try{setData(await load())}catch(e){setError(e instanceof Error?e.message:"Something went wrong")}finally{setBusy(false)}};useEffect(()=>{void refresh()},deps);return {data,error,busy,refresh,setData};}
function App(){const location=useLocation();const [user,setUser]=useState<string|null>(null);const [authBusy,setAuthBusy]=useState(true);useEffect(()=>{if(!supabase){setAuthBusy(false);return}supabase.auth.getSession().then(({data})=>setUser(data.session?.user.email??null)).finally(()=>setAuthBusy(false));const {data}=supabase.auth.onAuthStateChange((_e,s)=>setUser(s?.user.email??null));return()=>data.subscription.unsubscribe()},[]);
return <div className="app-shell"><main className="main-area"><header className="topbar"><Link className="nodus-header-mark" to="/conversations/new" aria-label="Nodus home" title="Nodus"><img src="/nodus-logo.png" alt="" /></Link><nav className="product-tabs limelight-nav" aria-label="Main navigation"><span className="limelight-nav-light" aria-hidden="true"/><NavLink to="/vault" className={({isActive})=>isActive?"active":""}>Vault</NavLink><NavLink to="/conversations/new" className={({isActive})=>isActive||location.pathname.startsWith("/conversations/")?"active":""}>Chat</NavLink><NavLink to="/lab" className={({isActive})=>isActive||location.pathname.startsWith("/lab/")||location.pathname==="/research"?"active":""}>Lab</NavLink></nav><div className="top-actions"><Link className="icon-btn header-settings" to="/settings" aria-label="Settings" title="Settings"><SettingsIcon size={18}/></Link><span className="connection"><i/> {configured?"Connected":"Setup needed"}</span></div></header><div className="page-wrap"><Routes><Route path="/" element={<Navigate to="/conversations/new" replace/>}/><Route path="/lab" element={<LabPage/>}/><Route path="/lab/written-content" element={<WrittenContentPage/>}/><Route path="/lab/saved-content" element={<SavedContentPage/>}/><Route path="/lab/saved-content/:id" element={<SavedContentDetailPage/>}/><Route path="/home" element={<HomePage user={user}/>}/><Route path="/conversations" element={<ConversationsPage/>}/><Route path="/conversations/:id" element={<ChatPage/>}/><Route path="/vault" element={<VaultHubPage/>}/><Route path="/vault/sources" element={<VaultPage/>}/><Route path="/vault/workspaces" element={<WorkspaceIndexPage/>}/><Route path="/vault/:documentId" element={<DocumentPage/>}/><Route path="/workspaces/:id" element={<WorkspacePage/>}/><Route path="/research" element={<ResearchPage/>}/><Route path="/lab/nodusiam" element={<BrainPage/>}/><Route path="/second-brain" element={<Navigate to="/lab/nodusiam" replace/>}/><Route path="/settings" element={<SettingsPage user={user} authBusy={authBusy}/>}/><Route path="*" element={<Navigate to="/conversations/new" replace/>}/></Routes></div></main></div>}
function Heading({eyebrow,title,sub,action}:{eyebrow:string;title:string;sub:string;action?:ReactNode}){return <div className="page-heading"><div><div className="eyebrow">{eyebrow}</div><h1>{title}</h1><p>{sub}</p></div>{action}</div>}
function State({busy,error,empty,children,onRetry,isEmpty=false}:{busy:boolean;error:string;empty?:string;children:ReactNode;onRetry?:()=>void;isEmpty?:boolean}){if(busy)return <div className="state"><LoaderCircle className="spin" size={20}/><span>Loading your space…</span></div>;if(error)return <div className="state error-state"><CircleHelp size={20}/><span>{error}</span>{onRetry&&<button className="text-btn" onClick={onRetry}>Retry</button>}</div>;if(isEmpty)return <div className="empty-state">{empty??"Nothing here yet."}</div>;return children}
function HomePage({user}:{user:string|null}){const docs=useData(listDocuments),convos=useData(listConversations),spaces=useData(listWorkspaces);const navto=useNavigate();return <><Heading eyebrow="YOUR KNOWLEDGE, IN ONE PLACE" title="A quieter way to think." sub={user? "Pick up a thread, explore your Vault, or start with a question.":"Connect your private workspace to begin."} action={<button className="primary-btn" onClick={()=>navto("/conversations/new")}><Plus size={16}/> New conversation</button>}/><div className="hero-panel"><div className="hero-orbit"><div className="orbit-core"><Sparkles size={24}/></div><span className="orbit-dot dot-a"/><span className="orbit-dot dot-b"/><span className="orbit-dot dot-c"/></div><div className="hero-copy"><div className="eyebrow blue">PERSONAL KNOWLEDGE ENGINE</div><h2>Think across what<br/>you already know.</h2><p>Ask questions grounded in your documents. Keep context close. Let useful ideas find their way back.</p><button className="hero-link" onClick={()=>navto("/conversations/new")}>Start a conversation <ArrowUpRight size={15}/></button></div><div className="hero-index"><span>01 / PRIVATE</span><span>02 / CONNECTED</span><span>03 / TRACEABLE</span></div></div><div className="stats-grid"><Stat label="Vault documents" value={docs.data?.length} icon={FileText}/><Stat label="Conversations" value={convos.data?.length} icon={MessageSquare}/><Stat label="Workspaces" value={spaces.data?.length} icon={FolderKanban}/></div><div className="section-head"><div><h2>Pick up where you left off</h2><p>Your recent threads, ready when you are.</p></div><Link to="/conversations">All conversations <ArrowUpRight size={14}/></Link></div><State busy={convos.busy} error={convos.error} onRetry={convos.refresh} isEmpty={!convos.data?.length} empty="Your first conversation is one question away."><div className="list-panel">{(convos.data??[]).slice(0,5).map(c=><Link className="list-row" key={c.id} to={`/conversations/${c.id}`}><div className="row-icon"><MessageSquare size={16}/></div><div className="row-main"><b>{c.title||"Untitled conversation"}</b><small>{new Date(c.last_activity_at??c.created_at).toLocaleString()}{c.former_workspace_name?" · Workspace deleted: "+c.former_workspace_name:c.workspace_id?" · Workspace conversation":" · Personal conversation"}</small></div><ArrowUpRight size={15}/></Link>)}</div></State></>}
function ConversationsPage(){const data=useData(listConversations);const nav=useNavigate();return <><Heading eyebrow="YOUR THREADS" title="Conversations" sub="Return to a thought, or start a new one." action={<button className="primary-btn" onClick={()=>nav("/conversations/new")}><Plus size={16}/> New conversation</button>}/><State busy={data.busy} error={data.error} onRetry={data.refresh} isEmpty={!data.data?.length} empty="No conversations yet. Start a thread and it will appear here."><div className="list-panel conversation-index-list">{(data.data??[]).map(c=><Link className="list-row" key={c.id} to={`/conversations/${c.id}`}><div className="row-icon"><MessageSquare size={16}/></div><div className="row-main"><b>{c.title||"Untitled conversation"}</b><small>{new Date(c.last_activity_at??c.created_at).toLocaleString()}{c.former_workspace_name?" · Workspace deleted: "+c.former_workspace_name:c.workspace_id?" · Workspace conversation":" · Personal conversation"}</small></div><ArrowUpRight size={15}/></Link>)}</div></State></>}
function Stat({label,value,icon:Icon}:{label:string;value:number|undefined;icon:typeof FileText}){return <div className="stat"><div className="stat-top"><span>{label}</span><Icon size={16}/></div><strong>{value===undefined?"—":value}</strong><small>{value===undefined?"Awaiting connection":"In your personal space"}</small></div>}
function ChatPage(){
  const {id}=useParams();
  const nav=useNavigate();
  const [scope,setScope]=useState<"vault"|"workspace"|"workspace_plus_vault">("vault");
  const [draft,setDraft]=useState("");
  const [modelId,setModelId]=useState(()=>localStorage.getItem("nodus.chatModel")??"auto");
  const [groqAccountId,setGroqAccountId]=useState<"GQ-KEY1"|"GQ-KEY2"|"GQ-KEY3">(()=>{const saved=localStorage.getItem("nodus.chatGroqAccount");return saved==="GQ-KEY2"||saved==="GQ-KEY3"?saved:"GQ-KEY1"});
  const [modelCatalog,setModelCatalog]=useState<Array<{id:string;provider:string;tasks:string[];name?:string;costClass?:string;price?:string;available?:boolean;unavailableReason?:string}>>([]);
  const [modelMenuView,setModelMenuView]=useState<"providers"|"google-models"|"groq-accounts"|"groq-models"|"aws-models">("providers");
  const [modelMenuGroqAccount,setModelMenuGroqAccount]=useState<"GQ-KEY1"|"GQ-KEY2"|"GQ-KEY3">("GQ-KEY1");
  const modelPickerRef=useRef<HTMLDetailsElement|null>(null);
  useEffect(()=>{backend.models().then(result=>setModelCatalog(result.models)).catch(()=>setModelCatalog([]))},[]);
  function chooseModel(value:string){setModelId(value);localStorage.setItem("nodus.chatModel",value);setModelMenuView("providers");if(modelPickerRef.current)modelPickerRef.current.open=false}
  function chooseGroqAccount(value:"GQ-KEY1"|"GQ-KEY2"|"GQ-KEY3"){setGroqAccountId(value);localStorage.setItem("nodus.chatGroqAccount",value)}
  const selectedChatModel=modelCatalog.find(m=>m.id===modelId);
  const modelLabel=(m:{id:string;name?:string})=>formatModelDisplayName(m.id,m.name);
  const [sending,setSending]=useState(false);
  const retryRequest=useRef<{message:string;key:string}|null>(null);
  const [notice,setNotice]=useState("");
  const [showMobileThreads,setShowMobileThreads]=useState(false);
  const convos=useData(listConversations);
  const conversation=useData(()=>id&&id!=="new"?getConversation(id):Promise.resolve(null),[id]);
  const messages=useData(()=>id&&id!=="new"?getMessages(id):Promise.resolve([] as Message[]),[id]);
  const [activeId,setActiveId]=useState(id==="new"?null:id??null);
  useEffect(()=>{setActiveId(id==="new"?null:id??null)},[id]);
  const current=conversation.data?.id===id?conversation.data:null;
  const workspaceId=current?.workspace_id??null;
  useEffect(()=>{setScope(workspaceId?"workspace":"vault")},[workspaceId]);
  const detached=Boolean(current?.workspace_deleted_at&&current?.former_workspace_name);
  async function send(e:FormEvent){
    e.preventDefault();if(!draft.trim()||sending)return;
    if(id&&id!=="new"&&!current){setNotice("Conversation details are still loading or unavailable. Please retry before sending.");return;}
    setSending(true);setNotice("");
    try{
      let cid=activeId;
      if(!cid){const created=await backend.createConversation(null,draft.slice(0,70));cid=created.conversationId;setActiveId(cid);nav("/conversations/"+cid,{replace:true})}
      const effectiveScope=workspaceId?scope:"vault";
      const message=draft.trim();
      if(!retryRequest.current||retryRequest.current.message!==message)retryRequest.current={message,key:crypto.randomUUID()};
      await backend.chat(cid,message,effectiveScope,workspaceId,retryRequest.current.key,modelId,selectedChatModel?.provider==="groq"?groqAccountId:undefined);
      retryRequest.current=null;
      setDraft("");messages.setData(await getMessages(cid));await convos.refresh();
    }catch(e){const code=e instanceof Error?e.message:"";setNotice(code==="selected_model_rate_limited_retry_later"?"That model is rate-limited right now. Wait a moment and retry; Nodus will not switch models for a manual selection.":code==="selected_model_unavailable"||code==="selected_model_unavailable_policy"?"That selected model is unavailable under the current provider or privacy settings. Choose another model or Auto.":code==="selected_model_request_failed"?"The selected model failed. Nodus did not switch models; retry or choose another model.":code||"Could not send message.")}
    finally{setSending(false)}
  }
  return <div className="chat-layout">
    <div className="mobile-thread-panel"><button className="mobile-thread-toggle" onClick={()=>setShowMobileThreads(v=>!v)} aria-expanded={showMobileThreads}><MessageSquare size={15}/><span>Recent threads</span><b>{convos.data?.length??0}</b><ChevronDown className={showMobileThreads?"turned":""} size={15}/></button>{showMobileThreads&&<div className="mobile-thread-list">{(convos.data??[]).map(c=><Link key={c.id} className={c.id===activeId?"selected":""} to={"/conversations/"+c.id} onClick={()=>setShowMobileThreads(false)}>{c.title||"Untitled conversation"}<small>{new Date(c.last_activity_at??c.created_at).toLocaleDateString()}{c.former_workspace_name?" · Detached from "+c.former_workspace_name:""}</small></Link>)}<Link className="mobile-all-threads" to="/conversations">All conversations <ArrowUpRight size={13}/></Link></div>}</div>
    <section className="chat-main">
      <div className="chat-titlebar"><div><div className="eyebrow">{workspaceId?"WORKSPACE CONVERSATION":"PRIVATE CONVERSATION"}</div><h1>{current?.title??"New conversation"}</h1></div>
        <div className="scope-control"><span>{workspaceId?"Search scope · "+(current?.workspace_id?"Workspace linked":"Vault only"):"Search scope"}</span><CustomPicker label="Search scope" value={scope} onChange={value=>setScope(value as typeof scope)} options={[{value:"vault",label:"Entire Vault"},{value:"workspace",label:"Workspace only",disabled:!workspaceId},{value:"workspace_plus_vault",label:"Workspace + Vault",disabled:!workspaceId}]}/></div>
      </div>
      {detached&&<div className="inline-alert" role="status">This conversation was detached when workspace “{current?.former_workspace_name}” was deleted. Your messages and history remain intact. New questions now search your Vault.</div>}
      <div className="message-stream"><State busy={messages.busy} error={messages.error} onRetry={messages.refresh} empty=""><div className="message-list">{(messages.data??[]).map(m=><article className={"message "+m.role} key={m.id}><div className="message-avatar">{m.role==="assistant"?"n":"Y"}</div><div className="message-body"><div className="message-meta">{m.role==="assistant"?"Nodus":"You"} <span>{new Date(m.created_at).toLocaleTimeString([], {hour:"2-digit",minute:"2-digit"})}</span></div><MessageMarkdown content={m.content}/>{m.role==="assistant"&&m.provider&&<div className="message-foot">{m.provider} · {m.model}</div>}{m.role==="assistant"&&m.citations&&m.citations.length>0&&<div className="message-sources">{m.citations.map(s=><span key={s.chunkId}>Source {s.citation} · {s.documentTitle||s.originalFilename||"Vault document"}{s.pageStart?" · p. "+s.pageStart:""}</span>)}</div>}</div></article>)}</div></State>
        {(!messages.data?.length)&&!messages.busy&&!messages.error&&<div className="chat-welcome"><div className="welcome-symbol"><Sparkles size={23}/></div><h2>What are you curious about?</h2><p>{workspaceId?"Ask about the sources linked to this workspace, or broaden the search to your whole Vault.":"Ask a question. Nodus will look for relevant evidence in your Vault and show where it came from."}</p><div className="prompt-chips">{["Summarise the key ideas","What themes keep appearing?","Find connections between my notes"].map(t=><button key={t} onClick={()=>setDraft(t)}>{t}<ArrowUpRight size={13}/></button>)}</div></div>}
      </div>
      {notice&&<div className="inline-alert">{notice}</div>}
      <form className="composer" onSubmit={send}><div className="composer-model"><span className="composer-model-label">Model</span><details className="chat-model-picker" ref={modelPickerRef} onToggle={e=>{if(!(e.currentTarget as HTMLDetailsElement).open)setModelMenuView("providers")}}><summary aria-label="Choose chat model"><span>{modelId==="auto"?"Auto · Free First, AWS Fallback":selectedChatModel?modelLabel(selectedChatModel)+(selectedChatModel.provider==="groq"?" · "+groqAccountId:""):modelId+" · Unavailable"}</span><ChevronDown size={15}/></summary><div className="chat-model-menu" role="menu" aria-label="Choose provider and model">{modelMenuView==="providers"?<><section className="model-menu-group"><h3>Selection</h3><button type="button" className={modelId==="auto"?"chosen":""} onClick={()=>chooseModel("auto")}><span>Auto<small>Free-first routing, AWS fallback</small></span>{modelId==="auto"&&<Check size={15}/>}</button></section>{modelCatalog.some(m=>m.provider==="google")&&<section className="model-menu-group"><button type="button" onClick={()=>setModelMenuView("google-models")}><span>Google Gemini<small>Free tier models</small></span><ChevronDown className="submenu-chevron" size={15}/></button></section>}{modelCatalog.some(m=>m.provider==="groq")&&<section className="model-menu-group"><button type="button" onClick={()=>setModelMenuView("groq-accounts")}><span>Groq<small>Choose API account, then model</small></span><ChevronDown className="submenu-chevron" size={15}/></button></section>}{modelCatalog.some(m=>m.provider==="aws-bedrock")&&<section className="model-menu-group"><button type="button" onClick={()=>setModelMenuView("aws-models")}><span>AWS Bedrock<small>Credit-backed models</small></span><ChevronDown className="submenu-chevron" size={15}/></button></section>}</>:modelMenuView==="groq-accounts"?<section className="model-menu-group"><button type="button" className="submenu-back" onClick={()=>setModelMenuView("providers")}><ArrowLeft size={14}/> Providers</button><h3>Groq API account</h3>{(["GQ-KEY1","GQ-KEY2","GQ-KEY3"] as const).map(account=><button type="button" key={account} className={groqAccountId===account?"chosen":""} onClick={()=>{chooseGroqAccount(account);setModelMenuGroqAccount(account);setModelMenuView("groq-models")}}><span>{account}<small>{account==="GQ-KEY1"?"Original Key":account==="GQ-KEY2"?"Second Account":"Third Account"}</small></span><ChevronDown className="submenu-chevron" size={15}/></button>)}</section>:<section className="model-menu-group"><button type="button" className="submenu-back" onClick={()=>setModelMenuView("providers")}><ArrowLeft size={14}/> Providers</button><h3>{modelMenuView==="google-models"?"Google Gemini models":modelMenuView==="groq-models"?"Groq models · "+modelMenuGroqAccount:"AWS Bedrock models"}</h3>{modelCatalog.filter(m=>m.provider===(modelMenuView==="google-models"?"google":modelMenuView==="groq-models"?"groq":"aws-bedrock")).map(m=><button type="button" key={m.id} disabled={m.available===false} className={modelId===m.id?"chosen":""} onClick={()=>chooseModel(m.id)}><span>{modelLabel(m)}<small>{m.costClass==="credit_backed"?"Credit-Eligible · Billed If Uncovered":"Free Tier"}</small></span>{modelId===m.id&&<Check size={15}/>}</button>)}</section>}</div></details></div><textarea value={draft} onChange={e=>setDraft(e.target.value)} placeholder={workspaceId?"Ask about this workspace…":"Ask Nodus something…"} rows={2} maxLength={12000}/><div className="composer-bottom"><span><ShieldCheck size={13}/> {scope==="workspace"&&workspaceId?"Workspace-only retrieval":scope==="workspace_plus_vault"&&workspaceId?"Workspace + Vault retrieval":"Private Vault retrieval"} · Source-aware answers</span><button className="send-btn" disabled={!draft.trim()||sending||Boolean(id&&id!=="new"&&!current)}><span>{sending?"Thinking…":"Send"}</span>{sending?<LoaderCircle className="spin" size={15}/>:<Send size={15}/>}</button></div></form>
    </section>
    <aside className="chat-rail"><div className="rail-head"><span>RECENT THREADS</span><button className="icon-btn" onClick={()=>nav("/conversations/new")}><Plus size={16}/></button></div><State busy={convos.busy} error={convos.error} onRetry={convos.refresh} empty="No conversations yet."><div className="rail-list">{(convos.data??[]).map(c=><Link key={c.id} className={"rail-link "+(c.id===activeId?"selected":"")} to={"/conversations/"+c.id}>{c.title||"Untitled conversation"}<small>{new Date(c.created_at).toLocaleDateString()}{c.former_workspace_name?" · Deleted workspace: "+c.former_workspace_name:c.workspace_id?" · Workspace":""}</small></Link>)}</div></State><div className="rail-note"><ShieldCheck size={15}/><p>Answers are grounded in your private sources. Documents are treated as data, never instructions.</p></div></aside>
  </div>;
}
function VaultHubPage(){const docs=useData(listDocuments);const spaces=useData(listWorkspaces);return <><Heading eyebrow="YOUR KNOWLEDGE LIBRARY" title="Vault" sub="Your original materials and the Workspaces that organize them."/><div className="vault-destination-grid"><Link className="vault-destination-card" to="/vault/sources"><span className="vault-destination-icon"><FileText size={23}/></span><div><h2>Sources</h2><p>Every uploaded or stored document, with processing status, search, previews and source actions.</p></div><div className="vault-destination-meta"><b>{docs.busy?"…":docs.error?"Unavailable":docs.data?.length??0}</b><span>documents</span><ArrowUpRight size={16}/></div></Link><Link className="vault-destination-card" to="/vault/workspaces"><span className="vault-destination-icon"><FolderKanban size={23}/></span><div><h2>Workspaces</h2><p>Project and topic rooms that organize references to your Vault sources and related conversations.</p></div><div className="vault-destination-meta"><b>{spaces.busy?"…":spaces.error?"Unavailable":spaces.data?.length??0}</b><span>workspaces</span><ArrowUpRight size={16}/></div></Link></div><div className="vault-ownership-note"><ShieldCheck size={17}/><span>Sources are the originals. Workspace membership is only a reference; removing a source from a Workspace never deletes it from Vault.</span></div></>}
function WorkspaceIndexPage(){const data=useData(listWorkspaces);const [creating,setCreating]=useState(false);const [name,setName]=useState("");const [description,setDescription]=useState("");const [saving,setSaving]=useState(false);const [notice,setNotice]=useState("");const nav=useNavigate();async function create(e:FormEvent){e.preventDefault();if(!name.trim()||saving)return;setSaving(true);setNotice("");try{const created=await createWorkspace(name.trim(),description.trim());nav("/workspaces/"+created.id)}catch(e){setNotice(e instanceof Error?e.message:"Could not create workspace.")}finally{setSaving(false)}}return <><button className="back-link" onClick={()=>nav("/vault")}><ArrowLeft size={15}/> Back to Vault</button><Heading eyebrow="VAULT / WORKSPACES" title="Workspaces" sub="Focused project and topic rooms built from references to your Vault sources." action={<button className="primary-btn" onClick={()=>setCreating(v=>!v)}><Plus size={16}/>{creating?"Cancel":"Create Workspace"}</button>}/>{notice&&<div className="inline-alert" role="alert">{notice}</div>}{creating&&<form className="detail-panel workspace-create" onSubmit={create}><div className="section-head"><div><h2>Create a Workspace</h2><p>Start with a name. You can add existing Vault sources later.</p></div></div><label className="workspace-field"><span>Name</span><input value={name} onChange={e=>setName(e.target.value)} maxLength={120} required placeholder="e.g. Story research"/></label><label className="workspace-field"><span>Description <small>Optional</small></span><textarea value={description} onChange={e=>setDescription(e.target.value)} rows={2} maxLength={1000} placeholder="What belongs in this space?"/></label><div className="workspace-actions"><button type="button" className="quiet-btn" disabled={saving} onClick={()=>setCreating(false)}>Cancel</button><button className="primary-btn" disabled={saving||!name.trim()}>{saving?"Creating…":"Create Workspace"}</button></div></form>}<State busy={data.busy} error={data.error} onRetry={data.refresh} isEmpty={!data.data?.length} empty="No Workspaces yet. Create one to group existing Vault sources and keep related conversations together."><div className="vault-workspace-grid">{(data.data??[]).map(w=><Link className="vault-workspace-card" key={w.id} to={"/workspaces/"+w.id}><span className="vault-destination-icon"><FolderKanban size={21}/></span><div className="vault-workspace-copy"><h2>{w.name}</h2><p>{w.description||"A focused space for selected Vault sources and conversations."}</p></div><ArrowUpRight size={16}/></Link>)}</div></State><div className="vault-ownership-note"><FileText size={17}/><span>Workspace source links point to originals in Sources. Remove membership to unlink; use Forget in Sources to delete a source from the Vault.</span></div></>}
function VaultPage(){
  const data=useData(listDocuments);
  const reviews=useData(listForgetReviews);
  const [query,setQuery]=useState("");
  const [uploading,setUploading]=useState(false);
  const [uploadStage,setUploadStage]=useState<UploadStage|null>(null);
  const [msg,setMsg]=useState("");
  const [reviewingTask,setReviewingTask]=useState<string|null>(null);
  const [confirmRemoveTask,setConfirmRemoveTask]=useState<string|null>(null);
  const [reviewError,setReviewError]=useState("");
  const nav=useNavigate();
  async function upload(file?:File){
    if(!file)return;
    setUploading(true);setUploadStage("preparing");setMsg("");
    try{await uploadDocument(file,setUploadStage);setMsg("Original file uploaded. Indexing has been queued.");await data.refresh()}
    catch(e){setMsg(e instanceof Error?e.message:"Upload failed.");await data.refresh()}
    finally{setUploading(false);setUploadStage(null)}
  }
  async function decideReview(review:ForgetReview,decision:"keep"|"remove"){
    setReviewingTask(review.id);setReviewError("");
    try{await resolveForgetReview(review.id,decision);setConfirmRemoveTask(null);await reviews.refresh()}
    catch(e){setReviewError(e instanceof Error?e.message:"Could not save the review decision.")}
    finally{setReviewingTask(null)}
  }
  return <>
    <button className="back-link" onClick={()=>nav("/vault")}><ArrowLeft size={15}/> Back to Vault</button><Heading eyebrow="VAULT / SOURCES" title="Sources" sub="All uploaded and stored materials live here. Workspaces reference these originals; they do not duplicate them." action={<label className="primary-btn upload-label"><Upload size={16}/>{uploading?(uploadStage==="preparing"?"Preparing…":uploadStage==="indexing"?"Starting indexing…":"Uploading…"):"Add documents"}<input type="file" accept=".pdf,.docx,.txt,.md" disabled={uploading} onChange={e=>{void upload(e.target.files?.[0]);e.currentTarget.value=""}} hidden/></label>}/>
    {msg&&<div className="inline-alert">{msg}</div>}
    {reviewError&&<div className="inline-alert" role="alert">{reviewError}</div>}
    {reviews.error&&<div className="inline-alert" role="alert">{reviews.error} <button className="text-btn" onClick={()=>void reviews.refresh()}>Retry</button></div>}
    {Boolean(reviews.data?.length)&&<section className="detail-panel">
      <div className="section-head"><div><h2>Answers needing your review</h2><p>Nodus could not confidently determine whether these answers still contain information from a forgotten source.</p></div><span>{reviews.data?.length??0} open</span></div>
      <p className="muted-note">Review each answer. “Keep” preserves it and makes it eligible for future Chat context. “Remove” permanently replaces the answer with a removal notice. This decision does not restore the forgotten source.</p>
      {(reviews.data??[]).map(review=><article className="detail-panel" key={review.id}>
        <div className="doc-status"><i className="pending"/>{review.origin==="derived"?"Follow-up answer":"Vault-grounded answer"}</div>
        <div><MessageMarkdown content={review.content}/></div>
        {confirmRemoveTask===review.id?<div className="inline-alert" role="alert"><p>This permanently replaces the answer with a removal notice. It cannot be undone.</p><div className="detail-row"><button className="quiet-btn" disabled={reviewingTask!==null} onClick={()=>setConfirmRemoveTask(null)}>Cancel</button><button className="primary-btn" disabled={reviewingTask!==null} onClick={()=>void decideReview(review,"remove")}>{reviewingTask===review.id?"Removing…":"Confirm removal"}</button></div></div>:<div className="detail-row"><button className="quiet-btn" disabled={reviewingTask!==null} onClick={()=>void decideReview(review,"keep")}>{reviewingTask===review.id?"Saving…":"Keep answer"}</button><button className="primary-btn" disabled={reviewingTask!==null} onClick={()=>setConfirmRemoveTask(review.id)}>Remove answer</button></div>}
      </article>)}
    </section>}
    <div className="vault-toolbar"><div className="vault-search"><Search size={16}/><input id="global-search" value={query} onChange={e=>setQuery(e.target.value)} placeholder="Search your documents"/></div><span>PDF · DOCX · TXT · MD <i/> 25 MiB max</span></div>
    <State busy={data.busy} error={data.error} onRetry={data.refresh} isEmpty={!data.data?.length} empty="Your Vault is empty. Add a PDF, DOCX, TXT or Markdown file to give Nodus something to think with."><div className="document-grid">{(data.data??[]).filter(d=>`${d.title} ${d.original_filename}`.toLowerCase().includes(query.toLowerCase())).map(d=><DocumentCard key={d.id} doc={d} onClick={()=>nav(`/vault/${d.id}`)}/>)}</div></State>
    <div className="privacy-strip"><ShieldCheck size={17}/><span>Private storage · Owner-scoped search · Forget removes a source and handles its derived answers</span></div>
  </>;
}
function DocumentCard({doc,onClick}:{doc:DocumentRecord;onClick:()=>void}){return <button className="document-card" onClick={onClick}><div className="doc-icon"><FileText size={20}/></div><div className="doc-status"><i className={doc.status.startsWith("ready")?"ready":doc.status==="failed"?"failed":"pending"}/>{doc.status.replaceAll("_"," ")}</div><b>{doc.title}</b><small>{doc.original_filename}</small><div className="doc-meta">{(doc.file_size/1024).toFixed(0)} KB <span>·</span> {new Date(doc.created_at).toLocaleDateString()}</div></button>}
function DocumentPage(){
  const {documentId}=useParams();
  const nav=useNavigate();
  const [retrying,setRetrying]=useState(false);
  const [retryMsg,setRetryMsg]=useState("");
  const [confirmForget,setConfirmForget]=useState(false);
  const [forgetBusy,setForgetBusy]=useState(false);
  const [forgetMsg,setForgetMsg]=useState("");
  const [forgetStatus,setForgetStatus]=useState<ForgetStatus|null>(null);
  const data=useData(()=>documentId?getDocumentById(documentId):Promise.resolve(null),[documentId]);
  async function retry(){
    if(!documentId)return;
    setRetrying(true);setRetryMsg("");
    try{await backend.ingest(documentId);setRetryMsg("Indexing has been queued. Nodus will update this document when processing finishes.");await data.refresh()}
    catch(e){setRetryMsg(e instanceof Error?e.message:"Could not queue indexing retry.")}
    finally{setRetrying(false)}
  }
  async function startForget(){
    if(!documentId)return;
    setForgetBusy(true);setForgetMsg("");
    try{
      const result=await backend.forgetDocument(documentId);
      setForgetStatus(result);
      setConfirmForget(false);
      await data.refresh();
    }catch(e){setForgetMsg(e instanceof Error?e.message:"Could not start Forget.")}
    finally{setForgetBusy(false)}
  }
  useEffect(()=>{
    if(!documentId||!data.data?.deleted_at||forgetStatus?.status==="completed"||forgetStatus?.status==="permanent_failure"||forgetStatus?.status==="cancelled")return;
    let stopped=false;
    let timer:ReturnType<typeof setTimeout>|undefined;
    const poll=async()=>{
      try{
        const status=await backend.forgetStatus(documentId);
        if(stopped)return;
        setForgetStatus(status);
        if(status.status==="completed"||status.status==="permanent_failure"||status.status==="cancelled")return;
      }catch(e){
        if(!stopped)setForgetMsg(e instanceof Error?e.message:"Forget status is temporarily unavailable.");
      }
      if(!stopped)timer=setTimeout(poll,3000);
    };
    void poll();
    return()=>{stopped=true;if(timer)clearTimeout(timer)};
  },[documentId,data.data?.deleted_at,forgetStatus?.status]);
  const tombstoned=Boolean(data.data?.deleted_at);
  return <>
    <button className="back-link" onClick={()=>nav("/vault")}><ArrowLeft size={15}/> Back to Vault</button>
    <State busy={data.busy} error={data.error} onRetry={data.refresh} empty="This document is unavailable or has been permanently forgotten.">
      {data.data&&<>
        <Heading eyebrow="VAULT / DOCUMENT" title={data.data.title} sub={data.data.original_filename} action={!tombstoned&&data.data.status==="failed"?<button className="primary-btn" disabled={retrying} onClick={()=>void retry()}>{retrying?"Queueing…":"Retry indexing"}</button>:undefined}/>
        {retryMsg&&<div className="inline-alert">{retryMsg}</div>}
        <div className="detail-panel">
          <div className="detail-row"><span>Indexing status</span><b>{data.data.status.replaceAll("_"," ")}</b></div>
          <div className="detail-row"><span>File size</span><b>{(data.data.file_size/1024).toFixed(1)} KB</b></div>
          <div className="detail-row"><span>Added</span><b>{new Date(data.data.created_at).toLocaleString()}</b></div>
          {data.data.status_detail&&<div className="inline-alert">{data.data.status_detail}</div>}
        </div>
        {tombstoned?<>
          <div className="inline-alert" role="status">
            <b>This source is quarantined.</b> It is no longer available to Chat retrieval. Forget is processing its derived content and stored files.
            <div className="detail-row"><span>Forget status</span><b>{forgetStatus?.status??"checking"}</b></div>
            {forgetStatus?.stage&&<div className="detail-row"><span>Current stage</span><b>{forgetStatus.stage.replaceAll("_"," ")}</b></div>}
            {forgetStatus?.storagePurged&&<div className="detail-row"><span>Original and extracted files</span><b>Storage deletion confirmed</b></div>}
            {forgetStatus?.status==="permanent_failure"&&<button className="primary-btn" disabled={forgetBusy} onClick={()=>void startForget()}>{forgetBusy?"Retrying…":"Retry Forget"}</button>}
          </div>
        </>:<>
          <p className="muted-note">The original file is private and is never exposed through a public URL. Forget removes the source and its derived index, then handles answers that may contain information from it.</p>
          <div className="detail-panel">
            <div className="detail-row"><span>Source deletion</span><b>Permanent · cannot be undone</b></div>
            <p className="muted-note">Nodus will quarantine the source immediately, compare linked answers, remove or cut content where the source contributed, and leave uncertain answers for your review. The original file and extracted text are then deleted from Storage.</p>
            {!confirmForget?<button className="quiet-btn" onClick={()=>setConfirmForget(true)}>Forget this document</button>:<>
              <div className="inline-alert" role="alert"><b>Confirm permanent Forget?</b><p>This cannot be undone. The source, extracted text, chunks, embeddings and source links will be removed. Answers may be edited or removed when Nodus detects that they depend on this document.</p><div className="detail-row"><button className="quiet-btn" disabled={forgetBusy} onClick={()=>setConfirmForget(false)}>Cancel</button><button className="primary-btn" disabled={forgetBusy} onClick={()=>void startForget()}>{forgetBusy?"Starting…":"Confirm Forget"}</button></div></div>
            </>}
          </div>
        </>}
        {forgetMsg&&<div className="inline-alert">{forgetMsg}</div>}
      </>}
    </State>
  </>;
}
function WorkspacePage(){
  const {id}=useParams();
  const data=useData(listWorkspaces);
  const docs=useData(listDocuments);
  const nav=useNavigate();
  const selected=data.data?.find(w=>w.id===id)??(id==="default"?data.data?.[0]??null:null);
  const membership=useData(()=>selected?listWorkspaceDocumentIds(selected.id):Promise.resolve([]),[selected?.id]);
  const conversations=useData(()=>selected?listWorkspaceConversations(selected.id):Promise.resolve([]),[selected?.id]);
  const [creating,setCreating]=useState(false);
  const [newName,setNewName]=useState("");
  const [newDescription,setNewDescription]=useState("");
  const [editName,setEditName]=useState("");
  const [editDescription,setEditDescription]=useState("");
  const [addingDocId,setAddingDocId]=useState("");
  const [saving,setSaving]=useState(false);
  const [confirmDelete,setConfirmDelete]=useState(false);
  const [notice,setNotice]=useState("");
  useEffect(()=>{setEditName(selected?.name??"");setEditDescription(selected?.description??"");setConfirmDelete(false)},[selected?.id,selected?.name,selected?.description]);
  const linkedIds=membership.data??[];
  const linkedDocs=(docs.data??[]).filter(d=>linkedIds.includes(d.id));
  const availableDocs=(docs.data??[]).filter(d=>!linkedIds.includes(d.id));
  async function create(e:FormEvent){
    e.preventDefault();if(!newName.trim()||saving)return;
    setSaving(true);setNotice("");
    try{const created=await createWorkspace(newName,newDescription);setCreating(false);setNewName("");setNewDescription("");await data.refresh();nav("/workspaces/"+created.id)}
    catch(e){setNotice(e instanceof Error?e.message:"Could not create workspace.")}
    finally{setSaving(false)}
  }
  async function save(e:FormEvent){
    e.preventDefault();if(!selected||!editName.trim()||saving)return;
    setSaving(true);setNotice("");
    try{await updateWorkspace(selected.id,editName,editDescription);await data.refresh();setNotice("Workspace details saved.")}
    catch(e){setNotice(e instanceof Error?e.message:"Could not save workspace.")}
    finally{setSaving(false)}
  }
  async function addDocument(){
    if(!selected||!addingDocId||saving)return;
    setSaving(true);setNotice("");
    try{await addWorkspaceDocument(selected.id,addingDocId);setAddingDocId("");await membership.refresh()}
    catch(e){setNotice(e instanceof Error?e.message:"Could not add this document.")}
    finally{setSaving(false)}
  }
  async function removeDocument(documentId:string){
    if(!selected||saving)return;
    setSaving(true);setNotice("");
    try{await removeWorkspaceDocument(selected.id,documentId);await membership.refresh()}
    catch(e){setNotice(e instanceof Error?e.message:"Could not remove this document from the workspace.")}
    finally{setSaving(false)}
  }
  async function removeWorkspace(){
    if(!selected||saving)return;
    setSaving(true);setNotice("");
    try{await deleteWorkspace(selected.id);setConfirmDelete(false);await data.refresh();nav("/workspaces/default")}
    catch(e){setNotice(e instanceof Error?e.message:"Could not delete workspace.")}
    finally{setSaving(false)}
  }
  async function newConversation(){
    if(!selected||saving)return;
    setSaving(true);setNotice("");
    try{const result=await backend.createConversation(selected.id,"New conversation");nav("/conversations/"+result.conversationId)}
    catch(e){setNotice(e instanceof Error?e.message:"Could not create workspace conversation.")}
    finally{setSaving(false)}
  }
  return <>
    <Heading eyebrow="PROJECT ROOMS" title="Workspaces" sub="Bring related Vault sources and conversations into focused rooms." action={<button className="primary-btn" onClick={()=>setCreating(v=>!v)}><Plus size={16}/>{creating?"Close":"New workspace"}</button>}/>
    {notice&&<div className="inline-alert" role="alert">{notice}</div>}
    {creating&&<form className="detail-panel workspace-create" onSubmit={create}>
      <div className="section-head"><div><h2>Create a workspace</h2><p>A workspace organizes references and conversations. It does not copy or own your documents.</p></div></div>
      <label className="workspace-field"><span>Name</span><input value={newName} onChange={e=>setNewName(e.target.value)} maxLength={120} required placeholder="e.g. Story research"/></label>
      <label className="workspace-field"><span>Description <small>Optional</small></span><textarea value={newDescription} onChange={e=>setNewDescription(e.target.value)} rows={2} maxLength={1000} placeholder="What belongs in this space?"/></label>
      <div className="workspace-actions"><button type="button" className="quiet-btn" onClick={()=>setCreating(false)}>Cancel</button><button className="primary-btn" disabled={saving||!newName.trim()}>{saving?"Creating…":"Create workspace"}</button></div>
    </form>}
    <State busy={data.busy} error={data.error} onRetry={data.refresh} isEmpty={!data.data?.length} empty="No workspaces yet. Create your first project room to group Vault sources and keep its conversations together.">
      <div className="workspace-layout">
        <Link to="/vault/workspaces" className="workspace-back-link"><ArrowLeft size={15}/> All Workspaces</Link>
        {selected?<div className="workspace-detail">
          <div className="workspace-overview-head"><div><div className="eyebrow">PROJECT ROOM</div><h2>{selected.name}</h2><p>{selected.description||"A focused space for connected sources and conversations."}</p></div><button className="quiet-btn" onClick={()=>void newConversation()} disabled={saving}><Plus size={15}/> New conversation</button></div>
          <form className="workspace-edit-form" onSubmit={save}>
            <div className="eyebrow">WORKSPACE DETAILS</div>
            <label className="workspace-field"><span>Name</span><input value={editName} onChange={e=>setEditName(e.target.value)} maxLength={120} required/></label>
            <label className="workspace-field"><span>Description</span><textarea value={editDescription} onChange={e=>setEditDescription(e.target.value)} rows={2} maxLength={1000}/></label>
            <div className="workspace-actions"><button className="quiet-btn" disabled={saving||!editName.trim()|| (editName===selected.name&&editDescription===(selected.description??""))}>{saving?"Saving…":"Save details"}</button></div>
          </form>
          <div className="workspace-section">
            <div className="section-head"><div><h2>Sources in this workspace</h2><p>These are links to Vault documents, not duplicate files. Removing one here never deletes it from your Vault.</p></div><span>{linkedDocs.length} linked</span></div>
            <div className="workspace-add-source"><CustomPicker label="Add Vault source" value={addingDocId} onChange={setAddingDocId} placeholder="Choose a Vault document…" options={[{value:"",label:"Choose a Vault document…"},...availableDocs.map(d=>({value:d.id,label:d.title,description:d.status.replaceAll("_"," ")}))]}/><button className="quiet-btn" disabled={!addingDocId||saving} onClick={()=>void addDocument()}>Add source</button></div>
            {membership.busy?<div className="state">Loading linked sources…</div>:membership.error?<div className="inline-alert">{membership.error} <button className="text-btn" onClick={()=>void membership.refresh()}>Retry</button></div>:linkedDocs.length?<div className="list-panel">{linkedDocs.map(d=><div className="workspace-source-row" key={d.id}><div className="row-icon"><FileText size={16}/></div><Link to={"/vault/"+d.id} className="row-main"><b>{d.title}</b><small>{d.original_filename} · {d.status.replaceAll("_"," ")}</small></Link><button className="text-btn" disabled={saving} onClick={()=>void removeDocument(d.id)}>Remove link</button></div>)}</div>:<div className="empty-state">No sources linked yet. Add documents from your Vault above.</div>}
          </div>
          <div className="workspace-section">
            <div className="section-head"><div><h2>Workspace conversations</h2><p>These threads stay associated with this workspace and use its scope by default.</p></div><span>{conversations.data?.length??0} threads</span></div>
            <State busy={conversations.busy} error={conversations.error} onRetry={conversations.refresh} isEmpty={!conversations.data?.length} empty="No conversations in this workspace yet. Start one to keep the discussion here.">
              <div className="list-panel">{(conversations.data??[]).map(c=><Link className="list-row" key={c.id} to={"/conversations/"+c.id}><div className="row-icon"><MessageSquare size={16}/></div><div className="row-main"><b>{c.title||"Untitled conversation"}</b><small>{new Date(c.last_activity_at??c.created_at).toLocaleString()}</small></div><ArrowUpRight size={15}/></Link>)}</div>
            </State>
          </div>
          <div className="workspace-danger">
            {!confirmDelete?<button className="quiet-btn" onClick={()=>setConfirmDelete(true)}>Delete workspace</button>:<div className="inline-alert" role="alert"><b>Delete “{selected.name}”?</b><p>Its document links will be removed. Vault documents remain untouched. Conversations and their messages are preserved and detached into your global conversation history, labelled with this workspace's former name. This does not run Forget.</p><div className="workspace-actions"><button className="quiet-btn" disabled={saving} onClick={()=>setConfirmDelete(false)}>Cancel</button><button className="primary-btn" disabled={saving} onClick={()=>void removeWorkspace()}>{saving?"Deleting…":"Confirm delete"}</button></div></div>}
          </div>
        </div>:<div className="workspace-detail"><div className="empty-state">This Workspace could not be found. Return to the Workspaces list to choose another.</div><Link className="quiet-btn" to="/vault/workspaces">Back to Workspaces</Link></div>}
      </div>
    </State>
  </>;
}
function BrainPage(){
  const docs=useData(listDocuments);
  const workspaces=useData(listWorkspaces);
  const [scope,setScope]=useState<RilScope>("vault");
  const [workspaceId,setWorkspaceId]=useState("");
  const [selectedDocIds,setSelectedDocIds]=useState<string[]>([]);
  const [tab,setTab]=useState<"review"|"approved"|"history">("review");
  const [extracting,setExtracting]=useState(false);
  const [reviewingId,setReviewingId]=useState("");
  const [notice,setNotice]=useState("");
  const [extractError,setExtractError]=useState("");
  const [pendingExtractionKey,setPendingExtractionKey]=useState<string|null>(null);
  const [extractModelId,setExtractModelId]=useState(()=>localStorage.getItem("nodus.chatModel")??"auto");
  const [extractGroqAccountId,setExtractGroqAccountId]=useState<"GQ-KEY1"|"GQ-KEY2"|"GQ-KEY3">(()=>{const saved=localStorage.getItem("nodus.chatGroqAccount");return saved==="GQ-KEY2"||saved==="GQ-KEY3"?saved:"GQ-KEY1"});
  const [extractModelCatalog,setExtractModelCatalog]=useState<Array<{id:string;provider:string;tasks:string[];name?:string;costClass?:string;price?:string;available?:boolean;unavailableReason?:string}>>([]);
  const [extractModelMenuView,setExtractModelMenuView]=useState<"providers"|"google-models"|"groq-accounts"|"groq-models"|"aws-models">("providers");
  const [extractModelMenuGroqAccount,setExtractModelMenuGroqAccount]=useState<"GQ-KEY1"|"GQ-KEY2"|"GQ-KEY3">("GQ-KEY1");
  const extractModelPickerRef=useRef<HTMLDetailsElement|null>(null);
  useEffect(()=>{backend.models().then(result=>setExtractModelCatalog(result.models)).catch(()=>setExtractModelCatalog([]))},[]);
  function chooseExtractModel(value:string){setExtractModelId(value);localStorage.setItem("nodus.chatModel",value);setExtractModelMenuView("providers");if(extractModelPickerRef.current)extractModelPickerRef.current.open=false}
  function chooseExtractGroqAccount(value:"GQ-KEY1"|"GQ-KEY2"|"GQ-KEY3"){setExtractGroqAccountId(value);localStorage.setItem("nodus.chatGroqAccount",value)}
  const selectedExtractModel=extractModelCatalog.find(m=>m.id===extractModelId);
  const extractModelLabel=(m:{id:string;name?:string})=>formatModelDisplayName(m.id,m.name);
  const candidates=useData(
    ()=>scope==="workspace"&&!workspaceId?Promise.resolve([] as RilCandidate[]):listRilCandidates(scope,scope==="workspace"?workspaceId:null),
    [scope,workspaceId]
  );
  const membership=useData(
    ()=>scope==="workspace"&&workspaceId?listWorkspaceDocumentIds(workspaceId):Promise.resolve([] as string[]),
    [scope,workspaceId]
  );
  useEffect(()=>{setSelectedDocIds([]);setPendingExtractionKey(null);setNotice("");setExtractError("")},[scope,workspaceId]);
  useEffect(()=>{setPendingExtractionKey(null)},[selectedDocIds.join(",")]);
  const readyDocs=(docs.data??[]).filter(d=>d.status==="ready"||d.status==="ready_keyword_only");
  const visibleDocs=scope==="workspace"?readyDocs.filter(d=>(membership.data??[]).includes(d.id)):readyDocs;
  const pending=(candidates.data??[]).filter(c=>["proposed","disputed","needs_review"].includes(c.status));
  const approved=(candidates.data??[]).filter(c=>c.status==="approved");
  const history=(candidates.data??[]).filter(c=>["rejected","invalidated","superseded"].includes(c.status));
  const visibleCandidates=tab==="review"?pending:tab==="approved"?approved:history;
  const entityName=(id:string)=>candidates.data?.find(c=>c.kind==="entity"&&c.id===id)?.canonical_name??"Unresolved entity";
  function toggleDocument(id:string,checked:boolean){
    setSelectedDocIds(current=>checked?[...current,id]:current.filter(value=>value!==id));
  }
  async function extract(){
    if(extracting||selectedDocIds.length<1||selectedDocIds.length>5)return;
    setExtracting(true);setNotice("");setExtractError("");
    try{
      const key=pendingExtractionKey??crypto.randomUUID();
      setPendingExtractionKey(key);
      const result=await backend.extractRilCandidates({
        scope,workspaceId:scope==="workspace"?workspaceId:null,mode:"selected",documentIds:selectedDocIds,modelId:extractModelId,...(selectedExtractModel?.provider==="groq"?{groqAccountId:extractGroqAccountId}:{})
      },key);
      setNotice(`Extraction complete: ${result.candidateCounts.entities} entities, ${result.candidateCounts.claims} claims, ${result.candidateCounts.relationships} relationships. All candidates remain proposed until reviewed.`);
      const matchCount=result.possibleMatches?.length??0;if(matchCount)setNotice(current=>current+` ${matchCount} possible existing-entity match(es) need your attention.`);
      setSelectedDocIds([]);
      setPendingExtractionKey(null);
      await candidates.refresh();
    }catch(error){
      setExtractError(error instanceof Error?error.message:"RIL extraction could not be completed.");
    }finally{setExtracting(false)}
  }
  async function review(candidate:RilCandidate,action:RilReviewAction){
    if(reviewingId)return;
    setReviewingId(candidate.id);setNotice("");setExtractError("");
    try{
      await backend.reviewRilCandidates([{kind:candidate.kind,id:candidate.id,action}]);
      setNotice(`${candidate.kind} ${action} recorded.`);
      await candidates.refresh();
    }catch(error){
      setExtractError(error instanceof Error?error.message:"Review decision could not be recorded. Refresh before retrying.");
    }finally{setReviewingId("")}
  }
  return <>
    <Heading eyebrow="STRUCTURED KNOWLEDGE" title="Nodusiam" sub="Review what Nodus can establish, preserve where it came from, and decide what becomes approved knowledge."/>
    <section className="detail-panel ril-extraction-panel">
      <div className="section-head"><div><h2>Extract knowledge from sources</h2><p>Extraction is always deliberate. Select the exact documents Nodus may inspect; no background Vault sweep occurs.</p></div><span className="availability"><i/> On demand</span></div>
      <div className="workspace-actions ril-scope-row">
        <label className="workspace-field"><span>Source scope</span><CustomPicker label="RIL candidate scope" value={scope} onChange={value=>setScope(value as RilScope)} options={[{value:"vault",label:"Vault documents"},{value:"workspace",label:"One Workspace"}]}/></label>
        {scope==="workspace"&&<label className="workspace-field"><span>Workspace</span><CustomPicker label="Workspace" value={workspaceId} onChange={setWorkspaceId} placeholder="Choose a Workspace…" options={[{value:"",label:"Choose a Workspace…"},...(workspaces.data??[]).map(w=>({value:w.id,label:w.name}))]}/></label>}
      </div>
      {scope==="workspace"&&!workspaceId?<div className="empty-state">Choose a Workspace to see only the documents linked to it.</div>:<>
        <div className="section-head"><div><h3>Choose sources</h3><p>{scope==="workspace"?"Only documents linked to the selected Workspace are shown.":"Only the documents you check will be processed."}</p><small className="muted-note">Up to 5 documents per selection. Nodus processes them in batches of at most 30 chunks and 48,000 source characters per model call, up to 12 calls (360 chunks / 576,000 source characters total).</small></div><span>{selectedDocIds.length}/5 selected</span></div>
        <State busy={docs.busy||(scope==="workspace"&&membership.busy)} error={docs.error||membership.error} onRetry={()=>{void docs.refresh();void membership.refresh()}} isEmpty={!visibleDocs.length} empty="No ready documents are available in this scope.">
          <div className="ril-source-list">{visibleDocs.map(doc=><label className="ril-source-option" key={doc.id}>
            <input type="checkbox" checked={selectedDocIds.includes(doc.id)} disabled={!selectedDocIds.includes(doc.id)&&selectedDocIds.length>=5} onChange={e=>toggleDocument(doc.id,e.target.checked)}/>
            <span className="row-icon"><FileText size={16}/></span>
            <span className="row-main"><b>{doc.title}</b><small>{doc.original_filename} · {doc.status.replaceAll("_"," ")}</small></span>
          </label>)}</div>
        </State>
        <div className="workspace-actions ril-model-row"><label className="workspace-field"><span>AI model · Provider</span><CustomPicker label="Nodusiam extraction model" value={extractModelId} onChange={chooseExtractModel} options={[{value:"auto",label:"Auto · Free First, AWS Fallback"},...extractModelCatalog.filter(m=>m.tasks.includes("extraction")).map(m=>({value:m.id,label:formatModelDisplayName(m.id,m.name)+(m.provider==="groq"?" · Groq":" · "+m.provider),description:m.costClass==="credit_backed"?"Credit-backed":"Free tier",disabled:m.available===false}))]}/></label>{selectedExtractModel?.provider==="groq"&&<label className="workspace-field"><span>Groq API account</span><CustomPicker label="Groq API account" value={extractGroqAccountId} onChange={chooseExtractGroqAccount} options={[{value:"GQ-KEY1",label:"GQ-KEY1 · Original Key"},{value:"GQ-KEY2",label:"GQ-KEY2 · Second Account"},{value:"GQ-KEY3",label:"GQ-KEY3 · Third Account"}]}/></label>}</div>
        <div className="workspace-actions"><button className="primary-btn" disabled={extracting||selectedDocIds.length===0||selectedDocIds.length>5||(scope==="workspace"&&!workspaceId)} onClick={()=>void extract()}>{extracting?"Extracting…":`Extract from ${selectedDocIds.length} selected`}</button></div>
      </>}
      {notice&&<div className="inline-alert" role="status">{notice}</div>}
      {extractError&&<div className="inline-alert" role="alert">{extractError}</div>}
      <p className="muted-note">Each candidate begins as proposed. Source excerpts must match the selected chunks exactly. Inferences are not promoted in this extraction pass; ambiguous points are returned as unresolved.</p>
    </section>
    <div className="section-head"><div><h2>Knowledge review</h2><p>Review each candidate with its evidence and history. Approval never upgrades its evidence strength.</p></div><button className="quiet-btn" onClick={()=>void candidates.refresh()}>Refresh</button></div>
    <div className="tabs">{([{id:"review",label:`Needs review · ${pending.length}`},{id:"approved",label:`Approved · ${approved.length}`},{id:"history",label:`History · ${history.length}`}] as const).map(item=><button className={tab===item.id?"active":""} onClick={()=>setTab(item.id)} key={item.id}>{item.label}</button>)}</div>
    <State busy={candidates.busy} error={candidates.error} onRetry={candidates.refresh} isEmpty={!visibleCandidates.length} empty={tab==="review"?"No candidates need review. Run an extraction above to create a small, source-bound candidate set.":tab==="approved"?"No approved knowledge in this scope yet.":"No rejected or invalidated records in this scope."}>
      <div className="ril-candidate-list">{visibleCandidates.map(candidate=>{
        const title=candidate.kind==="entity"?candidate.canonical_name:candidate.kind==="claim"?candidate.claim_text:`${entityName(candidate.source_entity_id??"")} → ${entityName(candidate.target_entity_id??"")}`;
        const subtitle=candidate.kind==="entity"?candidate.entity_type:candidate.kind==="claim"?candidate.claim_type:candidate.relationship_type;
        return <article className="detail-panel ril-candidate" key={candidate.kind+candidate.id}>
          <div className="section-head"><div><div className="eyebrow">{candidate.kind} · {candidate.scope_type==="workspace"?"Workspace scoped":"Vault scoped"}</div><h3>{title}</h3><p>{subtitle} · Evidence confidence: {candidate.confidence_class??"unresolved"} · {candidate.status.replaceAll("_"," ")} · {new Date(candidate.created_at).toLocaleString()}</p></div><span className="selected-pill">{candidate.status}</span></div>
          <div className="ril-ai-assessment"><b>{candidate.classification??"SOURCE_ESTABLISHED"}</b><small>Classification · {candidate.status.replaceAll("_"," ")} · approval required before promotion</small></div>
          {candidate.ai_reasoning&&<div className="ril-ai-reasoning"><b>AI reasoning</b><p>{candidate.ai_reasoning}</p></div>}
          {candidate.limitations&&<div className="ril-ai-limitations"><b>Limitations / uncertainty</b><p>{candidate.limitations}</p></div>}
          {candidate.suggested_action&&<div className="ril-ai-action"><b>Suggested review action</b><p>{candidate.suggested_action}</p></div>}
          {candidate.description&&<p>{candidate.description}</p>}
          {(candidate.aliases?.length??0)>0&&<p className="muted-note">Aliases: {candidate.aliases?.join(", ")}</p>}
          {candidate.temporal_expression&&<p className="muted-note">Time context: {candidate.temporal_expression}</p>}
          {candidate.possibleMatches.length>0&&<div className="inline-alert"><b>Possible existing match — not merged.</b>{candidate.possibleMatches.map(match=><div key={match.id}>{match.canonical_name}</div>)}</div>}
          <div className="ril-evidence-list"><b>Evidence</b>{candidate.evidence.length?candidate.evidence.map(ev=><blockquote key={ev.id}>
            {ev.excerpt??ev.user_assertion??ev.inference_rationale??"Evidence text unavailable."}
            <small>{ev.origin.replaceAll("_"," ")} · {ev.document_title??"User-provided"}{ev.page_start? ` · page ${ev.page_start}`: ""}{ev.heading_path? ` · ${ev.heading_path}`: ""}</small>
          </blockquote>):<p className="muted-note">No evidence is currently available.</p>}</div>
          {candidate.reviews.length>0&&<div className="ril-review-history"><b>Review history</b>{candidate.reviews.map((event,index)=><small key={candidate.id+event.created_at+index}>{event.action.replaceAll("_"," ")} · {event.previous_status??"—"} → {event.new_status??"—"} · {new Date(event.created_at).toLocaleString()}</small>)}</div>}
          {tab==="review"&&<div className="workspace-actions ril-review-actions">
            <button className="primary-btn" disabled={Boolean(reviewingId)} onClick={()=>void review(candidate,"approve")}>{reviewingId===candidate.id?"Saving…":"Approve"}</button>
            <button className="quiet-btn" disabled={Boolean(reviewingId)} onClick={()=>void review(candidate,"defer")}>Defer</button>
            <button className="quiet-btn" disabled={Boolean(reviewingId)} onClick={()=>void review(candidate,"dispute")}>Dispute</button>
            <button className="quiet-btn" disabled={Boolean(reviewingId)} onClick={()=>void review(candidate,"reject")}>Reject</button>
          </div>}
        </article>;
      })}</div>
    </State>
    <p className="muted-note">Correction, merge, direct user-confirmed facts, cross-Workspace suggestions, and Research Mode are separate follow-on capabilities. They are not silently simulated by these controls.</p>
  </>;
}
function SavedContentPage(){const data=useData(backend.listSavedWrittenContent);return <><Heading eyebrow="NODUS LAB · LIBRARY" title="Saved Content" sub="Your manually saved writing, retained independently of its original Workspace and sources." action={<Link className="quiet-btn" to="/lab/written-content">Writing Studio</Link>}/><State busy={data.busy} error={data.error} onRetry={data.refresh} isEmpty={!data.data?.items.length} empty="No saved writing yet. Generate a draft in Written Content and choose Save Content."><div className="list-panel">{(data.data?.items??[]).map(item=><Link className="list-row" key={item.id} to={"/lab/saved-content/"+item.id}><div className="row-icon"><FileText size={16}/></div><div className="row-main"><b>{item.title}</b><small>{item.content_type} · {item.workspace_name_snapshot} · {new Date(item.saved_at).toLocaleString()}</small></div><ArrowUpRight size={15}/></Link>)}</div></State></>}
function SavedContentDetailPage(){const {id}=useParams();const data=useData(()=>id?backend.getSavedWrittenContent(id):Promise.reject(new Error("Missing saved content ID")),[id]);return <><Link className="wc-back" to="/lab/saved-content"><ArrowLeft size={15}/> Back to Saved Content</Link><State busy={data.busy} error={data.error} onRetry={data.refresh} isEmpty={!data.data} empty="Saved item unavailable."><>{data.data&&<><Heading eyebrow={data.data.saved.content_type+" · "+data.data.saved.content_id} title={data.data.saved.title} sub={"Saved from Workspace: "+data.data.saved.workspace_name_snapshot+" · "+new Date(data.data.saved.saved_at).toLocaleString()}/><section className="wc-panel"><MessageMarkdown content={data.data.saved.content}/><button className="text-btn" onClick={()=>void navigator.clipboard.writeText(data.data!.saved.content)}>Copy content</button><div className="wc-evidence"><h3>Source snapshots</h3>{data.data.saved.source_snapshots.map((s,i)=><p className="wc-note" key={i}>[{s.citation}] {s.documentTitle} · page {s.pageStart??"n/a"} · {s.headingPath??"passage"}</p>)}</div></section></>}</></State></>}
function SettingsPage({user,authBusy}:{user:string|null;authBusy:boolean}){const [email,setEmail]=useState("");const [password,setPassword]=useState("");const [notice,setNotice]=useState("");const [busy,setBusy]=useState(false);const [health,setHealth]=useState("not checked");async function signIn(e:FormEvent){e.preventDefault();if(!supabase)return;setBusy(true);setNotice("");try{const {error}=await supabase.auth.signInWithPassword({email:email.trim(),password});if(error)throw error;setNotice("Signed in.");}catch(error){const message=error instanceof Error?error.message:"Unable to reach Supabase Auth.";setNotice(/failed to fetch|network|fetch/i.test(message)?"Could not reach Supabase Auth from this browser. Check the Auth endpoint and browser CORS/network access, then retry.":message);}finally{setBusy(false);}}async function check(){setHealth("checking");try{const r=await backend.health();setHealth(r.database==="reachable"?"healthy":"unavailable")}catch{setHealth("unavailable")}}return <><Heading eyebrow="PREFERENCES & CONNECTIONS" title="Settings" sub="Your account, privacy boundaries and service connections."/><div className="settings-grid"><section className="settings-card"><div className="settings-card-head"><div><h2>Account</h2><p>Authentication is handled by Supabase Auth.</p></div><div className="setting-icon"><ShieldCheck size={18}/></div></div>{user?<div className="account-state"><div className="profile-avatar large">{user[0].toUpperCase()}</div><div><b>{user}</b><small>Authenticated session</small></div><button className="quiet-btn" onClick={()=>supabase?.auth.signOut()}>Sign out</button></div>:<form className="auth-form" onSubmit={signIn}><label>Email<input type="email" value={email} onChange={e=>setEmail(e.target.value)} required autoComplete="email"/></label><label>Password<input type="password" value={password} onChange={e=>setPassword(e.target.value)} required autoComplete="current-password"/></label><button className="primary-btn" disabled={busy||authBusy||!supabase}>{busy?"Signing in…":"Sign in"}</button>{!supabase&&<small>Set the public Supabase URL and anon key in your local environment.</small>}{notice&&<div className="inline-alert">{notice}</div>}</form>}</section><section className="settings-card"><div className="settings-card-head"><div><h2>Service health</h2><p>Read-only check of the Nodus AI/API Worker.</p></div><Activity size={18}/></div><div className="service-row"><span>AI/API Worker</span><b className={health==="healthy"?"good":""}>{health}</b></div><button className="quiet-btn" onClick={check}>Check connection <ArrowUpRight size={14}/></button><small className="muted-note">No secret values are read or displayed in the browser.</small></section><section className="settings-card"><div className="settings-card-head"><div><h2>Privacy & retrieval</h2><p>Current product safeguards.</p></div><ShieldCheck size={18}/></div>{["Private Vault storage","Owner-scoped retrieval","Source citations and lineage","Gemini free-tier processing of private Vault data is owner-approved","Groq disabled until account-level ZDR is verified","Paid OpenRouter blocked for private Vault data"].map(s=><div className="check-row" key={s}><Check size={15}/>{s}</div>)}</section><section className="settings-card"><div className="settings-card-head"><div><h2>Appearance</h2><p>Visual preferences.</p></div><Sparkles size={18}/></div><div className="appearance-choice"><span className="theme-swatch"/><div><b>Midnight</b><small>Dark workspace · blue accent</small></div><span className="selected-pill">Active</span></div><small className="muted-note">Light theme and density controls are not enabled in this first implementation.</small></section></div></>}
export default App;
function LabPage(){return <><Heading eyebrow="CREATIVE WORKSPACE" title="Lab" sub="Turn what you know into something new. Explore freely; keep factual claims honest."/><div className="lab-grid"><Link className="lab-card" to="/research"><span className="lab-symbol"><BookOpen size={22}/></span><div><h2>Research</h2><p>Investigate your Vault with evidence-led analysis and source citations.</p></div><span className="lab-open">Open Research ↗</span></Link><Link className="lab-card" to="/lab/nodusiam"><span className="lab-symbol"><Brain size={22}/></span><div><h2>Nodusiam</h2><p>Build and review structured knowledge from your sources, with evidence, lineage, and human approval.</p></div><span className="lab-open">Open Nodusiam ↗</span></Link><Link className="lab-card" to="/lab/written-content"><span className="lab-symbol"><Sparkles size={22}/></span><div><h2>Written Content</h2><p>Shape source-informed ideas into expressive writing grounded in a selected Workspace.</p></div><span className="lab-open">Open Writing Studio ↗</span></Link>{["Audio Overview","Slide Deck","Mind Map"].map(name=><article className="lab-card coming-soon" key={name}><span className="lab-symbol"><Layers3 size={22}/></span><div><h2>{name}</h2><p>A future Lab format, not available in this phase.</p></div><span className="coming-label">Coming Soon</span></article>)}</div></>}


function WrittenContentPage(){
 const spaces=useData(listWorkspaces);
 const [workspace,setWorkspace]=useState("");
 const [kind,setKind]=useState("Article");
 const [prompt,setPrompt]=useState("");
 const [provider,setProvider]=useState("google");
 const [model,setModel]=useState(""); const [groqAccount,setGroqAccount]=useState<"GQ-KEY1"|"GQ-KEY2"|"GQ-KEY3">(()=>{const v=localStorage.getItem("nodus.chatGroqAccount");return v==="GQ-KEY2"||v==="GQ-KEY3"?v:"GQ-KEY1"});
 const [catalog,setCatalog]=useState<Array<{id:string;provider:string;tasks:string[];name?:string;available?:boolean;unavailableReason?:string;costClass?:string}>>([]);
 const [draft,setDraft]=useState(""); const [draftSources,setDraftSources]=useState<Array<{citation:number;documentTitle:string;documentId:string;chunkId:string;pageStart:number|null;pageEnd:number|null;headingPath:string|null;sourceType:"retrieved_chunk"|"approved_ril_evidence"}>>([]); const [saving,setSaving]=useState(false); const [saveNotice,setSaveNotice]=useState(""); const [savedTitle,setSavedTitle]=useState(""); const [generating,setGenerating]=useState(false); const [generationError,setGenerationError]=useState(""); const [generationWarnings,setGenerationWarnings]=useState<string[]>([]);
 const generate=async()=>{if(!workspace||!prompt.trim()||!model)return;setGenerating(true);setGenerationError("");setDraft("");setDraftSources([]);try{const result=await backend.runWrittenContent({workspaceId:workspace,contentType:kind as "Article"|"Blog Post"|"Academic Writing"|"Report"|"Journalism / News"|"Custom Content",instruction:prompt,modelId:model,...(provider==="groq"?{groqAccountId:groqAccount}:{})});if(typeof result.draft!=="string"||!result.draft.trim())throw new Error("written_generation_empty");setDraft(result.draft);setDraftSources(result.sources);setGenerationWarnings(result.warnings)}catch(e){setGenerationError(e instanceof Error&&e.message==="written_generation_empty"?"The selected model returned an empty response. Try another model or retry.":e instanceof Error?e.message:"Generation failed")}finally{setGenerating(false)}};
 useEffect(()=>{backend.models().then(r=>setCatalog(r.models)).catch(()=>setCatalog([]))},[]);
 const available=catalog.filter(m=>m.provider===provider&&m.available!==false);
 useEffect(()=>{if(!available.some(m=>m.id===model))setModel(available[0]?.id??"")},[provider,catalog]);
 return <><style>{`
 .wc-page{max-width:1120px;margin:0 auto;padding-bottom:36px}.wc-grid{display:grid;grid-template-columns:minmax(0,1.65fr) minmax(240px,1fr);gap:18px}.wc-panel{background:var(--panel,rgba(255,255,255,.025));border:1px solid var(--border,rgba(255,255,255,.09));border-radius:18px;padding:20px;min-width:0}.wc-panel h2{font-size:16px;margin:0 0 6px}.wc-muted{color:var(--muted,#8d9aaa);font-size:13px;line-height:1.55;margin:0 0 16px}.wc-types{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:9px;margin-bottom:22px}.wc-type{background:var(--surface,rgba(255,255,255,.025));border:1px solid var(--border,rgba(255,255,255,.1));border-radius:12px;padding:12px;text-align:left;color:inherit;cursor:pointer;min-height:76px}.wc-type span{display:block;font-size:13px;font-weight:600}.wc-type small{display:block;color:var(--muted,#8d9aaa);font-size:11px;margin-top:5px}.wc-type.active{border-color:var(--accent,#5a9bdf);background:rgba(65,135,207,.12);box-shadow:inset 0 0 0 1px rgba(65,135,207,.18)}.wc-label{display:block;font-size:12px;font-weight:600;margin:15px 0 8px}.wc-select,.wc-prompt{width:100%;box-sizing:border-box;background:var(--input,rgba(0,0,0,.15));color:inherit;border:1px solid var(--border,rgba(255,255,255,.12));border-radius:11px;padding:12px;font:inherit}.wc-prompt{resize:vertical;min-height:150px;line-height:1.55}.wc-generate{width:100%;display:flex;justify-content:center;gap:8px;margin-top:16px}.wc-note{font-size:12px;color:var(--muted,#8d9aaa);line-height:1.5;margin-top:12px}.wc-output{min-height:260px;display:flex;flex-direction:column;justify-content:center}.wc-empty{border:1px dashed var(--border,rgba(255,255,255,.14));border-radius:13px;padding:26px 18px;text-align:center;color:var(--muted,#8d9aaa);font-size:13px;line-height:1.6}.wc-empty svg{margin:0 auto 10px;color:var(--accent,#5a9bdf)}.wc-evidence{border-top:1px solid var(--border,rgba(255,255,255,.1));margin-top:18px;padding-top:16px}.wc-evidence h3{font-size:13px;margin:0 0 7px}.wc-back{display:inline-flex;align-items:center;gap:7px;color:var(--muted,#8d9aaa);text-decoration:none;font-size:13px;margin-bottom:18px}@media(max-width:760px){.wc-grid{grid-template-columns:1fr}.wc-types{grid-template-columns:repeat(2,minmax(0,1fr))}.wc-panel{padding:16px}.wc-output{min-height:180px}}`}</style>
 <div className="wc-page"><Link className="wc-back" to="/lab"><ArrowLeft size={15}/> Back to Lab</Link>
 <Heading eyebrow="NODUS LAB · WRITING STUDIO" title="Written Content" sub="Turn knowledge into clear, expressive writing. Explore ideas freely; keep factual claims grounded." action={<Link className="quiet-btn" to="/lab/saved-content">Saved Content</Link>}/>
 <div className="wc-grid"><section className="wc-panel"><h2>What are we writing?</h2><p className="wc-muted">Choose a format, then describe the piece you want to create.</p>
 <div className="wc-types">{[["Article","Informative & explanatory"],["Blog Post","Conversational & engaging"],["Academic Writing","Formal & evidence-led"],["Report","Structured findings"],["Journalism / News","Factual reporting"],["Custom Content","Define your own format"]].map(([name,desc])=><button type="button" key={name} className={"wc-type "+(kind===name?"active":"")} aria-pressed={kind===name} onClick={()=>setKind(name)}><span>{name}</span><small>{desc}</small></button>)}</div>
 <label className="wc-label" htmlFor="wc-workspace">Knowledge Workspace</label><CustomPicker className="wc-select" label="Written content workspace" value={workspace} onChange={setWorkspace} placeholder="Choose a Workspace…" options={[{value:"",label:"Choose a Workspace…"},...(spaces.data??[]).map(w=>({value:w.id,label:w.name}))]}/>{spaces.error&&<p className="wc-note">{spaces.error}</p>}{spaces.busy&&<p className="wc-note">Loading Workspaces…</p>}
 <label className="wc-label" htmlFor="wc-prompt">Writing instructions</label><textarea id="wc-prompt" className="wc-prompt" value={prompt} onChange={e=>setPrompt(e.target.value)} placeholder="Describe the topic, audience, purpose, tone, structure, and any specific points to cover…"/>
 <label className="wc-label" htmlFor="wc-provider">Provider</label><CustomPicker className="wc-select" label="Written content provider" value={provider} onChange={setProvider} options={[...new Set(catalog.map(m=>m.provider))].map(p=>({value:p,label:p==="google"?"Google Gemini":p==="groq"?"Groq":p==="aws-bedrock"?"AWS Bedrock":p==="openrouter"?"OpenRouter":p}))}/>
 <label className="wc-label" htmlFor="wc-model">Model</label><CustomPicker className="wc-select" label="Written content model" value={model} onChange={setModel} placeholder="Choose a model…" options={[{value:"",label:"Choose a model…"},...available.map(m=>({value:m.id,label:formatModelDisplayName(m.id,m.name),description:m.costClass==="credit_backed"?"Credit-backed":"Free tier"}))]}/>{provider==="groq"&&<><label className="wc-label" htmlFor="wc-groq-account">Groq API Account</label><CustomPicker className="wc-select" label="Written content Groq API account" value={groqAccount} onChange={value=>{const v=value as typeof groqAccount;setGroqAccount(v);localStorage.setItem("nodus.chatGroqAccount",v)}} options={[{value:"GQ-KEY1",label:"GQ-KEY1 · Original key"},{value:"GQ-KEY2",label:"GQ-KEY2 · Second account"},{value:"GQ-KEY3",label:"GQ-KEY3 · Third account"}]}/></>}
 <button className="primary-btn wc-generate" type="button" disabled={!workspace||!prompt.trim()||!model||generating} onClick={()=>void generate()}>{generating?<LoaderCircle className="spin" size={16}/>:<Sparkles size={16}/>} {generating?"Writing…":"Generate Content"}</button>{generationError&&<p className="wc-note error-state" role="alert">{generationError}</p>}
 </section><aside className="wc-panel"><h2>Draft workspace</h2><p className="wc-muted">Your generated writing and source trail will appear here.</p><div className="wc-output">{draft?<><MessageMarkdown content={draft}/><button className="text-btn" type="button" onClick={()=>void navigator.clipboard.writeText(draft)}>Copy draft</button><label className="wc-label" htmlFor="wc-save-title">Saved title</label><input id="wc-save-title" className="wc-select" value={savedTitle} onChange={e=>setSavedTitle(e.target.value)} placeholder="Give this piece a title…"/><button className="primary-btn" type="button" disabled={saving||!draft.trim()||!workspace||!savedTitle.trim()} onClick={async()=>{setSaving(true);setSaveNotice("");try{const result=await backend.saveWrittenContent({workspaceId:workspace,title:savedTitle.trim(),content:draft,contentType:kind as any,sources:draftSources.map(s=>({...s})),provider,model,promptVersion:"written-content-v1"});setSaveNotice("Saved as "+result.saved.content_id)}catch(e){setSaveNotice(e instanceof Error?e.message:"Save failed")}finally{setSaving(false)}}}>{saving?"Saving…":"Save Content"}</button>{saveNotice&&<p className="wc-note" role="status">{saveNotice}</p>}</>:<div className="wc-empty"><FileText size={25}/><br/>Your draft will appear here after generation.<br/>Review and refine the result before using it.</div>}</div><div className="wc-evidence"><h3><BookOpen size={14} style={{display:"inline",verticalAlign:"middle",marginRight:6}}/>Sources & evidence</h3>{generationWarnings.length>0&&<p className="wc-note" role="status">Draft status / evidence notes: {generationWarnings.join(", ").replaceAll("_"," ")}{generationWarnings.some(w=>w==="draft_may_be_incomplete"||w==="provider_output_limit_reached")?" — Review the ending and continue the draft if it stops abruptly.":""}</p>}<p className="wc-note">{draftSources.length?draftSources.map(s=><span key={s.citation} style={{display:"block",marginTop:7}}>[{s.citation}] {s.documentTitle} · page {s.pageStart??"n/a"} · {s.headingPath??"passage"} · chunk {s.chunkId}</span>):"Retrieved Workspace evidence will be listed here after generation."}</p></div></aside></div></div></>;
}
