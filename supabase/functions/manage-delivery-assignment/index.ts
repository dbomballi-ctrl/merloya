import "jsr:@supabase/functions-js/edge-runtime.d.ts";
declare const EdgeRuntime: { waitUntil: (promise: Promise<unknown>) => void };
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": Deno.env.get("APP_ORIGIN") ?? "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

function scheduleWhatsAppDispatch() {
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  const url = Deno.env.get("SUPABASE_URL") ?? "";
  if (!serviceKey || !url) return;
  const task = fetch(`${url}/functions/v1/whatsapp-outbox-worker`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${serviceKey}`,
      apikey: serviceKey,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({ action: "process", limit: 10 }),
    signal: AbortSignal.timeout(15000),
  }).then(async (response) => {
    if (!response.ok) console.error("WhatsApp outbox worker returned", response.status);
  }).catch((error) => console.error("WhatsApp outbox dispatch failed", error));
  EdgeRuntime.waitUntil(task);
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const auth = req.headers.get("Authorization");
  if (!auth) return json({ error: "No autenticado." }, 401);

  const url = Deno.env.get("SUPABASE_URL")!;
  const anon = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: auth } } });
  const { data: { user } } = await anon.auth.getUser();
  if (!user) return json({ error: "Sesión inválida." }, 401);
  const db = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);

  try {
    const { data: profile, error: profileError } = await db.from("profiles").select("role").eq("id", user.id).single();
    if (profileError || !profile) return json({ error: "Perfil inexistente." }, 403);
    const body = await req.json();

    if (body.action === "assign") {
      if (profile.role !== "admin") return json({ error: "Solo administración puede asignar repartidores." }, 403);
      const orderId = String(body.order_id ?? "");
      const courierId = String(body.courier_id ?? "");
      if (!orderId || !courierId) return json({ error: "Falta el pedido o el repartidor." }, 400);

      const { data: assignment, error } = await db.rpc("assign_merlo_delivery_atomic", {
        p_order_id: orderId,
        p_courier_id: courierId,
        p_actor_id: user.id,
      });
      if (error) {
        if (error.message?.includes("ORDER_NOT_FOUND")) return json({ error: "Pedido inexistente." }, 404);
        if (error.message?.includes("ASSIGNMENT_FORBIDDEN")) return json({ error: "Solo administración puede asignar repartidores." }, 403);
        if (error.message?.includes("ORDER_NOT_ASSIGNABLE")) return json({ error: "El pedido no está disponible para asignación." }, 409);
        if (error.message?.includes("COURIER_NOT_ELIGIBLE")) return json({ error: "La cuenta seleccionada no es un repartidor habilitado." }, 400);
        if (error.message?.includes("MERCHANTS_NOT_READY")) return json({ error: "Todos los comercios deben marcar sus pedidos como listos para reparto." }, 409);
        if (error.message?.includes("DELIVERY_ALREADY_STARTED")) return json({ error: "El pedido ya fue retirado o entregado y no puede reasignarse." }, 409);
        if (error.message?.includes("DELIVERY_ALREADY_ASSIGNED")) return json({ error: "El pedido ya tiene otro repartidor asignado." }, 409);
        throw error;
      }
      scheduleWhatsAppDispatch();
      return json({ success: true, assignment });

    }

    if (body.action === "update_status") {
      if (profile.role !== "repartidor") return json({ error: "Solo el repartidor asignado puede actualizar la entrega." }, 403);
      const orderId = String(body.order_id ?? "");
      const nextStatus = String(body.status ?? "");
      if (!orderId || !["picked_up", "delivered"].includes(nextStatus)) return json({ error: "Estado de entrega inválido." }, 400);
      const { data: updated, error: updateError } = await db.rpc("update_merlo_delivery_status", {
        p_order_id: orderId, p_next_status: nextStatus, p_actor_id: user.id,
      });
      if (updateError) {
        if (updateError.message?.includes("DELIVERY_STATUS_CONFLICT")) {
          return json({ error: "La entrega cambió de estado o la transición no está permitida." }, 409);
        }
        if (updateError.message?.includes("DELIVERY_UPDATE_FORBIDDEN") ||
            updateError.message?.includes("DELIVERY_ASSIGNMENT_NOT_OWNED")) {
          return json({ error: "No tenés permiso para actualizar esta entrega." }, 403);
        }
        throw updateError;
      }
      if (nextStatus === "delivered") {
        const { error: merchantOrderError } = await db.from("merchant_orders")
          .update({ status: "delivered" }).eq("order_id", orderId).eq("status", "dispatched");
        if (merchantOrderError) throw merchantOrderError;
      }
      scheduleWhatsAppDispatch();
      return json({ success: true, assignment: updated });
    }

    return json({ error: "Acción desconocida." }, 400);
  } catch (error) {
    console.error(error);
    return json({ error: error instanceof Error ? error.message : "No se pudo actualizar la entrega." }, 500);
  }
});
