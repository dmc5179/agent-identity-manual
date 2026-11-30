#!/usr/bin/env bash
# tests/test-verify-mlflow.sh - offline check for verify.sh's mlflow pod readiness logic
# (check_mlflow_pods). The old check counted every mlflow pod in redhat-ods-applications, so
# the completed database-migration Job pod (READY 0/1, STATUS Completed) made verify.sh print
# "an mlflow pod is not Ready" while the server and UI were Running. The function must skip
# Succeeded/Completed pods and Job-owned pods, count only Running pods, and fail only when a
# non-Job pod is not Ready or none is Running.
#
#   ./tests/test-verify-mlflow.sh
#
# It extracts check_mlflow_pods from verify.sh and feeds it `oc get pods --no-headers` table
# lines; no cluster and no oc are needed.
set -u
cd "$(dirname "$0")/.." || exit 1

fn="${TMPDIR:-/tmp}/check_mlflow_pods.$$.sh"
sed -n '/^check_mlflow_pods()/,/^}/p' verify.sh > "$fn"
if [ ! -s "$fn" ]; then echo "FAIL: could not extract check_mlflow_pods from verify.sh"; exit 1; fi
# shellcheck disable=SC2329
ok()  { printf 'RESULT=ok   %s\n' "$*"; }
# shellcheck disable=SC2329
bad() { printf 'RESULT=fail %s\n' "$*"; }
# shellcheck disable=SC1090
. "$fn"
rm -f "$fn"

fails=0
assert_case() { # assert_case <ok|fail> <description> <job-pod-names> <pod table lines>
  local want="$1" desc="$2" jobpods="$3" pods="$4" out
  out=$(printf '%s\n' "$pods" | check_mlflow_pods "$jobpods")
  if [[ "$out" == "RESULT=$want"* ]]; then
    printf 'PASS %s\n     %s\n' "$desc" "$out"
  else
    printf 'FAIL %s\n     expected a %s result, got: %s\n' "$desc" "$want" "$out"
    fails=$((fails + 1))
  fi
}

# Acceptance case 1: server + UI Running and Ready, migration Job pod Completed -> OK
assert_case ok "server 2/2 + UI 1/1 Running, migration Job pod Completed" "" \
  'mlflow-58676c5549-qcsnt 2/2 Running 2
mlflow-mg-3140-g1-9wf48 0/1 Completed 0
mlflow-ui-8448757f4b-mn2td 1/1 Running 1'

# Acceptance case 2: server not Ready -> failure
assert_case fail "server 1/2 Running is not Ready" "" \
  'mlflow-58676c5549-qcsnt 1/2 Running 0'

# A Job-owned pod is skipped even while it is still Running.
assert_case ok "migration Job pod 0/1 Running but Job-owned -> skipped" "mlflow-mg-3140-g1-9wf48" \
  'mlflow-58676c5549-qcsnt 2/2 Running 2
mlflow-mg-3140-g1-9wf48 0/1 Running 0'

# Nothing Running -> failure.
assert_case fail "only a Completed pod -> none Running" "" \
  'mlflow-mg-3140-g1-9wf48 0/1 Completed 0'

# Live `oc get pods` table carries a trailing AGE column.
assert_case ok "5-column oc output (with AGE)" "" \
  'mlflow-58676c5549-qcsnt 2/2 Running 2 3h22m
mlflow-ui-8448757f4b-mn2td 1/1 Running 1 3h22m'

if [ "$fails" -eq 0 ]; then
  echo "all mlflow pod checks passed"
  exit 0
else
  echo "$fails case(s) failed" >&2
  exit 1
fi
