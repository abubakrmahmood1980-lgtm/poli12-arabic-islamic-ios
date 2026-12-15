/* Poli 12 Arabic & Islamic Academy — Offline Safari/iOS/iPadOS Service Worker */
const CACHE_VERSION = "v2.0.1";
const SHELL_CACHE = `poli12-arabic-shell-${CACHE_VERSION}`;
const AUDIO_CACHE = `poli12-arabic-audio-${CACHE_VERSION}`;

/* Dynamically populated at deploy time with exact bundle JS/CSS and all 46 WOFF2 fonts */
const CORE_PRECACHE_URLS = __PRECACHE_MANIFEST__;

self.addEventListener("install", (event) => {
  event.waitUntil(
    caches
      .open(SHELL_CACHE)
      .then((cache) =>
        Promise.allSettled(
          CORE_PRECACHE_URLS.map((url) =>
            cache.add(new Request(url, { cache: "reload" }))
          )
        )
      )
      .then(() => self.skipWaiting())
  );
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches
      .keys()
      .then((keys) =>
        Promise.all(
          keys
            .filter((k) => k !== SHELL_CACHE && k !== AUDIO_CACHE)
            .map((k) => caches.delete(k))
        )
      )
      .then(() => self.clients.claim())
  );
});

/**
 * Safari/WebKit requires genuine HTTP 206 Partial Content responses for <audio> MP3
 * Range requests (starting with `Range: bytes=0-1`). This builds an exact 206 slice
 * directly from the cached full MP3 response so offline Quran & Arabic audio works
 * reliably on iPhone and iPad Safari.
 */
async function serveCachedRange(cachedResponse, rangeHeader) {
  const buf = await cachedResponse.arrayBuffer();
  const total = buf.byteLength;
  const match = /bytes=(\d*)-(\d*)/i.exec(rangeHeader || "");
  if (!match) {
    return new Response(buf, {
      status: 200,
      headers: {
        "Content-Type": "audio/mpeg",
        "Content-Length": String(total),
        "Accept-Ranges": "bytes",
      },
    });
  }

  let start = match[1] ? parseInt(match[1], 10) : 0;
  let end = match[2] ? parseInt(match[2], 10) : total - 1;
  if (Number.isNaN(start)) start = 0;
  if (Number.isNaN(end) || end >= total) end = total - 1;

  if (start >= total || start > end) {
    return new Response(null, {
      status: 416,
      headers: { "Content-Range": `bytes */${total}` },
    });
  }

  const slice = buf.slice(start, end + 1);
  return new Response(slice, {
    status: 206,
    statusText: "Partial Content",
    headers: {
      "Content-Type": "audio/mpeg",
      "Accept-Ranges": "bytes",
      "Content-Range": `bytes ${start}-${end}/${total}`,
      "Content-Length": String(slice.byteLength),
    },
  });
}

async function handleAudioRequest(request) {
  const cache = await caches.open(AUDIO_CACHE);
  const cleanUrl = request.url.split("?")[0];
  const rangeHeader = request.headers.get("range");
  const cached = await cache.match(cleanUrl);

  if (cached) {
    if (rangeHeader) {
      return serveCachedRange(cached, rangeHeader);
    }
    return cached;
  }

  try {
    const netResp = await fetch(request);
    // Cache full 200 MP3 in background for future 100% offline playback
    if (netResp.status === 200) {
      cache.put(cleanUrl, netResp.clone()).catch(() => {});
    } else if (netResp.status === 206) {
      fetch(cleanUrl, { credentials: "same-origin" })
        .then((fullResp) => {
          if (fullResp && fullResp.status === 200) {
            return cache.put(cleanUrl, fullResp);
          }
        })
        .catch(() => {});
    }
    return netResp;
  } catch (err) {
    const fallback = await cache.match(cleanUrl);
    if (fallback) {
      return rangeHeader ? serveCachedRange(fallback, rangeHeader) : fallback;
    }
    throw err;
  }
}

self.addEventListener("fetch", (event) => {
  const { request } = event;
  if (request.method !== "GET") return;

  const url = new URL(request.url);
  if (url.origin !== self.location.origin) return;

  // 1. Offline-ready MP3 Quran & Arabic audio with full WebKit HTTP 206 Range support
  if (url.pathname.includes("/audio/") && url.pathname.endsWith(".mp3")) {
    event.respondWith(handleAudioRequest(request));
    return;
  }

  // 2. Navigation requests: network-first with instant offline cached shell fallback
  if (request.mode === "navigate") {
    event.respondWith(
      fetch(request)
        .then((resp) => {
          if (resp && resp.ok) {
            const copy = resp.clone();
            caches.open(SHELL_CACHE).then((c) => c.put("./index.html", copy)).catch(() => {});
          }
          return resp;
        })
        .catch(() =>
          caches.match("./index.html").then((r) => r || caches.match("./"))
        )
    );
    return;
  }

  // 3. Static JS, CSS, WOFF2 fonts, icons, manifest: cache-first + quiet refresh
  event.respondWith(
    caches.match(request).then((cached) => {
      const netFetch = fetch(request)
        .then((resp) => {
          if (resp && resp.ok && resp.status === 200) {
            const copy = resp.clone();
            caches.open(SHELL_CACHE).then((c) => c.put(request, copy)).catch(() => {});
          }
          return resp;
        })
        .catch(() => cached);
      return cached || netFetch;
    })
  );
});
