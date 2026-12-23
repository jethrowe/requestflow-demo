-- Sandbox-only: verified invoice coverage is tracked separately from subscription status.
alter table requestflow_internal.stripe_test_billing add column paid_through timestamptz;
create function public.finish_stripe_test_event_with_period(p_owner uuid,p_nonce uuid,p_event text,p_type text,p_session text,p_checkout_status text,p_subscription text,p_status text,p_paid boolean,p_risk boolean,p_paid_through timestamptz)
returns boolean language plpgsql security definer set search_path='' as $$
declare a requestflow_internal.stripe_test_billing;
begin
 select * into a from requestflow_internal.stripe_test_billing where owner_id=p_owner and sync_token=p_nonce for update;
 if not found then return false; end if;
 if p_session is not null and a.checkout_session_id is not null and a.checkout_session_id<>p_session then return false; end if;
 if p_subscription is not null and a.subscription_id is not null and a.subscription_id<>p_subscription then return false; end if;
 if p_status is not null and p_status not in ('incomplete','incomplete_expired','trialing','active','past_due','canceled','unpaid','paused') then return false; end if;
 if p_subscription is not null and (p_status is null or p_paid is null) then return false; end if;
 if p_paid is true and p_paid_through is null then return false; end if;
 if p_paid_through is not null and (p_subscription is null or p_paid is not true) then return false; end if;
 update requestflow_internal.stripe_test_billing set checkout_session_id=coalesce(a.checkout_session_id,p_session),
 checkout_status=coalesce(p_checkout_status,a.checkout_status),subscription_id=coalesce(a.subscription_id,p_subscription),
 subscription_status=coalesce(p_status,a.subscription_status),
 test_invoice_paid=coalesce(p_paid,a.test_invoice_paid),paid_through=case when p_subscription is not null then p_paid_through else a.paid_through end,risk_hold=a.risk_hold or coalesce(p_risk,false),
 sync_token=null,sync_at=null,updated_at=now() where owner_id=p_owner;
 insert into requestflow_internal.stripe_test_events(event_id,event_type,owner_id) values(p_event,p_type,p_owner) on conflict(event_id) do nothing;
 return true;
end $$;
revoke all on function public.finish_stripe_test_event_with_period(uuid,uuid,text,text,text,text,text,text,boolean,boolean,timestamptz) from public,anon,authenticated;
grant execute on function public.finish_stripe_test_event_with_period(uuid,uuid,text,text,text,text,text,text,boolean,boolean,timestamptz) to service_role;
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
   checkout_session_id=null,subscription_id=null,checkout_status=null,subscription_status=null,test_invoice_paid=false,paid_through=null,
   sync_token=null,sync_at=null,updated_at=now() where owner_id=p_owner returning * into a;
 elsif a.subscription_id is not null then return jsonb_build_object('subscribed',true); end if;
 if a.checkout_session_id is null and a.checkout_started_at is not null and a.checkout_started_at<now()-interval '23 hours' then return null; end if;
 if a.checkout_started_at is null then update requestflow_internal.stripe_test_billing set checkout_started_at=now(),updated_at=now() where owner_id=p_owner; end if;
 return jsonb_build_object('customer_id',a.stripe_customer_id,'checkout_op',a.checkout_op,'session_id',a.checkout_session_id);
end $$;
create or replace function public.get_stripe_test_billing()
returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce((select jsonb_build_object('checkout_started',checkout_started_at is not null,'checkout_status',checkout_status,
 'subscription_status',subscription_status,'can_restart',not risk_hold and ((subscription_status='canceled' and subscription_id is not null and checkout_status='complete' and checkout_session_id is not null) or (subscription_id is null and checkout_status='expired' and checkout_session_id is not null)),'invoice_paid',test_invoice_paid,'paid_through',paid_through,'review_required',risk_hold,'updated_at',updated_at,
 'event_count',(select count(*) from requestflow_internal.stripe_test_events e where e.owner_id=a.owner_id))
 from requestflow_internal.stripe_test_billing a where a.owner_id=auth.uid()),jsonb_build_object('checkout_started',false,'invoice_paid',false,'event_count',0))
$$;
