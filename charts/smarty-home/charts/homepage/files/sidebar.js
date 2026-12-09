/*
 * Homepage sidebar mode (global.sidebar.enabled), served as custom.js. The
 * chart writes window.smartyHomeSidebar above this file:
 *   frame        name of the frame next to the sidebar; settings.yaml's
 *                target, so Homepage's links (and Quick Launch) aim at it
 *   apps         name -> address of every link that opens there; the only
 *                apps #app=<name> in the address bar can reopen, and the
 *                only origins Quick Launch may open there
 *   newTab       tooltip of the links that open in a new tab
 *   widgets      keep the widgets in the sidebar while an app is open
 *   loadTimeout  seconds before a slow app gets an "open in a new tab" offer
 *   allow        the frame's allow attribute
 *   probe        Homepage is behind the SSO: check the sign-in when an app
 *                opens or loads, and when the window gets the focus back
 *
 * Homepage runs this once per page load, after React has started; its
 * groups render later and may re-render at any time. So this only listens
 * (click delegation, a MutationObserver, the address bar) and keeps its own
 * elements outside React's tree, on <body>.
 */
(function () {
  "use strict";

  var C = window.smartyHomeSidebar;
  if (!C || window.smartyHomeSidebarStarted) return;
  window.smartyHomeSidebarStarted = true;
  // Homepage inside a frame (an app linked back to it): a plain page.
  if (window.top !== window.self) return;

  var RESUME = "smartyHomeSidebar.resume";
  var REAUTH = "smartyHomeSidebar.reauth";
  var COLLAPSED = "smartyHomeSidebar.collapsed";
  var html = document.documentElement;
  var apps = {};
  var current = null; // { name, href, icon } of the open app
  var frame = null;
  var timer = 0;
  var lastProbe = 0;
  var laterProbe = 0;
  var laterAt = 0;
  // Homepage's Sign out (account.js) has started: the window is leaving.
  var leaving = false;

  Object.keys(C.apps || {}).forEach(function (name) {
    var href = absolute(C.apps[name]);
    if (href) apps[name] = href;
  });

  function absolute(href) {
    try {
      return new URL(href, location.href).href;
    } catch (e) {
      return "";
    }
  }

  // Only http(s) addresses, and no http page inside an https one (the
  // browser blocks it as mixed content).
  function framable(href) {
    try {
      var p = new URL(href, location.href).protocol;
      return p === "https:" || (p === "http:" && location.protocol === "http:");
    } catch (e) {
      return false;
    }
  }

  // ---- The pane: toolbar, frame, notice -------------------------------
  // Drawn after Lucide icons (panel-left, external-link, rotate-cw, x):
  // ISC license, parts from Feather (MIT); see licenses/lucide-LICENSE.txt
  // next to this file in the chart.
  var ICONS = {
    sidebar: '<rect x="3" y="4" width="18" height="16" rx="2"/><path d="M9 4v16"/>',
    ext: '<path d="M14 4h6v6M20 4l-9 9M18 14v4a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h4"/>',
    reload: '<path d="M20 12a8 8 0 1 1-2.34-5.66L20 8"/><path d="M20 4v4h-4"/>',
    close: '<path d="M6 6l12 12M18 6L6 18"/>',
  };
  function icon(name) {
    return (
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"' +
      ' stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
      ICONS[name] +
      "</svg>"
    );
  }

  var pane = document.createElement("div");
  pane.id = "sh-pane";
  pane.setAttribute("role", "region");
  pane.innerHTML =
    '<div id="sh-bar">' +
    '<button type="button" id="sh-toggle">' + icon("sidebar") + "</button>" +
    '<span id="sh-name"><img id="sh-icon" alt=""><span id="sh-title"></span></span>' +
    '<span id="sh-status" role="status" aria-live="polite"></span>' +
    '<a id="sh-newtab" target="_blank" rel="noopener">' + icon("ext") + "<span>New tab</span></a>" +
    '<button type="button" id="sh-reload">' + icon("reload") + "</button>" +
    '<button type="button" id="sh-close">' + icon("close") + "</button>" +
    "</div>" +
    '<div id="sh-body">' +
    '<div id="sh-msg" role="alert" hidden><p id="sh-msg-text"></p><span id="sh-msg-actions">' +
    '<a id="sh-msg-newtab" target="_blank" rel="noopener">' + icon("ext") + "<span>Open in a new tab</span></a>" +
    '<button type="button" id="sh-msg-retry"></button>' +
    '<button type="button" id="sh-msg-hide">' + icon("close") + "</button>" +
    "</span></div></div>";
  document.body.appendChild(pane);

  function $(id) {
    return document.getElementById(id);
  }
  function label(el, text) {
    el.title = text;
    el.setAttribute("aria-label", text);
  }
  var body = $("sh-body");
  var msg = $("sh-msg");
  $("sh-icon").addEventListener("error", function () {
    this.removeAttribute("src");
  });
  label($("sh-newtab"), "Open in a new tab");
  label($("sh-reload"), "Reload (back to the app's start page)");
  label($("sh-close"), "Close, back to the dashboard");
  label($("sh-msg-hide"), "Dismiss");

  // Tells account.js that the pane changed (opened, closed, sidebar shown
  // or hidden).
  function changed() {
    document.dispatchEvent(new CustomEvent("smarty-home:pane"));
  }

  // Hidden sidebar (toolbar button), remembered in this browser.
  function setCollapsed(on, remember) {
    html.classList.toggle("sh-collapsed", on);
    changed();
    var toggle = $("sh-toggle");
    label(toggle, on ? "Show the sidebar" : "Hide the sidebar");
    toggle.setAttribute("aria-pressed", on ? "true" : "false");
    try {
      if (remember) localStorage.setItem(COLLAPSED, on ? "1" : "0");
    } catch (e) {
      /* storage blocked: not remembered */
    }
  }
  var collapsed = false;
  try {
    collapsed = localStorage.getItem(COLLAPSED) === "1";
  } catch (e) {
    /* storage blocked */
  }
  setCollapsed(collapsed, false);
  if (!C.widgets) html.classList.add("sh-compact");

  // loading | ready | slow | expired
  function setState(state) {
    var name = current ? current.name : "";
    var text = "";
    if (state === "slow") {
      text =
        name +
        " is taking a while to load. If it stays blank, it may not allow" +
        " being shown inside this page: open it in a new tab.";
    } else if (state === "expired") {
      text = "Your sign-in has expired.";
    }
    pane.setAttribute("data-state", state);
    $("sh-status").textContent = state === "loading" ? "Loading\u2026" : "";
    $("sh-msg-text").textContent = text;
    $("sh-msg-newtab").hidden = state === "expired";
    $("sh-msg-retry").textContent = state === "expired" ? "Sign in again" : "Reload";
    msg.hidden = !text;
  }

  function setIcon() {
    var img = $("sh-icon");
    if (current && current.icon) img.src = current.icon;
    else img.removeAttribute("src");
  }

  // ---- Opening and closing ---------------------------------------------
  function appFromHash() {
    var m = /^#app=(.+)$/.exec(location.hash);
    if (!m) return null;
    try {
      return decodeURIComponent(m[1]);
    } catch (e) {
      return null;
    }
  }

  function setHash(name, push) {
    var url = location.pathname + location.search + (name ? "#app=" + encodeURIComponent(name) : "");
    if (url === location.pathname + location.search + location.hash) return;
    if (push) history.pushState({ smartyHomeApp: name }, "", url);
    else history.replaceState(history.state, "", url);
  }

  // how: "push" (a click on the dashboard: Back closes the app again),
  // "replace" (keep the history as it is) or "none" (the address bar
  // already says so).
  function open(item, how) {
    if (leaving) return;
    if (!framable(item.href)) {
      window.open(item.href, "_blank", "noopener");
      return;
    }
    if (how !== "none") setHash(item.name, how === "push" && !current);
    current = item;
    clearTimeout(timer);

    // A new frame for every app: the previous app's connections close, and
    // its pages don't pile up in the window's history.
    var f = document.createElement("iframe");
    f.id = "sh-frame";
    f.name = C.frame;
    f.title = item.name;
    if (C.allow) f.setAttribute("allow", C.allow);
    f.src = item.href;
    f.addEventListener("load", function () {
      if (f !== frame) return;
      clearTimeout(timer);
      // A signed-out notice stays until a check says the session is back.
      if (pane.getAttribute("data-state") !== "expired") setState("ready");
      // Soon, not after the 15 s of a burst of focus events: a load may be
      // the app's own logout (an error page where the sign-in page refused
      // the frame), and loads don't come in bursts.
      probe(2000);
    });
    if (frame) frame.remove();
    body.insertBefore(f, msg);
    frame = f;

    $("sh-title").textContent = item.name;
    pane.setAttribute("aria-label", item.name);
    $("sh-newtab").href = item.href;
    $("sh-msg-newtab").href = item.href;
    setIcon();
    setState("loading");
    timer = setTimeout(function () {
      if (f === frame) setState("slow");
    }, (Number(C.loadTimeout) || 20) * 1000);
    html.classList.add("sh-open");
    mark();
    changed();
    probe();
  }

  function close(updateUrl) {
    clearTimeout(timer);
    current = null;
    if (frame) frame.remove();
    frame = null;
    html.classList.remove("sh-open");
    pane.removeAttribute("data-state");
    msg.hidden = true;
    if (updateUrl && appFromHash() !== null) setHash(null, false);
    mark();
    changed();
  }

  function openByName(name, how) {
    if (!Object.prototype.hasOwnProperty.call(apps, name)) return false;
    open({ name: name, href: apps[name], icon: "" }, how);
    return true;
  }

  // The address bar changed (Back/Forward, an edited #app=...). An unknown
  // name closes the pane and leaves the address bar.
  function sync() {
    var name = appFromHash();
    if (name === null) {
      if (current) close(false);
    } else if ((!current || current.name !== name) && !openByName(name, "none")) {
      close(true);
    }
  }

  // ---- Homepage's links ------------------------------------------------
  function itemOf(a) {
    var li = a.closest("li.service, li.bookmark");
    var img = li && li.querySelector(".service-icon img, .bookmark-icon img");
    return {
      name: (li && li.getAttribute("data-name")) || a.hostname,
      href: a.href,
      icon: img ? img.currentSrc || img.src : "",
    };
  }

  // A plain click on a link aimed at the frame; Ctrl/Cmd/Shift/middle
  // clicks keep the browser's new tab or window.
  document.addEventListener(
    "click",
    function (e) {
      if (e.defaultPrevented || e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
      var a = e.target && e.target.closest ? e.target.closest("a[href]") : null;
      if (!a || a.target !== C.frame) return;
      e.preventDefault();
      var item = itemOf(a);
      if (current && frame && current.href === item.href) return; // already open
      open(item, "push");
    },
    true
  );

  // The origin of an http(s) address, else "".
  function originOf(href) {
    try {
      var u = new URL(href, location.href);
      return u.protocol === "https:" || u.protocol === "http:" ? u.origin : "";
    } catch (e) {
      return "";
    }
  }

  // The app an address belongs to: the app with that address, else the
  // first app with the same origin (another page of it). null: none.
  function appOf(href) {
    var origin = originOf(href);
    var names = Object.keys(apps);
    var same = null;
    for (var i = 0; i < names.length; i++) {
      if (apps[names[i]] === href) return names[i];
      if (same === null && origin && originOf(apps[names[i]]) === origin) same = names[i];
    }
    return same;
  }

  // Quick Launch opens its results with window.open(href, target). A result
  // without a target of its own takes settings.yaml's, the frame: that is
  // also "Visit URL" (any address typed in) and web searches. Only the
  // chart's apps go to the frame. Any other address gets a tab of its own,
  // as without the sidebar, so a page from elsewhere never shows under
  // this page's address (or gets the frame's allow list).
  var nativeOpen = window.open;
  window.open = function (url, target) {
    if (target !== C.frame) return nativeOpen.apply(window, arguments);
    var href = url ? absolute(url) : "";
    var name = href ? appOf(href) : null;
    if (name === null) return nativeOpen.call(window, url, "_blank", "noopener,noreferrer");
    open({ name: name, href: href, icon: "" }, "push");
    return null;
  };

  // Marks the open app in the sidebar, takes its icon for the toolbar and
  // gives the links that open in a new tab their tooltip. Runs again after
  // every re-render.
  function mark() {
    var list = document.querySelectorAll("li.service, li.bookmark");
    for (var i = 0; i < list.length; i++) {
      var li = list[i];
      var links = li.getElementsByTagName("a");
      var framed = false;
      for (var j = 0; j < links.length; j++) {
        if (links[j].target === C.frame) framed = true;
        else if (links[j].target === "_blank" && !links[j].title) links[j].title = C.newTab;
      }
      var on = !!current && framed && li.getAttribute("data-name") === current.name;
      li.classList.toggle("sh-active", on);
      if (on && !current.icon) {
        var img = li.querySelector(".service-icon img, .bookmark-icon img");
        if (img) {
          current.icon = img.currentSrc || img.src;
          setIcon();
        }
      }
    }
  }
  var queued = false;
  new MutationObserver(function () {
    if (queued) return;
    queued = true;
    requestAnimationFrame(function () {
      queued = false;
      mark();
    });
  }).observe($("__next") || document.body, { childList: true, subtree: true });

  // ---- Sign-in check ---------------------------------------------------
  // A framed app whose SSO session ended is sent to the sign-in page, which
  // refuses to be framed: the frame just shows an error. All apps share
  // Homepage's session, so ask Homepage: with Accept: application/json the
  // SSO answers 401 instead of redirecting. If the session is gone, reload
  // the whole page (the sign-in then happens in the window, not the frame)
  // and reopen the app afterwards; at most once a minute. No periodic check:
  // one while nobody looks would keep the session alive.
  // gap: at least this long after the last check (default 15 s).
  function probe(gap) {
    if (!C.probe || !window.fetch || leaving) return;
    gap = gap || 15000;
    var now = Date.now();
    var wait = lastProbe + gap - now;
    // One check covers a burst of events; an event inside the burst gets one
    // more check at its end (an app's own logout soon after the app opened
    // or the window got the focus would otherwise leave a blank frame).
    if (wait > 0) {
      if (!laterProbe || laterAt > now + wait) {
        clearTimeout(laterProbe);
        laterAt = now + wait;
        laterProbe = setTimeout(function () {
          laterProbe = 0;
          probe(gap);
        }, wait);
      }
      return;
    }
    lastProbe = now;
    fetch("/api/healthcheck", {
      headers: { Accept: "application/json" },
      cache: "no-store",
      credentials: "same-origin",
      redirect: "manual",
    }).then(
      function (r) {
        if (r.status === 401 || r.type === "opaqueredirect") signedOut();
        else if (r.ok && current && pane.getAttribute("data-state") === "expired") setState("ready");
      },
      function () {
        /* offline or Homepage restarting: nothing to say */
      }
    );
  }

  function signIn() {
    if (leaving) return;
    try {
      if (current) sessionStorage.setItem(RESUME, JSON.stringify({ name: current.name, t: Date.now() }));
      sessionStorage.setItem(REAUTH, String(Date.now()));
    } catch (e) {
      /* storage blocked: the app isn't reopened after the sign-in */
    }
    location.reload();
  }

  function signedOut() {
    var last = 0;
    try {
      last = Number(sessionStorage.getItem(REAUTH)) || 0;
    } catch (e) {
      last = Date.now();
    }
    if (Date.now() - last > 60000) signIn();
    else if (current) setState("expired");
  }

  // After that sign-in the address bar has lost #app=...
  function resumed() {
    try {
      var r = JSON.parse(sessionStorage.getItem(RESUME) || "null");
      sessionStorage.removeItem(RESUME);
      if (r && typeof r.name === "string" && Date.now() - r.t < 600000) return r.name;
    } catch (e) {
      /* nothing to resume */
    }
    return null;
  }

  window.addEventListener("focus", function () {
    if (current) probe();
  });
  document.addEventListener("visibilitychange", function () {
    if (current && document.visibilityState === "visible") probe();
  });

  // ---- Buttons and history ----------------------------------------------
  $("sh-toggle").addEventListener("click", function () {
    setCollapsed(!html.classList.contains("sh-collapsed"), true);
  });
  $("sh-reload").addEventListener("click", function () {
    if (current) open(current, "none");
  });
  $("sh-close").addEventListener("click", function () {
    close(true);
  });
  $("sh-msg-retry").addEventListener("click", function () {
    if (pane.getAttribute("data-state") === "expired") signIn();
    else if (current) open(current, "none");
  });
  $("sh-msg-hide").addEventListener("click", function () {
    msg.hidden = true;
  });
  window.addEventListener("popstate", sync);
  window.addEventListener("hashchange", sync);
  // Homepage's Sign out: close the app (its frame and connections) and open
  // nothing more; the window goes to the sign-out next.
  document.addEventListener("smarty-home:signing-out", function () {
    close(false);
    leaving = true;
    clearTimeout(laterProbe);
  });

  // ---- Start: reopen the app in the address bar, or the one open before
  // a sign-in.
  var resume = resumed(); // read even when unused, so it can't come back later
  var start = appFromHash();
  if (start !== null) {
    if (!openByName(start, "none")) setHash(null, false);
  } else if (resume !== null) {
    openByName(resume, "replace");
  }
  mark();
})();
