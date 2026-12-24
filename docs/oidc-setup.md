# OIDC Authentication in Arbor

> Updated: 2026-12-23
> Audience: operators setting up Arbor for the first time, or adding human authentication to an existing install.

This guide explains how Arbor uses OpenID Connect (OIDC) for human identity, how to wire any compliant OIDC provider into Arbor, and what to do after your first login so the dashboard is actually usable.

---

## 1. Why Arbor uses OIDC

Arbor's security model is capability-based: every privileged action in the dashboard, MCP gateway, and consensus system requires the caller to hold a specific capability. To grant capabilities to a *human*, Arbor needs a verified, stable identifier for that person.

OIDC gives Arbor:

1. **A verified identity per login.** The provider tells Arbor "this request came from `sub=12345` at `iss=https://accounts.google.com`." Arbor doesn't store passwords or trust self-asserted ids.
2. **A stable `human_<hash>` agent id.** Arbor derives it deterministically as `"human_" <> sha256("#{iss}:#{sub}")[:40]`, so the same person logging in from the same provider always gets the same id. That id is what `Arbor.Security.assign_role/3` and `Arbor.Security.grant/1` target.
3. **No shared accounts.** Each human has their own identity, their own capability set, and their own audit trail. Suspending or revoking an identity in Arbor's `Identity.Registry` immediately stops it from authorizing anything.
4. **Provider neutrality.** Arbor doesn't ship an identity database. You bring whatever OIDC provider you already use (or self-host one — Zitadel is the worked example below).

---

## 2. Prerequisites

You need an OIDC provider that supports:

- **Authorization Code + PKCE** (for the browser-based dashboard login at `/auth/login`).
- **OIDC Discovery** (the well-known endpoint at `{issuer}/.well-known/openid-configuration`). Arbor reads the authorization, token, and userinfo endpoints from there.
- **Device Authorization Grant** (optional — only needed if you want the CLI device flow for `mix arbor.orchestrate`-style commands).

Any of these work out of the box: **Zitadel**, **Keycloak**, **Authentik**, **Google Identity**, **GitHub** (via their OIDC flow), **Auth0**, **Okta**.

You'll need three pieces of information from the provider after you set up an application:

| Value | Where it comes from |
|---|---|
| **Issuer URL** | Provider's base OIDC URL (e.g. `https://accounts.google.com`, `http://localhost:8080`) |
| **Client ID** | Generated when you create the application in the provider's console |
| **Client Secret** | Generated alongside the client ID (omit if you use PKCE-only) |

And one configuration decision on the provider side:

- **Redirect URI** must be set to `http://localhost:4001/auth/callback` for local dev (replace host/port for prod).
- **Post-logout Redirect URI**: `http://localhost:4001` (same host/port logic).

---

## 3. Configuring Arbor

Arbor reads OIDC config from environment variables at runtime (see `config/runtime.exs`). Put these in your `.env` file at the project root:

```bash
# Required
OIDC_ISSUER=https://your-provider.example.com
OIDC_CLIENT_ID=<from-your-provider>

# Required: who may log in, in one or both of these lists. See "Who may log in"
# below. With neither set, every login is refused.
OIDC_ALLOWED_SUBJECTS=<account-id>,<another-account-id>
# OIDC_ALLOWED_EMAIL_DOMAINS=example.com

# Optional — omit if you use PKCE-only (no client secret)
OIDC_CLIENT_SECRET=<from-your-provider>

# Optional — comma-separated. Defaults to "openid,email,profile"
# OIDC_SCOPES=openid,email,profile,groups

# Optional — disable device flow if you don't need CLI auth
# OIDC_DEVICE_FLOW=false

# Optional — separate client ID for the CLI device flow
# Useful when your provider distinguishes web apps from native apps
# (e.g. Zitadel's "Web" vs "Native" application types). Defaults to OIDC_CLIENT_ID.
# OIDC_DEVICE_CLIENT_ID=<native-app-client-id>

# Optional — permit http:// issuers. Production stays fail-closed unless this
# is true. Non-prod loopback issuers (localhost / 127.0.0.1 / ::1) default on
# so local Zitadel works without an extra flag.
# OIDC_ALLOW_HTTP=true
```

When **both** `OIDC_ISSUER` and `OIDC_CLIENT_ID` are present, Arbor activates OIDC. Either missing → OIDC is disabled.

### Who may log in

The provider vouches for who somebody is, not for whether they belong here: with Google as the provider, anybody with a Google account can finish the login. So Arbor admits only people on a list (since 2026-10-07):

- `OIDC_ALLOWED_SUBJECTS`: the provider's IDs for single accounts (the `sub` claim). That is not the user name: Zitadel uses a long number, Keycloak a UUID.
- `OIDC_ALLOWED_EMAIL_DOMAINS`: everybody whose e-mail address is in one of these domains, if the provider reports the address as verified. Never list a domain where anybody can get an address, such as `gmail.com`.

One of the two is enough. **To find your own subject**, log in once without being on the list. The browser then says that you are not on it, and the log names what to add:

```
[OIDC] Login refused, this person is not on the allowlist: subject "163840776835432705", e-mail domain "example.com" (verified). ...
```

Make sure that the line belongs to your own attempt, add the subject or the domain, and restart Arbor.

The dashboard and `mix arbor.orchestrate` check the lists at every login, also for people Arbor already knows, so taking somebody off stops their next login there. It does not shut them out: an open dashboard session lasts until it expires (an hour at most), their capabilities stay, and the terminal chat goes by who owns a conversation, not by the lists.

To shut somebody out at once, suspend their identity with `Arbor.Security.suspend_identity/2`. That also ends their open dashboard sessions and keeps them out of the terminal chat. The call needs the signing authority of somebody who holds `arbor://security/identity/suspend/<their id>`; there is no command or dashboard button for it yet.

### Who may read agents' memory

A login alone does not open an agent's goals, thoughts or knowledge (since 2026-12-23). That takes one of:

- the permission `arbor://memory/read/<agent id>`, or `arbor://memory/read/**` for every agent (§7). An administrator's `arbor://**` includes it. A permission that needs approval, or that limits how often it is used, does not count here.
- a place on the list `ARBOR_DASHBOARD_MEMORY_READERS`, which opens the memory of every agent to the people on it:

  ```bash
  ARBOR_DASHBOARD_MEMORY_READERS=human_<your-hash>,human_<another-hash>
  ```

  The list takes Arbor IDs, not the provider's account IDs. A refused memory page shows this line with your own ID in it. Restart Arbor after a change.

Both let people read, not edit. Without OIDC, the one local operator of a development dashboard reads everything.

Signals carry parts of agents' memory. Everybody who can log in sees on the Signals page which signals were sent. What a signal says is shown to those who may read the memory of the agent it names; if it names none, that takes `arbor://memory/read/**` or a place on the list.

### Production posture (P0-1)

`runtime.exs` sets `:arbor_dashboard, require_auth: true` in `:prod`. If `require_auth` is true but OIDC isn't configured, the dashboard halts with **503 Service Unavailable** rather than falling through to open access. You **must** configure OIDC for any production deployment, or the dashboard will refuse to serve traffic.

If a proxy serves the dashboard over HTTPS only, also set `ARBOR_DASHBOARD_SECURE_COOKIE=1`, so that browsers never send the session cookie over plain HTTP. Arbor cannot detect the proxy, so this is off by default.

Dev / test environments leave `require_auth` unset, so the dashboard runs open if you haven't wired OIDC yet. It then answers only to `localhost` and to IP addresses; see [`QUICKSTART.md`](QUICKSTART.md#caveats) for opening it by another host name.

---

## 4. Worked example: self-hosted Zitadel

If you want a turnkey self-hosted OIDC provider, Arbor ships a Docker compose stack for **Zitadel** under `docker/zitadel/`. The full per-step procedure (compose up, creating the Dashboard + CLI applications in Zitadel's console, populating `.env`) is in [`docker/zitadel/README.md`](../docker/zitadel/README.md).

In summary:

1. `cd docker/zitadel && docker compose up -d --wait` — Zitadel is reachable at `http://localhost:8080`.
2. Log in to the Zitadel console (`zitadel-admin@zitadel.localhost` / `Password1!`) and create a project + a **Web** application (Auth Code + PKCE) and optionally a **Native** application (for the CLI device flow).
3. Set the redirect URIs:
   - Web app → `http://localhost:4001/auth/callback`
   - Post-logout → `http://localhost:4001`
4. Copy the client IDs into your Arbor `.env`:
   ```bash
   OIDC_ISSUER=http://localhost:8080
   OIDC_CLIENT_ID=<dashboard-client-id>
   OIDC_CLIENT_SECRET=<dashboard-client-secret>   # omit for PKCE
   OIDC_DEVICE_CLIENT_ID=<cli-client-id>
   OIDC_ALLOWED_SUBJECTS=<your-user-id>           # see "Who may log in" in §3
   ```
   Non-prod loopback HTTP issuers are allowed automatically. In production set `OIDC_ALLOW_HTTP=true` if the issuer is still `http://`.
5. Restart Arbor.

That same .env block — with a different `OIDC_ISSUER` and client IDs — works for any other compliant provider.

---

## 5. Other providers (minimal config deltas)

The Arbor side is unchanged across providers; only the issuer URL and client setup differ.

### Google Identity

```bash
OIDC_ISSUER=https://accounts.google.com
OIDC_CLIENT_ID=<from-Google-Cloud-Console>
OIDC_CLIENT_SECRET=<from-Google-Cloud-Console>
```

Create the OAuth 2.0 client in Google Cloud Console (APIs & Services → Credentials → Create credentials → OAuth client ID → Web application). Add `http://localhost:4001/auth/callback` to "Authorized redirect URIs."

### Keycloak

```bash
OIDC_ISSUER=https://your-keycloak.example.com/realms/<realm-name>
OIDC_CLIENT_ID=<from-Keycloak-Clients>
OIDC_CLIENT_SECRET=<from-Keycloak-Clients>  # if confidential client
```

Create a client in your realm; set "Valid Redirect URIs" to `http://localhost:4001/auth/callback`. Use a confidential client if you want a secret, or a public client with PKCE if you don't.

### Authentik

```bash
OIDC_ISSUER=https://your-authentik.example.com/application/o/<app-slug>/
OIDC_CLIENT_ID=<from-Authentik>
OIDC_CLIENT_SECRET=<from-Authentik>
```

The issuer URL trailing slash matters for Authentik's discovery.

### GitHub

GitHub's OIDC is more limited (no full discovery, no device flow), so the integration is rougher. If you need a turnkey setup, prefer Zitadel, Keycloak, or Authentik.

---

## 6. The first login

Once OIDC is configured and Arbor is running:

1. Visit `http://localhost:4001` — the dashboard plug (`Arbor.Dashboard.OidcAuth`) sees no session and redirects to `/auth/login`.
2. `/auth/login` redirects to your provider's authorization endpoint with a PKCE challenge.
3. You authenticate at the provider.
4. The provider redirects back to `/auth/callback` with a code.
5. Arbor exchanges the code for tokens, validates them, checks that you are on the list (§3, "Who may log in"), and:
   - Derives your `human_id` as `"human_" <> sha256("#{iss}:#{sub}")[:40]`.
   - Registers your identity in `Arbor.Security.Identity.Registry` (or loads it if it already exists).
   - Grants nothing. Logging in assigns no role and no capability (as of 2026-10; earlier
     versions assigned `:viewer` and an ambient signal subscription here). Capabilities come
     from an administrator — see §7.
6. You're redirected to the dashboard with `current_agent_id` set in your session.

### Finding your `human_id` after login

Open `/memory/x` in the dashboard (any text will do in place of `x`). As long as you may not read the memory of agents, the page shows a line for `.env` with your `human_<hash>` in it. The log does not show it for a login through the browser.

Or from `iex`:

```elixir
# List recently-registered human identities
Arbor.Security.Identity.Registry.list()
|> Enum.filter(&String.starts_with?(&1, "human_"))
```

---

## 7. Bootstrap: granting yourself usable capabilities

Logging in grants nothing. That's deliberate — a fresh OIDC integration must not hand capabilities to every user who can log in. To actually use the dashboard (approve proposals, run actions, browse memory), you need to be granted capabilities. Only browsing memory has a second way, a list in `.env` (§3, "Who may read agents' memory").

**Granting needs an administrator.** Since 2026-10-06 every grant, revoke and
role assignment requires a caller-owned `actor_authority` whose principal
already holds `arbor://security/grant/<target>` (see
`.claude/skills/agent-security-gates.md` §33). A bare
`Arbor.Security.assign_role(id, :admin)` from `iex` no longer works: it fails
with `{:error, :capability_mutation_unauthorized}`. Every option below is
therefore performed *by an existing administrator*, passing
`actor_authority: authority` opened from that administrator's key.

### Where the first administrator comes from (genesis)

- **Local / development installs (no OIDC provider configured):** run
  `./bin/mix arbor.user.init` (see `docs/QUICKSTART.md` step 5). While no
  administrator exists yet, it signs a genesis request with the operator key
  file and `Arbor.Security.complete_local_genesis/1` grants that local operator
  identity `arbor://**`. Once any wildcard grant-holder exists, genesis is
  closed and the task reports it. Do this *before* configuring OIDC: genesis
  is refused while an OIDC provider is configured. If one is configured already,
  put a `#` in front of `OIDC_ISSUER` and `OIDC_CLIENT_ID` in `.env`, restart,
  run the task, remove the `#` and restart again.
  Later OIDC logins can be linked to the local operator with
  `mix arbor.user.link`. They then share the operator's conversations, but not
  its capabilities. Link only to an ID that this installation knows, like the one
  the task printed: a login that is linked to an unknown ID cannot open any
  conversation.
- **OIDC-only installs (production):** there is currently **no supported
  genesis path**. Local genesis is gated off whenever an OIDC provider is
  configured (and `allow_local_human_identity` is `false` outside `dev.exs`).
  How the first administrator of an OIDC-only install is created is an
  **open item** (decision 2026-10-08, D1).

### Option A — Full admin (simplest for single-operator deployments)

```elixir
# As an existing administrator, in iex:
Arbor.Security.assign_role("human_<your_hash>", :admin, actor_authority: authority)
```

The built-in `:admin` role grants `arbor://**` (wildcard), which matches every Arbor capability URI. One call, full access. On a local install the genesis grant above already gives the local operator exactly this.

### Option B — Scoped dev_admin (cleaner for multi-developer dev)

In `config/dev.exs`:

```elixir
config :arbor_capabilities, :enable_dev_admin_role, true
```

Then:

```elixir
Arbor.Security.assign_role("human_<your_hash>", :dev_admin, actor_authority: authority)
```

The `:dev_admin` role bundles the three capabilities that previously auto-granted on dashboard mount (`arbor://consensus/admin`, `arbor://trust/auto_promote/**`, `arbor://signals/subscribe/security`). It's narrower than `:admin` and never registered in `:prod` regardless of the flag.

### Option C — Custom role definitions (production)

Define exactly what each role grants in your `config/runtime.exs`:

```elixir
config :arbor_capabilities,
  roles: %{
    operator: [
      "arbor://memory/read/**",
      "arbor://signals/subscribe/security",
      "arbor://status/**"
    ],
    proposer: [
      "arbor://consensus/propose/code_modification",
      "arbor://memory/read/**"
    ]
  }
```

Then an administrator runs `Arbor.Security.assign_role(human_id, :operator, actor_authority: authority)` etc. Custom roles override built-ins of the same name.

`config :arbor_capabilities, :default_human_role` is still read by
`Arbor.Security.Role.default_human_role/0`, but as of 2026-10 no login path
assigns it, so setting it does not grant anything to new OIDC logins.

### Chatting and answering in the dashboard

A login that is not `:admin` needs these capabilities:

- `arbor://chat/agent/<agent_id>` to chat with an agent, or `arbor://chat/agent/**` for all
  agents. Whoever created the agent has it.
- `arbor://approval/answer` to answer when the agent asks for approval. The question
  appears in the chat.

There is no command for this yet. An administrator can grant both in a console on the
server (`./bin/mix arbor.attach` prints how to open one), signed with their key file:

```elixir
grant = fn principal, resource ->
  {:ok, key} = :file.open(Path.expand("~/.arbor/operator.key"), [:read, :raw, :binary])

  {:ok, capability, proof} =
    Arbor.Security.prepare_key_file_capability_grant(key, principal: principal, resource: resource)

  :ok = :file.close(key)
  Arbor.Security.submit_signed_capability_grant(capability, proof)
end

grant.("human_<your_hash>", "arbor://approval/answer")
grant.("human_<your_hash>", "arbor://chat/agent/<agent_id>")
```

`ARBOR_USER_ID` must also name a person (`docs/QUICKSTART.md`, step 5). Otherwise Arbor
refuses the action without asking.

---

## 8. CLI authentication (device flow)

If `OIDC_DEVICE_FLOW=true` (the default), CLI tools that need to authenticate as a human (e.g. `mix arbor.orchestrate` invoked outside a browser session) use the OAuth 2.0 Device Authorization Grant.

The command prints an address and a code, and waits until you have confirmed the login in a browser. Arbor keeps the provider's tokens only for that one command and never stores them, so every command that needs a login asks for a new one.

A file `~/.arbor/identity/oidc_tokens.enc` comes from a version before 2026-10-07. Arbor no longer reads it, and you can delete it.

---

## 9. Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| Dashboard returns **503** with "Dashboard authentication required but no OIDC provider configured" | `require_auth: true` (production default) but `OIDC_ISSUER` / `OIDC_CLIENT_ID` not set | Set both env vars and restart. |
| Dashboard returns **403** with "it answers only to localhost and to IP addresses" | Outside production, and the browser used a host name such as `devbox.lan` | List the name in `ARBOR_DEV_ALLOWED_HOSTS` and restart, or use the IP address. |
| Every login ends in **401** "Authentication failed", or pages keep reloading | `ARBOR_DASHBOARD_SECURE_COOKIE=1`, but the browser uses `http://`, where it drops the session cookie | Use HTTPS, or unset the variable and restart. |
| Login ends in **403** "you are not on the list of people who may use this Arbor", or `mix arbor.orchestrate` reports `:oidc_subject_not_allowlisted` | The account is in neither `OIDC_ALLOWED_SUBJECTS` nor `OIDC_ALLOWED_EMAIL_DOMAINS` | Add what the log line `[OIDC] Login refused` names and restart (§3, "Who may log in"). |
| Dashboard returns **404** at `/auth/login` | OIDC not configured (handler is in the no-OIDC branch) | Same as above. |
| Dashboard returns **502** with "OIDC issuer uses http://" or logs `{:invalid_issuer, :scheme_not_allowed}` | `OIDC_ISSUER` is `http://…` but `allow_http` is off (production default, or a non-loopback HTTP issuer in dev) | For local Zitadel keep `http://localhost:8080` in non-prod (loopback HTTP is allowed automatically). Otherwise set `OIDC_ALLOW_HTTP=true` and restart. |
| Provider rejects the redirect with "redirect_uri mismatch" | The provider's configured redirect URI doesn't match `http://localhost:4001/auth/callback` exactly (scheme, host, port, path must match) | Update the provider's app config. |
| Logged in successfully but every dashboard button fails with "Unauthorized" | Login grants no capabilities and nobody has run the bootstrap from §7 | Have an administrator assign a role (§7). A bare `assign_role/2` without `actor_authority:` fails with `:capability_mutation_unauthorized`; the first administrator comes from genesis (§7). |
| The memory page says "You may not read this memory", or the agents page hides goals and thoughts | Your login holds no permission to read that agent's memory | Do what the memory page says: get the permission, or have the operator list your ID in `ARBOR_DASHBOARD_MEMORY_READERS` (§3). |
| Logged in but `current_agent_id` is missing from socket assigns | The OidcAuth plug isn't running for the route (e.g. you removed it from the endpoint, or you're hitting an MCP endpoint that uses signed-request auth instead) | Check `apps/arbor_dashboard/lib/arbor_dashboard/endpoint.ex:7`. |
| `assign_role` went through, but my login still has no rights | The role went to another ID. | Compare the ID with the one that `/memory/x` shows (§6). It is derived, so it never changes for one account: `human_id = "human_" <> sha256("#{iss}:#{sub}")[:40]`. |
| Identity gets created but immediately rejected with `:identity_suspended` | Someone (or a previous test) suspended the identity in `Arbor.Security.Identity.Registry`. After H5, suspended identities deny regardless of capability presence. | Somebody who holds `arbor://security/identity/resume/<your human_id>` calls `Arbor.Security.resume_identity(your_human_id, actor_authority: authority)`, with an `authority` as in §7. |
| Identity status looks correct but `Arbor.Security.authorize/4` still denies | The strict-mode flags are flipped in your environment. Check `config :arbor_capabilities, :strict_identity_mode`. | Either grant the missing cap, or relax the flags in dev. |

---

## 10. Related references

- [`docker/zitadel/README.md`](../docker/zitadel/README.md) — full Zitadel docker-compose walkthrough.
- [`config/runtime.exs`](../config/runtime.exs) — authoritative source for every OIDC env var Arbor reads.
- [`docs/arbor-security-design.md`](arbor-security-design.md) — the broader security model (capabilities, trust tiers, authorization pipeline).
- The genesis and `assign_role(:admin)` / `:dev_admin` bootstrap above is the durable home for that operator guidance. It originated as a cheat-sheet in `SECURITY_REMEDIATION_BREAKAGE.md`, which was archived out of the repo root on 2026-06-24 once its `security/p0-h-remediation` branch merged; see git history (or the local `.arbor/security-history/` archive) for the per-fix restoration notes.
