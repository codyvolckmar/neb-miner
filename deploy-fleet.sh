#!/usr/bin/env bash
# deploy-fleet.sh — push neb-miner to every rented GPU pod over SSH, and control them all.
#
#   NEB_WALLET=neb1... ./deploy-fleet.sh deploy   [hosts.txt]   install + start on every pod
#   ./deploy-fleet.sh status   [hosts.txt]                       one line per pod
#   ./deploy-fleet.sh start|stop|restart|selftest [hosts.txt]
#   ./deploy-fleet.sh ssh <worker> [hosts.txt]                   open a shell on one pod
#
# hosts.txt, one pod per line:   <worker-name>  <user@host>  [port]
#   lium-5090-a   root@203.0.113.10   22041
#   lium-4090-b   root@198.51.100.7   30122
# Lines starting with # are ignored. The worker name is what the pool shows for that pod.
# Pods are handled in parallel; full per-pod output goes to ./fleet-logs/<worker>.log.
# No GitHub needed: miner-neb.sh is streamed from this directory over SSH.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
CMD="${1:-}"; shift || true
WORKER_ARG=""; [ "$CMD" = ssh ] && { WORKER_ARG="${1:-}"; shift || true; }
HOSTS="${1:-$HERE/hosts.txt}"
LOGS="$HERE/fleet-logs"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=20)
[ -n "${NEB_SSH_KEY:-}" ] && SSH_OPTS+=(-i "$NEB_SSH_KEY")

usage() { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
[ -n "$CMD" ] || usage 64
[ -f "$HOSTS" ] || { echo "hosts file not found: $HOSTS" >&2; exit 1; }
mkdir -p "$LOGS"

pods() { grep -v -E '^\s*(#|$)' "$HOSTS"; }
rsh()  { local tgt=$1 port=$2; shift 2; ssh "${SSH_OPTS[@]}" -p "$port" "$tgt" "$@"; }

c_ok=$'\033[1;32m' c_bad=$'\033[1;31m' c_warn=$'\033[1;33m' c_off=$'\033[0m'

one() {   # one <worker> <target> <port>
  local w=$1 tgt=$2 port=$3 log="$LOGS/$1.log" rc=0 q
  {
    echo "=== $(date -u '+%F %T')Z $CMD on $w ($tgt:$port)"
    case "$CMD" in
      deploy)
        q=$(printf 'NEB_WALLET=%q NEB_WORKER=%q %s' "$NEB_WALLET" "$w" "${NEB_POOLS:+NEB_POOLS=$(printf %q "$NEB_POOLS")}")
        # stream the panel + installer, then run the installer with NEB_MINER_SRC pointing at the copy
        rsh "$tgt" "$port" 'mkdir -p /tmp/neb-miner && cat > /tmp/neb-miner/miner-neb.sh' < "$HERE/miner-neb.sh" \
          && rsh "$tgt" "$port" 'cat > /tmp/neb-miner/install.sh' < "$HERE/install.sh" \
          && rsh "$tgt" "$port" "$q NEB_MINER_SRC=/tmp/neb-miner/miner-neb.sh bash /tmp/neb-miner/install.sh" ;;
      status)   rsh "$tgt" "$port" "neb-miner --status 3" ;;
      start)    rsh "$tgt" "$port" "neb-miner --start" ;;
      stop)     rsh "$tgt" "$port" "neb-miner --stop" ;;
      restart)  rsh "$tgt" "$port" "neb-miner --restart" ;;
      selftest) rsh "$tgt" "$port" "neb-miner --stop >/dev/null; neb-miner --selftest; neb-miner --start" ;;
      *) echo "unknown command: $CMD"; exit 64 ;;
    esac
  } > "$log" 2>&1 || rc=$?
  # one summary line per pod, from the log we just wrote
  local clean state hr sh
  clean=$(sed 's/\x1b\[[0-9;]*[a-zA-Z]//g' "$log")
  state=$(grep -oE 'NEB MINER (RUNNING|STOPPED|CRASH LOOPING)|started sup=[0-9]+|already running|^stopped|Preflight FAILED|CHECKSUM MISMATCH|Download failed' <<< "$clean" | tail -n1)
  hr=$(grep -m1 '^hashrate' <<< "$clean" | sed 's/^hashrate *//; s/ *(.*//')
  sh=$(grep -m1 '^shares' <<< "$clean" | sed 's/^shares *//; s/ | miner up.*//')
  local col=$c_ok; [ $rc -ne 0 ] && col=$c_bad; [[ "$state" == *CRASH* || "$state" == *STOPPED* ]] && col=$c_warn
  [[ "$state" == Preflight* || "$state" == CHECKSUM* || "$state" == Download* ]] && col=$c_bad
  [ $rc -eq 255 ] && state="SSH FAILED"
  printf '%s%-18s%s %-26s %-16s %s\n' "$col" "$w" "$c_off" "${state:-rc=$rc (see $log)}" "${hr:--}" "${sh:-}"
}

case "$CMD" in
  -h|--help) usage 0 ;;
  ssh)
    line=$(pods | awk -v w="$WORKER_ARG" '$1 == w' | head -n1)
    [ -n "$line" ] || { echo "no pod named '$WORKER_ARG' in $HOSTS" >&2; exit 1; }
    read -r _ tgt port <<< "$line"
    exec ssh "${SSH_OPTS[@]/BatchMode=yes/BatchMode=no}" -t -p "${port:-22}" "$tgt" ;;
  deploy)
    [[ "${NEB_WALLET:-}" == neb1* ]] || { echo "set NEB_WALLET=neb1... for deploy" >&2; exit 1; }
    for f in miner-neb.sh install.sh; do bash -n "$HERE/$f" || exit 1; done ;;
esac

printf '%-18s %-26s %-16s %s\n' WORKER STATE HASHRATE SHARES
while read -r w tgt port _; do
  one "$w" "$tgt" "${port:-22}" < /dev/null &   # ssh must not eat the host list
done < <(pods)
wait
echo "full output: $LOGS/<worker>.log"
