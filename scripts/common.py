"""Shared helpers: read .env and open a database connection."""

from pathlib import Path

import psycopg

ROOT = Path(__file__).resolve().parent.parent


def read_env(path=ROOT / ".env"):
    """Read KEY=VALUE lines from .env (no extra dependency needed)."""
    env = {}
    for line in Path(path).read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            key, value = line.split("=", 1)
            env[key.strip()] = value.strip()
    return env


def connect(env, dbname=None, search_path=None, autocommit=True, application_name="healthtech-scripts"):
    """Open a connection to the given database (default: the clinical one).

    application_name labels the session in pg_stat_activity, so a running refresh can be found.
    """
    options = f"-c search_path={search_path}" if search_path else ""
    return psycopg.connect(
        host="localhost",
        port=env.get("POSTGRES_PORT", "5432"),
        user=env["POSTGRES_USER"],
        password=env["POSTGRES_PASSWORD"],
        dbname=dbname or env["POSTGRES_DB"],
        options=options,
        autocommit=autocommit,
        application_name=application_name,
    )
