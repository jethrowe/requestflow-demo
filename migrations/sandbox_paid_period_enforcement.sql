-- Access fails closed when verified monthly coverage expires, even if Stripe events are delayed.
create or replace function requestflow_internal.has_sandbox_access(p_owner uuid)
returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from auth.users u where u.id=p_owner and u.email_confirmed_at is not null and not coalesce(u.is_anonymous,false)
 and (exists(select 1 from requestflow_internal.sandbox_access_exemptions e where e.owner_id=u.id)
 or exists(select 1 from requestflow_internal.stripe_test_billing b where b.owner_id=u.id and b.subscription_status='active' and b.test_invoice_paid and b.paid_through>now() and not b.risk_hold)))
$$;

create function requestflow_internal.expire_sandbox_paid_periods()
returns void language sql security definer set search_path='' as $$
 update requestflow_internal.stripe_test_billing set test_invoice_paid=false,updated_at=now()
 where subscription_status='active' and test_invoice_paid and (paid_through is null or paid_through<=now())
 and (sync_token is null or sync_at<=now()-interval '90 seconds')
 and not exists(select 1 from requestflow_internal.sandbox_access_exemptions e where e.owner_id=stripe_test_billing.owner_id)
$$;
revoke all on function requestflow_internal.expire_sandbox_paid_periods() from public,anon,authenticated;
select cron.schedule('duetandem-sandbox-paid-expiry','*/5 * * * *','select requestflow_internal.expire_sandbox_paid_periods();');
