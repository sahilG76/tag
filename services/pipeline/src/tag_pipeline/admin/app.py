"""Streamlit script for the admin app: the sign-in gate, then the pages. Start it with `tag-pipeline-admin`."""

import logging
from collections.abc import Mapping
from typing import Any

import streamlit as st

from tag_pipeline.admin import import_health_page, labeling_page, sources_page, spot_check_page
from tag_pipeline.admin.access import allowed_email
from tag_pipeline.admin.settings import AdminSettings


def _claims(settings: AdminSettings) -> Mapping[str, Any]:
    if settings.dev_email:
        st.sidebar.warning("Development sign-in")
        return {"email": settings.dev_email, "email_verified": True}
    if settings.google is None:
        st.error("Sign-in isn't set up yet: GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET are missing.")
        st.stop()
    if not st.user.is_logged_in:
        st.title("Tag admin")
        st.button("Sign in with Google", type="primary", on_click=st.login)
        st.stop()
    return st.user.to_dict()


def main() -> None:
    """Refuse anyone not signed in with an allowlisted Google account, then run the selected page."""
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    st.set_page_config(page_title="Tag admin", layout="wide")
    settings = AdminSettings.from_env()
    email = allowed_email(_claims(settings), settings.allowed_emails)
    if email is None:
        st.title("Tag admin")
        st.error("This account isn't allowed to use Tag admin.")
        if not settings.dev_email:
            st.button("Sign out", on_click=st.logout)
        st.stop()

    st.sidebar.caption(f"Signed in as {email}")
    if not settings.dev_email:
        st.sidebar.button("Sign out", on_click=st.logout)
    page = st.navigation(
        [
            st.Page(sources_page.render, title="Sources", url_path="sources", default=True),
            st.Page(import_health_page.render, title="Import health", url_path="import-health"),
            st.Page(labeling_page.render, title="Labeling", url_path="labeling"),
            st.Page(spot_check_page.render, title="Spot-check", url_path="spot-check"),
        ]
    )
    page.run()


main()
