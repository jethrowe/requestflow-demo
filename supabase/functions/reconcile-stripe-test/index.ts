// Sandbox-only, read-only Stripe reconciliation. A one-use scheduled challenge
// is required; unsigned external calls cannot create a billing job.
import {stripeClient,supabaseService,objectId,priceId,productId} from "../_shared/stripe-test.ts";
const reply=(status,body)=>new Response(JSON.stringify(body),{status,headers:{"Content-Type":"application/json","Cache-Control":"no-store"}});
Deno.serve(async req=>{
 if(req.method!=="POST")return reply(405,{error:"Method not allowed"});
 const invocation=req.headers.get("x-scheduler-token")||"";
 if(!/^[0-9a-f]{64}$/.test(invocation))return reply(401,{error:"Unauthorized"});
 let claim,rpc;
 try{
  rpc=supabaseService();
  claim=await rpc("claim_stripe_test_reconciliation",{p_invocation_token:invocation});
  if(!claim)return reply(200,{processed:0});
  const stripe=stripeClient(),customer=claim.customer;
  let subId=claim.subscription_id,session=null;
  if(claim.checkout_session_id){
   session=await stripe.checkout.sessions.retrieve(claim.checkout_session_id);
   if(session.livemode!==false||session.mode!=="subscription"||objectId(session.customer)!==customer||session.client_reference_id!==claim.checkout_op||session.id!==claim.checkout_session_id)throw Error("Session ownership mismatch");
   const sessionSub=objectId(session.subscription);
   if(sessionSub&&subId&&sessionSub!==subId)throw Error("Session/subscription mismatch");
   subId=subId||sessionSub;
  }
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

  const saved=await rpc("finish_stripe_test_reconciliation",{p_owner:claim.owner,p_nonce:claim.nonce,p_session:session?.id||null,p_checkout_status:session?.status||null,p_subscription:subId||null,p_status:status,p_paid:paid,p_paid_through:paidThrough});
  if(!saved)throw Error("Could not reconcile test billing");
  return reply(200,{processed:1});
 }catch{
  if(claim?.nonce&&rpc){try{await rpc("release_stripe_test_event",{p_owner:claim.owner,p_nonce:claim.nonce})}catch{}}
  return reply(503,{error:"Could not reconcile test billing"});
 }
});
