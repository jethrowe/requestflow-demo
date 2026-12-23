-- Scheduled Stripe reads repair missed lifecycle updates. No payment or checkout is created.
alter table requestflow_internal.stripe_test_billing
 add column next_reconcile_at timestamptz not null default now(),
 add column last_reconciled_at timestamptz;
create index stripe_test_billing_reconcile_idx on requestflow_internal.stripe_test_billing(next_reconcile_at);
create table requestflow_internal.stripe_reconcile_invocations(
 token_hash bytea primary key, expires_at timestamptz not null
);
alter table requestflow_internal.stripe_reconcile_invocations enable row level security;
revoke all on requestflow_internal.stripe_reconcile_invocations from public,anon,authenticated;

create function requestflow_internal.dispatch_stripe_test_reconciliation()
returns void language plpgsql security definer set search_path='' as $$
declare challenge text;
begin
 perform pg_catalog.pg_advisory_xact_lock(72202167);
 delete from requestflow_internal.stripe_reconcile_invocations where expires_at<=now();
 if exists(select 1 from requestflow_internal.stripe_reconcile_invocations) then return; end if;
 if not exists(select 1 from requestflow_internal.stripe_test_billing b where b.stripe_customer_id is not null
  and (b.subscription_id is not null or b.checkout_session_id is not null)
  and coalesce(b.subscription_status,'') not in ('canceled','incomplete_expired')
  and coalesce(b.checkout_status,'')<>'expired' and not b.risk_hold
  and b.next_reconcile_at<=now() and (b.sync_token is null or b.sync_at<=now()-interval '90 seconds')) then return; end if;
 challenge:=pg_catalog.encode(extensions.gen_random_bytes(32),'hex');
 insert into requestflow_internal.stripe_reconcile_invocations(token_hash,expires_at)
  values(extensions.digest(challenge,'sha256'),now()+interval '2 minutes');
 perform net.http_post(url:='https://blrbqxvqzpchgmcxvvcp.supabase.co/functions/v1/reconcile-stripe-test',
   headers:=jsonb_build_object('Content-Type','application/json','x-scheduler-token',challenge),
   body:='{}'::jsonb,timeout_milliseconds:=25000);
end $$;
revoke all on function requestflow_internal.dispatch_stripe_test_reconciliation() from public,anon,authenticated;

create function public.claim_stripe_test_reconciliation(p_invocation_token text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a requestflow_internal.stripe_test_billing; n uuid;
begin
 if p_invocation_token is null or p_invocation_token !~ '^[0-9a-f]{64}$' then return null; end if;
 delete from requestflow_internal.stripe_reconcile_invocations where token_hash=extensions.digest(p_invocation_token,'sha256') and expires_at>now();
 if not found then return null; end if;
 select * into a from requestflow_internal.stripe_test_billing b where b.stripe_customer_id is not null
  and (b.subscription_id is not null or b.checkout_session_id is not null)
  and coalesce(b.subscription_status,'') not in ('canceled','incomplete_expired')
  and coalesce(b.checkout_status,'')<>'expired' and not b.risk_hold
  and b.next_reconcile_at<=now() and (b.sync_token is null or b.sync_at<=now()-interval '90 seconds')
 order by b.next_reconcile_at,b.owner_id limit 1 for update skip locked;
 if not found then return null; end if;
 n:=gen_random_uuid();
 -- One account per scheduler tick; retry after 30 minutes even on provider failure.
 update requestflow_internal.stripe_test_billing set sync_token=n,sync_at=now(),next_reconcile_at=now()+interval '30 minutes' where owner_id=a.owner_id;
 return jsonb_build_object('owner',a.owner_id,'nonce',n,'customer',a.stripe_customer_id,'checkout_op',a.checkout_op,'checkout_session_id',a.checkout_session_id,'subscription_id',a.subscription_id);
end $$;
revoke all on function public.claim_stripe_test_reconciliation(text) from public,anon,authenticated;
grant execute on function public.claim_stripe_test_reconciliation(text) to service_role;

create function public.finish_stripe_test_reconciliation(p_owner uuid,p_nonce uuid,p_session text,p_checkout_status text,p_subscription text,p_status text,p_paid boolean,p_paid_through timestamptz)
returns boolean language plpgsql security definer set search_path='' as $$
declare a requestflow_internal.stripe_test_billing;
begin
 select * into a from requestflow_internal.stripe_test_billing where owner_id=p_owner and sync_token=p_nonce for update;
 if not found then return false; end if;
 if p_session is not null and a.checkout_session_id is not null and a.checkout_session_id<>p_session then return false; end if;
 if a.subscription_id is not null and a.subscription_id is distinct from p_subscription then return false; end if;
 if p_status is not null and p_status not in ('incomplete','incomplete_expired','trialing','active','past_due','canceled','unpaid','paused') then return false; end if;
 if p_subscription is not null and (p_status is null or p_paid is null) then return false; end if;
 if p_paid is true and p_paid_through is null then return false; end if;
 if p_paid_through is not null and (p_subscription is null or p_paid is not true) then return false; end if;
 update requestflow_internal.stripe_test_billing set checkout_session_id=coalesce(a.checkout_session_id,p_session),
 checkout_status=coalesce(p_checkout_status,a.checkout_status),subscription_id=coalesce(a.subscription_id,p_subscription),
 subscription_status=coalesce(p_status,a.subscription_status),
 test_invoice_paid=coalesce(p_paid,a.test_invoice_paid),paid_through=case when p_subscription is not null then p_paid_through else a.paid_through end,last_reconciled_at=now(),
 sync_token=null,sync_at=null,updated_at=now() where owner_id=p_owner;
 return true;
end $$;
revoke all on function public.finish_stripe_test_reconciliation(uuid,uuid,text,text,text,text,boolean,timestamptz) from public,anon,authenticated;
grant execute on function public.finish_stripe_test_reconciliation(uuid,uuid,text,text,text,text,boolean,timestamptz) to service_role;
create or replace function public.get_stripe_test_billing()
returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce((select jsonb_build_object('checkout_started',checkout_started_at is not null,'checkout_status',checkout_status,
 'subscription_status',subscription_status,'can_restart',not risk_hold and ((subscription_status='canceled' and subscription_id is not null and checkout_status='complete' and checkout_session_id is not null) or (subscription_id is null and checkout_status='expired' and checkout_session_id is not null)),'invoice_paid',test_invoice_paid,'paid_through',paid_through,'last_reconciled_at',last_reconciled_at,'review_required',risk_hold,'updated_at',updated_at,
 'event_count',(select count(*) from requestflow_internal.stripe_test_events e where e.owner_id=a.owner_id))
 from requestflow_internal.stripe_test_billing a where a.owner_id=auth.uid()),jsonb_build_object('checkout_started',false,'invoice_paid',false,'event_count',0))
$$;
create or replace function public.prepare_stripe_test_checkout(p_owner uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a requestflow_internal.stripe_test_billing;
begin
 select * into a from requestflow_internal.stripe_test_billing where owner_id=p_owner for update;
 if not found or a.stripe_customer_id is null or a.risk_hold then return null; end if;
 -- Only previously verified terminal attempts can be replaced. Hold the same row
 -- lock used by reconciliation, and retain the old Stripe identifiers.
 if a.sync_token is not null and a.sync_at>now()-interval '90 seconds' then return null; end if;
 if (a.subscription_status='canceled' and a.subscription_id is not null and a.checkout_status='complete' and a.checkout_session_id is not null)
 or (a.subscription_id is null and a.checkout_status='expired' and a.checkout_session_id is not null) then
  insert into requestflow_internal.stripe_test_attempt_history(owner_id,checkout_op,checkout_session_id,subscription_id,terminal_status)
   values(a.owner_id,a.checkout_op,a.checkout_session_id,a.subscription_id,coalesce(a.subscription_status,a.checkout_status));
  update requestflow_internal.stripe_test_billing set checkout_op=gen_random_uuid(),checkout_started_at=null,
   checkout_session_id=null,subscription_id=null,checkout_status=null,subscription_status=null,test_invoice_paid=false,paid_through=null,next_reconcile_at=now(),last_reconciled_at=null,
   sync_token=null,sync_at=null,updated_at=now() where owner_id=p_owner returning * into a;
 elsif a.subscription_id is not null then return jsonb_build_object('subscribed',true); end if;
 if a.checkout_session_id is null and a.checkout_started_at is not null and a.checkout_started_at<now()-interval '23 hours' then return null; end if;
 if a.checkout_started_at is null then update requestflow_internal.stripe_test_billing set checkout_started_at=now(),updated_at=now() where owner_id=p_owner; end if;
 return jsonb_build_object('customer_id',a.stripe_customer_id,'checkout_op',a.checkout_op,'session_id',a.checkout_session_id);
end $$;

select cron.schedule('duetandem-sandbox-billing-reconcile','*/5 * * * *','select requestflow_internal.dispatch_stripe_test_reconciliation();');
