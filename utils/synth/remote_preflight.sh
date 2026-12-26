#!/usr/bin/env bash
# Remote preflight for DC/PT jobs: shared-mux SSH health, HOME, /project mount,
# LSF client, and remote load gate. Intended to fail fast as INFRA (rc=3)
# before taking a DC slot or running rsync/DC.
set -u
HOST=${DC_HOST:-${EDA_REMOTE_HOST:-}}
# On failed preflight close the shared mux master so no idle SSH channel lingers.
trap 'rc=$?; if [ "$rc" -ne 0 ]; then ssh -O exit "$HOST" >/dev/null 2>&1 || true; fi' EXIT
MAX_LOAD=${DC_PREFLIGHT_MAX_LOAD:-50000}
SSH_TIMEOUT=${DC_PREFLIGHT_CONNECT_TIMEOUT:-8}
TRIES=${DC_PREFLIGHT_TRIES:-2}
log(){ printf '[preflight] %s\n' "$*" >&2; }
case "$HOST" in
  ''|远端节点|localhost) log "INFRA FAIL bad host '$HOST'"; exit 3 ;;
esac
out=""
i=1
while [ "$i" -le "$TRIES" ]; do
  out=$(timeout $((SSH_TIMEOUT + 12)) ssh -o BatchMode=yes -o ConnectTimeout="$SSH_TIMEOUT" "$HOST" '
    printf "HOME=%s\n" "$HOME"
    test -d "${DC_REMOTE_DIR:-/project}" && echo PROJECT_OK
    source /eda_tools/bashrc_sample >/dev/null 2>&1
    command -v bjobs >/dev/null 2>&1 && echo BJOB_OK
    awk "{print \"LOAD=\" \$1}" /proc/loadavg 2>/dev/null
  ' 2>/dev/null) && [ -n "$out" ] && break
  out=""
  i=$((i + 1))
  [ "$i" -le "$TRIES" ] && sleep 2
done
[ -n "$out" ] || { log "INFRA FAIL ssh $HOST unreachable (shared mux; retries=$TRIES)"; exit 3; }
printf '%s\n' "$out" | grep -q '^HOME=/' || { log "INFRA FAIL cannot resolve remote HOME"; exit 3; }
printf '%s\n' "$out" | grep -q '^PROJECT_OK$' || { log "INFRA FAIL remote project mount missing on $HOST"; exit 3; }
printf '%s\n' "$out" | grep -q '^BJOB_OK$' || { log "INFRA FAIL bjobs unavailable on $HOST"; exit 3; }
load=$(printf '%s\n' "$out" | awk -F= '/^LOAD=/{print $2; exit}')
case "$load" in ''|*[!0-9.]*) load=0 ;; esac
if [ "${MAX_LOAD:-0}" != 0 ] && awk -v l="$load" -v m="$MAX_LOAD" 'BEGIN{exit !(l > m)}'; then
  log "INFRA FAIL remote load ${load} > ${MAX_LOAD} on $HOST (override DC_PREFLIGHT_MAX_LOAD=0)"
  exit 3
fi
log "OK host=$HOST home=$(printf '%s\n' "$out" | awk -F= '/^HOME=/{print $2; exit}') load=${load}"
exit 0
