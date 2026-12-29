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


@pytest.mark.parametrize(
    ("department", "product_type", "title"),
    [
        (["unisex"], "SS Knit Top", "Women's Mesh Tee in Black"),
        ([], "Socks", "Women\u2019s Grip Sock"),
        (["unisex"], "CS5089/Merino Wool Turtleneck/F", "Merino Wool Turtleneck"),
        ([], "Organic Relaxed Sweatsuit/F", "Organic Relaxed Sweatsuit"),
    ],
)
def test_a_product_that_shows_it_is_womens_becomes_womens(department: list[str], product_type: str, title: str) -> None:
    assert departments.from_product(department, product_type, title, None) == ["women"]


@pytest.mark.parametrize(
    ("department", "product_type", "title"),
    [
        (["men"], "Tops", "Women's Tee"),
        (["men", "unisex"], "Merino Wool Crew/F", "Merino Wool Crew"),
        (["men", "unisex", "women"], "Sunglasses", "Sunglasses 01"),
        (["men", "women"], "Tops", "Women's Tee"),
        (["unisex"], "Tops", "Men's and Women's Crew"),
        (["unisex"], "Costumes", "Wonder Woman Costume"),
        (["unisex"], "Merino Wool Crew/M", "Merino Wool Crew"),
        (["unisex"], "Bucket Hat/U", "Bucket Hat"),
        (["unisex"], "Tops", "Boxy Tee"),
    ],
)
def test_other_products_keep_their_stored_departments(department: list[str], product_type: str, title: str) -> None:
    assert departments.from_product(department, product_type, title, None) == department


def test_a_missing_department_that_the_type_names_mens_stays_mens() -> None:
    assert departments.from_product([], "Men:Tops", "Women's World Cup Tee", None) == ["men"]


@pytest.mark.parametrize(
    ("product_type", "title"),
    [
        ("FLARED JEANS", "Low Rise Slouchy Flare Jeans"),
        ("Sunglasses", "Cat Eye Sunglasses"),
        ("Bags & Wallets", "Polka Dot Shoulder Bag"),
        ("", "Matte Patched Platform Boots"),
    ],
)
def test_clothing_and_accessories_at_a_womens_store_become_womens(product_type: str, title: str) -> None:
    assert departments.from_store([], ["women"], product_type, title) == ["women"]
    assert departments.from_store(["unisex"], ["women"], product_type, title) == ["women"]


@pytest.mark.parametrize(
    ("product_type", "title"),
    [
        ("HOME - OOAK", "Ceramic Coasters"),
        ("Beauty", "Lip Balm"),
        ("", "Scented Candle"),
        ("STAUD PET", "Beaded Dog Collar"),
        ("Pet Clothes", "Fair Isle Pet T Shirt"),
        ("Kids Tops", "Mini Tee"),
        ("Gift Cards", "Bad Elf Gift Card"),
        ("", "E-Gift Card"),
        ("Giftcard", "Denim Jacket Fund"),
    ],
)
def test_home_beauty_kids_pet_products_and_gift_cards_at_a_womens_store_do_not_change(
    product_type: str, title: str
) -> None:
    assert departments.from_store([], ["women"], product_type, title) == []
    assert departments.from_store(["unisex"], ["women"], product_type, title) == ["unisex"]


@pytest.mark.parametrize("store", [[], ["men"], ["unisex"]])
def test_unisex_products_at_any_other_store_stay_unisex(store: list[str]) -> None:
    assert departments.from_store(["unisex"], store, "Jeans", "Flare Jeans") == ["unisex"]


@pytest.mark.parametrize("department", [["men"], ["men", "unisex"], ["men", "women"]])
def test_a_womens_store_never_changes_a_product_marked_mens(department: list[str]) -> None:
    assert departments.from_store(department, ["women"], "Jeans", "Flare Jeans") == department


def test_a_product_marked_unisex_and_womens_becomes_womens_unless_the_store_sells_mostly_mens() -> None:
    marked = ["unisex", "women"]
    assert departments.from_store(marked, [], "Bottoms", "Cinch Sweatpants") == ["women"]
    assert departments.from_store(marked, [], "Bottoms", "Cinch Sweatpants", mostly_mens=True) == marked


def test_a_store_sells_mostly_mens_when_over_half_its_one_department_clothing_is_mens() -> None:
    assert departments.is_mostly_mens([["men"]] * 51 + [["unisex"]] * 49)
    assert departments.is_mostly_mens([["men"]] * 51 + [["women"]] * 49 + [["unisex", "women"]] * 50)
    assert not departments.is_mostly_mens([["men"]] * 50 + [["women"]] * 50)
    assert not departments.is_mostly_mens([["men"]] * 99 + [["unisex", "women"]] * 50)


@pytest.mark.parametrize("store", [[], ["men"], ["unisex"]])
def test_accessories_without_a_department_at_any_other_store_stay_without_one(store: list[str]) -> None:
    assert departments.from_store([], store, "Sunglasses", "Cat Eye Sunglasses") == []
