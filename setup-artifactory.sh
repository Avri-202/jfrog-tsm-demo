#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# setup-artifactory-v5.sh
# Builds the customer scenario on JFrog Artifactory with curl + REST API, then
# verifies it (positive + negative tests).
#
# Naming follows JFrog's 4-part convention:  <team>-<tech>-<maturity>-<locator>
#   here <team> is the customer/product (ORG), e.g.
#     acme-generic-dev-local        local repo (the one shared storage)
#     acme-maven-central-remote     Maven proxy of Maven Central
#     acme-generic-central-remote   Generic proxy of the same URL
#     acme-generic-virtual          the single URL (virtual repos drop maturity/locator)
#
#   export BASE_URL="https://<instance>.jfrog.io"     # bare host, no trailing slash
#   export ADMIN_TOKEN="<admin access token>"
#   export USER_PASSWORD="<strong password for demo users>"
#   ./setup-artifactory.sh            # create + verify
#   ./setup-artifactory.sh cleanup    # delete only the objects created here
#   ORG=skyline ./setup-artifactory.sh   # use another customer name
#   KEEP_TEST_FILES=1 ./setup-artifactory.sh   # keep the uploaded test files
#
# Re-runnable: existing objects are updated; test files get a unique name per run.
# ---------------------------------------------------------------------------
set -euo pipefail

: "${BASE_URL:?Set BASE_URL, e.g. https://trialxxxx.jfrog.io}"
: "${ADMIN_TOKEN:?Set ADMIN_TOKEN (admin access token)}"
: "${USER_PASSWORD:?Set USER_PASSWORD (password for the demo users)}"

ORG="${ORG:-acme}"
ART="$BASE_URL/artifactory"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

MAVEN_REMOTE="$ORG-maven-central-remote"
GENERIC_LOCAL="$ORG-generic-dev-local"
GENERIC_REMOTE="$ORG-generic-central-remote"
GENERIC_VIRTUAL="$ORG-generic-virtual"
MAVEN_URL="https://repo1.maven.org/maven2/"
TEAMS=(team-a team-b)          # also the top-level folder of each team in the local repo
SHARED="shared"                # the joint "shared folder"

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

# Permission-target body for a team path. $2 (optional) = extra user entries,
# e.g. "\"some-user\":[\"read\"]", used to test the manager flow.
team_perm() {
  local t="$1" extra="" 
  [[ -n "${2:-}" ]] && extra="\"users\":{$2},"
  printf '%s' "{\"name\":\"$ORG-generic-$t-perm\",\"repo\":{\"include-patterns\":[\"$t/**\"],\"exclude-patterns\":[],
    \"repositories\":[\"$GENERIC_LOCAL\"],
    \"actions\":{${extra}\"groups\":{\"$ORG-$t-devs\":[\"read\",\"write\",\"annotate\",\"delete\"],
                             \"$ORG-$t-managers\":[\"read\",\"write\",\"annotate\",\"delete\",\"manage\"]}}}}"
}
TMPU="$ORG-tmp-user"           # throwaway user for the manager test

# ---------- cleanup mode ----------------------------------------------------
if [[ "${1:-}" == "cleanup" ]]; then
  for t in "${TEAMS[@]}"; do
    for u in "$ORG-$t-manager" "$ORG-$t-dev1" "$ORG-$t-dev2"; do call DELETE "/artifactory/api/security/users/$u" >/dev/null || true; done
    call DELETE "/artifactory/api/security/groups/$ORG-$t-devs" >/dev/null || true
    call DELETE "/artifactory/api/security/groups/$ORG-$t-managers" >/dev/null || true
    call DELETE "/artifactory/api/v2/security/permissions/$ORG-generic-$t-perm" >/dev/null || true
  done
  for p in "$ORG-generic-shared-perm" "$ORG-remotes-perm"; do call DELETE "/artifactory/api/v2/security/permissions/$p" >/dev/null || true; done
  for r in "$GENERIC_VIRTUAL" "$GENERIC_LOCAL" "$GENERIC_REMOTE" "$MAVEN_REMOTE"; do
    call DELETE "/artifactory/api/repositories/$r" >/dev/null || true
  done
  call DELETE "/artifactory/api/security/users/$TMPU" >/dev/null || true
  echo "Cleanup done ($ORG- objects only)."; exit 0
fi

# ---------- 0. Security default ---------------------------------------------
# The built-in "readers" group is auto-joined by every new user and is granted
# read on ALL repos by the built-in "Anything" permission, which would silently
# undo the isolation. Turn auto-join off (platform-wide default).
echo "== 0. Security default =="
upsert "/artifactory/api/security/groups/readers" \
  "{\"description\":\"A group for read-only users\",\"autoJoin\":false,\"adminPrivileges\":false}"

# ---------- 1. Repositories --------------------------------------------------
echo "== 1. Repositories =="
upsert "/artifactory/api/repositories/$MAVEN_REMOTE" \
  "{\"key\":\"$MAVEN_REMOTE\",\"rclass\":\"remote\",\"packageType\":\"maven\",\"url\":\"$MAVEN_URL\"}"
upsert "/artifactory/api/repositories/$GENERIC_LOCAL" \
  "{\"key\":\"$GENERIC_LOCAL\",\"rclass\":\"local\",\"packageType\":\"generic\"}"
upsert "/artifactory/api/repositories/$GENERIC_REMOTE" \
  "{\"key\":\"$GENERIC_REMOTE\",\"rclass\":\"remote\",\"packageType\":\"generic\",\"url\":\"$MAVEN_URL\"}"
# Single URL: the Generic virtual aggregates the Generic local + Generic remote
# and deploys to the local repo.
upsert "/artifactory/api/repositories/$GENERIC_VIRTUAL" \
  "{\"key\":\"$GENERIC_VIRTUAL\",\"rclass\":\"virtual\",\"packageType\":\"generic\",
    \"repositories\":[\"$GENERIC_LOCAL\",\"$GENERIC_REMOTE\"],\"defaultDeploymentRepo\":\"$GENERIC_LOCAL\"}"

# ---------- 2. Groups and users (manager + 2 developers per team) -----------
echo "== 2. Groups and users =="
for t in "${TEAMS[@]}"; do
  upsert "/artifactory/api/security/groups/$ORG-$t-devs"     "{\"autoJoin\":false,\"adminPrivileges\":false}"
  upsert "/artifactory/api/security/groups/$ORG-$t-managers" "{\"autoJoin\":false,\"adminPrivileges\":false}"
  upsert "/artifactory/api/security/users/$ORG-$t-manager" \
    "{\"email\":\"$ORG-$t-manager@example.com\",\"password\":\"$USER_PASSWORD\",\"admin\":false,\"groups\":[\"$ORG-$t-managers\"]}"
  for d in dev1 dev2; do
    upsert "/artifactory/api/security/users/$ORG-$t-$d" \
      "{\"email\":\"$ORG-$t-$d@example.com\",\"password\":\"$USER_PASSWORD\",\"admin\":false,\"groups\":[\"$ORG-$t-devs\"]}"
  done
done

# A throwaway user with no groups, used only to test what a manager can do.
upsert "/artifactory/api/security/users/$TMPU" \
  "{\"email\":\"$TMPU@example.com\",\"password\":\"$USER_PASSWORD\",\"admin\":false,\"groups\":[]}"

# ---------- 3-6. Permission targets (path based isolation + shared folder) ---
# Permission targets cannot contain virtual repos; they are set on the local
# repo and apply to deployments made through the virtual repo as well.
echo "== Permissions =="
for t in "${TEAMS[@]}"; do
  perm "$ORG-generic-$t-perm" "$(team_perm "$t")"
done
# Shared folder: both teams read + deploy (no delete: nobody can overwrite or
# remove the other team's shared artifacts).
perm "$ORG-generic-shared-perm" \
  "{\"name\":\"$ORG-generic-shared-perm\",\"repo\":{\"include-patterns\":[\"$SHARED/**\"],\"exclude-patterns\":[],
    \"repositories\":[\"$GENERIC_LOCAL\"],
    \"actions\":{\"groups\":{\"$ORG-team-a-devs\":[\"read\",\"write\",\"annotate\"],\"$ORG-team-b-devs\":[\"read\",\"write\",\"annotate\"],
                             \"$ORG-team-a-managers\":[\"read\",\"write\"],\"$ORG-team-b-managers\":[\"read\",\"write\"]}}}}"
# Remotes: "write" is needed only so Artifactory can store downloads in the remote's cache.
perm "$ORG-remotes-perm" \
  "{\"name\":\"$ORG-remotes-perm\",\"repo\":{\"include-patterns\":[\"**\"],\"exclude-patterns\":[],
    \"repositories\":[\"$MAVEN_REMOTE\",\"$GENERIC_REMOTE\"],
    \"actions\":{\"groups\":{\"$ORG-team-a-devs\":[\"read\",\"write\"],\"$ORG-team-b-devs\":[\"read\",\"write\"],
                             \"$ORG-team-a-managers\":[\"read\",\"write\"],\"$ORG-team-b-managers\":[\"read\",\"write\"]}}}}"

# ---------- Verification -----------------------------------------------------
echo "== Verification =="
PW="$USER_PASSWORD"
A1="$ORG-team-a-dev1"; A2="$ORG-team-a-dev2"; B1="$ORG-team-b-dev1"
RUN="$(date +%s)"                       # unique file names, so re-runs never overwrite
JAR_PATH="junit/junit/4.13.2/junit-4.13.2.jar"
FILE_A="team-a/junit-$RUN.jar"; FILE_B="team-b/junit-$RUN.jar"; FILE_SHARED="$SHARED/junit-$RUN.jar"

# -L: the platform may answer larger downloads with a redirect (302)
check "team-a dev1 downloads from the Maven remote" "200" \
  "$(OUT="$TMP/junit.jar" http -L -u "$A1:$PW" "$ART/$MAVEN_REMOTE/$JAR_PATH")"
check "team-a dev1 uploads to team-a/ (single URL)" "201" \
  "$(http -u "$A1:$PW" -T "$TMP/junit.jar" "$ART/$GENERIC_VIRTUAL/$FILE_A")"
check "team-a dev2 fetches the team-a artifact" "200" \
  "$(http -L -u "$A2:$PW" "$ART/$GENERIC_VIRTUAL/$FILE_A")"

check "team-b dev1 cannot read team-a/" "401|403|404" \
  "$(http -L -u "$B1:$PW" "$ART/$GENERIC_VIRTUAL/$FILE_A")"
check "team-b dev1 cannot deploy to team-a/" "401|403|404" \
  "$(http -u "$B1:$PW" -T "$TMP/junit.jar" "$ART/$GENERIC_VIRTUAL/team-a/evil-$RUN.jar")"
check "anonymous cannot read team-a/" "401|403|404" \
  "$(http "$ART/$GENERIC_VIRTUAL/$FILE_A")"

check "team-a dev1 uploads to shared/" "201" \
  "$(http -u "$A1:$PW" -T "$TMP/junit.jar" "$ART/$GENERIC_VIRTUAL/$FILE_SHARED")"
check "team-b dev1 reads shared/" "200" \
  "$(http -L -u "$B1:$PW" "$ART/$GENERIC_VIRTUAL/$FILE_SHARED")"

check "team-b dev1 uploads to team-b/" "201" \
  "$(http -u "$B1:$PW" -T "$TMP/junit.jar" "$ART/$GENERIC_VIRTUAL/$FILE_B")"
check "team-a dev1 cannot read team-b/" "401|403|404" \
  "$(http -L -u "$A1:$PW" "$ART/$GENERIC_VIRTUAL/$FILE_B")"

# ---- Manager flow (requirement 2): a team manager, not an admin, changes who has access
MGR_A="$ORG-team-a-manager"; T="$TMPU"
mput() { # user permission-name json -> HTTP code
  curl -s -o "$TMP/resp" -w '%{http_code}' -u "$1:$PW" -X PUT \
    "$BASE_URL/artifactory/api/v2/security/permissions/$2" -H 'Content-Type: application/json' -d "$3"
}
check "new user cannot read team-a/ yet" "401|403|404" \
  "$(http -L -u "$T:$PW" "$ART/$GENERIC_VIRTUAL/$FILE_A")"
check "team-a manager adds that user to team-a's permission" "200|201|204" \
  "$(mput "$MGR_A" "$ORG-generic-team-a-perm" "$(team_perm team-a "\"$T\":[\"read\"]")")"
sleep 2
check "the added user can now read team-a/" "200" \
  "$(http -L -u "$T:$PW" "$ART/$GENERIC_VIRTUAL/$FILE_A")"
check "team-a manager removes that user again" "200|201|204" \
  "$(mput "$MGR_A" "$ORG-generic-team-a-perm" "$(team_perm team-a)")"
sleep 2
check "the removed user is refused again" "401|403|404" \
  "$(http -L -u "$T:$PW" "$ART/$GENERIC_VIRTUAL/$FILE_A")"
check "team-a manager cannot change team-b's permission" "401|403|404" \
  "$(mput "$MGR_A" "$ORG-generic-team-b-perm" "$(team_perm team-b "\"$T\":[\"read\"]")")"
# Safety net: restore both team permissions exactly as designed
for t in "${TEAMS[@]}"; do perm "$ORG-generic-$t-perm" "$(team_perm "$t")" >/dev/null; done

# Remove this run's test files (admin), unless KEEP_TEST_FILES=1
if [[ "${KEEP_TEST_FILES:-0}" != "1" ]]; then
  for f in "$FILE_A" "$FILE_B" "$FILE_SHARED"; do
    curl -s -o /dev/null -X DELETE -H "Authorization: Bearer $ADMIN_TOKEN" "$ART/$GENERIC_LOCAL/$f" || true
  done
fi

echo "== Result: $PASS passed, $FAIL failed =="
[[ $FAIL -eq 0 ]]
