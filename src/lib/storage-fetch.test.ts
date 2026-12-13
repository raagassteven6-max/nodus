import { afterEach, describe, expect, it, vi } from "vitest";
import { withStorageUploadTimeout } from "./storage-fetch";

afterEach(() => {
  vi.useRealTimers();
});

describe("withStorageUploadTimeout", () => {
  it("aborts a stalled Vault object upload after the configured timeout", async () => {
    vi.useFakeTimers();
    const baseFetch = vi.fn((_input: RequestInfo | URL, init?: RequestInit) =>
      new Promise<Response>((_resolve, reject) => {
        init?.signal?.addEventListener("abort", () => reject(init.signal?.reason), { once: true });
      }),
    ) as unknown as typeof fetch;

    const pending = withStorageUploadTimeout(baseFetch, 1_000)(
      "https://example.supabase.co/storage/v1/object/vault/user/file.docx",
      { method: "POST" },
    );

    const rejection = expect(pending).rejects.toThrow("Storage upload timed out after 1 seconds.");
    await vi.advanceTimersByTimeAsync(1_000);
    await rejection;
    expect(baseFetch).toHaveBeenCalledOnce();
  });

  it("does not apply the upload timeout to ordinary API requests", async () => {
    const response = { ok: true } as Response;
    const baseFetch = vi.fn().mockResolvedValue(response) as unknown as typeof fetch;
    const init = { method: "GET" };

    await expect(
      withStorageUploadTimeout(baseFetch, 1)("https://example.supabase.co/rest/v1/documents", init),
    ).resolves.toBe(response);
    expect(baseFetch).toHaveBeenCalledWith("https://example.supabase.co/rest/v1/documents", init);
  });

  it("does not apply the upload timeout to Storage downloads", async () => {
    const response = { ok: true } as Response;
    const baseFetch = vi.fn().mockResolvedValue(response) as unknown as typeof fetch;

    await expect(
      withStorageUploadTimeout(baseFetch, 1)(
        "https://example.supabase.co/storage/v1/object/vault/user/file.docx",
        { method: "GET" },
      ),
    ).resolves.toBe(response);
  });
});
