// Adds a "Show / Hide" button to every password box in the app (sign in, sign up, reset, settings, backups).
function wrap(input) {
  if (input.dataset.pwtoggle) return; input.dataset.pwtoggle = '1';
  const box = document.createElement('div'); box.className = 'pwbox';
  input.parentNode.insertBefore(box, input); box.appendChild(input);
  const b = document.createElement('button'); b.type = 'button'; b.className = 'pwshow'; b.textContent = 'Show'; b.setAttribute('aria-label', 'Show password'); b.setAttribute('aria-pressed', 'false');
  b.addEventListener('click', () => {
    const show = input.type === 'password'; input.type = show ? 'text' : 'password';
    b.textContent = show ? 'Hide' : 'Show'; b.setAttribute('aria-label', show ? 'Hide password' : 'Show password'); b.setAttribute('aria-pressed', String(show));
    input.focus({ preventScroll: true });
  });
  box.appendChild(b);
}
const scan = (root) => root.querySelectorAll && root.querySelectorAll('input[type="password"]:not([data-pwtoggle])').forEach(wrap);
export function initPasswordToggle() {
  scan(document);
  new MutationObserver((muts) => { for (const m of muts) m.addedNodes.forEach((n) => { if (n.nodeType === 1) { if (n.matches && n.matches('input[type="password"]')) wrap(n); else scan(n); } }); })
    .observe(document.documentElement, { childList: true, subtree: true });
}
