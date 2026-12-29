// Copies only the website files into ./www, which is what the Android app packages.
import { cpSync, rmSync, mkdirSync, existsSync } from 'node:fs';
rmSync('www', { recursive: true, force: true }); mkdirSync('www');
for (const f of ['index.html', 'manifest.webmanifest', 'sw.js', 'css', 'js', 'assets', 'privacy.html']) {
  if (!existsSync(f)) { console.error('Missing: ' + f); process.exit(1); }
  cpSync(f, 'www/' + f, { recursive: true });
}
if (!existsSync('www/js/config.js')) { console.error('js/config.js is missing: add your Supabase settings first.'); process.exit(1); }
console.log('www ready');
