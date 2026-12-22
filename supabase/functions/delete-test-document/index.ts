// Owner-only, confirmed test document deletion. The server generates the Storage path.
const origin="https://requestflow-live-preview.requestflow-demo.pages.dev";
const headers={"Access-Control-Allow-Origin":origin,"Access-Control-Allow-Methods":"POST, OPTIONS","Access-Control-Allow-Headers":"authorization, apikey, content-type, x-client-info","Cache-Control":"no-store","Content-Type":"application/json","Vary":"Origin"};
const reply=(status,body)=>new Response(JSON.stringify(body),{status,headers});
const uuid=/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
Deno.serve(async req=>{
 if(req.headers.get("origin")&&req.headers.get("origin")!==origin)return reply(403,{error:"Origin not permitted."});
 if(req.method==="OPTIONS")return new Response(null,{status:204,headers});
 if(req.method!=="POST")return reply(405,{error:"Method not allowed."});
 const authorization=req.headers.get("authorization");
 if(!authorization?.startsWith("Bearer ")||authorization.length>8192)return reply(401,{error:"Sign in first."});
 try{
  const url=Deno.env.get("SUPABASE_URL");
  const published=Deno.env.get("SUPABASE_PUBLISHABLE_KEYS");
  const publicKey=published?JSON.parse(published).default:Deno.env.get("SUPABASE_ANON_KEY");
  const keys=Deno.env.get("SUPABASE_SECRET_KEYS");
  const modern=keys?JSON.parse(keys).default:undefined;
  const service=modern||Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if(!url||!publicKey||!service)return reply(503,{error:"Delete service unavailable."});
  const checked=await fetch(url+"/auth/v1/user",{headers:{authorization,apikey:publicKey},signal:AbortSignal.timeout(10000)});
  if(!checked.ok)return reply(401,{error:"Sign in again."});
  const user=await checked.json();
  if(user.role!=="authenticated"||user.is_anonymous||!user.email_confirmed_at||!uuid.test(user.id||""))return reply(403,{error:"Confirmed account required."});
  if(Number(req.headers.get("content-length")||0)>1024)return reply(413,{error:"Invalid request."});
  const reader=req.body?.getReader();if(!reader)return reply(400,{error:"Invalid request."});
  let size=0,parts=[];
  try{while(true){const {value,done}=await reader.read();if(done)break;size+=value.length;if(size>1024){await reader.cancel();return reply(413,{error:"Invalid request."});}parts.push(value);}}finally{reader.releaseLock();}
  const bytes=new Uint8Array(size);let off=0;for(const part of parts){bytes.set(part,off);off+=part.length;}
  let input;try{input=JSON.parse(new TextDecoder().decode(bytes));}catch{return reply(400,{error:"Invalid request."});}
  if(!uuid.test(input?.document_id||"")||input?.confirm!==true)return reply(400,{error:"Confirm the specific document first."});
  const auth=modern?{apikey:service}:{apikey:service,authorization:"Bearer "+service};
  const rpc=async(name,params)=>{
   const response=await fetch(url+"/rest/v1/rpc/"+name,{method:"POST",headers:{...auth,"Content-Type":"application/json"},body:JSON.stringify(params),signal:AbortSignal.timeout(10000)});
   if(!response.ok)throw Error("Database operation failed");
   return response.json();
  };
  const params={p_id:input.document_id,p_owner_id:user.id};
  const deletion=await rpc("begin_test_document_delete",params);
  if(!deletion)return reply(403,{error:"Document cannot be deleted. Approve or reject an active submission first."});
  if(deletion.deleted)return reply(200,{deleted:true});
  const p=deletion.path?.split("/");
  if(p?.length!==3||p[0]!==user.id||!uuid.test(p[1])||!new RegExp("^"+input.document_id+"\\.(pdf|jpg|png)$","i").test(p[2]))throw Error("Invalid storage path");
  // Storage API deletes the object itself; never delete storage.objects with SQL.
  const removed=await fetch(url+"/storage/v1/object/request-documents",{method:"DELETE",headers:{...auth,"Content-Type":"application/json"},body:JSON.stringify({prefixes:[deletion.path]}),signal:AbortSignal.timeout(25000)});
  if(!removed.ok)throw Error("Storage operation failed");
  if(await rpc("finish_test_document_delete",params)!==true)throw Error("Deletion not confirmed");
  return reply(200,{deleted:true});
 }catch{return reply(503,{error:"Deletion could not be confirmed. Refresh and use Retry deletion if available."});}
});
