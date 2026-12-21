'use strict';
const $=s=>document.querySelector(s);
let db,token=window.location.hash.slice(1),inProgress=false;
function message(text){$('#request-message').textContent=text}
function show(data){
 if(!data){$('#request-details').hidden=true;message('This link is invalid, expired, or revoked. Ask the business owner for a new link.');return}
 message('');$('#request-details').hidden=false;
 $('#business').textContent=data.business_name;$('#title').textContent=data.title;
 $('#greeting').textContent='Hello, '+data.recipient_name+'.';
 $('#due-date').textContent=data.due_date;$('#instructions').textContent=data.instructions||'No additional instructions.';
 const s=data.status==='completed'?'Completed':data.status==='submitted'?'Submitted':'Pending';
 $('#request-status').textContent=s;$('#request-status').className='pill '+s;
 const canConfirm=data.status==='pending'&&data.completion_requirement==='recipient_submission_owner_approval';
 $('#confirm-section').hidden=!canConfirm;
 $('#review').textContent=data.status==='completed'?'The business owner has completed this request.':data.status==='submitted'?'Your confirmation was received and is awaiting owner review.':canConfirm?'':'The business owner will confirm completion.';
}
async function refresh(){
 const r=await db.rpc('recipient_request',{p_token:token});if(r.error)throw r.error;show(r.data);
}
$('#attest').addEventListener('change',()=>$('#confirm').disabled=!$('#attest').checked||inProgress);
$('#confirm').addEventListener('click',async()=>{
 if(inProgress||!$('#attest').checked)return;
 inProgress=true;$('#confirm').disabled=true;
 try{const r=await db.rpc('confirm_recipient_request',{p_token:token});if(r.error)throw r.error;await refresh();if(!r.data&&!$('#confirm-section').hidden)message('Confirmation could not be saved. Please try again.')}
 catch{message('We could not connect. Refresh the page before trying again.')}
 finally{inProgress=false;$('#confirm').disabled=!$('#attest').checked}
});
(async()=>{
 if(!/^[0-9a-f]{64}$/.test(token)){show(null);return}
 try{
 const cfg=window.REQUESTFLOW_CONFIG;
 db=window.supabase.createClient(cfg.url,cfg.publishableKey,{auth:{persistSession:false,autoRefreshToken:false,detectSessionInUrl:false,storageKey:'requestflow-recipient-anon'}});
 await refresh();
 }catch{message('We could not load this request. Check your connection and try again.')}
})();
