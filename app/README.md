# DueTandem testing preview

Production marketing and the browser-only demo remain unchanged. This standalone app under /app/ uses Supabase Auth and owner-scoped database tables.

## Test access
- Supabase new-user self-registration is disabled. A confirmed test account was provisioned; never share or commit its credentials.
- Configure the project URL and client publishable key only. Never use a secret/service-role key.
- Sign in, save business preferences, create fictional contacts and requests, and check persisted data, completion, reopening, recurrence, and mobile layout.

## Recipient confirmations
- Create a pending request with recipient submission and owner approval as the completion requirement.
- View it, issue a private link, and copy the link. It expires after 30 days; issuing another link revokes the previous one.
- Open the link in a private browser tab, confirm the request, then refresh the owner dashboard and approve it.
- The private link is a bearer credential. Only share it with the intended recipient. Non-document requests use completion attestation only; no payment is performed.
- The database migration uses explicitly granted, token-checked RPC functions; the underlying link table is not publicly accessible.

This is not a paid production application. One test email can be sent to the verified signed-in account via the send-test-email Edge Function. It requires the Resend API key in Supabase secrets. Resend must allow the destination; its API idempotency key prevents duplicate daily test sends. Restricted scheduled test reminders are available for pending requests with the account owner as the confirmed recipient. The database cron checks once per minute; the worker sends at most three attempts per request, one per 24 hours, and pauses on ambiguous failures or request changes. No customer email, production reminder automation, payments or automatic recurring requests are enabled. No real customer records should be used yet. Owner isolation and recipient-token database tests passed. Recipient UI testing, broader security review, mobile and production readiness testing remain pending. Do not merge into main until reviewed.

## Restricted document preview
A private request-documents bucket accepts PDF/JPEG/PNG up to 5 MB. Only a pending document or expiration request addressed to the verified owner, with recipient submission and owner approval, can receive a fictional file. Uploads need a valid private link, server-side reservations and format signature checks; quotas are 3 attempts per request, 10 per day, 30 total. Owners can download and review through owner-scoped Storage SELECT; rejection reopens the request and revokes its links. Files are never publicly accessible. A confirmed owner can permanently delete approved or rejected stored files through the Storage API. Deletion is checked against Storage metadata before recording success; interrupted deletion can be retried. Stale failed or reserved uploads can be cleaned up after ten minutes. A request cannot be deleted until every stored file has been removed. Deletion history and quota counters remain; previously downloaded copies are unaffected. No malware scan, automatic retention workflow or production security review is implemented. Do not upload actual customer or sensitive documents.

## Stripe sandbox billing
The sandbox Standard plan is $29 USD monthly, business SaaS, exclusive tax via Stripe Managed Payments. No real payments or billing-based workspace gating are enabled. Use only a restricted sandbox key in Supabase Edge Function Secrets (STRIPE_TEST_API_KEY) and the dedicated Stripe webhook signing secret (STRIPE_TEST_WEBHOOK_SECRET). The server verifies the fixed test price and creates an owner-bound customer and one Checkout Session with durable idempotency. Webhooks verify raw signatures and reject live events, serially reconcile the current subscription and invoice, and record processed event IDs. Refund, dispute and early fraud warnings flag the account for review. Subscription management and actual access enforcement, signup, live tax/merchant verification, plan limits, cancellation and security review are still future production work. Expired or ambiguous checkout attempts require admin review; no automatic second subscription is created.
