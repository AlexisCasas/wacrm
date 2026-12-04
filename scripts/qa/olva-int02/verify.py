"""Synthetic compatibility checks against the disposable Supabase database."""
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from uuid import uuid4

import psycopg
from psycopg.types.json import Jsonb


ROOT = Path(__file__).resolve().parents[3]


def db_url():
    return subprocess.check_output(
        ["bash", "scripts/qa/voucher-drafts/db-url.sh"], cwd=ROOT, text=True
    ).strip()


def value(db, sql, *params):
    return db.execute(sql, params).fetchone()[0]


def connect(url, *, autocommit=True):
    return psycopg.connect(
        url, autocommit=autocommit,
        options="-c statement_timeout=12000 -c lock_timeout=8000",
    )


def wait_until_blocked(observer, blocker, waiter):
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if value(observer, "SELECT %s = ANY(pg_blocking_pids(%s))",
                 blocker.info.backend_pid, waiter.info.backend_pid):
            return
        time.sleep(0.03)
    raise AssertionError("The concurrent statement never waited for the first transaction")


class Orders:
    def __init__(self, db):
        self.db = db
        self.actor = uuid4()
        db.execute(
            "INSERT INTO auth.users (id, email) VALUES (%s, %s)",
            (self.actor, f"olva-{self.actor}@example.invalid"),
        )
        self.account = value(
            db, "UPDATE public.profiles SET operational_role='supervisor' "
            "WHERE user_id=%s RETURNING account_id", self.actor,
        )
        db.execute("""
            INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled)
            VALUES (%s, true, true) ON CONFLICT (account_id)
            DO UPDATE SET confirm_enabled=true, logistics_mvp_enabled=true
        """, (self.account,))
        db.execute("""
            INSERT INTO public.order_payment_settings (account_id, order_payments_enabled)
            VALUES (%s, true) ON CONFLICT (account_id) DO UPDATE SET order_payments_enabled=true
        """, (self.account,))
        self.set_h1(True)

    def set_h1(self, enabled):
        self.db.execute("""
            INSERT INTO public.order_shipment_settings
              (account_id, shalom_tracking_enabled, shalom_auto_register_from_voucher)
            VALUES (%s, true, %s) ON CONFLICT (account_id)
            DO UPDATE SET shalom_tracking_enabled=true, shalom_auto_register_from_voucher=excluded.shalom_auto_register_from_voucher
        """, (self.account, enabled))

    def new(self):
        order = uuid4()
        self.db.execute("""
            INSERT INTO public.order_confirmations
              (id,account_id,customer_name,phone,product,quantity,price,destination,
               seller_name,confirmed_by_name,request_key,delivery_status)
            VALUES (%s,%s,'Olva QA','900000001','Ficticio',1,10,'Lima','QA','QA',%s,'held')
        """, (order, self.account, str(order)))
        return order

    def voucher(self, order):
        doc = uuid4()
        out = value(self.db, """
            SELECT public.register_order_document(%s,%s,%s,%s,NULL,%s,%s,'v.pdf','application/pdf',
              1000,encode(sha256(convert_to(%s,'UTF8')),'hex'),false)
        """, self.account, self.actor, doc, order, str(doc),
            f"account-{self.account}/orders/{order}/vouchers/{doc}/v.pdf", str(doc))
        assert out["ok"], out
        return doc

    def validate(self, doc, number, db=None):
        return value(
            db or self.db,
            "SELECT public.review_order_document(%s,%s,%s,'validate',NULL,%s)",
            self.account, self.actor, doc, Jsonb({"shalom_number": number, "shalom_code": "OL02"}),
        )

    def mode(self, db, order, mode="manual"):
        return value(
            db, "SELECT public.configure_order_tracking_mode(%s,%s,%s,%s,%s)",
            self.account, self.actor, order, mode, "Olva QA" if mode == "manual" else None,
        )

    def shipment(self, db, order, number):
        return value(
            db, "SELECT public.register_order_shipment(%s,%s,%s,%s,'OL02')",
            self.account, self.actor, order, number,
        )

    def reconcile(self, db, apply):
        return value(
            db, "SELECT public.reconcile_shalom_voucher_shipments(%s,%s,%s)",
            self.account, self.actor, apply,
        )

    def ready(self, order, number):
        # Emulate a sent packaging template using the same synthetic state transitions as the H1 SQL suite.
        self.set_h1(False)
        assert self.validate(self.voucher(order), number)["ok"]
        assert value(self.db, "SELECT public.start_order_packaging(%s,%s,%s)",
                     self.account, self.actor, order)["ok"]
        evidence, dispatch = uuid4(), uuid4()
        with self.db.transaction():
            self.db.execute("""
                INSERT INTO public.order_documents
                  (id,account_id,order_id,kind,status,association,request_key,storage_path,original_filename,
                   mime_type,size_bytes,content_hash,source,uploaded_by)
                VALUES (%s,%s,%s,'evidence','active','direct',%s,%s,'e.pdf','application/pdf',10,%s,'upload',%s)
            """, (evidence, self.account, order, str(evidence),
                  f"account-{self.account}/orders/{order}/evidences/{evidence}/e.pdf", "a" * 64, self.actor))
            self.db.execute("""
                INSERT INTO public.order_template_dispatches
                  (id,account_id,order_id,request_key,status,evidence_document_id,template_name,template_language,actor_user_id)
                VALUES (%s,%s,%s,%s,'claimed',%s,'qa','es',%s)
            """, (dispatch, self.account, order, str(dispatch), evidence, self.actor))
            self.db.execute("UPDATE public.order_template_dispatches SET status='sending', sending_at=now() WHERE id=%s", (dispatch,))
            self.db.execute("UPDATE public.order_template_dispatches SET status='sent', wamid=%s, finished_at=now() WHERE id=%s",
                            (f"wamid.qa.{dispatch}", dispatch))
            self.db.execute("""
                UPDATE public.order_logistics SET status='ready_for_dispatch', evidence_document_id=%s,
                  packaging_completed_at=now(), packaging_completed_by=%s, completed_dispatch_id=%s, version=version+1
                WHERE order_id=%s
            """, (evidence, self.actor, dispatch, order))
        self.set_h1(True)


def manual_and_shalom(db):
    qa = Orders(db)
    manual, default, explicit = (qa.new() for _ in range(3))
    assert qa.mode(db, manual)["ok"]
    assert qa.validate(qa.voucher(manual), "71000001")["status"] == "validated"
    assert not value(db, "SELECT EXISTS(SELECT 1 FROM public.order_shipment_events WHERE order_id=%s)", manual)
    for apply in (False, True):
        result = qa.reconcile(db, apply)
        assert result["counts"] == {"manual_tracking": 1}, result
    assert qa.validate(qa.voucher(default), "71000001")["status"] == "validated"
    assert qa.mode(db, explicit)["ok"] and qa.mode(db, explicit, "shalom")["ok"]
    assert qa.validate(qa.voucher(explicit), "71000002")["status"] == "validated"
    shipments = db.execute("""
        SELECT order_id, identifier_source FROM public.order_shipments WHERE account_id=%s
    """, (qa.account,)).fetchall()
    assert dict(shipments) == {default: "voucher_auto", explicit: "voucher_auto"}, shipments
    assert not value(db, "SELECT EXISTS(SELECT 1 FROM public.order_shipment_polls WHERE account_id=%s)", qa.account)
    print("PASS manual voucher, historical exclusion, reusable guide and both Shalom modes")


def registration_vs_reconciliation(url, db, pool):
    qa = Orders(db)
    order = qa.new()
    qa.ready(order, "72000001")
    with connect(url, autocommit=False) as reconcile, connect(url) as register:
        reconcile.execute("SELECT public.order_logistics_lock(%s)", (order,))
        # On INT-01 this call waits for the logistics lock while holding the shipment
        # lock. That prevents the transaction below from applying reconciliation.
        shipment = pool.submit(qa.shipment, register, order, "72000001").result(timeout=10)
        assert shipment["created"], shipment
        result = qa.reconcile(reconcile, True)
        assert result["counts"] == {"already_tracked": 1}, result
    events = value(db, "SELECT count(*) FROM public.order_shipment_events "
                       "WHERE order_id=%s AND event_type='shipment_registered'", order)
    assert events == 1, events
    print("PASS explicit registration finishes while reconciliation holds logistics")


def mode_vs_shipment_insert(url, db, pool):
    qa = Orders(db)
    for mode_wins in (True, False):
        order = qa.new()
        def insert(session):
            session.execute("""
                INSERT INTO public.order_shipments
                  (order_id,account_id,tracking_number,tracking_code,identifier_source,created_by)
                VALUES (%s,%s,%s,'OL02','manual',%s)
            """, (order, qa.account, "73000001" if mode_wins else "73000002", qa.actor))

        with connect(url, autocommit=False) as first, connect(url) as second:
            if mode_wins:
                assert qa.mode(first, order)["ok"]
                waiting = pool.submit(insert, second)
            else:
                insert(first)
                waiting = pool.submit(qa.mode, second, order)
            wait_until_blocked(db, first, second)
            first.commit()
            if mode_wins:
                try:
                    waiting.result(timeout=10)
                except psycopg.errors.CheckViolation as error:
                    assert error.diag.message_primary == "manual_tracking_disallows_shalom_shipment", error
                else:
                    raise AssertionError("A shipment was created for an explicit manual order")
            else:
                result = waiting.result(timeout=10)
                assert result["reason"] == "shipment_already_registered", result
        assert value(db, "SELECT count(*) FROM public.order_shipments WHERE order_id=%s", order) == int(not mode_wins)
    print("PASS mode selection and shipment insert are exclusive in both commit orders")


def mode_vs_validation(url, db, pool):
    qa = Orders(db)
    for mode_wins in (True, False):
        order = qa.new()
        doc = qa.voucher(order)
        number = "75000001" if mode_wins else "75000002"
        with connect(url, autocommit=False) as first, connect(url) as second:
            if mode_wins:
                assert qa.mode(first, order)["ok"]
                waiting = pool.submit(qa.validate, doc, number, second)
            else:
                assert qa.validate(doc, number, first)["status"] == "validated"
                waiting = pool.submit(qa.mode, second, order)
            wait_until_blocked(db, first, second)
            first.commit()
            result = waiting.result(timeout=10)
            if mode_wins:
                assert result["status"] == "validated", result
            else:
                assert result["reason"] == "shipment_already_registered", result
        assert value(db, "SELECT count(*) FROM public.order_shipments WHERE order_id=%s", order) == int(not mode_wins)
    print("PASS concurrent mode selection and H1 validation in both commit orders")


def registration_vs_cancellation(url, db, pool):
    qa = Orders(db)
    order = qa.new()
    qa.ready(order, "74000001")
    with connect(url, autocommit=False) as cancel, connect(url) as register:
        result = value(cancel, "SELECT public.cancel_order_confirmation(%s,%s,%s,'QA')",
                       qa.account, qa.actor, order)
        assert result["changed"], result
        waiting = pool.submit(qa.shipment, register, order, "74000001")
        wait_until_blocked(db, cancel, register)
        cancel.commit()
        try:
            waiting.result(timeout=10)
        except psycopg.errors.CheckViolation as error:
            assert error.diag.message_primary == "order_cancelled", error
        else:
            raise AssertionError("Shalom registration survived a concurrent cancellation")
    assert not value(db, "SELECT EXISTS(SELECT 1 FROM public.order_shipments WHERE order_id=%s)", order)
    print("PASS cancellation fences explicit Shalom registration")


def main():
    url = db_url()
    with connect(url) as db, ThreadPoolExecutor(max_workers=1) as pool:
        manual_and_shalom(db)
        registration_vs_reconciliation(url, db, pool)
        mode_vs_shipment_insert(url, db, pool)
        mode_vs_validation(url, db, pool)
        registration_vs_cancellation(url, db, pool)


if __name__ == "__main__":
    main()
