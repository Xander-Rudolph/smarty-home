/*
 * Who is signed in, and Sign out (homepage.account), on Homepage behind the
 * SSO, with or without sidebar mode. Served as custom.js, after sidebar.js
 * in sidebar mode; the chart writes window.smartyHomeAccount above this
 * file:
 *   userinfo  path on Homepage's own host answered by oauth2-proxy: the
 *             signed-in user ({preferredUsername, email, ...}), 401 without
 *   signOut   the SSO sign-out (smarty.signOutUrl): oauth2-proxy ends the
 *             Keycloak session and clears its cookie, Keycloak sends the
 *             browser back here, and the SSO check shows the sign-in page
 *   forget    addresses on apps that keep a login of their own in this
 *             browser (global.sso.signOut.clearStorage); a signed-in POST
 *             to each gets Clear-Site-Data: "storage" for its app (and Home
 *             Assistant with route.ssoLogin also ends the logins it made)
 *
 * The control lives on <body>, outside React's tree, like sidebar.js's,
 * but first in it, so it also comes first when tabbing. Full dashboard: a
 * strip at the top right. Sidebar mode with an app open: the strip heads
 * the sidebar column; with the sidebar hidden or a narrow window, a button
 * at the right of the app's toolbar (sidebar.js's #sh-bar) instead, which
 * asks before signing out.
 *
 * https://<home>/#sign-out signs out straight away: Frigate's logout button
 * opens it (frigate.proxyAuth.logoutUrl), in the sidebar's frame or a tab.
 */
(function () {
  "use strict";

  var A = window.smartyHomeAccount;
  if (!A || window.smartyHomeAccountStarted) return;
  window.smartyHomeAccountStarted = true;
  var SIGN_OUT_HASH = "#sign-out";

  // Homepage inside a frame (an app linked back to it, or an app's logout
  // button sent the sidebar's frame to #sign-out): a plain page, except that
  // #sign-out signs out the window around it.
  if (window.top !== window.self) {
    if (location.hash !== SIGN_OUT_HASH) return;
    try {
      // Only Homepage's own window (same origin) has it.
      if (typeof window.top.smartyHomeSignOut === "function") {
        window.top.smartyHomeSignOut();
        return;
      }
    } catch (e) {
      /* another site's window: sign out here */
    }
    forgetThen(function () {
      location.replace(A.signOut);
    });
    return;
  }

  // Drawn after Lucide icons (user, log-out): ISC license, parts from
  // Feather (MIT); see licenses/lucide-LICENSE.txt next to this file.
  var PATHS = {
    user: '<path d="M20 21a8 8 0 0 0-16 0"/><circle cx="12" cy="7" r="4"/>',
    out: '<path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"/><path d="M16 17l5-5-5-5"/><path d="M21 12H9"/>',
  };
  function icon(name) {
    return (
      '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"' +
      ' stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
      PATHS[name] +
      "</svg>"
    );
  }
  function $(id) {
    return document.getElementById(id);
  }

  var box = document.createElement("div");
  box.id = "sh-account";
  box.setAttribute("role", "group");
  box.setAttribute("aria-label", "Account");
  box.innerHTML =
    '<span id="sh-user" hidden>' + icon("user") +
    '<span id="sh-user-name" aria-hidden="true"></span><span id="sh-user-sr" class="sh-sr-only"></span></span>' +
    '<button type="button" class="sh-signout">' + icon("out") + '<span class="sh-signout-text">Sign out</span></button>' +
    '<span id="sh-account-status" class="sh-sr-only" role="status" aria-live="polite"></span>';
  // Before Homepage's own page: first in the tab order, as on screen.
  document.body.insertBefore(box, document.body.firstChild);

  var buttons = [box.querySelector(".sh-signout")];
  // Sidebar mode: the same button in the app's toolbar, for when the strip
  // above the sidebar isn't shown; at the right, away from the sidebar
  // toggle, before the app's own buttons. It asks first (#sh-confirm).
  var bar = $("sh-bar");
  var barButton = null;
  if (bar) {
    barButton = document.createElement("button");
    barButton.type = "button";
    barButton.id = "sh-bar-signout";
    barButton.className = "sh-signout";
    barButton.setAttribute("aria-haspopup", "dialog");
    barButton.innerHTML = icon("out");
    var sep = document.createElement("span");
    sep.className = "sh-bar-sep";
    sep.setAttribute("aria-hidden", "true");
    var newTab = $("sh-newtab");
    bar.insertBefore(barButton, newTab);
    bar.insertBefore(sep, newTab);
    buttons.push(barButton);
  }

  var who = "";
  function labels() {
    var name = who ? "Sign out " + who : "Sign out";
    // The Keycloak admin console (realm master) and ntfy keep their own
    // logins: say so, as the strip's label is all a user sees.
    var text = name + " from the household sign-in in this browser";
    buttons.forEach(function (el) {
      if (busy) return;
      el.title = text + " (the Keycloak admin console and ntfy keep their own logins)";
      el.setAttribute("aria-label", text);
    });
  }

  // ---- Sign out -----------------------------------------------------------
  // The open app goes first (sidebar.js closes the pane, its frame and its
  // connections, and opens nothing more), then every app that keeps a login
  // of its own in this browser forgets it, then the whole window goes to
  // the sign-out (never just the app's frame). The apps get at most 3
  // seconds; signing out doesn't wait longer for one that doesn't answer.
  var busy = false;
  function forgetThen(next) {
    var asks = (window.fetch ? A.forget || [] : []).map(function (url) {
      // POST: the only method the apps' routes forget on. Browsers send the
      // SSO cookie with it from this page (the same site), never from
      // another site's.
      return fetch(url, { method: "POST", mode: "no-cors", credentials: "include", cache: "no-store" }).catch(
        function () {
          /* offline or refused: sign out anyway */
        }
      );
    });
    Promise.race([
      Promise.all(asks),
      new Promise(function (done) {
        setTimeout(done, 3000);
      }),
    ]).then(next);
  }
  function signOut() {
    if (busy) return;
    busy = true;
    hideConfirm(false);
    buttons.forEach(function (el) {
      el.disabled = true;
      el.setAttribute("aria-busy", "true");
      el.setAttribute("aria-label", "Signing out…");
      el.title = "Signing out…";
    });
    box.querySelector(".sh-signout-text").textContent = "Signing out…";
    $("sh-account-status").textContent = "Signing out…";
    document.dispatchEvent(new CustomEvent("smarty-home:signing-out"));
    var frame = $("sh-frame");
    if (frame) frame.remove();
    forgetThen(function () {
      // replace: Back doesn't return to the signed-out dashboard.
      location.replace(A.signOut);
    });
  }
  // For Homepage inside the sidebar's frame (#sign-out above).
  window.smartyHomeSignOut = function () {
    setTimeout(signOut, 0);
  };

  // ---- Asking first (toolbar button) ---------------------------------------
  var confirmBox = null;
  function showConfirm() {
    if (busy) return;
    var body = $("sh-body");
    if (!body) return signOut();
    if (!confirmBox) {
      confirmBox = document.createElement("div");
      confirmBox.id = "sh-confirm";
      confirmBox.setAttribute("role", "alertdialog");
      confirmBox.setAttribute("aria-labelledby", "sh-confirm-text");
      confirmBox.innerHTML =
        '<p id="sh-confirm-text"></p><span id="sh-confirm-actions">' +
        '<button type="button" id="sh-confirm-yes">' + icon("out") + "<span>Sign out</span></button>" +
        '<button type="button" id="sh-confirm-no">Cancel</button></span>';
      body.appendChild(confirmBox);
      $("sh-confirm-yes").addEventListener("click", signOut);
      $("sh-confirm-no").addEventListener("click", function () {
        hideConfirm(true);
      });
      confirmBox.addEventListener("keydown", function (e) {
        if (e.key === "Escape") {
          e.stopPropagation();
          hideConfirm(true);
        }
      });
    }
    $("sh-confirm-text").textContent =
      (who ? "Sign out " + who + "?" : "Sign out?") +
      " This ends the household sign-in in this browser; you'll need your password again.";
    confirmBox.hidden = false;
    if (barButton) barButton.setAttribute("aria-expanded", "true");
    $("sh-confirm-yes").focus();
  }
  function hideConfirm(refocus) {
    if (!confirmBox || confirmBox.hidden) return;
    confirmBox.hidden = true;
    if (barButton) {
      barButton.setAttribute("aria-expanded", "false");
      if (refocus) barButton.focus();
    }
  }

  buttons[0].addEventListener("click", signOut);
  if (barButton)
    barButton.addEventListener("click", function () {
      if (confirmBox && !confirmBox.hidden) hideConfirm(true);
      else showConfirm();
    });
  // Leaving the app, or the strip taking over, drops the question.
  document.addEventListener("smarty-home:pane", function () {
    hideConfirm(false);
  });

  // An app's logout button (Frigate's) opened #sign-out in this window.
  function fromHash() {
    if (location.hash !== SIGN_OUT_HASH) return;
    history.replaceState(history.state, "", location.pathname + location.search);
    signOut();
  }
  window.addEventListener("hashchange", fromHash);

  // ---- Who is signed in ----------------------------------------------------
  // Asked when the page loads and again when it is shown after a while
  // (another tab may have signed in as someone else). No timer: a check
  // while nobody looks would keep the session alive.
  var lastAsked = 0;
  function ask() {
    if (busy || !window.fetch) return;
    lastAsked = Date.now();
    fetch(A.userinfo, {
      credentials: "same-origin",
      cache: "no-store",
      redirect: "manual",
      headers: { Accept: "application/json" },
    })
      .then(function (r) {
        return r.ok ? r.json() : null;
      })
      .then(
        function (u) {
          show(u && typeof u === "object" ? String(u.preferredUsername || u.email || "") : "", u && u.email);
        },
        function () {
          /* offline: keep what is shown */
        }
      );
  }
  function show(name, email) {
    if (busy) return;
    who = name;
    var el = $("sh-user");
    var extra = email && email !== name ? " (" + email + ")" : "";
    $("sh-user-name").textContent = name;
    $("sh-user-sr").textContent = name ? "Signed in as " + name + extra : "";
    el.title = name ? "Signed in as " + name + extra : "";
    el.hidden = !name;
    labels();
  }
  document.addEventListener("visibilitychange", function () {
    if (document.visibilityState === "visible" && Date.now() - lastAsked > 60000) ask();
  });
  labels();
  fromHash();
  ask();
})();
