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
 const isDocument=['document_request','expiration_renewal'].includes(data.request_type);
 const canConfirm=!isDocument&&data.status==='pending'&&data.completion_requirement==='recipient_submission_owner_approval';
 $('#upload-section').hidden=!data.upload_allowed;
 $('#confirm-section').hidden=!canConfirm;
 $('#reminder-preference').hidden=!data.can_stop_reminders&&!data.reminders_opted_out;
 $('#stop-reminders').hidden=!!data.reminders_opted_out;
 $('#reminder-preference-text').textContent=data.reminders_opted_out?'Email reminders from this test business have been stopped. You can still respond to the request.':'You can stop future email reminders from this test business without closing the request.';
 $('#review').textContent=data.status==='completed'?'The business owner has completed this request.':data.status==='submitted'?'Your submission was received and is awaiting owner review.':data.upload_allowed?(data.rejection_note?'Owner review: '+data.rejection_note:''):canConfirm?'':isDocument&&data.completion_requirement==='recipient_submission_owner_approval'?'Document uploads are currently limited to test requests addressed to the verified account owner.':'The business owner will confirm completion.';
}
async function refresh(){
 const r=await db.rpc('recipient_request',{p_token:token});if(r.error)throw r.error;show(r.data);
}
$('#stop-reminders').addEventListener('click',async()=>{
 if(inProgress||!confirm('Stop future email reminders from this business to this address? You can still respond to the request.'))return;
 inProgress=true;$('#stop-reminders').disabled=true;
 try{const r=await db.rpc('stop_test_recipient_reminders',{p_token:token});if(r.error||!r.data)throw Error('Could not stop reminders');await refresh();}
 catch{message('Could not confirm that reminders were stopped. Please refresh and try again.');}
 finally{inProgress=false;$('#stop-reminders').disabled=false}
});
$('#attest').addEventListener('change',()=>$('#confirm').disabled=!$('#attest').checked||inProgress);
$('#confirm').addEventListener('click',async()=>{
 if(inProgress||!$('#attest').checked)return;
 inProgress=true;$('#confirm').disabled=true;
 try{const r=await db.rpc('confirm_recipient_request',{p_token:token});if(r.error)throw r.error;await refresh();if(!r.data&&!$('#confirm-section').hidden)message('Confirmation could not be saved. Please try again.')}
 catch{message('We could not connect. Refresh the page before trying again.')}
 finally{inProgress=false;$('#confirm').disabled=!$('#attest').checked}
});
function updateUploadButton(){ $('#upload').disabled=inProgress||!$('#document').files.length }
$('#document').addEventListener('change',updateUploadButton);
$('#upload').addEventListener('click',async()=>{
 const file=$('#document').files[0];if(inProgress||!file)return;
 if(!['application/pdf','image/jpeg','image/png'].includes(file.type)||file.size<1||file.size>5242880){message('Choose a PDF, JPEG or PNG no larger than 5 MB.');return}
 if(!confirm('Submit this fictional test document for owner review?'))return;
 inProgress=true;updateUploadButton();message('Uploading your test document…');
 try{
  const cfg=window.REQUESTFLOW_CONFIG;
  const r=await fetch(cfg.url+'/functions/v1/upload-test-document',{method:'POST',headers:{apikey:cfg.publishableKey,'Content-Type':file.type,'x-request-token':token},body:file});
  const result=await r.json();
  if(!r.ok||!result.submitted){message(result.error||'Upload could not be completed. Refresh before retrying.');return}
  $('#document').value='';await refresh();
 }catch{message('Upload could not be confirmed. Refresh the request before trying again.')}
 finally{inProgress=false;updateUploadButton()}
});
(async()=>{
 if(!/^[0-9a-f]{64}$/.test(token)){show(null);return}
 try{
 const cfg=window.REQUESTFLOW_CONFIG;
 db=window.supabase.createClient(cfg.url,cfg.publishableKey,{auth:{persistSession:false,autoRefreshToken:false,detectSessionInUrl:false,storageKey:'requestflow-recipient-anon'}});
 await refresh();
 }catch{message('We could not load this request. Check your connection and try again.')}
})();
