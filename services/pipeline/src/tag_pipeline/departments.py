"""Rules for a product's department, on top of what its store's tags and labeling gave.

`from_product` uses the product alone: a missing department comes from its own text (`named`), and one that the
product's own text shows is women's becomes women's. `from_store` then uses the store's clothing: clothing and shoes
with none (`is_clothing`) get the store's department (`of_store`), products at a women's store that are unisex or have
none become women's, and so do products marked both unisex and women's, unless the store sells mostly men's
(`is_mostly_mens`). A product marked men's always keeps its departments.
"""

import re
from collections import Counter

STORE_SHARE = 0.9
"""The share of a store's clothing with a known department that must have the same one."""

MOSTLY_MENS_SHARE = 0.5
"""A store sells mostly men's when more than this share of its clothing with one department is men's."""

STORE_MIN_KNOWN = 100
"""The fewest clothing products with a known department that say anything about their store."""

_IN_TYPE = {
    "men": "men",
    "mens": "men",
    "man": "men",
    "male": "men",
    "women": "women",
    "womens": "women",
    "woman": "women",
    "female": "women",
    "ladies": "women",
    "unisex": "unisex",
}
_NAME_PARTS = {"men", "man", "woman"}
_IN_TITLE_OR_URL = {word: department for word, department in _IN_TYPE.items() if word not in _NAME_PARTS}
_POSSESSIVE = re.compile(r"\b((?:wo)?men)[' -]s\b")

_CLOTHING = re.compile(
    r"""\b(?:
    tops?|tees?|t-?\ ?shirts?|shirts?|polos?|blouses?|tanks?|camis?|bodysuits?|corsets?|bustiers?|sweaters?
    |sweatshirts?|hoodies?|cardigans?|pullovers?|crewnecks?|knitwear|shrugs?|vests?|jackets?|coats?|blazers?|outerwear
    |dress(?:es)?|gowns?|skirts?|skorts?|pants?|trousers?|jeans?|denim|leggings?|joggers?|sweatpants?|shorts?|bottoms?
    |jumpsuits?|rompers?|playsuits?|overalls?|onesies?|costumes?|robes?|sleepwear|pajamas?|lingerie|underwear|bras?
    |bralettes?|thongs?|swim(?:suits?|wear)?|bikinis?|tankinis?|midkinis?|one[ -]pieces?|cover[ -]?ups?|sarongs?
    |shoes?|footwear|sneakers?|boots?|booties|sandals?|heels?|platforms?|loafers?
    )\b""",
    re.VERBOSE,
)
_HOME_OR_BEAUTY = re.compile(
    r"\b(?:home|homeware|bedding|sheets?|towels?|blankets?|pillows?|duvets?|beauty|soaps?|candles?)\b"
)
_ACCESSORY = re.compile(
    r"""\b(?:
    accessor(?:y|ies)|hats?|caps?|beanies?|scarf|scarves|gloves?|socks?|belts?|bags?|handbags?|wallets?|pouch(?:es)?
    |jewelry|sunglasses|wigs?
    )\b""",
    re.VERBOSE,
)
_KIDS_OR_PETS = re.compile(r"\b(?:girls|girl's|boys|boy's|kids?|toddlers?|infants?|newborns?|children|pets?)\b")
_GIFT_CARD = re.compile(r"\bgift[ -]?cards?\b")
_WOMENS_CODE = re.compile(r"/f$")


def _plain(text: str) -> str:
    return text.lower().replace("\u2019", "'")


def _is_for_no_adult(kind: str, name: str) -> bool:
    return any(_KIDS_OR_PETS.search(text) or _GIFT_CARD.search(text) for text in (kind, name))


def _words(text: str, words: dict[str, str]) -> set[str]:
    found = re.findall(r"[a-z]+", _POSSESSIVE.sub(r"\1s", _plain(text)))
    return {words[word] for word in found if word in words}


def named(product_type: str, title: str, handle: str | None) -> list[str]:
    """Departments the product's own text names, from the first of product type, title and URL that names any.

    `men`, `man` and `woman` count only in the product type: in titles and URLs they are often part of a name,
    such as X-Men.

    Args:
        product_type: The store's product type.
        title: Product title.
        handle: The store's URL slug, when it has one.

    Returns:
        The distinct departments among men, women and unisex, sorted; empty when the text names none.
    """
    for text, words in ((product_type, _IN_TYPE), (title, _IN_TITLE_OR_URL), (handle or "", _IN_TITLE_OR_URL)):
        if departments := _words(text, words):
            return sorted(departments)
    return []


def is_clothing(product_type: str, title: str) -> bool:
    """Whether a product is adult clothing or shoes, by its product type, or by its title when the type doesn't say.

    Accessories such as hats, scarves and bags don't count: stores that sell one department often sell them to
    everyone.

    Args:
        product_type: The store's product type.
        title: Product title.

    Returns:
        False for accessories, home, beauty, kids' and pets' products and gift cards, and when neither text says.
    """
    kind, name = _plain(product_type), _plain(title)
    if _is_for_no_adult(kind, name):
        return False
    if _CLOTHING.search(kind):
        return True
    text = f"{kind} {name}"
    return bool(_CLOTHING.search(name)) and not _HOME_OR_BEAUTY.search(text) and not _ACCESSORY.search(text)


def _is_worn_or_carried(product_type: str, title: str) -> bool:
    kind, name = _plain(product_type), _plain(title)
    if _is_for_no_adult(kind, name):
        return False
    return bool(_CLOTHING.search(kind)) or not _HOME_OR_BEAUTY.search(f"{kind} {name}")


def from_product(department: list[str], product_type: str, title: str, handle: str | None) -> list[str]:
    """A product's department from its stored one and its own text.

    A product not marked men's is women's when its title names women and not men, or when its product type ends in
    the store's women's code, such as `Merino Wool Crew/F`.

    Args:
        department: The stored departments; empty when there are none.
        product_type: The store's product type.
        title: Product title.
        handle: The store's URL slug, when it has one.

    Returns:
        Women alone when either is true, else the stored departments, or the ones the text names when none
        are stored.
    """
    known = department or named(product_type, title, handle)
    if "men" in known:
        return known
    in_title = _words(title, _IN_TITLE_OR_URL)
    if ("women" in in_title and "men" not in in_title) or _WOMENS_CODE.search(_plain(product_type).strip()):
        return ["women"]
    return known


def from_store(
    department: list[str], store: list[str], product_type: str, title: str, *, mostly_mens: bool = False
) -> list[str]:
    """A product's department once its store's is known.

    Args:
        department: The product's departments from `from_product`.
        store: The store's department from `of_store`.
        product_type: The store's product type.
        title: Product title.
        mostly_mens: Whether the store sells mostly men's, from `is_mostly_mens`.

    Returns:
        The store's department for clothing and shoes with none. Women alone for products at a women's store that are
        unisex or have none, accessories included but not home, beauty, kids' or pets' products or gift cards. Women
        alone for products marked both unisex and women's, unless the store sells mostly men's. Otherwise
        `department`.
    """
    if set(department) == {"unisex", "women"} and not mostly_mens:
        return ["women"]
    if department in ([], ["unisex"]) and store == ["women"] and _is_worn_or_carried(product_type, title):
        return store
    if not department and is_clothing(product_type, title):
        return store
    return department


def of_store(known: list[list[str]]) -> list[str]:
    """The department nearly all of a store's clothing shares.

    Args:
        known: The departments of each of the store's clothing products that has any.

    Returns:
        That department, or an empty list when fewer than `STORE_MIN_KNOWN` products are known or no department
        reaches `STORE_SHARE` of them.
    """
    if len(known) < STORE_MIN_KNOWN:
        return []
    [(department, count)] = Counter(tuple(departments) for departments in known).most_common(1)
    return list(department) if count >= STORE_SHARE * len(known) else []


def is_mostly_mens(known: list[list[str]]) -> bool:
    """Whether most of a store's clothing with one department is men's.

    Args:
        known: The departments of each of the store's clothing products that has any.

    Returns:
        False when fewer than `STORE_MIN_KNOWN` products have exactly one department.
    """
    single = [departments for departments in known if len(departments) == 1]
    return len(single) >= STORE_MIN_KNOWN and single.count(["men"]) > MOSTLY_MENS_SHARE * len(single)
