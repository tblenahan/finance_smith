# Infrastructure and codebase map

This document describes **how Finance Smith is deployed and wired**: local PostgreSQL, external services (Plaid, Backblaze B2), OTP supervision, Ash domains, the Phoenix web layer, and the Oban-backed data lake. Use it as a **structural reference** when navigating the repository or feeding context to tools (for example a custom Gemini Gem).

**Related docs**

- [README.md](../README.md) — prerequisites, `mix ash.setup`, optional hooks and Adminer.
- [SECURITY.md](../SECURITY.md) — household/operator security policy and practices.
- [AGENT_SECURITY.md](../AGENT_SECURITY.md) — rules for developers and AI agents (secrets, Cloak, logging, dependencies).
- [priv/repo/REPO_README.md](../priv/repo/REPO_README.md) — entity-relationship diagram, indexes, cascade rules.
- [service-state-report.md](service-state-report.md) — deeper maturity and design notes (may overlap with this file).

**Secrets:** Do not commit credentials. Policy for operators is in [SECURITY.md](../SECURITY.md); coding guardrails are in [AGENT_SECURITY.md](../AGENT_SECURITY.md). This file only lists **which** environment variables exist and **where** they are read.

---

## High-level architecture

```mermaid
flowchart TB
  subgraph web [Phoenix Web]
    Endpoint[Endpoint]
    LiveView[LiveViews and plugs]
    Endpoint --> LiveView
  end

  subgraph otp [OTP supervision]
    Repo[FinanceSmith.Repo]
    Vault[FinanceSmith.Vault]
    PubSub[Phoenix.PubSub]
    PlaidFinch[FinanceSmith.PlaidFinch]
    B2Auth[B2.AuthServer]
    Oban[Oban]
    subgraph workers [Oban workers]
      Sched[SyncScheduler Cron]
      Sync[SyncWorker]
      Proc[ProcessWorker]
    end
  end

  LiveView --> Repo
  Oban --> Sched
  Sched -->|enqueue| Sync
  Oban --> Sync
  Sync --> PlaidFinch
  PlaidFinch --> PlaidAPI[Plaid API via plaid_elixir]
  Sync --> B2[B2 upload optional]
  Sync --> Proc
  Proc --> B2
  Proc --> Repo
  Vault --> Repo
```

Supervision is defined in [`lib/finance_smith/application.ex`](../lib/finance_smith/application.ex).

---

## Repository layout

| Area | Path | Role |
|------|------|------|
| Domain and OTP app | [`lib/finance_smith/`](../lib/finance_smith/) | Ash domains (`Identity`, `Banking`), [`Vault`](../lib/finance_smith/vault.ex), data lake (`DataLake.*`), [`Repo`](../lib/finance_smith/repo.ex), [`Application`](../lib/finance_smith/application.ex) |
| Web | [`lib/finance_smith_web/`](../lib/finance_smith_web/) | Endpoint, router, LiveViews, plugs, controllers, layouts, Petal-oriented components |
| Configuration | [`config/`](../config/) | `config.exs` loads `.env` in dev/test; `runtime.exs` enforces prod secrets |
| Database | [`priv/repo/`](../priv/repo/) | Migrations, ERD README |
| Frontend assets | [`assets/`](../assets/) | JS/CSS pipeline (esbuild, Tailwind) |
| Tests | [`test/`](../test/) | Feature and integration tests |
| Compose | [`compose.yaml`](../compose.yaml) | PostgreSQL 17 (`db`); optional Adminer (`debug` profile), Cloudflare Tunnel (`tunnel` profile) |

---

## Runtime (OTP)

Processes started by [`FinanceSmith.Application`](../lib/finance_smith/application.ex):

| Child | Responsibility |
|-------|----------------|
| `FinanceSmith.Repo` | PostgreSQL via Ecto/AshPostgres |
| `FinanceSmith.Vault` | Cloak AES-GCM vault for encrypted Ash attributes |
| `Phoenix.PubSub` | Real-time and LiveView messaging |
| `FinanceSmith.PlaidFinch` | Supervised Finch (`Mint`) HTTP pool for Plaid Tesla requests |
| `FinanceSmith.DataLake.B2.AuthServer` | Holds B2 auth token in memory; refreshes on 401 |
| `Oban` | Background jobs (`:data_lake` queue, pruner plugin) |
| `FinanceSmithWeb.Endpoint` | HTTP server (Bandit), sessions, LiveView |

---

## Ash domains and resources

Domains are registered in [`config/config.exs`](../config/config.exs) as `ash_domains: [FinanceSmith.Identity, FinanceSmith.Banking]`.

| Domain | Module | Resources | Primary concern |
|--------|--------|-----------|-----------------|
| Identity | [`lib/finance_smith/identity.ex`](../lib/finance_smith/identity.ex) | `Household`, `User` | Registration, sign-in, MFA-related actions; code interface helpers on the domain |
| Banking | [`lib/finance_smith/banking.ex`](../lib/finance_smith/banking.ex) | `PlaidItem`, `Account`, `Transaction`, `MetaCategory`, `CategoryMapping`, `BudgetTarget` | Plaid-linked items, accounts, normalized transactions, household category taxonomy, and budget targets |

**Encryption (summary):** [`FinanceSmith.Vault`](../lib/finance_smith/vault.ex) backs **AshCloak** on sensitive fields (for example Plaid access tokens and MFA-related user fields). Key material comes from `CLOAK_KEY`. Operational constraints (when to load decrypted values, logging bans) are in [SECURITY.md](../SECURITY.md) and [AGENT_SECURITY.md](../AGENT_SECURITY.md).

---

## Web layer

Routing and pipelines live in [`lib/finance_smith_web/router.ex`](../lib/finance_smith_web/router.ex).

| Concern | Detail |
|---------|--------|
| Browser stack | Session, CSRF, flash, root layout, [`UserAuth`](../lib/finance_smith_web/user_auth.ex) |
| Public | `/` (home), `/users/log_in`, `/users/register`, session POST/DELETE — [`UserLoginLive`](../lib/finance_smith_web/live/user_login_live.ex), [`UserRegistrationLive`](../lib/finance_smith_web/live/user_registration_live.ex) |
| MFA pending | `/users/mfa/*` under `RequireMfaPending` and `LiveAuth :mfa_pending` — [`MfaVerifyLive`](../lib/finance_smith_web/live/mfa_verify_live.ex) |
| Authenticated + MFA verified | `/dashboard`, `/accounts`, `/connections/:plaid_item_id`, `/accounts/:account_id`, `/users/settings`, `/users/settings/mfa`, `/oauth/callback/plaid` — plugs `RequireAuthenticated`, `RequireMfaVerified`, `LiveAuth :default` — [`DashboardLive`](../lib/finance_smith_web/live/dashboard_live.ex), [`AccountsLive.Index`](../lib/finance_smith_web/live/accounts_live/index.ex), [`ConnectionLive`](../lib/finance_smith_web/live/connection_live.ex), [`AccountLive`](../lib/finance_smith_web/live/account_live.ex), [`UserSettingsLive`](../lib/finance_smith_web/live/user_settings_live.ex), [`MfaSetupLive`](../lib/finance_smith_web/live/mfa_setup_live.ex), [`OAuthCallbackLive`](../lib/finance_smith_web/live/oauth_callback_live.ex) |

There is **no** Plaid or B2 webhook HTTP route in the router today; sync is driven on demand (Oban) or by the user connecting an account via Plaid Link.

**Real-time updates:** `PlaidItem` and `Transaction` resources declare `Ash.Notifier.PubSub` publishers. `DashboardLive` subscribes to `"transaction:created"` (via `AshPhoenix.LiveView.keep_live`) and to `"plaid_item:sync_complete:{user_id}"` to refresh the transaction list and show a sync-complete toast without a page reload. `TransactionProcessor` flushes collected `Ash.Notifier.Notification` structs after the Repo transaction commits to avoid missed-notification warnings.

---

## Background processing and data lake

Configured in [`config/config.exs`](../config/config.exs): **Oban** uses `FinanceSmith.Repo`, queue **`data_lake`** (concurrency **5**), and **`Oban.Plugins.Pruner`** (completed/discarded jobs older than 7 days).

### SyncWorker

[`lib/finance_smith/data_lake/sync_worker.ex`](../lib/finance_smith/data_lake/sync_worker.ex)

- **Enqueue:** `FinanceSmith.DataLake.SyncWorker.enqueue(plaid_item_id)` — internal UUID of the `PlaidItem`. Jobs are **unique** per item for a short window to avoid duplicate runs.
- Calls Plaid **transactions sync** in a cursor-based loop; persists **`plaid_items.next_cursor`** on success.
- For each page: attempts archive via [`Uploader`](../lib/finance_smith/data_lake/uploader.ex); on **successful** B2 upload, enqueues **`ProcessWorker`** with the object key so DB writes run asynchronously.
- If B2 upload fails or B2 is not authenticated in dev, processes the **in-memory** payload so transactions still land.

### ProcessWorker and TransactionProcessor

[`lib/finance_smith/data_lake/process_worker.ex`](../lib/finance_smith/data_lake/process_worker.ex) downloads JSON (when given a B2 key) or uses supplied payload; [`TransactionProcessor`](../lib/finance_smith/data_lake/transaction_processor.ex) upserts or removes transactions using Plaid-stable identities.

**Replay / backfill** a specific archived object:

```elixir
FinanceSmith.DataLake.ProcessWorker.enqueue("plaid_sync/{household_uuid}/{user_uuid}/{plaid_item_id}/2026/03/{timestamp}.json")
```

### B2 object keys

[`lib/finance_smith/data_lake/key_builder.ex`](../lib/finance_smith/data_lake/key_builder.ex) builds:

`plaid_sync/{household_id}/{user_id}/{plaid_item_id}/{YYYY}/{MM}/{timestamp}.json`

- `household_id` — UUID of the household (via loaded `user.household`).
- `user_id` — UUID of the `Identity.User` that owns the PlaidItem (direct attribute; no extra load required).
- `plaid_item_id` — **Plaid’s** item id string, not the internal Ash UUID.

#### Legacy key layout migration

Objects archived before commit `caf4653` ("Include user_id in B2 plaid_sync object key path") use a 3-segment layout that omits the `user_id`:

```
plaid_sync/{household_id}/{plaid_item_id}/{YYYY}/{MM}/{timestamp}.json
```

`KeyBuilder.extract_plaid_item_id/1` does **not** parse this shape (returns `:error`), so `TransactionProcessor` will raise on any attempt to replay such an object. Before replaying legacy archives, re-key them to the current 4-segment format in B2 (copy-then-delete or a one-time migration script). No code path writes the old format.

---

## Local PostgreSQL (Docker Compose)

From the repo root:

```bash
docker compose up -d
```

[`compose.yaml`](../compose.yaml) runs **PostgreSQL 17** as service `db` with:

- **`network_mode: host`** — the database listens on the host’s Postgres port (default **5432**); there is no bridge port mapping. This avoids veth issues in some WSL2/VM setups.
- **Healthcheck** via `pg_isready`.
- **Volume** `postgres_data` for data.
- **Init script** mounted from [`docker/scripts/init-test-db.sh`](../docker/scripts/init-test-db.sh) to create the test database name from `POSTGRES_TEST_DB`.

**Optional Adminer** (database UI):

```bash
docker compose --profile debug up -d
```

Adminer uses **`network_mode: host`** (same as `db` and `cloudflared`) so it avoids bridge networking that fails on some hosts. It listens on **http://localhost:8080**. In the login form, set **Server** to **`127.0.0.1`** (or `localhost`), **port** `5432`, and your `POSTGRES_*` credentials.

**External or managed PostgreSQL:** set `POSTGRES_*` variables as in [README.md](../README.md); no code changes required for the app to use another host.

---

## Public ingress (Cloudflare Tunnel)

The `cloudflared` service in [`compose.yaml`](../compose.yaml) runs the Cloudflare Tunnel daemon. It is **not** started by default (it uses Compose **`profiles: ['tunnel']`**, same opt-in pattern as Adminer’s `debug` profile). Enable it when you have a tunnel token:

```bash
docker compose --profile tunnel up -d
```

Combine with other profiles as needed, e.g. `docker compose --profile debug --profile tunnel up -d`.

The daemon opens an outbound-only QUIC connection to Cloudflare's edge and forwards public HTTPS traffic to Phoenix at `http://localhost:4000` — no open inbound ports required.

| Concern | Detail |
|---------|--------|
| **Compose service** | `cloudflared` — `profiles: ['tunnel']`; `network_mode: host`; `tunnel run` with `TUNNEL_TOKEN: ${CLOUDFLARE_TUNNEL_TOKEN}` |
| **Routing rules** | Managed via Cloudflare Zero Trust dashboard (Tunnels section); not defined in this repo |
| **TLS / HSTS** | Terminated at Cloudflare's edge; enable HSTS in the zone's SSL/TLS settings |
| **Trusted proxy headers** | `RemoteIp` plug in `FinanceSmithWeb.Endpoint` restores the real client IP from `cf-connecting-ip` / `x-forwarded-for` |
| **Prod URL** | `PHX_HOST` → `url: [scheme: "https", host: host, port: 443]` in `config/runtime.exs` |
| **Forwarded protocol** | `force_ssl: [rewrite_on: [:x_forwarded_proto]]` in `config/runtime.exs` rewrites the conn scheme to `:https` |
| **Dev tunnels** | Set `PHX_HOST` in `.env` to match your dev tunnel hostname so `Endpoint.url()` generates correct redirect URIs (e.g. for Plaid OAuth) |
| **Env vars** | `CLOUDFLARE_TUNNEL_TOKEN` (prod, required); `PHX_HOST` (prod required, dev optional) |

See [SECURITY.md §5](../SECURITY.md#5-infrastructure--network-security) for the full security model.

---

## External integrations

### Plaid

- **Library:** `plaid_elixir` (configured as `:plaid` in Mix).
- **Dev/test:** [`config/config.exs`](../config/config.exs) — `root_uri` sandbox URL; `client_id` / `secret` from `PLAID_CLIENT_ID` / `SANDBOX_PLAID_SECRET`.
- **Production:** [`config/runtime.exs`](../config/runtime.exs) selects environment via `PLAID_ENV`:
  - **`PLAID_ENV` unset or `production`** (default) → `https://production.plaid.com/`; requires `PLAID_CLIENT_ID` + `PRODUCTION_PLAID_SECRET` (raises at startup if missing).
  - **`PLAID_ENV=sandbox`** → `https://sandbox.plaid.com/`; requires `PLAID_CLIENT_ID` + `SANDBOX_PLAID_SECRET` (raises at startup if missing). Useful for staging/pre-prod containers that run in production mode but target the Plaid Sandbox.

Wrapper module: [`lib/finance_smith/banking/plaid.ex`](../lib/finance_smith/banking/plaid.ex).

### Backblaze B2 (provisioning)

The app archives **raw Plaid sync JSON** to a private B2 bucket (server-side encryption at the bucket level). No AWS services are required for the core pipeline.

#### Create the bucket

1. Log in to the [Backblaze B2 Console](https://secure.backblaze.com/b2_buckets.htm).
2. Create a new **private** bucket.
3. Leave **Default Encryption** enabled.
4. Under **Lifecycle Settings**, set files to **Keep all versions** if you want an immutable-style archive (within your tier limits).

#### Create a scoped application key

1. **App Keys** → **Add a New Application Key**.
2. **Allow access to Bucket(s):** only the archive bucket.
3. **Type of Access:** **Read and Write** (minimum for upload + `ProcessWorker` download).
4. Copy into `.env`:

```
B2_KEY_ID=<keyID>
B2_APP_KEY=<applicationKey>
B2_KEY_NAME=<keyName>
B2_BUCKET_NAME=<bucketName>
```

`B2_KEY_NAME` is informational for operators; the app reads `B2_KEY_ID`, `B2_APP_KEY`, and `B2_BUCKET_NAME` from the environment (see [`config/dev.exs`](../config/dev.exs) and prod [`runtime.exs`](../config/runtime.exs)).

#### File permissions on the deployment host

```bash
chmod 600 /path/to/.env
```

Restrict reads to the OS user running the release.

#### Development without B2

In dev, empty B2 settings default to `""` in [`config/dev.exs`](../config/dev.exs). **`B2.AuthServer`** will not authenticate; **sync still processes transactions** from memory. Production **`runtime.exs`** requires B2 variables.

---

## Environment variables (summary)

Align with [`.env.example`](../.env.example). Production-only requirements are enforced in [`config/runtime.exs`](../config/runtime.exs).

| Variable | Used for |
|----------|-----------|
| `COMPOSE_PROJECT_NAME` | Docker Compose project name |
| `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_HOST`, `POSTGRES_PORT` | DB connection (dev/test via `dev.exs` / `test.exs`) |
| `POSTGRES_DB`, `POSTGRES_TEST_DB` | Dev and test database names |
| `POSTGRES_POOL_SIZE` | Pool size in dev |
| `DATABASE_URL`, `POOL_SIZE` | **Production** repo URL and pool ([`runtime.exs`](../config/runtime.exs)) |
| `CLOAK_KEY`, `CLOAK_KEY_TEST` | Vault / AshCloak (dev and test respectively where configured) |
| `SECRET_KEY_BASE`, `SECRET_KEY_BASE_TEST` | Phoenix session signing (dev/test); **`SECRET_KEY_BASE`** required in prod |
| `PORT` | HTTP port in prod (default 4000) |
| `PLAID_CLIENT_ID`, `SANDBOX_PLAID_SECRET` | Plaid API (dev/test sandbox; also prod when `PLAID_ENV=sandbox`) |
| `PLAID_CLIENT_ID`, `PRODUCTION_PLAID_SECRET` | Plaid API (production when `PLAID_ENV` is unset or `production`) |
| `PLAID_ENV` | Plaid environment selector (`sandbox` or `production`; default `production`). Set to `sandbox` for staging prod-mode containers. |
| `B2_KEY_ID`, `B2_APP_KEY`, `B2_BUCKET_NAME` | B2 API (required in prod `runtime.exs`) |
| `B2_KEY_NAME` | Optional operator label (not required by app config) |

---

## Intentional gaps (do not assume these exist)

The codebase evolves; the following are **not** fully implemented as of this map — check git for changes before relying on them:

- **SimpleFIN** — mentioned in product docs as a future provider; no client module, dependency, or ingestion path in `lib/`.
- **Plaid webhooks** — no verified inbound webhook endpoint in the router; sync is **on-demand** (Oban) or user-initiated via Plaid Link. `Sandbox.fire_webhook/1` test helpers exist but are outbound/test-only.
- **Time-grain aggregation** — the dashboard ledger has keyset pagination (default 25 per page), date-range filters, category filters, merchant search, and column sorting, but no weekly/monthly bucketing tables or per-account-type grouping views.
- **Custom user categories** — the ledger uses Plaid `personal_finance_category` labels only; user-defined categories are not implemented.
- **B2 purge on `PlaidItem` delete** — database cascades exist; **object-store** cleanup under `plaid_sync/...` is not automated.
- **`analytics` schema** — created by the initial schema migration; no tables or resources use it yet.

If you implement any of the above, update this document and [SECURITY.md](../SECURITY.md) / [AGENT_SECURITY.md](../AGENT_SECURITY.md) when security posture changes.
