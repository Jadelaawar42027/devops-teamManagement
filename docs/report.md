# Split, ship and operate: the brokerage KPI and lead-routing tool

**Student:** Jad El Aawar (jelaawar.ieu2023) · **Course:** Software Development & DevOps, Assignment 2
**Repository:** https://github.com/Jadelaawar42027/devops-teamManagement · **Graded commit:** `submission` tag, SHA [EVIDENCE: full SHA of the tagged commit]
**Live URL:** [EVIDENCE: the web endpoint of `jelaawarieu2023ui`, https://jelaawarieu2023ui.z<N>.web.core.windows.net, checked after the final deploy]

> Draft. Every `[EVIDENCE: ...]` marks a screenshot, link or log I still have to take. Replace each one and delete this note before exporting to PDF (4-5 pages).

## 1. What changed

Assignment 1 was one Flask app with two packages, `kpi` and `routing`, sharing one SQLite file and rendering Jinja pages. Assignment 2 splits it along the seam I drew in ADR-2 into two services, each with its own container, its own SQL Server database and its own database user. A static front end replaces the templates. Everything runs locally with `docker compose up --build`. On Azure it runs in my Azure for Students subscription on pay-per-use resources created once with the Azure CLI (`infra/setup.sh`, following the deployment guide): two Container Apps that scale to zero, two serverless SQL databases that pause when idle, and a Storage static website for the UI (ADR-8). Every push is tested, and every merge to `main` is deployed with no manual step.

## 2. Architecture before and after

**Before: one process, one database file.** The only links between the domains were two in-process calls, which the split turned into HTTP.

```mermaid
flowchart LR
  U[Browser] -->|HTML forms| M
  subgraph M["Flask app (one process)"]
    KS[kpi/service.py] -- "activity_counts()" --> RS[routing/service.py]
    RS -- "active_broker_ids()" --> KS
  end
  M --> DB[(app.db, SQLite: roles, members, kpi_definitions,<br/>kpi_targets, leads, lead_outcomes)]
```

**After: two services, two databases, HTTP across the seam.** The browser loads the static UI, then calls each service directly (locally on ports 8001 and 8002; on Azure each Container App's HTTPS URL). Each service accepts the UI's origin only, with CORS handled in its own code.

```mermaid
flowchart LR
  U[Browser] -->|loads| UI[ui/: static HTML/CSS/JS<br/>nginx locally, static website on Azure]
  U -->|"HTTPS + CORS"| K[KPI service]
  U -->|"HTTPS + CORS"| R[Routing service]
  K -- "GET /activity, timeout 2 s" --> R
  R -- "GET /brokers/active, timeout 2 s" --> K
  K --> KD[(kpi database<br/>user kpi_svc)]
  R --> RD[(routing database<br/>user routing_svc)]
```

The seam held (ADR-6). Exactly two endpoints cross it, both called server side:

- **Dashboard** (KPI `GET /dashboard`): KPI reads targets from its own database, then makes one bulk call to routing's `/activity` for the actuals. If routing does not answer within 2 s, the dashboard still answers 200, with every target, `actual` and `percent` null, and a notice.
- **New lead** (routing `POST /leads`): routing saves the lead, then asks KPI's `/brokers/active` who can take it. If KPI is down, the lead stays saved without a broker and the response says so.

The per-member `activity_counts()` became one bulk endpoint, so a down routing service costs the dashboard one 2-second timeout instead of one per member. The cross-domain foreign key that never existed (ADR-3) is enforced in code: routing only assigns ids it just got from KPI, and KPI never deletes members (ADR-7).

## 3. Deployment

```mermaid
flowchart LR
  subgraph GH["GitHub"]
    PR[pull request] --> CIa[CI]
    M[merge to main] --> CD["CD: ci (workflow_call) → deploy"]
  end
  CD -- "push :SHA" --> GHCR[(GHCR<br/>ghcr.io/jadelaawar42027/kpi, /routing)]
  CD -- "OIDC (azure/login)" --> ID[managed identity<br/>jelaawar-ieu2023-github]
  subgraph RG["Azure: rg-jelaawar-ieu2023 (my Azure for Students subscription)"]
    ID
    WEB[storage account jelaawarieu2023ui<br/>static website, $web]
    subgraph ENV["Container Apps environment jelaawar-ieu2023-env"]
      K[jelaawar-ieu2023-kpi<br/>0-1 replicas]
      R[jelaawar-ieu2023-routing<br/>0-1 replicas]
    end
    LA[(Log Analytics workspace<br/>container logs)]
    subgraph SQL["SQL server jelaawar-ieu2023-sqldb (denmarkeast)"]
      D1[(jelaawar-ieu2023-kpi-db)]
      D2[(jelaawar-ieu2023-routing-db)]
    end
  end
  CD -- "az containerapp update :SHA" --> ENV
  CD -- "config.js + ui/ upload" --> WEB
  CD -- "poll /health ≤ 5 min" --> K
  GHCR -. "image pull at start" .-> ENV
  ENV -.-> LA
  K --> D1
  R --> D2
```

`infra/setup.sh` creates exactly these resources once, section by section in Cloud Shell, and nothing else goes in the resource group:

- the storage account `jelaawarieu2023ui` with its static website, whose endpoint is the public URL and the only origin the services accept;
- the SQL server `jelaawar-ieu2023-sqldb` and its two databases: General Purpose, serverless, Gen5, 0.5-1 vCore, locally redundant backups, auto-pause after 60 minutes (the shortest Azure accepts for this SKU here) and 2 GB. The free offer was refused in every allowed region that would create a SQL server, so the databases are paid from the Azure for Students credit, and the server sits in denmarkeast while everything else is in switzerlandnorth (ADR-8). Each has one contained user with `db_ddladmin`, `db_datareader` and `db_datawriter`, created with `sqlcmd` through a firewall rule for my IP that is deleted straight after;
- the Container Apps environment, with the Log Analytics workspace Azure creates for it (kept: free up to 5 GB a month, and it stores the logs), and the two apps (external ingress on port 8000, 0-1 replicas, 0.25 vCPU / 0.5 GiB, `DATABASE_URL` as a secret);
- the managed identity the pipeline signs in as, Contributor on the resource group only, with federated credentials for `main`.

The pipeline holds no Azure password: GitHub issues each CD run a short-lived OIDC token for `main`, which the identity accepts. CD never connects to a database.

**Scale to zero** has two consequences (ADR-8). The first request after a quiet period starts a container, which may find its database paused; resuming takes about a minute, during which connections fail (40613, or DB-Lib 20002/20003 through pymssql) and Azure answers 503 "App port is not ready". `db.py` retries exactly those errors with backoff, the UI shows "starting up, retrying…" for up to 90 seconds before an error, and CD's health check waits up to 5 minutes. And with at most one replica, the migrations that run at startup never run twice at once.

[EVIDENCE: portal screenshot of `rg-jelaawar-ieu2023` listing the storage account, the identity, the environment, its Log Analytics workspace, both Container Apps, the SQL server and both databases, and nothing else]

[EVIDENCE: a Container App's Scale page (min 0 / max 1), and a database's Compute + storage page (serverless, 0.5-1 vCore, auto-pause 60 minutes, 2 GB)]

## 4. Database per service

Each diagram matches the service's migrations: `001_init.sql`, plus `002_add_contact_name.sql` for routing. Both databases also hold `schema_migrations(version, applied_at)`.

```mermaid
erDiagram
  ROLES ||--o{ MEMBERS : has
  ROLES ||--o{ KPI_DEFINITIONS : defines
  KPI_DEFINITIONS ||--o{ KPI_TARGETS : "target for"
  MEMBERS ||--o{ KPI_TARGETS : "set for"
  ROLES {
    int id PK
    nvarchar name UK
  }
  MEMBERS {
    int id PK
    nvarchar name
    nvarchar email UK
    int role_id FK
    bit active
  }
  KPI_DEFINITIONS {
    int id PK
    int role_id FK
    nvarchar name
    nvarchar metric
    nvarchar description
  }
  KPI_TARGETS {
    int id PK
    int kpi_id FK
    int member_id FK
    int year
    int quarter
    int target_value
  }
```

*KPI database (`jelaawar-ieu2023-kpi-db`, user `kpi_svc`).*

```mermaid
erDiagram
  LEADS ||--o{ LEAD_OUTCOMES : records
  LEADS {
    int id PK
    nvarchar contact_name "added by 002"
    nvarchar source
    int score
    int assigned_member_id "KPI member id, no FK"
    datetime2 assigned_at
    datetime2 created_at
  }
  LEAD_OUTCOMES {
    int id PK
    int lead_id FK
    nvarchar outcome
    datetime2 recorded_at
  }
```

*Routing database (`jelaawar-ieu2023-routing-db`, user `routing_svc`).* `assigned_member_id` points into the other database, so it cannot have a foreign key (ADR-3, ADR-7).

## 5. Migration evidence on Azure

The first deploy ran only `001` in each database, and the demo seed filled them. Migration `002_add_contact_name.sql` was held back until Azure held that data. It adds `leads.contact_name` as nullable, fills every existing row with `Lead #<id>`, then makes the column `NOT NULL`: three `GO` batches in one transaction, so a failure leaves nothing half done. It was rehearsed locally, as `routing_svc` with the same roles as on Azure, on a database already holding 33 leads (all kept and filled in), and a test runs it against real rows in CI.

| Step | Evidence |
| --- | --- |
| Data before 002 | [EVIDENCE: Query editor: `schema_migrations` (001 only), `COUNT(*)` of leads, `TOP 10 id, source, score` and the column list without `contact_name`] |
| Deployment run | [EVIDENCE: link to the CD run that deployed 002, and its commit SHA] |
| Startup log line | [EVIDENCE: Log Analytics, `ContainerAppConsoleLogs_CL` for `jelaawar-ieu2023-routing` where `Log_s has "migration"`: `applied migration 002_add_contact_name.sql`, once] |
| Data after 002 | [EVIDENCE: the same queries: same count, ids, sources and scores, now with `contact_name = "Lead #<id>"`; plus a new lead with a real contact name] |
| Next boot applies nothing | [EVIDENCE: the log line `migrations up to date (2 applied)` after the next cold start] |

The recovery plan is in ADR-7: migrations are forward-only, a failing file rolls back and is not recorded, and the fix is a new commit through the pipeline; damaged data is restored from Azure SQL's point-in-time backups into a new database and copied back.

## 6. Partial failure: what a user sees

With one service stopped, the other keeps serving its own domain, and the flow across the seam degrades in a designed way. CI checks this on every push by stopping each service in the compose stack and running the integration tests.

| Situation | What the user sees | Evidence |
| --- | --- | --- |
| Routing stopped, Dashboard | Every target still listed, actuals "unavailable", and the notice "Routing service unavailable: targets are shown without actuals." The API answers 200 with `activity_available: false`. | [EVIDENCE: screenshot + JSON of `GET /dashboard`] |
| KPI stopped, Add lead | The lead is saved; the result says "Saved without a broker: KPI service unavailable" (201, `assignment: "skipped"`). | [EVIDENCE: screenshot + JSON] |
| A service not answering (stopped, or cold-starting on Azure) | "The KPI service is starting up, retrying…" while the UI retries for about 90 seconds; then a clear error banner, never a blank page or a hung request. | [EVIDENCE: screenshot of the notice on the live URL after an idle hour] |

## 7. Pipeline evidence

CI (`ci.yml`) runs on every push to a branch, every pull request, and inside CD through `workflow_call`, so the deployed commit is exactly the tested one. It gates on (ADR-9):

- per service: ruff, pytest against a SQL Server 2022 container with coverage of `service.py` and `migrate.py` failing under 70% (both at 100%: kpi 104 tests, routing 106), and `docker build`;
- the cross-seam integration test on the real compose stack: both services up, routing stopped, KPI stopped, and a restart that must apply no migrations;
- OpenAPI validation of both documents, `system.yaml` against the official `system.schema.json`, actionlint and shellcheck.

CD (`cd.yml`) then pushes both images tagged with the SHA (`provenance: false`), signs in through OIDC, sets each app's `DATABASE_URL` secret from GitHub secrets, points both apps at the new images, writes `config.js` and uploads `ui/` to `$web`, and fails unless both `/health` answer 200 with the new SHA within 5 minutes. CI never connects to Azure SQL.

| What | Evidence |
| --- | --- |
| Successful CD run on `main` | [EVIDENCE: link, showing images pushed with the SHA tag, deploy, and the health check passing] |
| A failed run that was fixed | [EVIDENCE: the first CD run, failed with "Authentication failed when pulling container image" because new GHCR packages are private; fixed by making both packages public and re-running: link to both attempts] |
| SHA-tagged images | [EVIDENCE: GHCR package page showing `kpi:<sha>` and `routing:<sha>`] |

## 8. Decisions and limits

- **Hosting** (ADR-8): everything is pay-per-use and scales to zero, paid for with cold starts of about a minute. At 100x traffic: at least one replica and more maximum replicas, migrations moved into a pipeline step so replicas cannot race, auto-pause off with more vCores, and a cache for the dashboard.
- **No login** (ADR-10): the public deployment has no authentication and holds demo data only.
- **Not tested automatically:** the browser UI (checked by hand at desktop and mobile widths), `infra/setup.sh` against Azure, and a real resume from auto-pause.

## 9. AI disclosure

[EVIDENCE: replace with the exact AI-disclosure statement required by the syllabus, as used in Assignment 1.] I used Claude for brainstorming, and Claude Code to generate most of the code, infrastructure and documentation from my step-by-step prompts; the architecture decisions are mine (see `AI_USAGE.md`, "How I used AI"). Every prompt, what I accepted or changed, and an explanation of each AI-produced file in my own words are in `AI_USAGE.md`.
