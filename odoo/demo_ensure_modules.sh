#!/bin/bash
# Reconcile the demo's OdooClaw modules with the image: install the missing ones
# and upgrade the ones whose code version is newer than the installed one.
#
# WHY THIS IS SEPARATE FROM THE FIRST-BOOT INIT
#   The entrypoint initialises the database once, guarded by "is mail_bot_odooclaw
#   installed?". That guard is what keeps a restart from re-importing every demo
#   dataset on top of live data - but it also means a database created before a
#   module was added to the list would never receive it. So the wanted list is
#   reconciled on every boot and after every reset.
#
# WHY ONLY THE MISSING ONES ARE INSTALLED
#   `--init` on an already-installed module makes Odoo load its demo data again,
#   and re-importing datasets over existing records aborts the registry (the
#   purchase-order-line failure documented in demo-entrypoint.sh). Installing
#   only what is absent avoids that entirely.
#
# WHY INSTALLED MODULES ARE UPGRADED FROM THE MANIFEST, NOT FROM latest_version
#   ir.module.module.latest_version is only refreshed when the server scans the
#   addons path, and this script runs BEFORE the server starts: after an image
#   bump the column still holds the previous image's version, so comparing
#   installed_version against it silently skips the upgrade we just shipped.
#   The manifest on disk is the truth. Only the modules named in
#   ODOO_UPGRADE_MODULES take this path; the 200+ curated modules of the demo
#   database are left alone because upgrading them is slow and out of scope.
#
# Usage: demo_ensure_modules.sh <database> <comma-separated module list>

set -u

DB="${1:?database required}"
WANTED="${2:-}"
[ -n "$WANTED" ] || exit 0

# Modules this image ships are always wanted, whatever the dashboard's
# ODOO_INIT_MODULES says: the image is the source of truth for its own addons,
# and a module added here must reach a database that already exists.
#
# The area modules are included on purpose. Without them a fresh install has no
# mail.odooclaw.area rows, and a pipeline cannot even be created by hand: its
# area_id is required and one pipeline per area is enforced.
SHIPPED_MODULES_DEFAULT="mail_bot_odooclaw,odooclaw_mcp,odooclaw_evolution,mail_bot_odooclaw_account,mail_bot_odooclaw_sale,mail_bot_odooclaw_crm,mail_bot_odooclaw_purchase,mail_bot_odooclaw_stock,mail_bot_odooclaw_hr,mail_bot_odooclaw_expense,mail_bot_odooclaw_project,mail_bot_odooclaw_fleet"
WANTED="${WANTED},${ODOO_SHIPPED_MODULES-$SHIPPED_MODULES_DEFAULT}"

# Modules shipped by this image whose code must match the database. Comma
# separated; an empty value disables the upgrade pass.
UPGRADE_WANTED="${ODOO_UPGRADE_MODULES-$SHIPPED_MODULES_DEFAULT}"

# Always query the target database: ir_module_module lives there, not in the
# `postgres` maintenance database.
PSQL=(psql -h "${PGHOST:-db}" -U "${PGUSER:-odoo}" -d "$DB")
export PGPASSWORD="${PGPASSWORD:-odoopassword}"

log() { echo "[demo-modules] $(date -u '+%Y-%m-%dT%H:%M:%SZ') $*"; }

db_value() {
    "${PSQL[@]}" -tAc "$1" 2>/dev/null | tr -d '[:space:]'
}

# Version declared by the module's manifest in the image.
manifest_version() {
    python3 - "$1" <<'PY' 2>/dev/null
import ast, sys
path = "/mnt/extra-addons/%s/__manifest__.py" % sys.argv[1]
with open(path) as fh:
    print(ast.literal_eval(fh.read()).get("version", ""))
PY
}

# Which of the wanted modules are not installed? Asked of ir_module_module so the
# answer reflects what this database actually has, not what the image ships.
# A module left in "to upgrade" by a boot that died mid-upgrade is upgraded, not
# installed: --init on it would reload its demo data over live records.
MISSING=""
UPGRADE=""
IFS=',' read -r -a modules <<< "$WANTED"
for m in "${modules[@]}"; do
    [ -n "$m" ] || continue
    state="$(db_value "SELECT state FROM ir_module_module WHERE name = '$m'")"
    case "$state" in
        installed) ;;
        "to upgrade") UPGRADE="${UPGRADE:+$UPGRADE,}$m" ;;
        *) MISSING="${MISSING:+$MISSING,}$m" ;;
    esac
done

# Installed modules whose manifest version moved ahead of the database.
IFS=',' read -r -a upgradables <<< "$UPGRADE_WANTED"
for m in "${upgradables[@]}"; do
    [ -n "$m" ] || continue
    state="$(db_value "SELECT state FROM ir_module_module WHERE name = '$m'")"
    [ "$state" = "installed" ] || continue
    case ",$UPGRADE," in *",$m,"*) continue ;; esac
    installed="$(db_value "SELECT installed_version FROM ir_module_module WHERE name = '$m'")"
    code="$(manifest_version "$m")"
    if [ -n "$code" ] && [ "$installed" != "$code" ]; then
        UPGRADE="${UPGRADE:+$UPGRADE,}$m"
        log "$m installed=$installed code=$code -> upgrade"
    fi
done

if [ -z "$MISSING" ] && [ -z "$UPGRADE" ]; then
    log "all wanted modules installed and up to date"
    exit 0
fi

# Run as the Odoo user: it writes into the filestore, and root-owned files there
# would lock the web container out.
run_as_odoo() {
    if [ "$(id -u)" = "0" ] && command -v runuser >/dev/null 2>&1; then
        runuser -u "${ODOO_OS_USER:-odoo}" -- "$@"
    else
        "$@"
    fi
}

run_odoo() {
    local action="$1" list="$2" out
    out="$(mktemp)"
    # No pipe: `| tail` would return tail's status and a failed install would be
    # logged as installed.
    run_as_odoo odoo --database="$DB" "$action=$list" --stop-after-init \
        --no-http --db-filter="^$DB\$" >"$out" 2>&1
    local rc=$?
    tail -8 "$out"
    rm -f "$out"
    return $rc
}

if [ -n "$MISSING" ]; then
    log "installing missing modules: $MISSING"
    if run_odoo --init "$MISSING"; then
        log "modules installed: $MISSING"
    else
        log "WARNING: module install returned non-zero for: $MISSING"
    fi
fi

if [ -n "$UPGRADE" ]; then
    log "upgrading modules: $UPGRADE"
    if run_odoo --update "$UPGRADE"; then
        log "modules upgraded: $UPGRADE"
    else
        log "WARNING: module upgrade returned non-zero for: $UPGRADE"
    fi
fi

exit 0
