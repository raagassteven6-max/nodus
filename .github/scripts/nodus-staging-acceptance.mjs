import { randomUUID } from "node:crypto";

const BASE = process.env.SUPABASE_URL, ANON = process.env.SUPABASE_ANON_KEY;
const SERVICE = process.env.SUPABASE_SERVICE_ROLE_KEY, WORKER = process.env.WORKER_URL;
for (const pair of Object.entries({SUPABASE_URL:BASE,SUPABASE_ANON_KEY:ANON,SUPABASE_SERVICE_ROLE_KEY:SERVICE,WORKER_URL:WORKER})) if (!pair[1]) throw new Error("missing_" + pair[0]);
const adminHeaders = { apikey:SERVICE, ...(SERVICE.startsWith("sb_secret_") ? {} : {authorization:"Bearer " + SERVICE}), "content-type":"application/json" };
const publicHeaders = {apikey:ANON,"content-type":"application/json"};
const tag=randomUUID(), email="nodus-staging-acceptance-"+tag+"@example.com", password="Nodus-Test-"+randomUUID()+"-Aa9!";
let userId=null, accessToken=null, failure=null, outcome=null;

async function request(url,init={},expected=[200]) {
  const response=await fetch(url,init), raw=await response.text(); let body=null;
  try { body=raw?JSON.parse(raw):null; } catch { body=raw; }
  if(!expected.includes(response.status)) {
    const code=body&&typeof body==="object"?(body.error||body.code||body.message):String(body||"");
    throw new Error("http_"+response.status+"_"+String(code).slice(0,160));
  }
  return {response,body};
}
function authHeaders(token){return {apikey:ANON,authorization:"Bearer "+token,"content-type":"application/json"};}
async function adminRest(path){return request(BASE+"/rest/v1/"+path,{headers:adminHeaders},[200]);}
async function userRest(path){return request(BASE+"/rest/v1/"+path,{headers:authHeaders(accessToken)},[200]);}
async function waitDocument(id) {
  const deadline=Date.now()+8*60*1000; let row=null;
  while(Date.now()<deadline){
    const q=new URLSearchParams({select:"id,status,status_detail,storage_object_key,file_size",id:"eq."+id,owner_id:"eq."+userId,limit:"1"});
    const got=await adminRest("documents?"+q); row=got.body&&got.body[0]||null;
    if(row&&["ready","ready_keyword_only"].includes(row.status))return row;
    if(row&&row.status==="failed")throw new Error("ingestion_failed_"+String(row.status_detail||"unknown").slice(0,100));
    await new Promise(resolve=>setTimeout(resolve,5000));
  }
  throw new Error("ingestion_timeout_"+(row&&row.status||"missing"));
}
async function uploadAndIngest(filename,content) {
  const form=new FormData(); form.append("file",new Blob([content],{type:"text/plain"}),filename);
  const uploaded=await request(WORKER+"/v1/documents/upload",{method:"POST",headers:{authorization:"Bearer "+accessToken},body:form},[201]);
  const id=uploaded.body&&uploaded.body.documentId;
  if(!id||uploaded.body.status!=="uploaded")throw new Error("upload_not_confirmed_"+filename);
  const ingest=await request(WORKER+"/v1/documents/ingest",{method:"POST",headers:authHeaders(accessToken),body:JSON.stringify({documentId:id})},[202,200]);
  if(!["queued","ready","ready_keyword_only"].includes(ingest.body&&ingest.body.status))throw new Error("ingest_not_queued_"+filename);
  const final=await waitDocument(id);
  return {documentId:id,status:final.status,fileSize:final.file_size};
}
async function loadKnowledgeReview() {
  const common="owner_id=eq."+userId+"&scope_type=eq.vault&workspace_id=is.null&order=created_at.desc&limit=100";
  const [e,c,r]=await Promise.all([
    userRest("ril_entities?select=id,canonical_name,entity_type,status,created_at&"+common),
    userRest("ril_claims?select=id,claim_text,claim_type,status,created_at&"+common),
    userRest("ril_relationships?select=id,source_entity_id,target_entity_id,relationship_type,status,created_at&"+common)
  ]);
  const entities=e.body||[],claims=c.body||[],relationships=r.body||[];
  const ids=[...entities,...claims,...relationships].map(x=>x.id);
  let evidence=[],reviews=[];
  if(ids.length){
    const all="in.("+ids.join(",")+")";
    const ev=await userRest("ril_evidence?select=id,target_kind,entity_id,claim_id,relationship_id,evidence_kind,origin,excerpt,document_id,chunk_id&owner_id=eq."+userId+"&limit=200");
    evidence=ev.body||[];
    const rv=await userRest("ril_reviews?select=id,target_kind,target_id,action,previous_status,new_status,created_at&owner_id=eq."+userId+"&target_id="+all+"&order=created_at.desc&limit=200");
    reviews=rv.body||[];
  }
  const docIds=[...new Set(evidence.map(x=>x.document_id).filter(Boolean))], chunkIds=[...new Set(evidence.map(x=>x.chunk_id).filter(Boolean))];
  if(docIds.length)await userRest("documents?select=id,title&owner_id=eq."+userId+"&id=in.("+docIds.join(",")+")");
  if(chunkIds.length)await userRest("chunks?select=id,page_start,page_end,heading_path&owner_id=eq."+userId+"&id=in.("+chunkIds.join(",")+")");
  return {entities,claims,relationships,evidence,reviews};
}
async function storageDelete(key){
  await request(BASE+"/storage/v1/object/vault",{method:"DELETE",headers:adminHeaders,body:JSON.stringify({prefixes:[key]})},[200,204]);
}
async function cleanup(){
  if(!userId)return [];
  const issues=[];
  try{
    const docs=await adminRest("documents?select=id,storage_object_key&owner_id=eq."+userId);
    const keys=new Set((docs.body||[]).map(x=>x.storage_object_key).filter(Boolean));
    const contents=await adminRest("document_contents?select=text_object_key&owner_id=eq."+userId);
    for(const row of contents.body||[])if(row.text_object_key)keys.add(row.text_object_key);
    for(const key of keys){try{await storageDelete(key);}catch{issues.push("storage_object_cleanup_failed");}}
  }catch{issues.push("storage_inventory_failed");}
  try{await request(BASE+"/auth/v1/admin/users/"+userId,{method:"DELETE",headers:adminHeaders},[200,204]);}
  catch{issues.push("temporary_auth_user_cleanup_failed");}
  return issues;
}

try{
  const created=await request(BASE+"/auth/v1/admin/users",{method:"POST",headers:adminHeaders,body:JSON.stringify({email,password,email_confirm:true,user_metadata:{nodus_staging_acceptance:true,run_tag:tag}})},[200,201]);
  userId=created.body&&created.body.id;if(!userId)throw new Error("temporary_user_id_missing");
  const signed=await request(BASE+"/auth/v1/token?grant_type=password",{method:"POST",headers:publicHeaders,body:JSON.stringify({email,password})},[200]);
  accessToken=signed.body&&signed.body.access_token;if(!accessToken)throw new Error("temporary_user_token_missing");

  const shortText=["Nodus staging acceptance fixture.","The fictional Asterion Observatory operates the Kestrel Array.","The Kestrel Array began calibration in 2041 at Northpoint Station.","This fixture contains no personal or real-world information."].join("\n\n");
  const shortDoc=await uploadAndIngest("nodus-acceptance-short.txt",shortText);

  const facts=[
"The Kestrel Array uses ceramic resonators manufactured by the fictional Lumen Works.","Asterion Observatory stores calibration readings in the Meridian Ledger.","Northpoint Station records atmospheric pressure before every array calibration.","The observatory test director is the fictional researcher Mira Solis.","The Kestrel Array uses a fixed 18-minute warm-up interval before measurements.","Lumen Works delivered the first resonator set to Asterion Observatory in 2041.","The Meridian Ledger stores one calibration record for each completed test cycle.","Northpoint Station is the designated location for all Kestrel Array acceptance tests.","Mira Solis approved the initial Kestrel Array calibration protocol.","The array reference frequency is recorded in the Meridian Ledger after each test.","Asterion Observatory labels synthetic test readings with the prefix AST-T.","The fictional Kestrel Array contains four independently monitored resonator banks.","Lumen Works documents each resonator bank serial number before delivery.","The observatory compares each test cycle against its published reference interval.","Northpoint Station maintains a separate log for environmental test conditions.","Mira Solis requires the operator to record the test fixture version.","The Meridian Ledger stores the fixture version beside each calibration result.","The fictional observatory repeats a measurement when readings exceed tolerance.","The Kestrel Array acceptance record includes the operator and calibration date.","Asterion Observatory uses the same reference fixture across all four banks.","Lumen Works provides a material certificate for every ceramic resonator batch.","The material certificate is linked from the Meridian Ledger acceptance record.","Northpoint Station checks the reference fixture before the daily test sequence.","Mira Solis documented the first successful calibration as AST-T-0001.","The Kestrel Array is tested with the enclosure closed and access panel secured.","The observatory records a failed test separately from a completed calibration.","Each resonator bank is evaluated independently before the full-array result is approved.","The Meridian Ledger preserves the original measurement when a repeat test is performed.","Lumen Works identifies the ceramic composition in its fictional batch certificate.","Northpoint Station uses a traceable reference clock for all acceptance measurements.","Mira Solis requires evidence excerpts to identify the exact source record.","The Kestrel Array maintenance log is separate from the Meridian Ledger.","Asterion Observatory does not overwrite earlier calibration results.","The operator records the array configuration before starting a measurement.","The fictional acceptance protocol requires two matching reference checks.","The Meridian Ledger links each result to its originating test cycle.","Northpoint Station archives environmental conditions with the test record.","Lumen Works replaces a resonator only after a failed inspection is documented.","Mira Solis reviews evidence before approving a final calibration record.","The Kestrel Array acceptance status changes only after the review is recorded.","Asterion Observatory retains a separate history of every review decision.","The fictional test program is isolated from real users and production records."
  ];
  const filler=" This synthetic non-sensitive staging validation statement exists only to exercise chunking and bounded batch splitting.";
  const largeText=facts.map((fact,index)=>"Record "+String(index+1).padStart(2,"0")+": "+fact+filler.repeat(14)).join("\n\n");
  if(largeText.length<=48000)throw new Error("large_fixture_not_over_48000_chars");
  const largeDoc=await uploadAndIngest("nodus-acceptance-large.txt",largeText);

  const chunksQ=new URLSearchParams({select:"id,content,ordinal",owner_id:"eq."+userId,document_id:"eq."+largeDoc.documentId,order:"ordinal.asc",limit:"500"});
  const chunkRows=(await adminRest("chunks?"+chunksQ)).body||[];
  const indexedChars=chunkRows.reduce((sum,row)=>sum+String(row.content||"").length,0);
  if(chunkRows.length<=30)throw new Error("large_document_chunk_count_too_low_"+chunkRows.length);
  if(indexedChars<=48000)throw new Error("large_document_indexed_chars_too_low_"+indexedChars);

  const extracted=await request(WORKER+"/v1/ril/extract",{method:"POST",headers:{...authHeaders(accessToken),"idempotency-key":"nodus-acceptance-"+tag},body:JSON.stringify({scope:"vault",workspaceId:null,mode:"selected",documentIds:[largeDoc.documentId]})},[200]);
  const result=extracted.body;
  if(result.status!=="completed")throw new Error("ril_extraction_not_completed");
  if(Number(result.chunkCount)<=30)throw new Error("ril_source_chunk_count_not_over_30");
  if(Number(result.batchCount)<2)throw new Error("ril_batch_coordinator_did_not_split_"+result.batchCount);
  if(!Array.isArray(result.providerRuns)||result.providerRuns.length!==result.batchCount)throw new Error("ril_provider_run_count_mismatch");

  const loaded=await loadKnowledgeReview();
  const candidates=[
    ...loaded.entities.map(x=>({kind:"entity",id:x.id,status:x.status})),
    ...loaded.claims.map(x=>({kind:"claim",id:x.id,status:x.status})),
    ...loaded.relationships.map(x=>({kind:"relationship",id:x.id,status:x.status}))
  ];
  if(!candidates.length)throw new Error("knowledge_review_loaded_no_candidates");
  if(!loaded.evidence.some(x=>x.document_id===largeDoc.documentId&&x.chunk_id))throw new Error("knowledge_review_evidence_not_linked_to_source_chunks");
  const candidate=candidates[0];
  const reviewed=await request(WORKER+"/v1/ril/review",{method:"POST",headers:authHeaders(accessToken),body:JSON.stringify({decisions:[{kind:candidate.kind,id:candidate.id,action:"approve"}]})},[200]);
  if(reviewed.body.status!=="completed")throw new Error("ril_review_not_completed");

  const refreshed=await loadKnowledgeReview();
  const table=candidate.kind==="entity"?refreshed.entities:candidate.kind==="claim"?refreshed.claims:refreshed.relationships;
  const current=table.find(x=>x.id===candidate.id);
  if(!current||current.status!=="approved")throw new Error("knowledge_review_refresh_did_not_show_approval");
  const history=refreshed.reviews.filter(x=>x.target_kind===candidate.kind&&x.target_id===candidate.id);
  if(!history.some(x=>x.action==="approve"&&x.new_status==="approved"))throw new Error("knowledge_review_history_missing_approval");

  outcome={
    result:"PASS",user:"temporary_synthetic_auth_user",
    shortDocument:{status:shortDoc.status,bytes:shortDoc.fileSize},
    largeDocument:{status:largeDoc.status,bytes:largeDoc.fileSize,chunks:chunkRows.length,indexedCharacters:indexedChars},
    ril:{status:result.status,sourceChunks:result.chunkCount,batches:result.batchCount,providerRuns:result.providerRuns.length,candidates:result.candidateCounts,evidenceRows:loaded.evidence.length},
    knowledgeReview:{loadedEntities:loaded.entities.length,loadedClaims:loaded.claims.length,loadedRelationships:loaded.relationships.length,approvedCandidate:candidate.kind,refreshConfirmed:true,historyConfirmed:true}
  };
}catch(error){failure=error;}
finally{
  const issues=await cleanup();
  if(issues.length){console.error(JSON.stringify({cleanup:"FAILED",issues}));process.exitCode=1;}
}
if(outcome)console.log(JSON.stringify(outcome));
if(failure){console.error(JSON.stringify({result:"FAIL",reason:String(failure.message||failure).slice(0,240)}));process.exitCode=1;}
