#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# setup-artifactory-v3.sh
# Builds the customer scenario on JFrog Artifactory with curl + REST API and
# verifies it (positive + negative tests). Objects use the "auto-" prefix.
#
#   export BASE_URL="https://<instance>.jfrog.io"     # no trailing slash
#   export ADMIN_TOKEN="<admin access token>"
#   export USER_PASSWORD="<strong password for demo users>"
#   ./setup-artifactory-v3.sh            # create + verify
#   ./setup-artifactory-v3.sh cleanup    # delete only the auto- objects
#   KEEP_TEST_FILES=1 ./setup-artifactory-v3.sh   # keep the uploaded test files
#
# Re-runnable: existing objects are updated; test files get a unique name per run.
# ---------------------------------------------------------------------------
set -euo pipefail

: "${BASE_URL:?Set BASE_URL, e.g. https://trialxxxx.jfrog.io}"
: "${ADMIN_TOKEN:?Set ADMIN_TOKEN (admin access token)}"
: "${USER_PASSWORD:?Set USER_PASSWORD (password for the demo users)}"

ART="$BASE_URL/artifactory"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

MAVEN_REMOTE="auto-maven-remote"
GENERIC_LOCAL="auto-generic-local"
GENERIC_REMOTE="auto-maven-central-generic"
GENERIC_VIRTUAL="auto-generic-virtual"
MAVEN_URL="https://repo1.maven.org/maven2/"
TEAMS=(auto-a auto-b)

# ---------- helpers ---------------------------------------------------------
call() { # method path [json] -> prints HTTP code; body saved in $TMP/resp
  curl -sS -o "$TMP/resp" -w '%{http_code}' -X "$1" "$BASE_URL$2" \
    -H "Authorization: Bearer $ADMIN_TOKEN" -H 'Content-Type: application/json' \
    ${3:+-d "$3"}
}
fail() { echo "FAILED  $1 (HTTP $2)"; cat "$TMP/resp"; echo; exit 1; }
upsert() { # repos, groups, users: PUT to create, POST to update if it exists
  local code; code=$(call PUT "$1" "$2")
  if [[ $code == 400 || $code == 409 ]]; then code=$(call POST "$1" "$2"); fi
  [[ $code =~ ^2 ]] || fail "$1" "$code"
  echo "OK      $1"
}
perm() { # permission targets (v2): create, or replace when it already exists
  local p="/artifactory/api/v2/security/permissions/$1" code
  code=$(call PUT "$p" "$2")
  if [[ $code == 400 || $code == 409 ]]; then call DELETE "$p" >/dev/null; code=$(call PUT "$p" "$2"); fi
  [[ $code =~ ^2 ]] || fail "$p" "$code"
  echo "OK      $p"
}
http() { curl -s -o "${OUT:-/dev/null}" -w '%{http_code}' "$@"; }
PASS=0; FAIL=0
check() { # description expected_regex actual
  if [[ $3 =~ ^($2)$ ]]; then echo "PASS    $1 ($3)"; PASS=$((PASS+1))
  else echo "FAIL    $1 (got $3, expected $2)"; FAIL=$((FAIL+1)); fi
}

# ---------- cleanup mode ----------------------------------------------------
if [[ "${1:-}" == "cleanup" ]]; then
  for t in "${TEAMS[@]}"; do
    for u in "$t-manager" "$t-dev1" "$t-dev2"; do call DELETE "/artifactory/api/security/users/$u" >/dev/null || true; done
    call DELETE "/artifactory/api/security/groups/$t" >/dev/null || true
    call DELETE "/artifactory/api/security/groups/$t-managers" >/dev/null || true
    call DELETE "/artifactory/api/v2/security/permissions/pt-$t" >/dev/null || true
  done
  for p in auto-pt-shared auto-pt-remotes; do call DELETE "/artifactory/api/v2/security/permissions/$p" >/dev/null || true; done
  for r in "$GENERIC_VIRTUAL" "$GENERIC_LOCAL" "$GENERIC_REMOTE" "$MAVEN_REMOTE"; do
    call DELETE "/artifactory/api/repositories/$r" >/dev/null || true
  done
  echo "Cleanup done (auto- objects only)."; exit 0
fi

# ---------- 1. Repositories --------------------------------------------------
echo "== 1. Repositories =="
upsert "/artifactory/api/repositories/$MAVEN_REMOTE" \
  "{\"key\":\"$MAVEN_REMOTE\",\"rclass\":\"remote\",\"packageType\":\"maven\",\"url\":\"$MAVEN_URL\"}"
upsert "/artifactory/api/repositories/$GENERIC_LOCAL" \
  "{\"key\":\"$GENERIC_LOCAL\",\"rclass\":\"local\",\"packageType\":\"generic\"}"
upsert "/artifactory/api/repositories/$GENERIC_REMOTE" \
  "{\"key\":\"$GENERIC_REMOTE\",\"rclass\":\"remote\",\"packageType\":\"generic\",\"url\":\"$MAVEN_URL\"}"
# A virtual repo cannot mix package types: the Generic virtual aggregates the
# Generic local + Generic remote and deploys to the local repo (single URL).
upsert "/artifactory/api/repositories/$GENERIC_VIRTUAL" \
  "{\"key\":\"$GENERIC_VIRTUAL\",\"rclass\":\"virtual\",\"packageType\":\"generic\",
    \"repositories\":[\"$GENERIC_LOCAL\",\"$GENERIC_REMOTE\"],\"defaultDeploymentRepo\":\"$GENERIC_LOCAL\"}"

# ---------- 2. Groups and users ----------------------------------------------
# Users get ONLY their team group. (The built-in "readers" group, auto-joined
# by default, would grant read on every repo through the "Anything" permission.)
echo "== 2. Groups and users =="
for t in "${TEAMS[@]}"; do
  upsert "/artifactory/api/security/groups/$t"          "{\"autoJoin\":false,\"adminPrivileges\":false}"
  upsert "/artifactory/api/security/groups/$t-managers" "{\"autoJoin\":false,\"adminPrivileges\":false}"
  upsert "/artifactory/api/security/users/$t-manager" \
    "{\"email\":\"$t-manager@example.com\",\"password\":\"$USER_PASSWORD\",\"admin\":false,\"groups\":[\"$t-managers\"]}"
  for d in dev1 dev2; do
    upsert "/artifactory/api/security/users/$t-$d" \
      "{\"email\":\"$t-$d@example.com\",\"password\":\"$USER_PASSWORD\",\"admin\":false,\"groups\":[\"$t\"]}"
  done
done

# ---------- 3-6. Permission targets (path based isolation + shared folder) ---
# Permission targets cannot contain virtual repos; they are set on the local
# repo and apply to deployments made through the virtual repo as well.
echo "== Permissions =="
for t in "${TEAMS[@]}"; do
  perm "pt-$t" \
    "{\"name\":\"pt-$t\",\"repo\":{\"include-patterns\":[\"$t/**\"],\"exclude-patterns\":[],
      \"repositories\":[\"$GENERIC_LOCAL\"],
      \"actions\":{\"groups\":{\"$t\":[\"read\",\"write\",\"annotate\",\"delete\"],
                               \"$t-managers\":[\"read\",\"write\",\"annotate\",\"delete\",\"manage\"]}}}}"
done
# Shared folder: both teams read + deploy (no delete: nobody can overwrite or
# remove the other team's shared artifacts).
perm "auto-pt-shared" \
  "{\"name\":\"auto-pt-shared\",\"repo\":{\"include-patterns\":[\"shared/**\"],\"exclude-patterns\":[],
    \"repositories\":[\"$GENERIC_LOCAL\"],
    \"actions\":{\"groups\":{\"auto-a\":[\"read\",\"write\",\"annotate\"],\"auto-b\":[\"read\",\"write\",\"annotate\"],
                             \"auto-a-managers\":[\"read\",\"write\"],\"auto-b-managers\":[\"read\",\"write\"]}}}}"
# Remotes: "write" is needed only so Artifactory can store downloads in the cache.
perm "auto-pt-remotes" \
  "{\"name\":\"auto-pt-remotes\",\"repo\":{\"include-patterns\":[\"**\"],\"exclude-patterns\":[],
    \"repositories\":[\"$MAVEN_REMOTE\",\"$GENERIC_REMOTE\"],
    \"actions\":{\"groups\":{\"auto-a\":[\"read\",\"write\"],\"auto-b\":[\"read\",\"write\"],
                             \"auto-a-managers\":[\"read\",\"write\"],\"auto-b-managers\":[\"read\",\"write\"]}}}}"

# ---------- Verification -----------------------------------------------------
echo "== Verification =="
PW="$USER_PASSWORD"
RUN="$(date +%s)"                       # unique file names, so re-runs never overwrite
JAR_PATH="junit/junit/4.13.2/junit-4.13.2.jar"
FILE_A="auto-a/junit-$RUN.jar"; FILE_SHARED="shared/junit-$RUN.jar"

# -L: Maven Central / Artifactory may answer with a redirect (302)
check "auto-a-dev1 downloads from Maven remote" "200" \
  "$(OUT="$TMP/junit.jar" http -L -u "auto-a-dev1:$PW" "$ART/$MAVEN_REMOTE/$JAR_PATH")"
check "auto-a-dev1 uploads to auto-a/ (single URL)" "201" \
  "$(http -u "auto-a-dev1:$PW" -T "$TMP/junit.jar" "$ART/$GENERIC_VIRTUAL/$FILE_A")"
check "auto-a-dev2 fetches the team-a artifact" "200" \
  "$(http -L -u "auto-a-dev2:$PW" "$ART/$GENERIC_VIRTUAL/$FILE_A")"

check "auto-b-dev1 cannot read auto-a/" "401|403|404" \
  "$(http -L -u "auto-b-dev1:$PW" "$ART/$GENERIC_VIRTUAL/$FILE_A")"
check "auto-b-dev1 cannot deploy to auto-a/" "401|403|404" \
  "$(http -u "auto-b-dev1:$PW" -T "$TMP/junit.jar" "$ART/$GENERIC_VIRTUAL/auto-a/evil-$RUN.jar")"
check "anonymous cannot read auto-a/" "401|403|404" \
  "$(http "$ART/$GENERIC_VIRTUAL/$FILE_A")"

check "auto-a-dev1 uploads to shared/" "201" \
  "$(http -u "auto-a-dev1:$PW" -T "$TMP/junit.jar" "$ART/$GENERIC_VIRTUAL/$FILE_SHARED")"
check "auto-b-dev1 reads shared/" "200" \
  "$(http -L -u "auto-b-dev1:$PW" "$ART/$GENERIC_VIRTUAL/$FILE_SHARED")"

# Remove this run's test files (admin), unless KEEP_TEST_FILES=1
if [[ "${KEEP_TEST_FILES:-0}" != "1" ]]; then
  for f in "$FILE_A" "$FILE_SHARED"; do
    curl -s -o /dev/null -X DELETE -H "Authorization: Bearer $ADMIN_TOKEN" "$ART/$GENERIC_LOCAL/$f" || true
  done
fi

echo "== Result: $PASS passed, $FAIL failed =="
[[ $FAIL -eq 0 ]]
