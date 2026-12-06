#!/usr/bin/env bash
# Rotates the password, then proves: new password works, old password is REJECTED (auth failure, not a network error).
# Connects over the pod IP (TCP): local socket / 127.0.0.1 are trusted in the official image and would accept any password.
# Passwords go over stdin only; they are never printed or placed on a command line.
set -Eeuo pipefail
NS="${NS:-postgres}"; CLIENT=rot-client; FAILS=0; ATT=""
getpw() { kubectl -n "$NS" get secret postgres-secret -o jsonpath='{.data.POSTGRES_PASSWORD}' | base64 -d; }
ip()  { kubectl -n "$NS" get pod postgres-0 -o jsonpath='{.status.podIP}'; }
uid() { kubectl -n "$NS" get pod postgres-0 -o jsonpath='{.metadata.uid}' 2>/dev/null || true; }
cleanup() { kubectl -n "$NS" delete pod "$CLIENT" --ignore-not-found --wait=false >/dev/null 2>&1 || true; rm -f /tmp/rot.out /tmp/rot.err; }
trap cleanup EXIT
wait_new_pod() { local i u r; for i in $(seq 1 60); do u=$(uid)
  r=$(kubectl -n "$NS" get pod postgres-0 -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ -n "$u" ] && [ "$u" != "$1" ] && [ "$r" = True ] && return 0; sleep 5; done; return 1; }
attempt() { # sets ATT=ok | authfail | noconn  (retries only on connection-type errors)
  local i; for i in $(seq 1 12); do
    if printf '%s\n' "$1" | kubectl -n "$NS" exec -i "$CLIENT" -- sh -c \
      'read -r PGPASSWORD; export PGPASSWORD PGCONNECT_TIMEOUT=3; psql -h "$1" -U postgres -d appdb -tAc "SELECT count(*) FROM inventory"' _ "$(ip)" >/tmp/rot.out 2>/tmp/rot.err; then ATT=ok; return; fi
    if grep -q "password authentication failed" /tmp/rot.err; then ATT=authfail; return; fi
    sleep 5
  done; ATT=noconn; }
expect() { if [ "$2" = "$3" ]; then echo "  PASS $1"; else echo "  FAIL $1 (got $2, expected $3)"; [ -s /tmp/rot.err ] && echo "       last error: $(head -c 200 /tmp/rot.err)"; FAILS=$((FAILS+1)); fi; }
echo "rotation test $(date -u +%FT%TZ)"
kubectl -n "$NS" run "$CLIENT" --restart=Never --labels=postgres-access=true --image=postgres:16-alpine --command -- sleep 900 >/dev/null
kubectl -n "$NS" wait --for=condition=Ready pod/"$CLIENT" --timeout=120s >/dev/null
OLD="$(getpw)"; UID0="$(uid)"
echo "== 1. before rotation"
attempt "$OLD"; expect "current password works over TCP" "$ATT" ok
echo "== 2. rotate"; scripts/rotate-password.sh
wait_new_pod "$UID0" && echo "  new postgres-0 is Ready (UID changed)" || { echo "  FAIL new pod not Ready in time"; FAILS=$((FAILS+1)); }
NEW="$(getpw)"; [ "$NEW" != "$OLD" ] && r=changed || r=same; expect "Secret value changed" "$r" changed
echo "== 3. after rotation"
attempt "$NEW"; expect "new password works (authenticated query over TCP)" "$ATT" ok
[ "$ATT" = ok ] && echo "  rows seen with new password: $(cat /tmp/rot.out)"
attempt "$OLD"; expect "old password rejected (authentication failure)" "$ATT" authfail
unset OLD NEW
echo "== RESULT: $([ $FAILS -eq 0 ] && echo PASS || echo "FAIL ($FAILS)")"
[ $FAILS -eq 0 ]
