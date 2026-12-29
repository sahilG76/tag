"""Rules for a product's department when neither its store's tags nor labeling gave one.

First what the product's own text names (`named`), then, for clothing and shoes only (`is_clothing`), the store's
department (`of_store`). Anything else keeps no department.
"""

import re
from collections import Counter

STORE_SHARE = 0.9
"""The share of a store's clothing with a known department that must have the same one."""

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
_NOT_CLOTHING = re.compile(
    r"""\b(?:
    home|homeware|bedding|sheets?|towels?|blankets?|pillows?|duvets?|beauty|soaps?|candles?
    |accessor(?:y|ies)|hats?|caps?|beanies?|scarf|scarves|gloves?|socks?|belts?|bags?|handbags?|wallets?|pouch(?:es)?
    |jewelry|sunglasses|wigs?
    )\b""",
    re.VERBOSE,
)
_KIDS_OR_PETS = re.compile(r"\b(?:girls|girl's|boys|boy's|kids?|toddlers?|infants?|newborns?|children|pets?)\b")


def _plain(text: str) -> str:
    return text.lower().replace("\u2019", "'")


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
        found = re.findall(r"[a-z]+", _POSSESSIVE.sub(r"\1s", _plain(text)))
        if departments := {words[word] for word in found if word in words}:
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
        False for accessories, home, beauty, kids' and pets' products, and when neither text says.
    """
    kind, name = _plain(product_type), _plain(title)
    if _KIDS_OR_PETS.search(kind) or _KIDS_OR_PETS.search(name):
        return False
    if _CLOTHING.search(kind):
        return True
    return bool(_CLOTHING.search(name)) and not _NOT_CLOTHING.search(f"{kind} {name}")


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
