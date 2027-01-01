# Security Policy & Architecture

This document is for **household operators, deployers, and security reviewers**: what Finance Smith does to protect data, what you must configure, and what remains on the roadmap.

**Developers and AI coding tools** must follow **[AGENT_SECURITY.md](AGENT_SECURITY.md)** for implementation rules (secrets, logging, Cloak, `authorize?: false`, dependencies).

---

## Overview

Finance Smith is a strictly scoped, privately hosted financial application. It aggregates personal transaction data from external providers (Plaid) into a self-managed PostgreSQL database, with optional archival of raw payloads to Backblaze B2. It is designed for **single-household** use and is not a multi-tenant SaaS product.

The application **runs an HTTP server** (Phoenix / Bandit) for the web UI: registration, sign-in, optional TOTP multi-factor authentication (MFA), and authenticated LiveView pages. **TLS termination** for internet-facing deployments is an **operator responsibility** (reverse proxy); see [§5](#5-infrastructure--network-security).

Foundational principles:

- **Data sovereignty:** Financial data is owned and stored by the household operator, shared with third parties only as required for chosen integrations (e.g. Plaid).
- **Strict secret isolation:** Credentials are not embedded in the codebase; secrets are supplied via the host environment.
- **Least privilege:** External integrations use minimum necessary permissions (e.g. scoped B2 application keys).
- **Defense in depth for sensitive tokens:** The Plaid `access_token` is encrypted at rest and used only where the sync pipeline needs it.

---

## Status legend

| Tag | Meaning |
|-----|---------|
| `[ACTIVE]` | Implemented in the current codebase. |
| `[PLANNED]` | Agreed security control **not** yet implemented; do not assume it is enforced. |

Contributors should keep tags aligned with the code. Coding constraints for agents live in [AGENT_SECURITY.md](AGENT_SECURITY.md).

---

## 1. Secret management & environment configuration

### `[ACTIVE]` Environment-based secret injection

- **Storage:** Secrets are typically provided via a `.env` file on the host (gitignored). Never commit `.env`.
- **File permissions:** Restrict the file to the OS user running the application:

  ```bash
  chmod 600 /path/to/.env
  ```

- **Production:** [`config/runtime.exs`](config/runtime.exs) reads required values with `System.get_env/1` and **raises at startup** if mandatory variables are missing (database, Cloak, Plaid, B2, Phoenix secret key base, etc.).
- **Development / test:** [`config/config.exs`](config/config.exs) can load `.env` before other config; [`config/dev.exs`](config/dev.exs) and [`config/test.exs`](config/test.exs) define non-production behavior (e.g. B2 may be omitted in dev/test).
- **Template:** [`.env.example`](.env.example) lists variables with placeholders. Do not use placeholder values in production.

### Environment variables (summary)

| Variable | Purpose | Required in |
|----------|---------|-------------|
| `DATABASE_URL` | PostgreSQL URL | **Production** (`runtime.exs`) |
| `POOL_SIZE` | DB pool size | **Production** |
| `SECRET_KEY_BASE` | Phoenix session signing | **Production**; also dev/test via `SECRET_KEY_BASE` / `SECRET_KEY_BASE_TEST` |
| `PORT` | HTTP listen port | **Production** (default 4000 if unset) |
| `CLOAK_KEY` | Base64 AES-256-GCM key for Vault / AshCloak | **Dev and prod** (see `dev.exs` / `runtime.exs`); test may use `CLOAK_KEY_TEST` |
| `PLAID_CLIENT_ID`, `SANDBOX_PLAID_SECRET` | Plaid API (sandbox) | **Dev/test** via `config.exs`; also **Production** when `PLAID_ENV=sandbox` |
| `PLAID_CLIENT_ID`, `PRODUCTION_PLAID_SECRET` | Plaid API (production) | **Production** — enforced via `runtime.exs` when `PLAID_ENV` is unset or `production` |
| `PLAID_ENV` | Plaid environment selector (`sandbox` or `production`) | **Production** (`runtime.exs`). Defaults to `production`. Set to `sandbox` for prod-mode containers targeting Plaid Sandbox (e.g. staging). |
| `B2_KEY_ID`, `B2_APP_KEY`, `B2_BUCKET_NAME` | Backblaze B2 | **Production** (`runtime.exs`). **Dev/test:** may be empty (archive disabled; sync still processes in memory) |
| `B2_KEY_NAME` | Informational operator label for the B2 key (not read by app config) | Optional |
| `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_HOST`, `POSTGRES_PORT`, `POSTGRES_DB`, `POSTGRES_TEST_DB` | Local or external DB in dev/test | **Dev/test** when not using `DATABASE_URL` |
| `POSTGRES_POOL_SIZE` | DB pool size in dev/test | **Dev/test** (`dev.exs`); production uses `POOL_SIZE` via `DATABASE_URL` |
| `PHX_HOST` | Public hostname for Phoenix `Endpoint.url/0` — used for Plaid OAuth redirect URIs and `/mcp` allowed origin when set | **Production** required; **Dev** optional (set when using a Cloudflare Tunnel or similar for Plaid OAuth) |
| `MCP_ALLOW_REMOTE` | Set to `"true"` to allow non-loopback or proxy-forwarded requests to `/mcp` in `:prod` (default: loopback-only HTTP `403` for remote callers) | Optional |
| `CLOUDFLARE_TUNNEL_TOKEN` | Cloudflare Tunnel daemon auth token | **Production** when using the tunnel; **local Compose** only if you run `docker compose --profile tunnel` (see [`compose.yaml`](compose.yaml)) |

Additional keys (e.g. `CLOAK_KEY_TEST`, `POSTGRES_TEST_DB`) appear in [`.env.example`](.env.example).

Generate a new `CLOAK_KEY` (32 random bytes, base64):

```bash
elixir -e '32 |> :crypto.strong_rand_bytes() |> Base.encode64() |> IO.puts()'
```

---

## 2. Encryption at rest

### `[ACTIVE]` Plaid access token — AES-256-GCM (Cloak / AshCloak)

The Plaid `access_token` grants ongoing read access to linked accounts. It is the most sensitive credential the app stores.

- **Vault:** [`lib/finance_smith/vault.ex`](lib/finance_smith/vault.ex) — `Cloak.Ciphers.AES.GCM` with a 12-byte IV; key from `CLOAK_KEY`.
- **Storage:** [`lib/finance_smith/banking/plaid_item.ex`](lib/finance_smith/banking/plaid_item.ex) — AshCloak encrypts `access_token` into the `encrypted_access_token` column.
- **Use:** The token is consumed inside the **Oban-backed sync pipeline** ([`SyncWorker`](lib/finance_smith/data_lake/sync_worker.ex)) when calling Plaid, and in the **actor-authorized balance refresh** path ([`:fetch_realtime_balances`](lib/finance_smith/banking/plaid_item/changes/fetch_realtime_balances.ex)) — a tightly scoped `before_action` load that never returns the token to the UI. It must not be loaded for bulk UI listing of items.
- **Hybrid balance model `[ACTIVE]`:** Transaction sync responses include free cached balances. [`SyncWorker`](lib/finance_smith/data_lake/sync_worker.ex) claims a 24-hour paid `/accounts/balance/get` window, issues the paid fetch first, and applies sync-payload cached balances only as a same-run fallback when that paid call fails and the claim is still held. Users may trigger an intentional refresh from [`AccountLive`](lib/finance_smith_web/live/account_live.ex) with a cost advisory when the paid-refresh window was recently claimed. Implementation rules and permitted load sites: **[AGENT_SECURITY.md](AGENT_SECURITY.md)** (rule 6).

### `[ACTIVE]` MFA secrets (TOTP)

When MFA is enabled, **`mfa_secret`** and **`recovery_codes`** on the `User` resource are encrypted with the same Vault ([`lib/finance_smith/identity/user.ex`](lib/finance_smith/identity/user.ex)).

### `[ACTIVE]` Backblaze B2 — server-side encryption

Archived raw JSON is stored in a **private** B2 bucket with **Backblaze default encryption** (bucket-level SSE). Operators enable this when creating the bucket.

### `[ACTIVE]` B2 content integrity

Uploads send an `X-Bz-Content-Sha1` header so B2 can reject corrupted payloads. Implementation: [`lib/finance_smith/data_lake/b2.ex`](lib/finance_smith/data_lake/b2.ex).

---

## 3. External services & API integrations

### A. Plaid

#### `[ACTIVE]` Data in transit

Requests use the `plaid_elixir` library over **TLS**. Production uses `https://production.plaid.com/` (TLS 1.2+).

#### `[ACTIVE]` Credential scoping

One Plaid environment per runtime configuration. Dev/test always uses the Plaid Sandbox. In production, [`config/runtime.exs`](config/runtime.exs) selects the environment via `PLAID_ENV`:

- `PLAID_ENV` unset or `production` (default) → `https://production.plaid.com/` + `PRODUCTION_PLAID_SECRET`.
- `PLAID_ENV=sandbox` → `https://sandbox.plaid.com/` + `SANDBOX_PLAID_SECRET`. Useful for staging prod-mode containers where live Plaid access is not desired.

The startup `raise` ensures the correct secret is present for whichever environment is selected.

#### `[PLANNED]` Webhook signature verification

There is **no Plaid webhook ingestion endpoint** today; sync is **on-demand** via Oban. The app **does** expose **browser** HTTP routes (login, MFA, dashboard).

If webhooks are added:

- Validate Plaid’s `Plaid-Verification` JWT on every request using Plaid’s published keys.
- Reject failed verification with `401` before enqueueing work.
- Reference: [Plaid webhook verification](https://plaid.com/docs/api/webhooks/webhook-verification/).

### B. Backblaze B2

#### `[ACTIVE]` Scoped application keys

Use an application key limited to the archive bucket with **read** and **write** only—not the master account key. See [`docs/infrastructure.md`](docs/infrastructure.md).

#### `[ACTIVE]` Auth token isolation

Session tokens for the B2 API live in the **`B2.AuthServer`** process ([`lib/finance_smith/data_lake/b2/auth_server.ex`](lib/finance_smith/data_lake/b2/auth_server.ex)), not on disk or in the database; refreshed on `401`.

#### `[PLANNED]` Event notification HMAC

If B2 event notifications are enabled later, validate `X-Bz-Event-Notification-Signature` before acting on payloads.

### C. AWS (not in current architecture)

No AWS SDK or services in the default pipeline. Future AWS use should follow least-privilege IAM (`[PLANNED]` in prior revisions; treat as policy guidance if added).

---

## 4. Application security

### A. User authentication

#### `[ACTIVE]` Password hashing

Registration and sign-in use **`bcrypt_elixir`** (`Bcrypt`). Passwords are never stored in plaintext; `password_hash` is marked sensitive on the Ash `User` resource. Dedicated actions: `:register`, `:sign_in` ([`lib/finance_smith/identity/user.ex`](lib/finance_smith/identity/user.ex), [`lib/finance_smith/identity.ex`](lib/finance_smith/identity.ex)).

#### `[ACTIVE]` Multi-factor authentication (TOTP)

Users can enable **TOTP** (compatible authenticator apps) via LiveView flows; MFA verification is required before accessing the main authenticated session. Secrets at rest use Vault as described in [§2](#2-encryption-at-rest).

#### `[ACTIVE]` Account lockout

Failed sign-in attempts are tracked; persistent lockout is enforced after repeated failures (see domain and User actions).

#### `[ACTIVE]` MCP Personal Access Tokens (`/mcp`)

The Streamable HTTP MCP endpoint (`/mcp`) is guarded by [`FinanceSmithWeb.Plugs.McpEndpoint`](lib/finance_smith_web/plugs/mcp_endpoint.ex):

- **Loopback-only by default in production:** Requests in `:prod` are rejected with HTTP `403` unless the client connects from loopback (`127.0.0.0/8` or `::1`) without forwarding headers (`cf-connecting-ip`, `x-forwarded-for`), or `MCP_ALLOW_REMOTE=true` is explicitly set.
- **Hashed Bearer tokens at rest:** Personal Access Tokens ([`FinanceSmith.Identity.McpApiToken`](lib/finance_smith/identity/mcp_api_token.ex), `core.mcp_api_tokens`) use 256-bit CSPRNG `fs_mcp_...` secrets. Only the 12-character prefix and lower-hex SHA-256 `token_hash` are persisted; raw tokens are returned once on issuance and must never be logged.
- **Pre-parse auth & body cap:** Missing, malformed, expired, revoked, or locked-user tokens return HTTP `401` before any request body bytes are read. JSON payloads are capped at 64 KB (`413`).
- **Actor & Origin enforcement:** Authenticated calls bind `%User{}` via `Ash.PlugHelpers.set_actor/2` so all Ash household/personal policies apply unchanged. Browser `Origin` headers are restricted to loopback origins plus `https://<PHX_HOST>` when set.

### B. Authorization

#### `[ACTIVE]` Policies on `User`

`FinanceSmith.Identity.User` uses **`Ash.Policy.Authorizer`** with policies for self-service read and MFA actions, and documented bypasses for unauthenticated registration and sign-in.

#### `[ACTIVE]` Policies on core banking resources (`PlaidItem`, `Account`, `Transaction`)

[`FinanceSmith.Banking.PlaidItem`](lib/finance_smith/banking/plaid_item.ex), [`Account`](lib/finance_smith/banking/account.ex), and [`Transaction`](lib/finance_smith/banking/transaction.ex) use **`Ash.Policy.Authorizer`**, consistent with **`User`** (subsection above). Reads are authorized for the actor via a two-branch expression:

1. **Personal ownership** — `user_id == actor_id` (direct on `PlaidItem`; via `plaid_item.user_id` for `Account`; via `account.plaid_item.user_id` for `Transaction`).
2. **Household membership** — the actor's `household_id` matches the owning user's `household_id`. Every registered user belongs to exactly one household (created automatically on registration). All household members can read each other's Plaid items, accounts, and transactions.

This sharing model is intentional: Finance Smith is a single-household tool and household members are fully trusted. User-initiated writes are denied at the policy layer except **`PlaidItem.create_from_public_token`** (OAuth link completion). Background jobs (e.g. [`SyncWorker`](lib/finance_smith/data_lake/sync_worker.ex), [`TransactionProcessor`](lib/finance_smith/data_lake/transaction_processor.ex)) use **`authorize?: false`** for system-only persistence. LiveViews use the `get_plaid_item_summary_by_id` / `list_active_plaid_items` code interfaces (action `:read_for_ui` / `:list_active`), which do not select the cloaked `access_token`. The full-read code interface `get_plaid_item_by_id` (primary `:read`, which can decrypt the token) should only be used in non-UI, system contexts. Implementation details and agent rules: **[AGENT_SECURITY.md](AGENT_SECURITY.md)** (Authorization posture).

#### `[ACTIVE]` Household aggregate reads

[`FinanceSmith.Identity.Household`](lib/finance_smith/identity/household.ex) and [`FinanceSmith.Identity.User`](lib/finance_smith/identity/user.ex) expose Ash aggregates (`total_assets`, `total_liabilities`, `outflow_30d`, `inflow_30d`, `active_streams_count`) that are computed in SQL over the household's or user's banking data. `Household` uses `Ash.Policy.Authorizer`: reads are restricted to the actor whose `household_id` matches the record's `id`; all write actions are denied at the policy layer.

#### `[PLANNED]` Ash multitenancy

`Household` is a logical grouping; Ash **multitenancy** is not configured. If multiple households could share one instance, add resource-level multitenancy and automatic `household_id` scoping.

---

## 5. Infrastructure & network security

### `[ACTIVE]` SSH key-pair authentication

Production host access should use SSH keys; disable password auth in `sshd_config` where applicable:

```
PasswordAuthentication no
ChallengeResponseAuthentication no
```

### `[ACTIVE]` HTTPS / TLS termination (operator responsibility)

TLS termination is the **operator's responsibility**. The application does not terminate TLS itself; Phoenix listens on plain HTTP and relies on a reverse proxy to handle HTTPS and set the `x-forwarded-proto` header. Phoenix is configured to trust that header: `force_ssl: [rewrite_on: [:x_forwarded_proto]]` in `config/runtime.exs`. The real client IP is restored from `cf-connecting-ip` / `x-forwarded-for` by the `RemoteIp` plug in `FinanceSmithWeb.Endpoint`.

**Cloudflare Tunnel (supported Compose option):** The repo ships a `cloudflared` service in [`compose.yaml`](compose.yaml) as a convenient TLS termination path. It is **opt-in** (`profiles: ['tunnel']`); start it with `docker compose --profile tunnel up` when `CLOUDFLARE_TUNNEL_TOKEN` is set. The daemon opens an outbound-only QUIC connection to Cloudflare's edge (Zero Trust > Networks > Tunnels), which terminates TLS and forwards plain HTTP to Phoenix at `http://localhost:4000`.

When using Cloudflare Tunnel:

- TLS 1.2+ and certificate lifecycle are managed entirely by Cloudflare — no certificates to rotate manually.
- `Strict-Transport-Security` can be enforced via Cloudflare's edge settings (enable HSTS in the Cloudflare SSL/TLS dashboard for the zone).
- The tunnel token (`CLOUDFLARE_TUNNEL_TOKEN`) must be set in the host environment; see the environment variables table above.

Any other reverse proxy (nginx, Caddy, Traefik, etc.) that correctly sets `x-forwarded-proto` and trusted `x-forwarded-for` / real-IP headers is equally valid.

---

## 6. Dependency & vulnerability management

### `[ACTIVE]` Elixir dependency auditing

Run `mix audit` (alias for `mix deps.audit`, provided by the `mix_audit` dev dependency) and `mix hex.audit` to surface known CVEs in dependencies. Run them before modifying `mix.exs` and patch within a reasonable window. The project has no in-repo CI yet; run `mix audit` manually in your workflow.

Reviewed upstream exceptions:
- **`hackney 1.25.0` (`GHSA-gp9c-pm5m-5cxr`, `GHSA-j9wq-vxxc-94wf`, `GHSA-mp55-p8c9-rfw2`, `GHSA-pj7v-xfvx-wmjq`):** Retained in `mix.lock` solely because `plaid_elixir 3.4.0` declares a compile-time `{:hackney, "~> 1.18"}` dependency (upstream patched in breaking major `hackney 4.0.1`). At runtime, `:plaid` is configured in `config/config.exs` to execute over `Tesla.Adapter.Finch` (`FinanceSmith.PlaidFinch`, backed by patched `Mint 1.12+`), so `hackney` is never called in production or development traffic. Those four advisory IDs are scoped in the `mix audit` alias until `plaid_elixir` drops its `hackney ~> 1.18` constraint.
- **`cloak 1.1.4` (`EEF-CVE-2026-95105` in `mix hex.audit`):** Applies exclusively to unauthenticated `Cloak.Ciphers.AES.CTR`. `FinanceSmith.Vault` exclusively uses authenticated `Cloak.Ciphers.AES.GCM` (`AGENT_SECURITY.md`), which enforces AEAD authentication tags and is unaffected.

### `[ACTIVE]` Static security & code analysis (Sobelow & Credo)

Run `mix sobelow --config` (`sobelow` dev/test dependency, configured via `.sobelow-conf` and fingerprinted baseline `.sobelow-skips`) and `mix credo` (`credo` dev/test dependency, configured via `.credo.exs` including `UnsafeToAtom` and `IoInspect` checks) to catch new XSS, SQL injection, unsafe deserialization, atom-exhaustion, or secret-logging regressions before opening pull requests. Reviewed baseline exceptions in `.sobelow-skips` correspond to documented architecture choices (reverse-proxy TLS termination via `config/runtime.exs`, Backblaze B2's required `X-Bz-Content-Sha1` upload header, startup `LOG_DIR` creation, server-rendered TOTP QR SVGs, and not-yet-implemented browser `Content-Security-Policy` headers).

### `[ACTIVE]` OS security patching

Enable automated security updates on the deployment host where your distribution supports it.

---

## 7. Data retention & deletion

### `[ACTIVE]` Cascade deletes in PostgreSQL

Deleting a `PlaidItem` cascades to related `Account` and `Transaction` rows per foreign keys in the schema. Deleting a user cascades to their Plaid items (see migrations and Ash `references`).

### `[PLANNED]` B2 data lake purge

Deleting a `PlaidItem` does **not** yet automatically delete archived objects under `plaid_sync/...` in B2. Operators may need manual cleanup until an automated purge is implemented.

### `[ACTIVE]` Oban job pruning

Completed and discarded Oban jobs are pruned after seven days (`Oban.Plugins.Pruner`), limiting retention of job arguments that may reference object keys.

---

## Reporting security issues

If you discover a security vulnerability in this project, contact the maintainer privately (do not open a public issue with exploit details until coordinated disclosure is agreed).
