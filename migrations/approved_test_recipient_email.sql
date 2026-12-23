-- Test email delivery to explicitly approved addresses only; no public recipient sending.
create table requestflow_internal.test_recipient_allowlist(
 owner_id uuid not null references auth.users(id) on delete cascade,
 email text not null check(email=lower(btrim(email)) and length(email)<=254 and position('@' in email)>1),
 authorized_at timestamptz not null default now(),
 primary key(owner_id,email)
);
create table requestflow_internal.test_recipient_suppressions(
 owner_id uuid not null references auth.users(id) on delete cascade,
 email text not null check(email=lower(btrim(email))),
 suppressed_at timestamptz not null default now(),
 primary key(owner_id,email)
);
alter table requestflow_internal.test_recipient_allowlist enable row level security;
alter table requestflow_internal.test_recipient_suppressions enable row level security;
revoke all on requestflow_internal.test_recipient_allowlist,requestflow_internal.test_recipient_suppressions from public,anon,authenticated;

create function requestflow_internal.test_recipient_approved(p_owner uuid,p_email text)
returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from auth.users u where u.id=p_owner and u.email_confirmed_at is not null and not coalesce(u.is_anonymous,false)
  and (lower(u.email)=lower(btrim(p_email)) or exists(select 1 from requestflow_internal.test_recipient_allowlist a where a.owner_id=p_owner and a.email=lower(btrim(p_email)))))
$$;
revoke all on function requestflow_internal.test_recipient_approved(uuid,text) from public,anon,authenticated;

create function requestflow_internal.test_recipient_can_email(p_owner uuid,p_email text)
returns boolean language sql stable security definer set search_path='' as $$
 select requestflow_internal.test_recipient_approved(p_owner,p_email)
 and not exists(select 1 from requestflow_internal.test_recipient_suppressions s where s.owner_id=p_owner and s.email=lower(btrim(p_email)))
$$;
revoke all on function requestflow_internal.test_recipient_can_email(uuid,text) from public,anon,authenticated;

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
 select r.id,r.title,r.due_date,r.reminder_days,c.name as recipient_name,lower(btrim(c.email)) as email,
        coalesce(b.business_name,'DueTandem test business') as business_name,s.attempt_count
 into job
 from requestflow_internal.test_reminder_schedules s
 join public.requests r on r.id=s.request_id
 join public.contacts c on c.id=r.contact_id and c.owner_id=r.owner_id
 join auth.users u on u.id=r.owner_id
 left join public.business_profiles b on b.owner_id=r.owner_id
 where requestflow_internal.has_sandbox_access(r.owner_id) and s.enabled and s.attempt_count<3 and s.next_send_at<=now() and r.status='pending'
   and requestflow_internal.test_recipient_can_email(r.owner_id,c.email)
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
   where c.id=r.contact_id and c.owner_id=r.owner_id and requestflow_internal.test_recipient_can_email(r.owner_id,c.email)) then
   raise exception 'Test email address is not approved or has opted out';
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

create or replace function requestflow_internal.dispatch_due_test_reminders()
returns void language plpgsql security definer set search_path='' as $$
declare challenge text;
begin
 -- A claimed job never retries automatically after an ambiguous outcome.
 with uncertain as (
  update requestflow_internal.test_reminder_attempts
    set state='uncertain',finished_at=now(),failure='provider outcome unknown'
    where state='sending' and attempted_at<now()-interval '5 minutes' returning request_id
 )
 update requestflow_internal.test_reminder_schedules s set enabled=false,updated_at=now()
 from uncertain u where s.request_id=u.request_id;
 delete from requestflow_internal.scheduler_invocations where expires_at<=now();
 if exists(select 1 from requestflow_internal.scheduler_invocations) then return; end if;
 if (select count(*) from requestflow_internal.test_reminder_attempts where attempted_at>now()-interval '24 hours')>=10 then return; end if;
 if not exists(
  select 1 from requestflow_internal.test_reminder_schedules s
  join public.requests r on r.id=s.request_id
  join public.contacts c on c.id=r.contact_id and c.owner_id=r.owner_id
  join auth.users u on u.id=r.owner_id
  where requestflow_internal.has_sandbox_access(r.owner_id) and s.enabled and s.attempt_count<3 and s.next_send_at<=now() and r.status='pending'
   and requestflow_internal.test_recipient_can_email(r.owner_id,c.email)
   and not exists(select 1 from requestflow_internal.test_reminder_attempts a where a.request_id=r.id and (a.state='sending' or a.attempted_at>now()-interval '24 hours'))
 ) then return; end if;
 challenge:=pg_catalog.encode(extensions.gen_random_bytes(32),'hex');
 insert into requestflow_internal.scheduler_invocations(token_hash,expires_at) values(extensions.digest(challenge,'sha256'),now()+interval '2 minutes');
 -- Only a single-use 2-minute challenge is queued, not the project's admin key.
 perform net.http_post(url:='https://blrbqxvqzpchgmcxvvcp.supabase.co/functions/v1/run-email-reminders',
  headers:=jsonb_build_object('Content-Type','application/json','x-scheduler-token',challenge),
  body:='{}'::jsonb,timeout_milliseconds:=25000);
end $$;
create or replace function public.get_test_reminder_status(p_request_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare s requestflow_internal.test_reminder_schedules; a jsonb; approved boolean; suppressed boolean;
begin
 if not exists(select 1 from public.requests where id=p_request_id and owner_id=auth.uid()) then raise exception 'Request unavailable'; end if;
 select * into s from requestflow_internal.test_reminder_schedules where request_id=p_request_id;
 select requestflow_internal.test_recipient_approved(r.owner_id,c.email),
 exists(select 1 from requestflow_internal.test_recipient_suppressions x where x.owner_id=r.owner_id and x.email=lower(btrim(c.email)))
 into approved,suppressed from public.requests r join public.contacts c on c.id=r.contact_id and c.owner_id=r.owner_id where r.id=p_request_id and r.owner_id=auth.uid();
 select coalesce(jsonb_agg(jsonb_build_object('state',state,'attempted_at',attempted_at,'finished_at',finished_at,'failure',failure) order by attempted_at desc),'[]'::jsonb)
 into a from requestflow_internal.test_reminder_attempts where request_id=p_request_id;
 return jsonb_build_object('enabled',coalesce(s.enabled,false),'eligible',coalesce(approved and not suppressed,false),'opted_out',coalesce(suppressed,false),'next_send_at',s.next_send_at,'attempt_count',coalesce(s.attempt_count,0),'attempts',a);
end $$;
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
  'can_stop_reminders',requestflow_internal.test_recipient_can_email(r.owner_id,c.email),
  'reminders_opted_out',exists(select 1 from requestflow_internal.test_recipient_suppressions x where x.owner_id=r.owner_id and x.email=lower(btrim(c.email))),
  'rejection_note',case when r.status='pending' then (select d.rejection_note from requestflow_internal.test_documents d where d.request_id=r.id and d.state='rejected' order by d.created_at desc limit 1) else null end)
 from requestflow_internal.recipient_links l join public.requests r on r.id=l.request_id
 join public.contacts c on c.id=r.contact_id and c.owner_id=r.owner_id
 left join public.business_profiles b on b.owner_id=r.owner_id
 where requestflow_internal.has_sandbox_access(r.owner_id) and p_token ~ '^[0-9a-f]{64}$' and l.token_hash=extensions.digest(p_token,'sha256') and l.expires_at>now()
$function$;


-- Anyone holding the valid private recipient link can stop future test emails
-- from that workspace to the addressed recipient; cannot re-enable delivery.
create function public.stop_test_recipient_reminders(p_token text)
returns boolean language plpgsql security definer set search_path='' as $$
declare rid uuid; owner uuid; addr text;
begin
 if p_token is null or p_token !~ '^[0-9a-f]{64}$' then return false; end if;
 select l.request_id into rid from requestflow_internal.recipient_links l
 where token_hash=extensions.digest(p_token,'sha256') and expires_at>now();
 if not found then return false; end if;
 select r.owner_id,lower(btrim(c.email)) into owner,addr from public.requests r join public.contacts c on c.id=r.contact_id and c.owner_id=r.owner_id
 where r.id=rid for update of r;
 if not found or not requestflow_internal.test_recipient_approved(owner,addr) then return false; end if;
 perform 1 from requestflow_internal.recipient_links l where l.request_id=rid and l.token_hash=extensions.digest(p_token,'sha256') and l.expires_at>now() for update;
 if not found then return false; end if;
 insert into requestflow_internal.test_recipient_suppressions(owner_id,email) values(owner,addr) on conflict do nothing;
 update requestflow_internal.test_reminder_schedules s set enabled=false,updated_at=now()
 from public.requests r join public.contacts c on c.id=r.contact_id and c.owner_id=r.owner_id
 where r.id=s.request_id and r.owner_id=owner and lower(btrim(c.email))=addr;
 return true;
end $$;
revoke all on function public.stop_test_recipient_reminders(text) from public,anon,authenticated;
grant execute on function public.stop_test_recipient_reminders(text) to anon,authenticated;
