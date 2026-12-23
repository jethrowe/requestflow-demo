// Scheduled preview worker. Unauthenticated HTTP requests cannot cause sends:
// each call must present a short-lived, single-use challenge generated in Postgres.
// The claim RPC and finish RPC are restricted to the service role.
const reply = (status, body) => new Response(JSON.stringify(body), {
  status, headers: {"Content-Type":"application/json","Cache-Control":"no-store"},
});
Deno.serve(async (req) => {
  if (req.method !== "POST") return reply(405,{error:"Method not allowed"});
  const invocation = req.headers.get("x-scheduler-token") || "";
  if (!/^[0-9a-f]{64}$/.test(invocation)) return reply(401,{error:"Unauthorized"});
  let job;
  let rpc;
  try {
    const url=Deno.env.get("SUPABASE_URL");
    const currentKeys=Deno.env.get("SUPABASE_SECRET_KEYS");
    const modern=currentKeys ? JSON.parse(currentKeys).default : undefined;
    const service=modern || Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    const resend=Deno.env.get("RESEND_API_KEY");
    if (!url || !service || !resend) return reply(503,{error:"Service unavailable"});
    const authHeaders=modern ? {apikey:service} : {apikey:service,authorization:"Bearer "+service};
    rpc=async(name,body)=>{
      const r=await fetch(url+"/rest/v1/rpc/"+name,{method:"POST",headers:{...authHeaders,"Content-Type":"application/json"},body:JSON.stringify(body),signal:AbortSignal.timeout(10000)});
      if(!r.ok)throw Error("Database operation failed");
      return await r.json();
    };
    job=await rpc("claim_test_reminder",{p_invocation_token:invocation});
    if(!job)return reply(200,{processed:0});
    if(!/^[0-9a-f]{64}$/.test(job.token)||!job.attempt_id||!job.recipient_email)throw Error("Invalid job");
    const link="https://requestflow-live-preview.requestflow-demo.pages.dev/app/recipient.html#"+job.token;
    const subject=("DueTandem test reminder: "+job.title).replace(/[\r\n]/g," ").slice(0,220);
    const message=[
      "Hello "+job.recipient_name+",",
      "",
      job.business_name+" has a pending request: "+job.title+".",
      "Due date: "+job.due_date+".",
      "",
      "View the private request and respond:",
      link,
      "",
      "This is a restricted test reminder for an approved test address. No actual customers were contacted. Eligible document requests accept fictional test files only. No payments are collected. Open the private request to stop email reminders from this business.",
      "",
      "DueTandem",
    ].join("\n");
    let accepted=false,providerId=null,failure=null;
    try{
      const result=await fetch("https://api.resend.com/emails",{method:"POST",headers:{
        Authorization:"Bearer "+resend,"Content-Type":"application/json",
        "Idempotency-Key":"duetandem-reminder/"+job.attempt_id,
      },body:JSON.stringify({from:"DueTandem <requests@notify.duetandem.com>",to:[job.recipient_email],subject,text:message}),signal:AbortSignal.timeout(15000)});
      if(result.ok){const data=await result.json();accepted=typeof data.id==="string"&&data.id.length>0;providerId=accepted?data.id:null;failure=accepted?null:"provider outcome unknown";}
      else failure="provider HTTP "+result.status;
    }catch{failure="provider outcome unknown";}
    await rpc("finish_test_reminder",{p_attempt_id:job.attempt_id,p_accepted:accepted,p_provider_id:providerId,p_failure:failure});
    return reply(200,{processed:1,accepted});
  }catch {
    if(job?.attempt_id&&rpc){try{await rpc("finish_test_reminder",{p_attempt_id:job.attempt_id,p_accepted:false,p_provider_id:null,p_failure:"provider outcome unknown"});}catch{}}
    return reply(503,{error:"Worker could not complete processing"});
  }
});
