/* LUMÉRA — Service Worker (App Shell + Offline Fallback) */
const CACHE = "lumera-shell-v8";
const SHELL = ["./", "./index.html", "./manifest.webmanifest", "./icon.svg"];

self.addEventListener("install", event => {
  event.waitUntil(
    caches.open(CACHE).then(cache => cache.addAll(SHELL)).then(() => self.skipWaiting())
  );
});

self.addEventListener("activate", event => {
  event.waitUntil(
    caches.keys()
      .then(keys => Promise.all(keys.filter(k => k !== CACHE).map(k => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener("fetch", event => {
  const req = event.request;
  if (req.method !== "GET") return; // لا نلمس طلبات POST/PUT (الطلبات وSupabase)

  const url = new URL(req.url);
  // لا نخزّن بيانات Supabase أبداً: الأسعار والمخزون يجب أن تأتي من الشبكة دائماً
  if (url.origin !== self.location.origin || url.hostname.endsWith("supabase.co")) return;

  // ملفات المتجر: شبكة أولاً ثم كاش، ومع fallback للتنقل
  event.respondWith(
    fetch(req)
      .then(res => {
        if (res.ok) {
          const copy = res.clone();
          caches.open(CACHE).then(c => c.put(req, copy));
        }
        return res;
      })
      .catch(async () =>
        (await caches.match(req)) ||
        (req.mode === "navigate" && await caches.match("./index.html")) ||
        Response.error()
      )
  );
});
