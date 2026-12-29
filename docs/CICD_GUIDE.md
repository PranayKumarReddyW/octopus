# Production CI/CD Guide: GitHub Actions + Octopus Deploy + React + Playwright

This document complements the working files in this repository with the complete architecture, Octopus Deploy setup, GitHub REST API contracts, security model, error handling, troubleshooting playbook, and step-by-step verification guide.

---

## 1. Architecture Diagram

### End-to-End Flow

```mermaid
flowchart TD
    Dev["Developer pushes to main"] --> GHA_CI["GitHub Actions: ci-build-deploy.yml"]
    GHA_CI --> Install["npm ci (Node 20) in app/"]
    Install --> UnitTest["Vitest Unit Test"]
    UnitTest --> Build["vite build -> app/dist/"]
    Build --> Zip["Zip -> react-form-app.1.0.N.zip"]
    Zip --> Push["octopus package upload"]
    Push --> Release["octopus release create"]
    Release --> DeployDEV["octopus release deploy -> DEV"]

    DeployDEV --> OctStep1["Octopus Step 1: Deploy Package to web-server"]
    OctStep1 --> OctStep2["Octopus Step 2: Trigger-PlaywrightE2E.ps1"]
    OctStep2 -->|"POST .../dispatches (return_run_details=true)"| GHA_E2E["GitHub Actions: e2e-playwright.yml"]
    GHA_E2E --> WaitReady["Wait until target_url returns HTTP 200"]
    WaitReady --> PW["Playwright E2E against target_url"]
    PW --> Reports["Upload HTML report, traces, octopus-summary.json"]
    Reports -->|"Optional callback: POST /artifacts + PUT /content"| OctArtifacts["Octopus Deployment Artifacts Tab"]

    OctStep2 -->|"Poll GET .../runs/{run_id} until completed"| GHA_E2E
    OctStep2 --> Decision{"conclusion == 'success'?"}
    Decision -->|"Yes (exit 0)"| Pass["Octopus Deploy Succeeds -> Promotion to QA/Prod Unlocked"]
    Decision -->|"No (exit 1)"| Fail["Octopus Deploy FAILS -> Promotion BLOCKED"]
```

### Trigger vs. Wait vs. Callback (Sequence View)

```mermaid
sequenceDiagram
    participant Oct as Octopus Deploy (PowerShell Step)
    participant GHAPI as GitHub REST API
    participant Runner as GitHub Actions Runner (Playwright)

    Note over Oct,GHAPI: PHASE 1 - TRIGGER (Async Dispatch)
    Oct->>GHAPI: POST /actions/workflows/e2e-playwright.yml/dispatches (return_run_details: true)
    GHAPI-->>Oct: 200 OK { workflow_run_id, html_url } (or 204 -> Phase 2 correlation lookup)

    GHAPI->>Runner: Starts e2e-playwright.yml with target_url, env, correlation_id, octopus_task_id

    Note over Oct,GHAPI: PHASE 3 - WAIT FOR COMPLETION (Blocking Poll)
    loop Every 15s until status == "completed" or TimeoutSeconds
        Oct->>GHAPI: GET /actions/runs/{run_id}
        GHAPI-->>Oct: { status: "in_progress", conclusion: null }
    end

    Note over Runner,Oct: Optional Callback (Reporting)
    Runner->>Runner: Run Playwright + build octopus-summary.json
    Runner->>Oct: POST /api/{spaceId}/artifacts -> PUT /artifacts/{id}/content

    Oct->>GHAPI: GET /actions/runs/{run_id}
    GHAPI-->>Oct: { status: "completed", conclusion: "success" | "failure" }

    Note over Oct: PHASE 4 - DIAGNOSTICS & GATE
    Oct->>GHAPI: GET /actions/runs/{run_id}/jobs & /artifacts
    alt conclusion == "success"
        Oct-->>Oct: exit 0 (Allow lifecycle promotion)
    else conclusion != "success"
        Oct-->>Oct: exit 1 (Fail deployment, block promotion)
    end
```

---

## 2. Repository Folder Structure & File Responsibilities

| Path | Responsibility |
|---|---|
| `.github/workflows/ci-build-deploy.yml` | Builds React app on Node 20, runs unit tests, creates `react-form-app.1.0.<run_number>.zip`, uploads to Octopus built-in feed, creates release, triggers DEV deployment (non-blocking). |
| `.github/workflows/e2e-playwright.yml` | `workflow_dispatch` workflow receiving `target_url`, `environment`, `release_version`, `correlation_id`, `octopus_task_id`, `octopus_deployment_id`. Waits for HTTP readiness, runs Playwright, uploads HTML report/traces, posts summary artifact back to Octopus. |
| `app/` | Single-form React 18 + Vite application (`App.jsx`, `App.css`, `main.jsx`, `index.html`) + 1 Vitest test (`App.test.jsx`). |
| `e2e/playwright.config.js` | Reads `BASE_URL`, configures HTML + JSON reporters, traces/screenshots/video on failure, CI retries, optional local `vite preview` server (`TEST_LOCAL=true`). |
| `e2e/tests/form.spec.js` | Single E2E test filling Name, Email, Message, clicking Submit, and asserting the confirmation banner. |
| `octopus/scripts/Trigger-PlaywrightE2E.ps1` | Production PowerShell gate: dispatches workflow, resolves run ID (`return_run_details` or `correlation_id` fallback), polls until completion, logs failed steps & artifacts, sets output variables, exits `1` on non-`success`. |
| `octopus/scripts/Deploy-StaticSite.ps1` | Optional helper verifying `index.html` and HTTP health after package extraction. |
| `octopus/config/deployment_process.ocl` | Reference Octopus Config-as-Code deployment process. |
| `octopus/config/variables.ocl` | Reference Octopus variables schema (sensitive + environment-scoped). |

---

## 3. Clearly Distinguishing: Trigger vs. Wait vs. Status Reporting

1. **Triggering a workflow (`Phase 1`):** `POST /repos/{owner}/{repo}/actions/workflows/e2e-playwright.yml/dispatches` only **queues** the workflow in GitHub Actions. It returns immediately—it does **not** mean tests ran or passed.
   - Modern GitHub.com supports `"return_run_details": true`, returning `200 OK` with `workflow_run_id`.
   - Older GitHub Enterprise Server returns `204 No Content` with no body. Our script handles both by falling back to `Phase 2`, matching our unique `correlation_id` embedded in the workflow's `run-name`.
2. **Waiting for completion (`Phase 3`):** Octopus executes a polling loop (`GET /actions/runs/{run_id}`) every 15 seconds until `status == "completed"`. The Octopus step holds the deployment open during this wait.
3. **Reporting status back to Octopus (Dual Path):**
   - **Authoritative Gate:** The PowerShell script evaluates `conclusion` from GitHub. Any value other than `"success"` (`failure`, `cancelled`, `timed_out`, `action_required`, `skipped`, `stale`) exits `1`, failing the Octopus deployment task and preventing promotion.
   - **Artifact Callback (Push from GitHub → Octopus):** `e2e-playwright.yml` uploads `octopus-summary.json` directly into the Octopus deployment task's **Artifacts** tab via Octopus's 2-step REST API (`POST /api/{spaceId}/artifacts` → `PUT /api/{spaceId}/artifacts/{id}/content`). This step uses `continue-on-error: true` so a transient callback outage never masks the real Playwright result.

> **Why `ci-build-deploy.yml` omits `--wait` on `octopus release deploy`:**  
> Waiting in CI while Octopus deploys and then calls back into GitHub Actions would hold *two* GitHub-hosted runners simultaneously and double-bill runner minutes. Octopus owns the deployment lifecycle and promotion gate; CI only needs to hand off the release cleanly.

---

## 4. Octopus Deploy Configuration (Step-by-Step)

### 4.1 Create Environments
In **Infrastructure → Environments**, create:
- `DEV`
- `QA`
- `Production`

Attach your deployment targets (e.g., IIS/Nginx web servers or static hosting workers) to each environment with the target role `web-server`.

### 4.2 Create the Lifecycle (Enforcing Promotion Gates)
In **Library → Lifecycles → Add Lifecycle**, name it `React App Lifecycle`:
1. **Phase 1 — Development:** Automatically deploy to `DEV` (optional). Required deployments: `1`.
2. **Phase 2 — QA:** Environment `QA`. Phase progression: **Must complete Development** (automatic or manual).
3. **Phase 3 — Production:** Environment `Production`. Phase progression: **Must complete QA** (manual approval recommended).

> Because Octopus only marks a phase as *complete* when **every step succeeds**, a failed Playwright E2E gate in `DEV` automatically prevents promotion to `QA`, and a failed gate in `QA` automatically prevents promotion to `Production`.

### 4.3 Create Project
In **Projects → Add Project**:
- **Name:** `React Contact Form`
- **Lifecycle:** `React App Lifecycle`
- **Space:** `Default` (note the Space ID, e.g., `Spaces-1`, if using the GitHub → Octopus callback).

### 4.4 Configure Variables (`Project → Variables`)

| Variable Name | Value | Sensitive? | Scope |
|---|---|---|---|
| `GitHub.Owner` | `<your-org-or-username>` | No | All |
| `GitHub.Repo` | `<your-repo-name>` | No | All |
| `GitHub.Branch` | `main` | No | All |
| `GitHub.PlaywrightWorkflow` | `e2e-playwright.yml` | No | All |
| `GitHub.ApiBaseUrl` | `https://api.github.com` | No | All |
| `GitHub.Token` | `<fine-grained-PAT>` | **YES** | All |
| `App.BaseUrl` | `https://dev-form.example.com` | No | `DEV` |
| `App.BaseUrl` | `https://qa-form.example.com` | No | `QA` |
| `App.BaseUrl` | `https://form.example.com` | No | `Production` |
| `App.InstallPath` | `/var/www/react-form-app/dev` | No | `DEV` |
| `App.InstallPath` | `/var/www/react-form-app/qa` | No | `QA` |
| `App.InstallPath` | `/var/www/react-form-app/prod` | No | `Production` |

### 4.5 Configure Package Acquisition & Step 1 (Deploy React App)
In **Project → Process → Add Step → Deploy a Package**:
- **Step Name:** `Deploy React Application`
- **Target Roles:** `web-server`
- **Package Feed:** `Octopus Server (built-in)`
- **Package ID:** `react-form-app`
- **Acquisition:** `Octopus Server will download the package, then securely upload it to the Tentacles` (best when targets cannot reach external feeds directly).
- **Configure Features → Custom Installation Directory:**
  - Directory: `#{App.InstallPath}`
  - Check **Purge this directory before installation** (prevents stale hashed Vite JS/CSS bundles).
- **Configure Features → Custom Deployment Scripts → Post-deployment script:**
  - PowerShell (Windows/PowerShell targets): verify `index.html` exists in `#{Octopus.Action.Package.InstallationDirectoryPath}`.
  - Bash (Linux targets): `test -f "#{Octopus.Action.Package.InstallationDirectoryPath}/index.html"`.

### 4.6 Configure Step 2 (Trigger & Wait for Playwright E2E)
In **Project → Process → Add Step → Run a Script**:
- **Step Name:** `Trigger & Wait for Playwright E2E (GitHub Actions)`
- **Execution Location:** Run once on a worker (e.g., `Hosted Ubuntu` or your internal worker pool with PowerShell 7 / `pwsh` and outbound HTTPS to `api.github.com`).
- **Script Source:** Inline script → paste the full contents of `octopus/scripts/Trigger-PlaywrightE2E.ps1` (or package the script for version control via Octopus Config-as-Code / Script Module).
- **Environments:** Scope to **`DEV` and `QA`** (exclude `Production` so Production promotes the already-verified package without running destructive E2E actions against live users; alternatively add a separate read-only smoke test workflow for Production).
- **Run Condition:** `Success: only run when previous steps are successful`.
- **Failure Handling:** Leave default (fail deployment on non-zero exit code).

### 4.7 Optional Step 3 (Manual Approval Before Production)
Add a **Manual Intervention Required** step scoped strictly to `Production` if your change-management process requires a human sign-off in addition to passing QA E2E tests.

---

## 5. GitHub REST API Integration Reference

### 5.1 Dispatch Workflow (Trigger)
```http
POST https://api.github.com/repos/{owner}/{repo}/actions/workflows/e2e-playwright.yml/dispatches
Authorization: Bearer <GitHub.Token>
Accept: application/vnd.github+json
X-GitHub-Api-Version: 2022-11-28
Content-Type: application/json

{
  "ref": "main",
  "return_run_details": true,
  "inputs": {
    "target_url": "https://dev-form.example.com",
    "environment": "DEV",
    "release_version": "1.0.42",
    "correlation_id": "oct-Deployments-123-a1b2c3d4",
    "octopus_task_id": "ServerTasks-456",
    "octopus_deployment_id": "Deployments-123"
  }
}
```
- **200 OK** (modern GitHub.com): Returns `{ "workflow_run_id": 123456789, "run_url": "...", "html_url": "..." }`.
- **204 No Content** (older GHES): Fallback queries `GET .../actions/workflows/e2e-playwright.yml/runs?event=workflow_dispatch&branch=main&per_page=20` and matches `correlation_id` in `display_title` / `name`.

### 5.2 Poll Workflow Run Status
```http
GET https://api.github.com/repos/{owner}/{repo}/actions/runs/{run_id}
```
- `status`: `queued` | `in_progress` | `waiting` | `requested` | `pending` | `completed`
- `conclusion` (when `completed`): `success` | `failure` | `cancelled` | `timed_out` | `action_required` | `skipped` | `neutral` | `stale`

### 5.3 Fetch Job Diagnostics & Artifacts Metadata
- `GET /repos/{owner}/{repo}/actions/runs/{run_id}/jobs?per_page=100`
- `GET /repos/{owner}/{repo}/actions/runs/{run_id}/artifacts?per_page=50`

### 5.4 Callback: Upload Summary Artifact to Octopus Deploy
1. **Create metadata:**
   ```http
   POST {OCTOPUS_URL}/api/{SPACE_ID}/artifacts
   X-Octopus-ApiKey: <API_KEY>
   Content-Type: application/json

   { "Filename": "playwright-e2e-DEV-123456789.json", "ServerTaskId": "ServerTasks-456", "LogCorrelationId": null }
   ```
   Returns `201 Created` with `{ "Id": "Artifacts-789", ... }`.
2. **Upload binary content:**
   ```http
   PUT {OCTOPUS_URL}/api/{SPACE_ID}/artifacts/Artifacts-789/content
   X-Octopus-ApiKey: <API_KEY>
   Content-Type: application/octet-stream

   <raw bytes of octopus-summary.json>
   ```

---

## 6. Security & Secrets Management

1. **GitHub Token stored in Octopus (`GitHub.Token`):**
   - Use a **fine-grained Personal Access Token** (or GitHub App installation token for enterprise scale).
   - Scope to **only this repository**.
   - Minimum permission: **Actions: Read and write** (required to dispatch workflows and read run status/jobs/artifacts). Zero access to code writes, secrets, or org admin.
   - Store strictly as a **Sensitive** Octopus variable (masked in logs, encrypted at rest with Octopus master key).
   - Rotate every 90 days (or automatically with a GitHub App).
2. **Octopus API Key stored in GitHub (`OCTOPUS_API_KEY`):**
   - Create a dedicated **Service Account** in Octopus Deploy (e.g., `svc-github-actions`).
   - Grant minimum team permissions:
     - `PackagePush`, `ReleaseCreate`, `DeploymentCreate` scoped to the `React Contact Form` project and `DEV` environment (for `ci-build-deploy.yml`).
     - `ArtifactCreate` (for the optional `e2e-playwright.yml` callback).
   - Store `OCTOPUS_URL` and `OCTOPUS_API_KEY` in **GitHub Repository Secrets** (or Environment Secrets).
   - Store non-sensitive values (`OCTOPUS_SPACE`, `OCTOPUS_SPACE_ID`, `OCTOPUS_PROJECT`, `OCTOPUS_CHANNEL`) in **GitHub Repository Variables**.
3. **Workflow Hardening:**
   - Explicit least-privilege `permissions: contents: read`.
   - All `workflow_dispatch` inputs are mapped into `env:` rather than interpolated into `run:` bash lines (prevents command injection via malicious `target_url`).
   - URL regex validation in both `e2e-playwright.yml` and `Trigger-PlaywrightE2E.ps1`.
   - Never print tokens or API keys in logs; PowerShell sets `$ErrorActionPreference = "Stop"` and parses only GitHub's `message` field on errors.

---

## 7. Error Handling, Timeouts & Retry Mechanisms

| Failure Mode | Mitigation Built Into Pipeline |
|---|---|
| Transient GitHub API errors (`429`, `500`, `502`, `503`, `504`, network blip) | `Invoke-GitHubApi` retries up to `4` times with exponential backoff + jitter and honors `Retry-After` / `X-RateLimit-Reset`. |
| Invalid credentials / wrong repo / missing workflow (`401`, `403`, `404`, `422`) | Fails fast without wasting retries, printing exact HTTP code and GitHub `message`. |
| Legacy GitHub Enterprise `204 No Content` dispatch | Automatic fallback to `Phase 2` matching unique `correlation_id` in `run-name` (120s discovery window). |
| Concurrent deployments to DEV and QA | Unique `correlation_id` + per-run `concurrency.group` prevents cross-cancellation. |
| App warm-up delay right after deploy | `e2e-playwright.yml` retries `curl` up to 12 times × 5s (60s window) before launching Playwright. |
| Flaky browser UI timing | Playwright `retries: 2` in CI, `expect` timeout `10s`, trace + screenshot + video retained on failure. |
| Stuck / runaway GitHub Actions workflow | Workflow `timeout-minutes: 15` + PowerShell polling `TimeoutSeconds: 900` (optional `-CancelOnTimeout` cancels orphaned run). |
| Callback upload outage | `continue-on-error: true` + `curl --retry 3` so callback errors never override actual Playwright pass/fail status. |

---

## 8. Logging & Troubleshooting Playbook

- **Where to look first:**
  - **Octopus Task Log:** Shows UTC-timestamped progress for all 4 phases, `E2ERunId`, `E2ERunUrl`, failed step names, and artifact names.
  - **Octopus Artifacts Tab:** Contains `playwright-e2e-<ENV>-<run_id>.json` (when callback secret is configured).
  - **GitHub Actions Summary & Artifacts:** Click `E2ERunUrl` from the Octopus log to view the Markdown summary table, download `playwright-report-<ENV>-<run_id>` (HTML report), and inspect `playwright-results-<ENV>-<run_id>` (Playwright traces for `npx playwright show-trace trace.zip`).

- **Common Errors & Fixes:**
  | Symptom | Root Cause | Fix |
  |---|---|---|
  | `HTTP 404` on `/dispatches` | `e2e-playwright.yml` not yet committed to `GitHub.Branch` (`main`), or typo in repo/file name. | Push workflow file to `main` and verify `GitHub.Owner`, `GitHub.Repo`, `GitHub.Branch`, `GitHub.PlaywrightWorkflow`. |
  | `HTTP 403 Resource not accessible by personal access token` | Token lacks `Actions: Read and write` permission or is scoped to a different repo. | Regenerate fine-grained PAT with `Actions: Read and write` on the target repo. |
  | `HTTP 422 Unexpected inputs provided` | Workflow input names on `main` don't match script payload. | Ensure latest `e2e-playwright.yml` is on the branch referenced by `GitHub.Branch`. |
  | `Target URL did not become reachable` | GitHub-hosted runner cannot access internal/private DEV URL. | Use a **self-hosted GitHub Actions runner** inside your private network/VPC, or allowlist egress. |
  | `npm ci` fails in GitHub Actions | `package-lock.json` missing from repo. | Run `npm install` inside both `app/` and `e2e/` and commit the lockfiles. |
  | Deployment succeeded even though test failed | Step scoped wrong or script exited `0`. | Verify Step 2 runs on `DEV`/`QA` and does not swallow exit codes. |

---

## 9. Step-by-Step Implementation & Testing Guide

### 9.1 Test Locally First
```bash
# 1. React app: install, unit test, build (generates app/package-lock.json)
cd app
npm install
npm test
npm run build

# 2. Playwright E2E: install & run against local vite preview (generates e2e/package-lock.json)
cd ../e2e
npm install
npx playwright install chromium
npm run test:e2e:local

# 3. Inspect the HTML report
npm run test:e2e:report
```

### 9.2 Commit & Push to GitHub
```bash
git init
git add .
git commit -m "Add React form, Playwright E2E, GitHub Actions, and Octopus CI/CD"
git branch -M main
git remote add origin https://github.com/<owner>/<repo>.git
git push -u origin main
```

### 9.3 Configure Secrets & Variables
- **In GitHub (`Settings → Secrets and variables → Actions`):**
  - Secrets: `OCTOPUS_URL`, `OCTOPUS_API_KEY`
  - Variables: `OCTOPUS_SPACE` (`Default`), `OCTOPUS_SPACE_ID` (`Spaces-1`), `OCTOPUS_PROJECT` (`React Contact Form`), `OCTOPUS_CHANNEL` (`Default`)
- **In Octopus Deploy:** Complete Section 4 (`DEV`/`QA`/`Production` environments, Lifecycle, Variables including sensitive `GitHub.Token`, Step 1 & Step 2).

### 9.4 Test `Trigger-PlaywrightE2E.ps1` Standalone (Before Running via Octopus)
If PowerShell 7 (`pwsh`) is installed locally:
```powershell
pwsh ./octopus/scripts/Trigger-PlaywrightE2E.ps1 `
  -GitHubOwner "<owner>" `
  -GitHubRepo "<repo>" `
  -GitHubToken $env:GITHUB_TOKEN `
  -TargetUrl "https://dev-form.example.com" `
  -EnvironmentName "DEV" `
  -ReleaseVersion "0.0.1-test"
```

### 9.5 Verify Both Pass & Fail Gates End-to-End
1. **Happy Path:** Push a small change in `app/src/App.jsx` to `main`.
   - Confirm `ci-build-deploy.yml` passes unit tests, builds, zips, pushes `react-form-app.1.0.x.zip`, creates release, and triggers DEV deployment.
   - Confirm Octopus Step 1 deploys the site, Step 2 dispatches `e2e-playwright.yml`, polls until `completed / success`, logs artifact names, and marks DEV deployment **Success**.
   - Confirm **Promote to QA** is now enabled in Octopus.
2. **Failure Gate Verification:** Temporarily change the expected text in `e2e/tests/form.spec.js` (e.g., `'Wrong message'`), push to `main` (or trigger DEV deploy).
   - Confirm Playwright fails and uploads screenshot/trace artifacts.
   - Confirm Octopus Step 2 logs the exact failed step and exits `1`.
   - Confirm DEV deployment is marked **Failed** and Octopus blocks promotion to QA/Production.
   - Revert the test expectation and confirm green recovery.
