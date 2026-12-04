import { corsHeaders } from "../_shared/cors.ts";
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
declare const EdgeRuntime: { waitUntil: (promise: Promise<unknown>) => void };
import { createClient } from "npm:@supabase/supabase-js@2";

const WABA_ID = "3074696092882561";
const PHONE_NUMBER_ID = "1461961246998351";
const GRAPH_VERSION = "v27.0";
const GRAPH_BASE = `https://graph.facebook.com/${GRAPH_VERSION}`;
const TEMPLATE_VARIABLES: Record<string, number> = {
  merloya_pago_cliente: 6,
  merloya_pago_comercio: 8,
  merloya_listo_asignar: 6,
  merloya_repartidor_asignado: 9,
  merloya_en_camino: 5,
  merloya_entregado: 3,
  merloya_entregado_comercio: 4,
};

type OutboxEvent = {
  id: string;
  event_type: string;
  order_id: string;
  source_id: string;
  payload: Record<string, unknown>;
  attempts: number;
};

type PreparedMessage = {
  phone: string;
  template: string;
  parameters: string[];
};

const money = (value: unknown) => new Intl.NumberFormat("es-AR", {
  style: "currency", currency: "ARS", maximumFractionDigits: 0,
}).format(Number(value ?? 0));

const clean = (value: unknown, fallback = "No informado") => {
  const text = String(value ?? "").trim();
  return text || fallback;
};

const firstText = (...values: unknown[]) =>
  values.map((value) => String(value ?? "").trim()).find(Boolean) ?? "";

const normalizePhone = (value: unknown) => {
  let digits = String(value ?? "").replace(/\D/g, "");
  if (digits.startsWith("00")) digits = digits.slice(2);
  if (!digits) return "";
  if (digits.startsWith("54")) return digits;
  if (digits.startsWith("0")) digits = digits.slice(1);
  return "54" + digits;
};

const profileName = (profile: any, fallback: string) =>
  clean(firstText(profile?.full_name, profile?.nombre), fallback);

function detailForSuborder(suborder: any, items: any[]) {
  const lines = items
    .filter((item) => item.merchant_order_id === suborder.id)
    .map((item) => `${item.quantity} x ${item.product_name_snapshot} (${money(item.line_total ?? Number(item.unit_price) * Number(item.quantity))})`);
  const subtotal = Number(suborder.subtotal ?? 0);
  const shipping = Number(suborder.shipping_fee ?? 0);
  return [
    lines.length ? lines.join("; ") : "Productos del pedido",
    `Subtotal: ${money(subtotal)}`,
    `Envío: ${money(shipping)}`,
    `Total: ${money(subtotal + shipping)}`,
  ].join(". ");
}

function detailForOrder(suborders: any[], items: any[]) {
  const lines = suborders.flatMap((suborder) => items
    .filter((item) => item.merchant_order_id === suborder.id)
    .map((item) => `${item.quantity} x ${item.product_name_snapshot}`));
  const subtotal = suborders.reduce((sum, row) => sum + Number(row.subtotal ?? 0), 0);
  const shipping = suborders.reduce((sum, row) => sum + Number(row.shipping_fee ?? 0), 0);
  return [
    lines.length ? lines.join("; ") : "Productos del pedido",
    `Subtotal: ${money(subtotal)}`,
    `Envío: ${money(shipping)}`,
    `Total: ${money(subtotal + shipping)}`,
  ].join(". ");
}

async function loadOrderContext(db: any, event: OutboxEvent) {
  const { data: order, error: orderError } = await db.from("orders")
    .select("id,public_code,customer_id,customer_phone,delivery_address,fulfillment_type,subtotal,shipping_total,total_amount,is_demo")
    .eq("id", event.order_id).single();
  if (orderError || !order) throw new Error("No se encontró el pedido asociado al evento.");
  if (order.is_demo === true) return { skip: "demo_order" };

  const { data: suborders, error: suborderError } = await db.from("merchant_orders")
    .select("id,merchant_id,subtotal,shipping_fee,delivery_address_snapshot,merchant_name_snapshot")
    .eq("order_id", order.id);
  if (suborderError) throw suborderError;
  const merchantRows = suborders ?? [];
  const suborderIds = merchantRows.map((row: any) => row.id);
  const merchantIds = [...new Set(merchantRows.map((row: any) => row.merchant_id))];
  const profileIds = [...new Set([order.customer_id, ...merchantIds, event.payload.courier_id].filter(Boolean))];

  const [{ data: items, error: itemsError }, { data: profiles, error: profilesError }] = await Promise.all([
    suborderIds.length
      ? db.from("order_items").select("merchant_order_id,product_name_snapshot,unit_price,quantity,line_total").in("merchant_order_id", suborderIds)
      : Promise.resolve({ data: [], error: null }),
    profileIds.length
      ? db.from("profiles").select("id,nombre,full_name,whatsapp,phone,domicilio,address,role").in("id", profileIds)
      : Promise.resolve({ data: [], error: null }),
  ]);
  if (itemsError) throw itemsError;
  if (profilesError) throw profilesError;

  const profileMap = new Map<string, any>((profiles ?? []).map((profile: any) => [profile.id, profile]));
  const customer = profileMap.get(order.customer_id);
  const courier = event.payload.courier_id ? profileMap.get(String(event.payload.courier_id)) : null;
  const allMerchantNames = merchantRows.map((row: any) => clean(row.merchant_name_snapshot, profileName(profileMap.get(row.merchant_id), "Comercio")));
  const merchantNames = [...new Set(allMerchantNames)].join(", ") || "Comercios Merlo Ya";
  const pickupAddresses = merchantRows.map((row: any) => {
    const merchant = profileMap.get(row.merchant_id);
    return `${clean(row.merchant_name_snapshot, profileName(merchant, "Comercio"))}: ${clean(merchant?.domicilio || merchant?.address, "Dirección no informada")}`;
  }).join(" | ");
  const orderCode = clean(order.public_code, `MY-${String(order.id).replace(/-/g, "").slice(0, 8).toUpperCase()}`);
  const trackingUrl = `https://merloya.com/pedido/${orderCode}`;
  const fulfillment = order.fulfillment_type === "pickup" ? "Retiro" : "Delivery";
  const customerName = profileName(customer, "Cliente");
  const customerPhone = normalizePhone(firstText(order.customer_phone, customer?.whatsapp, customer?.phone));
  const deliveryAddress = clean(order.delivery_address, "Dirección de entrega no informada");

  return {
    order, suborders: merchantRows, items: items ?? [], profileMap, customer, courier,
    merchantNames, pickupAddresses, orderCode, trackingUrl, fulfillment,
    customerName, customerPhone, deliveryAddress,
  };
}

async function prepareMessage(db: any, event: OutboxEvent): Promise<PreparedMessage | { skip: string }> {
  const ctx: any = await loadOrderContext(db, event);
  if (ctx.skip) return { skip: ctx.skip };

  const payload = event.payload ?? {};
  const recipientType = String(payload.recipient_type ?? "");
  const suborder = ctx.suborders.find((row: any) => row.id === payload.merchant_order_id)
    ?? ctx.suborders.find((row: any) => row.merchant_id === payload.merchant_id)
    ?? ctx.suborders[0];
  const merchant = suborder ? ctx.profileMap.get(suborder.merchant_id) : null;
  const merchantName = clean(suborder?.merchant_name_snapshot, profileName(merchant, "Comercio"));
  const orderDetail = suborder ? detailForSuborder(suborder, ctx.items) : detailForOrder(ctx.suborders, ctx.items);
  const fullOrderDetail = detailForOrder(ctx.suborders, ctx.items);
  const courierName = profileName(ctx.courier, "Repartidor");

  switch (event.event_type) {
    case "payment_proof_submitted": {
      if (recipientType === "customer") {
        return {
          phone: ctx.customerPhone,
          template: "merloya_pago_cliente",
          parameters: [ctx.customerName, ctx.orderCode, merchantName, orderDetail, ctx.fulfillment, ctx.trackingUrl],
        };
      }
      if (recipientType === "merchant" && merchant) {
        const { data: proof } = await db.from("payment_proofs")
          .select("operation_number").eq("id", payload.proof_id).maybeSingle();
        return {
          phone: normalizePhone(firstText(merchant.whatsapp, merchant.phone)),
          template: "merloya_pago_comercio",
          parameters: [
            ctx.orderCode, merchantName, ctx.customerName,
            normalizePhone(firstText(ctx.order.customer_phone, ctx.customer?.whatsapp, ctx.customer?.phone)),
            orderDetail, ctx.fulfillment, clean(proof?.operation_number, "No informado"),
            "https://merloya.com/",
          ],
        };
      }
      return { skip: "unsupported_payment_recipient" };
    }
    case "all_merchants_ready": {
      if (recipientType !== "admin") return { skip: "unsupported_ready_recipient" };
      const { data: admins, error } = await db.from("profiles")
        .select("id,whatsapp,phone").eq("role", "admin");
      if (error) throw error;
      const admin = (admins ?? []).find((profile: any) => normalizePhone(firstText(profile.whatsapp, profile.phone)));
      return {
        phone: normalizePhone(admin?.whatsapp || admin?.phone),
        template: "merloya_listo_asignar",
        parameters: [
          ctx.orderCode, ctx.merchantNames, ctx.pickupAddresses,
          ctx.deliveryAddress, ctx.customerName, "https://merloya.com/admin",
        ],
      };
    }
    case "courier_assigned": {
      if (recipientType !== "courier" || !ctx.courier) return { skip: "unsupported_courier_recipient" };
      return {
        phone: normalizePhone(firstText(ctx.courier.whatsapp, ctx.courier.phone)),
        template: "merloya_repartidor_asignado",
        parameters: [
          courierName, ctx.orderCode, ctx.merchantNames, ctx.pickupAddresses,
          ctx.customerName, ctx.customerPhone, ctx.deliveryAddress, fullOrderDetail,
          "https://merloya.com/",
        ],
      };
    }
    case "delivery_picked_up": {
      if (recipientType !== "customer") return { skip: "unsupported_pickup_recipient" };
      return {
        phone: ctx.customerPhone,
        template: "merloya_en_camino",
        parameters: [ctx.orderCode, ctx.merchantNames, ctx.deliveryAddress, courierName, ctx.trackingUrl],
      };
    }
    case "delivery_delivered": {
      if (recipientType === "customer") {
        return {
          phone: ctx.customerPhone,
          template: "merloya_entregado",
          parameters: [ctx.orderCode, ctx.merchantNames, ctx.deliveryAddress],
        };
      }
      if (recipientType === "merchant" && merchant && suborder) {
        if (ctx.order.fulfillment_type !== "delivery" || Number(suborder.shipping_fee) <= 0) {
          return { skip: "no_shipping_fee_to_settle" };
        }
        // Older orders may have billed shipping directly to the customer.
        const { data: customerShipping, error: paymentError } = await db.from("transfer_payments")
          .select("id")
          .eq("order_id", ctx.order.id)
          .eq("merchant_order_id", suborder.id)
          .eq("payee_type", "merlo_ya")
          .limit(1).maybeSingle();
        if (paymentError) throw paymentError;
        if (customerShipping) return { skip: "shipping_billed_to_customer" };

        const { data: merchantPayment, error: merchantPaymentError } = await db.from("transfer_payments")
          .select("amount")
          .eq("order_id", ctx.order.id)
          .eq("merchant_order_id", suborder.id)
          .eq("merchant_id", suborder.merchant_id)
          .eq("payee_type", "merchant")
          .eq("status", "verified")
          .maybeSingle();
        if (merchantPaymentError) throw merchantPaymentError;
        const expected = Number(suborder.subtotal) + Number(suborder.shipping_fee);
        if (!merchantPayment || Math.round(Number(merchantPayment.amount) * 100) !== Math.round(expected * 100)) {
          return { skip: "merchant_shipping_payment_not_verified" };
        }

        const { data: platform, error: platformError } = await db.from("platform_settings")
          .select("alias,account_holder").eq("id", true).maybeSingle();
        if (platformError) throw platformError;
        const alias = firstText(platform?.alias);
        if (!alias) throw new Error("Merlo Ya no tiene un alias de liquidación configurado.");
        return {
          phone: normalizePhone(firstText(merchant.whatsapp, merchant.phone)),
          template: "merloya_entregado_comercio",
          parameters: [
            ctx.orderCode, money(suborder.shipping_fee),
            alias,
            clean(platform?.account_holder, "Merlo Ya"),
          ],
        };
      }
      return { skip: "unsupported_delivery_recipient" };
    }
    default:
      return { skip: "no_template_for_event" };
  }
}

async function loadTemplates(token: string) {
  const response = await fetch(
    `${GRAPH_BASE}/${WABA_ID}/message_templates?fields=name,status,language,components&limit=100`,
    { headers: { Authorization: `Bearer ${token}` }, signal: AbortSignal.timeout(10000) },
  );
  const data = await response.json();
  if (!response.ok) throw new Error(data?.error?.message ?? "No se pudieron consultar las plantillas de Meta.");
  const map = new Map<string, any>();
  for (const template of data.data ?? []) {
    if (template.status !== "APPROVED") continue;
    const current = map.get(template.name);
    if (!current || template.language === "es_AR") map.set(template.name, template);
  }
  return map;
}

function assertTemplateParameters(template: any, templateName: string, parameters: string[]) {
  const expected = TEMPLATE_VARIABLES[templateName];
  if (expected === undefined || parameters.length !== expected) {
    throw new Error(`La plantilla ${templateName} requiere ${expected ?? "una cantidad no definida"} variables y el sistema preparó ${parameters.length}.`);
  }
  const serialized = JSON.stringify(template.components ?? []);
  const indices = [...serialized.matchAll(/\{\{(\d+)\}\}/g)].map((match) => Number(match[1]));
  const metaExpected = indices.length ? Math.max(...indices) : expected;
  if (metaExpected !== expected) {
    throw new Error(`La definición de Meta para ${templateName} cambió: se esperaban ${expected} variables y Meta informa ${metaExpected}.`);
  }
}

async function sendTemplate(token: string, to: string, templateName: string, parameters: string[], templates: Map<string, any>) {
  const template = templates.get(templateName);
  if (!template) throw new Error(`La plantilla ${templateName} no está aprobada en Meta.`);
  assertTemplateParameters(template, templateName, parameters);

  const response = await fetch(`${GRAPH_BASE}/${PHONE_NUMBER_ID}/messages`, {
    method: "POST",
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
    signal: AbortSignal.timeout(12000),
    body: JSON.stringify({
      messaging_product: "whatsapp",
      to,
      type: "template",
      template: {
        name: templateName,
        language: { code: template.language },
        components: [{
          type: "body",
          parameters: parameters.map((value) => ({ type: "text", text: String(value) })),
        }],
      },
    }),
  });
  const data = await response.json();
  if (!response.ok) throw new Error(data?.error?.message ?? "Meta rechazó el envío de WhatsApp.");
  const messageId = data?.messages?.[0]?.id;
  if (typeof messageId !== "string" || !messageId.trim()) {
    throw new Error("Meta did not return a WhatsApp message ID.");
  }
  return messageId;
}

async function updateEvent(db: any, event: OutboxEvent, values: Record<string, unknown>) {
  const { error } = await db.from("whatsapp_event_outbox").update(values).eq("id", event.id);
  if (error) throw error;
}

Deno.serve(async (req: Request) => {
  const cors = corsHeaders(req);
  const respond = (body: unknown, status = 200) => new Response(JSON.stringify(body), {
    status, headers: { ...cors, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return respond({ error: "Method not allowed" }, 405);

  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
  const whatsappToken = Deno.env.get("WHATSAPP_ACCESS_TOKEN") ?? "";
  if (!serviceKey || !supabaseUrl || !anonKey || !whatsappToken) {
    return respond({ error: "Server configuration incomplete" }, 503);
  }

  const authorization = req.headers.get("Authorization") ?? "";
  const db = createClient(supabaseUrl, serviceKey);
  const cronToken = req.headers.get("x-merloya-cron-token") ?? "";
  let isScheduled = false;
  if (cronToken) {
    const { data: cronAuthorized, error: cronAuthError } = await db.rpc(
      "verify_whatsapp_worker_cron_token",
      { p_token: cronToken },
    );
    if (cronAuthError || cronAuthorized !== true) {
      return respond({ error: "Invalid scheduler credentials" }, 401);
    }
    isScheduled = true;
  }

  const isServiceRole = authorization === `Bearer ${serviceKey}`;
  if (!isScheduled && !isServiceRole) {
    const jwt = authorization.startsWith("Bearer ") ? authorization.slice(7) : "";
    if (!jwt) return respond({ error: "Authentication required" }, 401);
    const authClient = createClient(supabaseUrl, anonKey, {
      global: { headers: { Authorization: `Bearer ${jwt}` } },
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const { data: userData, error: userError } = await authClient.auth.getUser(jwt);
    if (userError || !userData.user) return respond({ error: "Invalid session" }, 401);
    const { data: profile } = await db
      .from("profiles").select("role").eq("id", userData.user.id).maybeSingle();
    if (profile?.role !== "admin") return respond({ error: "Admin only" }, 403);
  }

  let body: { action?: string; limit?: number; remainingBatches?: number };
  try { body = await req.json(); } catch { return respond({ error: "Invalid JSON body" }, 400); }
  if (body.action !== "process") return respond({ error: "Action not supported" }, 400);

  const limit = Math.min(50, Math.max(1, Math.trunc(Number(body.limit) || 10)));
  const remainingBatches = Math.min(4, Math.max(0, Math.trunc(Number(body.remainingBatches ?? 4))));
  const { data: settings } = await db.from("whatsapp_dispatch_settings")
    .select("test_mode,allowed_recipients").eq("id", true).maybeSingle();
  const testMode = settings?.test_mode !== false;
  const allowlist = new Set((settings?.allowed_recipients ?? []).map(normalizePhone).filter(Boolean));

  const { data: events, error: claimError } = await db.rpc("claim_whatsapp_outbox_batch", { _batch_size: limit });
  if (claimError) return respond({ error: "Could not claim WhatsApp events", detail: claimError.message }, 500);

  const summary = { claimed: (events ?? []).length, sent: 0, skipped: 0, failed: 0 };
  let templates: Promise<Map<string, any>> | undefined;

  for (const event of (events ?? []) as OutboxEvent[]) {
    try {
      const prepared = await prepareMessage(db, event);
      if ("skip" in prepared) {
        await updateEvent(db, event, {
          status: "sent", processed_at: new Date().toISOString(),
          claimed_at: null, last_error: `SKIPPED:${prepared.skip}`,
        });
        summary.skipped++;
        continue;
      }
      const phone = normalizePhone(prepared.phone);
      if (!phone) {
        await updateEvent(db, event, {
          status: "failed", attempts: 8, claimed_at: null,
          last_error: "Recipient phone is missing; manual correction required.",
          next_attempt_at: new Date(Date.now() + 86400000).toISOString(),
        });
        summary.failed++;
        continue;
      }
      if (testMode && !allowlist.has(phone)) {
        await updateEvent(db, event, {
          status: "sent", processed_at: new Date().toISOString(),
          claimed_at: null, last_error: "SKIPPED:recipient_not_in_test_allowlist",
        });
        summary.skipped++;
        continue;
      }
      templates ??= loadTemplates(whatsappToken);
      // Meta registered these Argentine sandbox recipients without the mobile prefix.
      const recipient = testMode ? phone.replace(/^549(?=\d{10}$)/, "54") : phone;
      const messageId = await sendTemplate(whatsappToken, recipient, prepared.template, prepared.parameters, await templates);
      await updateEvent(db, event, {
        status: "sent", processed_at: new Date().toISOString(),
        claimed_at: null, last_error: null, provider_message_id: messageId,
      });
      summary.sent++;
    } catch (error) {
      const attempts = Number(event.attempts ?? 1);
      const delaySeconds = Math.min(3600, 60 * (2 ** Math.max(0, attempts - 1)));
      await updateEvent(db, event, {
        status: "failed", claimed_at: null,
        next_attempt_at: new Date(Date.now() + delaySeconds * 1000).toISOString(),
        last_error: String(error instanceof Error ? error.message : error).slice(0, 1000),
      });
      summary.failed++;
    }
  }

  if (summary.claimed === limit && remainingBatches > 0) {
    const drain = fetch(`${supabaseUrl}/functions/v1/whatsapp-outbox-worker`, {
      method: "POST",
      headers: { Authorization: `Bearer ${serviceKey}`, apikey: serviceKey, "Content-Type": "application/json" },
      body: JSON.stringify({ action: "process", limit, remainingBatches: remainingBatches - 1 }),
      signal: AbortSignal.timeout(60000),
    }).then(async (response) => {
      if (!response.ok) console.error("WhatsApp outbox continuation returned", response.status);
    }).catch((error) => console.error("WhatsApp outbox continuation failed", error));
    EdgeRuntime.waitUntil(drain);
  }

  return respond({ ok: true, ...summary, test_mode: testMode, allowed_recipient_count: allowlist.size });
});
