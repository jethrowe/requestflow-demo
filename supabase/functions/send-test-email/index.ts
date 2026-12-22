// Test-only transactional email. The destination is the verified account email,
// never a caller-supplied address. No customer or request data is included.
const origin = "https://requestflow-live-preview.requestflow-demo.pages.dev";
const headers = {
  "Access-Control-Allow-Origin": origin,
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Content-Type": "application/json",
  "Cache-Control": "no-store",
  "Vary": "Origin",
};
const respond = (status, body) =>
  new Response(JSON.stringify(body), { status, headers });

Deno.serve(async (req) => {
  if (req.headers.get("origin") && req.headers.get("origin") !== origin)
    return respond(403, { error: "Origin not permitted." });
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers });
  if (req.method !== "POST") return respond(405, { error: "Method not allowed." });

  const authorization = req.headers.get("authorization");
  if (!authorization?.startsWith("Bearer ") || authorization.length > 8192)
    return respond(401, { error: "Sign in to RequestFlow first." });

  try {
    const url = Deno.env.get("SUPABASE_URL");
    const keys = Deno.env.get("SUPABASE_PUBLISHABLE_KEYS");
    const publicKey = keys ? JSON.parse(keys).default : Deno.env.get("SUPABASE_ANON_KEY");
    if (!url || !publicKey) return respond(503, { error: "Test service is not configured." });
    const verified = await fetch(url + "/auth/v1/user", {
      headers: { authorization, apikey: publicKey },
      signal: AbortSignal.timeout(10000),
    });
    if (!verified.ok) return respond(401, { error: "Your session is not valid. Sign in again." });
    const account = await verified.json();
    if (account.role !== "authenticated" || account.is_anonymous ||
        typeof account.email !== "string" || !account.email_confirmed_at ||
        !/^[0-9a-f-]{36}$/i.test(account.id ?? ""))
      return respond(403, { error: "A confirmed account email is required." });

    const apiKey = Deno.env.get("RESEND_API_KEY");
    if (!apiKey) return respond(503, { error: "Resend key has not been configured." });

    const day = new Date().toISOString().slice(0, 10);
    const sent = await fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: {
        Authorization: "Bearer " + apiKey,
        "Content-Type": "application/json",
        "Idempotency-Key": "requestflow-test/" + account.id + "/" + day,
      },
      body: JSON.stringify({
        from: "RequestFlow <onboarding@resend.dev>",
        to: [account.email],
        subject: "RequestFlow email connection test",
        text: "Your RequestFlow email connection test was successful. This is a test message sent only to your signed-in account. No customer reminders, documents, or payments were processed.\n\nRequestFlow",
      }),
      signal: AbortSignal.timeout(15000),
    });
    if (!sent.ok) {
      if (sent.status === 401) return respond(502, { error: "Resend rejected the API key. Check the stored key." });
      if (sent.status === 403) return respond(502, { error: "Resend blocked this test. Confirm your Resend and RequestFlow account emails match and your API key permits sending." });
      if (sent.status === 429) return respond(429, { error: "The Resend sending limit was reached. Try again later." });
      return respond(502, { error: "Resend could not accept the test email." });
    }
    const accepted = await sent.json();
    if (!accepted.id) return respond(502, { error: "The provider did not confirm acceptance." });
    return respond(200, { accepted: true, message: "Resend accepted your test email. Check your inbox or spam folder. Repeated tests today will not send another copy." });
  } catch {
    return respond(503, { error: "Test email service could not connect. Try again later." });
  }
});
