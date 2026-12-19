"""The Sources page: add a brand or many at once, pause it, keep its permission note, and queue an import."""

from collections.abc import Iterator
from contextlib import contextmanager
from typing import Literal
from uuid import UUID

import psycopg
import streamlit as st
from psycopg import Connection
from pydantic import ValidationError

from tag_pipeline import shopify
from tag_pipeline.admin import bulk_add, sources
from tag_pipeline.admin.settings import AdminSettings
from tag_pipeline.schema import Sources

KIND_LABELS = {"shopify": "Shopify", "affiliate": "Affiliate feed"}
ADD_FIELDS = ("add_name", "add_domain", "add_feed_url", "add_note")
GONE = "That source no longer exists. The list is now up to date."


@contextmanager
def _connect() -> Iterator[Connection]:
    with psycopg.connect(AdminSettings.from_env().database_url, autocommit=True) as conn:
        yield conn


def _validation_message(error: ValidationError) -> str:
    return "; ".join(str(e["msg"]).removeprefix("Value error, ") for e in error.errors())


def _add() -> None:
    state = st.session_state
    try:
        new = sources.NewSource(
            kind=state["add_kind"],
            name=state["add_name"],
            domain=state["add_domain"],
            feed_url=state["add_feed_url"],
            permission_note=state["add_note"],
        )
    except ValidationError as error:
        state["add_error"] = _validation_message(error)
        return
    with _connect() as conn:
        added = sources.add_source(conn, new)
    state.pop("add_error", None)
    for field in ADD_FIELDS:
        state[field] = ""
    st.toast(f"Added {added.name}")


def _set_status(source_id: UUID, status: Literal["active", "paused"]) -> None:
    try:
        with _connect() as conn:
            sources.set_status(conn, source_id, status)
    except sources.SourceNotFoundError:
        st.toast(GONE, icon=":material/error:")


def _save_note(source_id: UUID) -> None:
    try:
        with _connect() as conn:
            sources.set_permission_note(conn, source_id, st.session_state[f"note-{source_id}"])
    except sources.SourceNotFoundError:
        st.toast(GONE, icon=":material/error:")
        return
    st.toast("Permission note saved")


def _import_now(source_id: UUID, name: str) -> None:
    try:
        with _connect() as conn:
            job_id = sources.import_now(conn, source_id)
    except sources.SourceNotFoundError:
        st.toast(GONE, icon=":material/error:")
        return
    except sources.SourcePausedError:
        st.toast(f"{name} is paused. Resume it to import.", icon=":material/error:")
        return
    st.toast(f"Import of {name} queued" if job_id else f"An import of {name} is already queued")


def _add_form() -> None:
    with st.expander("Add a source", expanded=False), st.form("add_source", border=False):
        st.radio("Kind", list(KIND_LABELS), format_func=KIND_LABELS.__getitem__, key="add_kind", horizontal=True)
        st.text_input("Name", key="add_name", placeholder="Brand name")
        st.text_input("Domain", key="add_domain", placeholder="brand.com")
        st.text_input("Feed URL", key="add_feed_url", help="Affiliate sources only")
        st.text_area("Permission note", key="add_note", help="Who allowed us to list the brand, and how")
        if error := st.session_state.get("add_error"):
            st.error(error)
        st.form_submit_button("Add source", type="primary", on_click=_add)


def _bulk_add() -> None:
    try:
        lines = bulk_add.parse(st.session_state["bulk_domains"])
    except bulk_add.TooManyDomainsError as error:
        st.error(str(error))
        return
    if not lines:
        st.error("Paste at least one domain")
        return
    bar = st.progress(0.0)

    def progress(done: int, line: bulk_add.Line) -> None:
        bar.progress(done / len(lines), text=f"Checking {line.domain or line.text} ({done + 1} of {len(lines)})")

    with _connect() as conn, shopify.client() as http:
        results = bulk_add.bulk_add(conn, http, lines, progress)
    bar.empty()
    st.session_state["bulk_results"] = results


def _bulk_add_form() -> None:
    with st.expander("Bulk add Shopify brands", expanded="bulk_results" in st.session_state):
        st.text_area(
            "Domains",
            key="bulk_domains",
            placeholder="brand.com\nhttps://www.another-brand.com/collections/all",
            help=f"One per line, up to {bulk_add.MAX_DOMAINS}. Each working store is added and its import queued.",
        )
        if st.button("Check and add", type="primary", key="bulk_add"):
            _bulk_add()
        if results := st.session_state.get("bulk_results"):
            added = sum(r.outcome is bulk_add.Outcome.ADDED for r in results)
            st.caption(f"{added} of {len(results)} added, each with an import queued")
            st.dataframe(
                [{"Domain": r.entry, "Result": r.outcome.value, "Name": r.name or ""} for r in results],
                hide_index=True,
                width="stretch",
            )


def _source_card(source: Sources, import_pending: bool) -> None:
    paused = source.status == "paused"
    with st.container(border=True):
        heading, actions = st.columns([3, 2], vertical_alignment="center")
        status = ":orange-badge[Paused]" if paused else ":green-badge[Active]"
        heading.markdown(f"**{source.name}** {status}")
        last_import = source.last_import_at.strftime("%Y-%m-%d %H:%M UTC") if source.last_import_at else "never"
        heading.caption(f"{KIND_LABELS[source.kind]} · {source.domain} · last import {last_import}")
        if source.feed_url:
            heading.caption(f"Feed: {source.feed_url}")

        pause, run = actions.columns(2)
        pause.button(
            "Resume" if paused else "Pause",
            key=f"status-{source.id}",
            on_click=_set_status,
            args=(source.id, "active" if paused else "paused"),
            width="stretch",
        )
        run.button(
            "Import queued" if import_pending else "Import now",
            key=f"import-{source.id}",
            type="primary",
            disabled=paused or import_pending,
            on_click=_import_now,
            args=(source.id, source.name),
            width="stretch",
        )

        st.text_area("Permission note", value=source.permission_note or "", key=f"note-{source.id}", height=68)
        st.button("Save note", key=f"save-note-{source.id}", on_click=_save_note, args=(source.id,))


def render() -> None:
    """Draw the Sources page."""
    st.title("Sources")
    _add_form()
    _bulk_add_form()
    with _connect() as conn:
        rows = sources.list_sources(conn)
        pending = sources.pending_imports(conn)
    if not rows:
        st.info("No sources yet. Add the first brand above.")
    for source in rows:
        _source_card(source, source.id in pending)
