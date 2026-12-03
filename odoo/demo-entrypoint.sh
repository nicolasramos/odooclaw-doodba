#!/bin/bash
# Odoo demo entrypoint wrapper.
#
# Responsibilities:
#   1. Initialise the demo database ONCE (Odoo modules + demo data).
#   2. Make sure the OdooClaw shared secret is present in that database.
#   3. Start Odoo normally and keep it in the foreground.
#
# Why init lives here instead of in the compose `command`:
#   a `command: odoo --init=...` re-imports every demo dataset on each restart and
#   redeploy. Re-importing on top of an existing database aborts the registry
#   ("Cannot delete a purchase order line which is in state 'Purchase Order'"),
#   so the app only survived its very first boot. Doing it here means the init
#   runs when the marker table is empty and never again.
#
# Why the token is needed:
#   mail_bot_odooclaw's protected endpoints (/odooclaw/call_kw_as_user and
#   /odooclaw/reply) default-deny unless `odooclaw.reply_token` or
#   `odooclaw.allowed_ips` is configured. OdooClaw's odoo-mcp client sends the
#   token in the X-OdooClaw-Token header, so both sides must agree on the value.

set -e

DB="${PGDATABASE:-demo}"
PSQL=(psql -h "${PGHOST:-db}" -U "${PGUSER:-odoo}" -d "$DB")

db_ready() {
    PGPASSWORD="${PGPASSWORD:-odoopassword}" "${PSQL[@]}" -tAc "SELECT 1" >/dev/null 2>&1
}

schema_ready() {
    PGPASSWORD="${PGPASSWORD:-odoopassword}" "${PSQL[@]}" -tAc \
        "SELECT 1 FROM ir_module_module LIMIT 1" >/dev/null 2>&1
}

echo "[demo-odoo-init] waiting for PostgreSQL at ${PGHOST:-db}"
for _ in $(seq 1 60); do
    db_ready && break
    sleep 2
done

# Initialise only when the OdooClaw bridge is not present yet.
NEEDS_INIT=1
if schema_ready; then
    # A database that already carries Odoo's schema and at least one installed
    # module is initialised. Guarding on the bridge's state alone was wrong: a
    # module left in "to upgrade" by a boot that died mid-upgrade is NOT
    # "installed", and that turned the next boot into a full --init over live
    # records, which aborts the registry on the demo datasets it re-imports.
    INSTALLED_COUNT=$(PGPASSWORD="${PGPASSWORD:-odoopassword}" "${PSQL[@]}" -tAc \
        "SELECT count(*) FROM ir_module_module WHERE state = 'installed'" 2>/dev/null | tr -d '[:space:]')
    if [ -n "$INSTALLED_COUNT" ] && [ "$INSTALLED_COUNT" -gt 0 ] 2>/dev/null; then
        NEEDS_INIT=0
    fi
fi

if [ "$NEEDS_INIT" = "1" ]; then
    echo "[demo-odoo-init] initialising the demo database (modules + demo data)"
    odoo --database="$DB" \
         --init="${ODOO_INIT_MODULES:-mail_bot_odooclaw,crm,sale_management,account,purchase,stock,contacts,hr_expense,hr,project}" \
         --stop-after-init \
         --db-filter="^$DB\$" &
    INIT_PID=$!
    wait "$INIT_PID" || echo "[demo-odoo-init] init exited non-zero; continuing"
    echo "[demo-odoo-init] init finished"
fi

# Reconcile the module list on every boot. The first-boot init above only runs
# once, so a database created before a module was added to the wanted list would
# never receive it; this installs just what is missing (see the script's header
# for why installing the whole list would be destructive).
if schema_ready; then
    /usr/local/bin/demo_ensure_modules.sh "$DB" \
        "${ODOO_INIT_MODULES:-mail_bot_odooclaw,crm,sale_management,account,purchase,stock,contacts,hr_expense,hr,project}" \
        || echo "[demo-odoo-init] WARNING: module reconciliation failed; continuing"
fi

if [ -n "${ODOOCLAW_REPLY_TOKEN:-}" ]; then
    # Three parameters, one shared secret, so every plane of the demo agrees:
    #   odooclaw.reply_token              /odooclaw/reply and /call_kw_as_user
    #   odooclaw.webhook_token           what the module sends to the gateway
    #   odooclaw_evolution.api_token     what the gateway's dev_* tools present to
    #                                    /odooclaw_evolution/api/*
    # Without the last one the Evolution module answers 401 to every dev_* call
    # (the engine presents channels.odoo.webhook_token, which is this same value).
    set_param() {
        local key="$1" value="$2" sql rc
        # Variables (:'k') are not expanded inside psql -c, only when reading a
        # file; passing them there failed with `syntax error at or near ":"` and
        # left the three parameters on the previous value while the gateway
        # moved to the new one, which rejects every webhook.
        sql="$(mktemp)"
        cat >"$sql" <<SQL
INSERT INTO ir_config_parameter (key, value, create_date, write_date, create_uid, write_uid)
SELECT '$key', '$value', now(), now(), 1, 1
WHERE NOT EXISTS (SELECT 1 FROM ir_config_parameter WHERE key = '$key');
UPDATE ir_config_parameter SET value = '$value', write_date = now() WHERE key = '$key';
SQL
        PGPASSWORD="${PGPASSWORD:-odoopassword}" "${PSQL[@]}" -q -f "$sql"
        rc=$?
        rm -f "$sql"
        return $rc
    }
    for _ in $(seq 1 60); do
        if schema_ready; then
            ok=1
            for key in odooclaw.reply_token odooclaw.webhook_token odooclaw_evolution.api_token; do
                set_param "$key" "${ODOOCLAW_REPLY_TOKEN}" || ok=0
            done
            if [ "$ok" = "1" ]; then
                echo "[demo-odoo-init] odooclaw reply/webhook/evolution tokens configured"
                break
            fi
        fi
        sleep 2
    done
fi

# Create the non-administrative demo login. The demo is handed out publicly, so
# visitors get this account instead of `admin`: it can use Discuss (the whole
# point) but has no access to Settings, Apps or anything administrative.
# Idempotent and re-applied every boot - see odoo/demo_user.py.
if [ "${DEMO_USER_ENABLED:-true}" = "true" ]; then
    echo "[demo-odoo-init] provisioning the demo login '${DEMO_USER_LOGIN:-demo}'"
    for _ in $(seq 1 60); do
        if schema_ready; then
            if DEMO_USER_LOGIN="${DEMO_USER_LOGIN:-demo}" \
               DEMO_USER_PASSWORD="${DEMO_USER_PASSWORD:-demo}" \
               DEMO_USER_NAME="${DEMO_USER_NAME:-Demo (invitado)}" \
               ADMIN_PASSWORD="${ADMIN_PASSWORD:-}" \
               odoo shell --database="$DB" --no-http --db-filter="^$DB\$" \
                    < /usr/local/bin/demo_user.py 2>&1 | tail -3; then
                echo "[demo-odoo-init] demo login ready"
                break
            fi
            echo "[demo-odoo-init] WARNING: demo login provisioning failed; continuing"
            break
        fi
        sleep 2
    done
fi

# Normal runtime: hand off to the official entrypoint (db args + wait-for-psql).
exec /entrypoint.sh "$@"
