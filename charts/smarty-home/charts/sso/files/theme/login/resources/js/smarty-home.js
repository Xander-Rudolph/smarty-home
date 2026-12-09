/*
 * Smarty Home login theme: the only script it adds (theme.properties,
 * scripts=). The household realm has "Remember me" on (sso chart:
 * realm.yaml, session-job.yaml), so that Keycloak's own login (its
 * KEYCLOAK_IDENTITY cookie, which "My account" uses) lasts as long as
 * oauth2-proxy's cookie, which keeps the dashboard and the apps signed in
 * across a browser restart anyway. Unticked, the box would only make "My
 * account" ask for the password again after a restart, so it is ticked and
 * hidden. Without this script the box shows, unticked, as Keycloak's stock
 * page has it. Realms without Remember me (master, the admin console's
 * sign-in) have no box: nothing happens there.
 */
(function () {
  "use strict";

  function tick() {
    var box = document.getElementById("rememberMe");
    if (!box || box.type !== "checkbox") return;
    box.checked = true;
    // keycloak.v2's field.checkbox: <div class="pf-v5-c-check"><label>...
    var row = box.closest(".pf-v5-c-check") || box.parentNode;
    if (row) row.style.display = "none";
  }

  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", tick);
  else tick();
})();
