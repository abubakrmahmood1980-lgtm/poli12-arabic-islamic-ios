/* Poli 12 Arabic & Islamic Academy — Safari iOS & iPadOS PWA Helper */
(function () {
  "use strict";

  // 1. Register Offline Service Worker (caches app shell, 46 fonts, and played MP3 audio)
  if ("serviceWorker" in navigator) {
    window.addEventListener("load", function () {
      navigator.serviceWorker.register("./sw.js", { scope: "./" }).catch(function () {});
    });
  }

  // 2. Keep iOS/iPadOS Safari status bar & theme-color synced with Dark / Light / Warm Paper themes
  var THEME_COLORS = {
    dark: "#0B1120",
    light: "#F8FAFC",
    paper: "#F7F1E3",
  };

  function syncThemeColor() {
    var theme = document.documentElement.getAttribute("data-theme") || "dark";
    var color = THEME_COLORS[theme] || THEME_COLORS.dark;
    var meta = document.querySelector('meta[name="theme-color"]');
    if (!meta) {
      meta = document.createElement("meta");
      meta.name = "theme-color";
      document.head.appendChild(meta);
    }
    meta.setAttribute("content", color);
  }

  syncThemeColor();
  try {
    var obs = new MutationObserver(syncThemeColor);
    obs.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["data-theme"],
    });
  } catch (e) {}

  // 3. Show helpful Kurdish "Add to Home Screen" banner ONLY inside iPhone/iPad Safari browser (not standalone)
  var ua = navigator.userAgent || "";
  var isIOS =
    /iPad|iPhone|iPod/i.test(ua) ||
    (navigator.platform === "MacIntel" && navigator.maxTouchPoints > 1);
  var isStandalone =
    window.navigator.standalone === true ||
    (window.matchMedia && window.matchMedia("(display-mode: standalone)").matches);
  var DISMISS_KEY = "poli12_a2hs_dismissed_v1";

  if (isIOS && !isStandalone) {
    try {
      if (localStorage.getItem(DISMISS_KEY) === "1") return;
    } catch (e) {}

    window.addEventListener("load", function () {
      setTimeout(function () {
        if (document.getElementById("poli12-a2hs-banner")) return;
        var banner = document.createElement("div");
        banner.id = "poli12-a2hs-banner";
        banner.setAttribute("role", "region");
        banner.setAttribute("aria-label", "زیادکردن بۆ سەر شاشە");
        banner.innerHTML =
          '<img class="a2hs-icon" src="./apple-touch-icon.png" alt="ئەکادیمیای عەرەبی و ئایین ١٢" />' +
          '<div class="a2hs-body">' +
          '<p class="a2hs-title">وەک ئەپێکی سەربەخۆ زیادی بکە بۆ سەر شاشە</p>' +
          '<p class="a2hs-desc">' +
          'لە سەفاریدا دەست بنێ بە دوگمەی <span class="a2hs-badge">Share ⎋</span> پاشان ' +
          '<span class="a2hs-badge">Add to Home Screen</span> هەڵبژێرە تا بە تەواوی شاشە و بێ ئینتەرنێت کار بکات.' +
          "</p></div>" +
          '<button type="button" class="a2hs-close" aria-label="داخستن">✕</button>';

        banner.querySelector(".a2hs-close").addEventListener("click", function () {
          banner.remove();
          try {
            localStorage.setItem(DISMISS_KEY, "1");
          } catch (e) {}
        });
        document.body.appendChild(banner);
      }, 1800);
    });
  }
})();
