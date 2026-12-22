import Stripe from "npm:stripe@23.2.0";
export const priceId="price_1UpOZt2NveJaOROFFs9xoYO7";
export const productId="prod_Vr6n97zIDuOhLg";
export const origin="https://requestflow-live-preview.requestflow-demo.pages.dev";
export const uuid=/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
export const objectId=v=>typeof v==="string"?v:v?.id||null;
export function stripeClient(){
 const key=Deno.env.get("STRIPE_TEST_API_KEY");
 if(!key?.startsWith("rk_test_"))throw Error("Sandbox restricted key required");
 return new Stripe(key,{apiVersion:"2026-11-18.endive",httpClient:Stripe.createFetchHttpClient(),maxNetworkRetries:1,timeout:10000});
}
export const cryptoProvider=()=>Stripe.createSubtleCryptoProvider();
export function webhookSecret(){
 const s=Deno.env.get("STRIPE_TEST_WEBHOOK_SECRET");
 if(!s?.startsWith("whsec_"))throw Error("Webhook secret missing");
 return s;
}
export function supabaseService(){
 const url=Deno.env.get("SUPABASE_URL");
 const current=Deno.env.get("SUPABASE_SECRET_KEYS");
 const modern=current?JSON.parse(current).default:undefined;
 const key=modern||Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
 if(!key||!url)throw Error("Service unavailable");
 const auth=modern?{apikey:key}:{apikey:key,authorization:"Bearer "+key};
 return async(name,params)=>{
  const r=await fetch(url+"/rest/v1/rpc/"+name,{method:"POST",headers:{...auth,"Content-Type":"application/json"},body:JSON.stringify(params),signal:AbortSignal.timeout(10000)});
  if(!r.ok)throw Error("Database operation failed");
  return r.json();
 };
}
export async function verifiedUser(authorization){
 if(!authorization?.startsWith("Bearer ")||authorization.length>8192)return null;
 const url=Deno.env.get("SUPABASE_URL"),keys=Deno.env.get("SUPABASE_PUBLISHABLE_KEYS");
 const key=keys?JSON.parse(keys).default:Deno.env.get("SUPABASE_ANON_KEY");
 if(!url||!key)return null;
 const r=await fetch(url+"/auth/v1/user",{headers:{authorization,apikey:key},signal:AbortSignal.timeout(10000)});
 if(!r.ok)return null;
 const u=await r.json();
 return u.role==="authenticated"&&!u.is_anonymous&&u.email_confirmed_at&&uuid.test(u.id||"")?u:null;
}
export async function verifyPrice(stripe){
 const p=await stripe.prices.retrieve(priceId);
 if(p.livemode!==false||!p.active||objectId(p.product)!==productId||p.unit_amount!==2900||p.currency!=="usd"||p.recurring?.interval!=="month"||p.recurring?.interval_count!==1)throw Error("Test price mismatch");
}
