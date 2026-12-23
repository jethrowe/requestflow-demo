-- Sandbox only. Existing owner gets an explicit developer-test exemption.
-- Never apply this test entitlement to a live customer or environment.
create table requestflow_internal.sandbox_access_exemptions(
 owner_id uuid primary key references auth.users(id) on delete cascade,
 reason text not null,
 created_at timestamptz not null default now()
);
alter table requestflow_internal.sandbox_access_exemptions enable row level security;
revoke all on requestflow_internal.sandbox_access_exemptions from public,anon,authenticated;
-- Keep deployment-specific account mapping out of source: seed the sole confirmed
-- existing canceled sandbox subscriber who already owns the original test workspace.
do $$
declare n integer;
begin
 insert into requestflow_internal.sandbox_access_exemptions(owner_id,reason)
 select b.owner_id,'Original owner sandbox QA' from requestflow_internal.stripe_test_billing b
 join auth.users u on u.id=b.owner_id
 join public.business_profiles p on p.owner_id=b.owner_id
 where b.subscription_status='canceled' and u.email_confirmed_at is not null and p.business_name='RequestFlow Test Business';
 get diagnostics n=row_count;
 if n<>1 then raise exception 'Expected exactly one original sandbox owner; review before enabling gate'; end if;
end $$;

create function requestflow_internal.has_sandbox_access(p_owner uuid)
returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from auth.users u where u.id=p_owner and u.email_confirmed_at is not null and not coalesce(u.is_anonymous,false)
 and (exists(select 1 from requestflow_internal.sandbox_access_exemptions e where e.owner_id=u.id)
 or exists(select 1 from requestflow_internal.stripe_test_billing b where b.owner_id=u.id and b.subscription_status='active' and b.test_invoice_paid and not b.risk_hold)))
$$;
revoke all on function requestflow_internal.has_sandbox_access(uuid) from public,anon,authenticated;

create function public.get_test_workspace_access()
returns jsonb language sql stable security definer set search_path='' as $$
 select jsonb_build_object('allowed',requestflow_internal.has_sandbox_access(auth.uid()),'developer_exempt',
 exists(select 1 from requestflow_internal.sandbox_access_exemptions e where e.owner_id=auth.uid()))
$$;
revoke all on function public.get_test_workspace_access() from public,anon,authenticated;
grant execute on function public.get_test_workspace_access() to authenticated;

-- Require verified billing for paid writes; retain read, cleanup/deletion and settings.
create policy sandbox_contacts_create on public.contacts as restrictive for insert to authenticated with check (((select public.get_test_workspace_access())->>'allowed')::boolean);
create policy sandbox_contacts_edit on public.contacts as restrictive for update to authenticated using (true) with check (((select public.get_test_workspace_access())->>'allowed')::boolean);
create policy sandbox_requests_create on public.requests as restrictive for insert to authenticated with check (((select public.get_test_workspace_access())->>'allowed')::boolean);
create policy sandbox_requests_edit on public.requests as restrictive for update to authenticated using (true) with check (((select public.get_test_workspace_access())->>'allowed')::boolean);

-- Security-definer and service-role entry points have explicit owner entitlement checks.
CREATE OR REPLACE FUNCTION public.claim_test_reminder(p_invocation_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare job record; attempt uuid; raw_token text;
begin
 if p_invocation_token is null or p_invocation_token !~ '^[0-9a-f]{64}$' then return null; end if;
 delete from requestflow_internal.scheduler_invocations where token_hash=extensions.digest(p_invocation_token,'sha256') and expires_at>now();
 if not found then return null; end if;
 -- Only one claimant at a time, and at most ten attempted emails per rolling 24h.
 perform pg_catalog.pg_advisory_xact_lock(72202166);
 if (select count(*) from requestflow_internal.test_reminder_attempts where attempted_at>now()-interval '24 hours')>=10 then return null; end if;
 select r.id,r.title,r.due_date,r.reminder_days,c.name as recipient_name,u.email,
        coalesce(b.business_name,'DueTandem test business') as business_name,s.attempt_count
 into job
 from requestflow_internal.test_reminder_schedules s
 join public.requests r on r.id=s.request_id
 join public.contacts c on c.id=r.contact_id and c.owner_id=r.owner_id
 join auth.users u on u.id=r.owner_id
 left join public.business_profiles b on b.owner_id=r.owner_id
 where requestflow_internal.has_sandbox_access(r.owner_id) and s.enabled and s.attempt_count<3 and s.next_send_at<=now() and r.status='pending'
   and lower(c.email)=lower(u.email) and u.email_confirmed_at is not null and not coalesce(u.is_anonymous,false)
   and not exists(select 1 from requestflow_internal.test_reminder_attempts a where a.request_id=r.id and (a.state='sending' or a.attempted_at>now()-interval '24 hours'))
 order by s.next_send_at limit 1 for update of r,s skip locked;
 if not found then return null; end if;
 insert into requestflow_internal.test_reminder_attempts(request_id) values(job.id) returning id into attempt;
 update requestflow_internal.test_reminder_schedules set attempt_count=attempt_count+1,
   enabled=(attempt_count+1<3),next_send_at=now()+make_interval(days=>job.reminder_days),updated_at=now() where request_id=job.id;
 raw_token:=pg_catalog.encode(extensions.gen_random_bytes(32),'hex');
 insert into requestflow_internal.recipient_links(request_id,token_hash,expires_at) values(job.id,extensions.digest(raw_token,'sha256'),now()+interval '30 days');
 return jsonb_build_object('attempt_id',attempt,'request_id',job.id,'recipient_email',job.email,'recipient_name',job.recipient_name,
   'business_name',job.business_name,'title',job.title,'due_date',job.due_date,'token',raw_token);
end $function$;

CREATE OR REPLACE FUNCTION public.confirm_recipient_request(p_token text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_id uuid; v_req public.requests;
begin
 if p_token is null or p_token !~ '^[0-9a-f]{64}$' then return false; end if;
 select request_id into v_id from requestflow_internal.recipient_links where token_hash=extensions.digest(p_token,'sha256') and expires_at>now();
 if not found then return false; end if;
 select * into v_req from public.requests where id=v_id for update;
 if not found or not requestflow_internal.has_sandbox_access(v_req.owner_id) or v_req.status<>'pending' or v_req.request_type in ('document_request','expiration_renewal') or v_req.completion_requirement<>'recipient_submission_owner_approval' then return false; end if;
 perform 1 from requestflow_internal.recipient_links where request_id=v_id and token_hash=extensions.digest(p_token,'sha256') and expires_at>now() for update;
 if not found then return false; end if;
 update public.requests set status='submitted' where id=v_id;
 return true;
end $function$;

CREATE OR REPLACE FUNCTION public.enable_test_reminders(p_request_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r public.requests; scheduled timestamptz; last_at timestamptz; s requestflow_internal.test_reminder_schedules;
begin
 select * into r from public.requests where id=p_request_id and owner_id=auth.uid() for update;
 if not found or not requestflow_internal.has_sandbox_access(r.owner_id) or r.status<>'pending' then raise exception 'Request unavailable'; end if;
 if not exists(select 1 from public.contacts c join auth.users u on u.id=r.owner_id
   where c.id=r.contact_id and c.owner_id=r.owner_id and lower(c.email)=lower(u.email) and u.email_confirmed_at is not null and not coalesce(u.is_anonymous,false)) then
   raise exception 'Preview recipient must be your verified account email';
 end if;
 select * into s from requestflow_internal.test_reminder_schedules where request_id=p_request_id for update;
 if found and (s.attempt_count>=3 or s.enabled) then
   return jsonb_build_object('enabled',s.enabled,'next_send_at',s.next_send_at,'attempt_count',s.attempt_count);
 end if;
 select max(attempted_at) into last_at from requestflow_internal.test_reminder_attempts where request_id=p_request_id;
 scheduled:=greatest(now(),coalesce(last_at+interval '24 hours',now()));
 insert into requestflow_internal.test_reminder_schedules(request_id,next_send_at) values(p_request_id,scheduled)
 on conflict(request_id) do update set enabled=true,next_send_at=scheduled,updated_at=now();
 return jsonb_build_object('enabled',true,'next_send_at',scheduled);
end $function$;

CREATE OR REPLACE FUNCTION public.finish_test_document(p_id uuid, p_token text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_doc requestflow_internal.test_documents; v_req public.requests;
begin
 if p_token is null or p_token !~ '^[0-9a-f]{64}$' then return false; end if;
 select * into v_doc from requestflow_internal.test_documents where id=p_id;
 if not found then return false; end if;
 select * into v_req from public.requests where id=v_doc.request_id for update;
 if not found or not requestflow_internal.has_sandbox_access(v_req.owner_id) or v_req.status<>'pending' or v_req.owner_id<>v_doc.owner_id or v_req.updated_at<>v_doc.request_version or v_req.request_type not in ('document_request','expiration_renewal') or v_req.completion_requirement<>'recipient_submission_owner_approval' then return false; end if;
 select * into v_doc from requestflow_internal.test_documents where id=p_id and state='reserved' and created_at>now()-interval '3 minutes' for update;
 if not found then return false; end if;
 perform 1 from requestflow_internal.recipient_links where request_id=v_req.id and token_hash=extensions.digest(p_token,'sha256') and expires_at>now() for update;
 if not found then return false; end if;
 perform 1 from public.contacts c join auth.users u on u.id=v_req.owner_id and u.email_confirmed_at is not null where c.id=v_req.contact_id and c.owner_id=v_req.owner_id and lower(c.email)=lower(u.email);
 if not found then return false; end if;
 -- Read Storage metadata only; do not write Storage tables.
 if not exists(select 1 from storage.objects where bucket_id='request-documents' and name=v_doc.object_path) then return false; end if;
 update requestflow_internal.test_documents set state='uploaded',uploaded_at=now() where id=p_id;
 update public.requests set status='submitted' where id=v_req.id;
 return true;
end $function$;

CREATE OR REPLACE FUNCTION public.issue_recipient_link(p_request_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_token text; v_expiry timestamptz; v_request public.requests;
begin
 select * into v_request from public.requests where id=p_request_id and owner_id=auth.uid() for update;
 if not found or not requestflow_internal.has_sandbox_access(v_request.owner_id) or v_request.status<>'pending' then raise exception 'Request unavailable' using errcode='P0001'; end if;
 v_token:=pg_catalog.encode(extensions.gen_random_bytes(32),'hex'); v_expiry:=now()+interval '30 days';
 delete from requestflow_internal.recipient_links where request_id=p_request_id;
 insert into requestflow_internal.recipient_links(request_id,token_hash,expires_at)
 values(p_request_id,extensions.digest(v_token,'sha256'),v_expiry);
 return jsonb_build_object('token',v_token,'expires_at',v_expiry);
end $function$;

CREATE OR REPLACE FUNCTION public.recipient_request(p_token text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select jsonb_build_object(
  'business_name',coalesce(b.business_name,'DueTandem business'),'recipient_name',c.name,
  'title',r.title,'request_type',r.request_type,'due_date',r.due_date,
  'instructions',r.instructions,'status',r.status,'completion_requirement',r.completion_requirement,
  'upload_allowed',r.status='pending' and r.request_type in ('document_request','expiration_renewal')
   and r.completion_requirement='recipient_submission_owner_approval'
   and exists(select 1 from auth.users u where u.id=r.owner_id and u.email_confirmed_at is not null and lower(u.email)=lower(c.email)),
  'rejection_note',case when r.status='pending' then (select d.rejection_note from requestflow_internal.test_documents d where d.request_id=r.id and d.state='rejected' order by d.created_at desc limit 1) else null end)
 from requestflow_internal.recipient_links l join public.requests r on r.id=l.request_id
 join public.contacts c on c.id=r.contact_id and c.owner_id=r.owner_id
 left join public.business_profiles b on b.owner_id=r.owner_id
 where requestflow_internal.has_sandbox_access(r.owner_id) and p_token ~ '^[0-9a-f]{64}$' and l.token_hash=extensions.digest(p_token,'sha256') and l.expires_at>now()
$function$;

CREATE OR REPLACE FUNCTION public.reserve_test_document(p_token text, p_type text, p_size integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_id uuid; v_req public.requests; v_doc uuid; v_path text; v_ext text;
begin
 if p_token is null or p_token !~ '^[0-9a-f]{64}$' or p_size is null or p_size not between 1 and 5242880 then return null; end if;
 v_ext:=case p_type when 'application/pdf' then 'pdf' when 'image/jpeg' then 'jpg' when 'image/png' then 'png' else null end;
 if v_ext is null then return null; end if;
 select request_id into v_id from requestflow_internal.recipient_links where token_hash=extensions.digest(p_token,'sha256') and expires_at>now();
 if not found then return null; end if;
 -- Serialize reservations project-wide to enforce preview limits even with concurrent uploads.
 perform pg_catalog.pg_advisory_xact_lock(271834022);
 select * into v_req from public.requests where id=v_id for update;
 if not found or not requestflow_internal.has_sandbox_access(v_req.owner_id) or v_req.status<>'pending' or v_req.request_type not in ('document_request','expiration_renewal') or v_req.completion_requirement<>'recipient_submission_owner_approval' then return null; end if;
 perform 1 from requestflow_internal.recipient_links where request_id=v_id and token_hash=extensions.digest(p_token,'sha256') and expires_at>now() for update;
 if not found then return null; end if;
 perform 1 from public.contacts c join auth.users u on u.id=v_req.owner_id and u.email_confirmed_at is not null
 where c.id=v_req.contact_id and c.owner_id=v_req.owner_id and lower(c.email)=lower(u.email);
 if not found then return null; end if;
 if (select count(*) from requestflow_internal.test_documents where request_id=v_id)>=3
 or (select count(*) from requestflow_internal.test_documents)>=30
 or (select count(*) from requestflow_internal.test_documents where created_at>now()-interval '24 hours')>=10
 or exists(select 1 from requestflow_internal.test_documents where request_id=v_id and state='reserved' and created_at>now()-interval '3 minutes') then return null; end if;
 v_doc:=gen_random_uuid();
 v_path:=v_req.owner_id::text||'/'||v_id::text||'/'||v_doc::text||'.'||v_ext;
 insert into requestflow_internal.test_documents(id,request_id,owner_id,object_path,mime_type,size_bytes,request_version)
 values(v_doc,v_id,v_req.owner_id,v_path,p_type,p_size,v_req.updated_at);
 return jsonb_build_object('id',v_doc,'path',v_path);
end $function$;

-- On a verified cancellation, unpaid state or risk hold, stop future reminders
-- and revoke existing bearer links. A message already handed to a provider may finish.
create function requestflow_internal.pause_sandbox_access_loss()
returns trigger language plpgsql security definer set search_path='' as $$
begin
 if old.subscription_status='active' and old.test_invoice_paid and not old.risk_hold
 and not coalesce(new.subscription_status='active' and new.test_invoice_paid and not new.risk_hold,false)
 and not exists(select 1 from requestflow_internal.sandbox_access_exemptions e where e.owner_id=new.owner_id) then
  update requestflow_internal.test_reminder_schedules s set enabled=false,updated_at=now()
    from public.requests r where r.id=s.request_id and r.owner_id=new.owner_id;
  delete from requestflow_internal.recipient_links l using public.requests r where l.request_id=r.id and r.owner_id=new.owner_id;
 end if;
 return new;
end $$;
revoke all on function requestflow_internal.pause_sandbox_access_loss() from public,anon,authenticated;
create trigger sandbox_pause_on_access_loss after update of subscription_status,test_invoice_paid,risk_hold on requestflow_internal.stripe_test_billing
 for each row execute function requestflow_internal.pause_sandbox_access_loss();

-- Concurrent claims and uploads also require entitlement at the final write boundary.
create function requestflow_internal.guard_sandbox_link_or_document()
returns trigger language plpgsql security definer set search_path='' as $$
declare o uuid;
begin
 select owner_id into o from public.requests where id=new.request_id;
 if not requestflow_internal.has_sandbox_access(o) then raise exception 'Active sandbox subscription required' using errcode='42501'; end if;
 return new;
end $$;
revoke all on function requestflow_internal.guard_sandbox_link_or_document() from public,anon,authenticated;
create trigger sandbox_link_guard before insert or update on requestflow_internal.recipient_links for each row execute function requestflow_internal.guard_sandbox_link_or_document();
create trigger sandbox_document_guard before insert on requestflow_internal.test_documents for each row execute function requestflow_internal.guard_sandbox_link_or_document();

