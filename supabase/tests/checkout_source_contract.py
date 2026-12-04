from pathlib import Path

source = Path("supabase/functions/create-transfer-order/index.ts").read_text(encoding="utf-8")

required = {
    "admin accounts may use the customer checkout": '["usuario", "admin"].includes(customer.role)',
    "demo mode requires all products to be demo": "const allProductsAreDemo = products.every(p => p.is_demo === true)",
    "demo mode also requires all merchants to be demo": "const demoMode = allProductsAreDemo && [...merchantData.values()].every(x => x.merchant.is_demo === true)",
    "real payouts are gated behind non-demo mode": "if (!demoMode) {",
    "merchant transfer includes shipping": "const amountDue = part.subtotal + part.shipping;",
    "delivery payout account is checked only for real orders": 'if (fulfillmentType === "delivery") {\n        const { data: account }',
    "idempotency key is validated": "idempotencyKey",
    "server-side price is selected from products": '.select("id,comercio_id,nombre,precio,is_demo,publication_status")',
    "checkout calls the atomic idempotent RPC": 'db.rpc("create_merlo_transfer_order"',
    "route requests have an 8-second timeout": "AbortSignal.timeout(8000)",
    "multi-merchant routes are processed in batches of five": "offset += 5",
    "one checkout is capped at twenty merchant suborders": "grouped.size > 20",
}
missing = [label for label, needle in required.items() if needle not in source]
if missing:
    raise SystemExit("Checkout source contract failed: " + "; ".join(missing))

bank_guard = source.find("if (!demoMode) {")
merchant_bank_check = source.find("if (!bank || (!bank.cbu && !bank.alias))")
platform_bank_check = source.find("if (!account?.alias?.trim())")
if min(bank_guard, merchant_bank_check, platform_bank_check) < 0:
    raise SystemExit("Missing payout guard")
if merchant_bank_check < bank_guard or platform_bank_check < bank_guard:
    raise SystemExit("Real payout account checks must remain inside the non-demo guard")

frontend = Path("index.html").read_text(encoding="utf-8")
if "SUPABASE_SERVICE_ROLE_KEY" in frontend or "service_role" in frontend.lower():
    raise SystemExit("Service role credentials must never be present in the browser frontend")
frontend_required = {
    "admin users can see their own purchase history": "renderCustomerOrderHistory(user.id)",
    "admin purchase proof uploads are wired": "document.querySelectorAll('[data-proof]').forEach",
    "admin delivery assignment panel is rendered": "if(profile.role==='admin')await renderAdminDeliveryAssignments();",
    "admin courier management panel is rendered": "if(profile.role==='admin')await renderCourierManagement();",
}
missing_frontend = [label for label, needle in frontend_required.items() if needle not in frontend]
if missing_frontend:
    raise SystemExit("Frontend operations contract failed: " + "; ".join(missing_frontend))

whatsapp = Path("supabase/functions/notify-order-whatsapp/index.ts").read_text(encoding="utf-8")
whatsapp_required = {
    "WhatsApp template validation requires admin role": 'profile?.role !== "admin"',
    "WhatsApp function supports browser preflight": 'if (req.method === "OPTIONS")',
    "WhatsApp message sending remains disabled": "Message sending remains disabled.",
    "Meta template lookup has a timeout": "AbortSignal.timeout(10000)",
}
missing_whatsapp = [label for label, needle in whatsapp_required.items() if needle not in whatsapp]
if missing_whatsapp:
    raise SystemExit("WhatsApp safety contract failed: " + "; ".join(missing_whatsapp))

if "public_code: publicOrder?.public_code" not in source:
    raise SystemExit("Checkout must return the stable public order tracking code")
if 'href="/pedido/' not in frontend or "data.public_code" not in frontend:
    raise SystemExit("Checkout receipt must link to the authenticated order tracking route")

tracking = Path("supabase/functions/get-order-tracking/index.ts").read_text(encoding="utf-8")
if ".eq(\"customer_id\", userData.user.id)" not in tracking:
    raise SystemExit("Order tracking must enforce customer ownership")
if "get-order-tracking" not in frontend or "window.merloPendingOrderCode=match[1].toUpperCase()" not in frontend:
    raise SystemExit("WhatsApp order tracking links must open the authenticated tracking view")

worker = Path("supabase/functions/whatsapp-outbox-worker/index.ts").read_text(encoding="utf-8")
worker_required = {
    "WhatsApp worker accepts only admin, service-role, or Vault-authenticated scheduler calls": "const isServiceRole = authorization ===",
    "WhatsApp scheduler uses a Vault-backed token": '"verify_whatsapp_worker_cron_token"',
    "WhatsApp scheduler token is never accepted without database verification": 'req.headers.get("x-merloya-cron-token")',
    "WhatsApp test mode defaults to enabled": "const testMode = settings?.test_mode !== false",
    "WhatsApp test mode enforces the explicit recipient allowlist": "if (testMode && !allowlist.has(phone))",
    "WhatsApp worker checks Meta-approved templates": 'template.status !== "APPROVED"',
    "WhatsApp worker validates template variable counts": "assertTemplateParameters(template, templateName, parameters)",
    "WhatsApp worker persists Meta message IDs": "provider_message_id: messageId",
}
missing_worker = [label for label, needle in worker_required.items() if needle not in worker]
if missing_worker:
    raise SystemExit("WhatsApp worker safety contract failed: " + "; ".join(missing_worker))

proof = Path("supabase/functions/submit-transfer-proof/index.ts").read_text(encoding="utf-8")
if "p_operation_number: operationNumber || null" not in proof:
    raise SystemExit("Payment proof operation number must be persisted by the server")
if "operation-number-" not in frontend or "operation_number:" not in frontend:
    raise SystemExit("Checkout frontend must collect the optional transfer operation number")

delivery = Path("supabase/functions/manage-delivery-assignment/index.ts").read_text(encoding="utf-8")
if 'db.rpc("assign_merlo_delivery_atomic"' not in delivery:
    raise SystemExit("Delivery assignment must use the serialized database RPC")
if "scheduleWhatsAppDispatch();" not in delivery:
    raise SystemExit("Delivery lifecycle changes must trigger the WhatsApp outbox worker")

merchant_orders = Path("supabase/functions/manage-merchant-orders/index.ts").read_text(encoding="utf-8")
if 'if(next==="dispatched")scheduleWhatsAppDispatch();' not in merchant_orders:
    raise SystemExit("Merchant-ready transitions must trigger the WhatsApp outbox worker")
if "scheduleWhatsAppDispatch();" not in proof:
    raise SystemExit("Payment proof submission must trigger the WhatsApp outbox worker")

courier = Path("supabase/functions/manage-courier-profiles/index.ts").read_text(encoding="utf-8")
if 'db.rpc("manage_merlo_courier_role_atomic"' not in courier:
    raise SystemExit("Courier role changes must use the atomic database RPC")
if 'db.from("profiles").update({ role:' in courier:
    raise SystemExit("Courier role changes must not bypass the atomic database RPC")

print(f"Validated {len(required)} checkout backend contracts, {len(frontend_required)} frontend operations contracts, {len(whatsapp_required)} WhatsApp safety contracts, authenticated tracking, and atomic courier-role/dispatch contracts.")
