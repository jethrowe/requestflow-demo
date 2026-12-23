-- Sandbox only: keep prior terminal checkout identifiers for replay-safe re-enrollment.
create table requestflow_internal.stripe_test_attempt_history (
 owner_id uuid not null references requestflow_internal.stripe_test_billing(owner_id) on delete restrict,
 checkout_op uuid primary key,
 checkout_session_id text unique not null check(checkout_session_id ~ '^cs_test_[A-Za-z0-9]+$'),
 subscription_id text unique check(subscription_id ~ '^sub_[A-Za-z0-9]+$'),
 terminal_status text not null check(terminal_status in ('canceled','expired')),
 archived_at timestamptz not null default now(),
 check((terminal_status='canceled')=(subscription_id is not null))
);
create index stripe_test_attempt_history_owner_idx on requestflow_internal.stripe_test_attempt_history(owner_id);
alter table requestflow_internal.stripe_test_attempt_history enable row level security;
revoke all on requestflow_internal.stripe_test_attempt_history from public,anon,authenticated;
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
   checkout_session_id=null,subscription_id=null,checkout_status=null,subscription_status=null,test_invoice_paid=false,
   sync_token=null,sync_at=null,updated_at=now() where owner_id=p_owner returning * into a;
 elsif a.subscription_id is not null then return jsonb_build_object('subscribed',true); end if;
 if a.checkout_session_id is null and a.checkout_started_at is not null and a.checkout_started_at<now()-interval '23 hours' then return null; end if;
 if a.checkout_started_at is null then update requestflow_internal.stripe_test_billing set checkout_started_at=now(),updated_at=now() where owner_id=p_owner; end if;
 return jsonb_build_object('customer_id',a.stripe_customer_id,'checkout_op',a.checkout_op,'session_id',a.checkout_session_id);
end $$;
create or replace function public.claim_stripe_test_event(p_customer text,p_event text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a requestflow_internal.stripe_test_billing; n uuid;
begin
 if p_event is null or p_event !~ '^evt_[A-Za-z0-9]+$' then return null; end if;
 select * into a from requestflow_internal.stripe_test_billing where stripe_customer_id=p_customer for update;
 if not found then return jsonb_build_object('ignore',true); end if;
 if exists(select 1 from requestflow_internal.stripe_test_events where event_id=p_event) then return jsonb_build_object('ignore',true); end if;
 if a.sync_token is not null and a.sync_at>now()-interval '90 seconds' then return null; end if;
 n:=gen_random_uuid();
 update requestflow_internal.stripe_test_billing set sync_token=n,sync_at=now() where owner_id=a.owner_id;
 return jsonb_build_object('owner',a.owner_id,'nonce',n,'checkout_op',a.checkout_op,'checkout_session_id',a.checkout_session_id,'subscription_id',a.subscription_id,'archived',coalesce((select jsonb_agg(jsonb_build_object('session_id',h.checkout_session_id,'subscription_id',h.subscription_id)) from requestflow_internal.stripe_test_attempt_history h where h.owner_id=a.owner_id),'[]'::jsonb));
end $$;
create or replace function public.get_stripe_test_billing()
returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce((select jsonb_build_object('checkout_started',checkout_started_at is not null,'checkout_status',checkout_status,
 'subscription_status',subscription_status,'can_restart',not risk_hold and ((subscription_status='canceled' and subscription_id is not null and checkout_status='complete' and checkout_session_id is not null) or (subscription_id is null and checkout_status='expired' and checkout_session_id is not null)),'invoice_paid',test_invoice_paid,'review_required',risk_hold,'updated_at',updated_at,
 'event_count',(select count(*) from requestflow_internal.stripe_test_events e where e.owner_id=a.owner_id))
 from requestflow_internal.stripe_test_billing a where a.owner_id=auth.uid()),jsonb_build_object('checkout_started',false,'invoice_paid',false,'event_count',0))
$$;
