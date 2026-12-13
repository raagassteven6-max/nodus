export function withStorageUploadTimeout(baseFetch: typeof fetch, timeoutMs = 120_000): typeof fetch {
  return async (input: RequestInfo | URL, init?: RequestInit) => {
    const isRequest = typeof Request !== "undefined" && input instanceof Request;
    const requestUrl = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
    const requestMethod = (init?.method ?? (isRequest ? (input as Request).method : "GET")).toUpperCase();

    if (!requestUrl.includes("/storage/v1/object/") || !["POST", "PUT"].includes(requestMethod)) {
      return baseFetch(input, init);
    }

    const controller = new AbortController();
    const upstreamSignal = init?.signal ?? (isRequest ? (input as Request).signal : undefined);
    const relayAbort = () => controller.abort(upstreamSignal?.reason);
    if (upstreamSignal?.aborted) relayAbort();
    else upstreamSignal?.addEventListener("abort", relayAbort, { once: true });

    const timeout = setTimeout(() => {
      controller.abort(new Error(`Storage upload timed out after ${Math.round(timeoutMs / 1000)} seconds.`));
    }, timeoutMs);

    try {
      return await baseFetch(input, { ...init, signal: controller.signal });
    } finally {
      clearTimeout(timeout);
      upstreamSignal?.removeEventListener("abort", relayAbort);
    }
  };
}
