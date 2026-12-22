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
- The private link is a bearer credential. Only share it with the intended recipient. No file upload or payment is performed; this is a completion attestation only.
- The database migration uses explicitly granted, token-checked RPC functions; the underlying link table is not publicly accessible.

This is not a paid production application. One test email can be sent to the verified signed-in account via the send-test-email Edge Function. It requires the Resend API key in Supabase secrets. Resend must allow the destination; its API idempotency key prevents duplicate daily test sends. Restricted scheduled test reminders are available for pending requests with the account owner as the confirmed recipient. The database cron checks once per minute; the worker sends at most three attempts per request, one per 24 hours, and pauses on ambiguous failures or request changes. No customer email, production reminder automation, payments, document uploads or automatic recurring requests are enabled. No real customer records should be used yet. Owner isolation and recipient-token database tests passed. Recipient UI testing, broader security review, mobile and production readiness testing remain pending. Do not merge into main until reviewed.
