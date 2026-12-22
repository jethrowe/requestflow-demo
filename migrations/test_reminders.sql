-- Preview-only automation. The recipient must be the verified workspace owner.
-- A private schedule and audit table are not exposed to the browser.
create table requestflow_internal.test_reminder_schedules(
  request_id uuid primary key references public.requests(id) on delete cascade,
  enabled boolean not null default true,
  next_send_at timestamptz not null,
  attempt_count integer not null default 0 check (attempt_count between 0 and 3),
  updated_at timestamptz not null default now()
);
create table requestflow_internal.test_reminder_attempts(
  id uuid primary key default gen_random_uuid(),
  request_id uuid not null references public.requests(id) on delete cascade,
  attempted_at timestamptz not null default now(),
  finished_at timestamptz,
  state text not null default 'sending' check(state in ('sending','accepted','failed','uncertain')),
  provider_id text,
  failure text
);
create index test_reminder_attempt_request_idx on requestflow_internal.test_reminder_attempts(request_id,attempted_at desc);
create table requestflow_internal.scheduler_invocations(
  token_hash bytea primary key,
  expires_at timestamptz not null
);
alter table requestflow_internal.test_reminder_schedules enable row level security;
alter table requestflow_internal.test_reminder_attempts enable row level security;
alter table requestflow_internal.scheduler_invocations enable row level security;
revoke all on requestflow_internal.test_reminder_schedules, requestflow_internal.test_reminder_attempts, requestflow_internal.scheduler_invocations from public,anon,authenticated;

-- Allow valid earlier reminder links to remain usable. Manual link creation
-- replaces all previous links; manual revocation and recipient changes still revoke all.
alter table requestflow_internal.recipient_links drop constraint recipient_links_pkey;
alter table requestflow_internal.recipient_links add primary key(token_hash);
create index recipient_links_request_idx on requestflow_internal.recipient_links(request_id);
create or replace function public.issue_recipient_link(p_request_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare v_token text; v_expiry timestamptz; v_request public.requests;
begin
 select * into v_request from public.requests where id=p_request_id and owner_id=auth.uid() for update;
 if not found or v_request.status<>'pending' then raise exception 'Request unavailable' using errcode='P0001'; end if;
 v_token:=pg_catalog.encode(extensions.gen_random_bytes(32),'hex'); v_expiry:=now()+interval '30 days';
 delete from requestflow_internal.recipient_links where request_id=p_request_id;
 insert into requestflow_internal.recipient_links(request_id,token_hash,expires_at)
 values(p_request_id,extensions.digest(v_token,'sha256'),v_expiry);
 return jsonb_build_object('token',v_token,'expires_at',v_expiry);
end $$;
revoke all on function public.issue_recipient_link(uuid) from public,anon,authenticated;
grant execute on function public.issue_recipient_link(uuid) to authenticated;

create function public.enable_test_reminders(p_request_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.requests; scheduled timestamptz; last_at timestamptz; s requestflow_internal.test_reminder_schedules;
begin
 select * into r from public.requests where id=p_request_id and owner_id=auth.uid() for update;
 if not found or r.status<>'pending' then raise exception 'Request unavailable'; end if;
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
end $$;
revoke all on function public.enable_test_reminders(uuid) from public,anon,authenticated;
grant execute on function public.enable_test_reminders(uuid) to authenticated;

create function public.pause_test_reminders(p_request_id uuid)
returns boolean language plpgsql security definer set search_path='' as $$
begin
 perform 1 from public.requests where id=p_request_id and owner_id=auth.uid() for update;
 if not found then raise exception 'Request unavailable'; end if;
 update requestflow_internal.test_reminder_schedules set enabled=false,updated_at=now() where request_id=p_request_id;
 return true;
end $$;
revoke all on function public.pause_test_reminders(uuid) from public,anon,authenticated;
grant execute on function public.pause_test_reminders(uuid) to authenticated;

create function public.get_test_reminder_status(p_request_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare s requestflow_internal.test_reminder_schedules; a jsonb;
begin
 if not exists(select 1 from public.requests where id=p_request_id and owner_id=auth.uid()) then raise exception 'Request unavailable'; end if;
 select * into s from requestflow_internal.test_reminder_schedules where request_id=p_request_id;
 select coalesce(jsonb_agg(jsonb_build_object('state',state,'attempted_at',attempted_at,'finished_at',finished_at,'failure',failure) order by attempted_at desc),'[]'::jsonb)
 into a from requestflow_internal.test_reminder_attempts where request_id=p_request_id;
 return jsonb_build_object('enabled',coalesce(s.enabled,false),'next_send_at',s.next_send_at,'attempt_count',coalesce(s.attempt_count,0),'attempts',a);
end $$;
revoke all on function public.get_test_reminder_status(uuid) from public,anon,authenticated;
grant execute on function public.get_test_reminder_status(uuid) to authenticated;

-- Stop future reminders upon any request edit, recipient edit, or completion.
create function requestflow_internal.pause_on_request_change()
returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.title is distinct from old.title or new.instructions is distinct from old.instructions or
    new.due_date is distinct from old.due_date or new.contact_id is distinct from old.contact_id or
    new.reminder_days is distinct from old.reminder_days or new.completion_requirement is distinct from old.completion_requirement or
    new.request_type is distinct from old.request_type or new.status is distinct from old.status then
  update requestflow_internal.test_reminder_schedules set enabled=false,updated_at=now() where request_id=new.id;
 end if;
 return new;
end $$;
revoke all on function requestflow_internal.pause_on_request_change() from public,anon,authenticated;
create trigger requests_pause_test_reminder after update on public.requests for each row execute function requestflow_internal.pause_on_request_change();

create function requestflow_internal.pause_on_contact_change()
returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.email is distinct from old.email or new.name is distinct from old.name then
  update requestflow_internal.test_reminder_schedules s set enabled=false,updated_at=now()
   from public.requests r where s.request_id=r.id and r.contact_id=new.id and r.owner_id=new.owner_id;
 end if;
 return new;
end $$;
revoke all on function requestflow_internal.pause_on_contact_change() from public,anon,authenticated;
create trigger contacts_pause_test_reminder after update on public.contacts for each row execute function requestflow_internal.pause_on_contact_change();

-- This function only accepts short-lived, single-use challenges created by
-- the internal scheduler. The service role is needed to call it.
create function public.claim_test_reminder(p_invocation_token text)
returns jsonb language plpgsql security definer set search_path='' as $$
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
 where s.enabled and s.attempt_count<3 and s.next_send_at<=now() and r.status='pending'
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
end $$;
revoke all on function public.claim_test_reminder(text) from public,anon,authenticated;
grant execute on function public.claim_test_reminder(text) to service_role;

create function public.finish_test_reminder(p_attempt_id uuid,p_accepted boolean,p_provider_id text,p_failure text)
returns boolean language plpgsql security definer set search_path='' as $$
declare rid uuid;
begin
 update requestflow_internal.test_reminder_attempts set
   state=case when p_accepted then 'accepted' else 'failed' end,finished_at=now(),
   provider_id=case when p_accepted then left(p_provider_id,100) else null end,
   failure=case when not p_accepted then left(p_failure,80) else null end
 where id=p_attempt_id and state='sending' returning request_id into rid;
 if not found then return false; end if;
 if not p_accepted then update requestflow_internal.test_reminder_schedules set enabled=false,updated_at=now() where request_id=rid; end if;
 return true;
end $$;
revoke all on function public.finish_test_reminder(uuid,boolean,text,text) from public,anon,authenticated;
grant execute on function public.finish_test_reminder(uuid,boolean,text,text) to service_role;
