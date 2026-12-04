import pg from "pg";
import { randomUUID, createHash } from "node:crypto";

const { Client } = pg;
const connectionString = process.env.TEST_DATABASE_URL
  ?? "postgresql://postgres:postgres@127.0.0.1:54322/postgres";
const concurrency = 40;
const admin = new Client({ connectionString });
const clients = [];
const orderIds = new Set();
const customerIds = [];
const independentKeys = [];
let merchantId = null;
let merchantOrderId = randomUUID();
const idempotencyKey = randomUUID();
const fingerprint = createHash("sha256").update(randomUUID()).digest("hex");

try {
  await admin.connect();
  const fixture = await admin.query(`
    select p.id as merchant_id, pr.id as product_id, pr.nombre, pr.precio
    from public.profiles p
    join public.products pr on pr.comercio_id = p.id
    where p.role = 'comercio' and p.is_demo = true
      and pr.is_demo = true
    order by p.created_at, pr.created_at
    limit 1
  `);
  if (!fixture.rowCount) throw new Error("Demo merchant/product fixture is missing");
  const product = fixture.rows[0];
  merchantId = product.merchant_id;
  const price = Number(product.precio);

  const order = {
    customer_id: merchantId,
    fulfillment_type: "pickup",
    delivery_address: "Retiro en comercio (test concurrente)",
    subtotal: price,
    shipping_total: 0,
    total_amount: price,
    status: "confirmed",
    is_demo: true,
  };
  const merchantOrders = [{
    id: merchantOrderId,
    merchant_id: merchantId,
    subtotal: price,
    route_distance_km: 0,
    shipping_fee: 0,
    delivery_rate_tier_id: null,
    delivery_address_snapshot: "Retiro en comercio",
    merchant_name_snapshot: "Comercio demo",
  }];
  const orderItems = [{
    merchant_order_id: merchantOrderId,
    product_id: product.product_id,
    product_name_snapshot: product.nombre,
    unit_price: price,
    quantity: 1,
  }];

  const concurrentClients = Array.from({ length: concurrency }, () => new Client({ connectionString }));
  clients.push(...concurrentClients);
  const connections = await Promise.allSettled(concurrentClients.map((client) => client.connect()));
  const failedConnection = connections.find((result) => result.status === "rejected");
  if (failedConnection) throw failedConnection.reason;

  const requests = concurrentClients.map(async (client) => {
    const result = await client.query(
      `select public.create_merlo_transfer_order(
        $1::uuid, $2::text, $3::jsonb, $4::jsonb, $5::jsonb, '[]'::jsonb
      ) as result`,
      [idempotencyKey, fingerprint, JSON.stringify(order),
       JSON.stringify(merchantOrders), JSON.stringify(orderItems)],
    );
    return result.rows[0].result;
  });

  const settled = await Promise.allSettled(requests);
  const results = settled.filter((item) => item.status === "fulfilled").map((item) => item.value);
  for (const result of results) orderIds.add(result.order_id);
  const failed = settled.filter((item) => item.status === "rejected");
  if (failed.length) throw new Error(`${failed.length} concurrent checkout request(s) failed: ${String(failed[0].reason)}`);
  const ids = new Set(results.map((result) => result.order_id));
  const creators = results.filter((result) => result.replayed === false).length;
  const replays = results.filter((result) => result.replayed === true).length;
  if (ids.size !== 1 || creators !== 1 || replays !== concurrency - 1) {
    throw new Error(`Idempotency race: ids=${ids.size}, creators=${creators}, replays=${replays}`);
  }
  const orderId = results[0].order_id;

  const counts = await admin.query(`
    select
      (select count(*)::int from public.orders where id=$1) as orders,
      (select count(*)::int from public.merchant_orders where order_id=$1) as merchant_orders,
      (select count(*)::int from public.order_items oi join public.merchant_orders mo on mo.id=oi.merchant_order_id where mo.order_id=$1) as items,
      (select count(*)::int from public.transfer_payments where order_id=$1) as transfers,
      (select count(*)::int from public.whatsapp_event_outbox where order_id=$1) as whatsapp_events
  `, [orderId]);
  const row = counts.rows[0];
  if (row.orders !== 1 || row.merchant_orders !== 1 || row.items !== 1
      || row.transfers !== 0 || row.whatsapp_events !== 0) {
    throw new Error("Concurrent checkout produced inconsistent or non-demo side effects: " + JSON.stringify(row));
  }
  // Use separate connections to submit every customer's checkout in the same burst.
  for (let i = 0; i < concurrency; i++) {
    const customerId = randomUUID();
    customerIds.push(customerId);
    independentKeys.push({ customerId, key: randomUUID() });
  }
  await admin.query(`
    insert into auth.users (
      id,aud,role,email,encrypted_password,email_confirmed_at,
      raw_app_meta_data,raw_user_meta_data,created_at,updated_at
    )
    select x.id,'authenticated','authenticated',
      'ci-customer-'||replace(x.id::text,'-','')||'@merloya.test',
      '',now(),'{}'::jsonb,
      jsonb_build_object('nombre','Cliente CI'),now(),now()
    from unnest($1::uuid[]) as x(id)
  `, [customerIds]);
  await admin.query(
    "update public.profiles set is_demo=true where id=any($1::uuid[])",
    [customerIds],
  );
  const customerFixture = await admin.query(
    "select count(*)::int as count from public.profiles where id=any($1::uuid[]) and role='usuario' and is_demo=true",
    [customerIds],
  );
  if (customerFixture.rows[0]?.count !== concurrency) {
    throw new Error("Could not create isolated demo customer profiles for concurrency test");
  }

  const independentRequests = independentKeys.map(async ({ customerId, key }, index) => {
    const client = concurrentClients[index];
    const independentMerchantOrderId = randomUUID();
    const independentFingerprint = createHash("sha256").update(randomUUID()).digest("hex");
    const independentOrder = { ...order, customer_id: customerId };
    const independentMerchantOrders = [{
      ...merchantOrders[0],
      id: independentMerchantOrderId,
    }];
    const independentItems = [{
      ...orderItems[0],
      merchant_order_id: independentMerchantOrderId,
    }];
    const result = await client.query(
      `select public.create_merlo_transfer_order(
        $1::uuid,$2::text,$3::jsonb,$4::jsonb,$5::jsonb,'[]'::jsonb
      ) as result`,
      [key,independentFingerprint,JSON.stringify(independentOrder),
       JSON.stringify(independentMerchantOrders),JSON.stringify(independentItems)],
    );
    return result.rows[0].result;
  });

  const independentSettled = await Promise.allSettled(independentRequests);
  const independentResults = independentSettled
    .filter((item) => item.status === "fulfilled").map((item) => item.value);
  const independentFailed = independentSettled.filter((item) => item.status === "rejected");
  if (independentFailed.length) {
    throw new Error(`${independentFailed.length} independent customer checkout(s) failed: ${String(independentFailed[0].reason)}`);
  }
  const independentOrderIds = independentResults.map((result) => result.order_id);
  independentOrderIds.forEach((id) => orderIds.add(id));
  if (new Set(independentOrderIds).size !== concurrency
      || independentResults.some((result) => result.replayed !== false)) {
    throw new Error(`Independent customer checkouts did not create ${concurrency} distinct orders`);
  }
  const independentCounts = await admin.query(`
    select
      count(*)::int as orders,
      (select count(*)::int from public.merchant_orders where order_id=any($1::uuid[])) as merchant_orders,
      (select count(*)::int from public.order_items oi join public.merchant_orders mo on mo.id=oi.merchant_order_id where mo.order_id=any($1::uuid[])) as items,
      (select count(*)::int from public.transfer_payments where order_id=any($1::uuid[])) as transfers,
      (select count(*)::int from public.whatsapp_event_outbox where order_id=any($1::uuid[])) as whatsapp_events
    from public.orders where id=any($1::uuid[])
  `, [independentOrderIds]);
  const independentRow = independentCounts.rows[0];
  if (independentRow.orders !== concurrency || independentRow.merchant_orders !== concurrency
      || independentRow.items !== concurrency || independentRow.transfers !== 0
      || independentRow.whatsapp_events !== 0) {
    throw new Error("Concurrent independent checkouts produced inconsistent side effects: " + JSON.stringify(independentRow));
  }

  // Verify two independent payment reviews cannot leave the aggregate order state stale.
  const paymentIds = [randomUUID(), randomUUID()];
  await admin.query(`
    insert into public.transfer_payments(
      id,order_id,merchant_order_id,payee_type,merchant_id,amount,destination_snapshot,status
    ) values
      ($1,$3,$4,'merchant',$5,1,'{"alias":"demo"}'::jsonb,'proof_submitted'),
      ($2,$3,$4,'merlo_ya',null,1,'{"alias":"demo"}'::jsonb,'proof_submitted')
  `, [paymentIds[0],paymentIds[1],orderId,merchantOrderId,merchantId]);

  const reviewResults = await Promise.all(paymentIds.map(async (paymentId) => {
    const client = new Client({ connectionString });
    clients.push(client);
    await client.connect();
    await client.query("begin");
    try {
      const result = await client.query(
        "update public.transfer_payments set status='verified' where id=$1",
        [paymentId],
      );
      await client.query("select pg_sleep(0.15)");
      await client.query("commit");
      return result;
    } catch (error) {
      await client.query("rollback");
      throw error;
    }
  }));
  if (reviewResults.some((result) => result.rowCount !== 1)) {
    throw new Error("One of the concurrent payment reviews did not update exactly one transfer");
  }

  const aggregate = await admin.query(`
    select o.status as order_status, mo.status as merchant_status
    from public.orders o
    join public.merchant_orders mo on mo.order_id=o.id
    where o.id=$1
  `, [orderId]);
  if (aggregate.rows[0]?.order_status !== "confirmed"
      || aggregate.rows[0]?.merchant_status !== "confirmed") {
    throw new Error("Concurrent payment reviews left a stale aggregate state: " + JSON.stringify(aggregate.rows[0]));
  }
  // Verify multiple notification workers claim disjoint outbox rows.
  const eventIds = Array.from({ length: concurrency }, () => randomUUID());
  await admin.query(`
    insert into public.whatsapp_event_outbox(id,event_key,event_type,order_id,source_id,payload)
    select x.id,'ci-claim:'||x.id::text,'order_created',$1,$1,'{}'::jsonb
    from unnest($2::uuid[]) as x(id)
  `, [orderId,eventIds]);

  const claims = await Promise.allSettled(concurrentClients.map(async (client) => {
    await client.query("begin");
    try {
      const result = await client.query(
        "select id from public.claim_whatsapp_outbox_batch(1)",
      );
      await client.query("select pg_sleep(0.15)");
      await client.query("commit");
      return result.rows.map((row) => row.id);
    } catch (error) {
      await client.query("rollback");
      throw error;
    }
  }));
  const failedClaim = claims.find((result) => result.status === "rejected");
  if (failedClaim) throw failedClaim.reason;
  const claimedIds = claims.filter((result) => result.status === "fulfilled").flatMap((result) => result.value);
  if (claimedIds.length !== concurrency || new Set(claimedIds).size !== concurrency
      || eventIds.some((id) => !claimedIds.includes(id))) {
    throw new Error(`Outbox workers did not claim ${concurrency} distinct events: ${claimedIds.length} returned`);
  }
  const claimState = await admin.query(`
    select count(*)::int as processing,
           count(*) filter (where attempts=1)::int as first_attempts
    from public.whatsapp_event_outbox
    where id=any($1::uuid[])
  `, [eventIds]);
  if (claimState.rows[0]?.processing !== concurrency
      || claimState.rows[0]?.first_attempts !== concurrency) {
    throw new Error("Outbox claim state is inconsistent: " + JSON.stringify(claimState.rows[0]));
  }

  console.log(`PASS: ${concurrency} idempotent retries, ${concurrency} independent customer checkouts, concurrent payment aggregation, and ${concurrency} disjoint outbox claims.`);
} finally {
  await Promise.allSettled(clients.map((client) => client.end()));
  if ((orderIds.size || customerIds.length) && merchantId) {
    await admin.query("begin");
    try {
      await admin.query("delete from public.checkout_idempotency where customer_id=$1 and idempotency_key=$2", [merchantId, idempotencyKey]);
      if (customerIds.length) {
        await admin.query("delete from public.checkout_idempotency where customer_id=any($1::uuid[])", [customerIds]);
      }
      for (const orderId of orderIds) {
        await admin.query("delete from public.whatsapp_event_outbox where order_id=$1", [orderId]);
        await admin.query("delete from public.delivery_assignments where order_id=$1", [orderId]);
        await admin.query("delete from public.transfer_payments where order_id=$1", [orderId]);
        await admin.query("delete from public.order_items where merchant_order_id in (select id from public.merchant_orders where order_id=$1)", [orderId]);
        await admin.query("delete from public.merchant_orders where order_id=$1", [orderId]);
        await admin.query("delete from public.orders where id=$1", [orderId]);
      }
      if (customerIds.length) {
        await admin.query("delete from auth.users where id=any($1::uuid[])", [customerIds]);
      }
      await admin.query("commit");
    } catch (error) {
      await admin.query("rollback");
      throw error;
    }
  }
  await admin.end();
}
