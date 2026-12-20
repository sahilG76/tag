from collections.abc import Iterator
from typing import Any
from uuid import UUID

import pytest
from psycopg import Connection
from streamlit.testing.v1 import AppTest

from tag_pipeline import labels, spot_check
from tag_pipeline.admin.spot_check_page import plain
from tag_pipeline.spot_check import StyleWeight


@pytest.fixture
def db(conn: Connection, database_url: str, monkeypatch: pytest.MonkeyPatch) -> Iterator[Connection]:
    conn.execute("truncate label_batches, sources, labels cascade")
    labels.sync(conn, labels.load())
    monkeypatch.delenv("ADMIN_DEV_EMAIL", raising=False)
    monkeypatch.setenv("DATABASE_URL", database_url)
    yield conn


def _source(db: Connection, name: str) -> UUID:
    row = db.execute(
        "insert into sources (kind, name, domain) values ('shopify', %s, %s) returning id",
        (name, f"{name.lower().replace(' ', '-')}.example.com"),
    ).fetchone()
    assert row is not None
    source_id: UUID = row[0]
    return source_id


def _product(
    db: Connection,
    source_id: UUID,
    external_id: str,
    weights: dict[str, float] | None = None,
    **fields: Any,
) -> UUID:
    values: dict[str, Any] = {
        "title": external_id.title(),
        "store_name": "Example Goods",
        "url": f"https://shop.example.com/products/{external_id}",
        "currency": "USD",
        "label_version": 1,
        "image_key": f"p/{external_id}",
        **fields,
    }
    columns = ", ".join(values)
    placeholders = ", ".join(f"%({column})s" for column in values)
    row = db.execute(
        f"insert into products (source_id, external_id, {columns}) values (%(source_id)s, %(external_id)s, "
        f"{placeholders}) returning id",
        {"source_id": source_id, "external_id": external_id, **values},
    ).fetchone()
    assert row is not None
    product_id: UUID = row[0]
    for slug, weight in (weights or {}).items():
        db.execute(
            """
            insert into product_labels (product_id, label_id, weight, label_version)
            select %s, id, %s, 1 from labels where slug = %s
            """,
            (product_id, weight, slug),
        )
    return product_id


def test_sample_shows_a_products_labels_highest_weight_first(db: Connection) -> None:
    source_id = _source(db, "Example Goods")
    _product(
        db,
        source_id,
        "jacket",
        {"minimal": 0.4, "workwear": 0.9, "outerwear": 1.0},
        brand="Maker",
        department=["men", "unisex"],
        fit_note="Runs large",
    )

    [product] = spot_check.sample(db, 30, "seed")

    assert product.title == "Jacket"
    assert product.brand == "Maker"
    assert product.styles == (StyleWeight("Workwear", 0.9), StyleWeight("Minimal", 0.4))
    assert product.category == "Outerwear"
    assert product.department == ("men", "unisex")
    assert product.fit_note == "Runs large"
    assert product.url == "https://shop.example.com/products/jacket"
    assert product.image_url == "https://img.tagapp.style/p/jacket/540.webp"


def test_sample_takes_only_listed_labeled_products(db: Connection) -> None:
    source_id = _source(db, "Example Goods")
    _product(db, source_id, "labeled")
    _product(db, source_id, "unlabeled", label_version=None)
    _product(db, source_id, "unlisted", listed=False)

    assert [product.title for product in spot_check.sample(db, 30, "seed")] == ["Labeled"]


def test_sample_falls_back_to_the_store_name_and_handles_a_missing_photo(db: Connection) -> None:
    _product(db, _source(db, "Example Goods"), "plain", image_key=None)

    [product] = spot_check.sample(db, 30, "seed")

    assert (product.brand, product.image_url, product.styles, product.category) == ("Example Goods", None, (), None)


def test_sample_is_random_per_seed_limited_and_filtered_by_brand(db: Connection) -> None:
    first, second = _source(db, "First"), _source(db, "Second")
    for n in range(40):
        _product(db, first, f"first-{n}")
    _product(db, second, "second-0")

    sample = spot_check.sample(db, 30, "a")

    assert len(sample) == 30
    assert sample == spot_check.sample(db, 30, "a")
    assert [p.id for p in sample] != [p.id for p in spot_check.sample(db, 30, "b")]
    assert [p.title for p in spot_check.sample(db, 30, "a", second)] == ["Second-0"]


def test_brands_are_sources_with_labeled_products(db: Connection) -> None:
    labeled, unlabeled = _source(db, "Labeled Brand"), _source(db, "Unlabeled Brand")
    _source(db, "Empty Brand")
    _product(db, labeled, "one")
    _product(db, unlabeled, "two", label_version=None)

    assert spot_check.brands(db) == [(labeled, "Labeled Brand")]


def _render_spot_check() -> None:
    from tag_pipeline.admin import spot_check_page

    spot_check_page.render()


def test_page_shows_a_card_per_product_and_draws_a_new_sample(db: Connection) -> None:
    source_id = _source(db, "Example Goods")
    for n in range(35):
        _product(db, source_id, f"item-{n}", {"vintage": 0.75, "tops": 1.0}, image_key=None if n == 0 else f"p/{n}")

    app = AppTest.from_function(_render_spot_check, default_timeout=10).run()

    assert not app.exception
    assert app.title[0].value == "Spot-check"
    shown = [m.value for m in app.markdown if str(m.value).startswith("**Item")]
    assert len(shown) == 30
    assert ":blue-badge[Vintage 0.75]" in [m.value for m in app.markdown]
    assert "Category: **Tops** · Department: **none**" in [m.value for m in app.markdown]

    app.button[0].click().run()

    assert not app.exception
    assert [m.value for m in app.markdown if str(m.value).startswith("**Item")] != shown


def test_page_filters_by_brand(db: Connection) -> None:
    _product(db, _source(db, "First"), "first")
    second = _source(db, "Second")
    _product(db, second, "second")

    app = AppTest.from_function(_render_spot_check, default_timeout=10).run()
    app.selectbox(key="spot_check_brand").set_value(second).run()

    assert [m.value for m in app.markdown if str(m.value).startswith("**")] == ["**Second**"]


def test_page_without_labeled_products_says_so(db: Connection) -> None:
    app = AppTest.from_function(_render_spot_check, default_timeout=10).run()

    assert not app.exception
    assert app.info[0].value == "No labeled products yet."


def test_plain_escapes_markdown_in_feed_text() -> None:
    assert plain("$5 **Bold** [x](y) :red[z]") == r"\$5 \*\*Bold\*\* \[x\]\(y\) \:red\[z\]"
    assert plain("Plain Tee") == "Plain Tee"


def test_page_shows_feed_text_escaped(db: Connection) -> None:
    _product(
        db,
        _source(db, "Example Goods"),
        "tricky",
        title="$5 **Tee** :red[sale]",
        brand="[Maker](https://evil.example)",
        fit_note="Runs *small*",
    )

    app = AppTest.from_function(_render_spot_check, default_timeout=10).run()

    assert not app.exception
    assert r"**\$5 \*\*Tee\*\* \:red\[sale\]**" in [m.value for m in app.markdown]
    captions = [c.value for c in app.caption]
    assert r"\[Maker\]\(https\:\/\/evil\.example\)" in captions
    assert r"Fit note: Runs \*small\*" in captions
