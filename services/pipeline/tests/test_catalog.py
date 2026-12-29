from collections.abc import Iterator
from typing import Any
from uuid import UUID

import pytest
from psycopg import Connection
from psycopg.rows import dict_row

from tag_pipeline import labeling
from tag_pipeline.catalog import EmptyFeedError, FeedImage, FeedProduct, SourceGoneError, write_feed


@pytest.fixture
def db(conn: Connection) -> Iterator[Connection]:
    conn.execute("truncate sources cascade")
    yield conn


@pytest.fixture
def source_id(db: Connection) -> UUID:
    row = db.execute(
        "insert into sources (kind, name, domain) values ('shopify', 'Example Goods', 'shop.example.com') returning id"
    ).fetchone()
    assert row is not None
    source: UUID = row[0]
    return source


def product(external_id: str = "1", **changes: Any) -> FeedProduct:
    fields: dict[str, Any] = {
        "external_id": external_id,
        "handle": f"product-{external_id}",
        "title": f"Product {external_id}",
        "brand": "Example Goods",
        "url": f"https://shop.example.com/products/product-{external_id}",
        "price_cents": 5000,
        "currency": "USD",
        "department": [],
        "available": True,
        "images": [FeedImage(url=f"https://cdn.example.com/{external_id}.jpg", width=800, height=1000)],
        "description": "<p>Nice.</p>",
        "product_type": "Shirts",
    }
    return FeedProduct(**{**fields, **changes})


def rows(db: Connection) -> dict[str, dict[str, Any]]:
    with db.cursor(row_factory=dict_row) as cur:
        found = cur.execute("select * from products order by external_id").fetchall()
    return {row["external_id"]: row for row in found}


def without_last_seen(products: dict[str, dict[str, Any]]) -> dict[str, dict[str, Any]]:
    return {key: {k: v for k, v in row.items() if k != "last_seen_at"} for key, row in products.items()}


def test_the_content_hash_formula_is_pinned_because_changing_it_relabels_the_whole_catalog() -> None:
    assert product("1").content_hash() == "564e51f5fabbc7168cd3329ad92dcd4917c0a756b5b875ac256e126fe8a0a5ae"


def test_inserts_new_products(db: Connection, source_id: UUID) -> None:
    report = write_feed(db, source_id, [product("1", tags=["Linen", "Summer"]), product("2", department=["women"])])

    assert report is not None
    assert (report.seen, report.inserted, report.changed, report.invalid, report.unavailable) == (2, 2, 0, 0, 0)
    stored = rows(db)
    assert stored["1"]["store_name"] == "Example Goods"
    assert stored["1"]["listed"] is True
    assert stored["1"]["availability"] == "available"
    assert stored["1"]["source_images"] == [{"url": "https://cdn.example.com/1.jpg", "width": 800, "height": 1000}]
    assert stored["1"]["content_hash"] == product("1").content_hash()
    assert (stored["1"]["description"], stored["1"]["product_type"]) == ("<p>Nice.</p>", "Shirts")
    assert stored["1"]["retailer_tags"] == ["Linen", "Summer"]
    assert stored["1"]["text_imported_at"] is not None
    assert stored["2"]["department"] == ["women"]
    last_import = db.execute("select last_import_at from sources").fetchone()
    assert last_import == (report.started_at,)


def test_a_rerun_changes_nothing(db: Connection, source_id: UUID) -> None:
    feed = [product("1"), product("2")]
    write_feed(db, source_id, feed)
    before = rows(db)

    report = write_feed(db, source_id, feed)

    assert report is not None
    assert (report.inserted, report.changed, report.invalid, report.unavailable) == (0, 0, 0, 0)
    after = rows(db)
    assert without_last_seen(after) == without_last_seen(before)
    assert all(after[key]["last_seen_at"] > before[key]["last_seen_at"] for key in after)


@pytest.mark.parametrize(
    "change",
    [
        {"title": "Renamed"},
        {"description": "<p>New copy.</p>"},
        {"product_type": "Jackets"},
        {"images": [FeedImage(url="https://cdn.example.com/1.jpg?v=2", width=800, height=1000)]},
    ],
)
def test_a_content_change_counts_as_changed(db: Connection, source_id: UUID, change: dict[str, Any]) -> None:
    write_feed(db, source_id, [product("1")])

    report = write_feed(db, source_id, [product("1", **change)])

    assert report is not None
    assert (report.inserted, report.changed) == (0, 1)
    assert rows(db)["1"]["content_hash"] == product("1", **change).content_hash()


def test_colors_fill_in_without_relabeling_or_recopying(db: Connection, source_id: UUID) -> None:
    write_feed(db, source_id, [product("1")])
    db.execute(
        "update products set label_version = %s, labeled_content_hash = content_hash, images_source = source_images",
        (labeling.LABEL_VERSION,),
    )
    before = rows(db)["1"]

    report = write_feed(db, source_id, [product("1", colors=["black", "white"])])

    assert report is not None
    assert report.changed == 0
    stored = rows(db)["1"]
    assert (before["colors"], stored["colors"]) == ([], ["black", "white"])
    unchanged = before.keys() - {"colors", "last_seen_at"}
    assert {key: stored[key] for key in unchanged} == {key: before[key] for key in unchanged}
    assert labeling.pending_products(db, 10) == []


def test_price_and_availability_update_without_counting_as_changed(db: Connection, source_id: UUID) -> None:
    write_feed(db, source_id, [product("1")])

    report = write_feed(db, source_id, [product("1", price_cents=3900, available=False)])

    assert report is not None
    assert report.changed == 0
    stored = rows(db)["1"]
    assert (stored["price_cents"], stored["availability"]) == (3900, "unavailable")


@pytest.mark.parametrize(
    "broken",
    [
        {"images": []},
        {"images": [FeedImage(url="http://cdn.example.com/1.jpg")]},
        {"title": ""},
        {"price_cents": None},
        {"price_cents": 0},
        {"url": "shop.example.com/products/1"},
    ],
)
def test_invalid_products_are_stored_unlisted_and_counted(
    db: Connection, source_id: UUID, broken: dict[str, Any]
) -> None:
    report = write_feed(db, source_id, [product("1"), product("2", **broken)])

    assert report is not None
    assert report.invalid == 1
    assert rows(db)["2"]["listed"] is False
    assert rows(db)["1"]["listed"] is True


def test_a_fixed_product_is_listed_again(db: Connection, source_id: UUID) -> None:
    write_feed(db, source_id, [product("1", price_cents=None)])

    write_feed(db, source_id, [product("1")])

    assert rows(db)["1"]["listed"] is True


def test_a_product_missing_for_two_runs_becomes_unavailable(db: Connection, source_id: UUID) -> None:
    write_feed(db, source_id, [product("1"), product("2")])

    first_miss = write_feed(db, source_id, [product("1")])
    assert first_miss is not None
    assert first_miss.unavailable == 0
    assert rows(db)["2"]["availability"] == "available"

    second_miss = write_feed(db, source_id, [product("1")])
    assert second_miss is not None
    assert second_miss.unavailable == 1
    assert rows(db)["2"]["availability"] == "unavailable"
    assert rows(db)["1"]["availability"] == "available"


def test_a_product_back_in_the_feed_is_available_again(db: Connection, source_id: UUID) -> None:
    write_feed(db, source_id, [product("1"), product("2")])
    write_feed(db, source_id, [product("1")])
    write_feed(db, source_id, [product("1")])

    write_feed(db, source_id, [product("1"), product("2")])

    assert rows(db)["2"]["availability"] == "available"


def test_missing_products_of_other_sources_are_untouched(db: Connection, source_id: UUID) -> None:
    other = db.execute(
        "insert into sources (kind, name, domain) values ('shopify', 'Other', 'other.example.com') returning id"
    ).fetchone()
    assert other is not None
    write_feed(db, other[0], [product("9")])

    for _ in range(3):
        write_feed(db, source_id, [product("1")])

    assert rows(db)["9"]["availability"] == "available"


def test_a_department_the_feed_omits_keeps_its_stored_value(db: Connection, source_id: UUID) -> None:
    write_feed(db, source_id, [product("1")])
    db.execute("update products set department = '{women}'")

    write_feed(db, source_id, [product("1")])
    assert rows(db)["1"]["department"] == ["women"]

    write_feed(db, source_id, [product("1", department=["men"])])
    assert rows(db)["1"]["department"] == ["men"]


def womens_store(size: int = 100) -> list[FeedProduct]:
    return [product(f"known-{number}", product_type="Dresses", department=["women"]) for number in range(size)]


def test_a_missing_department_is_read_from_the_product_type_title_or_url(db: Connection, source_id: UUID) -> None:
    write_feed(
        db,
        source_id,
        [
            product("type", product_type="Women:Bras"),
            product("title", title="Men's Tee"),
            product("url", handle="boxy-tee-mens"),
            product("none"),
        ],
    )

    stored = rows(db)
    assert {key: stored[key]["department"] for key in ("type", "title", "url", "none")} == {
        "type": ["women"],
        "title": ["men"],
        "url": ["men"],
        "none": [],
    }


def test_stored_departments_win_over_the_text_unless_the_title_names_women(db: Connection, source_id: UUID) -> None:
    feed = [
        product("tagged", title="Men's Tee", department=["unisex"]),
        product("tagged-womens", title="Women's Tee", department=["unisex"]),
        product("labeled"),
    ]
    write_feed(db, source_id, feed)
    db.execute("update products set department = '{unisex}' where external_id = 'labeled'")

    write_feed(db, source_id, [*feed[:2], product("labeled", title="Men's Tee")])

    assert {key: row["department"] for key, row in rows(db).items()} == {
        "tagged": ["unisex"],
        "tagged-womens": ["women"],
        "labeled": ["unisex"],
    }


def test_unisex_products_at_a_womens_store_become_womens_on_every_import(db: Connection, source_id: UUID) -> None:
    feed = [
        *womens_store(),
        product("jeans", product_type="Jeans", department=["unisex"]),
        product("bag", product_type="Bags", department=["unisex"]),
        product("mens", product_type="Jeans", department=["men", "unisex"]),
        product("vase", product_type="Home", title="Vase", department=["unisex"]),
    ]

    for _ in range(2):
        write_feed(db, source_id, feed)

        stored = rows(db)
        assert {key: stored[key]["department"] for key in ("jeans", "bag", "mens", "vase")} == {
            "jeans": ["women"],
            "bag": ["women"],
            "mens": ["men", "unisex"],
            "vase": ["unisex"],
        }


def test_products_marked_unisex_and_womens_stay_so_only_at_a_mostly_mens_store(db: Connection, source_id: UUID) -> None:
    both = product("both", department=["unisex", "women"])
    mens = [product(f"mens-{number}", department=["men"]) for number in range(100)]

    write_feed(db, source_id, [both])
    assert rows(db)["both"]["department"] == ["women"]

    write_feed(db, source_id, [both, *mens])
    assert rows(db)["both"]["department"] == ["unisex", "women"]


def test_unisex_products_at_a_mixed_store_stay_unisex(db: Connection, source_id: UUID) -> None:
    mens = [product(f"mens-{number}", department=["men"]) for number in range(20)]

    write_feed(db, source_id, [*womens_store(), *mens, product("jeans", product_type="Jeans", department=["unisex"])])

    assert rows(db)["jeans"]["department"] == ["unisex"]


def test_products_without_a_department_at_a_womens_store_become_womens_except_home_goods_and_gift_cards(
    db: Connection, source_id: UUID
) -> None:
    feed = [
        product("dress", product_type="Dresses"),
        product("mens", product_type="Men's Shirts"),
        product("vase", product_type="Home", title="Vase"),
        product("hat", product_type="Hats", title="Hat"),
        product("gift-card", product_type="Gift Cards", title="Gift Card", department=["unisex"]),
    ]

    write_feed(db, source_id, [*womens_store(), *feed])

    stored = rows(db)
    assert {item.external_id: stored[item.external_id]["department"] for item in feed} == {
        "dress": ["women"],
        "mens": ["men"],
        "vase": [],
        "hat": ["women"],
        "gift-card": ["unisex"],
    }


def test_clothing_at_a_mixed_store_stays_without_a_department(db: Connection, source_id: UUID) -> None:
    mens = [product(f"mens-{number}", department=["men"]) for number in range(20)]

    write_feed(db, source_id, [*womens_store(), *mens, product("dress", product_type="Dresses")])

    assert rows(db)["dress"]["department"] == []


def test_a_stores_home_goods_do_not_count_toward_its_department(db: Connection, source_id: UUID) -> None:
    vases = [product(f"vase-{n}", product_type="Home", title="Vase", department=["unisex"]) for n in range(50)]

    write_feed(db, source_id, [*womens_store(), *vases, product("dress", product_type="Dresses")])

    assert rows(db)["dress"]["department"] == ["women"]


def test_a_listed_product_the_run_did_not_read_gets_a_department_too(db: Connection, source_id: UUID) -> None:
    write_feed(db, source_id, [product("unread", product_type="Dresses")])

    write_feed(db, source_id, womens_store(), complete=False)

    assert rows(db)["unread"]["department"] == ["women"]


def test_one_stores_department_does_not_reach_another_store(db: Connection, source_id: UUID) -> None:
    other = db.execute(
        "insert into sources (kind, name, domain) values ('shopify', 'Other', 'other.example.com') returning id"
    ).fetchone()
    assert other is not None
    write_feed(db, other[0], [product("elsewhere", product_type="Dresses")])

    write_feed(db, source_id, womens_store())

    assert rows(db)["elsewhere"]["department"] == []


def test_a_repeated_external_id_keeps_the_first(db: Connection, source_id: UUID) -> None:
    report = write_feed(db, source_id, [product("1"), product("1", title="Duplicate")])

    assert report is not None
    assert report.seen == 1
    assert rows(db)["1"]["title"] == "Product 1"


def test_a_paused_source_is_not_written(db: Connection, source_id: UUID) -> None:
    db.execute("update sources set status = 'paused'")

    assert write_feed(db, source_id, [product("1")]) is None
    assert rows(db) == {}
    assert db.execute("select last_import_at from sources").fetchone() == (None,)


def test_an_empty_feed_is_refused(db: Connection, source_id: UUID) -> None:
    write_feed(db, source_id, [product("1")])

    with pytest.raises(EmptyFeedError):
        write_feed(db, source_id, [])
    with pytest.raises(EmptyFeedError):
        write_feed(db, source_id, [])

    assert rows(db)["1"]["availability"] == "available"


def test_a_deleted_source_raises(db: Connection) -> None:
    with pytest.raises(SourceGoneError):
        write_feed(db, UUID(int=1), [product("1")])
