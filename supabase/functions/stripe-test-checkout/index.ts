import {stripeClient,webhookSecret,supabaseService,verifiedUser,verifyPrice,objectId,priceId,origin} from "../_shared/stripe-test.ts";
const headers={"Access-Control-Allow-Origin":origin,"Access-Control-Allow-Methods":"POST, OPTIONS","Access-Control-Allow-Headers":"authorization, apikey, content-type","Content-Type":"application/json","Cache-Control":"no-store","Vary":"Origin"};
const reply=(status,body)=>new Response(JSON.stringify(body),{status,headers});
Deno.serve(async req=>{
 if(req.headers.get("origin")&&req.headers.get("origin")!==origin)return reply(403,{error:"Origin not permitted."});
 if(req.method==="OPTIONS")return new Response(null,{status:204,headers});
 if(req.method!=="POST")return reply(405,{error:"Method not allowed."});
 try{
  const u=await verifiedUser(req.headers.get("authorization"));
  if(!u)return reply(401,{error:"Sign in with your verified test account."});
  const stripe=stripeClient();
  await verifyPrice(stripe);
  // Connection checks never create a customer or session.
  const mode=new URL(req.url).searchParams.get("action");
  if(mode==="check"){let webhookConfigured=true;try{webhookSecret()}catch{webhookConfigured=false}return reply(200,{connected:true,webhookConfigured});}
  if(mode!=="checkout")return reply(400,{error:"Invalid operation."});
  try{webhookSecret()}catch{return reply(409,{error:"Webhook signing secret must be configured before checkout."})}
  const rpc=supabaseService();
  const a=await rpc("prepare_stripe_test_customer",{p_owner:u.id});
  if(!a)return reply(409,{error:"Customer creation needs review before retrying."});
  let customer=a.customer_id;
  if(!customer){
   const c=await stripe.customers.create({email:a.email,metadata:{duetandem_test_owner:u.id}},{idempotencyKey:"dt-test-customer-"+a.customer_op});
   if(c.livemode!==false||!/^cus_/.test(c.id))throw Error("Sandbox customer mismatch");
   customer=c.id;
   if(!await rpc("attach_stripe_test_customer",{p_owner:u.id,p_op:a.customer_op,p_customer:customer}))throw Error("Customer mapping unavailable");
  }
  const op=await rpc("prepare_stripe_test_checkout",{p_owner:u.id});
  if(!op)return reply(409,{error:"Checkout needs review before retrying."});
  if(op.subscribed)return reply(409,{error:"This test account already has a subscription. Refresh the billing status."});
  let session;
  if(op.session_id){session=await stripe.checkout.sessions.retrieve(op.session_id);}
  else{
   session=await stripe.checkout.sessions.create({
    mode:"subscription",customer:customer,client_reference_id:op.checkout_op,
    line_items:[{price:priceId,quantity:1}],managed_payments:{enabled:true},
    subscription_data:{metadata:{duetandem_test_checkout:op.checkout_op}},
    integration_identifier:"duetandem_test_xqnjrtav",
    success_url:origin+"/app/?billing=returned",cancel_url:origin+"/app/?billing=canceled",
   },{idempotencyKey:"dt-test-checkout-"+op.checkout_op});
  }
  if(session.livemode!==false||objectId(session.customer)!==customer||session.client_reference_id!==op.checkout_op||!/^cs_test_/.test(session.id))throw Error("Checkout mapping mismatch");
  if(!await rpc("attach_stripe_test_checkout",{p_owner:u.id,p_op:op.checkout_op,p_session:session.id}))throw Error("Checkout mapping unavailable");
  if(session.status!=="open"||!session.url)return reply(409,{error:"The existing test checkout is no longer open. Refresh billing status; expired sessions require review."});
  const link=new URL(session.url);
  if(link.protocol!=="https:"||link.hostname!=="checkout.stripe.com")throw Error("Unexpected checkout URL");
  return reply(200,{url:session.url});
 }catch{return reply(503,{error:"Stripe test connection or checkout could not be confirmed. Verify the restricted test key and retry."});}
});
