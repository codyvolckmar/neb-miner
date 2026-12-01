#!/usr/bin/env bash
# neb-miner — control panel for mining NEB (Neural Engine Byte) with suprminer on NVIDIA GPUs.
# Interactive (whiptail) or headless:
#   --status --start --stop --restart --install --preflight --selftest --autostart on|off
# Built for rented GPU pods (Lium, Vast, RunPod): runs as root in a container, needs no
# systemd and no procps, and survives SSH logout.
set -uo pipefail

APP_TITLE="NEB MINER"
VERSION="1.9.68"
DIR="${NEB_MINER_DIR:-/opt/neb}"
CONF="$DIR/miner.conf"
PIDFILE="$DIR/supervisor.pid"
LANES="$DIR/lanes"            # written by the supervisor: <lane> <gpu|all> <api port> <user>
LOGFILE="$DIR/miner.log"
SUPOUT="$DIR/supervisor.out"
SUPERVISOR="$DIR/supervisor.sh"
BIN="$DIR/suprminer-neptune"
DATASET="$DIR/neb-datasets.bin"
REL="https://github.com/ocminer/suprminer/releases/download/v$VERSION"
TARBALL="suprminer-$VERSION-linux-x86_64.tar.gz"
SHA="eb3db7c8a73622802ac443c243c11afeb559b01830786eafd47e14374332fba7"
DATASET_SHA="57e22a4b8aacecb2ebae62f76307ddccb04198ed5c4ba15c1dee90ca7a7c2174"

# ---------- defaults (overridden by miner.conf) ----------
# Pools are tried in order. The supervisor fails over on a dead connection or stalled shares,
# and returns to the primary after FAILBACK seconds.
POOLS="${NEB_POOLS:-stratum+ssl://neb.suprnova.cc:7806,stratum+ssl://stratum-apac.suprnova.cc:7806,stratum+tcp://neb.cryo-pool.com:5557}"
WALLET="${NEB_WALLET:-}"      # neb1... address (optionally neb1....worker)
WORKER="${NEB_WORKER:-$(hostname -s 2>/dev/null | tr -c 'A-Za-z0-9_\n-' '_' | cut -c1-32)}"
DEVICES=""                    # e.g. "0,1,3" - blank = all GPUs
EXTRA=""                      # extra suprminer flags, e.g. --power-limit 450
API_PORT="4068"
PER_GPU="1"                   # 1 = one miner process + pool worker per GPU (name_gpu0, name_gpu1, ...)
STALL="900"                   # restart + next pool if no new accepted share for this many seconds (0 = off)
FAILBACK="1800"               # seconds on a backup pool before retrying the primary (0 = never)

READONLY=0
case "${1:-}" in --status|--preflight|-h|--help) READONLY=1 ;; esac
if [ -d "$DIR" ] || mkdir -p "$DIR" 2>/dev/null; then :; elif (( ! READONLY )); then
  echo "Cannot create $DIR (run as root, or set NEB_MINER_DIR=\$HOME/neb)" >&2; exit 1
fi
# shellcheck disable=SC1090
[ -f "$CONF" ] && . "$CONF"
save_conf() {
  {
    echo "# neb-miner config - edit via the menu, or directly here"
    printf 'POOLS=%q\nWALLET=%q\nWORKER=%q\nDEVICES=%q\nPER_GPU=%q\nEXTRA=%q\nAPI_PORT=%q\nSTALL=%q\nFAILBACK=%q\n' \
      "$POOLS" "$WALLET" "$WORKER" "$DEVICES" "$PER_GPU" "$EXTRA" "$API_PORT" "$STALL" "$FAILBACK"
  } > "$CONF"
}
# Explicit env vars win over an existing miner.conf, so a fleet redeploy can change wallet/worker/pools.
_envset=0
[ -n "${NEB_WALLET:-}" ] && [ "$NEB_WALLET" != "$WALLET" ] && { WALLET=$NEB_WALLET; _envset=1; }
[ -n "${NEB_WORKER:-}" ] && [ "$NEB_WORKER" != "$WORKER" ] && { WORKER=$NEB_WORKER; _envset=1; }
[ -n "${NEB_PER_GPU:-}" ] && [ "$NEB_PER_GPU" != "$PER_GPU" ] && { PER_GPU=$NEB_PER_GPU; _envset=1; }
[ -n "${NEB_POOLS:-}" ]  && [ "$NEB_POOLS" != "$POOLS" ]   && { POOLS=$NEB_POOLS; _envset=1; }
(( READONLY )) || { [ -f "$CONF" ] && (( ! _envset )); } || save_conf

# ---------- helpers ----------
strip_ansi() { sed -u 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/\r//g'; }
size_h() { [ -s "$1" ] && du -h "$1" | cut -f1 || echo empty; }
pretty_time() {
  local t=${1:-0} d h m
  d=$((t/86400)); h=$((t%86400/3600)); m=$((t%3600/60))
  (( d )) && { printf '%dd%dh' "$d" "$h"; return; }
  (( h )) && { printf '%dh%dm' "$h" "$m"; return; }
  printf '%dm%ds' "$m" "$((t%60))"
}
user_string() { [[ "$WALLET" == *.* ]] && echo "$WALLET" || echo "$WALLET.${WORKER:-rig}"; }

# Process helpers read /proc directly: slim container images often ship without procps.
pid_alive() { [ -n "${1:-}" ] && [ -d "/proc/$1" ] && kill -0 "$1" 2>/dev/null; }
pid_cmd()   { tr '\0' ' ' 2>/dev/null < "/proc/$1/cmdline"; }
pids_like() { local p c; for p in /proc/[0-9]*; do c=$(pid_cmd "${p#/proc/}") || continue; [[ "$c" == *"$1"* ]] && printf '%s ' "${p#/proc/}"; done; }
pid_age() {   # seconds since the process started
  # Containers (lxcfs) often fake /proc/uptime while /proc/PID/stat counts from host boot, so the
  # jiffies maths can go negative. Prefer the start time we recorded, then the /proc entry's ctime.
  local t now; now=$(date +%s)
  if [ "$1" = "$(cat "$PIDFILE" 2>/dev/null)" ] && t=$(cat "$DIR/supervisor.started" 2>/dev/null) && [[ "$t" =~ ^[0-9]+$ ]]; then
    echo $(( now - t )); return
  fi
  t=$(stat -c %Z "/proc/$1" 2>/dev/null) && [[ "$t" =~ ^[0-9]+$ ]] && (( t <= now )) && { echo $(( now - t )); return; }
  local st hz up; hz=$(getconf CLK_TCK 2>/dev/null || echo 100)
  st=$(awk '{print $22}' "/proc/$1/stat" 2>/dev/null) || return 1
  up=$(cut -d. -f1 /proc/uptime); t=$(( up - st / hz )); (( t < 0 )) && t=0; echo "$t"
}

# ---------- miner API (ccminer text protocol on 127.0.0.1:API_PORT) ----------
api() {   # api <command> [port]  - ccminer-style replies end with a NUL byte: strip it
  local r; r=$(timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/${2:-$API_PORT} && printf '%s' '$1' >&3 && cat <&3" 2>/dev/null | tr -d '\0')
  [ -n "$r" ] && printf '%s\n' "$r"
}
kv()  { tr ';|' '\n\n' | sed -n "s/^$1=//p" | head -n1; }
fmt_khs() {   # kH/s float -> human hashrate
  awk -v k="${1:-0}" 'BEGIN { h = k * 1000; split("H/s kH/s MH/s GH/s TH/s", u, " "); i = 1
    while (h >= 1000 && i < 5) { h /= 1000; i++ } printf "%.2f %s", h, u[i] }'
}
api_totals() {   # api_totals [port] -> "khs acc rej uptime"  (or nothing if the API is down)
  local s; s=$(api summary "${1:-}") || return 1; [ -n "$s" ] || return 1
  printf '%s %s %s %s\n' "$(kv KHS <<< "$s")" "$(kv ACC <<< "$s")" "$(kv REJ <<< "$s")" "$(kv UPTIME <<< "$s")"
}
api_rows() {     # api_rows [port] [label] - one line per GPU from the 'threads' command
  local t e g card temp pw khs acc rej; t=$(api threads "${1:-}") || return 1
  while IFS= read -r e; do
    [[ "$e" == *GPU=* ]] || continue
    g=$(kv GPU <<< "$e"); card=$(kv CARD <<< "$e"); card=${card#NVIDIA }; card=${card#GeForce }; temp=$(kv TEMP <<< "$e")
    pw=$(kv POWER <<< "$e"); khs=$(kv KHS <<< "$e"); acc=$(kv ACC <<< "$e"); rej=$(kv REJ <<< "$e")
    [[ "$pw" =~ ^[0-9]+$ ]] && (( pw > 2000 )) && pw=$(( pw / 1000 ))   # ccminer reports mW
    [ -n "${2:-}" ] && g=$2
    printf 'GPU%-2s %-16.16s %13s %5sC %4sW  acc %-5s rej %s%s\n' "$g" "${card:-?}" "$(fmt_khs "$khs")" \
      "${temp:-?}" "${pw:-?}" "${acc:-?}" "${rej:-?}" \
      "$(awk -v k="${khs:-0}" 'BEGIN { if (k + 0 <= 0) print "  <-- NOT HASHING" }')"
  done < <(tr '|' '\n' <<< "$t")
}

log_events() {   # recent log lines, minus the startup banner
  tail -n 400 "$LOGFILE" 2>/dev/null | strip_ansi | grep -E '^\[[0-9]{4}-|^Error' | tail -n "$1" \
    | cut -c1-$(( BOX_W - 8 )) | grep . || echo "  (none)"
}
last_error() {
  [ -f "$LOGFILE" ] || return 0
  tail -n 80 "$LOGFILE" | strip_ansi | grep -i -E 'error|fail|cannot|denied|refused|mismatch|no compatible|stall' \
    | tail -n 1 | cut -c1-110
}

BOX_H=22 BOX_W=78
box_fit() {
  local l c
  l=$(tput lines 2>/dev/null || echo 24); c=$(tput cols 2>/dev/null || echo 80)
  BOX_H=$(( l - 4 )); (( BOX_H < 8 )) && BOX_H=8; (( BOX_H > 28 )) && BOX_H=28
  BOX_W=$(( c - 4 )); (( BOX_W < 40 )) && BOX_W=40; (( BOX_W > 110 )) && BOX_W=110
}
msg()   { box_fit; whiptail --title "$APP_TITLE" --backtitle "$DIR" --msgbox "$1" "$BOX_H" "$BOX_W"; }
err()   { box_fit; whiptail --title "$APP_TITLE - ERROR" --backtitle "$DIR" --msgbox "$1" "$BOX_H" "$BOX_W"; }
ask()   {
  local h; h=$(( $(printf '%b\n' "$1" | wc -l) + 8 )); box_fit; (( h > BOX_H )) && h=$BOX_H
  whiptail --title "$APP_TITLE" --backtitle "Settings" --inputbox "$1" "$h" 76 "$2" 3>&1 1>&2 2>&3
}
yesno() { whiptail --title "$APP_TITLE" --backtitle "$DIR" --yesno "$1" 14 74; }

# ---------- GPU / environment preflight ----------
have_smi()  { command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1; }
gpu_count() { local n=0; have_smi && n=$(nvidia-smi -L 2>/dev/null | grep -c '^GPU'); echo "${n:-0}"; }
gpu_names() {
  if have_smi; then
    nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | sort | uniq -c \
      | awk '{ c = $1; $1 = ""; sub(/^ /, ""); printf "%s%dx %s", (NR > 1 ? ", " : ""), c, $0 } END { print "" }'
  else
    local g; g=$(lspci 2>/dev/null | grep -i -E 'vga|3d controller' | sed 's/.*: //' | paste -sd';' -)
    echo "${g:-none visible}"
  fi
}
driver_ver() { have_smi && nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -n1; }
missing_libs() { [ -x "$BIN" ] && ldd "$BIN" 2>/dev/null | awk '/not found/ {print $1}' | paste -sd' ' -; }
old_gpus() {   # cards below compute capability 7.5 (suprminer NEB needs Turing / GTX 16xx or newer)
  have_smi || return 0
  nvidia-smi --query-gpu=index,name,compute_cap --format=csv,noheader 2>/dev/null \
    | awk -F', *' '$3 ~ /^[0-9.]+$/ && $3 + 0 < 7.5 { printf "GPU%s %s (sm %s) ", $1, $2, $3 }'
}
# preflight [quiet]: 0 = OK, 1 = problems (printed or shown in a dialog). Warnings never block.
PF_WARN=""
preflight() {
  local problems=() libs old drv n
  PF_WARN=""
  [ -x "$BIN" ] || problems+=("suprminer not installed (run --install)")
  libs=$(missing_libs)
  [ -n "$libs" ] && problems+=("missing $libs - no NVIDIA driver in this container (Docker needs --gpus all and NVIDIA_DRIVER_CAPABILITIES=compute,utility)")
  if ! have_smi; then problems+=("nvidia-smi missing or cannot see a GPU")
  else
    n=$(gpu_count); (( n > 0 )) || problems+=("nvidia-smi lists no GPUs")
    old=$(old_gpus); [ -n "$old" ] && PF_WARN+="cards too old for NEB, will not hash: $old\n"
    drv=$(driver_ver); [[ "${drv%%.*}" =~ ^[0-9]+$ ]] && (( ${drv%%.*} < 580 )) \
      && PF_WARN+="driver $drv is old; suprminer recommends 610+ (580 minimum in pool guides)\n"
  fi
  [[ "$WALLET" == neb1* ]] || problems+=("wallet not set (Settings > Wallet, or NEB_WALLET=neb1...)")
  [ -s "$DATASET" ] || PF_WARN+="neb-datasets.bin missing - the miner will download it on start\n"
  [ ${#problems[@]} -eq 0 ] && return 0
  local t
  t="Preflight FAILED.\n\nGPU(s): $(gpu_names)\nDriver: $(driver_ver || echo none)\n\n"
  local p; for p in "${problems[@]}"; do t+="  x $p\n"; done
  [ -n "$PF_WARN" ] && t+="\nWarnings:\n$PF_WARN"
  if [ "${1:-}" = quiet ]; then printf '%b' "$t" >&2; else err "$t"; fi
  return 1
}

# ---------- process control ----------
supervisor_pid() {
  local p; p=$(cat "$PIDFILE" 2>/dev/null) || return 1
  pid_alive "$p" && [[ "$(pid_cmd "$p")" == *supervisor.sh* ]] && { echo "$p"; return 0; }
  p=$(pids_like "$SUPERVISOR"); p=${p%% *}   # pidfile lost or stale: find it by command line
  [ -n "$p" ] && { echo "$p" > "$PIDFILE" 2>/dev/null; echo "$p"; return 0; }
  return 1
}
is_running() { supervisor_pid >/dev/null; }
miner_pids() {   # recorded lane children first, then any stray miner process
  local f p
  { for f in "$DIR"/miner.*.pid; do p=$(cat "$f" 2>/dev/null); pid_alive "$p" && printf '%s ' "$p"; done
    pids_like "$BIN -a"; } | tr ' ' '\n' | grep . | sort -un | paste -sd' ' -
}
lanes() { [ -s "$LANES" ] && cat "$LANES"; }   # <lane> <gpu|all> <port> <user>
lane_alive() { pid_alive "$(cat "$DIR/miner.$1.pid" 2>/dev/null)"; }

# The supervisor runs one "lane" per GPU (or one lane for all GPUs when PER_GPU=0). Each lane is
# its own restart loop with its own suprminer process, pool worker name, API port and pool
# failover, so one crashing or stalled card never takes the others down. Each lane re-reads
# miner.conf before every (re)start; the lane layout (GPU list, PER_GPU) changes on restart.
write_supervisor() {
  {
    echo '#!/usr/bin/env bash'
    printf 'cd %q || exit 1\nDIR=%q CONF=%q BIN=%q LOGFILE=%q LANES=%q\n' \
      "$DIR" "$DIR" "$CONF" "$BIN" "$LOGFILE" "$LANES"
    cat <<'EOF'
export CUDA_DEVICE_ORDER=PCI_BUS_ID NO_COLOR=1   # GPU indices match nvidia-smi; plain-text log
trap '' HUP      # a dropped SSH session must never stop mining (inherited by lanes and miners)
log() { echo "[$(date -u '+%FT%TZ') SUPERVISOR${tag:+ $tag}] $*" >> "$LOGFILE"; }
api_acc() {
  timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/$1 && printf summary >&3 && cat <&3" 2>/dev/null \
    | tr -d '\0' | tr ';|' '\n\n' | sed -n 's/^ACC=//p' | head -n1
}

lane() {   # lane <name> <gpu|all> <api port> <user>
  local L=$1 gpu=$2 port=$3 user=$4 child="" idx=0 tag
  tag=$([ "$gpu" = all ] && echo "" || echo "gpu$gpu")
  stop_child() {   # SIGINT = suprminer's clean shutdown (flushes found shares), then KILL
    [ -n "$child" ] || return 0
    kill -INT "$child" 2>/dev/null
    for _ in 1 2 3 4 5 6 7 8; do kill -0 "$child" 2>/dev/null || break; sleep 1; done
    kill -KILL "$child" 2>/dev/null; wait "$child" 2>/dev/null
  }
  trap 'stop_child; rm -f "$DIR/miner.$L.pid"; exit 0' TERM INT
  while true; do
    . "$CONF"
    IFS=',' read -ra P <<< "$POOLS"; local n=${#P[@]}
    (( n == 0 )) && { log "no pools configured"; sleep 30 & wait $!; continue; }
    (( idx >= n )) && idx=0
    local pool=${P[$idx]} devs=()
    [ "$gpu" = all ] && { [ -n "$DEVICES" ] && devs=(-d "$DEVICES"); } || devs=(-d "$gpu")
    echo "$((idx + 1))/$n $pool" > "$DIR/pool.$L.cur"
    log "pool $((idx + 1))/$n $pool as $user"
    # EXTRA is intentionally word-split into separate flags
    if [ "$gpu" = all ]; then
      "$BIN" -a neb -o "$pool" -u "$user" -p x -b "$port" "${devs[@]}" $EXTRA >> "$LOGFILE" 2>&1 &
    else   # prefix every line so one log stays readable with several miners writing to it
      "$BIN" -a neb -o "$pool" -u "$user" -p x -b "$port" "${devs[@]}" $EXTRA \
        > >(sed -u "s/^/[gpu$gpu] /" >> "$LOGFILE") 2>&1 &
    fi
    child=$!; echo "$child" > "$DIR/miner.$L.pid"
    local start now a ran rc reason="" last_acc=-1 last_change
    start=$(date +%s); last_change=$start
    while kill -0 "$child" 2>/dev/null; do
      sleep 15 & wait $!
      now=$(date +%s); echo "$now" > "$DIR/heartbeat"   # last proof of life, for crash post-mortems
      a=$(api_acc "$port")
      if [[ "$a" =~ ^[0-9]+$ ]] && (( a > last_acc )); then last_acc=$a; last_change=$now; fi
      # stall check only once the API has answered with a share count, so an API format change cannot cause restart loops
      if (( STALL > 0 && last_acc >= 0 && now - last_change > STALL )); then reason="stall"; break; fi
      if (( idx > 0 && FAILBACK > 0 && now - start > FAILBACK )); then reason="failback"; break; fi
    done
    ran=$(( $(date +%s) - start ))
    case "$reason" in
      stall)    log "no new accepted share for ${STALL}s on $pool - switching pool"; stop_child; idx=$(( (idx + 1) % n )) ;;
      failback) log "${FAILBACK}s on backup - retrying primary pool"; stop_child; idx=0 ;;
      *)        wait "$child"; rc=$?
                log "miner exited rc=$rc after ${ran}s - restarting in 10s"
                (( ran < 120 )) && idx=$(( (idx + 1) % n )) ;;   # died fast: try the next pool
    esac
    child=""; rm -f "$DIR/miner.$L.pid"
    sleep 10 & wait $!
  done
}

# ---- build the lane table ----
. "$CONF"
base=$WALLET; [[ "$WALLET" == *.* ]] || base="$WALLET.${WORKER:-rig}"
gpus=()
if [ "${PER_GPU:-1}" = 1 ]; then
  if [ -n "$DEVICES" ]; then IFS=',' read -ra gpus <<< "$DEVICES"
  else mapfile -t gpus < <(nvidia-smi --query-gpu=index --format=csv,noheader 2>/dev/null | tr -d ' ' | grep -E '^[0-9]+$'); fi
fi
rm -f "$DIR"/miner.*.pid "$DIR"/pool.*.cur
: > "$LANES.tmp"
if (( ${#gpus[@]} > 1 )); then
  k=0; for g in "${gpus[@]}"; do echo "$g $g $((API_PORT + k)) ${base}_gpu$g" >> "$LANES.tmp"; k=$((k + 1)); done
else   # one GPU (or PER_GPU=0): a single miner on every selected card, plain worker name
  echo "all all $API_PORT $base" >> "$LANES.tmp"
fi
mv -f "$LANES.tmp" "$LANES"
log "starting $(wc -l < "$LANES") lane(s): $(awk '{printf "%s%s", (NR > 1 ? ", " : ""), $4}' "$LANES")"

pids=()
while read -r L gpu port user; do lane "$L" "$gpu" "$port" "$user" & pids+=($!); done < "$LANES"
trap 'log "stop requested"; date +%s > "$DIR/clean.stop"; kill -TERM "${pids[@]}" 2>/dev/null; wait; rm -f "$LANES"; exit 0' TERM INT
rm -f "$DIR/clean.stop"; date +%s > "$DIR/heartbeat"
wait
EOF
  } > "$SUPERVISOR"
  chmod +x "$SUPERVISOR"
}

start_core() {
  if command -v flock >/dev/null 2>&1; then   # two concurrent --start calls must not spawn two supervisors
    exec 9> "$DIR/.start.lock"; flock -w 10 9 || return 1
  fi
  is_running && return 0
  postmortem
  write_supervisor
  if [ "$(cat /proc/1/comm 2>/dev/null)" = systemd ] && [ "$(id -u)" -eq 0 ] && command -v systemd-run >/dev/null 2>&1; then
    # Full systemd host (VM-style pod): run as a transient system service, outside the SSH
    # session's cgroup, so logind's session cleanup cannot kill it when the connection drops.
    systemctl reset-failed neb-miner.service >/dev/null 2>&1
    systemd-run --quiet --collect --unit=neb-miner -p KillMode=control-group \
      -p StandardOutput="append:$SUPOUT" -p StandardError="append:$SUPOUT" "$SUPERVISOR" 9>&- \
      || { echo "systemd-run failed - falling back to setsid" >&2; setsid nohup "$SUPERVISOR" >> "$SUPOUT" 2>&1 < /dev/null 9>&- & }
    sleep 1; rm -f "$PIDFILE"
  else   # container: a new session, detached from the terminal, HUP ignored
    setsid nohup "$SUPERVISOR" >> "$SUPOUT" 2>&1 < /dev/null 9>&- &
    echo $! > "$PIDFILE"
  fi
  date +%s > "$DIR/supervisor.started"
  sleep 3
  is_running
}
container_started() {   # epoch when PID 1 (the pod/container) started
  local bt st hz; bt=$(awk '/^btime/ {print $2}' /proc/stat 2>/dev/null); hz=$(getconf CLK_TCK 2>/dev/null || echo 100)
  st=$(awk '{print $22}' /proc/1/stat 2>/dev/null)
  [[ "$bt" =~ ^[0-9]+$ && "$st" =~ ^[0-9]+$ ]] && echo $(( bt + st / hz ))
}
postmortem() {   # the last run ended without a stop request: say how, once
  local hb cs msg; hb=$(cat "$DIR/heartbeat" 2>/dev/null) || return 0
  [[ "$hb" =~ ^[0-9]+$ ]] || return 0
  [ -f "$DIR/clean.stop" ] && { rm -f "$DIR/heartbeat"; return 0; }
  cs=$(container_started)
  if [[ "$cs" =~ ^[0-9]+$ ]] && (( cs > hb )); then
    msg="previous run did not stop cleanly: the POD/CONTAINER RESTARTED at $(date -u -d "@$cs" '+%F %T')Z (miner last alive $(date -u -d "@$hb" '+%F %T')Z). Mining cannot survive that - check host memory (12 miner processes may OOM a small pod; try PER_GPU=0) and set the pod start command to: neb-miner --ensure"
  else
    msg="previous run did not stop cleanly: the supervisor was KILLED around $(date -u -d "@$hb" '+%F %T')Z while the pod stayed up (SSH-session cleanup, OOM killer, or a manual kill). It is now started outside the SSH session where the host allows it."
  fi
  echo "[$(date -u '+%FT%TZ') SUPERVISOR] $msg" >> "$LOGFILE"
  echo "note: $msg" >&2
  rm -f "$DIR/heartbeat"
}
stop_core() {
  local p m
  date +%s > "$DIR/clean.stop"
  systemctl stop neb-miner.service >/dev/null 2>&1
  for p in $(supervisor_pid; pids_like "$SUPERVISOR"); do
    kill -TERM "$p" 2>/dev/null
    for _ in $(seq 1 12); do pid_alive "$p" || break; sleep 1; done
    pid_alive "$p" && kill -KILL -- "-$p" 2>/dev/null; kill -KILL "$p" 2>/dev/null
  done
  for m in $(miner_pids); do kill -INT "$m" 2>/dev/null; done; sleep 1
  for m in $(miner_pids); do kill -KILL "$m" 2>/dev/null; done
  rm -f "$PIDFILE" "$DIR"/miner.*.pid "$DIR/supervisor.started" "$LANES"
}

# ---------- install ----------
ensure_pkgs() {   # ensure_pkgs cmd:pkg ...  (apt only; containers are usually Debian/Ubuntu)
  local want=() x; for x in "$@"; do command -v "${x%%:*}" >/dev/null 2>&1 || want+=("${x#*:}"); done
  [ ${#want[@]} -eq 0 ] && return 0
  command -v apt-get >/dev/null 2>&1 || { echo "Missing: ${want[*]} (no apt-get; install them manually)" >&2; return 1; }
  local SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO=sudo
  echo "Installing ${want[*]} ..."
  $SUDO apt-get update -qq && DEBIAN_FRONTEND=noninteractive $SUDO apt-get install -y -qq "${want[@]}" >/dev/null
}
install_core() {   # download + verify + install. Message on stdout; returns 0/1.
  ensure_pkgs curl:curl tar:tar sha256sum:coreutils || { echo "Dependency install failed."; return 1; }
  local tmp="$DIR/.dl" got; rm -rf "$tmp"; mkdir -p "$tmp"
  local prog=-sS; [ -t 2 ] && prog=--progress-bar
  curl -fL --retry 3 "$prog" -o "$tmp/$TARBALL" "$REL/$TARBALL" || { rm -rf "$tmp"; echo "Download failed."; return 1; }
  got=$(sha256sum "$tmp/$TARBALL" | awk '{print $1}')
  [ "$got" = "$SHA" ] || { rm -rf "$tmp"; echo "CHECKSUM MISMATCH - refusing to install. Expected $SHA got $got"; return 1; }
  tar -xzf "$tmp/$TARBALL" -C "$tmp" || { rm -rf "$tmp"; echo "Extract failed."; return 1; }
  local src="$tmp/suprminer-$VERSION/suprminer-neptune"
  [ -f "$src" ] || { rm -rf "$tmp"; echo "suprminer-neptune not found in the archive."; return 1; }
  is_running && echo "Note: miner is running; restart it to use the new binary."
  chmod +x "$src" && mv -f "$src" "$BIN.new" && mv -f "$BIN.new" "$BIN"
  cp -f "$tmp/suprminer-$VERSION/NEB.md" "$DIR/NEB.md" 2>/dev/null
  echo "Installed suprminer $VERSION -> $BIN (sha256 OK)"
  if [ "$(sha256sum "$DATASET" 2>/dev/null | awk '{print $1}')" != "$DATASET_SHA" ]; then
    if curl -fsSL --retry 3 -o "$tmp/ds" "$REL/neb-datasets.bin" \
       && [ "$(sha256sum "$tmp/ds" | awk '{print $1}')" = "$DATASET_SHA" ]; then
      mv -f "$tmp/ds" "$DATASET"; echo "Installed neb-datasets.bin (sha256 OK)"
    else echo "Dataset download failed - the miner will fetch it itself on start."; fi
  else echo "neb-datasets.bin present (sha256 OK)"; fi
  rm -rf "$tmp"; return 0
}

# ---------- autostart ----------
autostart() {   # on|off - @reboot via cron (containers rarely run cron; we say so)
  local self line; self=$(readlink -f "$0"); line="@reboot NEB_MINER_DIR=$DIR $self --start >/dev/null 2>&1"
  command -v crontab >/dev/null 2>&1 || { echo "crontab not installed (apt-get install cron). In a container, put '$self --start' in the pod's start command instead." >&2; return 1; }
  if [ "$1" = on ]; then
    { crontab -l 2>/dev/null | grep -vF "$self --start"; echo "$line"; } | crontab - && echo "autostart on: $line"
    [ -n "$(pids_like cron)$(pids_like /usr/sbin/cron)" ] || echo "warning: cron daemon is not running here - @reboot will not fire (start it with 'service cron start', or use the pod's start command)" >&2
  else
    crontab -l 2>/dev/null | grep -vF "$self --start" | crontab - && echo "autostart off"
  fi
}

# ---------- views ----------
state_line() {
  is_running || { echo STOPPED; return; }
  local n=0 up=0 L _
  while read -r L _; do n=$((n + 1)); lane_alive "$L" && up=$((up + 1)); done < <(lanes)
  if (( n == 0 )); then [ -n "$(miner_pids)" ] && echo RUNNING || echo "CRASH LOOPING"
  elif (( up == n )); then echo RUNNING
  elif (( up == 0 )); then echo "CRASH LOOPING"
  else echo "DEGRADED $up/$n miners up"; fi
}
status_text() {   # shared by the dashboard and --status
  local st sp up khs acc rej rows="" L f gpu port user tk=0 ta=0 tr=0 any=0
  st=$(state_line)
  printf 'STATE     %s\n' "$st"
  if is_running; then
    sp=$(supervisor_pid); up=$(pid_age "$sp")
    printf 'up        %s (supervisor %s, miners %s)\n' "$(pretty_time "${up:-0}")" "$sp" "$(miner_pids || true)"
    [ "$st" != RUNNING ] && printf 'error     %s\n' "$(last_error)"
  else
    [ -x "$BIN" ] && printf 'binary    suprminer %s installed\n' "$VERSION" || printf 'binary    NOT installed\n'
    local e; e=$(last_error); [ -n "$e" ] && printf 'last err  %s\n' "$e"
  fi
  printf 'gpus      %s | driver %s | mining on: %s\n' "$(gpu_names)" "$(driver_ver || echo none)" "${DEVICES:-all}"
  while read -r L gpu port user; do
    if read -r khs acc rej _ < <(api_totals "$port"); then
      any=1
      tk=$(awk -v a="$tk" -v b="${khs:-0}" 'BEGIN { printf "%.3f", a + b }'); ta=$((ta + ${acc:-0})); tr=$((tr + ${rej:-0}))
      if [ "$gpu" = all ]; then rows+="$(api_rows "$port")"$'\n'
      else rows+="$(api_rows "$port" "$gpu")  ${user##*.}"$'\n'; fi
    else
      rows+="$( [ "$gpu" = all ] && echo "all GPUs" || echo "GPU$gpu" )  miner API :$port not answering  ${user##*.}"$'\n'
    fi
  done < <(lanes)
  local nl; nl=$(lanes | wc -l)
  if (( nl > 1 )); then
    if [ "$(cat "$DIR"/pool.*.cur 2>/dev/null | sort -u | wc -l)" -le 1 ]; then
      printf 'pool      %s (all GPUs)\n' "$(cat "$DIR"/pool.*.cur 2>/dev/null | head -n1)"
    else   # lanes fail over independently, so they can sit on different pools
      printf 'pool      split: %s\n' "$(for f in "$DIR"/pool.*.cur; do L=${f##*/pool.}; printf 'gpu%s=%s ' "${L%.cur}" "$(cut -d' ' -f1 "$f")"; done)"
    fi
    printf 'workers   %s x per-GPU: %s\n' "$nl" "$(lanes | awk '{ sub(/.*\./, "", $4); printf "%s%s", (NR > 1 ? " " : ""), $4 }')"
  else
    printf 'pool      %s\n' "$(cat "$DIR"/pool.*.cur 2>/dev/null | head -n1 || echo -)"
    printf 'worker    %s\n' "$(lanes | awk '{print $4}' | head -n1 | grep . || user_string)"
  fi
  if (( any )); then
    printf 'hashrate  %s   (rates swing with the block model: Kepler vs TESS)\n' "$(fmt_khs "$tk")"
    printf 'shares    accepted %s | rejected %s\n' "$ta" "$tr"
    echo "---"; printf '%s' "$rows" | grep .
  else
    printf 'hashrate  n/a (miner API not answering%s)\n' "$( [ "$st" = RUNNING ] && echo ' - still starting?' )"
  fi
  printf 'log       %s (%s)\n' "$LOGFILE" "$( [ -f "$LOGFILE" ] && size_h "$LOGFILE" || echo none)"
}
do_status() {
  box_fit
  whiptail --title "$APP_TITLE - STATUS" --backtitle "$DIR" --msgbox \
    "$(status_text)\n\nRecent events:\n$(log_events 6)" "$BOX_H" "$BOX_W"
}
do_live_log() {
  [ -f "$LOGFILE" ] || { err "No log file yet at $LOGFILE"; return; }
  clear; printf '\033[1;36m  LIVE LOG - %s   (Ctrl+C to return)\033[0m\n\n' "$LOGFILE"
  trap ':' INT; tail -n 40 -f "$LOGFILE" | strip_ansi; trap 'clear; exit 0' INT TERM
  printf '\n\033[0;90m  press Enter...\033[0m'; read -r _
}
do_view_log() {
  [ -f "$LOGFILE" ] || { err "No log file yet at $LOGFILE"; return; }
  local n; n=$(ask "How many lines from the end?" 200) || return
  tail -n "${n:-200}" "$LOGFILE" | strip_ansi | ${PAGER:-less} -R
}
do_start() {
  is_running && { msg "Miner is already running (supervisor PID $(supervisor_pid))."; return; }
  [ -x "$BIN" ] || { err "suprminer is not installed in $DIR.\n\nUse 'Install / update miner' first."; return; }
  if [[ "$WALLET" != neb1* ]]; then
    local v; v=$(ask "Your NEB address (neb1...):" "$WALLET") || return; WALLET=$v; save_conf
  fi
  preflight || return
  if start_core; then
    msg "Miner started.\n\nPool:   ${POOLS%%,*}\nWorkers: $(lanes | awk '{ sub(/.*\./, "", $4); printf "%s ", $4 }')\n\n${PF_WARN:+Warnings:\n$PF_WARN\n}Log: $LOGFILE"
  else err "Startup failed. supervisor.out:\n\n$(tail -n 15 "$SUPOUT" 2>/dev/null | strip_ansi)"; fi
}
do_stop()    { if is_running || [ -n "$(miner_pids)" ]; then stop_core; msg "Miner stopped."; else msg "Miner is not running."; fi; }
do_restart() { stop_core; do_start; }
do_install() {
  yesno "Download suprminer $VERSION into $DIR and verify SHA-256?\n\n$SHA\n\n(An existing binary will be replaced.)" || return
  clear; echo "Downloading suprminer $VERSION ..."
  local out rc; out=$(install_core); rc=$?; echo "$out"; sleep 1
  if [ $rc -eq 0 ]; then msg "$out"; else err "$out"; fi
}
selftest() {   # GPU-vs-CPU check on both datasets + benchmark, then exit (needs the GPU to itself)
  [ -x "$BIN" ] || { echo "not installed: $BIN (run --install)" >&2; return 1; }
  is_running && { echo "stop the miner first (--stop): the self-test needs the GPU" >&2; return 1; }
  ( cd "$DIR" && CUDA_DEVICE_ORDER=PCI_BUS_ID NO_COLOR=1 "$BIN" -a neb --neb-test ${DEVICES:+-d "$DEVICES"} ) 2>&1 | strip_ansi
}

do_settings() {
  local c v
  while true; do
    box_fit
    c=$(whiptail --title "$APP_TITLE - SETTINGS" --backtitle "$DIR" --menu "Changes apply on next (re)start." "$BOX_H" "$BOX_W" 11 \
      1 "Pools         : $POOLS" \
      2 "Wallet        : ${WALLET:--}" \
      3 "Worker name   : $WORKER" \
      4 "GPUs          : ${DEVICES:-all} ($(gpu_count) detected)" \
      5 "Extra args    : ${EXTRA:--}" \
      W "Worker per GPU: $( [ "$PER_GPU" = 1 ] && echo "on (${WORKER}_gpu0, ${WORKER}_gpu1, ...)" || echo off )" \
      6 "Stall restart : ${STALL}s without an accepted share" \
      7 "Failback      : ${FAILBACK}s on a backup pool" \
      8 "API port      : $API_PORT" \
      9 "Truncate log file" \
      0 "Back" 3>&1 1>&2 2>&3) || return
    case "$c" in
      1) v=$(ask "Pools, comma-separated, primary first (stratum+ssl://host:port or stratum+tcp://host:port):" "$POOLS") && POOLS=$v ;;
      2) v=$(ask "NEB address (neb1...):" "$WALLET") && WALLET=$v ;;
      3) v=$(ask "Worker name (shown on the pool):" "$WORKER") && WORKER=$v ;;
      4) v=$(ask "GPU indices, comma-separated (e.g. 0,1,3). Blank = all.\n\n$(nvidia-smi -L 2>/dev/null | cut -c1-64)" "$DEVICES") || continue
         if [[ -z "$v" || "$v" =~ ^[0-9]+(,[0-9]+)*$ ]]; then DEVICES=$v; else err "Use GPU numbers like 0,1,3 (or blank)."; continue; fi ;;
      W) [ "$PER_GPU" = 1 ] && PER_GPU=0 || PER_GPU=1 ;;
      5) v=$(ask "Extra suprminer flags (e.g. --power-limit 450,450). Blank = none:" "$EXTRA") && EXTRA=$v ;;
      6) v=$(ask "Seconds without a new accepted share before switching pool (0 = off):" "$STALL") && [[ "$v" =~ ^[0-9]+$ ]] && STALL=$v ;;
      7) v=$(ask "Seconds on a backup pool before retrying the primary (0 = never):" "$FAILBACK") && [[ "$v" =~ ^[0-9]+$ ]] && FAILBACK=$v ;;
      8) v=$(ask "Local API port (per-GPU miners use this, +1, +2, ...):" "$API_PORT") && [[ "$v" =~ ^[0-9]+$ ]] && API_PORT=$v ;;
      9) [ -f "$LOGFILE" ] && : > "$LOGFILE" && msg "Log truncated." ;;
      0|"") return ;;
    esac
    save_conf
  done
}
do_advanced() {
  local c
  while true; do
    box_fit
    c=$(whiptail --title "$APP_TITLE - ADVANCED" --backtitle "$DIR" --menu "" "$BOX_H" "$BOX_W" 7 \
      1 "GPU self-test + benchmark (--neb-test)" \
      2 "Show supervisor output" \
      3 "Show config file" \
      4 "Kill all miner processes" \
      5 "Autostart on reboot (cron)" \
      6 "Uninstall (remove $DIR)" \
      0 "Back" 3>&1 1>&2 2>&3) || return
    case "$c" in
      1) clear; selftest; printf '\npress Enter...'; read -r _ ;;
      2) [ -f "$SUPOUT" ] && ${PAGER:-less} -R "$SUPOUT" || msg "No supervisor output." ;;
      3) ${PAGER:-less} -R "$CONF" ;;
      4) stop_core; msg "All miner processes killed." ;;
      5) msg "$(autostart on 2>&1)" ;;
      6) yesno "Stop the miner and DELETE $DIR (binary, dataset, log, config)?" || continue
         stop_core; autostart off >/dev/null 2>&1; cd / && rm -rf "$DIR"; msg "Removed $DIR."; exit 0 ;;
      0|"") return ;;
    esac
  done
}

# ---------- headless CLI ----------
cli_status() {
  local st; st=$(state_line)
  case $st in
    RUNNING)         printf '\033[1;32mNEB MINER RUNNING\033[0m\n' ;;
    "CRASH LOOPING") printf '\033[1;33mNEB MINER CRASH LOOPING\033[0m\n' ;;
    DEGRADED*)       printf '\033[1;33mNEB MINER %s\033[0m\n' "$st" ;;
    *)               printf '\033[1;31mNEB MINER STOPPED\033[0m\n' ;;
  esac
  status_text | sed '1d'
  if [ "$st" != RUNNING ]; then preflight quiet >/dev/null 2>&1 && printf '\033[0;32mpreflight OK\033[0m\n' \
    || { printf '\033[1;31mpreflight FAIL\033[0m\n'; preflight quiet 2>&1 | sed -n '/^  x /p'; }; fi
  [ -f "$LOGFILE" ] && { echo "--- tail ---"; tail -n "${1:-8}" "$LOGFILE" | strip_ansi; }
  return 0
}
cli_start() {
  [ -x "$BIN" ] || { echo "not installed: $BIN (run --install)" >&2; return 1; }
  preflight quiet || return 2
  [ -n "$PF_WARN" ] && printf 'warning: %b' "$PF_WARN" >&2
  is_running && { echo "already running"; return 0; }
  if start_core; then echo "started sup=$(supervisor_pid) pool=${POOLS%%,*} workers=$(lanes | awk '{ sub(/.*\./, "", $4); printf "%s%s", (NR > 1 ? "," : ""), $4 }')"
  else echo "start failed" >&2; tail -n 5 "$SUPOUT" >&2; return 1; fi
}

case "${1:-}" in
  --status)    cli_status "${2:-8}"; exit 0 ;;
  --preflight) preflight quiet && { echo "preflight OK"; [ -n "$PF_WARN" ] && printf 'warning: %b' "$PF_WARN"; }; exit $? ;;
  --start)     cli_start; exit $? ;;
  --stop)      stop_core; echo stopped; exit 0 ;;
  --restart)   stop_core; cli_start; exit $? ;;
  --ensure)    # quiet: start only if configured and not running (login hook / pod start command)
               is_running && exit 0
               [ -x "$BIN" ] && [[ "$WALLET" == neb1* ]] || exit 0
               cli_start; exit $? ;;
  --install)   install_core; exit $? ;;
  --selftest)  selftest; exit $? ;;
  --autostart) autostart "${2:-on}"; exit $? ;;
  -h|--help)
    cat <<EOF
neb-miner                         interactive menu (whiptail)
  --status [lines]                one-shot status + log tail
  --preflight                     check binary, NVIDIA driver/libs, GPUs, wallet
  --start | --stop | --restart    headless control
  --ensure                        start only if configured and not running (login hook / pod start command)
  --install                       download + SHA-256 verify suprminer $VERSION and the dataset
  --selftest                      GPU-vs-CPU NEB check + benchmark (miner must be stopped)
  --autostart on|off              @reboot cron entry
Env (first run): NEB_WALLET=neb1...  NEB_WORKER=name  NEB_POOLS=url1,url2  NEB_MINER_DIR=/opt/neb
EOF
    exit 0 ;;
  "") ;;
  *) echo "unknown option: $1 (try --help)" >&2; exit 64 ;;
esac

# ---------- interactive main loop ----------
ensure_pkgs whiptail:whiptail || exit 1
trap 'clear; exit 0' INT TERM
[ -x "$BIN" ] || { yesno "suprminer is not installed in $DIR.\n\nInstall it now?" && do_install; }
if [ -x "$BIN" ] && ! is_running; then yesno "The miner is not running.\n\nStart mining now?" && do_start; fi
while true; do
  state=$(state_line); [ -n "$(missing_libs)" ] && state="$state | NO NVIDIA DRIVER"
  clear
  printf '\033[1;36m=== %s  suprminer %s ===\033[0m\n' "$APP_TITLE" "$VERSION"
  printf '\033[0;90m%s | %s\033[0m\n' "$(cat "$DIR"/pool.*.cur 2>/dev/null | head -n1 || echo "${POOLS%%,*}")" "$DIR"
  printf 'State: \033[1m%s\033[0m\n\n' "$state"
  cat <<'MENU'
  1) Status dashboard
  2) Start mining
  3) Stop mining
  4) Restart
  5) Live log (follow)
  6) View log
  8) Settings (pools, wallet, worker, GPUs)
  9) Install / update miner (verify sha256)
  A) Advanced (self-test, autostart, uninstall)
  0) Quit  (or q)

MENU
  printf 'Press a key: '
  IFS= read -rsn1 choice || break
  [ "$choice" = q ] || [ "$choice" = Q ] && choice=0
  case "$choice" in
    1) do_status ;;   2) do_start ;;    3) do_stop ;;
    4) do_restart ;;  5) do_live_log ;; 6) do_view_log ;;
    8) do_settings ;; 9) do_install ;;  A|a) do_advanced ;;
    0) break ;;
  esac
done
clear
