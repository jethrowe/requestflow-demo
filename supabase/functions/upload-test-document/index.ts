// Token-authorized, restricted fictional document preview. No public storage writes.
const origin="https://requestflow-live-preview.requestflow-demo.pages.dev";
const headers={"Access-Control-Allow-Origin":origin,"Access-Control-Allow-Methods":"POST, OPTIONS","Access-Control-Allow-Headers":"apikey, content-type, x-request-token","Cache-Control":"no-store","Vary":"Origin"};
const reply=(status,body)=>new Response(JSON.stringify(body),{status,headers:{...headers,"Content-Type":"application/json"}});
const max=5242880;
const signatures={"application/pdf":[37,80,68,70,45],"image/png":[137,80,78,71,13,10,26,10],"image/jpeg":[255,216,255]};
Deno.serve(async req=>{
 if(req.method==="OPTIONS")return new Response(null,{status:204,headers});
 if(req.method!=="POST")return reply(405,{error:"Method not allowed."});
 const token=req.headers.get("x-request-token")||"";
 const type=req.headers.get("content-type")||"";
 if(!/^[0-9a-f]{64}$/.test(token))return reply(401,{error:"Invalid request link."});
 if(!Object.hasOwn(signatures,type))return reply(415,{error:"Choose a PDF, JPEG, or PNG file."});
 const stated=Number(req.headers.get("content-length")||0);
 if(stated>max)return reply(413,{error:"The file exceeds 5 MB."});
 let reservation,rpc;
 try{
  const url=Deno.env.get("SUPABASE_URL");
  const keys=Deno.env.get("SUPABASE_SECRET_KEYS");
  const modern=keys?JSON.parse(keys).default:undefined;
  const service=modern||Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if(!url||!service)return reply(503,{error:"Upload service unavailable."});
  const auth=modern?{apikey:service}:{apikey:service,authorization:"Bearer "+service};
  rpc=async(name,params)=>{
   const r=await fetch(url+"/rest/v1/rpc/"+name,{method:"POST",headers:{...auth,"Content-Type":"application/json"},body:JSON.stringify(params),signal:AbortSignal.timeout(10000)});
   if(!r.ok)throw Error("Database operation failed");
   return await r.json();
  };
  // Verify token and preview eligibility before processing potentially large body.
  const lookup=await rpc("recipient_request",{p_token:token});
  if(!lookup?.upload_allowed)return reply(403,{error:"This link is not eligible for test uploads."});
  if(!req.body)return reply(400,{error:"Choose a file."});
  const reader=req.body.getReader();let size=0;const chunks=[];
  try{
   while(true){const {done,value}=await reader.read();if(done)break;size+=value.length;
    if(size>max){await reader.cancel();return reply(413,{error:"The file exceeds 5 MB."});}chunks.push(value);}
  }finally{reader.releaseLock();}
  const bytes=new Uint8Array(size);let offset=0;
  for(const chunk of chunks){bytes.set(chunk,offset);offset+=chunk.length;}
  if(!signatures[type].every((v,i)=>bytes[i]===v))return reply(415,{error:"The file contents do not match the selected format."});
  reservation=await rpc("reserve_test_document",{p_token:token,p_type:type,p_size:size});
  if(!reservation)return reply(409,{error:"Upload unavailable. Check the request or test upload limits."});
  if(!/^[0-9a-f-]{36}\/[0-9a-f-]{36}\/[0-9a-f-]{36}\.(pdf|jpg|png)$/.test(reservation.path))throw Error("Invalid storage path");
  const uploaded=await fetch(url+"/storage/v1/object/request-documents/"+reservation.path,{method:"POST",headers:{...auth,"Content-Type":type,"x-upsert":"false","cache-control":"no-store"},body:bytes,signal:AbortSignal.timeout(25000)});
  if(!uploaded.ok)throw Error("Storage operation failed");
  if(await rpc("finish_test_document",{p_id:reservation.id,p_token:token})!==true)throw Error("Request changed");
  return reply(200,{submitted:true});
 }catch{
  // Never delete an object after an ambiguous finalization: it might already be submitted.
  // Failed reservations/files remain inaccessible and require admin cleanup through Storage.
  if(reservation?.id&&rpc){try{await rpc("fail_test_document",{p_id:reservation.id});}catch{}}
  return reply(503,{error:"Upload could not be confirmed. Refresh the request before trying again."});
 }
});
