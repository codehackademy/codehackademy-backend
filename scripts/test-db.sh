#!/usr/bin/env bash
# Runs migrations + RLS tests against a throwaway local PostgreSQL 16 cluster (no Supabase required).
set -euo pipefail
PGBIN=${PGBIN:-/usr/lib/postgresql/16/bin}
DIR=$(mktemp -d "${TMPDIR:-/tmp}/chk-pg.XXXXXX"); PORT=${PGPORT:-54329}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
run() { if [ "$(id -u)" = 0 ]; then chown postgres "$DIR"; runuser -u postgres -- "$@"; else "$@"; fi; }
cleanup() { run "$PGBIN/pg_ctl" -D "$DIR/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT
run "$PGBIN/initdb" -D "$DIR/data" -U postgres -A trust >/dev/null
run "$PGBIN/pg_ctl" -D "$DIR/data" -o "-h '' -p $PORT -k $DIR" -l "$DIR/pg.log" -w start >/dev/null
PSQL=("$PGBIN/psql" -h "$DIR" -p "$PORT" -U postgres -v ON_ERROR_STOP=1 -q -X)
run "${PSQL[@]}" -d postgres -c "create database chk_test" >/dev/null
q() { run "${PSQL[@]}" -d chk_test "$@"; }
q -f "$ROOT/tests/db/00_supabase_stub.sql"
if [[ "${REAL_PGMQ:-0}" != "1" ]]; then q -f "$ROOT/tests/db/01_pgmq_stub.sql"; fi
for f in "$ROOT"/supabase/migrations/*.sql; do echo "migrate: $(basename "$f")"; q -f "$f"; done
for t in "$ROOT"/tests/db/*.test.sql; do
  echo "== $(basename "$t")"
  q -f "$t" 2>&1 | sed -E 's/^psql:[^ ]+ //' | grep -E "ok - |FAIL|ERROR|PASSED"
done
# Overlap two actual psql sessions on one student/task in this disposable cluster.
q -f "$ROOT/tests/db/95_race.sql" >/dev/null
q -Atc "select test.race_submit()" >"$DIR/first" & one=$!
q -Atc "select test.race_submit()" >"$DIR/second" & two=$!
wait "$one"
wait "$two"
test "$(sort "$DIR/first" "$DIR/second")" = $'accepted\nconflict'
q -c "select test.eq((select count(*) from public.evaluations),1::bigint,'two sessions create one evaluation')"
q -c "select test.eq((select count(*) from public.submissions where task_id=(select task from test.race_inputs)),1::bigint,'one permanent submission')"

# Race finalization of the same signed receipt and lease. Exactly one writer can win.
q -f "$ROOT/tests/db/97_report_race.sql" >/dev/null
q -Atc "select test.race_settle()" >"$DIR/report1" & one=$!
q -Atc "select test.race_settle()" >"$DIR/report2" & two=$!
wait "$one"
wait "$two"
test "$(sort "$DIR/report1" "$DIR/report2")" = $'completed\nstale'
q -c "select test.eq((select count(*) from public.arbiter_completions where processed_at is not null),1::bigint,'one finalized report')"
q -c "select test.eq((select final_score from public.task_scores where task_id=(select task from test.race_inputs)),75::numeric,'one current mark')"

# Continue the race fixture with signed completions and committed score readbacks.
if [[ "${VERIFY_INTEGRATION:-0}" == "1" ]]; then
  G_TEST_SOCKET="$DIR" G_PORT="$PORT" G_PGBIN="$PGBIN" \
    node --experimental-strip-types "$ROOT/tests/integration/flow.mjs" --disposable-pg
fi
