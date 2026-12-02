# SqlBLT

SqlBLT logs [B]locked queries, [L]ong running queries, and [T]op blockers, along with their query plans and system performance metrics.

SqlBLT also de-parameterizes, aggregates, and archives logged data on a configurable schedule.

A Kestrel based UI and API are also available, consumable by ai agents.

SQL Server 2016+ supported, also Azure SQL DB, SQL MI, AWS RDS.

Read the SqlBLT guide: https://sqlblt.github.io/sqlblt/SqlBLT-guide.html

Download the latest release: [Releases](../../releases/latest)

## Quickstart

1. Create a database named SqlBLT, or choose an existing database with a Memory-Optimized Filegroup
    - MO filegroup is used for sql text / plan parsing natively compiled code only, data is not stored In-Memory.
3. Download and run the script SqlBLT-install.sql in the SqlBLT database.
    - An uninstall script is also available.
5. Optionally download SqlBLTPortal.exe, launch and connect to the SqlBLT database to explore BLT data.
   - Portal can be run locally as a desktop (Kestrel) app, as a service, or deployed to a web server.
6. Optionally connect your AI Agent to the SqlBLT API
    - Get a local API token by clicking the "API" button in the top right of any SqlBLTPortal screen

## Portal Screenshots

Each screenshot follows the light or dark theme of your GitHub settings.

### TopX

The top statements by wait time, per hour, with the metrics below. Choose Blocked, Long Running or Top Blockers, and filter by Database, Application, Host, Login, Wait Type or Resource, for a specific or relative time frame.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/topx-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/topx-light.png">
  <img alt="The TopX report" src="docs/screenshots/topx-light.png">
</picture>

### Timeline

The top blockers as swim lanes, one expandable lane per top blocker, with the metrics and the statement and query plan of the selected request below.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/timeline-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/timeline-light.png">
  <img alt="The Timeline report" src="docs/screenshots/timeline-light.png">
</picture>

### Timeline zoomed to a blocking event

Drag over the time axis to zoom the whole report to one blocking event: the request's timeline, its statement and its plan.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/timeline-zoomed-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/timeline-zoomed-light.png">
  <img alt="The Timeline report, zoomed to one blocking event" src="docs/screenshots/timeline-zoomed-light.png">
</picture>

### Missing index recommendations

A green leaf marks a statement or a request for which SQL Server recommends a missing index. Click the leaf for the statement, the figures SQL Server reported and the index written as a CREATE INDEX statement.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/missing-indexes-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/missing-indexes-light.png">
  <img alt="A missing index recommendation in the TopX report" src="docs/screenshots/missing-indexes-light.png">
</picture>

### Query plan warnings

An orange exclamation mark marks a statement or a request whose query plan carries a warning of the query optimizer. Click the mark for the statement, each warning and the other attributes of its plan.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/plan-warnings-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/plan-warnings-light.png">
  <img alt="A query plan warning in the TopX report" src="docs/screenshots/plan-warnings-light.png">
</picture>

### Plans

How the query plans of a statement performed over the time range: one circle for each of its requests, at the time the request ran, coloured by the query plan it used.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/plans-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/plans-light.png">
  <img alt="The Plans report" src="docs/screenshots/plans-light.png">
</picture>

### Plan

A Plan report follows one statement over its own time range, to show whether its query plan stays the same: here one statement over the last 30 days, with four query plans.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/plan-report-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/plan-report-light.png">
  <img alt="A Plan report" src="docs/screenshots/plan-report-light.png">
</picture>

### Query plan viewer

The plan viewer: here one operator is selected, with its properties at the right, and the tooltip of another is shown.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/plan-viewer-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/plan-viewer-light.png">
  <img alt="The query plan viewer" src="docs/screenshots/plan-viewer-light.png">
</picture>

## What it does

- Every 10 seconds (configurable) SqlBLT logs the query requests that are blocked by another request (B), long running and not involved in blocking (L), or top blockers, the head of a blocking chain (T).
- It logs what each request waits for and for how long, with its statement text and query plan, CPU utilisation, reads, writes and wait time.
- Statements and plans are de-parameterised into templates, so that requests aggregate by template rather than by unique text.
- The samples are aggregated by second, minute, hour and day over configurable dimensions. Retention is configurable for the samples and for each aggregate.
- Performance metrics are captured every 10 seconds for correlation with the BLT data: wait statistics, SQL Server performance counters, CPU, memory, schedulers, sessions, tempdb, and file IO per database.
- SQL Server's missing index recommendations and the query optimizer's plan warnings are logged with the requests.
- The SqlBLT Portal and its API read the database through read-only report procedures and never change it.

## Requirements

- SQL Server 2016 or later, Azure SQL Managed Instance, or Azure SQL Database. Azure SQL Database has no SQL Server Agent, so you must create and schedule the jobs yourself.
- A sysadmin login to run the install script, so that the three SQL Server Agent jobs can be created owned by sa.
- A Memory-Optimized filegroup in the database is recommended. Without it the parsing functions run as interpreted Transact-SQL, considerably slower.
- The SqlBLT Portal is one self-contained file for Windows (x64), which needs no installation and no runtime. It runs as a desktop app, as a Windows service, or as a web site under IIS, optionally published with sign-in at an identity provider (OpenID Connect).

## Download

The files of every release are on its Release page. The latest release: [Releases](../../releases/latest)

| File | Holds |
|---|---|
| `SqlBLTPortal.exe` | The SqlBLT Portal and its API, one file |
| `web.config` | The IIS site configuration for the Portal |
| `SqlBLT-install.sql` | The install script |
| `SqlBLT-uninstall.sql` | The uninstall script |
| `SqlBLT-guide.html` | The guide |
| `SqlBLT-deployment.html` | The deployment guide of the Portal and its API |
| `SqlBLT-database.html` | The data dictionary |
| `SHA256SUMS.txt` | The SHA-256 of every file |

What each release changed is in the notes of its Release page.

## Install

1. Create or choose a database to hold the SqlBLT schema. A dedicated database with a Memory-Optimized filegroup is recommended; the guide has a script that creates one.
2. Run `SqlBLT-install.sql` in that database, in SSMS, under a sysadmin login. Compiling the natively compiled functions may take a few minutes. The script reports its outcome.
3. Make sure the SQL Server Agent service is running, so that the three jobs run: `SqlBLT_Collector`, `SqlBLT_Metrics` and `SqlBLT_Aggregate`.
4. Confirm that collection has started: `SqlBLT.log_capture` and `SqlBLT.log_metrics` each gain a row every 10 seconds, and `SqlBLT.log_aggregate` a row every 10 minutes.
5. Run `SqlBLTPortal.exe`. It opens the browser on its page: register the SQL Server instance with the connect icon of the menu and add the database with Add Database. Portal users are members of the database role `SqlBLT_Reader`, which the install script creates.

The guide describes each step, security and configuration. The deployment guide describes the Windows service, IIS and OpenID Connect options of the Portal.

## Documentation

| Document | Holds |
|---|---|
| [SqlBLT Guide](https://sqlblt.github.io/sqlblt/SqlBLT-guide.html) | What SqlBLT logs, its installation, the Portal and its API, its permissions and settings |
| [SqlBLT Deployment](https://sqlblt.github.io/sqlblt/docs/SqlBLT-deployment.html) | The deployment options of the Portal and its API, the authentication of users and programs, the set-up at identity providers, security, and every setting |
| [SqlBLT Database](https://sqlblt.github.io/sqlblt/docs/SqlBLT-database.html) | Every table, column, view, setting and metric of the database |

Every release also carries its own copies of the three documents.

## The API

The SqlBLT API is the set of operations under `api/v1/` through which SqlBLT data is read. It runs inside `SqlBLTPortal.exe`, and the Portal's page reads every report through it. Any other program, a script or an AI agent, calls the same operations with the same results. Its description, `api/v1/openapi.json` (OpenAPI 3.1), states how to call it, what the data answers, and every operation, parameter and column.

## Contents

| File or folder | Holds |
|---|---|
| `SqlBLT-install.sql` | The install script (schemas SqlBLT and SqlBLTPortal, the role SqlBLT_Reader, the three SQL Server Agent jobs) |
| `SqlBLT-uninstall.sql` | The uninstall script |
| `src\` | The SqlBLT Portal: `SqlBLTPortal\Program.cs`, `Api.cs` (the API, `api/v1`), `Published.cs` (sign-in at an identity provider), `openapi.json` (the description of the API) and the project; `openapi\build-openapi.js`, which writes `openapi.json`; the embedded page `SqlBLTPortal-page.html`, and `web.config` for IIS |
| `SqlBLT-guide.html` | The guide |
| `docs\` | `SqlBLT-deployment.html` and `SqlBLT-database.html`; `screenshots\`, the images of this page |

## Build

Requires the .NET 10 SDK (built with 10.0.301).

```
cd src\SqlBLTPortal
dotnet publish -c Release
```

The output is one file, `bin\Release\net10.0\win-x64\publish\SqlBLTPortal.exe`; it is released with `web.config`, the two SQL scripts and the documents. After a change to the description of the API, `node src\openapi\build-openapi.js` writes `openapi.json` again (Node.js).

## Versions

Every release is `<AEST date yyyymmdd>.<build type>.<release of the day>`, for example `20261130.1.2`. One number names the tag, the release, the script banner, the Portal (`AppVersion` in Api.cs, `InformationalVersion` in the project, `PAGE_VERSION` in the page) and the documents. The files of this repository keep their names from release to release; the files of a release carry the version in their names. Built files are published as release assets on the tag of that version, not committed.

## Licence

SqlBLT is released under the MIT licence: see [LICENSE](LICENSE).
