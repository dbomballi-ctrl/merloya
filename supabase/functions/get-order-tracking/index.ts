import { createClient } from "npm:@supabase/supabase-js@2";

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

  const url = Deno.env.get("SUPABASE_URL") ?? "";
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  const authorization = req.headers.get("Authorization") ?? "";
  const jwt = authorization.startsWith("Bearer ") ? authorization.slice(7) : "";
  if (!url || !anonKey || !serviceKey || !jwt) return respond({ error: "Authentication required" }, 401);

  const auth = createClient(url, anonKey, {
    global: { headers: { Authorization: `Bearer ${jwt}` } },
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: userData, error: authError } = await auth.auth.getUser(jwt);
  if (authError || !userData.user) return respond({ error: "Invalid session" }, 401);

  let body: { public_code?: string };
  try { body = await req.json(); } catch { return respond({ error: "Invalid JSON body" }, 400); }
  const publicCode = String(body.public_code ?? "").trim().toUpperCase();
  if (!/^MY-[A-F0-9]{8}$/.test(publicCode)) return respond({ error: "Código de seguimiento inválido." }, 400);

  const db = createClient(url, serviceKey);
  const { data: order, error: orderError } = await db.from("orders")
    .select("id,public_code,status,fulfillment_type,delivery_address,total_amount,created_at")
    .eq("public_code", publicCode)
    .eq("customer_id", userData.user.id)
    .maybeSingle();
  if (orderError) return respond({ error: "No se pudo consultar el pedido." }, 500);
  if (!order) return respond({ error: "No encontramos ese pedido en tu cuenta." }, 404);

  const [{ data: merchantOrders, error: merchantError }, { data: assignment, error: assignmentError }] = await Promise.all([
    db.from("merchant_orders")
      .select("merchant_name_snapshot,status,subtotal,shipping_fee")
      .eq("order_id", order.id)
      .order("created_at", { ascending: true }),
    db.from("delivery_assignments")
      .select("courier_id,status,assigned_at")
      .eq("order_id", order.id)
      .maybeSingle(),
  ]);
  if (merchantError || assignmentError) return respond({ error: "No se pudo consultar el estado de entrega." }, 500);

  let courierName: string | null = null;
  if (assignment?.courier_id) {
    const { data: courier } = await db.from("profiles")
      .select("nombre,full_name")
      .eq("id", assignment.courier_id)
      .maybeSingle();
    courierName = String(courier?.full_name || courier?.nombre || "").trim() || null;
  }

  return respond({
    ok: true,
    order,
    merchants: (merchantOrders ?? []).map((row: any) => ({
      name: row.merchant_name_snapshot,
      status: row.status,
      subtotal: row.subtotal,
      shipping_fee: row.shipping_fee,
    })),
    delivery: assignment ? {
      status: assignment.status,
      assigned_at: assignment.assigned_at,
      courier_name: courierName,
    } : null,
  });
});
