create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;

create function requestflow_internal.dispatch_due_test_reminders()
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
  where s.enabled and s.attempt_count<3 and s.next_send_at<=now() and r.status='pending'
   and lower(c.email)=lower(u.email) and u.email_confirmed_at is not null and not coalesce(u.is_anonymous,false)
   and not exists(select 1 from requestflow_internal.test_reminder_attempts a where a.request_id=r.id and (a.state='sending' or a.attempted_at>now()-interval '24 hours'))
 ) then return; end if;
 challenge:=pg_catalog.encode(extensions.gen_random_bytes(32),'hex');
 insert into requestflow_internal.scheduler_invocations(token_hash,expires_at) values(extensions.digest(challenge,'sha256'),now()+interval '2 minutes');
 -- Only a single-use 2-minute challenge is queued, not the project's admin key.
 perform net.http_post(url:='https://blrbqxvqzpchgmcxvvcp.supabase.co/functions/v1/run-email-reminders',
  headers:=jsonb_build_object('Content-Type','application/json','x-scheduler-token',challenge),
  body:='{}'::jsonb,timeout_milliseconds:=25000);
end $$;
revoke all on function requestflow_internal.dispatch_due_test_reminders() from public,anon,authenticated;
select cron.schedule('duetandem-preview-reminders','* * * * *','select requestflow_internal.dispatch_due_test_reminders();');
