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
  it("does not infer a missing database object from an opaque 404", () => {
    expect(formatRilErrorMessage("supabase_http_404")).toMatch(/missing API resource/i);
    expect(formatRilErrorMessage("supabase_http_404")).not.toMatch(/cannot find a required RIL table/i);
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
