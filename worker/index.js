const PAGE_ORIGIN = "https://laozig.github.io";
const REPORT_TTL_SECONDS = 30 * 24 * 60 * 60;
const MAX_REPORT_BYTES = 256 * 1024;

function response(body, status = 200, contentType = "application/json; charset=utf-8") {
  return new Response(body, {
    status,
    headers: {
      "content-type": contentType,
      "access-control-allow-origin": PAGE_ORIGIN,
      "access-control-allow-methods": "GET, POST, OPTIONS",
      "access-control-allow-headers": "content-type",
      "cache-control": "no-store",
      "x-content-type-options": "nosniff",
    },
  });
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (request.method === "OPTIONS") return response(null, 204);

    if (url.pathname === "/api/reports" && request.method === "POST") {
      const declaredLength = Number(request.headers.get("content-length") || 0);
      if (declaredLength > MAX_REPORT_BYTES) return response(JSON.stringify({ error: "Report is too large" }), 413);
      const text = await request.text();
      if (new TextEncoder().encode(text).byteLength > MAX_REPORT_BYTES) {
        return response(JSON.stringify({ error: "Report is too large" }), 413);
      }
      let report;
      try {
        report = JSON.parse(text);
      } catch {
        return response(JSON.stringify({ error: "Invalid JSON" }), 400);
      }
      if (report?.schema !== 1 || !report.metadata || !report.summary || typeof report.summary !== "object") {
        return response(JSON.stringify({ error: "Unsupported report format" }), 400);
      }
      const id = crypto.randomUUID().replaceAll("-", "");
      await env.REPORTS.put(id, text, { expirationTtl: REPORT_TTL_SECONDS });
      return response(JSON.stringify({ id, expires_in: REPORT_TTL_SECONDS }), 201);
    }

    const match = url.pathname.match(/^\/api\/reports\/([0-9a-f]{32})$/);
    if (match && request.method === "GET") {
      const report = await env.REPORTS.get(match[1]);
      if (!report) return response(JSON.stringify({ error: "Report not found or expired" }), 404);
      return response(report);
    }

    return response(JSON.stringify({ error: "Not found" }), 404);
  },
};
