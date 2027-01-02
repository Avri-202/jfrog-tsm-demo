# Artifactory two-team setup

A single script that builds a small, realistic JFrog Artifactory setup for two teams sharing one repository, then proves it works with sixteen checks. It uses only `bash`, `curl` and the Artifactory REST API.

## The scenario

- One Maven remote repository (a proxy of Maven Central) and one Generic repository, shared by two teams.
- Each team has a manager, who can add and remove users on their team, and two developers.
- Developers download Maven artifacts through the remote, upload to the Generic repository, and fetch them back, all through a single URL.
- Each team can only see its own folder (`team-a/`, `team-b/`).
- A shared folder (`shared/`) is open to both teams.

## What the script creates

Names follow JFrog's `<team>-<tech>-<maturity>-<locator>` convention, with `acme` as a placeholder customer (change it with `ORG=`).

| Object | Name | Purpose |
| --- | --- | --- |
| Maven remote | `acme-maven-central-remote` | Proxy and cache of Maven Central |
| Generic local | `acme-generic-dev-local` | The one shared storage |
| Generic remote | `acme-generic-central-remote` | Generic proxy of the same URL |
| Generic virtual | `acme-generic-virtual` | The single URL for resolving and deploying |
| Groups | `acme-team-a-devs`, `acme-team-a-managers`, and the same for team b | Team membership |
| Users | `acme-team-a-manager`, `-dev1`, `-dev2`, and the same for team b | One manager and two developers per team |
| Permission targets | `acme-generic-team-a-perm`, `acme-generic-team-b-perm` | Each limited to its own `team-x/**` path |
| Permission target | `acme-generic-shared-perm` | `shared/**` for both teams, with no delete |
| Permission target | `acme-remotes-perm` | Read and write on the remotes |

## How isolation works

Isolation is path based. Both teams use the same repository, and a permission target gives each team's group rights on its own path only. Users get access through groups. Managers get the `manage` right on their team's permission target, so they can add and remove users without being platform admins.

Three details are worth knowing:

- **Permission targets cannot contain virtual repositories.** They are set on the local repository and still apply to reads and deployments made through the virtual URL.
- **Remote repositories need `write` on their cache.** The first download is stored in the cache as a deployment, so developers need read and write there.
- **The built-in `readers` group is a trap.** It is auto-joined by every new user, and the built-in `Anything` permission gives it read on every repository, which silently breaks isolation. The script turns auto-join off.

## Requirements

- `bash` and `curl`.
- An Artifactory instance and an admin access token.

## Run it locally

```bash
export BASE_URL="https://<instance>.jfrog.io"   # bare host, no trailing slash
export ADMIN_TOKEN="<admin access token>"
export USER_PASSWORD="<a strong password for the demo users>"

./setup-artifactory.sh            # create everything, then verify
./setup-artifactory.sh cleanup    # delete only the objects this script created
```

Optional settings:

```bash
ORG=skyline ./setup-artifactory.sh              # use another customer name
KEEP_TEST_FILES=1 ./setup-artifactory.sh        # keep the uploaded test files
```

The script is safe to run again: existing objects are updated, and the test files get a unique name on each run. It exits with a non-zero code if any check fails.

## Run it with GitHub Actions

1. In the repository, go to Settings → Secrets and variables → Actions, and add three secrets: `JFROG_BASE_URL`, `JFROG_ADMIN_TOKEN` and `DEMO_USER_PASSWORD`.
2. Add the workflow below as `.github/workflows/artifactory.yml`.
3. Open the Actions tab, choose the workflow, and click Run workflow. Pick `run` to create and verify, or `cleanup` to delete.

```yaml
name: Artifactory setup and verify
on:
  workflow_dispatch:
    inputs:
      action:
        description: "run = create + verify, cleanup = delete"
        type: choice
        options: [run, cleanup]
        default: run
jobs:
  setup:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: Run
        run: |
          chmod +x setup-artifactory.sh
          if [ "${{ inputs.action }}" = "cleanup" ]; then ./setup-artifactory.sh cleanup; else ./setup-artifactory.sh; fi
        env:
          BASE_URL: ${{ secrets.JFROG_BASE_URL }}
          ADMIN_TOKEN: ${{ secrets.JFROG_ADMIN_TOKEN }}
          USER_PASSWORD: ${{ secrets.DEMO_USER_PASSWORD }}
```

## The sixteen checks

| # | Who | Action | Expected |
| --- | --- | --- | --- |
| 1 | team A dev 1 | Download a JAR from the Maven remote | 200 |
| 2 | team A dev 1 | Upload to `team-a/` through the single URL | 201 |
| 3 | team A dev 2 | Fetch the uploaded file | 200 |
| 4 | team B dev 1 | Read `team-a/` | refused |
| 5 | team B dev 1 | Deploy to `team-a/` | refused |
| 6 | anonymous | Read `team-a/` | refused |
| 7 | team A dev 1 | Upload to `shared/` | 201 |
| 8 | team B dev 1 | Read `shared/` | 200 |
| 9 | team B dev 1 | Upload to `team-b/` | 201 |
| 10 | team A dev 1 | Read `team-b/` | refused |
| 11 | throwaway user (no groups) | Read `team-a/` | refused |
| 12 | team A manager | Add that user to team A's permission (API) | 200 |
| 13 | the added user | Read `team-a/` | 200 |
| 14 | team A manager | Remove that user again | 200 |
| 15 | the removed user | Read `team-a/` | refused |
| 16 | team A manager | Change team B's permission | refused |

"Refused" accepts 401, 403 or 404. In practice, reading another team's file returns 404, because the platform hides what a user may not see, and deploying returns 403.

## What the script does not test

- The manager flow runs through the REST API. The same flow in the UI was checked by hand, and it only takes effect after clicking Save.
- Whether a manager could widen their own team's path pattern through the API is not tested. In the UI the repositories and patterns are read-only for a manager.
- A manager can add any platform user to their own team, because the user picker lists everyone. Sync groups from your identity provider if you need tighter control.

## Security notes

- Nothing is hard-coded. The token and the password come from environment variables, or from GitHub secrets.
- Use a strong password for the demo users, and revoke the admin token when you are done.
- The demo users use `example.com` addresses.
- Run `cleanup` when you no longer need the objects.
