# devops-teamManagement

An internal tool for a yacht brokerage. It tracks each team member's quarterly KPI targets against what they actually achieved. It also scores incoming leads, assigns each one to a broker automatically, and ranks brokers by how their leads turn out.

**Live URL:** https://jelaawarieu2023ui.z1.web.core.windows.net (the static website of the storage account `jelaawarieu2023ui`)

Assignment 1 built it as one Flask + SQLite app. Assignment 2 splits it into two services with their own databases, runs it with Docker Compose, and deploys it to my Azure for Students subscription (Container Apps, Azure SQL serverless, and a Storage static website for the UI) with GitHub Actions. The design decisions are in [ADR.md](ADR.md), and AI use is logged in [AI_USAGE.md](AI_USAGE.md).

## Architecture

| Part | Folder | Owns |
| --- | --- | --- |
| KPI service | `services/kpi` | roles, members, KPI definitions, quarterly targets, the dashboard |
| Routing service | `services/routing` | leads, outcomes, broker scoring, assignment, the leaderboard |
| Front end | `ui` | static HTML/CSS/JS, no build step |
| Azure setup | `infra/setup.sh` | the one-time Azure CLI setup (see "Initial Azure setup") |

```mermaid
flowchart LR
  B[Browser] -->|HTTPS| UI[Storage static website<br/>jelaawarieu2023ui]
  B -->|HTTPS + CORS| K[Container App<br/>jelaawar-ieu2023-kpi]
  B -->|HTTPS + CORS| R[Container App<br/>jelaawar-ieu2023-routing]
  K -->|GET /activity, 2 s timeout| R
  R -->|GET /brokers/active, 2 s timeout| K
  K --> KD[(jelaawar-ieu2023-kpi-db<br/>Azure SQL serverless)]
  R --> RD[(jelaawar-ieu2023-routing-db<br/>Azure SQL serverless)]
```

Each service is a Flask JSON API (Python 3.12, gunicorn, raw SQL with pymssql) in its own container, with its own SQL Server database and its own database user, which cannot open the other database. The browser loads the static UI, then calls both services directly. Their URLs are in `ui/config.js`, which the pipeline generates for Azure. Each service accepts browser calls only from the UI's origin (`CORS_ORIGINS`), and handles CORS in its own code, preflights included.

The services call each other over HTTP with a timeout, and each keeps working when the other is down:

- **Dashboard** (KPI → routing `/activity`): if routing is down, targets are shown without actuals, with a notice.
- **New lead** (routing → KPI `/brokers/active`): if KPI is down, the lead is saved unassigned, with a notice.
- **Leaderboard** (routing → KPI): if KPI is down, it ranks every member who has leads, with a notice.

Every endpoint is described in `services/kpi/openapi.yaml` and `services/routing/openapi.yaml`. The whole system, including every environment variable, is described in `system.yaml`.

## Run it locally

Requires Docker Desktop. On Apple Silicon, enable "Use Rosetta for x86_64/amd64 emulation" in Docker Desktop's settings, because SQL Server only ships for amd64.

```
docker compose up --build
```

Then open http://localhost:8080. The first start does four things:

1. pulls SQL Server;
2. creates the `kpi` and `routing` databases and their logins (`db/init.sql`, run by the one-off `db-init` service). Each login gets `db_ddladmin`, `db_datareader` and `db_datawriter` in its own database only, the same roles as on Azure;
3. runs each service's migrations;
4. loads demo data: 4 roles, 6 members, targets for the current quarter, and 30 leads.

| URL | What |
| --- | --- |
| http://localhost:8080 | the UI (stock nginx serving `ui/`) |
| http://localhost:8001/health | the KPI service |
| http://localhost:8002/health | the routing service |

The passwords in `docker-compose.yml` are local-only defaults. Override them with a `.env` file (git-ignored).

- **Try the failure modes:** `docker compose stop kpi` or `docker compose stop routing`, use the app, then `docker compose start kpi` (or `routing`). The UI first shows "The KPI service is starting up, retrying…" and keeps trying for about 90 seconds, as it would on Azure during a cold start; after that it shows an error, and the other service's pages keep working with their notices.
- **Start again with an empty database:** `docker compose down -v`.

### Service configuration

Both services read these environment variables (with defaults, also in `system.yaml`):

| Variable | Default | What it does |
| --- | --- | --- |
| `DATABASE_URL` | none (secret) | The service's own database, `mssql://user:password@host:1433/database`. Required. Connections are always encrypted. |
| `PORT` | `8000` | Port gunicorn listens on. |
| `SEED_DEMO` | empty | `1` loads demo data on start, only if the database is still empty. |
| `CORS_ORIGINS` | empty | Origins allowed to call the API from a browser: the UI's origin. |
| `GIT_SHA` | `dev` | Reported by `/health` as the running version. |
| `DB_CONNECT_RETRIES` | `8` | Connection attempts with backoff while a paused Azure SQL database resumes (errors 40613, 20002, 20003). Any other error, such as a wrong password, fails at once. `10` on Azure. |
| `ROUTING_URL`, `ROUTING_TIMEOUT_S` | `http://routing:8000`, `2` | KPI service only: where routing is, and how long to wait for it. |
| `KPI_URL`, `KPI_TIMEOUT_S` | `http://kpi:8000`, `2` | Routing service only: where KPI is, and how long to wait for it. |

### Database migrations

Each service runs its own numbered SQL files from `migrations/` on start (`migrate.py`). Applied files are recorded in a `schema_migrations` table, so a second start applies nothing. Each file runs in one transaction, so a failed migration leaves nothing half-applied. Every schema change after `001` is a new numbered file, and an applied file is never edited. Routing's `002_add_contact_name.sql` changes the `leads` table, which already holds data; it was applied on Azure on 2026-11-29 (see "Migration 002 on Azure").

## Run one service alone

`docker compose up --build kpi` starts only SQL Server, the database setup and the KPI service, at http://localhost:8001. For routing, use `docker compose up --build routing` (port 8002). It also starts kpi, but only so the demo seed can find brokers. Without the other service, the cross-service features degrade as described above.

Or run the service without Docker (Python 3.12), using the database from compose:

```
docker compose up -d sqlserver db-init
cd services/kpi
python -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt
DATABASE_URL=mssql://kpi_svc:Local_Kpi_Passw0rd@localhost:1433/kpi ROUTING_URL=http://localhost:8002 SEED_DEMO=1 python app.py
```

## Run the tests

Each service has its own tests in `services/<name>/tests/`:

| File | What it covers |
| --- | --- |
| `test_service.py` | the business logic, against a real SQL Server database (ported from Assignment 1) |
| `test_migrate.py` | the migration runner: runs once, a second run applies nothing, a failed migration is rolled back, a later migration keeps existing rows |
| `test_api.py` | every HTTP route through Flask's test client, including `/health`, the request log line, CORS and its preflight, and both failure paths of the seam with the other service stubbed by `responses` |
| `test_db.py` | the connection: encrypted, retried with backoff on the errors a resuming database gives, and not retried on any other error |
| `test_routing_client.py` / `test_kpi_client.py` | the outbound call: success, timeout, connection error, error status |

The database tests need a SQL Server login that may create databases. They create a fresh database with a random name, run the real migrations into it, and drop it at the end. Without `DATABASE_URL` they are skipped and only the pure unit tests run.

```
docker run -d --name sqltest -e ACCEPT_EULA=Y -e MSSQL_SA_PASSWORD='Test_Sa_Passw0rd' -p 11433:1433 \
  mcr.microsoft.com/mssql/server:2022-latest

cd services/kpi            # or services/routing
pip install -r requirements.txt -r requirements-dev.txt
DATABASE_URL='mssql://sa:Test_Sa_Passw0rd@localhost:11433/master' pytest --cov --cov-report=term-missing
ruff check . && ruff format --check .
```

`--cov` measures `service.py` and `migrate.py`, the core logic (`[tool.coverage.run]` in `pyproject.toml`). CI fails under 70%. Current result: **kpi 100% (104 tests), routing 100% (114 tests)**.

### Cross-service integration test

`tests/integration/test_seam.py` runs against the real compose stack. Nothing is stubbed: KPI's dashboard really calls routing, and routing's new-lead flow really calls KPI.

```
docker compose up -d --build
pip install -r tests/integration/requirements.txt
export KPI_URL=http://localhost:8001 ROUTING_URL=http://localhost:8002
pytest tests/integration

docker compose stop routing && SEAM_ROUTING_STOPPED=1 pytest tests/integration && docker compose start routing
docker compose stop kpi && SEAM_KPI_STOPPED=1 pytest tests/integration && docker compose start kpi
```

## Initial Azure setup (one time)

Everything in Azure is created once, by hand, with the Azure CLI commands in [`infra/setup.sh`](infra/setup.sh), following the course's deployment guide. After that, only the CD pipeline changes anything. The script runs in Bash with `az`, `gh` and `sqlcmd` (Azure Cloud Shell has all three; I ran it from my own terminal), one numbered section at a time:

```
bash infra/setup.sh 1     # then 2, 3, 4, 5, 6, 7 and 9, reading each output before the next
```

Every section is safe to run again, and ends by printing what it created. Passwords are typed in hidden (`read -s`) and never written to a file. To type each one only once, set them in the shell session first: `read -rs KPI_DB_PASSWORD; export KPI_DB_PASSWORD` (and the same for `ROUTING_DB_PASSWORD` and `SQL_ADMIN_PASSWORD`).

| Section | What it does |
| --- | --- |
| **1. Subscription and region** | Selects the Azure for Students subscription (by id), and lists the five regions its policy "Allowed resource deployment regions" allows: on mine belgiumcentral, switzerlandnorth, italynorth, polandcentral and denmarkeast. `LOCATION` is `switzerlandnorth` (denmarkeast has no Container Apps). `SQL_LOCATION` is `denmarkeast`, because switzerlandnorth, italynorth and polandcentral refused to create a new SQL server for this subscription. |
| **2. Providers and resource group** | Registers `Microsoft.App`, `Microsoft.OperationalInsights`, `Microsoft.Sql`, `Microsoft.Storage` and `Microsoft.ManagedIdentity`, waits until all are `Registered`, and creates `rg-jelaawar-ieu2023`. |
| **3. The UI** | Creates the storage account `jelaawarieu2023ui` (StorageV2, Standard_LRS) and turns on its static website with `index.html`. Prints the web endpoint: the system's public URL and the only origin the services accept. |
| **4. SQL** | Creates the server `jelaawar-ieu2023-sqldb` (in denmarkeast) and two databases, `jelaawar-ieu2023-kpi-db` and `jelaawar-ieu2023-routing-db`: General Purpose, serverless, Gen5 (`GP_S_Gen5_1`), 0.5-1 vCore, locally redundant backups, auto-pause after 60 minutes and 2 GB maximum (`--auto-pause-delay 60 --max-size 2GB`). They are not on the free offer: belgiumcentral and denmarkeast answered "Provisioning of free limit database is not supported", so the databases are paid from the Azure for Students credit. 60 minutes is the shortest auto-pause Azure accepts for this SKU here (15, 20, 30 and 45 were refused). The server is `-sqldb`, not `-sql`, because failed attempts in the refusing regions left the name `jelaawar-ieu2023-sql` unavailable. Allows Azure services through the firewall. Then it opens the firewall to the machine running the script, creates one contained user per database with `sqlcmd` (`kpi_svc` and `routing_svc`, each with `db_ddladmin`, `db_datareader` and `db_datawriter`), and deletes that firewall rule again. |
| **5. Container Apps** | Creates the environment `jelaawar-ieu2023-env` (Azure adds its Log Analytics workspace, which keeps the container logs), then `jelaawar-ieu2023-kpi` and `jelaawar-ieu2023-routing`, on the placeholder image `mcr.microsoft.com/k8se/quickstart:latest`: external ingress on port 8000, 0 to 1 replicas, 0.25 vCPU and 0.5 GiB. `DATABASE_URL` is a Container App secret (`--secrets`, then `secretref:`). The other service's HTTPS URL, the 2-second timeout, `CORS_ORIGINS` (the web endpoint), `SEED_DEMO=1` and `DB_CONNECT_RETRIES=10` are plain variables. Ingress CORS stays off: it rejects the browser's preflight for JSON requests. |
| **6. Pipeline identity** | Creates the managed identity `jelaawar-ieu2023-github` with Contributor on the resource group only, and two federated credentials for `main` (issuer `https://token.actions.githubusercontent.com`, audience `api://AzureADTokenExchange`): `repo:Jadelaawar42027/devops-teamManagement:ref:refs/heads/main`, and the same subject with numeric owner and repository ids, which GitHub may send instead. |
| **7. GitHub** | Sets the secrets and variables below with `gh secret set` and `gh variable set`. |
| **9. Professors** | Gives `amartini@faculty.ie.edu` and `bserra@faculty.ie.edu` the Reader role on the resource group. |

Nothing else goes in the resource group: the storage account, the identity, the environment with its Log Analytics workspace, the two Container Apps, the SQL server and its two databases.

## Deployment

Changes reach `main` only through pull requests, and every merge to `main` is deployed with no manual step.

- **CI** (`.github/workflows/ci.yml`) runs on every push to a branch, on every pull request, and as the first job of CD. It never touches Azure:
  - per service: ruff, pytest against a SQL Server 2022 service container with coverage (fails under 70% of the core logic), and `docker build` with provenance off;
  - the integration test above, on the compose stack, with each service stopped in turn, plus a check that a restart applies no migrations;
  - `openapi-spec-validator` on both OpenAPI documents, `check-jsonschema` of `system.yaml` against the official `system.schema.json`, actionlint on the workflows and shellcheck on `infra/setup.sh`.
- **CD** (`.github/workflows/cd.yml`) runs on every push to `main`. Its `ci` job calls `ci.yml` (`workflow_call`), and its `deploy` job runs only if that passed:
  1. builds both images and pushes them to GHCR as `ghcr.io/jadelaawar42027/kpi:<sha>` and `.../routing:<sha>` (`provenance: false`);
  2. signs in to Azure with `azure/login` through **OIDC**: GitHub gives the job a short-lived token for `repo:Jadelaawar42027/devops-teamManagement:ref:refs/heads/main`, which the managed identity's federated credential accepts. The repository holds only the client, tenant and subscription ids, never a password, and only `main` can deploy;
  3. sets each app's `database-url` secret from the database password secrets (no connection to the database is made);
  4. points both Container Apps at the new images with `GIT_SHA=<sha>`, as a new revision;
  5. writes `ui/config.js` with the two apps' HTTPS URLs and uploads `ui/` to the storage account's `$web` container, with the account key fetched at run time and masked in the log;
  6. polls both `/health` endpoints for up to 5 minutes with backoff, and fails unless both answer 200 with `version` equal to the SHA. It then prints the public URL.

**GHCR packages must be public.** New GHCR packages are private, so Azure cannot pull them ("Authentication failed when pulling container image"). After the first run has pushed them: github.com → my profile → Packages → `kpi` → Package settings → Change visibility → Public, the same for `routing`, then "Re-run failed jobs". The images hold no secrets. If the error stays with public packages, the image was built without `provenance: false`.

**The environment rejects revision suffixes.** The Container Apps environment is an express environment, so `az containerapp update` must not pass `--revision-suffix` (CD run [46275257860](https://github.com/Jadelaawar42027/devops-teamManagement/actions/runs/46275257860) failed with `ExpressRevisionSuffixNotSupported`; fixed in PR #11). Azure still makes a new revision when the image or `GIT_SHA` changes.

**Cold starts.** Both apps scale to zero, and the databases pause after 60 idle minutes (the shortest Azure allows for them). The first request after a quiet period starts a container, which may find its database paused: resuming takes about a minute, and meanwhile Azure answers `503 "App port is not ready"`. The services connect with retries and backoff, the UI shows "… is starting up, retrying…" and retries for about 90 seconds before it shows an error, and the CD health check waits up to 5 minutes. Migrations run at startup, and with at most one replica they never run twice at once.

### GitHub secrets and variables

Set by `infra/setup.sh` section 7. No password is ever written in a file in the repository.

| Secret | Value | Used for |
| --- | --- | --- |
| `AZURE_CLIENT_ID` | client id of the managed identity `jelaawar-ieu2023-github` | `azure/login` (OIDC) |
| `AZURE_TENANT_ID` | tenant id of the subscription (`az account show`) | `azure/login` |
| `AZURE_SUBSCRIPTION_ID` | id of the Azure for Students subscription | `azure/login` |
| `KPI_DB_PASSWORD` | password of `kpi_svc`, chosen in section 4 | the kpi app's `DATABASE_URL` secret |
| `ROUTING_DB_PASSWORD` | password of `routing_svc`, chosen in section 4 | the routing app's `DATABASE_URL` secret |

| Variable | Value |
| --- | --- |
| `PREFIX` | `jelaawar-ieu2023` |
| `RESOURCE_GROUP` | `rg-jelaawar-ieu2023` |
| `UI_STORAGE` | `jelaawarieu2023ui` |

`GITHUB_TOKEN` is provided by GitHub and pushes the images. The SQL admin password is not in GitHub at all: only section 4 uses it.

### Reading the logs

Each service logs one line per request (method, path, status, duration) and one line per migration to stdout.

- Live: `az containerapp logs show --name jelaawar-ieu2023-routing --resource-group rg-jelaawar-ieu2023 --type console --follow` (and `--type system` for start-up, image pulls and probes).
- Stored: the environment's Log Analytics workspace (portal → `jelaawar-ieu2023-env` → Logs):

  ```
  ContainerAppConsoleLogs_CL
  | where ContainerAppName_s == "jelaawar-ieu2023-routing"
  | project TimeGenerated, RevisionName_s, Log_s
  | order by TimeGenerated desc
  ```

## Migration 002 on Azure

Migration `002_add_contact_name.sql` adds `leads.contact_name`, fills existing rows with `Lead #<id>` and then makes the column required. It was held back until the first deploy had put the demo leads into the Azure routing database, and applied on 2026-11-29 through PR #12. The evidence is in [`docs/evidence/`](docs/evidence/):

| File | What it shows |
| --- | --- |
| `002-before.txt` | 18:05 UTC: `schema_migrations` holds only `001_init.sql` (applied 18:02:12), 30 leads, the first 10 rows |
| `002-migration-log.txt` | Log Analytics: `applied migration 002_add_contact_name.sql` once, at 18:13:15 UTC, on revision `jelaawar-ieu2023-routing--latest` |
| `002-after.txt` | 18:14 UTC: both migrations recorded, still 30 leads, the same rows, each with `contact_name = Lead #<id>` |
| `migration-log-both-services.txt` | every migration line of both apps, including `migrations up to date (2 applied)` on the next restarts |
| `health-*.txt`, `partial-*.txt`, `cd-runs.txt`, `azure-resources.txt` | `/health` after each deploy, the partial-failure responses, the CD run links, and the resources in the resource group |

To repeat the checks: run the queries below in the portal's Query editor for `jelaawar-ieu2023-routing-db` (it offers to add your IP to the firewall; remove the rule afterwards), and the Log Analytics query in "Reading the logs" with `| where Log_s has "migration"`.

```sql
SELECT version, applied_at FROM schema_migrations ORDER BY version;
SELECT COUNT(*) AS leads FROM leads;
SELECT TOP 10 id, contact_name, source, score FROM leads ORDER BY id;
```

## Leaked secrets

None so far. If a secret is ever pushed: rotate it within 24 hours (a database password: `ALTER USER` in the database, then the GitHub secret, then a deploy), remove it from the code, and record here what leaked, when, and what was done. The pipeline has no long-lived Azure secret to leak: it signs in through OIDC.

## Branching workflow

Work is done on feature branches. Each branch is merged into `main` through a pull request, so CI runs before CD.
