#!/usr/bin/env bash
# Start OdooClaw lab environments (NRA-6288).
#
# Usage: lab/up.sh <16|17|19|all>
#
# Idempotent: an environment whose lab modules are already installed is
# not reinstalled (init/post are skipped and the web server is
# (re)asserted). An empty database left by POSTGRES_DB does not count.
# Versions are always installed one after another, never in parallel
# (the test host has 4 vCPU).
#
# What it does per version:
#   1. generates lab/.env (git-ignored) with a random database password
#      if it does not exist yet;
#   2. captures a baseline snapshot of the pre-lab containers (once, for
#      acceptance criterion C11);
#   3. checks free disk space (aborts below MIN_FREE_GB);
#   4. starts postgres and waits for it to be healthy;
#   5. if the environment is not fully installed yet: runs the one-shot
#      module installation (oclabXX-init) when the lab modules are
#      missing, and the post-install configuration (oclabXX-post,
#      Spanish chart of accounts + invoice check) when its marker
#      (oclab.lab_post_install) is absent. Either step alone can be
#      redone without touching the other;
#   6. starts the long-running web server (oclabXX-odoo) and waits for
#      HTTP 200 on its port.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"

# The compose file is not named compose.yaml/docker-compose.yml, so every
# compose invocation must point at it explicitly (COMPOSE_FILE covers all
# of them; see lab/README.md).
export COMPOSE_FILE=docker-compose.lab.yml

MIN_FREE_GB=8        # abort a version install below this free space on /
INIT_TIMEOUT_S=1500  # per-version module installation budget (25 min)
POST_TIMEOUT_S=300   # post-install configuration budget

usage() {
  echo "usage: $0 <16|17|19|all>" >&2
  exit 2
}

[ $# -ge 1 ] || usage
case "$1" in
  16|17|19|all) ;;
  *) usage ;;
esac
if [ "$1" = "all" ]; then VERSIONS="16 17 19"; else VERSIONS="$1"; fi

port_for() {
  case "$1" in
    16) echo 18092 ;;
    17) echo 18093 ;;
    19) echo 18094 ;;
  esac
}

# --- lab/.env on the host (never versioned) ---------------------------
if [ ! -f .env ]; then
  cp .env.example .env
  echo "created lab/.env from lab/.env.example"
fi
KEY=ODOO_DB_PASSWORD
if grep -qE "^${KEY}[[:space:]]*=[[:space:]]*$" .env; then
  PW="$(openssl rand -base64 24 | tr -d '/+=')"
  sed -i "s|^${KEY}=.*|${KEY}=${PW}|" .env
  echo "generated ${KEY} in lab/.env (git-ignored)"
fi
# shellcheck disable=SC1091
set -a
. ./.env
set +a

# --- pre-lab container baseline for C11 (captured once) ----------------
BASELINE="${OCLAB_BASELINE:-$HOME/.oclab-containers-baseline.txt}"
if [ ! -f "$BASELINE" ]; then
  docker ps -a --format '{{.Names}}|{{.Status}}' \
    | grep -E '^oc1[679]-|^forge-|^nra' | sort > "$BASELINE" || true
  echo "captured pre-lab container baseline: $BASELINE"
fi

free_gb() {
  df -BG --output=avail / 2>/dev/null | tail -1 | tr -dc '0-9' || echo 0
}

init_done() { # init_done <version> — true when Odoo actually installed the lab
  # NOTE: the postgres service creates an EMPTY database oclabXX on first
  # start (POSTGRES_DB), so checking pg_database alone is not enough: a
  # fresh volume would look "already present" and init would be skipped,
  # leaving the web server on an empty database. Require the lab modules
  # to be installed (missing table => psql errors => empty output => false).
  docker ps -q -f "name=^oclab$1-pg$" | grep -q . || return 1
  docker exec "oclab$1-pg" psql -U odoo -d "oclab$1" -tAc \
    "select count(*) from ir_module_module where state='installed' and name in ('odooclaw_mcp','mail_bot_odooclaw')" \
    2>/dev/null | grep -qx 2
}

post_done() { # post_done <version> — true when the post-install marker is set
  # post_install.py sets oclab.lab_post_install=done as its last step, so a
  # re-run after a FAILED post-install redoes only the post step instead of
  # skipping it (modules installed + chart/invoice missing must not pass).
  docker ps -q -f "name=^oclab$1-pg$" | grep -q . || return 1
  docker exec "oclab$1-pg" psql -U odoo -d "oclab$1" -tAc \
    "select value from ir_config_parameter where key = 'oclab.lab_post_install'" \
    2>/dev/null | grep -qx done
}

wait_pg_healthy() { # wait_pg_healthy <version>
  local v=$1 i h
  for i in $(seq 1 60); do
    h="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "oclab$v-pg" 2>/dev/null || echo missing)"
    [ "$h" = "healthy" ] && return 0
    sleep 2
  done
  echo "ERROR: oclab$v-pg not healthy after 120s" >&2
  return 1
}

wait_container_exit() { # wait_container_exit <name> <timeout_s> -> container exit code on stdout
  local name=$1 timeout=$2 i state
  for i in $(seq 1 "$timeout"); do
    state="$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null || echo missing)"
    case "$state" in
      exited)
        docker inspect -f '{{.State.ExitCode}}' "$name"
        return 0
        ;;
      missing)
        echo "ERROR: container $name disappeared" >&2
        return 1
        ;;
    esac
    sleep 1
  done
  echo "ERROR: container $name still running after ${timeout}s" >&2
  return 1
}

wait_http() { # wait_http <version>
  local v=$1 p=$2 i code
  for i in $(seq 1 45); do
    code="$(curl -s -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:$p/web/login" 2>/dev/null || true)"
    [ "${code:-000}" = "200" ] && return 0
    sleep 2
  done
  echo "ERROR: oclab$v-odoo not answering HTTP 200 on port $p after 90s" >&2
  return 1
}

for V in $VERSIONS; do
  P="$(port_for "$V")"
  echo "=== oclab$V (http://$(hostname -I 2>/dev/null | awk '{print $1}' || echo 127.0.0.1):$P) ==="

  F="$(free_gb)"
  if [ "${F:-0}" -lt "$MIN_FREE_GB" ]; then
    echo "ABORT: only ${F}GB free on / (minimum ${MIN_FREE_GB}GB)." >&2
    echo "Prune docker first (see lab/README.md, section 'Disk space')." >&2
    exit 1
  fi

  docker compose --profile "$V" up -d "oclab$V-pg" >/dev/null
  wait_pg_healthy "$V"

  if init_done "$V" && post_done "$V"; then
    echo "oclab$V fully installed (modules + post-install marker): skipping init/post (idempotent)"
  else
    F="$(free_gb)"
    if [ "${F:-0}" -lt "$MIN_FREE_GB" ]; then
      echo "ABORT: only ${F}GB free on / before installing oclab$V." >&2
      exit 1
    fi
    if init_done "$V"; then
      # Modules are in but the post-install marker is missing (e.g. a failed
      # oclabXX-post run): redo only the post step. The init container must
      # stay — the post service depends on it having completed successfully.
      docker rm -f "oclab$V-post" >/dev/null 2>&1 || true
      echo "oclab$V modules already installed: running only the post-install configuration"
    else
      docker rm -f "oclab$V-init" "oclab$V-post" >/dev/null 2>&1 || true
      echo "installing modules on oclab$V (several minutes; follow with: docker logs -f oclab$V-init)"
      docker compose --profile "$V" up -d "oclab$V-init" >/dev/null
      RC="$(wait_container_exit "oclab$V-init" "$INIT_TIMEOUT_S")" || exit 1
      if [ "$RC" != "0" ]; then
        echo "ERROR: oclab$V-init exited with code $RC; last log lines:" >&2
        docker logs --tail 40 "oclab$V-init" 2>&1 | tail -40 >&2
        exit 1
      fi
      echo "oclab$V-init finished OK"
    fi
    docker compose --profile "$V" up -d "oclab$V-post" >/dev/null
    RC="$(wait_container_exit "oclab$V-post" "$POST_TIMEOUT_S")" || exit 1
    if [ "$RC" != "0" ]; then
      echo "ERROR: oclab$V-post exited with code $RC; last log lines:" >&2
      docker logs --tail 40 "oclab$V-post" 2>&1 | tail -40 >&2
      exit 1
    fi
    echo "oclab$V-post finished OK"
  fi

  docker compose --profile "$V" up -d "oclab$V-odoo" >/dev/null
  wait_http "$V" "$P"
  echo "=== oclab$V up on port $P ==="
done

echo "up.sh OK for: $VERSIONS"