import { rpc } from '../supabase.js';
import { h, icon, setTitle, errorState, toast, toastError, withBusy, confirmDialog, ago } from '../ui.js';
import { postCard } from '../views/daily.js';

export default async function post({ params }) {
  setTitle('Post');
  const id = params.id;
  let p;
  try { p = await rpc('get_post', { p_id: id }); } catch (e) { return { el: h('div', null, h('a', { class: 'btn ghost sm', href: '#/feed' }, icon('back', 16), 'Feed'), errorState(e, () => location.reload())) }; }
  const root = h('div');
  const comments = h('div', { class: 'stack', style: { gap: '8px' } });
  const box = h('textarea', { class: 'textarea', rows: 2, maxlength: 500, placeholder: 'Write a comment…', 'aria-label': 'Write a comment' });
  async function load() {
    try {
      const r = await rpc('list_comments', { p_post: id });
      comments.replaceChildren(...(r.length ? r.map((c) => h('div', { class: 'comment' },
        h('div', { class: 'meta small' }, h('span', { class: 'mono' }, c.alias), c.is_author ? h('span', { class: 'tag' }, 'Author') : null, c.is_mine ? h('span', { class: 'faint' }, ' (you)') : null, h('span', { class: 'faint' }, ' · ' + ago(c.created_at))),
        h('p', { class: 'body', style: { margin: '4px 0 0', whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' } }, c.body),
        h('div', { class: 'row', style: { justifyContent: 'flex-end' } }, c.is_mine
          ? h('button', { class: 'btn ghost sm', onclick: async () => { if (await confirmDialog({ title: 'Delete comment?', confirmText: 'Delete' })) { try { await rpc('delete_my_comment', { p_id: c.id }); load(); } catch (e) { toastError(e); } } } }, icon('trash', 14), 'Delete')
          : h('button', { class: 'btn ghost sm', 'aria-label': 'Report comment', onclick: async () => { if (await confirmDialog({ title: 'Report this comment?', message: 'It is hidden once a few people report it, and the team will look at it.', confirmText: 'Report' })) { try { await rpc('flag_daily', { p_kind: 'comment', p_id: c.id }); toast('Thank you. We’ll take a look.'); } catch (e) { toastError(e); } } } }, icon('flag', 14))))) : [h('p', { class: 'muted' }, 'No comments yet. Be the first.')]));
    } catch (e) { comments.replaceChildren(errorState(e, load)); }
  }
  root.append(h('a', { class: 'btn ghost sm', href: '#/feed', style: { marginBottom: '10px' } }, icon('back', 16), 'Feed'),
    postCard(p, 'post', 'Me too', { onGone: () => { location.hash = '#/feed'; } }),
    h('h2', { class: 'sec' }, 'Comments'),
    h('div', { class: 'card', style: { display: 'grid', gap: '8px', marginBottom: '12px' } }, box,
      h('div', { class: 'row', style: { justifyContent: 'space-between' } }, h('span', { class: 'faint small' }, 'You get a random name for this post only.'),
        h('button', { class: 'btn primary sm', onclick: (ev) => withBusy(ev.currentTarget, async () => { if (!box.value.trim()) { box.focus(); return; } await rpc('add_comment', { p_post: id, p_body: box.value }); box.value = ''; await load(); }) }, 'Comment'))),
    comments);
  load();
  return { el: root };
}
