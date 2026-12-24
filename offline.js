/* Whisper Screens – keeps a saved copy of the player and its slides on the TV's player device,
   so a screen that is turned on while the internet is down still plays.
   When the internet works, the newest version always comes from the internet first.
   Goes beside screen.html in the "signage" folder on GitHub.
   Version 2: also works on Cloudflare, which drops the ".html" from the end of page addresses. */
'use strict';
const PAGES = 'ws-pages-1';   // screen.html, slides, catalog.json, the Firebase scripts
const FONTS = 'ws-fonts-1';   // lettering
const MEDIA = 'ws-media-1';   // pictures and video clips
const KEEP = [PAGES, FONTS, MEDIA];
const HOME = new URL('./', self.location.href);           // the signage folder
const FIND = { ignoreVary: true };

self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', e => e.waitUntil((async () => {
  for (const n of await caches.keys()) if (n.startsWith('ws-') && !n.startsWith('ws-short') && !KEEP.includes(n)) await caches.delete(n);
  await self.clients.claim();
})()));

/* ------------------------------------------------------------- helpers */
const inHome = u => u.origin === HOME.origin && u.pathname.startsWith(HOME.pathname);
// "/screen" and "/screen.html" are the same page: always use the name with .html
const named = u => inHome(u) && /\/[^\/.]+$/.test(u.pathname) ? u.pathname + '.html' : u.pathname;
const plain = u => u.origin + named(u);                   // one saved copy per slide, whatever words are in its link
const isPage = u => /(\.html|\/)$/.test(named(u));
const isVideo = u => /\.(mp4|webm|m4v|mov)$/i.test(u.pathname);
const isImage = u => /\.(png|jpe?g|gif|webp|svg|avif)$/i.test(u.pathname);
const isOffice = u => /\/(dashboard|admin|manage|player)\.html$/.test(named(u));  // never saved: these need the internet
const isFont = u => u.hostname === 'fonts.googleapis.com' || u.hostname === 'fonts.gstatic.com';
const isFirebaseScript = u => u.hostname === 'www.gstatic.com' && u.pathname.startsWith('/firebasejs/');
const wait = ms => new Promise((_, no) => setTimeout(() => no(new Error('slow')), ms));

// A browser refuses a page that reached us through a forwarding address ("/a.html" sent on to "/a"). Hand over a clean copy instead.
const clean = r => r.redirected ? new Response(r.body, { status: r.status, statusText: r.statusText, headers: r.headers }) : r;

// Newest copy from the internet, giving up after a few seconds. The saved copy is refreshed either way.
async function fresh(cacheName, key, url, ms, ev) {
  const cache = await caches.open(cacheName);
  const net = fetch(url, { cache: 'no-cache' }).then(async r => {
    if (r.redirected && new URL(r.url).origin !== new URL(url).origin) throw new Error('sign-in page');  // a Wi-Fi login page, not ours
    if (r.status >= 500) throw new Error('server');
    r = clean(r);
    if (r.ok) await cache.put(key, r.clone());
    return r;
  });
  if (ev) ev.waitUntil(net.catch(() => {}));
  try { return await Promise.race([net, wait(ms)]); }
  catch (e) {
    const saved = await cache.match(key, FIND);
    if (saved) return saved;
    return net;                                           // nothing saved yet: keep waiting for the internet
  }
}
// Things that never change at the same address: the saved copy first.
async function savedFirst(cacheName, url) {
  const cache = await caches.open(cacheName), hit = await cache.match(url, FIND);
  if (hit) return hit;
  const r = await fetch(url, { mode: 'cors', credentials: 'omit' });
  if (r.ok) await cache.put(url, r.clone());
  return r;
}
// Video players ask for a clip in pieces; cut the piece out of the saved clip.
async function piece(saved, range) {
  const blob = await saved.blob(), type = saved.headers.get('Content-Type') || 'video/mp4';
  const m = /bytes=(\d*)-(\d*)/.exec(range || '');
  if (!m) return new Response(blob, { headers: { 'Content-Type': type, 'Content-Length': String(blob.size), 'Accept-Ranges': 'bytes' } });
  let a = m[1] === '' ? Math.max(0, blob.size - Number(m[2])) : Number(m[1]);
  let b = m[1] === '' || m[2] === '' ? blob.size - 1 : Math.min(Number(m[2]), blob.size - 1);
  if (a >= blob.size) return new Response(null, { status: 416, headers: { 'Content-Range': 'bytes */' + blob.size } });
  return new Response(blob.slice(a, b + 1), { status: 206, headers: { 'Content-Type': type, 'Accept-Ranges': 'bytes',
    'Content-Length': String(b - a + 1), 'Content-Range': 'bytes ' + a + '-' + b + '/' + blob.size } });
}
async function media(req) {
  const range = req.headers.get('range');
  try { return await Promise.race([fetch(req), wait(5000)]); }
  catch (e) {
    const saved = await (await caches.open(MEDIA)).match(req.url, FIND);
    if (!saved) return Response.error();
    return saved.type === 'opaque' || !(range || isVideo(new URL(req.url))) ? saved : piece(saved, range);
  }
}
// A slide that was never saved: tell the player to go on to the next one instead of showing an error page.
const skipSlide = () => new Response('<!DOCTYPE html><meta charset="utf-8"><style>html{background:#000}</style><script>if(parent!==window)parent.postMessage({whisper:"skip"},"*")</script>',
  { headers: { 'Content-Type': 'text/html; charset=utf-8' } });

/* ------------------------------------------------------ every request */
self.addEventListener('fetch', e => {
  const req = e.request; if (req.method !== 'GET') return;
  const u = new URL(req.url);
  if (u.protocol !== 'https:' && u.protocol !== 'http:') return;
  if (u.searchParams.has('ping')) return;                 // the player's own "is the internet working?" check
  if (isFont(u)) { e.respondWith(savedFirst(FONTS, req.url)); return; }
  if (isFirebaseScript(u)) { e.respondWith(savedFirst(PAGES, req.url)); return; }
  if (inHome(u)) {
    if (isOffice(u) || u.pathname.includes('/thumbs/')) return;
    if (req.mode === 'navigate' && isPage(u)) {
      e.respondWith(fresh(PAGES, plain(u), plain(u), 6000, e).catch(() => req.destination === 'iframe' ? skipSlide() : Response.error()));
      return;
    }
    if (u.pathname.endsWith('/templates/catalog.json')) { e.respondWith(fresh(PAGES, plain(u), plain(u), 5000, e).catch(() => Response.error())); return; }
  }
  if (req.destination === 'image' || req.destination === 'video' || isImage(u) || isVideo(u)) e.respondWith(media(req));
});

/* ------------------------- save everything this screen may need to play */
async function saveMedia(url) {
  const cache = await caches.open(MEDIA);
  try { const r = await fetch(url, { mode: 'cors', credentials: 'omit', cache: 'no-cache' }); if (r.ok) { await cache.put(url, r); return true; } return false; }
  catch (e) {
    if (isVideo(new URL(url))) return false;              // a clip on a site that doesn't share can't be saved
    try { await cache.put(url, await fetch(url, { mode: 'no-cors', credentials: 'omit' })); return true; } catch (e2) { return false; }
  }
}
async function saveFonts(css) {
  const cache = await caches.open(FONTS); if (await cache.match(css, FIND)) return;
  const r = await fetch(css, { mode: 'cors', credentials: 'omit' }); if (!r.ok) return;
  const text = await r.clone().text();
  let faces = text.split('/*').filter(t => /^\s*latin\s*\*\//.test(t)); if (!faces.length) faces = [text];
  const files = [...new Set(faces.join(' ').match(/https:\/\/[^)"' ]+/g) || [])].slice(0, 24);
  await Promise.all(files.map(f => savedFirst(FONTS, f).catch(() => {})));
  await cache.put(css, r);                                // last, so a half-finished save is tried again
}
async function savePage(link, want) {
  const u = new URL(link), cache = await caches.open(PAGES);
  const r = clean(await fetch(plain(u), { cache: 'no-cache' }));
  if (r.status === 404) return true;                      // that slide was removed from GitHub: nothing to save
  if (!r.ok) return false;
  await cache.put(plain(u), r.clone());
  const html = (await r.text()).replace(/base64,[A-Za-z0-9+/=]+/g, '').replace(/<!--[\s\S]*?-->/g, '');
  const css = [...new Set(html.match(/https:\/\/fonts\.googleapis\.com\/css2?\?[^"'\s>]+/g) || [])].map(s => s.replace(/&amp;/g, '&'));
  for (const c of css) await saveFonts(c).catch(() => {});
  // pictures and clips named inside the slide, and the ones in its link (logo, photos, video)
  const add = s => { try { const a = new URL(s, plain(u)); if (/^https?:$/.test(a.protocol) && (isImage(a) || isVideo(a))) want.add(a.href); } catch (e) {} };
  (html.match(/["'(][A-Za-z0-9_./-]+\.(?:png|jpe?g|gif|webp|svg|mp4|webm)(?=["')])/gi) || []).forEach(s => add(s.slice(1)));
  const words = [...u.searchParams.values()]; try { words.push(decodeURIComponent(u.hash.slice(1))); } catch (e) {}
  words.forEach(v => (v.match(/https:\/\/[^\s"'<>|;]+/g) || []).forEach(add));
  return true;
}
async function save(d) {
  const want = new Set(d.pictures || []), links = (d.pages || []).filter(l => { try { return inHome(new URL(l)); } catch (e) { return false; } });
  let ok = true;
  const pages = [...links, HOME.href + 'screen.html'];
  for (const l of pages) ok = await savePage(l, want).catch(() => false) && ok;
  for (const s of d.scripts || []) await savedFirst(PAGES, s).catch(() => { ok = false; });
  await fetch(HOME.href + 'templates/catalog.json', { cache: 'no-cache' }).then(async r => { if (r.ok) await (await caches.open(PAGES)).put(HOME.href + 'templates/catalog.json', r); }).catch(() => { ok = false; });
  for (const m of want) await saveMedia(m);
  const cache = await caches.open(MEDIA), have = await cache.keys();
  if (ok && have.length > 60) for (const k of have) if (!want.has(k.url)) await cache.delete(k);
  return ok;
}
self.addEventListener('message', e => {
  if (!e.data || e.data.whisper !== 'save') return;
  e.waitUntil(save(e.data).catch(() => false).then(ok => { if (e.source) e.source.postMessage({ whisper: 'saved', ok }); }));
});
