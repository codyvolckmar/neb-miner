#!/usr/bin/env bash
# One-shot installer for neb-miner.
#   curl -fsSL https://raw.githubusercontent.com/codyvolckmar/neb-miner/main/install.sh | NEB_WALLET=neb1ADDRESS bash
# Installs the control panel as /usr/local/bin/neb-miner, downloads + verifies suprminer and the
# NEB dataset into /opt/neb, and starts mining if a wallet was given and the GPU checks pass.
# Env: NEB_WALLET (neb1...), NEB_WORKER (default: hostname), NEB_POOLS, NEB_MINER_DIR,
#      NEB_MINER_SRC (local path or URL of miner-neb.sh; default: next to this file, else GitHub)
set -euo pipefail

main() {   # wrapped so a truncated download never runs half a script
  local repo="${NEB_MINER_REPO:-https://raw.githubusercontent.com/codyvolckmar/neb-miner/main}"
  local dest="${NEB_INSTALL_BIN:-/usr/local/bin/neb-miner}"
  local here; here=$(cd "$(dirname "${BASH_SOURCE[0]:-.}")" 2>/dev/null && pwd || echo .)
  local src="${NEB_MINER_SRC:-}"
  [ -z "$src" ] && [ -f "$here/miner-neb.sh" ] && src="$here/miner-neb.sh"
  [ -z "$src" ] && src="$repo/miner-neb.sh"

  local SUDO=""
  local mdir="${NEB_MINER_DIR:-/opt/neb}"
  if [ "$(id -u)" -ne 0 ] && ! { [ -w "$(dirname "$dest")" ] && mkdir -p "$mdir" 2>/dev/null && [ -w "$mdir" ]; }; then
    command -v sudo >/dev/null || { echo "Run as root (rented pods usually are), or install sudo." >&2; exit 1; }
    SUDO=sudo
  fi
  [ "$(uname -m)" = x86_64 ] || { echo "suprminer needs x86_64 Linux (got $(uname -m))." >&2; exit 1; }
  if ! command -v curl >/dev/null; then
    command -v apt-get >/dev/null || { echo "curl is required." >&2; exit 1; }
    $SUDO apt-get update -qq && DEBIAN_FRONTEND=noninteractive $SUDO apt-get install -y -qq curl ca-certificates >/dev/null
  fi

  echo "==> Installing control panel to $dest (from $src)"
  local tmp; tmp=$(mktemp)
  if [ -f "$src" ]; then cp "$src" "$tmp"
  elif ! curl -fsSL -o "$tmp" "$src"; then
    echo "Could not fetch $src" >&2
    echo "Put miner-neb.sh in the same folder as install.sh (e.g. scp both files to the pod) and re-run." >&2
    exit 1
  fi
  bash -n "$tmp"
  $SUDO install -m 0755 "$tmp" "$dest"
  rm -f "$tmp"

  echo "==> Downloading suprminer + NEB dataset (SHA-256 verified)"
  $SUDO env ${NEB_MINER_DIR:+NEB_MINER_DIR="$NEB_MINER_DIR"} ${NEB_WALLET:+NEB_WALLET="$NEB_WALLET"} \
    ${NEB_WORKER:+NEB_WORKER="$NEB_WORKER"} ${NEB_POOLS:+NEB_POOLS="$NEB_POOLS"} "$dest" --install

  # Login hook: every SSH login restarts mining if it is down (container restarts kill everything,
  # and cron/systemd usually do not exist in pods). Opt out with NEB_NO_LOGIN_HOOK=1.
  if [ -z "${NEB_NO_LOGIN_HOOK:-}" ] && [ "$(id -u)" -eq 0 ] && [ -w /root ]; then
    local hook='command -v neb-miner >/dev/null 2>&1 && neb-miner --ensure 2>&1 | sed "s/^/[neb-miner] /"   # neb-miner login hook'
    grep -qF 'neb-miner login hook' /root/.bashrc 2>/dev/null \
      || { printf '\n%s\n' "$hook" >> /root/.bashrc; echo "==> Login hook added to /root/.bashrc (mining resumes on every SSH login)"; }
  fi

  local run=("$SUDO" env ${NEB_MINER_DIR:+NEB_MINER_DIR="$NEB_MINER_DIR"} "$dest")
  [ -z "$SUDO" ] && run=(env ${NEB_MINER_DIR:+NEB_MINER_DIR="$NEB_MINER_DIR"} "$dest")
  if [ -n "${NEB_WALLET:-}" ] && "${run[@]}" --preflight >/dev/null 2>&1; then
    echo "==> Starting miner"
    "${run[@]}" --start
    sleep 5
    "${run[@]}" --status 4
  else
    echo; "${run[@]}" --preflight || true
  fi

  cat <<EOF

Done. Next:
  neb-miner              interactive menu (set wallet, start, watch stats)
  neb-miner --status     one-shot status
  neb-miner --selftest   GPU-vs-CPU check + benchmark (stop the miner first)
  neb-miner --help       all commands
EOF
}

main "$@"
