import pytest

from tag_pipeline import departments


@pytest.mark.parametrize(
    ("product_type", "title", "handle", "named"),
    [
        ("Women:Bottoms:Leggings", "Airlift Legging", "w5766r-airlift-legging", ["women"]),
        ("Men:Outerwear:Jackets", "Alpha Shell Jacket", None, ["men"]),
        ("woman top", "Podium Asymmetric Top Red", "julietta-top-red", ["women"]),
        ("footwear", "Men's Suede Mary Jane", "suede-mary-jane", ["men"]),
        ("footwear", "Women\u2019s Suede Mary Jane", "suede-mary-jane", ["women"]),
        ("Accessories:Socks", "Unisex Half-Crew Sock", "a0480u-sock", ["unisex"]),
        ("", "Heavy Organic Boxy Tee", "heavy-organic-boxy-tee-male", ["men"]),
        ("", "Notable Beanie", "notable-beanie-women-s", ["women"]),
        ("", "Men's and Women's Crew", None, ["men", "women"]),
        ("Women:Outerwear:Jackets", "Puffer Jacket", "puffer-jacket-mens", ["women"]),
    ],
)
def test_the_store_names_a_department_in_type_then_title_then_url(
    product_type: str, title: str, handle: str | None, named: list[str]
) -> None:
    assert departments.named(product_type, title, handle) == named


@pytest.mark.parametrize(
    ("product_type", "title", "handle"),
    [
        ("Dresses", "Slip Dress", "slip-dress"),
        ("Tops", "X-Men Tee", "x-men-tee"),
        ("Costumes", "Superheroine Costume", "wonder-woman"),
        ("Tops", "Iron Man Tee", "iron-man-tee"),
        ("Tops", "Basic Girl Hoodie", "basic-girl-hoodie"),
        ("Sheets", "Percale Sheet Set", None),
    ],
)
def test_no_department_is_read_from_text_that_does_not_name_one_plainly(
    product_type: str, title: str, handle: str | None
) -> None:
    assert departments.named(product_type, title, handle) == []


@pytest.mark.parametrize(
    ("product_type", "title"),
    [
        ("DRESSES", "Adelina Dress | Still Life"),
        ("SWIM SHORTS", "Swim Short with Tie Belt"),
        ("Bikini-New", "Boho Rhapsody Set"),
        ("Costumes", "Pop Star Costume and Wig Set"),
        ("Platforms", "Destruct Mid Calf Boots"),
        ("", "Vampire Countess Maxi Robe"),
        ("Unpublished", "Jolly Nights Plaid T Shirt"),
    ],
)
def test_clothing_and_shoes_are_recognized(product_type: str, title: str) -> None:
    assert departments.is_clothing(product_type, title)


@pytest.mark.parametrize(
    ("product_type", "title"),
    [
        ("HOME - PRODUCED", "Cashmere Blanket"),
        ("HOME - PRODUCED", "Dress Print Napkins"),
        ("Sheets", "Percale Flat Sheet"),
        ("soap", "Liquid Castile Soap"),
        ("Hat", "Denim Cadet Hat"),
        ("ACCESSORIES", "Cashmere Hood Scarf"),
        ("FASHION HANDBAGS", "Tommy Beaded Bag"),
        ("Other", "Pigtails Costume Wig"),
        ("STAUD PET", "Pet Hampton Sweater"),
        ("Girls One Piece-New", "Leaf Ruffled One Piece Swimsuit"),
        ("Tops", "Girls' Heart Print Sweater"),
        ("Kids Tops & T-Shirts", "Mini Dream Tee"),
        ("Campaign", "campaign 13"),
        ("", ""),
    ],
)
def test_home_beauty_accessories_kids_and_pets_are_not_clothing(product_type: str, title: str) -> None:
    assert not departments.is_clothing(product_type, title)


def test_a_store_has_a_department_when_nearly_all_its_clothing_shares_one() -> None:
    assert departments.of_store([["women"]] * 90 + [["unisex"]] * 10) == ["women"]
    assert departments.of_store([["men"]] * 100) == ["men"]


def test_a_mixed_store_has_no_department() -> None:
    assert departments.of_store([["women"]] * 89 + [["men"]] * 11) == []
    assert departments.of_store([["women"]] * 89 + [["men", "women"]] * 11) == []


def test_a_store_with_too_little_known_clothing_has_no_department() -> None:
    assert departments.of_store([["women"]] * 99) == []
    assert departments.of_store([]) == []
