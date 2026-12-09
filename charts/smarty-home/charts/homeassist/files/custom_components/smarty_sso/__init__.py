"""Sign in to Home Assistant with the smarty-home chart's single sign-on.

Part of the smarty-home Helm chart (charts/homeassist, homeassist.route.
ssoLogin). Written for the chart, not vendored: GNU GPL version 3 or later,
like the rest of the repository (LICENSE at its root).

Built on Home Assistant's login provider API as of release 2026.12.0:
  https://github.com/home-assistant/core/blob/2026.12.0/homeassistant/auth/providers/__init__.py
  (AuthProvider.async_can_start_login, added in 2026.11; LoginFlow,
  MfaLoginFlow, AuthProvider.async_validate_refresh_token)
  https://github.com/home-assistant/core/blob/2026.12.0/homeassistant/auth/__init__.py
  (AuthManager.async_validate_access_token, async_remove_refresh_token)
  https://github.com/home-assistant/core/blob/2026.12.0/homeassistant/helpers/http.py
  (current_request, HomeAssistantView)

Traefik sends every request on Home Assistant's route through oauth2-proxy
(ForwardAuth). It removes the client's copies of oauth2-proxy's
X-Auth-Request-* headers and adds oauth2-proxy's own; a second Middleware
then adds a shared secret header. This integration adds a login provider
that Home Assistant offers, first, only to a request that

  - comes straight from a trusted proxy (the TCP peer, not X-Forwarded-For),
  - carries the shared secret (environment variable SMARTY_SSO_SECRET), and
  - names, in the username header, an active Home Assistant user whose own
    login (username/password) has exactly that username, or the one the
    `users` map gives for it.

Such a request signs in as that user without a form (Home Assistant's own
two-step verification still applies if the user turned it on). Every other
request (the phone app, http://<node-ip>:8123, an SSO user without a
matching Home Assistant user) gets the normal login page: the provider is
not offered, and Home Assistant refuses to start it. It never creates or
changes users. An SSO user without a matching Home Assistant user is logged
once (a warning), so the owner can map the name.

A login it made works through the proxy only for the same SSO user: when a
request through the proxy for another SSO user (or for none) uses it, be it
a page that loads or reconnects with the stored login, a REST call or a
renewal (refresh token, every 30 minutes), the login is ended (its refresh
token revoked, which also closes the connections that use it) and the
request is refused, so the browser signs in as the new SSO user. A page that
stays open and makes no such request keeps its user until it does. Home
Assistant counts each refused login as a failed login attempt (a warning in
its log and a "Login attempt failed" notification), as it does for any login
that was ended.

Signing out of the SSO (Homepage's Sign out) first POSTs /.smarty-home/forget
on Home Assistant's route (smarty.forgetPath); this integration answers it
by ending every login it made for that SSO user, in every browser (the
others sign in again by themselves while their SSO session lasts), so a page
still open elsewhere loses its connection and control. The answer also sets
a short-lived cookie: while it lasts, this browser gets no SSO login for
that SSO user, so a page open in another tab can't sign in again in the
moment before the browser's SSO cookie is gone (another SSO user who signs
in right after is not affected).

Without the secret or trusted_proxies, the provider stays registered but
off: it signs no one in and refuses to renew the logins it made, so those
browsers get the login page. (Without the provider at all, Home Assistant
would answer their renewals with HTTP 500.)

Uses private attributes of Home Assistant's auth manager (the provider list
and the user store), as every login provider integration has to, and wraps
its access token check. If they change, the provider is not added or never
offered, and the normal login stays.
"""

from __future__ import annotations

from collections import OrderedDict
from collections.abc import Mapping
import hashlib
from http import HTTPStatus
import hmac
from ipaddress import IPv4Address, IPv6Address, ip_address, ip_network
import logging
import os
from typing import Any

from aiohttp import web

from homeassistant.auth import InvalidAuthError
from homeassistant.auth.models import AuthFlowContext, AuthFlowResult, Credentials
from homeassistant.auth.models import RefreshToken, User, UserMeta
from homeassistant.auth.providers import AuthProvider, LoginFlow
from homeassistant.core import HomeAssistant, callback
from homeassistant.helpers.http import HomeAssistantView, current_request

try:  # Home Assistant 2026.12 validates with probatio, older ones voluptuous
    import probatio as vol
except ImportError:  # pragma: no cover
    import voluptuous as vol

try:  # Asks for the user's own second factor, if any (Home Assistant 2026.11+)
    from homeassistant.auth.providers import MfaLoginFlow as _BaseLoginFlow
except ImportError:  # pragma: no cover
    _BaseLoginFlow = LoginFlow

_LOGGER = logging.getLogger(__name__)

DOMAIN = "smarty_sso"
SECRET_ENV = "SMARTY_SSO_SECRET"
# Credentials of Home Assistant's own username/password login.
LOCAL_PROVIDER = "homeassistant"
MIN_SECRET_LENGTH = 32
# Homepage's Sign out POSTs here (the chart's smarty.forgetPath).
FORGET_PATH = "/.smarty-home/forget"
# Set by its answer: this browser has just signed out this SSO user (no SSO
# login for it, no renewal of one) for this many seconds, longer than the
# rest of the sign-out takes (oauth2-proxy clears its cookie right after).
# The value is a digest of the SSO username, not the name.
SIGNED_OUT_COOKIE = "smarty_sso_signed_out"
SIGNED_OUT_SECONDS = 5

CONF_USERNAME_HEADER = "username_header"
CONF_SECRET_HEADER = "secret_header"
CONF_TRUSTED_PROXIES = "trusted_proxies"
CONF_USERS = "users"

CONFIG_SCHEMA = vol.Schema(
    {
        DOMAIN: vol.Schema(
            {
                vol.Optional(
                    CONF_USERNAME_HEADER, default="X-Auth-Request-Preferred-Username"
                ): str,
                vol.Optional(CONF_SECRET_HEADER, default="X-Smarty-Sso-Secret"): str,
                # Empty: the provider is off (see above).
                vol.Optional(CONF_TRUSTED_PROXIES, default=[]): [str],
                # SSO username -> Home Assistant username, where they differ.
                vol.Optional(CONF_USERS, default={}): {str: str},
            }
        )
    },
    extra=vol.ALLOW_EXTRA,
)


async def async_setup(hass: HomeAssistant, config: dict[str, Any]) -> bool:
    """Add the provider in front of Home Assistant's own login."""
    if DOMAIN not in config:
        return True
    conf = config[DOMAIN]

    if not hasattr(AuthProvider, "async_can_start_login"):
        _LOGGER.error("Home Assistant is older than 2026.11; the SSO login is off")
        return True

    off = None
    secret = os.environ.get(SECRET_ENV, "")
    if len(secret) < MIN_SECRET_LENGTH:
        off = f"{SECRET_ENV} is missing or shorter than {MIN_SECRET_LENGTH} characters"
    try:
        proxies = [ip_network(net, strict=False) for net in conf[CONF_TRUSTED_PROXIES]]
    except ValueError as err:
        off, proxies = f"invalid trusted_proxies ({err})", []
    if not proxies and off is None:
        off = "no trusted_proxies"

    provider = SsoProvider(
        hass,
        hass.auth._store,  # noqa: SLF001
        {"type": DOMAIN, "id": None, "name": "Single sign-on"},
        secret=secret if off is None else "",
        proxies=proxies if off is None else [],
        username_header=conf[CONF_USERNAME_HEADER],
        secret_header=conf[CONF_SECRET_HEADER],
        users=conf[CONF_USERS],
    )
    providers: OrderedDict = OrderedDict()
    providers[(provider.type, provider.id)] = provider
    for key, other in hass.auth._providers.items():  # noqa: SLF001
        if key != (provider.type, provider.id):
            providers[key] = other
    hass.auth._providers = providers  # noqa: SLF001

    if off is not None:
        _LOGGER.warning("SSO login off (%s); logins it made are refused", off)
        return True

    _guard_access_tokens(hass, provider)
    hass.http.register_view(ForgetView(provider))
    # INFO: Home Assistant logs only warnings and errors unless asked to.
    _LOGGER.info(
        "SSO login on: header %s from %s",
        conf[CONF_USERNAME_HEADER],
        ", ".join(str(net) for net in proxies),
    )
    return True


def _guard_access_tokens(hass: HomeAssistant, provider: SsoProvider) -> None:
    """Refuse this provider's logins through the proxy for another SSO user.

    Home Assistant checks the access token of every REST call and of every
    websocket connection (a page that loads or reconnects) with
    hass.auth.async_validate_access_token, while current_request holds the
    request. Wrapping that one method also covers a page that loads with a
    login stored for the previous SSO user, which a renewal check alone
    would only catch once the access token is due.
    """
    auth = hass.auth
    validate = auth.async_validate_access_token

    @callback
    def async_validate_access_token(*args: Any, **kwargs: Any) -> RefreshToken | None:
        refresh_token = validate(*args, **kwargs)
        if refresh_token is None:
            return None
        try:
            if provider.ends_login(refresh_token):
                return None
        except Exception:  # noqa: BLE001 - never break Home Assistant's own check
            _LOGGER.exception("SSO check of a login failed; left to Home Assistant")
        return refresh_token

    auth.async_validate_access_token = async_validate_access_token


def _peer_ip(request: Any) -> IPv4Address | IPv6Address | None:
    """The TCP peer of the request: the proxy, never X-Forwarded-For."""
    transport = getattr(request, "transport", None)
    peer = transport.get_extra_info("peername") if transport is not None else None
    if not peer:
        return None
    try:
        addr = ip_address(peer[0])
    except ValueError:
        return None
    if isinstance(addr, IPv6Address) and addr.ipv4_mapped is not None:
        return addr.ipv4_mapped
    return addr


class SsoProvider(AuthProvider):
    """Login provider for requests that passed the SSO."""

    DEFAULT_TITLE = "Single sign-on"

    def __init__(
        self,
        hass: HomeAssistant,
        store: Any,
        config: dict[str, Any],
        *,
        secret: str,
        proxies: list,
        username_header: str,
        secret_header: str,
        users: Mapping[str, str],
    ) -> None:
        """Initialize the provider; no secret or no proxies: off."""
        super().__init__(hass, store, config)
        self._secret = secret.encode()
        self._proxies = proxies
        self._username_header = username_header
        self._secret_header = secret_header
        self._users = dict(users)
        self._unmatched: set[str] = set()

    @callback
    def proxied(self, request: Any) -> tuple[bool, str | None]:
        """Whether the request passed the SSO, and the SSO username it names.

        (False, None): not from a trusted proxy with the secret. (True, None):
        it is, but without exactly one non-empty username header.
        """
        if not self._secret or not self._proxies or request is None:
            return False, None
        peer = _peer_ip(request)
        if peer is None or not any(peer in net for net in self._proxies):
            return False, None
        secrets = request.headers.getall(self._secret_header, [])
        if len(secrets) != 1 or not hmac.compare_digest(
            secrets[0].encode(), self._secret
        ):
            return False, None
        names = request.headers.getall(self._username_header, [])
        if len(names) != 1 or not names[0]:
            return True, None
        return True, names[0]

    @staticmethod
    def signed_out_mark(sso_name: str) -> str:
        """SIGNED_OUT_COOKIE's value for an SSO username."""
        return hashlib.sha256(sso_name.encode()).hexdigest()[:32]

    @classmethod
    def signed_out(cls, request: Any, sso_name: str | None) -> bool:
        """Whether this browser signed this SSO user out a moment ago."""
        cookies = getattr(request, "cookies", None)
        mark = cookies.get(SIGNED_OUT_COOKIE) if cookies is not None else None
        return bool(mark and sso_name) and hmac.compare_digest(
            mark.encode(), cls.signed_out_mark(sso_name).encode()
        )

    @callback
    def user_for(self, sso_name: str | None) -> User | None:
        """The Home Assistant user an SSO username signs in as, or None."""
        if not sso_name:
            return None
        username = self._users.get(sso_name, sso_name)
        if (user := self.find_user(username)) is None and sso_name not in self._unmatched:
            self._unmatched.add(sso_name)
            mapped = f" (mapped to {username!r})" if username != sso_name else ""
            _LOGGER.warning(
                "SSO user %r%s has no active Home Assistant user of that username"
                " (Settings > People > Users); it gets Home Assistant's own login."
                " Map it in homeassist.route.ssoUsers",
                sso_name,
                mapped,
            )
        return user

    @callback
    def find_user(self, username: str) -> User | None:
        """Active, non-system user whose own login has exactly this username."""
        users = getattr(self.store, "_users", None)
        if not isinstance(users, dict):
            return None
        for user in users.values():
            if user.system_generated or not user.is_active:
                continue
            for cred in user.credentials:
                if (
                    cred.auth_provider_type == LOCAL_PROVIDER
                    and cred.data.get("username") == username
                ):
                    return user
        return None

    @callback
    def sso_user(self) -> User | None:
        """The user this request signs in as, or None."""
        request = current_request.get()
        trusted, sso_name = self.proxied(request)
        if not trusted or self.signed_out(request, sso_name):
            return None
        return self.user_for(sso_name)

    @callback
    def is_ours(self, refresh_token: RefreshToken) -> bool:
        """Whether this provider made the login."""
        cred = refresh_token.credential
        return (
            cred is not None
            and cred.auth_provider_type == self.type
            and cred.auth_provider_id == self.id
        )

    @callback
    def ends_login(self, refresh_token: RefreshToken) -> bool:
        """End a login of ours used through the proxy for another SSO user.

        True: refuse the request. Revoking the refresh token also closes its
        other connections (an open page of the previous user in this browser).
        Requests that didn't pass the proxy (or with the provider off) are
        left to Home Assistant.
        """
        if not self.is_ours(refresh_token):
            return False
        request = current_request.get()
        trusted, sso_name = self.proxied(request)
        if not trusted:
            return False
        user = self.user_for(sso_name)
        if (
            user is not None
            and user.id == refresh_token.user.id
            and not self.signed_out(request, sso_name)
        ):
            return False
        _LOGGER.info(
            "Ended a login of %s made through the SSO: used by SSO user %r",
            refresh_token.user.name,
            sso_name,
        )
        self.hass.loop.call_soon(
            self.hass.auth.async_remove_refresh_token, refresh_token
        )
        return True

    @callback
    def async_forget(self, user: User) -> int:
        """End every login this provider made for the user; how many."""
        tokens = [t for t in list(user.refresh_tokens.values()) if self.is_ours(t)]
        for refresh_token in tokens:
            self.hass.auth.async_remove_refresh_token(refresh_token)
        return len(tokens)

    @callback
    def async_can_start_login(self, context: AuthFlowContext) -> bool:
        """Offer the provider only to requests that can sign in with it."""
        return self.sso_user() is not None

    async def async_login_flow(self, context: AuthFlowContext | None) -> LoginFlow:
        """Return a flow that signs in without a form."""
        return SsoLoginFlow(self)

    async def async_get_or_create_credentials(
        self, flow_result: Mapping[str, str]
    ) -> Credentials:
        """Credentials linked to an existing user; never a new user."""
        user_id = flow_result["user"]
        user = await self.store.async_get_user(user_id)
        if user is None or user.system_generated or not user.is_active:
            raise InvalidAuthError("User not found")
        for cred in user.credentials:
            if cred.auth_provider_type == self.type and cred.auth_provider_id == self.id:
                return cred
        cred = self.async_create_credentials({"user_id": user_id})
        await self.store.async_link_user(user, cred)
        return cred

    async def async_user_meta_for_credentials(self, credentials: Credentials) -> UserMeta:
        """Never called: credentials are always linked to an existing user."""
        raise InvalidAuthError("The SSO login never creates users")

    @callback
    def async_validate_refresh_token(
        self, refresh_token: RefreshToken, remote_ip: str | None = None
    ) -> None:
        """Renew only through the proxy for the same SSO user.

        For another SSO user the token is left over from an earlier one in
        this browser: revoke it, which also closes its open connections.
        """
        request = current_request.get()
        trusted, sso_name = self.proxied(request)
        if not trusted:
            raise InvalidAuthError("Renew this login through the SSO")
        user = self.user_for(sso_name)
        if (
            user is None
            or user.id != refresh_token.user.id
            or self.signed_out(request, sso_name)
        ):
            self.hass.loop.call_soon(
                self.hass.auth.async_remove_refresh_token, refresh_token
            )
            raise InvalidAuthError("Signed in to the SSO as another user")


class ForgetView(HomeAssistantView):
    """Homepage's Sign out: end the SSO user's logins made by the provider.

    Only a POST that passed the proxy (Traefik routes FORGET_PATH here only
    for POST, behind the SSO check and the secret, and adds Clear-Site-Data)
    gets an answer; anything else gets 404, as if there were no such page.
    The answer's cookie (SIGNED_OUT_COOKIE) stops this browser's other tabs
    from signing this SSO user in again while the sign-out goes on.
    """

    url = FORGET_PATH
    name = "smarty_sso:forget"
    requires_auth = False

    def __init__(self, provider: SsoProvider) -> None:
        """Initialize the view."""
        self._provider = provider

    async def post(self, request: web.Request) -> web.Response:
        """End the logins; 202 also when there are none."""
        trusted, sso_name = self._provider.proxied(request)
        if not trusted or not sso_name:
            return web.Response(status=HTTPStatus.NOT_FOUND)
        if (user := self._provider.user_for(sso_name)) is not None:
            if count := self._provider.async_forget(user):
                _LOGGER.info(
                    "Signed out of the SSO: ended %d login(s) of %s", count, user.name
                )
        response = web.Response(
            status=HTTPStatus.ACCEPTED, headers={"Cache-Control": "no-store"}
        )
        response.set_cookie(
            SIGNED_OUT_COOKIE,
            self._provider.signed_out_mark(sso_name),
            max_age=SIGNED_OUT_SECONDS,
            path="/",
            secure=request.secure,
            httponly=True,
            samesite="Lax",
        )
        return response


class SsoLoginFlow(_BaseLoginFlow):
    """Login flow without a form of its own."""

    async def async_step_init(
        self, user_input: dict[str, str] | None = None
    ) -> AuthFlowResult:
        """Sign in as the SSO user, checked again for this request."""
        user = self._auth_provider.sso_user()
        if user is None:
            return self.async_abort(reason="not_allowed")
        return await self.async_finish({"user": user.id})
