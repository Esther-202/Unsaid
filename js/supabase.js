// Supabase client + a thin RPC wrapper. All app data goes through RPCs
// (SECURITY DEFINER functions) — the browser never touches identity tables.
import { SUPABASE_URL, SUPABASE_ANON_KEY, isConfigured } from './config.js';

export let sb = null;
if (isConfigured()) {
  const { createClient } = await import('./vendor/supabase.js');
  sb = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
    auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true, flowType: 'pkce' },
    realtime: { params: { eventsPerSecond: 10 } },
  });
}

let onAccountProblem = () => {};
export const setAccountProblemHandler = (fn) => { onAccountProblem = fn; };

// If the phone kept the app asleep for a long time, the short-lived sign-in token can be out of date.
// Quietly renew it and try again; only if that fails do we send the person to sign in.
let renewing = null;
async function renewSession() {
  renewing = renewing || (async () => {
    try { const { data, error } = await sb.auth.refreshSession(); return !error && !!data?.session; } catch { return false; }
    finally { setTimeout(() => { renewing = null; }, 0); }
  })();
  return renewing;
}
export async function rpc(name, args = {}) {
  let { data, error } = await sb.rpc(name, args);
  if (error && /JWT expired|invalid JWT/i.test(error.message || '')) {
    if (await renewSession()) ({ data, error } = await sb.rpc(name, args));
    else if (!/\/login/.test(location.hash)) {
      try { await sb.auth.signOut({ scope: 'local' }); } catch { /* ignore */ }
      location.hash = '#/login'; location.reload();
    }
  }
  if (error) {
    const e = new Error(error.message || 'Request failed');
    e.code = error.code; e.details = error.details;
    if (/account is not available|restricted and cannot|Please sign in/i.test(e.message)) onAccountProblem(e);
    throw e;
  }
  return data;
}

// Row-level-secured reads used for Realtime payload follow-ups (notifications only).
export async function listNotifications(limit = 60) {
  const { data, error } = await sb.from('notifications')
    .select('id,type,title,body,link,data,read,created_at').order('created_at', { ascending: false }).limit(limit);
  if (error) throw new Error(error.message);
  return data;
}
export async function deleteNotification(id) {
  const { error } = await sb.from('notifications').delete().eq('id', id);
  if (error) throw new Error(error.message);
}
