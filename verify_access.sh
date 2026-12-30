#!/usr/bin/env bash
set -euo pipefail

: "${JFROG_URL:?Set JFROG_URL}"
: "${DEV_A1_PASS:?Set DEV_A1_PASS}"
: "${DEV_B1_PASS:?Set DEV_B1_PASS}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "team-a secret" > "$TMP_DIR/a-file.txt"
echo "shared config" > "$TMP_DIR/shared-file.txt"
echo "team-b secret" > "$TMP_DIR/b-file.txt"

FAILURES=0

check() {
  local name="$1"
  local expected="$2"
  local actual="$3"

  if [[ "$actual" == "$expected" ]]; then
    echo "PASS: $name (HTTP $actual)"
  else
    echo "FAIL: $name (expected HTTP $expected, got HTTP $actual)"
    FAILURES=$((FAILURES + 1))
  fi
}

# 1. Team A upload + Shared upload
code=$(curl -sS -o /dev/null -w "%{http_code}" -u "dev-a1:${DEV_A1_PASS}" -T "$TMP_DIR/a-file.txt" \
  "${JFROG_URL}/generic-virtual/team-a/a-file.txt")
check "Team A upload to team-a/" "201" "$code"

code=$(curl -sS -o /dev/null -w "%{http_code}" -u "dev-a1:${DEV_A1_PASS}" -T "$TMP_DIR/shared-file.txt" \
  "${JFROG_URL}/generic-virtual/shared/shared-file.txt")
check "Team A upload to shared/" "201" "$code"

# 2. Isolation: Team B tries to read Team A's file (expects 404 due to Hide Existence)
code=$(curl -sS -o /dev/null -w "%{http_code}" -u "dev-b1:${DEV_B1_PASS}" \
  "${JFROG_URL}/generic-virtual/team-a/a-file.txt")
check "Team B blocked from team-a/ (Hide Existence)" "404" "$code"

# 3. Shared access: Team B reads shared/
code=$(curl -sS -o /dev/null -w "%{http_code}" -u "dev-b1:${DEV_B1_PASS}" \
  "${JFROG_URL}/generic-virtual/shared/shared-file.txt")
check "Team B reads shared/" "200" "$code"

# 4. Reverse isolation: Team B uploads, Team A blocked
code=$(curl -sS -o /dev/null -w "%{http_code}" -u "dev-b1:${DEV_B1_PASS}" -T "$TMP_DIR/b-file.txt" \
  "${JFROG_URL}/generic-virtual/team-b/b-file.txt")
check "Team B upload to team-b/" "201" "$code"

code=$(curl -sS -o /dev/null -w "%{http_code}" -u "dev-a1:${DEV_A1_PASS}" \
  "${JFROG_URL}/generic-virtual/team-b/b-file.txt")
check "Team A blocked from team-b/ (Hide Existence)" "404" "$code"

# 5. Maven proxy & caching
code=$(curl -sS -I -o /dev/null -w "%{http_code}" -u "dev-a1:${DEV_A1_PASS}" \
  "${JFROG_URL}/maven-virtual/org/apache/commons/commons-lang3/3.14.0/commons-lang3-3.14.0.pom")
check "Maven virtual proxy to Maven Central" "200" "$code"

if [[ "$FAILURES" -gt 0 ]]; then
  echo ""
  echo "Verification failed with $FAILURES error(s)."
  exit 1
fi

echo ""
echo "All verification checks passed."
