import pytest

from tag_pipeline import colors


@pytest.mark.parametrize(
    ("name", "expected"),
    [
        ("Black", ["black"]),
        ("Washed Black", ["black"]),
        ("Spruce Green", ["green"]),
        ("Espresso", ["brown"]),
        ("Bone", ["beige"]),
        ("Off White", ["white"]),
        ("OFF-WHITE", ["white"]),
        ("Navy", ["blue"]),
        ("DENIM", ["blue"]),
        ("Olive", ["green"]),
        ("Burgundy", ["red"]),
        ("LIGHT-GRAY-MELANGE", ["gray"]),
        ("Red Tangerine", ["red"]),
        ("Olive Night Black", ["black"]),
        ("Black Cherry", ["red"]),
        ("Black/White", ["black", "white"]),
        ("BLACK-AND-WHITE", ["black", "white"]),
        ("Black-White", ["black", "white"]),
        ("Green/Navy", ["green", "blue"]),
        ("Black/Aurora", ["black"]),
        ("Navy with Red Binding", ["blue"]),
        ("Taupe/Dark Slate/Deep Ocean", ["multicolor"]),
        ("Multi", ["multicolor"]),
        ("Rainbow Stripe", ["multicolor"]),
        ("Gold", []),
        ("Rose Gold", []),
        ("White Gold", []),
        ("Silver", []),
        ("Gold/Black", ["black"]),
        ("Aurora", []),
        ("Camo", []),
        ("Green Camo", ["green"]),
        ("Off White/Camo", ["white"]),
        ("Stone", ["beige"]),
        ("Stone Wash", []),
        ("STONE-WASHED", []),
        ("Light Stone Wash", []),
        ("Stone Wash Blue", ["blue"]),
        ("Pink Multi", ["multicolor"]),
        ("Black Multi", ["multicolor"]),
        ("Black Multi-Pack", ["black"]),
        ("Black Silver", ["black"]),
        ("Black Gold", ["black"]),
        ("Yellow Gold", []),
        ("Orange County", []),
        ("Pink Floyd", []),
        ("Old Navy", []),
        ("Brown University", []),
        ("Rose", ["pink"]),
        ("Rose Print", []),
        ("Black Rose Print", ["black"]),
        ("Black Print", ["black"]),
        ("Blackout", ["black"]),
        ("Redwood", []),
        ("", []),
    ],
)
def test_color_names(name: str, expected: list[str]) -> None:
    assert colors.from_name(name) == expected


@pytest.mark.parametrize(
    ("title", "expected"),
    [
        ("Pullover Hoodie - Washed Indigo", ["blue"]),
        ("The Crawford Sweater in Dark Forest Twist", ["green"]),
        ("STRIPES LONG SLEEVES (BLACK/WHITE)", ["black", "white"]),
        ("Sunglass 01 - Storm Grey - Green", ["gray", "green"]),
        ("Brigina Mini Dress with Lace Trim in Black", ["black"]),
        ("Straight Jean in Raw Denim", []),
        ("Relaxed Shirt - Kelly", []),
        ("Red Wing Heritage Boot", []),
        ("Olive & June Nail Set", []),
        ("Blue Note Tee", []),
        ("Wool Overshirt", []),
    ],
)
def test_titles_name_a_color_only_where_stores_put_it(title: str, expected: list[str]) -> None:
    assert colors.from_title(title) == expected


@pytest.mark.parametrize(
    ("tags", "expected"),
    [
        (["color:Black", "sale"], ["black"]),
        (["Color:Gravel:Color", "ColorGroup:Beige"], ["beige"]),
        (["color_GREEN"], ["green"]),
        (["Black"], ["black"]),
        (["color:Black", "Primary Color: Black"], ["black"]),
        (["color_BLACK", "color_PINK"], []),
        (["khaki knit", "Black Friday", "blue-light"], []),
        (["color:hyewon-top-purple swatch:https://shop.example.com/hyewon-purple.jpg"], []),
        (["color_NATURAL"], []),
        ([], []),
    ],
)
def test_tags_count_only_when_they_name_one_color(tags: list[str], expected: list[str]) -> None:
    assert colors.from_tags(tags) == expected


def test_the_shown_color_wins_over_the_title_the_tags_and_the_variants() -> None:
    found = colors.of_product("Tee - Blue", ["color:Green"], ["Red"], [["Red"], ["Black"]])

    assert found == ["red"]


def test_an_unknown_shown_color_falls_back_to_the_title_then_the_tags() -> None:
    assert colors.of_product("Tee - Blue", ["color:Green"], ["Aurora"], []) == ["blue"]
    assert colors.of_product("Tee", ["color:Green"], ["Aurora"], []) == ["green"]


def test_an_unknown_shown_color_never_takes_the_other_variants_colors() -> None:
    assert colors.of_product("Tee", [], ["Aurora"], [["Aurora"], ["Black"]]) == []


def test_in_stock_variants_count_when_the_shown_color_is_not_given() -> None:
    assert colors.of_product("Tee", [], None, [["Red"], ["Black"]]) == ["black", "red"]


def test_a_metallic_stays_empty_whatever_the_tags_say() -> None:
    assert colors.of_product("Hoops", ["color:Yellow"], ["Gold"], []) == []
    assert colors.of_product("Hoops in Silver", ["color:Grey"], None, []) == []


def test_camo_leaves_the_color_to_the_title_and_tags() -> None:
    assert colors.of_product("Hat", [], ["Camo"], []) == []
    assert colors.of_product("Hat", ["color:Green"], ["Camo"], []) == ["green"]


def test_a_stone_wash_leaves_the_color_to_the_tags() -> None:
    assert colors.of_product("Jean", ["color:Blue"], ["Light Stone Wash"], []) == ["blue"]


@pytest.mark.parametrize("own_names", [["Black Diamond"], ["blackdiamond"], ["BLACK-DIAMOND"]])
def test_the_products_own_brand_or_store_is_not_a_color(own_names: list[str]) -> None:
    assert colors.of_product("Climbing Pant - Black Diamond", [], None, [], own_names) == []
    assert colors.of_product("Black Diamond Pant - Red", [], None, [], own_names) == ["red"]
    assert colors.of_product("Climbing Pant", [], ["Black"], [], own_names) == ["black"]


def test_a_tag_that_is_the_brand_is_not_a_color() -> None:
    assert colors.of_product("Hoodie", ["Pink"], None, [], ["PINK"]) == []
    assert colors.of_product("Hoodie", ["Pink", "color:Black"], None, [], ["PINK"]) == ["black"]
