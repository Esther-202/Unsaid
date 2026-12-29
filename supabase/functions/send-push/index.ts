// UNSAID · send-push (Supabase Edge Function)
// Called by a Database Webhook on public.notifications (Insert + Update). Sends a GENERIC Web Push to the
// recipient's devices: no message text, no names, no group names (private chats are end-to-end encrypted and
// push services such as Apple's and Google's must never see content).
// Secrets needed: VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY, VAPID_SUBJECT (mailto:you@example.com).
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided automatically.

export const TEXT = {
  dm_message: 'New private message',
  dm_request: 'New private chat request',
  dm_accept: 'Your private chat request was accepted',
  dm_voice: 'Voice note update in a private chat',
  dm_key_change: 'Security update in a private chat',
  group_message: 'New messages in your groups',
  reply: 'New replies',
  reaction: 'New reactions',
  invite: 'You have a new invitation',
  join_request: 'New request to join your group',
  membership: 'Update about your group',
};

/** Pure: decides what (if anything) to push for a webhook event. */
export function buildPush(evt) {
  const rec = evt?.record; if (!rec || !rec.account_id) return null;
  if (evt.type === 'UPDATE') {
    if (rec.read === true || rec.data?.cleared === true) return null;           // reading / clearing is not news
    if (evt.old_record && evt.old_record.read === false && rec.read === false && (rec.title === evt.old_record.title) && (rec.body === evt.old_record.body)) return null;   // nothing new to say
  } else if (evt.type !== 'INSERT') return null;
  if (rec.read === true) return null;
  return { accountId: rec.account_id, payload: JSON.stringify({ title: 'UNSAID', body: TEXT[rec.type] || 'You have a new alert', tag: 'unsaid-' + (TEXT[rec.type] ? rec.type : 'alert'), url: '/#/notifications' }) };
}

/** deps: { webpush, listSubs(accountId), removeSub(endpoint) } so it can be tested without a network. */
export async function handle(evt, deps) {
  const job = buildPush(evt); if (!job) return { sent: 0, skipped: true };
  const subs = await deps.listSubs(job.accountId); let sent = 0;
  await Promise.all(subs.map(async (s) => {
    try { await deps.webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, job.payload, { TTL: 3600, urgency: 'normal' }); sent++; }
    catch (e) { if (e?.statusCode === 404 || e?.statusCode === 410) await deps.removeSub(s.endpoint); }   // device uninstalled / revoked
  }));
  return { sent, skipped: false };
}

// ── Deno entry point (not used by the tests) ──
if (typeof Deno !== 'undefined') {
  const [{ default: webpush }, { createClient }] = await Promise.all([import('npm:web-push@3.6.7'), import('npm:@supabase/supabase-js@2')]);
  const db = createClient(Deno.env.get('SUPABASE_URL'), Deno.env.get('SUPABASE_SERVICE_ROLE_KEY'), { auth: { persistSession: false } });
  webpush.setVapidDetails(Deno.env.get('VAPID_SUBJECT'), Deno.env.get('VAPID_PUBLIC_KEY'), Deno.env.get('VAPID_PRIVATE_KEY'));
  Deno.serve(async (req) => {
    try {
      const out = await handle(await req.json(), {
        webpush,
        listSubs: async (id) => (await db.from('push_subscriptions').select('endpoint,p256dh,auth').eq('account_id', id)).data || [],
        removeSub: async (ep) => { await db.from('push_subscriptions').delete().eq('endpoint', ep); },
      });
      return new Response(JSON.stringify(out), { headers: { 'content-type': 'application/json' } });
    } catch (e) { return new Response(JSON.stringify({ error: String(e?.message || e) }), { status: 500 }); }
  });
}
