import { rpc } from '../supabase.js';
import { h, modal, toast, withBusy } from '../ui.js';
import { CATS, INTENTS } from './daily.js';

// "What's on your mind?" – category, venting/advice and fading are all optional.
export function openComposer(onPosted) {
  let cat = null, intent = null;
  const body = h('textarea', { class: 'textarea', rows: 6, maxlength: 1000, placeholder: 'What’s on your mind? It will be posted under a brand-new random name.', 'aria-label': 'Your post' });
  const count = h('span', { class: 'faint small' }, '0/1000');
  body.addEventListener('input', () => { count.textContent = `${body.value.length}/1000`; });
  const fade = h('input', { type: 'checkbox', id: 'fade' });
  const dm = h('input', { type: 'checkbox', id: 'allowdm' });
  const chips = (items, get, set) => {
    const row = h('div', { class: 'chips' });
    const draw = () => row.replaceChildren(...items.map(([k, label]) => h('button', { type: 'button', class: 'chip-btn' + (get() === k ? ' on' : ''), 'aria-pressed': String(get() === k), onclick: () => { set(get() === k ? null : k); draw(); } }, label)));
    draw(); return row;
  };
  const m = modal({ title: 'New post', body: h('div', { class: 'stack' },
    body, h('div', { class: 'row' }, count),
    h('div', { class: 'faint small' }, 'Topic (optional)'), chips(Object.entries(CATS).map(([k, v]) => [k, v[0]]), () => cat, (v) => { cat = v; }),
    h('div', { class: 'faint small' }, 'What do you need? (optional)'), chips(Object.entries(INTENTS), () => intent, (v) => { intent = v; }),
    h('label', { class: 'row small', for: 'fade', style: { gap: '8px', cursor: 'pointer' } }, fade, 'Disappear after 24 hours'),
    h('label', { class: 'row small', for: 'allowdm', style: { gap: '8px', cursor: 'pointer', alignItems: 'flex-start' } }, dm, h('span', null, h('b', null, 'Allow private messages'), h('span', { class: 'faint' }, ' · people can send you an anonymous message request about this post. You can turn it off later.')))),
    actions: [h('button', { class: 'btn ghost', onclick: () => m.close() }, 'Cancel'),
      h('button', { class: 'btn primary', onclick: (ev) => withBusy(ev.currentTarget, async () => {
        if (!body.value.trim()) { body.focus(); return; }
        const id = await rpc('create_post', { p_body: body.value, p_category: cat, p_intent: intent, p_fade: fade.checked, p_allow_dm: dm.checked });
        m.close(); toast('Posted anonymously'); onPosted && onPosted(id);
      }) }, 'Post')] });
  setTimeout(() => body.focus(), 50);
}
