import { corsHeaders } from "../_shared/cors.ts";
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
declare const EdgeRuntime: { waitUntil: (promise: Promise<unknown>) => void };
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
function scheduleWhatsAppDispatch() {
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  const url = Deno.env.get("SUPABASE_URL") ?? "";
  if (!serviceKey || !url) return;
  const task = fetch(`${url}/functions/v1/whatsapp-outbox-worker`, {
    method: "POST",
    headers: { Authorization: `Bearer ${serviceKey}`, apikey: serviceKey, "Content-Type": "application/json" },
    body: JSON.stringify({ action: "process", limit: 10 }),
    signal: AbortSignal.timeout(60000),
  }).then(async (response) => {
    if (!response.ok) console.error("WhatsApp outbox worker returned", response.status);
  }).catch((error) => console.error("WhatsApp outbox dispatch failed", error));
  EdgeRuntime.waitUntil(task);
}
Deno.serve(async(req)=>{
  const cors = corsHeaders(req);
  const json=(body:unknown,status=200)=>new Response(JSON.stringify(body),{status,headers:{...cors,"Content-Type":"application/json"}});
  if(req.method==="OPTIONS")return new Response("ok",{headers:cors});
  if(req.method!=="POST")return json({error:"Method not allowed"},405);
  const auth=req.headers.get("Authorization");if(!auth)return json({error:"No autenticado."},401);
  const url=Deno.env.get("SUPABASE_URL")!;
  const userClient=createClient(url,Deno.env.get("SUPABASE_ANON_KEY")!,{global:{headers:{Authorization:auth}}});
  const {data:{user}}=await userClient.auth.getUser();if(!user)return json({error:"Sesión inválida."},401);
  const db=createClient(url,Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const {data:profile}=await db.from("profiles").select("role").eq("id",user.id).maybeSingle();
  if(!profile||!["comercio","admin"].includes(profile.role))return json({error:"No tenés permisos para gestionar pedidos."},403);
  try{
    const body=await req.json();
    if(body.action==="list"){
      let query=db.from("merchant_orders").select("id,order_id,merchant_id,status,subtotal,shipping_fee,shipping_settled_at,shipping_settlement_proof_path,delivery_address_snapshot,merchant_name_snapshot,created_at,orders!inner(id,status,fulfillment_type,is_demo,closed_at,delivery_address,delivery_zone,customer_phone,total_amount,created_at),order_items(id,product_name_snapshot,unit_price,quantity,line_total),transfer_payments(payee_type,merchant_id,amount,status)").order("created_at",{ascending:false}).limit(100);
      if(profile.role==="comercio")query=query.eq("merchant_id",user.id);
      const {data,error}=await query;if(error)throw error;
      const orders=(data??[]).map(({transfer_payments:payments,shipping_settlement_proof_path:proofPath,...row})=>{
        const parent=Array.isArray(row.orders)?row.orders[0]:row.orders;
        const shipping=Number(row.shipping_fee);
        const expected=Math.round((Number(row.subtotal)+shipping)*100);
        const due=parent?.fulfillment_type==="delivery" && !parent.is_demo
          && parent.status==="delivered" && row.status==="delivered" && shipping>0
          && !payments.some(p=>p.payee_type==="merlo_ya")
          && payments.some(p=>p.payee_type==="merchant" && p.merchant_id===row.merchant_id
            && p.status==="verified" && Math.round(Number(p.amount)*100)===expected);
        return {...row,orders:parent,shipping_settlement_due:due&&!row.shipping_settled_at,has_shipping_settlement_proof:!!proofPath};
      });
      let settlement_alias=null;
      if(profile.role==="comercio" && orders.some(o=>o.shipping_settlement_due)){
        const {data:platform,error:aliasError}=await db.from("platform_settings")
          .select("alias").eq("id",true).maybeSingle();
        if(aliasError)throw aliasError;
        settlement_alias=platform?.alias?.trim()||null;
      }
      if(profile.role==="admin"){
        const candidates=[...new Set(orders.filter(o=>o.orders?.status==="awaiting_transfers").map(o=>o.order_id))];
        if(candidates.length){
          const {data:payments,error:paymentsError}=await db.from("transfer_payments")
            .select("order_id,status").in("order_id",candidates);
          if(paymentsError)throw paymentsError;
          const unpaid=new Set((payments??[]).map(p=>p.order_id));
          for(const payment of payments??[]){
            if(payment.status!=="awaiting_transfer")unpaid.delete(payment.order_id);
          }
          return json({success:true,orders:orders.map(o=>({...o,can_cancel_unpaid:unpaid.has(o.order_id)})),settlement_alias});
        }
      }
      return json({success:true,orders,settlement_alias});
    }
    if(body.action==="view_shipping_settlement_proof"){
      const id=String(body.merchant_order_id??"");
      if(!/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(id))return json({error:"Pedido inválido."},400);
      let proofQuery=db.from("merchant_orders").select("shipping_settlement_proof_path").eq("id",id);
      if(profile.role==="comercio")proofQuery=proofQuery.eq("merchant_id",user.id);
      const {data:row,error}=await proofQuery.maybeSingle();
      if(error)throw error;
      if(!row?.shipping_settlement_proof_path)return json({error:"Comprobante no disponible."},404);
      const {data:signed,error:signedError}=await db.storage.from("payment-proofs").createSignedUrl(row.shipping_settlement_proof_path,60);
      if(signedError)throw signedError;
      return json({success:true,proof_url:signed.signedUrl});
    }
    if(body.action==="confirm_shipping_settlement"){
      if(profile.role!=="comercio")return json({error:"Solo el comercio puede confirmar la transferencia."},403);
      const id=String(body.merchant_order_id??"");
      if(!/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(id))return json({error:"Pedido inválido."},400);
      const path=typeof body.storage_path==="string"?body.storage_path:"";
      if(!path)return json({error:"Adjuntá el comprobante de la transferencia."},400);
      const {data,error}=await db.rpc("confirm_merlo_shipping_settlement",{_merchant_order_id:id,_actor_id:user.id,_proof_path:path});
      if(error?.code==="42501")return json({error:"No podés confirmar el envío de otro comercio."},403);
      if(error?.message?.includes("SETTLEMENT_PROOF_REQUIRED"))return json({error:"El comprobante no existe o no es válido. Volvé a adjuntarlo."},400);
      if(error?.code==="22023")return json({error:"Este pedido todavía no está disponible para liquidar."},409);
      if(error)throw error;
      return json({success:true,settlement:data});
    }
    if(body.action==="cancel_unpaid_order"){
      if(profile.role!=="admin")return json({error:"Solo administración puede cancelar este pedido."},403);
      const id=String(body.order_id??"");
      if(!/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(id))return json({error:"Pedido inválido."},400);
      const {data,error}=await db.rpc("cancel_merlo_unpaid_order",{_order_id:id,_actor_id:user.id});
      if(error?.code==="42501")return json({error:"No tenés permisos para cancelar este pedido."},403);
      if(error?.code==="P0002")return json({error:"Pedido inexistente."},404);
      if(error?.code==="22023")return json({error:"Solo podés cancelar pedidos sin comprobantes, pagos ni reparto asignado."},409);
      if(error)throw error;
      return json({success:true,order:data});
    }
    if(body.action==="update_status"){
      const id=String(body.merchant_order_id??"");
      const next=String(body.status??"");
      if(!id||!["preparing","dispatched","delivered","cancelled"].includes(next))return json({error:"Estado inválido."},400);
      const {data:row,error:fetchError}=await db.from("merchant_orders").select("id,merchant_id,status,order_id,orders!inner(status,fulfillment_type)").eq("id",id).maybeSingle();
      if(fetchError||!row)return json({error:"Pedido inexistente."},404);
      if(profile.role==="comercio"&&row.merchant_id!==user.id)return json({error:"No podés modificar pedidos de otro comercio."},403);
      const parent=(row as any).orders;
      if(parent.status!=="confirmed")return json({error:"El pedido debe tener todos los pagos confirmados antes de prepararlo."},409);
      const allowed:Record<string,string[]>={confirmed:["preparing","cancelled"],preparing:parent.fulfillment_type==="pickup"?["delivered","cancelled"]:["dispatched","cancelled"],dispatched:[]};
      if(!(allowed[row.status]??[]).includes(next))return json({error:"Ese cambio de estado no está permitido."},409);
      if(next==="delivered"&&parent.fulfillment_type!=="pickup")return json({error:"Las entregas a domicilio las finaliza el repartidor asignado."},409);
      const {data:updated,error}=await db.from("merchant_orders").update({status:next}).eq("id",id).eq("status",row.status).select("id,status").maybeSingle();
      if(error)throw error;if(!updated)return json({error:"El pedido cambió de estado. Actualizá la pantalla."},409);
      if(next==="dispatched")scheduleWhatsAppDispatch();
      return json({success:true,merchant_order:updated});
    }
    return json({error:"Acción desconocida."},400);
  }catch(error){console.error(error);return json({error:error instanceof Error?error.message:"No se pudo actualizar el pedido."},500)}
});
