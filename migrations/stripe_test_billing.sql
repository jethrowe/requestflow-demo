-- Sandbox-only subscription state. Never use these records for live entitlements.
create table requestflow_internal.stripe_test_billing (
 owner_id uuid primary key references auth.users(id) on delete restrict,
 verified_email text not null,
 customer_op uuid not null default gen_random_uuid(),
 customer_started_at timestamptz not null default now(),
 stripe_customer_id text unique check(stripe_customer_id ~ '^cus_[A-Za-z0-9]+$'),
 checkout_op uuid not null unique default gen_random_uuid(),
 checkout_started_at timestamptz,
 checkout_session_id text unique check(checkout_session_id ~ '^cs_test_[A-Za-z0-9]+$'),
 subscription_id text unique check(subscription_id ~ '^sub_[A-Za-z0-9]+$'),
 checkout_status text,
 subscription_status text,
 test_invoice_paid boolean not null default false,
 risk_hold boolean not null default false,
 sync_token uuid,
 sync_at timestamptz,
 updated_at timestamptz not null default now()
);
create table requestflow_internal.stripe_test_events (
 event_id text primary key check(event_id ~ '^evt_[A-Za-z0-9]+$'),
 event_type text not null,
 owner_id uuid not null references requestflow_internal.stripe_test_billing(owner_id) on delete restrict,
 processed_at timestamptz not null default now()
);
alter table requestflow_internal.stripe_test_billing enable row level security;
alter table requestflow_internal.stripe_test_events enable row level security;
revoke all on requestflow_internal.stripe_test_billing,requestflow_internal.stripe_test_events from public,anon,authenticated;

create function public.prepare_stripe_test_customer(p_owner uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a requestflow_internal.stripe_test_billing; e text;
begin
 select email into e from auth.users where id=p_owner and email_confirmed_at is not null and not coalesce(is_anonymous,false);
 if not found or e is null then return null; end if;
 insert into requestflow_internal.stripe_test_billing(owner_id,verified_email) values(p_owner,e) on conflict(owner_id) do nothing;
 select * into a from requestflow_internal.stripe_test_billing where owner_id=p_owner for update;
 if a.stripe_customer_id is null and a.customer_started_at<now()-interval '23 hours' then return null; end if;
 return jsonb_build_object('email',a.verified_email,'customer_op',a.customer_op,'customer_id',a.stripe_customer_id);
end $$;
revoke all on function public.prepare_stripe_test_customer(uuid) from public,anon,authenticated;
grant execute on function public.prepare_stripe_test_customer(uuid) to service_role;

create function public.attach_stripe_test_customer(p_owner uuid,p_op uuid,p_customer text)
returns boolean language plpgsql security definer set search_path='' as $$
begin
 if p_customer is null or p_customer !~ '^cus_[A-Za-z0-9]+$' then return false; end if;
 update requestflow_internal.stripe_test_billing set stripe_customer_id=p_customer,updated_at=now()
 where owner_id=p_owner and customer_op=p_op and (stripe_customer_id is null or stripe_customer_id=p_customer);
 return found;
end $$;
revoke all on function public.attach_stripe_test_customer(uuid,uuid,text) from public,anon,authenticated;
grant execute on function public.attach_stripe_test_customer(uuid,uuid,text) to service_role;

create function public.prepare_stripe_test_checkout(p_owner uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a requestflow_internal.stripe_test_billing;
begin
 select * into a from requestflow_internal.stripe_test_billing where owner_id=p_owner for update;
 if not found or a.stripe_customer_id is null or a.risk_hold then return null; end if;
 if a.subscription_id is not null then return jsonb_build_object('subscribed',true); end if;
 if a.checkout_session_id is null and a.checkout_started_at is not null and a.checkout_started_at<now()-interval '23 hours' then return null; end if;
 if a.checkout_started_at is null then update requestflow_internal.stripe_test_billing set checkout_started_at=now(),updated_at=now() where owner_id=p_owner; end if;
 return jsonb_build_object('customer_id',a.stripe_customer_id,'checkout_op',a.checkout_op,'session_id',a.checkout_session_id);
end $$;
revoke all on function public.prepare_stripe_test_checkout(uuid) from public,anon,authenticated;
grant execute on function public.prepare_stripe_test_checkout(uuid) to service_role;

create function public.attach_stripe_test_checkout(p_owner uuid,p_op uuid,p_session text)
returns boolean language plpgsql security definer set search_path='' as $$
begin
 if p_session is null or p_session !~ '^cs_test_[A-Za-z0-9]+$' then return false; end if;
 update requestflow_internal.stripe_test_billing set checkout_session_id=p_session,updated_at=now()
 where owner_id=p_owner and checkout_op=p_op and checkout_started_at is not null and (checkout_session_id is null or checkout_session_id=p_session);
 return found;
end $$;
revoke all on function public.attach_stripe_test_checkout(uuid,uuid,text) from public,anon,authenticated;
grant execute on function public.attach_stripe_test_checkout(uuid,uuid,text) to service_role;

-- Serialize reconciliation per customer. An expired lease can be retried.
create function public.claim_stripe_test_event(p_customer text,p_event text)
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
 return jsonb_build_object('owner',a.owner_id,'nonce',n,'checkout_op',a.checkout_op,'checkout_session_id',a.checkout_session_id,'subscription_id',a.subscription_id);
end $$;
revoke all on function public.claim_stripe_test_event(text,text) from public,anon,authenticated;
grant execute on function public.claim_stripe_test_event(text,text) to service_role;

create function public.finish_stripe_test_event(p_owner uuid,p_nonce uuid,p_event text,p_type text,p_session text,p_checkout_status text,p_subscription text,p_status text,p_paid boolean,p_risk boolean)
returns boolean language plpgsql security definer set search_path='' as $$
declare a requestflow_internal.stripe_test_billing;
begin
 select * into a from requestflow_internal.stripe_test_billing where owner_id=p_owner and sync_token=p_nonce for update;
 if not found then return false; end if;
 if p_session is not null and a.checkout_session_id is not null and a.checkout_session_id<>p_session then return false; end if;
 if p_subscription is not null and a.subscription_id is not null and a.subscription_id<>p_subscription then return false; end if;
 if p_status is not null and p_status not in ('incomplete','incomplete_expired','trialing','active','past_due','canceled','unpaid','paused') then return false; end if;
 if p_subscription is not null and (p_status is null or p_paid is null) then return false; end if;
 update requestflow_internal.stripe_test_billing set checkout_session_id=coalesce(a.checkout_session_id,p_session),
 checkout_status=coalesce(p_checkout_status,a.checkout_status),subscription_id=coalesce(a.subscription_id,p_subscription),
 subscription_status=coalesce(p_status,a.subscription_status),
 test_invoice_paid=coalesce(p_paid,a.test_invoice_paid),risk_hold=a.risk_hold or coalesce(p_risk,false),
 sync_token=null,sync_at=null,updated_at=now() where owner_id=p_owner;
 insert into requestflow_internal.stripe_test_events(event_id,event_type,owner_id) values(p_event,p_type,p_owner) on conflict(event_id) do nothing;
 return true;
end $$;
revoke all on function public.finish_stripe_test_event(uuid,uuid,text,text,text,text,text,text,boolean,boolean) from public,anon,authenticated;
grant execute on function public.finish_stripe_test_event(uuid,uuid,text,text,text,text,text,text,boolean,boolean) to service_role;

create function public.release_stripe_test_event(p_owner uuid,p_nonce uuid)
returns boolean language plpgsql security definer set search_path='' as $$
begin
 update requestflow_internal.stripe_test_billing set sync_token=null,sync_at=null where owner_id=p_owner and sync_token=p_nonce;
 return found;
end $$;
revoke all on function public.release_stripe_test_event(uuid,uuid) from public,anon,authenticated;
grant execute on function public.release_stripe_test_event(uuid,uuid) to service_role;

create function public.get_stripe_test_billing()
returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce((select jsonb_build_object('checkout_started',checkout_started_at is not null,'checkout_status',checkout_status,
 'subscription_status',subscription_status,'invoice_paid',test_invoice_paid,'review_required',risk_hold,'updated_at',updated_at,
 'event_count',(select count(*) from requestflow_internal.stripe_test_events e where e.owner_id=a.owner_id))
 from requestflow_internal.stripe_test_billing a where a.owner_id=auth.uid()),jsonb_build_object('checkout_started',false,'invoice_paid',false,'event_count',0))
$$;
revoke all on function public.get_stripe_test_billing() from public,anon,authenticated;
grant execute on function public.get_stripe_test_billing() to authenticated;
