"""db.get_connection(): which errors are retried while Azure SQL resumes, and which fail at once.

pymssql.connect is replaced by a stub, so these tests need no database.
"""

import pymssql
import pytest

import db

URL = "mssql://svc:p%40ss@db.example:1433/appdb"


@pytest.fixture
def no_sleep(monkeypatch):
    waits = []
    monkeypatch.setattr(db.time, "sleep", waits.append)
    return waits


def failing_then_ok(errors):
    calls = []

    def connect(**kwargs):
        calls.append(kwargs)
        if len(calls) <= len(errors):
            raise errors[len(calls) - 1]
        return "connection"

    return connect, calls


@pytest.mark.parametrize(
    "exc",
    [
        pymssql.OperationalError(40613, b"Database 'appdb' on server 'x' is not currently available."),
        pymssql.OperationalError(20002, b"DB-Lib error message 20002, Adaptive Server connection failed"),
        pymssql.OperationalError(20003, b"DB-Lib error message 20003, Adaptive Server connection timed out"),
        # 40613 reported inside a generic DB-Lib message
        pymssql.OperationalError(20018, b"General SQL Server error ... 40613 ... not currently available"),
    ],
)
def test_resume_errors_are_transient(exc):
    assert db.is_transient(exc)


@pytest.mark.parametrize(
    "exc",
    [
        pymssql.OperationalError(18456, b"Login failed for user 'svc'."),
        pymssql.OperationalError(4060, b"Cannot open database 'appdb' requested by the login."),
    ],
)
def test_other_errors_are_not_transient(exc):
    assert not db.is_transient(exc)


def test_retries_with_backoff_until_the_database_answers(monkeypatch, no_sleep):
    monkeypatch.setenv("DATABASE_URL", URL)
    resuming = pymssql.OperationalError(40613, b"not currently available")
    connect, calls = failing_then_ok([resuming, resuming, resuming])
    monkeypatch.setattr(db.pymssql, "connect", connect)

    assert db.get_connection(attempts=5) == "connection"
    assert len(calls) == 4
    assert no_sleep == [1.0, 2.0, 4.0]


def test_connects_encrypted_with_the_url_settings(monkeypatch, no_sleep):
    monkeypatch.setenv("DATABASE_URL", URL)
    connect, calls = failing_then_ok([])
    monkeypatch.setattr(db.pymssql, "connect", connect)

    db.get_connection()
    settings = calls[0]
    assert settings["encryption"] == "require"
    assert (settings["server"], settings["port"], settings["database"]) == ("db.example", "1433", "appdb")
    assert (settings["user"], settings["password"]) == ("svc", "p@ss")


def test_wrong_password_fails_at_once(monkeypatch, no_sleep):
    monkeypatch.setenv("DATABASE_URL", URL)
    connect, calls = failing_then_ok([pymssql.OperationalError(18456, b"Login failed for user 'svc'.")] * 5)
    monkeypatch.setattr(db.pymssql, "connect", connect)

    with pytest.raises(pymssql.OperationalError):
        db.get_connection(attempts=5)
    assert len(calls) == 1
    assert no_sleep == []


def test_gives_up_after_the_last_attempt(monkeypatch, no_sleep):
    monkeypatch.setenv("DATABASE_URL", URL)
    connect, calls = failing_then_ok([pymssql.OperationalError(20003, b"connection timed out")] * 3)
    monkeypatch.setattr(db.pymssql, "connect", connect)

    with pytest.raises(pymssql.OperationalError):
        db.get_connection(attempts=3)
    assert len(calls) == 3


def test_backoff_is_capped(monkeypatch, no_sleep):
    monkeypatch.setenv("DATABASE_URL", URL)
    connect, _ = failing_then_ok([pymssql.OperationalError(40613, b"resuming")] * 7)
    monkeypatch.setattr(db.pymssql, "connect", connect)

    db.get_connection(attempts=8)
    assert no_sleep == [1.0, 2.0, 4.0, 8.0, 15.0, 15.0, 15.0]


def test_rejects_a_malformed_url():
    with pytest.raises(ValueError):
        db.parse_database_url("postgres://u:p@h/db")
