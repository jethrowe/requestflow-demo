'use strict';
const $=s=>document.querySelector(s);
const types={approval:'Approval',document_request:'Document request',payment_reminder:'Payment reminder',task:'Task',expiration_renewal:'Expiration renewal',other:'Other'};
const recurrences={never:'Never',weekly:'Weekly',monthly:'Monthly',quarterly:'Quarterly',annually:'Annually'};
const requirements={owner_confirmation:'Owner confirmation',recipient_submission_owner_approval:'Recipient submission and owner approval'};
let db, user=null, profile=null, contacts=[], requests=[], activity=[], busy=false, generation=0, authMode=null, workspaceAccess=null;
const authMarker='duetandem_password_setup';
const el=(tag,text,cls)=>{const node=document.createElement(tag);if(text!==undefined)node.textContent=text;if(cls)node.className=cls;return node};
const append=(node,...children)=>{node.append(...children);return node};
const button=(label,fn,cls='outline')=>{const b=el('button',label,cls);b.type='button';b.addEventListener('click',fn);return b};
const clear=(node)=>node.replaceChildren();
const msg=(text='',success=false)=>{const n=$('#message');n.textContent=text;n.className=success?'success':''};
const err=(e)=>{console.error('DueTandem operation failed',e?.code||e?.name||'unknown');return e?.code==='42501'?'Access denied. Check your test subscription in Settings.':e?.code==='DOCUMENT_RETENTION'?'Delete all stored documents before deleting this request.':e?.code==='23505'?'A contact with that email already exists.':e?.code==='23503'?'This contact is in use by a request. Delete or reassign its requests first.':e?.code==='PGRST301'?'Your session has expired. Please sign in again.':'Unable to complete that action. Check your connection and try again.'};
function check(result){if(result.error)throw result.error;return result.data}
function today(){const tz=profile?.timezone||'America/Chicago';const parts=new Intl.DateTimeFormat('en-US',{year:'numeric',month:'2-digit',day:'2-digit',timeZone:tz}).formatToParts(new Date());return ['year','month','day'].map(k=>parts.find(p=>p.type===k).value).join('-')}
function isDocument(r){return ['document_request','expiration_renewal'].includes(r.request_type)}
function status(r){return r.status==='completed'?'Completed':r.status==='submitted'?'Submitted':r.due_date<today()?'Overdue':'Pending'}
function contactFor(r){return contacts.find(c=>c.id===r.contact_id)||{name:'Unknown contact',company:'',email:''}}
function page(name){document.querySelectorAll('.page').forEach(p=>p.hidden=p.id!==name);document.querySelectorAll('nav button').forEach(b=>{b.classList.toggle('active',b.dataset.page===name);b.setAttribute('aria-current',b.dataset.page===name?'page':'false')})}
function signedOut(){$('#billing-portal').hidden=true;$('#billing-portal-help').hidden=true;generation++;user=null;profile=null;contacts=[];requests=[];activity=[];workspaceAccess=null;$('#workspace').hidden=true;$('#logout').hidden=true;$('#account').textContent='';$('#login').hidden=false;$('#auth-flow').hidden=true;authMode=null;$('#modal').close();document.querySelectorAll('#request-list,#contact-list,#recent-activity,#activity-list,#stats').forEach(clear)}
async function load(){
  const token=++generation;
  const results=await Promise.all([
    db.from('business_profiles').select('business_name,timezone,default_reminder_days').maybeSingle(),
    db.from('contacts').select('id,name,company,email,created_at').order('name'),
    db.from('requests').select('id,contact_id,title,request_type,due_date,reminder_days,recurrence,escalation_days,completion_requirement,instructions,status,completed_at,created_at').order('created_at',{ascending:false}),
    db.from('request_activity').select('id,request_title,event_type,created_at').order('created_at',{ascending:false}).limit(100),
    db.rpc('get_test_workspace_access')
  ]);
  if(token!==generation||!user)return false;
  [profile,contacts,requests,activity]=results.slice(0,4).map(check);workspaceAccess=results[4].error?null:results[4].data;render();return true;
}
async function enter(authUser){
  user=authUser;$('#login').hidden=true;$('#account').textContent=authUser.email||'Signed in';$('#logout').hidden=false;$('#workspace').hidden=false;page('dashboard');
  try{if(await load()){if(!profile){page('settings');msg('First, enter your business name and save your settings.')}const billingReturn=new URLSearchParams(location.search).get('billing');if(billingReturn){page('settings');$('#billing-result').textContent=billingReturn==='returned'?'Returned from Stripe. Awaiting verified payment event.':billingReturn==='portal'?'Returned from the billing portal. Checking verified subscription status.':'Checkout canceled. No successful payment was confirmed.';history.replaceState(null,'',location.pathname);refreshBilling();}}}catch(e){msg(err(e))}
}
function empty(node,text){node.append(el('p',text,'empty'))}
function renderAccess(){
 const notice=$('#access-notice');notice.hidden=workspaceAccess?.allowed===true && !workspaceAccess?.developer_exempt;
 $('#access-title').textContent=workspaceAccess?.developer_exempt?'Original owner · developer test access':workspaceAccess===null?'Subscription status unavailable':'Activate your test subscription';
 $('#access-detail').textContent=workspaceAccess?.developer_exempt?'Your original workspace is available for testing, regardless of sandbox billing.':workspaceAccess===null?'Refresh billing status to verify access before creating or editing requests.':'Subscribe in Settings to unlock requests, contacts, links and reminders. Existing records can still be viewed and deleted.';
 $('#open-billing').hidden=workspaceAccess?.developer_exempt===true;
}
function gateFeature(){if(workspaceAccess?.allowed===true)return true;const m='An active, paid sandbox subscription is required. Open Settings to start checkout or refresh billing status.';if($('#modal').open)$('#modal-error').textContent=m;else{page('settings');refreshBilling();msg(m)}return false}
function render(){
  renderAccess();  $('#welcome').textContent=profile?.business_name||'Your business workspace';
  const sf=$('#settings-form');sf.business_name.value=profile?.business_name||'';sf.timezone.value=profile?.timezone||'America/Chicago';sf.default_reminder_days.value=profile?.default_reminder_days||3;
  renderRequests();renderContacts();renderActivity($('#recent-activity'),activity.slice(0,5));renderActivity($('#activity-list'),activity);
}
function renderRequests(){
 const stats=$('#stats');clear(stats);for(const label of ['Total requests','Pending','Overdue','Submitted','Completed'])stats.append(append(el('div',undefined,'card stat'),el('div',label,'label'),el('div',String(label==='Total requests'?requests.length:requests.filter(r=>status(r)===label).length),'value')));
 const list=$('#request-list');clear(list);const filter=$('#status-filter').value, q=$('#search').value.trim().toLowerCase();
 const visible=requests.filter(r=>{const c=contactFor(r);return(filter==='all'||status(r)===filter)&&[r.title,c.name,c.email,c.company,types[r.request_type]].some(v=>String(v||'').toLowerCase().includes(q))});
 if(!visible.length){empty(list,requests.length?'No matching requests.':'No requests yet. Add a contact, then create your first request.');return}
 list.append(append(el('div',undefined,'record record-head'),...['Request','Recipient','Due date','Status','Actions'].map(v=>el('div',v))));
 for(const r of visible){const c=contactFor(r),s=status(r);const actions=el('div',undefined,'actions');actions.append(button('View',()=>viewRequest(r)));if(r.status==='completed')actions.append(button('Reopen',()=>changeStatus(r,'pending')));else if(r.status==='submitted')actions.append(button(isDocument(r)?'Review':'Approve',()=>isDocument(r)?viewRequest(r):changeStatus(r,'completed'),'primary'));else if(r.completion_requirement==='owner_confirmation')actions.append(button('Complete',()=>changeStatus(r,'completed'),'primary'));
 list.append(append(el('div',undefined,'record'),append(el('div'),el('strong',r.title),el('small',types[r.request_type])),append(el('div'),el('strong',c.name),el('small',c.company)),append(el('div'),el('strong',r.due_date),el('small','Every '+r.reminder_days+' day'+(r.reminder_days===1?'':'s'))),append(el('div'),el('span',s,'pill '+s)),actions))}
}
function renderContacts(){const list=$('#contact-list');clear(list);if(!contacts.length){empty(list,'No contacts yet. Add a contact to start creating requests.');return}for(const c of contacts){list.append(append(el('div',undefined,'contact'),append(el('div'),el('strong',c.name),el('p',c.company,'muted small')),el('span',c.email),el('span',requests.filter(r=>r.contact_id===c.id).length+' request(s)','muted'),append(el('div',undefined,'actions'),button('Edit',()=>contactForm(c)),button('Delete',()=>deleteContact(c),'danger'))))}}
function renderActivity(node,events){clear(node);if(!events.length){empty(node,'No activity yet.');return}const labels={created:'Created request',updated:'Updated request',submitted:'Recipient submitted',completed:'Completed request',reopened:'Reopened request',deleted:'Deleted request'};for(const a of events)node.append(append(el('div',undefined,'event'),el('strong',(labels[a.event_type]||a.event_type)+' · '+a.request_title),el('div',new Date(a.created_at).toLocaleString('en-US',{timeZone:profile?.timezone||'America/Chicago'}),'muted small')))}
function modal(title,body){$('#modal-title').textContent=title;$('#modal-body').replaceChildren(body);$('#modal-error').textContent='';if(!$('#modal').open)$('#modal').showModal()}
function field(name,label,value='',opts={}){
 const l=el('label',label),n=el(opts.options?'select':opts.multiline?'textarea':'input');n.name=name;
 if(opts.options){for(const [val,txt] of Object.entries(opts.options)){const o=el('option',txt);o.value=val;n.append(o)}}else if(!opts.multiline){n.type=opts.type||'text'}
 for(const k of ['maxLength','min','max','placeholder','required'])if(opts[k]!==undefined)n[k]=opts[k];n.value=value??'';l.append(n);return l
}
function data(form){return Object.fromEntries(new FormData(form).entries())}
async function action(fn,{inside=false,close=false,success='Saved.'}={}){
 if(busy||!user)return;busy=true;document.querySelectorAll('button').forEach(b=>b.disabled=true);msg('');$('#modal-error').textContent='';
 try{await fn();if(await load()){if(close)$('#modal').close();msg(success,true)}}
 catch(e){if(inside&&$('#modal').open)$('#modal-error').textContent=err(e);else msg(err(e))}
 finally{busy=false;document.querySelectorAll('button').forEach(b=>b.disabled=false)}
}
function formModal(title,fields,save){const f=el('form');f.append(...fields);const submit=el('button','Save','primary');submit.type='submit';f.append(submit);f.addEventListener('submit',e=>{e.preventDefault();action(()=>save(data(f)),{inside:true,close:true})});modal(title,f)}
function contactForm(c=null){if(!gateFeature())return;formModal(c?'Edit contact':'Add contact',[
 field('name','Name',c?.name,{required:true,maxLength:150}),
 field('company','Company',c?.company,{maxLength:150}),
 field('email','Email',c?.email,{required:true,type:'email',maxLength:254})
],async d=>{d.name=d.name.trim();d.company=d.company.trim();d.email=d.email.trim().toLowerCase();check(await(c?db.from('contacts').update(d).eq('id',c.id):db.from('contacts').insert(d)))})}
function deleteContact(c){if(requests.some(r=>r.contact_id===c.id)){msg('This contact has requests. Delete or reassign those requests first.');return}if(confirm('Delete contact '+c.name+'?'))action(async()=>check(await db.from('contacts').delete().eq('id',c.id)),{success:'Contact deleted.'})}
function requestForm(r=null,repeat=false){
 if(!gateFeature())return;
 if(!profile){page('settings');msg('Save your business settings first.');return}
 if(!contacts.length){page('contacts');contactForm();return}
 const copy=repeat;const existing=r&&!copy;const due=copy?nextDate(r.due_date,r.recurrence):r?.due_date||today();
 const fields=[field('title','Request title',r?.title,{required:true,maxLength:200}),field('contact_id','Recipient',r?.contact_id||contacts[0].id,{options:Object.fromEntries(contacts.map(c=>[c.id,c.name+(c.company?' · '+c.company:'')]))}),append(el('div',undefined,'grid'),field('request_type','Request type',r?.request_type||'document_request',{options:types}),field('due_date','Due date',due,{type:'date',required:true})),append(el('div',undefined,'grid'),field('reminder_days','Reminder interval (days)',r?.reminder_days||profile.default_reminder_days,{type:'number',min:1,max:365,required:true}),field('recurrence','Repeat request',r?.recurrence||'never',{options:recurrences})),field('escalation_days','Escalation after due date',r?.escalation_days??'',{options:{'':'Disabled','1':'After 1 day','3':'After 3 days','7':'After 7 days'}})];
 if(!existing||r.status==='pending')fields.push(field('completion_requirement','Completion requirement',r?.completion_requirement||'owner_confirmation',{options:requirements}));
 fields.push(field('instructions','Instructions',r?.instructions,{multiline:true,maxLength:5000}),el('p','Recurring requests are generated manually. Automatic reminder testing is restricted to verified owner or approved test email addresses. Recipients can confirm completion through a private link. PDF/image uploads are limited to your own fictional test requests. Payments are not processed.','muted small'));
 formModal(existing?'Edit request':copy?'Generate next request':'Create request',fields,async d=>{d.title=d.title.trim();d.reminder_days=Number(d.reminder_days);d.escalation_days=d.escalation_days?Number(d.escalation_days):null;check(await(existing?db.from('requests').update(d).eq('id',r.id):db.from('requests').insert(d)))});
}
function nextDate(date,frequency){const [y,m,d]=date.split('-').map(Number);const t=new Date(Date.UTC(y,m-1,d));if(frequency==='weekly')t.setUTCDate(d+7);else{const n=frequency==='monthly'?1:frequency==='quarterly'?3:12;t.setUTCDate(1);t.setUTCMonth(t.getUTCMonth()+n);const last=new Date(Date.UTC(t.getUTCFullYear(),t.getUTCMonth()+1,0)).getUTCDate();t.setUTCDate(Math.min(d,last))}return t.toISOString().slice(0,10)}
function reminderPanel(r){
 const section=el('section',undefined,'reminder-test');
 section.append(el('h2','Automatic reminder test'));
 const info=el('p','Loading reminder status…','muted small');section.append(info);
 const actions=el('div',undefined,'actions');section.append(actions);
 const list=el('div');section.append(list);
 const c=contactFor(r);
 (async()=>{
  try{
   const result=check(await db.rpc('get_test_reminder_status',{p_request_id:r.id}));
   const eligible=r.status==='pending'&&result.eligible===true;
   const date=v=>v?new Date(v).toLocaleString('en-US',{timeZone:profile?.timezone||'America/Chicago'}):'—';
   info.textContent=result.opted_out?'Recipient has opted out of test emails from this business.':result.enabled?'Scheduled. Next check: '+date(result.next_send_at)+'.':result.attempt_count>=3?'Three-attempt test limit reached.':'No active test schedule.';
   if(result.enabled)actions.append(button('Pause test reminders',()=>action(async()=>check(await db.rpc('pause_test_reminders',{p_request_id:r.id})),{inside:true,close:true,success:'Future test reminders paused.'})));
   else if(eligible&&result.attempt_count<3)actions.append(button('Enable test reminders',()=>{
    if(!gateFeature())return;
    if(!confirm('Send the first test reminder to '+c.email+' soon, then repeat at the request interval while pending (maximum three attempts)?'))return;
    action(async()=>check(await db.rpc('enable_test_reminders',{p_request_id:r.id})),{inside:true,close:true,success:'Test reminders scheduled. The first is normally sent within a few minutes.'});
   },'primary'));
   else if(!eligible&&r.status==='pending')section.append(el('p','Use your verified account email or an approved test recipient who has not opted out. Other recipients are not allowed.','muted small'));
   for(const a of result.attempts||[]){const labels={sending:'Processing',accepted:'Accepted by email provider',failed:'Not confirmed — paused',uncertain:'Outcome uncertain — paused'};list.append(append(el('div',undefined,'event'),el('strong',labels[a.state]||a.state),el('div',date(a.attempted_at)+(a.failure?' · '+a.failure:''),'muted small')))}
   section.append(el('p','Stops on submission or completion, request edits, or pause. An email already being sent may still arrive. Limit: three attempts per request, one per 24 hours.','muted small'));
  }catch(e){info.textContent='Reminder status could not be loaded.'}
 })();
 return section;
}

function documentPanel(r){
 const section=el('section',undefined,'reminder-test');
 section.append(el('h2','Document review'));
 const info=el('p','Loading document history…','muted small');section.append(info);
 (async()=>{
  try{
   const docs=check(await db.rpc('get_test_documents',{p_request_id:r.id}));
   info.textContent=docs.length?'Review your fictional test files. Files are not malware-scanned.':'No submitted documents.';
   if(!isDocument(r)&&!docs.length){section.hidden=true;return}
   for(const d of docs){
    const ext=d.mime_type==='application/pdf'?'pdf':d.mime_type==='image/jpeg'?'jpg':'png';
    const name='Test-document.'+ext;
    const labels={deleted:'File deleted',deleting:'Deletion not yet confirmed',failed:'Upload failed',reserved:'Upload reserved'};
    const label=labels[d.state]||(d.state==='rejected'?'Previous submission: '+(d.rejection_note||'Reopened'):r.status==='completed'?'Approved':'Awaiting review');
    const row=append(el('div',undefined,'event'),el('strong',name+' · '+Math.ceil(d.size_bytes/1024)+' KB'),el('p',label,'muted small'));
    if(d.state==='deleted'&&d.rejection_note)row.append(el('p','Previous review: '+d.rejection_note,'muted small'));
    const fileActions=el('div',undefined,'actions');
    if(d.path&&['uploaded','rejected'].includes(d.state))fileActions.append(button('Download document',async()=>{
     try{
      const blob=check(await db.storage.from('request-documents').download(d.path));
      const url=URL.createObjectURL(new Blob([blob],{type:'application/octet-stream'}));
      const a=el('a');a.href=url;a.download=name;document.body.append(a);a.click();a.remove();setTimeout(()=>URL.revokeObjectURL(url),30000);
     }catch(e){$('#modal-error').textContent='Download unavailable. Please try again.'}
    }));
    if(d.delete_allowed)fileActions.append(button(d.state==='deleting'?'Retry deletion':'Delete file',()=>deleteDocument(r,d),'danger'));
    row.append(fileActions);section.append(row);
   }
   if(r.status==='submitted'&&isDocument(r)){
    const active=docs.some(d=>d.state==='uploaded');
    if(active){
     section.append(append(el('div',undefined,'actions'),button('Approve document',()=>{if(confirm('Have you reviewed the downloaded document?'))changeStatus(r,'completed',true)},'primary'),button('Reject document',()=>rejectDocument(r),'danger')));
    }else{
     section.append(el('p','This request was submitted before the upload test. Reopen it to request a file.','muted small'),button('Reopen request',()=>changeStatus(r,'pending',true)));
    }
   }
   section.append(el('p','Test only. Approve or reject an active submission before deleting its file. Deleted files cannot be downloaded; a history entry remains. Delete all stored files before deleting the request.','muted small'));
  }catch{info.textContent='Document history could not be loaded.'}
 })();
 return section;
}
async function deleteDocument(r,d){
 if(busy||!user)return;
 if(!confirm('Permanently delete this stored test file? Its history entry remains, and downloaded copies on your computer are not affected.'))return;
 busy=true;document.querySelectorAll('button').forEach(b=>b.disabled=true);$('#modal-error').textContent='';
 let resultMessage='',ok=false;
 try{
  const session=await db.auth.getSession();const token=session.data.session?.access_token;
  if(session.error||!token)throw Error('Sign in again.');
  const cfg=window.REQUESTFLOW_CONFIG;
  const response=await fetch(cfg.url+'/functions/v1/delete-test-document',{method:'POST',headers:{authorization:'Bearer '+token,apikey:cfg.publishableKey,'Content-Type':'application/json'},body:JSON.stringify({document_id:d.id,confirm:true})});
  const result=await response.json();
  if(!response.ok||!result.deleted)throw Error(result.error||'Deletion was not confirmed.');
  ok=true;resultMessage='Stored file deleted. Its history entry remains.';
 }catch(e){resultMessage=e.message||'Deletion could not be confirmed.'}
 finally{
  busy=false;document.querySelectorAll('button').forEach(b=>b.disabled=false);
  if(user&&$('#modal').open){viewRequest(r);if(!ok)$('#modal-error').textContent=resultMessage;else msg(resultMessage,true)}
 }
}
function rejectDocument(r){
 const f=el('form');f.append(el('p','Reject the current document and return the request to Pending. The previous link will be revoked. Create a new private link after rejecting. No email is sent automatically.'),field('reason','Reason for rejection','',{required:true,maxLength:500,multiline:true}));
 const submit=el('button','Reject and reopen','danger');submit.type='submit';f.append(submit,button('Cancel',()=>viewRequest(r)));
 f.addEventListener('submit',e=>{e.preventDefault();action(async()=>{if(!check(await db.rpc('reject_test_document',{p_request_id:r.id,p_reason:data(f).reason})))throw Error('Rejection unavailable')},{inside:true,close:true,success:'Document rejected. Create a new private link for the next submission.'})});
 modal('Reject document',f);
}

function viewRequest(r){
 const c=contactFor(r),s=status(r);const box=el('div');box.append(el('span',s,'pill '+s));const dl=el('dl',undefined,'detail');for(const [k,v] of Object.entries({'Recipient':c.name,'Email':c.email,'Company':c.company||'—','Type':types[r.request_type],'Due date':r.due_date,'Reminder interval':'Every '+r.reminder_days+' day(s)','Escalation':r.escalation_days?'After '+r.escalation_days+' day(s)':'Disabled','Recurrence':recurrences[r.recurrence],'Completion requirement':requirements[r.completion_requirement]}))dl.append(append(el('div'),el('dt',k),el('dd',v)));box.append(dl,el('h2','Instructions'),el('p',r.instructions||'No instructions.','instructions'));
 const actions=el('div',undefined,'actions');actions.append(button('Edit',()=>requestForm(r)));if(r.status==='completed'){actions.append(button('Reopen',()=>changeStatus(r,'pending',true)));if(r.recurrence!=='never')actions.append(button('Generate next request',()=>requestForm(r,true)))}else if(r.status==='submitted'&&!isDocument(r)||r.status==='pending'&&r.completion_requirement==='owner_confirmation')actions.append(button(r.status==='submitted'?'Approve':'Complete',()=>changeStatus(r,'completed',true),'primary'));else if(r.status==='pending')box.append(el('p','Waiting for recipient submission. Create a private link to share with your recipient.','muted small'));
 if(r.status==='pending')actions.append(button('Create private link',()=>createLink(r),'primary')); actions.append(button('Revoke private link',()=>revokeLink(r)));
 actions.append(button('Delete',()=>{if(confirm('Delete this request?'))action(async()=>{const result=await db.from('requests').delete().eq('id',r.id);if(result.error?.code==='23503'){throw {code:'DOCUMENT_RETENTION'}}check(result)},{inside:true,close:true,success:'Request deleted.'})},'danger'));box.append(actions,documentPanel(r),reminderPanel(r));modal(r.title,box);
}
async function createLink(r){
 if(!gateFeature())return;
 if(busy||!confirm('Create a private link valid for 30 days? Any previous link for this request will stop working.'))return;
 busy=true;$('#modal-error').textContent='';
 try{
  const result=check(await db.rpc('issue_recipient_link',{p_request_id:r.id}));
  if(!/^[0-9a-f]{64}$/.test(result?.token||''))throw Error('Invalid link');
  const url=new URL('recipient.html',window.location.href);url.hash=result.token;
  const wrap=el('div');wrap.append(el('p','Anyone who has this link can view this request. Share it only with the intended recipient. This link expires in 30 days.'));
  const link=el('input');link.readOnly=true;link.value=url.href;link.setAttribute('aria-label','Private recipient link');link.addEventListener('focus',()=>link.select());
  const feedback=el('p','','muted small');
  const copy=button('Copy link',async()=>{try{await navigator.clipboard.writeText(link.value);feedback.textContent='Link copied.'}catch{link.focus();link.select();feedback.textContent='Press Command + C or Ctrl + C to copy the selected link.'}},'primary');
  wrap.append(link,feedback,append(el('div',undefined,'actions'),copy,button('Back to request',()=>viewRequest(r))));
  modal('Private recipient link',wrap);
 }catch(e){$('#modal-error').textContent=err(e)}finally{busy=false}
}
function revokeLink(r){
 if(!confirm('Revoke any existing private link for this request?'))return;
 action(async()=>check(await db.rpc('revoke_recipient_link',{p_request_id:r.id})),{inside:true,close:true,success:'Private link revoked.'})
}
function changeStatus(r,st,inside=false){if(!gateFeature())return;action(async()=>check(await db.from('requests').update({status:st}).eq('id',r.id)),{inside,close:inside,success:st==='completed'?'Request completed.':'Request reopened.'})}
async function sendTestEmail(){
 if(busy||!user)return;
 if(!confirm('Send one test email to your signed-in account? No customers will be contacted.'))return;
 busy=true;const b=$('#test-email'),result=$('#test-email-result');b.disabled=true;result.textContent='Contacting Resend…';
 try{
  const session=await db.auth.getSession();const token=session.data.session?.access_token;if(session.error||!token)throw Error('Please sign in again.');
  const cfg=window.REQUESTFLOW_CONFIG;
  const response=await fetch(cfg.url+'/functions/v1/send-test-email',{method:'POST',headers:{authorization:'Bearer '+token,apikey:cfg.publishableKey,'Content-Type':'application/json'},body:'{}'});
  const output=await response.json();
  if(!response.ok||!output.accepted)throw Error(output.error||'Test email was not accepted.');
  result.textContent=output.message;
 }catch(e){result.textContent=e.message||'Could not send the test email.'}
 finally{busy=false;b.disabled=false}
}
async function refreshBilling(){
 if(!user)return;
 const account=user.id;
 try{
  const pair=await Promise.all([db.rpc('get_stripe_test_billing'),db.rpc('get_test_workspace_access')]);
  if(user?.id!==account)return;
  workspaceAccess=pair[1].error?null:pair[1].data;renderAccess();
  const d=check(pair[0]);
  const lines=[d.review_required?'Test payment flagged for review':d.subscription_status?'Subscription: '+d.subscription_status.replaceAll('_',' '):d.checkout_started?'Checkout started — awaiting verified Stripe update.':'No test subscription yet.'];
  if(d.invoice_paid)lines.push('Latest invoice confirmed paid in sandbox.');
  if(d.paid_through)lines.push('Verified paid period ends '+new Date(d.paid_through).toLocaleDateString('en-US',{timeZone:profile?.timezone||'America/Chicago'})+'.');
  lines.push('Verified events: '+d.event_count+'.');
  if(d.last_reconciled_at)lines.push('Last Stripe check: '+new Date(d.last_reconciled_at).toLocaleString('en-US',{timeZone:profile?.timezone||'America/Chicago'})+'.');
  lines.push(workspaceAccess?.developer_exempt?'Developer test access enabled.':workspaceAccess?.allowed?'Workspace access unlocked.':'Paid workspace features locked.');
  $('#billing-status').textContent=lines.join(' ');
  $('#billing-checkout').hidden=(!!d.subscription_status&&!d.can_restart)||!!d.review_required;
  $('#billing-checkout').textContent=d.can_restart?'Restart test subscription':'Start test checkout';
  $('#billing-portal').hidden=!d.subscription_status;$('#billing-portal-help').hidden=!d.subscription_status;
 }catch{if(user?.id===account){workspaceAccess=null;renderAccess();$('#billing-portal').hidden=true;$('#billing-portal-help').hidden=true;$('#billing-status').textContent='Billing status unavailable. Try refreshing.'}}
}
async function billingAction(mode){
 if(busy||!user)return;
 if(mode==='checkout'&&!confirm('Open Stripe sandbox checkout for the $29 monthly test plan? Use only Stripe test payment details.'))return;
 busy=true;
 const btn=$('#billing-'+(mode==='check'?'check':'checkout')),result=$('#billing-result');btn.disabled=true;result.textContent='Connecting to Stripe sandbox…';
 try{
  const session=await db.auth.getSession();const token=session.data.session?.access_token;
  if(session.error||!token)throw Error('Sign in again.');
  const cfg=window.REQUESTFLOW_CONFIG;
  const r=await fetch(cfg.url+'/functions/v1/stripe-test-checkout?action='+mode,{method:'POST',headers:{authorization:'Bearer '+token,apikey:cfg.publishableKey,'Content-Type':'application/json'},body:'{}'});
  const data=await r.json();if(!r.ok)throw Error(data.error||'Test connection unavailable.');
  if(mode==='check'){result.textContent=data.connected?(data.webhookConfigured?'Stripe sandbox key and webhook secret configured.':'Stripe sandbox connection successful. Webhook signing secret still needed.'):'Connection not confirmed.';}
  else{
   const url=new URL(data.url);
   if(url.protocol!=='https:'||url.hostname!=='checkout.stripe.com')throw Error('Unexpected checkout link.');
   location.assign(url.href);
  }
 }catch(e){result.textContent=e.message||'Could not connect to Stripe.'}
 finally{busy=false;btn.disabled=false}
}
$('#billing-check').addEventListener('click',()=>billingAction('check'));
$('#billing-checkout').addEventListener('click',()=>billingAction('checkout'));
$('#billing-refresh').addEventListener('click',refreshBilling);
$('#billing-portal').addEventListener('click',()=>{if(user&&!$('#billing-portal').hidden)location.assign('https://billing.stripe.com/p/login/test_5kQ8wIbUa5mG8f7dPO97G00')});
$('#open-billing').addEventListener('click',()=>{page('settings');refreshBilling();$('#billing-test').scrollIntoView({behavior:'smooth',block:'start'})});
function showAuth(mode,email=''){
 authMode=mode;$('#login').hidden=true;$('#workspace').hidden=true;$('#auth-flow').hidden=false;
 $('#reset-code-form').hidden=mode!=='request-reset';$('#verify-code-form').hidden=!['invite','recovery'].includes(mode);$('#new-password-form').hidden=mode!=='password';
 $('#auth-title').textContent=mode==='invite'?'Activate your account':mode==='request-reset'?'Recover your account':mode==='recovery'?'Enter recovery code':'Choose a new password';
 $('#auth-description').textContent=mode==='invite'?'Enter the email address and one-time code in your DueTandem invitation.':mode==='request-reset'?'Enter your account email to request a one-time recovery code.':mode==='recovery'?'If that email has an account, a recovery code is on its way. Check your inbox and spam folder.':'Your email is verified. Choose a strong, unique password.';
 if(email&&mode==='recovery')$('#verify-code-form').email.value=email;
}
async function authOperation(form,fn){
 if(busy||!db)return;busy=true;const submit=form.querySelector('button[type=submit]');submit.disabled=true;$('#auth-back').disabled=true;msg('');
 try{await fn(data(form))}catch(e){msg(e?.userMessage||'Unable to continue. Check your details or try again later.')}finally{busy=false;submit.disabled=false;$('#auth-back').disabled=false}
}
function authError(message){return {userMessage:message}}
$('#invite-start').addEventListener('click',()=>{if(!busy){msg('');$('#verify-code-form').reset();showAuth('invite')}});
$('#reset-start').addEventListener('click',()=>{if(!busy){msg('');$('#reset-code-form').reset();showAuth('request-reset')}});
$('#reset-code-form').addEventListener('submit',e=>{e.preventDefault();authOperation(e.currentTarget,async d=>{
 const email=d.email.trim().toLowerCase();await db.auth.resetPasswordForEmail(email,{redirectTo:location.origin+'/app/'});
 $('#verify-code-form').reset();showAuth('recovery',email);
})});
$('#verify-code-form').addEventListener('submit',e=>{e.preventDefault();authOperation(e.currentTarget,async d=>{
 if(!['invite','recovery'].includes(authMode))throw authError('Start again from the sign-in screen.');
 const type=authMode;const result=await db.auth.verifyOtp({email:d.email.trim().toLowerCase(),token:d.code.trim(),type});
 if(result.error||!result.data.user?.email_confirmed_at||!result.data.session)throw authError('The code is incorrect, expired, or already used. Request a new code or contact the administrator.');
 sessionStorage.setItem(authMarker,result.data.user.id);
 $('#verify-code-form').reset();$('#new-password-form').reset();showAuth('password');
})});
$('#new-password-form').addEventListener('submit',e=>{e.preventDefault();authOperation(e.currentTarget,async d=>{
 if(authMode!=='password')throw authError('Verify your email first.');
 if(d.password!==d.confirm_password)throw authError('Passwords do not match.');
 const u=await db.auth.getUser();if(u.error||!u.data.user||u.data.user.id!==sessionStorage.getItem(authMarker))throw authError('Verification has expired. Start again.');
 const r=await db.auth.updateUser({password:d.password});if(r.error)throw authError('Password could not be saved. Choose a different strong password.');
 $('#new-password-form').reset();
 const logout=await db.auth.signOut({scope:'global'});if(logout.error){msg('Your password was updated, but other sessions could not be revoked. Try again or contact support.');return}
 sessionStorage.removeItem(authMarker);signedOut();msg('Password saved. Sign in with your email and new password.',true);
})});
$('#auth-back').addEventListener('click',async()=>{
 if(busy)return;
 if(authMode==='password'){
  if(!confirm('Cancel password setup? You may need a new recovery code.'))return;
  const r=await db.auth.signOut({scope:'local'});if(r.error){msg('Could not sign out. Please try again.');return}
 }
 sessionStorage.removeItem(authMarker);$('#verify-code-form').reset();$('#new-password-form').reset();signedOut();msg('');
});
async function init(){
 try{const cfg=window.REQUESTFLOW_CONFIG;if(!window.supabase||!cfg?.publishableKey)throw Error('SDK unavailable');db=window.supabase.createClient(cfg.url,cfg.publishableKey,{auth:{storage:window.sessionStorage,persistSession:true,autoRefreshToken:true,detectSessionInUrl:false}});const result=await db.auth.getSession();if(result.error)throw result.error;
 if(result.data.session){
  const u=await db.auth.getUser();
  if(!u.error&&u.data.user?.email_confirmed_at){if(sessionStorage.getItem(authMarker)===u.data.user.id)showAuth('password');else{sessionStorage.removeItem(authMarker);await enter(u.data.user)}}
  else{await db.auth.signOut({scope:'local'});sessionStorage.removeItem(authMarker);signedOut()}
 }else{sessionStorage.removeItem(authMarker);signedOut()}
 db.auth.onAuthStateChange((event)=>{if(event==='SIGNED_OUT'){sessionStorage.removeItem(authMarker);signedOut()}});
 }catch(e){signedOut();msg('DueTandem could not connect. Refresh this page and try again.')}
}
$('#login-form').addEventListener('submit',async e=>{e.preventDefault();if(!db||busy)return;busy=true;const f=e.currentTarget,b=f.querySelector('button');b.disabled=true;msg('');try{const d=data(f);const result=await db.auth.signInWithPassword({email:d.email.trim(),password:d.password});if(result.error||!result.data.user?.email_confirmed_at)throw Error('Verification required');sessionStorage.removeItem(authMarker);f.reset();await enter(result.data.user)}catch(e){msg('Sign-in failed. Check your email and password, or contact the workspace administrator.')}finally{busy=false;b.disabled=false}});
$('#logout').addEventListener('click',async()=>{if(busy)return;try{const r=await db.auth.signOut({scope:'local'});if(r.error)throw r.error;signedOut();msg('Signed out.',true)}catch(e){msg(err(e))}});
document.querySelectorAll('nav button').forEach(b=>b.addEventListener('click',()=>{msg('');page(b.dataset.page);if(b.dataset.page==='settings')refreshBilling()}));
$('#search').addEventListener('input',renderRequests);$('#status-filter').addEventListener('change',renderRequests);
$('#new-contact').addEventListener('click',()=>contactForm());$('#new-request').addEventListener('click',()=>requestForm());$('#close-modal').addEventListener('click',()=>$('#modal').close());$('#modal').addEventListener('close',()=>{clear($('#modal-body'));$('#modal-error').textContent='';});
$('#test-email').addEventListener('click',sendTestEmail);
$('#settings-form').addEventListener('submit',e=>{e.preventDefault();const d=data(e.currentTarget);d.business_name=d.business_name.trim();d.default_reminder_days=Number(d.default_reminder_days);action(async()=>check(await(profile?db.from('business_profiles').update(d).eq('owner_id',user.id):db.from('business_profiles').insert(d))),{success:'Business settings saved.'})});
init();
