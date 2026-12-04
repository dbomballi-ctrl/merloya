const productionOrigin = "https://merloya.com";
const configuredOrigin = Deno.env.get("APP_ORIGIN")?.trim().replace(/\/$/, "");
const allowedOrigins = new Set([productionOrigin]);
if (configuredOrigin && configuredOrigin !== "https://merloya.vercel.app") {
  allowedOrigins.add(configuredOrigin);
}

export function corsHeaders(req: Request): Record<string, string> {
  const origin = req.headers.get("Origin");
  return {
    "Access-Control-Allow-Origin": origin && allowedOrigins.has(origin) ? origin : productionOrigin,
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-retry-count, traceparent, tracestate, baggage, x-region, x-supabase-api-version",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Vary": "Origin",
  };
}
