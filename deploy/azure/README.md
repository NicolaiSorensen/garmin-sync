# garmin-sync on Azure

Everything in its own resource group (`garmin`, Sweden Central), deployed by one script
(PowerShell 7, Azure CLI, git):

```powershell
az login
.\deploy\azure\setup.ps1
```

The script is idempotent: the first run creates everything, a later run updates it. The
images are built from this checkout in the group's own registry (`az acr build`); nothing
is pulled from `ghcr.io`.

| Resource | Name | What it is |
| --- | --- | --- |
| Container Apps environment | `garmin-env` | Consumption only, no VNet |
| Container app | `garmin-ingest` | no ingress, exactly one replica, always on |
| Container app | `garmin-mcp` | public HTTPS, bearer token required, scales to zero |
| Container Apps job | `garmin-provision` | manual; creates the database and its roles |
| PostgreSQL flexible server | `garmin-pg-<suffix>` | Burstable B1ms, 32 GB, PostgreSQL 18, database `garmin` |
| | | (its suffix differs from the others: it is derived from its region too) |
| Container registry | `garminacr<suffix>` | Basic; `garmin-sync` and `garmin-azure` images |
| Key Vault | `garmin-kv-<suffix>` | RBAC mode; every secret below |
| Managed identities | `garmin-id-ingest`, `-mcp`, `-provision` | one per workload, each reads only its own secrets |
| Log Analytics | `garmin-logs` | 30 days, capped at 0.15 GB a day |

## Database

`provision.sql` is the Azure counterpart of `deploy/provision-garmin-db.sql`: database
`garmin` owned by `garmin_ingest` (read-write), `garmin_mcp` read-only. The provision job
runs it as the server admin on every deploy. The schema is not applied there:
`garmin-ingest` applies `db-migrations/pg` itself at boot, as everywhere else.

`0002_place_on_tablespaces.sql` needs no Azure variant. It moves tables only when both the
`archive_data` and `nvme_indexes` tablespaces exist; a managed server has neither, so it
records itself as applied and leaves everything on the default tablespace.

Sweden Central may refuse a B1ms server for lack of capacity (`RegionalAllocationFailed`).
`setup.ps1 -PostgresLocation northeurope` then puts the database server, and only it, in
another region; later runs find it there by themselves.

The server has a public endpoint with TLS required and the "Allow Azure services" firewall
rule, because a Consumption environment has no fixed outbound address. The apps connect
with `sslmode=verify-full`.

## Secrets

All in Key Vault, read by the apps through their managed identity. None is in this
repository, in a template parameter or in the script's output.

| Secret | Written by | Read by |
| --- | --- | --- |
| `pg-admin-password`, `db-ingest-password`, `db-mcp-password` | `setup.ps1`, once, random | provision job |
| `garmin-dsn` | the deployment, from the password | `garmin-ingest` |
| `garmin-mcp-dsn` | the deployment, from the password | `garmin-mcp` |
| `mcp-token` | `setup.ps1`, once, random | `garmin-mcp` (the `auth` container) |
| `garmin-session-seed` | you, once (below) | `garmin-ingest`, for one start |

## Reaching the MCP server

`garmin-mcp` has no authentication and a raw `sql` tool, so it is never exposed directly.
The container app runs two containers: `mcp` listens on loopback only, and `auth` (Caddy,
`Caddyfile`) is where the ingress points. `auth` forwards a request only when it carries
the token; anything else gets a 401.

```
URL     https://garmin-mcp.<environment domain>/mcp      (setup.ps1 prints it)
Header  Authorization: Bearer <token>
Token   az keyvault secret show --vault-name garmin-kv-<suffix> --name mcp-token --query value -o tsv
```

`GARMIN_MCP_ALLOWED_HOSTS` is set to that one host name. For an MCP client configured
with JSON:

```json
{ "type": "http", "url": "https://garmin-mcp.<environment domain>/mcp",
  "headers": { "Authorization": "Bearer <token>" } }
```

The trade-off: one long-lived shared secret, held by the bot, is all that stands between
the internet and the archive. It is 256 random bits over TLS, so guessing it is not the
risk; leaking it is. To narrow that, pass `-McpAllowedIps <your address>` and the ingress
also refuses every other address (pass it on every run; a home address that changes locks
the bot out until the next run). To replace the token: delete and purge the secret
`mcp-token`, run `setup.ps1`, then
`az containerapp revision restart` the active `garmin-mcp` revision.

The first request after an idle period waits a few seconds for the replica to start.

## Seeding the session

The ingester authenticates with an OAuth2 refresh token: it posts
`grant_type=refresh_token`, `client_id` and `refresh_token` to
`https://diauth.garmin.com/di-oauth2-service/oauth/token`, then calls
`connectapi.garmin.com` with the returned access token as `Authorization: Bearer`
(`crates/garmin/src/api.rs`). The seed is therefore this JSON (`crates/garmin/src/session.rs`):

```json
{ "refresh_token": "<the rolling refresh token>", "client_id": "GARMIN_CONNECT_MOBILE_ANDROID_DI_2025Q2" }
```

`refresh_token` and `client_id` are required. `access_token`, `access_expires_at`,
`oauth1_token`, `oauth1_secret` and `garmin_user_id` are optional; the ingester fills in
the access token and the user id on its first pass.

Until it is seeded, `garmin-ingest` logs `no session: seed one, then I will pick it up`.

### 1. Capture the session, on your own PC

`capture_session.py` signs in the way the Android app does, through the
[`garminconnect`](https://pypi.org/project/garminconnect/) library, whose token file holds
exactly these two values (`di_refresh_token`, `di_client_id`). It asks for your email,
password and MFA code in the terminal; the password is not stored.

```powershell
py -m venv $env:TEMP\garmin-seed
& $env:TEMP\garmin-seed\Scripts\pip install garminconnect==0.3.21
& $env:TEMP\garmin-seed\Scripts\python deploy\azure\capture_session.py
```

It writes `session.json` in the current directory and deletes the library's own token
copy. Do not sign in with the library again afterwards: the refresh token rolls on every
use, and whichever copy is used second is dead.

### 2. Put it in Key Vault

```powershell
$kv = az keyvault list -g garmin --query '[0].name' -o tsv
az keyvault secret set --vault-name $kv --name garmin-session-seed --file session.json --encoding utf-8 -o none
Remove-Item session.json
```

### 3. One start with the seed mounted

```powershell
.\deploy\azure\setup.ps1 -Seed
az containerapp logs show -n garmin-ingest -g garmin --tail 50
```

`-Seed` mounts the secret as `/seed/session.json` and sets `GARMIN_SESSION_FROM`. The
ingester copies it into `ingest_session` and the database wins from then on (the secret
volume is readable by the image's user 65532; checked with a dummy value). Success is a
`pass complete` line. A file that is missing, unreadable or not this JSON is skipped
without a message of its own, so `no session` here means the seed was not accepted;
`session rejected` means Garmin refused the token.

### 4. Take it away again

```powershell
.\deploy\azure\setup.ps1
az keyvault secret delete --vault-name $kv --name garmin-session-seed -o none
az keyvault secret purge  --vault-name $kv --name garmin-session-seed
```

The run without `-Seed` removes the environment variable, the mount and the secret
reference. The Key Vault copy is stale after the first refresh anyway.

To replace a dead refresh token, delete the `ingest_session` row and seed again.

## Cost

About 30 to 45 USD a month at Sweden Central list prices:

| | USD / month |
| --- | --- |
| PostgreSQL B1ms + 32 GB storage | about 18.50 |
| Container registry, Basic | 5.00 |
| `garmin-ingest`, 0.25 vCPU + 0.5 GiB always on | 6 to 20 |
| `garmin-mcp`, scales to zero | under 1 |
| Key Vault, Log Analytics | under 1 |

The ingester's range is the gap between the idle and the active per-second rate; which one
a mostly-sleeping replica is billed at, and how much of the subscription's monthly free
grant is left for it, shows on the first invoice.

## Teardown

```powershell
az group delete -n garmin
az keyvault purge --name garmin-kv-<suffix>
```
