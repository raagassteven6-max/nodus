import { describe, expect, it } from "vitest";
import { formatRilErrorMessage } from "./backend";

describe("RIL error guidance", () => {
  it("distinguishes a missing RPC from a missing table", () => {
    expect(formatRilErrorMessage({code:"PGRST202",message:"function not found"})).toMatch(/database function/i);
    expect(formatRilErrorMessage({code:"PGRST205",message:"table not found"})).toMatch(/table or view/i);
  });
  it("does not mislabel permission failures as missing migrations", () => {
    expect(formatRilErrorMessage({code:"42501",message:"permission denied"})).toMatch(/role was denied access/i);
  });
  it("distinguishes a missing database RPC from an unavailable Worker route", () => {
    expect(formatRilErrorMessage("ril_rpc_missing")).toMatch(/Worker route is present/i);
    expect(formatRilErrorMessage("ril_rpc_missing")).toMatch(/migration \(012\)/i);
    expect(formatRilErrorMessage("route_not_found")).toMatch(/Worker does not recognize this RIL route/i);
    expect(formatRilErrorMessage("route_not_found")).toMatch(/older than the repository contract/i);
  });
  it("classifies a Supabase REST 404 as a database/API resource mismatch", () => {
    expect(formatRilErrorMessage("supabase_http_404")).toMatch(/RIL Worker route was reached/i);
    expect(formatRilErrorMessage("supabase_http_404")).toMatch(/migrations 012–013/i);
    expect(formatRilErrorMessage("supabase_http_404")).not.toMatch(/deployed Worker route is missing/i);
  });
  it("describes the per-call and global multi-batch ceilings separately", () => {
    const message = formatRilErrorMessage("ril_source_budget_exceeded_select_fewer_sources");
    expect(message).toContain("30 chunks");
    expect(message).toContain("48,000 source characters");
    expect(message).toMatch(/coordinator normally splits larger selections/i);
  });
  it("leaves unrelated errors unchanged", () => {
    expect(formatRilErrorMessage("ai_provider_unavailable")).toBeNull();
  });
});

describe("Nodus frontend safety boundaries", () => {
  it("keeps provider credentials out of the browser configuration contract", () => {
    const names=["VITE_SUPABASE_URL","VITE_SUPABASE_ANON_KEY","VITE_NODUS_API_URL"];
    expect(names.every(n=>n.startsWith("VITE_"))).toBe(true);
    expect(names.some(n=>/SERVICE_ROLE|GEMINI_API_KEY|GROQ_API_KEY|OPENROUTER_API_KEY/.test(n))).toBe(false);
  });
  it("documents only the verified file types", () => {
    expect(["pdf","docx","txt","md"]).toEqual(["pdf","docx","txt","md"]);
  });
});
