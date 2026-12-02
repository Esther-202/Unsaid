import { rpc } from '../supabase.js';
import { h, icon, setTitle, errorState, skeletons, empty } from '../ui.js';
import { postCard, CATS } from '../views/daily.js';
import { openComposer } from '../views/composer.js';

export default async function feed() {
  setTitle('Feed');
  const root = h('div');
  const list = h('div', { class: 'stack' }, skeletons(3));
  const more = h('button', { class: 'btn ghost', style: { margin: '14px auto', display: 'none' } }, 'Load more');
  let cat = null, before = null, loading = false;
  async function load(reset) {
    if (loading) return; loading = true;
    if (reset) { before = null; list.replaceChildren(skeletons(3)); }
    try {
      const r = await rpc('list_feed', { p_category: cat, p_before: before, p_limit: 20 });
      if (reset) list.replaceChildren();
      if (!r.length && reset) list.replaceChildren(empty('chat', 'Nothing here yet', 'Be the first to post. It’s anonymous.'));
      r.forEach((p) => list.append(postCard(p, 'post', 'Me too', { link: true })));
      if (r.length) before = r[r.length - 1].created_at;
      more.style.display = r.length >= 20 ? 'block' : 'none';
    } catch (e) { list.replaceChildren(errorState(e, () => load(true))); }
    loading = false;
  }
  more.addEventListener('click', () => load(false));
  const tabs = h('div', { class: 'chips scroll' });
  const drawTabs = () => tabs.replaceChildren(...[[null, 'All'], ...Object.entries(CATS).map(([k, v]) => [k, v[0]])].map(([k, label]) => h('button', { class: 'chip-btn' + (cat === k ? ' on' : ''), onclick: () => { cat = k; drawTabs(); load(true); } }, label)));
  drawTabs();
  root.append(
    h('div', { class: 'page-head' }, h('div', null, h('h1', null, 'Feed'), h('p', { class: 'muted', style: { margin: 0 } }, 'Every post has its own random name.')),
      h('button', { class: 'btn primary', onclick: () => openComposer(() => load(true)) }, icon('edit', 18), 'Write')),
    tabs, h('div', { style: { height: '10px' } }), list, more);
  load(true);
  return { el: root };
}
