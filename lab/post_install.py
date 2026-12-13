#!/usr/bin/env python3
"""Post-install configuration for the OdooClaw lab databases (NRA-6288).

Runs inside an odoo:<version> container (the compose service overrides the
image entrypoint to python3) against a freshly installed lab database.
Steps, all idempotent:

1. Point the main company at Spain (base.es).
2. Load the Spanish chart of accounts (PGCE PYMEs 2008):
   - Odoo 16: l10n_es.account_chart_template_pymes.try_loading(company)
     (instance method; also loads the accounting demo data when the database
     was created with demo, which is the lab case).
   - Odoo 17/19: account.chart.template.try_loading('es_pymes', company).
3. Make sure at least one draft customer invoice exists (acceptance
   criterion C5), creating one through the ORM when the demo data of that
   version happens to have none.

Connection parameters come from the environment (HOST, USER, PASSWORD --
the same variables the odoo image entrypoint uses) plus LAB_ADDONS_PATH
for the registry addons path.

Exit code 0 on success, 1 on failure; every step prints what it measured
or changed so the run log is self-explanatory.
"""
import contextlib
import os
import sys
import time
import traceback

import odoo
# Explicit submodule imports: on Odoo 19 a bare `import odoo` does not load
# odoo.api or odoo.modules.registry (AttributeError: module 'odoo' has no
# attribute 'api', measured on oclab19-post). Harmless no-ops on 16/17.
import odoo.api
import odoo.modules.registry
from odoo.tools import config

# Spanish chart template code used by Odoo 17/19 (l10n_es/models/template_es_pymes.py).
CHART_CODE_17_19 = "es_pymes"


def fail(msg):
    print("POST_INSTALL_FAIL: %s" % msg)
    return 1


def remove_company_records(env, model_name, company, flag):
    """Delete the company's records of model_name; return how many.

    Version-resilient: models absent from the registry (KeyError) are
    skipped — e.g. hr.expense.sheet was removed in Odoo 19 (expenses now
    attach directly to account.move), measured on oclab19-post.
    """
    try:
        model = env[model_name].sudo().with_context(active_test=False)
    except KeyError:
        print("post_install: model %s not present on this Odoo version; skipped" % model_name)
        return 0
    records = model.search([("company_id", "child_of", company.id)])
    if records:
        records.with_context({flag: True}).unlink()
    return len(records)


def main():
    if len(sys.argv) != 2:
        print("usage: post_install.py <database>")
        return 2
    db = sys.argv[1]
    host = os.environ.get("HOST", "localhost")
    user = os.environ.get("USER", "odoo")
    password = os.environ.get("PASSWORD", "")
    addons_path = os.environ.get(
        "LAB_ADDONS_PATH", "/mnt/extra-addons"
    )

    config.parse_config([
        "--db_host", host,
        "--db_port", os.environ.get("PORT", "5432"),
        "--db_user", user,
        "--db_password", password,
        "-d", db,
        "--addons-path", addons_path,
    ])

    # Environment.manage() exists on Odoo 16 but was removed on 17+; the
    # Registry + cursor pattern below works on every version, so use
    # manage() only when the image still provides it.
    manage = getattr(odoo.api.Environment, "manage", None)
    env_ctx = manage() if callable(manage) else contextlib.nullcontext()
    with env_ctx:
        registry = odoo.modules.registry.Registry(db)
        with registry.cursor() as cr:
            env = odoo.api.Environment(cr, odoo.SUPERUSER_ID, {})

            base = env["ir.module.module"].sudo().search(
                [("name", "=", "base")], limit=1
            )
            major = base.latest_version.split(".")[0] if base else "?"
            print("post_install: db=%s odoo_major=%s" % (db, major))

            company = env["res.company"].sudo().search([], order="id", limit=1)
            if not company:
                return fail("no res.company found")

            # 1. company country -> Spain
            es = env.ref("base.es", raise_if_not_found=False)
            if es is None:
                return fail("base.es country not found")
            if company.country_id != es:
                company.write({"country_id": es.id})
                print("post_install: company country set to Spain")

            # 2. Spanish chart of accounts
            if major == "16":
                template = env.ref(
                    "l10n_es.account_chart_template_pymes",
                    raise_if_not_found=False,
                )
                if template is None:
                    return fail("l10n_es.account_chart_template_pymes not found")
                if not company.chart_template_id:
                    template.try_loading(company=company, install_demo=True)
                    print("post_install: chart PGCE PYMEs loaded (16)")
                else:
                    print(
                        "post_install: chart already set (chart_template_id=%s)"
                        % company.chart_template_id
                    )
            else:
                if company.chart_template != CHART_CODE_17_19:
                    # The main demo company arrives with a generic chart AND
                    # demo journal entries. account.chart.template._load only
                    # wipes a company's accounting data when it has no entries
                    # yet (or the account module is flagged demo); otherwise
                    # loading es_pymes collides with the existing accounts and
                    # raises ValidationError ("more than one account with
                    # Current Year Earnings as type": generic 999999 vs
                    # es_pymes 129000 — measured on oclab17, odoo 17.0).
                    # Remove the company's moves first — with the same
                    # _force_unlink context the loader itself uses — so the
                    # official clean-install path runs. Lab databases are
                    # throwaway; sibling demo companies (parent_id empty) keep
                    # their own charts and entries.
                    from odoo.addons.base.models.ir_model import (
                        MODULE_UNINSTALL_FLAG,
                    )
                    # Measured blocker on oclab17 (odoo 17.0): the wipe
                    # deletes the company's journals, which cascades to
                    # account_payment_method_line; hr_expense_sheet rows hold
                    # a RESTRICT fk to those lines (payment_method_line_id),
                    # so the company's demo expense sheets must go first.
                    # Everything else referencing the wipe targets is either
                    # set-null (auto-cleared: sale_order, bank statements,
                    # stock locations, res.company fields) or deleted earlier
                    # in the loader's own order (moves, fiscal positions).
                    n_sheets = remove_company_records(
                        env, "hr.expense.sheet", company, MODULE_UNINSTALL_FLAG
                    )
                    if n_sheets:
                        print(
                            "post_install: removed %s expense sheets of company %s (FK blocker for the journal wipe)"
                            % (n_sheets, company.id)
                        )
                    n_moves = remove_company_records(
                        env, "account.move", company, MODULE_UNINSTALL_FLAG
                    )
                    if n_moves:
                        print(
                            "post_install: removed %s moves of company %s to "
                            "allow a clean chart load" % (n_moves, company.id)
                        )
                    env["account.chart.template"].try_loading(
                        CHART_CODE_17_19, company, install_demo=False
                    )
                    print(
                        "post_install: chart %s loaded (odoo %s)"
                        % (CHART_CODE_17_19, major)
                    )
                else:
                    print(
                        "post_install: chart already set (%s)"
                        % company.chart_template
                    )

            # 3. guaranteed draft customer invoice (C5)
            moves = env["account.move"].sudo()
            if moves.search_count([("move_type", "=", "out_invoice")]) == 0:
                partner = env["res.partner"].sudo().search(
                    [("id", "!=", company.partner_id.id)], limit=1
                )
                if not partner:
                    partner = env["res.partner"].sudo().create(
                        {"name": "Lab Customer"}
                    )
                line = {
                    "name": "NRA-6288 lab check",
                    "quantity": 1.0,
                    "price_unit": 100.0,
                    "invoice_date": time.strftime("%Y-%m-%d"),
                }
                product = env["product.product"].sudo().search(
                    [("sale_ok", "=", True)], limit=1
                )
                if product:
                    line["product_id"] = product.id
                move = moves.create({
                    "move_type": "out_invoice",
                    "partner_id": partner.id,
                    "line_ids": [(0, 0, line)],
                })
                print("post_install: created draft invoice id=%s" % move.id)

            # measurements for the delivery report
            chart = getattr(company, "chart_template", None) or (
                company.chart_template_id.name if company.chart_template_id else ""
            )
            print(
                "post_install: partners=%s products=%s out_invoices=%s "
                "accounts=%s currency=%s chart=%s"
                % (
                    env["res.partner"].sudo().search_count([]),
                    env["product.template"].sudo().search_count([]),
                    moves.search_count([("move_type", "=", "out_invoice")]),
                    env["account.account"].sudo().search_count([]),
                    company.currency_id.name,
                    chart,
                )
            )

            # Sentinel for lab/up.sh: post-install configuration completed.
            # up.sh uses it (together with the installed-module check) to
            # decide what a re-run may skip; see the post_done() function.
            env["ir.config_parameter"].sudo().set_param(
                "oclab.lab_post_install", "done"
            )
            print("post_install: marker oclab.lab_post_install=done set")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        traceback.print_exc()
        sys.exit(1)