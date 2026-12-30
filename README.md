# JFrog Artifactory Multi-Team RBAC & Maven Proxy Demo

This repository contains automated verification checks for a multi-team JFrog Artifactory setup featuring **single-URL virtual repositories**, **strict team isolation**, **shared artifact access**, and **delegated team management**.

## Architecture Overview

- **Repositories**
  - `maven-remote` → proxies Maven Central (`https://repo1.maven.org/maven2`)
  - `maven-virtual` → single URL for Maven resolution (includes `maven-remote`)
  - `generic-local` → stores team and shared generic artifacts
  - `generic-virtual` → single URL for generic upload/download (Default Deployment Repository: `generic-local`)
- **Groups & Users**
  - Team A: `team-a-devs` (`dev-a1`, `dev-a2`), `team-a-managers` (`manager-a`)
  - Team B: `team-b-devs` (`dev-b1`, `dev-b2`), `team-b-managers` (`manager-b`)
- **Global Security**
  - `Hide Existence of Unauthorized Resources` enabled so unauthorized reads return `404 Not Found` instead of `403 Forbidden`.

## Key Design Decisions

1. **Permissions on Virtual Repositories:** Artifactory does not allow assigning permissions directly to virtual repositories. Permissions are applied to the underlying local and remote repositories (`generic-local`, `maven-remote`), and the virtual repositories enforce them automatically.
2. **Managers vs. Devs Split:**
   - `perm-maven-access` (`maven-remote`): Both devs and managers share read/cache permissions (`Read`, `Annotate`, `Deploy/Cache`) because Maven acts as a shared proxy.
   - `perm-generic-team-a` / `perm-generic-team-b` (`generic-local`): Devs receive `Read`, `Annotate`, `Deploy/Cache`, and `Delete/Overwrite` on their team path (`team-a/**` or `team-b/**`) plus `shared/**`. Managers receive those same four permissions **plus `Manage`**, allowing them to add or remove users/groups inside their team's Permission Target without global Platform Admin access.

## Verification Matrix

| # | Test | User | Endpoint | Expected | Result |
|---|---|---|---|---|---|
| 1 | Team A + Shared upload | `dev-a1` | `generic-virtual/team-a/` & `shared/` | `201` | Pass |
| 2 | Team B reads Team A | `dev-b1` | `generic-virtual/team-a/a-file.txt` | `404` | Pass |
| 3 | Team B reads Shared | `dev-b1` | `generic-virtual/shared/shared-file.txt` | `200` | Pass |
| 4 | Reverse isolation | `dev-b1` / `dev-a1` | `generic-virtual/team-b/b-file.txt` | `201` / `404` | Pass |
| 5 | Maven proxy & cache | `dev-a1` | `maven-virtual/.../commons-lang3-3.14.0.pom` | `200` | Pass |

## Running via GitHub Actions

1. Add the following repository secrets under **Settings → Secrets and variables → Actions**:
   - `JFROG_URL` (`https://<your-instance>.jfrog.io/artifactory`)
   - `DEV_A1_PASS`
   - `DEV_B1_PASS`
2. Go to the **Actions** tab → **Verify JFrog Artifactory Access** → **Run workflow**.
