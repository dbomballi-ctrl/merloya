import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const WABA_ID = "3074696092882561";
const TEMPLATE_NAMES = [
  "merloya_pago_cliente", "merloya_pago_comercio", "merloya_listo_asignar",
  "merloya_repartidor_asignado", "merloya_en_camino", "merloya_entregado",
  "merloya_entregado_comercio",
];

const cors = {
  "Access-Control-Allow-Origin": Deno.env.get("APP_ORIGIN") ?? "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Vary": "Origin",
};

Deno.serve(async (req: Request) => {
  const respond = (body: unknown, status = 200) => new Response(JSON.stringify(body), {
    status, headers: { ...cors, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return respond({ error: "Method not allowed" }, 405);

  const auth = req.headers.get("Authorization") ?? "";
  const jwt = auth.startsWith("Bearer ") ? auth.slice(7) : "";
  if (!jwt) return respond({ error: "Authentication required" }, 401);

  const url = Deno.env.get("SUPABASE_URL") ?? "";
  const anon = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
  const token = Deno.env.get("WHATSAPP_ACCESS_TOKEN") ?? "";
  if (!url || !anon || !token) return respond({ error: "Server configuration incomplete" }, 503);

  const supabase = createClient(url, anon, {
    global: { headers: { Authorization: `Bearer ${jwt}` } },
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: userData, error: userError } = await supabase.auth.getUser(jwt);
  if (userError || !userData.user) return respond({ error: "Invalid session" }, 401);
  const { data: profile, error: profileError } = await supabase
    .from("profiles").select("role").eq("id", userData.user.id).maybeSingle();
  if (profileError || profile?.role !== "admin") return respond({ error: "Admin only" }, 403);

  let body: { action?: string };
  try { body = await req.json(); } catch { return respond({ error: "Invalid JSON body" }, 400); }
  if (body.action !== "validate_templates") {
    return respond({ error: "Only validate_templates is enabled. Message sending remains disabled." }, 409);
  }

  const endpoint = `https://graph.facebook.com/v27.0/${WABA_ID}/message_templates?fields=name,status,language,components&limit=100`;
  let metaResponse: Response;
  try {
    metaResponse = await fetch(endpoint, {
      headers: { Authorization: `Bearer ${token}` },
      signal: AbortSignal.timeout(10000),
    });
  } catch {
    return respond({ ok: false, stage: "meta_template_read", error: "Meta no respondió dentro de 10 segundos." }, 504);
  }
  const meta = await metaResponse.json();
  if (!metaResponse.ok) return respond({
    ok: false, stage: "meta_template_read", status: metaResponse.status,
    error: meta?.error?.message ?? "Meta API request failed", code: meta?.error?.code ?? null,
  }, 502);

  const templates = (meta.data ?? [])
    .filter((t: any) => TEMPLATE_NAMES.includes(t.name))
    .map((t: any) => ({ name: t.name, status: t.status, language: t.language, components: t.components }));

  return respond({
    ok: true, action: "validate_templates", expected_count: TEMPLATE_NAMES.length,
    found_count: templates.length,
    missing: TEMPLATE_NAMES.filter((name) => !templates.some((t: any) => t.name === name)),
    templates, sending_enabled: false,
  });
});