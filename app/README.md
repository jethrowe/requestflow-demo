# RequestFlow testing preview

The production marketing site and browser-only demo remain unchanged. This standalone app under /app/ uses the project's Supabase Auth and owner-scoped database tables.

## Before enabling the preview
1. In Supabase Auth settings, disable new-user self-registration. Create a confirmed test user using the dashboard; do not share credentials in chat or commit them.
2. Configure `config.js` with the project URL and client publishable key only. Never use a secret/service-role key.
3. Sign in with the provisioned account, save business preferences, and create fictional contacts and requests. Test sign-out, sign-in again, persisted data, completion, reopening, recurrence, and mobile layout.

This is not a paid production application. No real email, recipient submission, reminder automation, payments, document uploads or automatic recurring requests are enabled. The database policies prohibit a user from marking a request submitted directly. The UI can manually generate a next recurring request after completion. No real customer records should be used yet.

Database owner-isolation tests passed. Browser end-to-end testing and authentication with an actual account are pending. The preview branch must not be merged into main without further review.
