import {stripeClient,webhookSecret,cryptoProvider,supabaseService,objectId,priceId,productId} from "../_shared/stripe-test.ts";
const reply=(status,body)=>new Response(JSON.stringify(body),{status,headers:{"Content-Type":"application/json","Cache-Control":"no-store"}});
const types=new Set(["checkout.session.completed","checkout.session.async_payment_succeeded","checkout.session.async_payment_failed","checkout.session.expired","customer.subscription.created","customer.subscription.updated","customer.subscription.deleted","customer.subscription.paused","customer.subscription.resumed","invoice.paid","invoice.payment_failed","charge.refunded","charge.dispute.created","radar.early_fraud_warning.created"]);
const riskTypes=new Set(["charge.refunded","charge.dispute.created","radar.early_fraud_warning.created"]);
async function rawBody(req){
 if(!req.body||Number(req.headers.get("content-length")||0)>1048576)throw Error("Invalid body");
 const reader=req.body.getReader();let size=0;const parts=[];
 try{while(true){const {done,value}=await reader.read();if(done)break;size+=value.length;if(size>1048576){await reader.cancel();throw Error("Too large")}parts.push(value);}}finally{reader.releaseLock()}
 const bytes=new Uint8Array(size);let offset=0;for(const part of parts){bytes.set(part,offset);offset+=part.length}
 return new TextDecoder().decode(bytes);
}
Deno.serve(async req=>{
 if(req.method!=="POST")return reply(405,{error:"Method not allowed"});
 const signature=req.headers.get("stripe-signature");
 if(!signature||signature.length>8192)return reply(400,{error:"Missing signature"});
 let stripe,event;
 try{stripe=stripeClient();event=await stripe.webhooks.constructEventAsync(await rawBody(req),signature,webhookSecret(),300,cryptoProvider());}catch{return reply(400,{error:"Signature or configuration invalid"})}
 if(event.livemode!==false)return reply(400,{error:"Live event refused"});
 if(!types.has(event.type))return reply(200,{ignored:true});
 let claim,rpc;
 try{
  const obj=event.data.object;
  let customer=objectId(obj.customer), subId=null, session=null;
  const risk=riskTypes.has(event.type);
  if(risk&&!customer){const charge=await stripe.charges.retrieve(objectId(obj.charge));if(charge.livemode!==false)throw Error("Live charge");customer=objectId(charge.customer)}
  if(!customer)return reply(200,{ignored:true});
  rpc=supabaseService();claim=await rpc("claim_stripe_test_event",{p_customer:customer,p_event:event.id});
  if(!claim)return reply(503,{retry:true});
  if(claim.ignore)return reply(200,{ignored:true});
  // A delayed event about a prior terminal checkout must not replace the current
  // subscription. Risk events still place the owner on hold, even after re-enrollment.
  const history=Array.isArray(claim.archived)?claim.archived:[];
  const eventSub=event.type.startsWith("customer.subscription.")?obj.id:event.type.startsWith("invoice.")?objectId(obj.parent?.subscription_details?.subscription||obj.subscription):null;
  const oldEvent=!risk&&history.some(h=>(event.type.startsWith("checkout.session.")&&h.session_id===obj.id)||(eventSub&&h.subscription_id===eventSub));
  if(oldEvent){
   const saved=await rpc("finish_stripe_test_event_with_period",{p_owner:claim.owner,p_nonce:claim.nonce,p_event:event.id,p_type:event.type,p_session:null,p_checkout_status:null,p_subscription:null,p_status:null,p_paid:null,p_risk:false,p_paid_through:null});
   if(!saved)throw Error("Could not record prior checkout event");
   return reply(200,{received:true,prior_attempt:true});
  }

  if(event.type.startsWith("checkout.session.")){
   session=await stripe.checkout.sessions.retrieve(obj.id);
   if(session.livemode!==false||session.mode!=="subscription"||objectId(session.customer)!==customer||session.client_reference_id!==claim.checkout_op||(claim.checkout_session_id&&claim.checkout_session_id!==session.id))throw Error("Session ownership mismatch");
   subId=objectId(session.subscription);
  }else if(event.type.startsWith("customer.subscription.")){subId=obj.id}
  else if(event.type.startsWith("invoice.")){subId=objectId(obj.parent?.subscription_details?.subscription||obj.subscription)}
  else if(risk){subId=claim.subscription_id;}
  if(!subId&&claim.subscription_id)subId=claim.subscription_id;
  let status=null,paid=null,paidThrough=null;
  if(subId){
   const sub=await stripe.subscriptions.retrieve(subId,{expand:["latest_invoice"]});
   const items=sub.items?.data||[];
   if(sub.livemode!==false||objectId(sub.customer)!==customer||sub.metadata?.duetandem_test_checkout!==claim.checkout_op||items.length!==1||items[0].quantity!==1||items[0].price.id!==priceId||objectId(items[0].price.product)!==productId||(claim.subscription_id&&claim.subscription_id!==sub.id))throw Error("Subscription ownership/price mismatch");
   status=sub.status;let invoice=sub.latest_invoice;
   if(typeof invoice==="string")invoice=await stripe.invoices.retrieve(invoice);
   if(invoice&&invoice.livemode!==false)throw Error("Live invoice refused");
   const item=items[0];
   if(invoice&& (objectId(invoice.customer)!==customer||objectId(invoice.parent?.subscription_details?.subscription||invoice.subscription)!==sub.id))throw Error("Invoice ownership mismatch");
   const start=item.current_period_start,end=item.current_period_end;
   const line=invoice?.lines?.data?.find(l=>l.livemode===false&&l.parent?.type==="subscription_item_details"&&l.parent.subscription_item_details?.proration===false&&objectId(l.parent.subscription_item_details.subscription_item)===item.id&&objectId(l.parent.subscription_item_details.subscription)===sub.id&&objectId(l.pricing?.price_details?.price)===priceId&&objectId(l.pricing?.price_details?.product)===productId&&l.quantity===1&&l.period?.start===start&&l.period?.end===end);
   paid=invoice?.status==="paid"&&invoice?.lines?.has_more===false&&!!line&&Number.isSafeInteger(start)&&Number.isSafeInteger(end)&&end>start;
   if(paid)paidThrough=new Date(end*1000).toISOString();
  }
  const saved=await rpc("finish_stripe_test_event_with_period",{p_owner:claim.owner,p_nonce:claim.nonce,p_event:event.id,p_type:event.type,p_session:session?.id||null,p_checkout_status:session?.status||null,p_subscription:subId,p_status:status,p_paid:paid,p_risk:risk,p_paid_through:paidThrough});
  if(!saved)throw Error("Could not reconcile event");
  return reply(200,{received:true});
 }catch{
  if(claim?.nonce&&rpc){try{await rpc("release_stripe_test_event",{p_owner:claim.owner,p_nonce:claim.nonce})}catch{}}
  return reply(503,{retry:true});
 }
});
