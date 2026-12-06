#!/usr/bin/env bash
# Restores a plain-SQL pg_dump into a SCRATCH database by default (restore_test), then compares
# per-table row counts + content hash with the live DB. Live DB is only touched with --into-live.
# Usage: restore.sh <backup.sql> [--into-live]     Env: NS POD SRC_DB SCRATCH_DB KEEP=1 (keep scratch DB)
set -Eeuo pipefail
NS="${NS:-postgres}"; POD="${POD:-postgres-0}"; SRC_DB="${SRC_DB:-appdb}"; SCRATCH_DB="${SCRATCH_DB:-restore_test}"
FILE="${1:?usage: restore.sh <backup.sql> [--into-live]}"; MODE="${2:-}"
[ -f "$FILE" ] || { echo "No such file: $FILE" >&2; exit 1; }
psqlx() { kubectl -n "$NS" exec -i "$POD" -- psql -U postgres -v ON_ERROR_STOP=1 "$@"; }
counts() { psqlx -d "$1" -At <<'SQL'
SELECT format('SELECT %L || '' rows='' || count(*) || '' md5='' || coalesce(md5(string_agg(t::text, '','' ORDER BY t::text)), ''-'') FROM %I.%I t', tablename, schemaname, tablename)
FROM pg_tables WHERE schemaname='public' ORDER BY tablename \gexec
SQL
}
if [ "$MODE" = "--into-live" ]; then
  read -r -p "This OVERWRITES objects in LIVE database '${SRC_DB}'. Type the database name to continue: " ans
  [ "$ans" = "$SRC_DB" ] || { echo "Aborted." >&2; exit 1; }
  psqlx -d "$SRC_DB" < "$FILE"; echo "Restore into live DB complete."; counts "$SRC_DB"; exit 0
fi
[ -z "$MODE" ] || { echo "unknown option: $MODE" >&2; exit 2; }
echo "Restoring $FILE into scratch database '$SCRATCH_DB' (live '$SRC_DB' is not touched)"
psqlx -d postgres -c "DROP DATABASE IF EXISTS \"$SCRATCH_DB\"" -c "CREATE DATABASE \"$SCRATCH_DB\"" >/dev/null
psqlx -d "$SCRATCH_DB" -q < "$FILE" >/dev/null
echo "== restored scratch DB ($SCRATCH_DB)"; counts "$SCRATCH_DB" | tee /tmp/restore-scratch.counts
echo "== live DB ($SRC_DB)";                  counts "$SRC_DB"      | tee /tmp/restore-live.counts
rc=0
if diff -q /tmp/restore-scratch.counts /tmp/restore-live.counts >/dev/null; then echo "RESULT: PASS (scratch matches live)"
else echo "RESULT: FAIL (differs; expected only if live data changed after the backup)"; rc=1; fi
if [ "${KEEP:-}" = 1 ]; then echo "scratch database kept"
else psqlx -d postgres -c "DROP DATABASE \"$SCRATCH_DB\"" >/dev/null; echo "scratch database dropped"; fi
exit $rc
