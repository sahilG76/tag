"""Color names to Tag's short color list, by rules and word lists only.

Stores name colors their own way ("Spruce Green", "Espresso", "Washed Black"). A name maps by the known words in
it; a name with none maps to nothing. Gold, silver and other metallics are known words that map to nothing.
Washes, camo and phrases that only look like colors ("Stone Wash", "Pink Floyd", "Rose Print") are left out first.
"""

import re
from collections.abc import Iterable
from typing import Literal, get_args

Color = Literal[
    "black",
    "white",
    "gray",
    "beige",
    "brown",
    "red",
    "pink",
    "orange",
    "yellow",
    "green",
    "blue",
    "purple",
    "multicolor",
]

COLORS: tuple[Color, ...] = get_args(Color)
"""Every color a product can have, in display order."""

MULTICOLOR_FROM = 3
"""How many different colors in one name make it multicolor instead."""

_BASIC: dict[str, Color] = {
    "black": "black",
    "white": "white",
    "gray": "gray",
    "grey": "gray",
    "beige": "beige",
    "tan": "beige",
    "brown": "brown",
    "red": "red",
    "burgundy": "red",
    "maroon": "red",
    "pink": "pink",
    "orange": "orange",
    "yellow": "yellow",
    "green": "green",
    "blue": "blue",
    "navy": "blue",
    "purple": "purple",
}

_CREATIVE: dict[Color, str] = {
    "black": "onyx, noir, jet, ebony, obsidian, blackout",
    "white": "ivory, off white, offwhite, snow, chalk, alabaster, marshmallow, blanc, eggshell, salt, gypsum",
    "gray": (
        "charcoal, slate, graphite, ash, smoke, pewter, gunmetal, anthracite, "
        "cement, concrete, dove, flint, asphalt, granite"
    ),
    "beige": (
        "cream, bone, ecru, oatmeal, oat, khaki, sand, natural, stone, taupe, camel, birch, champagne, nude, "
        "vanilla, fawn, parchment, flax, wheat, linen white, almond, macadamia, buff, latte, biscuit, putty"
    ),
    "brown": (
        "chocolate, espresso, coffee, mocha, java, chestnut, walnut, cocoa, cognac, tobacco, umber, hickory, mahogany, "
        "caramel, toffee, cinnamon, tortoise, sepia, pecan, truffle, hazelnut, bark, cacao, chocolate plum, fudge"
    ),
    "red": (
        "crimson, scarlet, cherry, ruby, wine, bordeaux, oxblood, merlot, cabernet, garnet, sangria, cranberry, "
        "brick, black cherry, tomato, port, cardinal, vermilion"
    ),
    "pink": (
        "blush, rose, fuchsia, magenta, bubblegum, salmon, flamingo, peony, dusty rose, watermelon, cherry blossom, "
        "raspberry, carnation, ballet"
    ),
    "orange": (
        "rust, terracotta, tangerine, apricot, peach, coral, papaya, pumpkin, persimmon, burnt sienna, clementine"
    ),
    "yellow": "mustard, lemon, butter, marigold, canary, ochre, honey, saffron, daffodil, banana, sunflower",
    "green": (
        "olive, black olive, sage, forest, emerald, mint, spearmint, moss, "
        "spruce, hunter, lime, pine, juniper, pistachio, seafoam, fern, "
        "army, evergreen, jade, basil, eucalyptus, matcha, chartreuse, cypress, avocado, kelly, loden, ivy"
    ),
    "blue": (
        "indigo, cobalt, teal, turquoise, aqua, cyan, sky, denim, azure, royal, marine, ocean, sapphire, cerulean, "
        "periwinkle, chambray, baby blue, cornflower, lapis"
    ),
    "purple": (
        "lavender, lilac, violet, plum, mauve, eggplant, aubergine, amethyst, orchid, grape, wisteria, raisin, mulberry"
    ),
    "multicolor": "multi, multicolor, multicolour, multicolored, multicoloured, multi color, multi colour, rainbow",
}

_NO_COLOR = (
    "gold, silver, bronze, copper, brass, metallic, chrome, platinum, rose gold, white gold, yellow gold, "
    "champagne gold"
)

_KNOWN_NAMES = (
    "orange county, pink floyd, old navy, brown university, black sabbath, black flag, green day, "
    "red hot chili peppers, red bull, red sox, white sox, blue jays, green bay, pink panther, black panther, "
    "blue note, red wing"
)
_MOTIFS = (
    "rose, peony, carnation, cherry blossom, orchid, violet, lavender, lilac, wisteria, sunflower, daffodil, marigold, "
    "cornflower, fern, ivy, pine, flamingo, cherry, watermelon, raspberry, cranberry, lemon, banana, peach, papaya, "
    "tangerine, pumpkin, tomato, avocado, grape, olive"
)

_IGNORED_IN_TITLES = {"denim", "chambray", "natural", "hunter", "ivy", "kelly"}
_IGNORED_IN_TAGS = {"natural"}

_WORDS: dict[str, Color | None] = (
    dict(_BASIC)
    | {word.strip(): color for color, words in _CREATIVE.items() for word in words.split(",")}
    | {word.strip(): None for word in _NO_COLOR.split(",")}
)

_KNOWN = re.compile(rf"\b(?:{'|'.join(sorted(map(re.escape, _WORDS), key=len, reverse=True))})\b")
_NOT_COLORS = re.compile(
    rf"\b(?:stone wash(?:ed)?|camo(?:uflage)?|multi packs?|{'|'.join(_KNOWN_NAMES.split(', '))}"
    rf"|(?:{'|'.join(_MOTIFS.split(', '))})s?(?: floral)? prints?)\b"
)
_BASIC_NAME = re.compile(rf"(?:{'|'.join(_BASIC)})")
_BASIC_PAIR = re.compile(rf"\b({'|'.join(_BASIC)})\s*-\s*(?=(?:{'|'.join(_BASIC)})\b)")
_PART = re.compile(r"\s*(?:[/&+,|]|\band\b)\s*")
_TRIM = re.compile(r"\s(?:with\b|w/).*")
_TITLE_NAME = re.compile(r"(?:.*\s[-\u2013\u2014|]\s+|.*\bin\s+|.*[(\[])(?P<name>[^()\[\]]+)[)\]]?\s*$")
_DASH = re.compile(r"\s[-\u2013\u2014|]\s+")
_COLOR_TAG = re.compile(
    r"^(?:primary[ _]colou?r|colou?r|colou?r[ _]?(?:family|group)|amazon_colou?r)\s*[:_=]\s*(?P<name>[a-z /&-]{3,30})$"
)


def _name_parts(name: str) -> list[str]:
    text = _BASIC_PAIR.sub(r"\1/", _TRIM.sub("", name.lower()))
    return _PART.split(_NOT_COLORS.sub(" ", re.sub(r"[-_\s]+", " ", text)))


def _own_name(names: Iterable[str]) -> re.Pattern[str] | None:
    spelled = [r"[\W_]*".join(letters) for name in names if (letters := re.findall(r"[^\W_]", name.lower()))]
    return re.compile(rf"\b(?:{'|'.join(spelled)})\b") if spelled else None


def _is_metallic(name: str) -> bool:
    found = [match[0] for part in _name_parts(name) for match in _KNOWN.finditer(part)]
    return bool(found) and not from_name(name)


def _part_colors(part: str, ignored: set[str]) -> list[Color]:
    found = [match[0] for match in _KNOWN.finditer(part) if match[0] not in ignored]
    found = [word for word in found if _WORDS[word] is not None]
    if not found:
        return []
    if _WORDS[found[-1]] == "multicolor":
        return ["multicolor"]
    basic = [word for word in found if _BASIC_NAME.fullmatch(word)]
    named = basic or found
    last = _WORDS[named[-1]]
    kept = [_WORDS[word] for word in basic[:-1] if word in ("black", "white") or basic[-1] in ("black", "white")]
    return [color for color in [*kept, last] if color is not None]


def _ordered(colors: Iterable[Color]) -> list[Color]:
    found = set(colors)
    return [color for color in COLORS if color in found]


def from_name(name: str, ignored: set[str] | None = None) -> list[Color]:
    """The colors a store's color name stands for.

    Within one part of the name, a plain color word wins over a creative one and the last one names the color:
    "Olive Night Black" is black. A metallic beside a color is left out, and a name ending in "Multi" is
    multicolor. Parts joined by `/`, `&`, `,` or "and" each add theirs. What
    follows "with" is a trim and is left out.

    Args:
        name: The name, such as "Washed Black" or "Red/Green".
        ignored: Known words not to read as colors.

    Returns:
        The distinct colors in `COLORS` order, just multicolor for `MULTICOLOR_FROM` or more, or an empty list
        when no word is known.
    """
    parts = _name_parts(name)
    found = _ordered(color for part in parts for color in _part_colors(part, ignored or set()))
    return ["multicolor"] if "multicolor" in found or len(found) >= MULTICOLOR_FROM else found


def from_title(title: str) -> list[Color]:
    """The colors a product title names where stores put the color.

    That is the end of the title: after a spaced dash, after the last "in", or in brackets. Between two
    dashes a part counts when it ends in a plain color, as in "Sunglass 01 - Storm Grey - Green". Color words
    elsewhere are left alone, since they are as often part of a style's name.

    Args:
        title: The product title.

    Returns:
        The colors, as from `from_name`.
    """
    match = _TITLE_NAME.match(title.lower())
    if match is None:
        return []
    middle = [part.strip() for part in _DASH.split(title.lower())[1:-1]]
    plain = [part for part in middle if part.split()[-1:] and part.split()[-1] in _BASIC]
    return from_name("/".join([*plain, match["name"]]), _IGNORED_IN_TITLES)


def from_tags(tags: Iterable[str]) -> list[Color]:
    """The one color a product's tags name, in tags such as `color:Black`, `ColorGroup:Red` or `Black`.

    Args:
        tags: The store's tags.

    Returns:
        A list with that color, or an empty list when the tags name none or several.
    """
    found: set[Color] = set()
    for tag in tags:
        text = tag.strip().lower()
        if match := _COLOR_TAG.match(text):
            found.update(from_name(match["name"], _IGNORED_IN_TAGS))
        elif text in _BASIC:
            found.add(_BASIC[text])
    return _ordered(found) if len(found) == 1 else []


def of_product(
    title: str, tags: list[str], shown: list[str] | None, in_stock: list[list[str]], own_names: Iterable[str] = ()
) -> list[Color]:
    """A product's colors: those of the color in its main photo.

    Args:
        title: The product title.
        tags: The store's tags.
        shown: What the store calls the color in the main photo, best name first, or None when it doesn't say.
        in_stock: What the store calls each in-stock variant's color, best name first.
        own_names: The product's brand and store names. Color words in them don't count in the title or as a tag.

    Returns:
        The colors of the first of these that names any: `shown`, the title, the tags. Only when `shown` is None,
        the colors of every in-stock variant come after those. Empty when the photo's color is a metallic.
    """
    if own := _own_name(own_names):
        title = own.sub(" ", title.lower())
        tags = [tag for tag in tags if not own.fullmatch(tag.strip().lower())]
    title_name = _TITLE_NAME.match(title.lower())
    if any(map(_is_metallic, shown or ([title_name["name"]] if title_name else []))):
        return []
    if colors := _first_known(shown or []) or from_title(title) or from_tags(tags):
        return colors
    if shown is not None:
        return []
    return _ordered(color for names in in_stock for color in _first_known(names))


def _first_known(names: list[str]) -> list[Color]:
    return next((colors for name in names if (colors := from_name(name))), [])
