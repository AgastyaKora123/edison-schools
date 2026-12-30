/*
 * Offline cache. The point of the app is answering at 6:45am on a bad
 * connection, so everything needed to answer is cached on first load and
 * served from cache first. The one thing never cached is the live feed:
 * a stale closing is worse than none.
 */
// The build stamps a new value in here every time the app is rebuilt.
//
// This matters more than it looks. The browser only notices a new version of
// this file if the file's own contents changed. With a fixed name, someone who
// opened the app once would keep the files they saved that day for ever, and
// every later update - including the monthly refresh - would reach nobody.
//
// Storage belongs to the whole website address, and other apps can live at the
// same one. So the name says which app this is and where it is installed, and
// only names of that kind are ever cleared away.
const MINE = 'schoolo:' + new URL('./', self.location).pathname + ':';
const CACHE = MINE + '20261230182445';
// What this app's copies were called before: "schools-20261227051952", and
// "edison-..." before that.
const isMine = (name) => name.indexOf(MINE) === 0 || /^(schools-\d{14}|edison-(\d{14}|v1))$/.test(name);
const ASSETS = ['./', 'index.html', 'engine.js', 'district.js', 'practice.js',
                'calfile.js', 'lessons.js', 'staff.js', 'app.js',
                'data/pack.js', 'data/rules.js', 'data/districts.js', 'data/packs.js',
                'data/lessons.js', 'data/hand-packs.js',
                'manifest.webmanifest', 'icon.svg'];

self.addEventListener('install', (e) => {
  // 'reload' asks the website itself. Without it the browser may hand back a
  // copy it saved an hour ago, and half the app is new and half is old.
  const fresh = ASSETS.map((a) => new Request(a, { cache: 'reload' }));
  e.waitUntil(caches.open(CACHE).then((c) => c.addAll(fresh)).then(() => self.skipWaiting()));
});

self.addEventListener('activate', (e) => {
  e.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(keys.filter((k) => k !== CACHE && isMine(k)).map((k) => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', (e) => {
  const url = new URL(e.request.url);
  if (url.origin !== location.origin) return;           // never cache the live feed
  if (e.request.method !== 'GET') return;
  // Its own copies only. caches.match on its own looks through everybody's.
  const saved = (what) => caches.open(CACHE).then((c) => c.match(what));
  e.respondWith(
    saved(e.request).then((hit) => hit || fetch(e.request).then((res) => {
      if (res.ok) {
        const copy = res.clone();
        caches.open(CACHE).then((c) => c.put(e.request, copy)).catch(() => {});
      }
      return res;
    }).catch(() => (e.request.mode === 'navigate' ? saved('index.html') : Response.error())))
  );
});
