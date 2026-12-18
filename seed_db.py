"""Seed reference data for the Sentinel Rat database.

Run after the schema is created (see ``dashboard.init_db``). It is idempotent:
every routine checks for existing rows first, so it is safe to run on each
startup. Add new seed data by writing a ``seed_*`` routine and calling it from
``seed()``.

This script is executed by the ``db-init`` service, which runs the
``sentinel-rat-dashboard`` image, where the ``dashboard`` ORM package is installed.
"""

from __future__ import annotations

import logging
import os
import subprocess
from pathlib import Path

import dashboard.db
from dashboard.db import app_user_crud, camera_crud, taxonomy_crud
from dashboard.db.data_model import Camera, Taxonomy
from dashboard.db.database import SessionLocal
from sqlalchemy import func, select
from sqlalchemy.orm import Session

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)


# Cameras to ensure exist. ``location`` is a (longitude, latitude) tuple
# (PostGIS POINT order), matching dashboard.db.utils.normalize_location.
CAMERAS: list[dict] = [
    {
        "name": "hd-zoo-01",
        # Heidelberg Zoo: 49.4153 N, 8.6608 E
        "location": (8.6608, 49.4153),
        "description": "first camera in HD Zoo",
    },
    {
        "name": "for-testing-rodent",
        # Somewhere near Heidelberg Zoo: 49.413890, 8.662190
        "location": (8.662190, 49.413890),
        "description": "images from iRodent, file renamed for Dec 14 and Dec 15",
    },
    {
        "name": "for-testing-owl",
        # Heidelberg Tiergartenstrasse: 49.413529, 8.663711
        "location": (8.663711, 49.413529),
        "description": "owl images from iNaturalist, file renamed for Dec 13-16",
    },
]


def seed_cameras(session: Session) -> None:
    for cam in CAMERAS:
        existing = session.scalars(
            select(Camera).where(Camera.name == cam["name"])
        ).first()
        if existing is not None:
            logger.info(
                "Camera %s already exists (id=%s), skipping", cam["name"], existing.id
            )
            continue

        created = camera_crud.add(
            session,
            name=cam["name"],
            location=cam["location"],
            description=cam["description"],
        )
        logger.info("Seeded camera %s (id=%s)", created.name, created.id)


# Species to ensure exist. A species is identified by genus and species, ignoring
# upper and lower case, like the pipeline does when it stores a classification, so
# the pipeline reuses these rows.
TAXONOMY: list[dict] = [
    {
        "kingdom": "Animalia",
        "phylum": "Chordata",
        "class_name": "Mammalia",
        "order": "Rodentia",
        "family": "Muridae",
        "genus": "Rattus",
        "species": "rattus",
        "common_name": "Black rat (also roof rat / house rat)",
        "is_predator": False,
    },
    {
        "kingdom": "Animalia",
        "phylum": "Chordata",
        "class_name": "Reptilia",
        "order": "Squamata",
        "family": "Colubridae",
        "genus": "Ptyas",
        "species": "mucosa",
        "common_name": "Indian rat snake",
        "is_predator": True,
    },
    {
        "kingdom": "Animalia",
        "phylum": "Chordata",
        "class_name": "Aves",
        "order": "Strigiformes",
        "family": "Tytonidae",
        "genus": "Tyto",
        "species": "javanica",
        "common_name": "Eastern barn owl",
        "is_predator": True,
    },
    {
        "kingdom": "Animalia",
        "phylum": "Chordata",
        "class_name": "Aves",
        "order": "Galliformes",
        "family": "Phasianidae",
        "genus": "Pavo",
        "species": "cristatus",
        "common_name": "Indian peafowl (peacock)",
        "is_predator": True,
    },
]


def seed_taxonomy(session: Session) -> None:
    for taxon in TAXONOMY:
        name = f"{taxon['genus']} {taxon['species']}"
        existing = session.scalars(
            select(Taxonomy).where(
                func.lower(Taxonomy.genus) == taxon["genus"].lower(),
                func.lower(Taxonomy.species) == taxon["species"].lower(),
            )
        ).first()
        if existing is None:
            created = taxonomy_crud.add(session, **taxon)
            logger.info("Seeded taxonomy %s (id=%s)", name, created.id)
            continue

        # the pipeline may have created the species already, from a classification
        # without e.g. is_predator: fill in the empty fields, keep the others
        filled = [
            field
            for field, value in taxon.items()
            if getattr(existing, field) is None and value is not None
        ]
        for field in filled:
            setattr(existing, field, taxon[field])
        if filled:
            session.commit()
            logger.info(
                "Taxonomy %s already exists (id=%s), filled in %s",
                name,
                existing.id,
                ", ".join(filled),
            )
        else:
            logger.info(
                "Taxonomy %s already exists (id=%s), skipping", name, existing.id
            )


# create_auth_user of the dashboard checks the username and password and hashes the
# password the way its login expects; the credentials come from the environment, so
# they don't show up in the process list
CREATE_USER_R = """
source("R/db.R")
source("R/auth.R")
create_auth_user(Sys.getenv("DASHBOARD_USER"), Sys.getenv("DASHBOARD_PASSWORD"))
"""


def seed_user(session: Session) -> None:
    """Create the dashboard user DASHBOARD_USER with DASHBOARD_PASSWORD. An existing
    user keeps their password."""
    username = os.getenv("DASHBOARD_USER", "")
    password = os.getenv("DASHBOARD_PASSWORD", "")
    if not username or not password:
        logger.warning(
            "DASHBOARD_USER or DASHBOARD_PASSWORD is not set, no dashboard user seeded"
        )
        return
    if app_user_crud.get_login(session, username) is not None:
        logger.info("Dashboard user %s already exists, skipping", username)
        return
    # the rules of create_auth_user, checked here for a clear message
    if not (username.isascii() and username.isalnum() and len(username) <= 50):
        raise ValueError("DASHBOARD_USER must be 1 to 50 letters or numbers")
    if len(password) < 12:
        raise ValueError("DASHBOARD_PASSWORD must have at least 12 characters")

    dashboard_dir = Path(dashboard.db.__file__).parents[1]
    subprocess.run(["Rscript", "-e", CREATE_USER_R], cwd=dashboard_dir, check=True)
    logger.info("Seeded dashboard user %s", username)


def seed() -> None:
    session = SessionLocal()
    try:
        seed_cameras(session)
        seed_taxonomy(session)
        seed_user(session)
    finally:
        session.close()
    logger.info("Seeding complete")


if __name__ == "__main__":
    seed()
