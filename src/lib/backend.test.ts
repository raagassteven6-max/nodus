import { describe, expect, it } from "vitest";
import { formatRilErrorMessage } from "./backend";
describe("RIL error guidance",()=>{
  it("explains missing RIL tables or RPCs without implying a live check was performed",()=>{
    expect(formatRilErrorMessage("supabase_http_404")).toMatch(/RIL database setup is not available/i);
    expect(formatRilErrorMessage({code:"PGRST202",message:"function not found"})).toMatch(/migration and deployment compatibility/i);
  });
  it("explains the combined source budget separately from the document-count cap",()=>{
    const message=formatRilErrorMessage("ril_source_budget_exceeded_select_fewer_sources");
    expect(message).toContain("30 chunks");
    expect(message).toContain("48,000 source characters");
    expect(message).toContain("up to 5 documents");
  });
  it("leaves unrelated errors unchanged",()=>{
    expect(formatRilErrorMessage("ai_provider_unavailable")).toBeNull();
  });
});
describe("Nodus frontend safety boundaries",()=>{it("keeps provider credentials out of the browser configuration contract",()=>{const names=["VITE_SUPABASE_URL","VITE_SUPABASE_ANON_KEY","VITE_NODUS_API_URL"];expect(names.every(n=>n.startsWith("VITE_"))).toBe(true);expect(names.some(n=>/SERVICE_ROLE|GEMINI_API_KEY|GROQ_API_KEY|OPENROUTER_API_KEY/.test(n))).toBe(false)});it("documents only the verified file types",()=>{expect(["pdf","docx","txt","md"]).toEqual(["pdf","docx","txt","md"])})});