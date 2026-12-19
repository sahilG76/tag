"""The Spot-check page: random listed, labeled products with their photos and labels, read only."""

import secrets
import string
from uuid import UUID

import psycopg
import streamlit as st

from tag_pipeline import spot_check
from tag_pipeline.admin.settings import AdminSettings
from tag_pipeline.spot_check import SampledProduct

SAMPLE_SIZE = 30
COLUMNS = 3
ALL_BRANDS = None
_MARKDOWN_ESCAPES = str.maketrans({char: f"\\{char}" for char in string.punctuation})


def plain(text: str) -> str:
    """Escape store-feed text so Streamlit's Markdown shows it as written.

    Args:
        text: Text from a store's feed or the labeling model, such as a title.

    Returns:
        The text with every ASCII punctuation character backslash-escaped, so `$`, `**`, links and
        `:color[...]` directives stay literal.
    """
    return text.translate(_MARKDOWN_ESCAPES)


def _new_sample() -> None:
    st.session_state["spot_check_seed"] = secrets.token_hex(8)


def _photo(product: SampledProduct) -> None:
    if product.image_url:
        st.image(product.image_url, width="stretch")
    else:
        with st.container(border=True, height=240, horizontal_alignment="center", vertical_alignment="center"):
            st.caption("No photo yet")


def _card(product: SampledProduct) -> None:
    with st.container(border=True):
        _photo(product)
        st.markdown(f"**{plain(product.title)}**")
        st.caption(plain(product.brand))
        styles = " ".join(f":blue-badge[{style.name} {style.weight:.2f}]" for style in product.styles)
        st.markdown(styles or ":gray-badge[No styles]")
        category = product.category or "none"
        department = ", ".join(product.department) or "none"
        st.markdown(f"Category: **{category}** · Department: **{department}**")
        st.caption(f"Fit note: {plain(product.fit_note)}" if product.fit_note else "No fit note")
        st.link_button("Product page", product.url, icon=":material/open_in_new:")


def render() -> None:
    """Draw the Spot-check page."""
    st.title("Spot-check")
    if "spot_check_seed" not in st.session_state:
        _new_sample()
    with psycopg.connect(AdminSettings.from_env().database_url, autocommit=True) as conn:
        names = dict(spot_check.brands(conn))
        filter_column, button_column = st.columns([3, 1], vertical_alignment="bottom")
        source_id: UUID | None = filter_column.selectbox(
            "Brand",
            [ALL_BRANDS, *names],
            format_func=lambda option: "All brands" if option is None else names[option],
            key="spot_check_brand",
        )
        button_column.button("New sample", on_click=_new_sample, width="stretch")
        products = spot_check.sample(conn, SAMPLE_SIZE, st.session_state["spot_check_seed"], source_id)
    if not products:
        st.info("No labeled products yet.")
        return
    st.caption(f"{len(products)} random listed, labeled products")
    columns = st.columns(COLUMNS)
    for index, product in enumerate(products):
        with columns[index % COLUMNS]:
            _card(product)
