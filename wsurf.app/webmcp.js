(() => {
  try {
    const ctx =
      (typeof document !== "undefined" && document.modelContext) ||
      (typeof navigator !== "undefined" && navigator.modelContext);
    if (!ctx || typeof ctx.registerTool !== "function") return;
    const read = async (u) => (await fetch(u, { headers: { Accept: "application/json" } })).json();
    const ro = { readOnlyHint: true };
    const empty = { type: "object", properties: {}, additionalProperties: false };
    const tools = [
      {
        name: "search_wsurf_docs",
        description: "Search WSurf documentation and return ranked matching pages with source URLs.",
        annotations: ro,
        inputSchema: {
          type: "object",
          properties: { query: { type: "string", description: "Search query about WSurf features, pricing, MCP, engines, or privacy." } },
          required: ["query"],
          additionalProperties: false,
        },
        execute: (a) => read(`/ask?query=${encodeURIComponent(typeof a?.query === "string" ? a.query.trim() : "")}`),
      },
      {
        name: "get_wsurf_product",
        description: "Return WSurf product specs, pricing, platforms, and CI performance budgets.",
        annotations: ro,
        inputSchema: empty,
        execute: () => read("/api/product"),
      },
      {
        name: "get_wsurf_downloads",
        description: "Return live public WSurf macOS release metadata and download statistics.",
        annotations: ro,
        inputSchema: empty,
        execute: () => read("/api/downloads"),
      },
    ];
    for (const t of tools) {
      try { ctx.registerTool(t); } catch {}
    }
  } catch {}
})();
