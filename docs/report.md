# Split, ship and operate: the brokerage KPI and lead-routing tool

**Student:** Jad El Aawar (jelaawar.ieu2023) · **Course:** Software Development & DevOps, Assignment 2\
**Repository:** https://github.com/Jadelaawar42027/devops-teamManagement · **Graded commit:** the commit tagged `submission` on `main`\
**Live URL:** https://jelaawarieu2023ui.z1.web.core.windows.net

## 1. What changed

Assignment 1 was one Flask app with two packages, `kpi` and `routing`, sharing one SQLite file and rendering Jinja pages. Assignment 2 splits it along the ADR-2 seam into two services, each with its own container, SQL Server database and database user, and replaces the templates with a static UI. Locally it runs with `docker compose up --build`. On Azure it runs in my Azure for Students subscription on pay-per-use resources created once with the Azure CLI (`infra/setup.sh`, following the deployment guide): two Container Apps that scale to zero, two serverless SQL databases that pause when idle, and a Storage static website for the UI (ADR-8). Every push is tested, and every merge to `main` is deployed with no manual step.

## 2. Architecture before and after

**Before: one process, one database file.** The only links between the domains were two in-process calls.

```mermaid
flowchart LR
  U[Browser] -->|HTML forms| M
  subgraph M["Flask app (one process)"]
    KS[kpi/service.py] -- "activity_counts()" --> RS[routing/service.py]
    RS -- "active_broker_ids()" --> KS
  end
  M --> DB[(app.db, SQLite: roles, members, kpi_definitions,<br/>kpi_targets, leads, lead_outcomes)]
```

**After: two services, two databases, HTTP across the seam.** The browser loads the static UI, then calls each service directly over HTTPS. Each service accepts only the UI's origin (CORS, in its own code).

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

- **Dashboard** (KPI `GET /dashboard`): KPI reads targets from its own database, then makes one bulk call to routing's `/activity` for the actuals. If routing does not answer within 2 s, the dashboard still answers 200, with `actual` and `percent` null and a notice.
- **New lead** (routing `POST /leads`): routing saves the lead, then asks KPI's `/brokers/active` who can take it. If KPI is down, the lead stays saved without a broker and the response says so.

The cross-domain foreign key that never existed (ADR-3) is enforced in code: routing only assigns ids it just got from KPI, and KPI never deletes members (ADR-7).

## 3. Deployment

```mermaid
flowchart TB
  subgraph GH["GitHub"]
    PR[pull request] --> CIa[CI]
    M[merge to main] --> CD["CD: ci (workflow_call) → deploy<br/>→ poll /health ≤ 5 min"]
  end
  CD -- "push :SHA" --> GHCR[(GHCR<br/>ghcr.io/jadelaawar42027/kpi, /routing)]
  subgraph RG["Azure: rg-jelaawar-ieu2023 (Azure for Students)"]
    subgraph SQL["SQL server jelaawar-ieu2023-sqldb (denmarkeast)"]
      D1[(jelaawar-ieu2023-kpi-db)]
      D2[(jelaawar-ieu2023-routing-db)]
    end
    subgraph ENV["Container Apps env jelaawar-ieu2023-env (switzerlandnorth)"]
      K[jelaawar-ieu2023-kpi<br/>0-1 replicas]
      R[jelaawar-ieu2023-routing<br/>0-1 replicas]
    end
    ID[managed identity<br/>jelaawar-ieu2023-github]
    WEB[storage account jelaawarieu2023ui<br/>static website, $web]
    LA[(Log Analytics workspace)]
  end
  CD -- "OIDC (azure/login)" --> ID
  CD -- "az containerapp update :SHA" --> K
  CD -- "az containerapp update :SHA" --> R
  CD -- "config.js + ui/ upload" --> WEB
  GHCR -. "image pull" .-> K
  GHCR -. "image pull" .-> R
  K --> D1
  R --> D2
  K -. logs .-> LA
  R -. logs .-> LA
```

`infra/setup.sh` creates these resources once, one section at a time, and nothing else goes in the resource group. Everything is in switzerlandnorth except the SQL server: switzerlandnorth, italynorth and polandcentral refused a new SQL server, and belgiumcentral and denmarkeast refused the free database offer, so the server is in denmarkeast and the databases are paid from the student credit (ADR-8). From `docs/evidence/azure-resources.txt`:

```
switzerlandnorth  jelaawar-ieu2023-kpi, -routing: min 0, max 1 replicas, 0.25 vCPU, 0.5Gi
switzerlandnorth  jelaawar-ieu2023-env, -github, jelaawarieu2023ui, workspace-rgjelaawarieu2023aNwV
denmarkeast       jelaawar-ieu2023-sqldb/-kpi-db, /-routing-db: GP_S_Gen5, 0.5-1 vCore,
                  auto-pause 60, 2 GB, Local backups; firewall: AllowAllWindowsAzureIps only
```

Auto-pause is 60 minutes because Azure refused 15, 20, 30 and 45 for these databases. Each database has one contained user with `db_ddladmin`, `db_datareader` and `db_datawriter`. The pipeline holds no Azure password: GitHub issues each CD run a short-lived OIDC token for `main`, which the managed identity (Contributor on the resource group only) accepts. CD never connects to a database.

**Scale to zero** (ADR-8): the first request after a quiet period starts a container, which may find its database paused. Resuming takes about a minute, during which connections fail (40613, or DB-Lib 20002/20003 through pymssql). `db.py` retries exactly those errors with backoff, the UI shows "starting up, retrying…" for up to 90 seconds, and CD's health check waits up to 5 minutes. With at most one replica, the migrations that run at startup never run twice at once.

## 4. Database per service

Each diagram matches the service's migrations: `001_init.sql`, plus `002_add_contact_name.sql` for routing. Both databases also hold `schema_migrations(version, applied_at)`.

<!-- row -->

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

*Routing database (`jelaawar-ieu2023-routing-db`, user `routing_svc`). `assigned_member_id` points into the other database, so it has no foreign key.*

<!-- /row -->

## 5. Migration evidence on Azure

The first deploy ran only `001` in each database, and the demo seed added 30 leads. Migration `002_add_contact_name.sql` was held back until then. It adds `leads.contact_name` as nullable, fills every existing row with `Lead #<id>`, then makes the column `NOT NULL`: three `GO` batches in one transaction, so a failure leaves nothing half done. All times are UTC on 29 November; the files are in `docs/evidence/`.

| Step | Evidence |
| --- | --- |
| Data before 002 (`002-before.txt`, 18:05) | `schema_migrations`: `001_init.sql 2026-11-29 18:02:12`, 1 row. `COUNT(*)` of leads: **30**. First rows: `1 website 11 1`, `2 referral 48 2`, `3 boat show 85 3` |
| Deployment run | CD run [46293575679](https://github.com/Jadelaawar42027/devops-teamManagement/actions/runs/46293575679), commit `7df8229` (merge of PR #12, which moved 002 into `services/routing/migrations/`); health passed at 18:13:33 with that SHA |
| Startup log line (`002-migration-log.txt`) | Log Analytics, `ContainerAppConsoleLogs_CL`, once: `2026-11-29 18:13:15,690 INFO migrate applied migration 002_add_contact_name.sql`, revision `jelaawar-ieu2023-routing--latest` |
| Data after 002 (`002-after.txt`, 18:14) | `schema_migrations`: `001_init.sql 18:02:12`, `002_add_contact_name.sql 18:13:15`. `COUNT(*)`: still **30**. Same ids, sources, scores and brokers, now `1 Lead #1 website 11`, `2 Lead #2 referral 48`, `3 Lead #3 boat show 85` |
| Next boot applies nothing | Routing restarted at 18:16 and 18:17 (section 6) and logged `migrations up to date (2 applied)` both times (`migration-log-both-services.txt`) |

The recovery plan is in ADR-7: migrations are forward-only, a failing file rolls back and is not recorded, and the fix is a new commit through the pipeline; damaged data is restored from Azure SQL's point-in-time backups into a new database and copied back.

## 6. Partial failure: what a user sees

CI stops each service in the compose stack and runs the integration tests on every push. On Azure I made each service unreachable from the other by pointing its URL setting at an address that does not exist, called the flow that crosses the seam, and then set the real URL back (`docs/evidence/partial-*.txt`):

| Situation | Response (excerpt) | What the user sees |
| --- | --- | --- |
| Routing unreachable, KPI `GET /dashboard` (18:16) | `HTTP 200` · `"activity_available":false` · `"notice":"Routing service unavailable: targets are shown without actuals."` · `{"actual":null,"kpi_name":"Deals closed","percent":null,"target":2}` | Every member and target still listed, actuals shown as unavailable, and the notice |
| KPI unreachable, routing `POST /leads` (18:17) | `HTTP 201` · `"assignment":"skipped"` · `"lead":{"id":31,"contact_name":"Partial failure test","assigned_member_id":null,…}` · `"notice":"KPI service unavailable: lead saved without a broker."` | The lead is saved and the result says it has no broker |
| Either service not answering (stopped, or cold-starting) | the browser gets a network error or 502/503 | "The KPI service is starting up, retrying…" for about 90 seconds, then an error banner; never a blank page or a hung request |

After both URLs were restored, both `/health` answered 200 with `7df8229…` (`health-after-restore.txt`, 18:17:40).

## 7. Pipeline evidence

CI (`ci.yml`) runs on every push to a branch, every pull request, and inside CD through `workflow_call`, so the deployed commit is exactly the tested one. It gates on (ADR-9): per service, ruff, pytest against a SQL Server 2022 container with coverage of `service.py` and `migrate.py` failing under 70% (both at 100%: kpi 104 tests, routing 114), and `docker build`; the cross-seam integration test on the compose stack (both up, routing stopped, KPI stopped, and a restart that must apply no migrations); OpenAPI validation, `system.yaml` against the official schema, actionlint and shellcheck. CD (`cd.yml`) then pushes both images tagged with the SHA, signs in through OIDC, sets each app's `DATABASE_URL` secret, points both apps at the new images, uploads `ui/` with a generated `config.js`, and fails unless both `/health` answer 200 with the new SHA within 5 minutes.

| What | Evidence |
| --- | --- |
| Successful CD runs on `main` | [46292520775](https://github.com/Jadelaawar42027/devops-teamManagement/actions/runs/46292520775) (PR #11, `f02ed72`: first deploy, images pushed as `ghcr.io/jadelaawar42027/kpi:f02ed72c…` and `routing:f02ed72c…`, "both services run f02ed72… and are healthy") and [46293575679](https://github.com/Jadelaawar42027/devops-teamManagement/actions/runs/46293575679) (PR #12, `7df8229`, migration 002) |
| A failed run that was fixed | [46275257860](https://github.com/Jadelaawar42027/devops-teamManagement/actions/runs/46275257860) (PR #10): images pushed, then `az containerapp update` failed with `ExpressRevisionSuffixNotSupported: Revision Suffix is not supported … on express environments`. CD named each revision after the run, and the environment Azure created is an express one. PR #11 removed `--revision-suffix`, and the next run, 46292520775, was green |
| SHA-tagged images | GHCR tags `7df822936268…`, `f02ed72c6f70…`, `934089ddbe25…`; both apps run `ghcr.io/jadelaawar42027/{kpi,routing}:7df822936268425a5958f18d274e25b83a9b59cf` |

## 8. Decisions and limits

- **Hosting** (ADR-8): everything is pay-per-use and scales to zero, paid for with cold starts of about a minute. At 100x traffic: at least one replica and a higher maximum, migrations moved into a pipeline step so replicas cannot race, auto-pause off with more vCores, and a cache for the dashboard.
- **No login** (ADR-10): the public deployment has no authentication and holds demo data only.
- **Not tested automatically:** the browser UI (checked by hand at desktop and mobile widths), `infra/setup.sh` against Azure, and a real resume from auto-pause.

## 9. AI disclosure

I acknowledge the use of Claude (Anthropic), through the Claude chat app and Claude Code, to talk through the split and the deployment options, generate and debug the code, tests, Dockerfiles, workflows and `infra/setup.sh`, write the scripts I ran on deployment day to merge, watch CD and collect the evidence, diagnose the failed CD run, and draft the ADRs, the README and this report. The prompts used include step-by-step build prompts for each part of the split, "follow the deployment guide; it overrides earlier decisions", and "why does az containerapp update fail with ExpressRevisionSuffixNotSupported". The decisions are mine, and I reviewed, ran, corrected and edited the output. Every interaction, with what I accepted or changed and an explanation of each AI-produced file in my own words, is logged in `AI_USAGE.md`.
