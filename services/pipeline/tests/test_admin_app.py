from collections.abc import Iterator
from typing import Any

import httpx
import pytest
from psycopg import Connection
from streamlit.testing.v1 import AppTest

from tag_pipeline import jobs, shopify
from tag_pipeline.admin import bulk_add, sources
from tag_pipeline.admin.main import APP_SCRIPT
from tag_pipeline.admin.sources import NewSource

pytestmark = pytest.mark.usefixtures("in_production")

ADMIN = {"is_logged_in": True, "email": "admin@example.com", "email_verified": True}


@pytest.fixture
def db(conn: Connection, database_url: str, monkeypatch: pytest.MonkeyPatch) -> Iterator[Connection]:
    conn.execute("truncate sources cascade")
    for name in ("RAILWAY_PUBLIC_DOMAIN", "ADMIN_DEV_EMAIL", "PORT"):
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setenv("DATABASE_URL", database_url)
    monkeypatch.setenv("ADMIN_ALLOWED_EMAILS", "admin@example.com, ops@example.com")
    monkeypatch.setenv("GOOGLE_CLIENT_ID", "client-id")
    monkeypatch.setenv("GOOGLE_CLIENT_SECRET", "client-secret")
    yield conn


def _run(user: dict[str, Any]) -> AppTest:
    app = AppTest.from_file(str(APP_SCRIPT), default_timeout=10)
    app.user = user
    return app.run()


def _texts(app: AppTest) -> str:
    parts = [e.value for e in (*app.title, *app.markdown, *app.caption, *app.error, *app.info, *app.warning)]
    return "\n".join(str(p) for p in parts)


def _button(app: AppTest, label: str) -> Any:
    return next(b for b in app.button if b.label == label)


def test_signed_out_sees_only_sign_in(db: Connection) -> None:
    app = _run({"is_logged_in": False})

    assert [b.label for b in app.button] == ["Sign in with Google"]
    assert "Sources" not in _texts(app)


def test_refuses_an_email_not_on_the_allowlist(db: Connection) -> None:
    sources.add_source(db, NewSource(kind="shopify", name="Secret Brand", domain="brand.example.com"))

    app = _run({**ADMIN, "email": "stranger@example.com"})

    assert "isn't allowed" in _texts(app)
    assert "Secret Brand" not in _texts(app)
    assert [b.label for b in app.button] == ["Sign out"]


def test_refuses_an_unverified_email(db: Connection) -> None:
    app = _run({**ADMIN, "email_verified": False})

    assert "isn't allowed" in _texts(app)


def test_refuses_everyone_until_google_is_configured(db: Connection, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("GOOGLE_CLIENT_SECRET")

    app = _run(ADMIN)

    assert "Sign-in isn't set up yet" in _texts(app)
    assert not app.button


def test_allowlisted_admin_sees_sources(db: Connection) -> None:
    app = _run({**ADMIN, "email": "Ops@Example.com"})

    assert app.title[0].value == "Sources"
    assert "No sources yet" in _texts(app)
    assert "Signed in as ops@example.com" in _texts(app)


def test_dev_sign_in_skips_google_but_not_the_allowlist(db: Connection, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("RAILWAY_ENVIRONMENT_ID")
    monkeypatch.setenv("ADMIN_DEV_EMAIL", "admin@example.com")
    assert _run({"is_logged_in": False}).title[0].value == "Sources"

    monkeypatch.setenv("ADMIN_DEV_EMAIL", "stranger@example.com")
    assert "isn't allowed" in _texts(_run({"is_logged_in": False}))


def test_adds_a_brand_and_imports_it(db: Connection) -> None:
    app = _run(ADMIN)

    app.text_input(key="add_name").input("Example Brand")
    app.text_input(key="add_domain").input("https://www.brand.example.com/")
    app.text_area(key="add_note").input("Founder said yes by email")
    _button(app, "Add source").click().run()

    [added] = sources.list_sources(db)
    assert (added.kind, added.name, added.domain, added.permission_note) == (
        "shopify",
        "Example Brand",
        "brand.example.com",
        "Founder said yes by email",
    )
    assert "Example Brand" in _texts(app)
    assert app.text_input(key="add_name").value == ""

    app.button(key=f"import-{added.id}").click().run()

    jobs = db.execute("select kind, payload, status from jobs").fetchall()
    assert jobs == [("import_source", {"source_id": str(added.id)}, "queued")]
    queued = app.button(key=f"import-{added.id}")
    assert queued.label == "Import queued"
    assert queued.disabled


def test_shows_why_a_source_was_not_added(db: Connection) -> None:
    app = _run(ADMIN)

    app.radio(key="add_kind").set_value("affiliate")
    app.text_input(key="add_name").input("Feed Brand")
    app.text_input(key="add_domain").input("feed.example.com")
    _button(app, "Add source").click().run()

    assert "An affiliate source needs a feed URL" in _texts(app)
    assert sources.list_sources(db) == []
    assert app.text_input(key="add_name").value == "Feed Brand"


def test_pauses_a_source_and_blocks_its_import(db: Connection) -> None:
    source = sources.add_source(db, NewSource(kind="shopify", name="Brand", domain="brand.example.com"))
    app = _run(ADMIN)

    app.button(key=f"status-{source.id}").click().run()

    assert sources.list_sources(db)[0].status == "paused"
    assert app.button(key=f"status-{source.id}").label == "Resume"
    assert app.button(key=f"import-{source.id}").disabled


def test_saves_a_permission_note(db: Connection) -> None:
    source = sources.add_source(db, NewSource(kind="shopify", name="Brand", domain="brand.example.com"))
    app = _run(ADMIN)

    app.text_area(key=f"note-{source.id}").input("Signed affiliate terms")
    app.button(key=f"save-note-{source.id}").click().run()

    assert sources.list_sources(db)[0].permission_note == "Signed affiliate terms"


def test_import_now_on_a_source_paused_elsewhere_explains_instead_of_failing(db: Connection) -> None:
    source = sources.add_source(db, NewSource(kind="shopify", name="Brand", domain="brand.example.com"))
    app = _run(ADMIN)
    sources.set_status(db, source.id, "paused")

    app.button(key=f"import-{source.id}").click().run()

    assert not app.exception
    assert [t.value for t in app.toast] == ["Brand is paused. Resume it to import."]
    assert db.execute("select count(*) from jobs").fetchone() == (0,)
    assert app.button(key=f"import-{source.id}").disabled


def test_actions_on_a_source_removed_elsewhere_explain_instead_of_failing(db: Connection) -> None:
    source = sources.add_source(db, NewSource(kind="shopify", name="Brand", domain="brand.example.com"))
    app = _run(ADMIN)
    db.execute("delete from sources where id = %s", (source.id,))

    app.button(key=f"save-note-{source.id}").click().run()

    assert not app.exception
    assert [t.value for t in app.toast] == ["That source no longer exists. The list is now up to date."]
    assert "No sources yet" in _texts(app)


def _render_labeling() -> None:
    from tag_pipeline.admin import labeling_page

    labeling_page.render()


def test_labeling_shows_the_month_the_backlog_and_a_stop(db: Connection) -> None:
    db.execute("truncate label_batches")
    db.execute(
        """
        with source as (
          insert into sources (kind, name, domain) values ('shopify', 'Goods', 'goods.example.com') returning id
        )
        insert into products (source_id, external_id, title, url, currency, store_name, source_images,
          text_imported_at)
        select id, '1', 'Shirt', 'https://goods.example.com/1', 'USD', 'Goods', '[{"url": "https://e.com/1.jpg"}]',
          now()
        from source
        """
    )
    db.execute(
        """
        insert into label_batches (label_version, items, product_count, estimated_cost_usd, status, labeled, cost_usd,
          stop_reason, stopped_at, created_at)
        values (1, '[]', 1900, 0.99, 'ended', 1850, 0.4321, null, null, now() - interval '1 second'),
               (1, '[]', 1900, 0.99, 'refused', null, null, 'Your credit balance is too low', '2026-12-26 09:30+00',
                now())
        """
    )

    app = AppTest.from_function(_render_labeling, default_timeout=10).run()

    assert not app.exception
    metrics = {m.label: m.value for m in app.metric}
    assert metrics["Labeled this month"] == "1,850"
    assert metrics["Cost this month"] == "$0.43"
    assert metrics["Waiting"] == "1"
    assert "Your credit balance is too low" in _texts(app)
    assert "Stopped 2026-12-26 09:30 UTC" in _texts(app)
    assert "next nightly run" in _texts(app)


def test_labeling_shows_no_stop_while_batches_go_through(db: Connection) -> None:
    db.execute("truncate label_batches")

    app = AppTest.from_function(_render_labeling, default_timeout=10).run()

    assert not app.exception
    assert not app.error


def _render_import_health() -> None:
    from tag_pipeline.admin import import_health_page

    import_health_page.render()


def test_import_health_shows_each_sources_last_run_and_errors(db: Connection) -> None:
    imported = sources.add_source(db, NewSource(kind="shopify", name="Imported Brand", domain="a.example.com"))
    sources.add_source(db, NewSource(kind="shopify", name="New Brand", domain="b.example.com"))
    db.execute(
        """
        insert into import_runs (source_id, started_at, seen, dropped, inserted, changed, invalid, unavailable)
        values (%s, now() - interval '1 minute', 199, 1, 12, 3, 9, 2)
        """,
        (imported.id,),
    )
    job_id = jobs.enqueue(db, "import_source", {"source_id": str(imported.id)})
    db.execute("update jobs set status = 'failed', error = %s where id = %s", ("Trace\nPermanentJobError: 404", job_id))

    app = AppTest.from_function(_render_import_health, default_timeout=10).run()

    assert not app.exception
    assert app.title[0].value == "Import health"
    metrics = {m.label: m.value for m in app.metric}
    assert metrics["In feed"] == "200"
    assert [m.value for m in app.metric if m.label == "Failed validation"] == ["5.0%", "10 · 5.0%"]
    assert "New Brand" in _texts(app)
    assert "no import run yet" in _texts(app)
    assert "PermanentJobError: 404" in _texts(app)


def test_bulk_adds_brands_and_shows_each_result(db: Connection, monkeypatch: pytest.MonkeyPatch) -> None:
    def store(request: httpx.Request) -> httpx.Response:
        if request.url.host == "shop.example.com" and request.url.path == "/products.json":
            return httpx.Response(200, json={"products": [{"id": 1}]})
        if request.url.host == "shop.example.com" and request.url.path == "/meta.json":
            return httpx.Response(200, json={"name": "Shop Co"})
        return httpx.Response(404)

    real_client = shopify.client
    monkeypatch.setattr(shopify, "client", lambda: real_client(httpx.MockTransport(store)))
    app = _run(ADMIN)

    app.text_area(key="bulk_domains").input("https://www.shop.example.com/\nblog.example.com\nnope")
    _button(app, "Check and add").click().run()

    [added] = sources.list_sources(db)
    assert (added.name, added.domain) == ("Shop Co", "shop.example.com")
    assert db.execute("select kind, payload from jobs").fetchall() == [("import_source", {"source_id": str(added.id)})]
    assert "1 of 3 added, each with an import queued" in _texts(app)
    assert app.dataframe[0].value.to_dict("records") == [
        {"Domain": "shop.example.com", "Result": "Added", "Name": "Shop Co"},
        {"Domain": "blog.example.com", "Result": "Not Shopify / no feed", "Name": ""},
        {"Domain": "nope", "Result": "Not a domain", "Name": ""},
    ]
    assert app.button(key=f"import-{added.id}").label == "Import queued"


def test_a_bulk_add_stopped_midway_keeps_the_lines_already_done(db: Connection) -> None:
    app = AppTest.from_file(str(APP_SCRIPT), default_timeout=10)
    app.user = ADMIN
    app.session_state["bulk_lines"] = bulk_add.parse("shop.example.com\nblog.example.com\nnope")
    app.session_state["bulk_results"] = [bulk_add.Result("shop.example.com", bulk_add.Outcome.ADDED, "Shop Co")]
    app.session_state["bulk_running"] = True
    app.session_state["bulk_started"] = True

    app.run()

    assert not app.exception
    assert "Stopped after 1 of 3. The rest weren't checked; paste them again." in _texts(app)
    assert app.dataframe[0].value.to_dict("records") == [
        {"Domain": "shop.example.com", "Result": "Added", "Name": "Shop Co"}
    ]
    assert not _button(app, "Check and add").disabled


def test_add_form_refuses_a_second_source_with_the_same_domain(db: Connection) -> None:
    sources.add_source(db, NewSource(kind="shopify", name="Brand", domain="brand.example.com"))
    app = _run(ADMIN)

    app.text_input(key="add_name").input("Copy")
    app.text_input(key="add_domain").input("https://www.brand.example.com/")
    _button(app, "Add source").click().run()

    assert "brand.example.com is already a source" in _texts(app)
    assert [s.name for s in sources.list_sources(db)] == ["Brand"]


def test_imports_are_off_outside_production(db: Connection, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("RAILWAY_ENVIRONMENT_ID", "a-test-environment")
    source = sources.add_source(db, NewSource(kind="shopify", name="Brand", domain="brand.example.com"))

    app = _run(ADMIN)

    assert "only work in production" in _texts(app)
    assert app.button(key=f"import-{source.id}").disabled
    assert _button(app, "Check and add").disabled
    assert not _button(app, "Add source").disabled


def test_hides_a_brand_after_confirming_and_shows_it_again(db: Connection) -> None:
    source = sources.add_source(db, NewSource(kind="shopify", name="Example Brand", domain="brand.example.com"))
    app = _run(ADMIN)

    app.button(key=f"hide-{source.id}").click().run()
    assert "Example Brand** disappears from Explore" in _texts(app)
    assert sources.list_sources(db)[0].hidden_at is None

    app.button(key=f"confirm-hide-{source.id}").click().run()
    assert sources.list_sources(db)[0].hidden_at is not None
    assert "Hidden" in _texts(app)
    assert app.button(key=f"import-{source.id}").disabled
    assert app.button(key=f"status-{source.id}").label == "Pause"

    app.button(key=f"show-{source.id}").click().run()
    assert sources.list_sources(db)[0].hidden_at is None
    assert app.button(key=f"hide-{source.id}").label == "Hide brand"


def test_canceling_hides_nothing(db: Connection) -> None:
    source = sources.add_source(db, NewSource(kind="shopify", name="Example Brand", domain="brand.example.com"))
    app = _run(ADMIN)

    app.button(key=f"hide-{source.id}").click().run()
    app.button(key=f"cancel-hide-{source.id}").click().run()

    assert sources.list_sources(db)[0].hidden_at is None
    assert db.execute("select count(*) from jobs").fetchone() == (0,)
