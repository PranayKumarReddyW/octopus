# React + Playwright + GitHub Actions + Octopus Deploy CI/CD

Complete, maintainable CI/CD pipeline deploying a minimal **React 18 (Vite)** contact form through **Octopus Deploy** with automated **Playwright** E2E gating via **GitHub Actions**.

## Repository Layout

```text
.
├── .github/workflows/
│   ├── ci-build-deploy.yml        # Build, unit test, zip, push to Octopus, release & deploy to DEV
│   └── e2e-playwright.yml         # workflow_dispatch from Octopus -> Playwright E2E -> report & callback
├── app/                           # Minimal React contact form + Vitest unit test
├── e2e/                           # Playwright configuration + 1 form E2E test
├── octopus/
│   ├── scripts/
│   │   ├── Trigger-PlaywrightE2E.ps1  # Trigger, correlate, poll & enforce pass/fail gate
│   │   └── Deploy-StaticSite.ps1      # Optional post-deploy verification helper
│   └── config/
│       ├── deployment_process.ocl     # Reference Octopus Config-as-Code process
│       └── variables.ocl              # Reference variable schema (sensitive + scoped)
└── docs/
    └── CICD_GUIDE.md              # Full architecture, API specs, security, setup & troubleshooting
```

## Quick Start (Local)

```bash
# 1. Install, unit-test, and build the React form (creates app/package-lock.json)
cd app && npm install && npm test && npm run build

# 2. Install Playwright and run the E2E test against local vite preview
cd ../e2e && npm install && npx playwright install chromium && npm run test:e2e:local

# 3. View the HTML report
npm run test:e2e:report
```

Commit both generated lockfiles (`app/package-lock.json` and `e2e/package-lock.json`) before pushing so GitHub Actions `npm ci` works deterministically.

## Full Implementation Guide

See **[docs/CICD_GUIDE.md](docs/CICD_GUIDE.md)** for the complete architecture diagram, Octopus Deploy setup, GitHub REST API contracts, secrets management, error handling, troubleshooting, and end-to-end verification steps.
