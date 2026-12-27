#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = ["cryptography>=44", "psycopg[binary]>=3.2"]
# ///
"""Re-encrypt Silo's at-rest secrets from one SECRET_KEY to another.

Silo has no key rotation yet (docs/architecture/secret-encryption.md, "Key
rotation (future)"). Every secret it stores is enc:v1:<base64url(nonce|sealed)>:
AES-256-GCM under HKDF-SHA256(SECRET_KEY, info "silo/data-encryption/v1"), with
associated data (AAD) that binds it to its row, e.g.
"tv_channel_locators:locator_ciphertext:<id>". Re-sealing each value under the
new key with the same AAD gives exactly what Silo would have written had it
always run with the new key.

The AAD is not stored, so it is found per column: from the row, by trying the
shapes Silo's code uses. GCM authenticates the AAD, so a value that opens under
a candidate has that AAD, and nothing is guessed. A column's first row is
searched; the rest try the shape that opened it first.

Every enc:v1: value in every text or JSON column of the database is found by a
scan, not taken from a list, so a table added upstream is not missed: one whose
AAD cannot be found stops the run with nothing changed.

Everything happens in one transaction, which is committed only once a second
scan finds every value in the database opening under the new key. `check`
only opens every value and finds its AAD, read-only: it seals, updates and
verifies nothing.

Environment: DATABASE_URL (with PGPASSWORD), SILO_OLD_SECRET_KEY and
SILO_NEW_SECRET_KEY. No key or plaintext is ever printed.
"""

from __future__ import annotations

import base64
import hashlib
import itertools
import os
import re
import sys
from collections import Counter, defaultdict
from dataclasses import dataclass, field

import psycopg
from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from psycopg import sql

PREFIX = "enc:v1:"
TOKEN = re.compile(r"enc:v1:[A-Za-z0-9_-]+")
NONCE = 12
TAG = 16

# Shapes the generic search cannot produce, from the *AAD functions upstream.
# {name} is the row's column of that name.
KNOWN = {
    "server_settings": ["server_settings:{key}"],
    "notification_webhooks": ["notification_webhook:{id}:url", "notification_webhook:{id}:signing_secret"],
    "notification_server_channels": ["server_channel:{id}:url", "server_channel:{id}:signing_secret"],
    "notification_email_verifications": ["notification-email-verification:{id}"],
}

# A column whose first rows open under no candidate is not searched again
# for every one of its remaining rows.
MAX_SEARCHES = 20


def hkdf(master: bytes, info: str, length: int) -> bytes:
    # Go's hkdf.Key with a nil salt, as secret.New uses.
    return HKDF(algorithm=hashes.SHA256(), length=length, salt=None, info=info.encode()).derive(master)


class Key:
    def __init__(self, name: str, master: str):
        raw = master.encode()
        if len(raw) < 32:
            sys.exit(f"{name} is shorter than the 32 bytes Silo requires")
        self.name = name
        self.aead = AESGCM(hkdf(raw, "silo/data-encryption/v1", 32))
        # secret.KeyCheckValue: what `silo secret check` prints for the key.
        digits = hkdf(raw, "silo/backup-key-check/v1", 8).hex()
        self.check = "-".join(digits[i : i + 4] for i in range(0, 16, 4))

    def open(self, token: str, aad: str) -> bytes | None:
        body = token[len(PREFIX) :]
        try:
            sealed = base64.urlsafe_b64decode(body + "=" * (-len(body) % 4))
        except ValueError:
            return None
        if len(sealed) < NONCE + TAG:
            return None
        try:
            return self.aead.decrypt(sealed[:NONCE], sealed[NONCE:], aad.encode())
        except InvalidTag:
            return None

    def seal(self, plaintext: bytes, aad: str) -> str:
        nonce = os.urandom(NONCE)
        sealed = nonce + self.aead.encrypt(nonce, plaintext, aad.encode())
        return PREFIX + base64.urlsafe_b64encode(sealed).rstrip(b"=").decode()


def scalar(value: object) -> str | None:
    # A row value as Go would format it into an AAD: strings and integers.
    if isinstance(value, bool) or value is None:
        return None
    if isinstance(value, (str, int)):
        return str(value)
    return None


def candidates(table: str, column: str, row: dict[str, str]):
    """Every AAD shape Silo's code builds, over this row's values."""
    yield from KNOWN.get(table, [])
    variants = dict.fromkeys([column, column.removesuffix("_ciphertext"), column.removesuffix("_ref")])
    prefixes = [f"{table}:{v}:" for v in variants] + [f"{table}:"]
    names = [n for n in row if PREFIX not in row[n]]
    parts = [[f"{{{a}}}" for a in names]]
    for a, b in itertools.permutations(names, 2):
        parts.append([f"{{{a}}}:{{{b}}}", f"{{{a}}}/{{{b}}}"])
    for a, b, c in itertools.permutations(names, 3):
        parts.append([f"{{{a}}}:{{{b}}}:{{{c}}}"])
    for prefix in prefixes:
        for group in parts:
            for part in group:
                yield prefix + part


@dataclass
class ColumnState:
    shapes: list[str] = field(default_factory=list)  # shapes that opened a value, most recent first
    searches: int = 0
    counts: Counter = field(default_factory=Counter)


class Resolver:
    """Finds the AAD of a value and which key opens it."""

    def __init__(self, keys: list[Key]):
        self.keys = keys
        self.columns: dict[tuple[str, str], ColumnState] = defaultdict(ColumnState)

    def resolve(self, table: str, column: str, row: dict[str, str], token: str):
        state = self.columns[(table, column)]
        for shape in state.shapes:
            hit = self._try(shape, row, token)
            if hit:
                return hit
        if state.searches >= MAX_SEARCHES:
            return None
        state.searches += 1
        for shape in candidates(table, column, row):
            if shape in state.shapes:
                continue
            hit = self._try(shape, row, token)
            if hit:
                state.shapes.insert(0, shape)
                return hit
        return None

    def _try(self, shape: str, row: dict[str, str], token: str):
        try:
            aad = shape.format_map(row)
        except (KeyError, IndexError, ValueError):
            return None
        for key in self.keys:
            plaintext = key.open(token, aad)
            if plaintext is not None:
                return key, aad, plaintext
        return None


@dataclass
class Column:
    table: str
    name: str
    type: str


def text_columns(cur) -> list[Column]:
    cur.execute(
        """
        SELECT c.relname, a.attname, format_type(a.atttypid, a.atttypmod)
        FROM pg_attribute a
        JOIN pg_class c ON c.oid = a.attrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relkind IN ('r', 'p') AND n.nspname = 'public'
          AND a.attnum > 0 AND NOT a.attisdropped
          AND a.atttypid IN ('text'::regtype, 'varchar'::regtype, 'bpchar'::regtype,
                             'json'::regtype, 'jsonb'::regtype,
                             COALESCE(to_regtype('citext'), 'text'::regtype))
        ORDER BY 1, 2
        """
    )
    return [Column(*r) for r in cur.fetchall()]


def tables_with_tokens(cur, columns: list[Column]) -> dict[str, list[Column]]:
    found: dict[str, list[Column]] = defaultdict(list)
    for col in columns:
        cur.execute(
            sql.SQL("SELECT EXISTS (SELECT 1 FROM {} WHERE {}::text LIKE %s)").format(
                sql.Identifier(col.table), sql.Identifier(col.name)
            ),
            (f"%{PREFIX}%",),
        )
        if cur.fetchone()[0]:
            found[col.table].append(col)
    return dict(found)


def rows_of(cur, table: str, cols: list[Column]):
    where = sql.SQL(" OR ").join(sql.SQL("{}::text LIKE %s").format(sql.Identifier(c.name)) for c in cols)
    query = sql.SQL("SELECT ctid::text, to_jsonb(t), {} FROM {} t WHERE {}").format(
        sql.SQL(", ").join(sql.SQL("{}::text").format(sql.Identifier(c.name)) for c in cols),
        sql.Identifier(table),
        where,
    )
    cur.execute(query, [f"%{PREFIX}%"] * len(cols))
    for ctid, record, *values in cur.fetchall():
        row = {k: s for k, v in record.items() if (s := scalar(v)) is not None}
        yield ctid, row, values


def sweep(conn, resolver: Resolver, new: Key | None):
    """Opens every enc:v1: value. With new, re-seals each one under it.

    Returns {(table, column): Counter}, the values that did not open, and a
    SHA-256 of every plaintext by its AAD.
    """
    cur = conn.cursor()
    found = tables_with_tokens(cur, text_columns(cur))
    if new is not None:
        for table in found:
            cur.execute(sql.SQL("LOCK TABLE {} IN SHARE ROW EXCLUSIVE MODE").format(sql.Identifier(table)))
    unresolved: list[str] = []
    counts: dict[tuple[str, str], Counter] = defaultdict(Counter)
    digests: dict[str, bytes] = {}
    for table, cols in sorted(found.items()):
        updates = []
        for ctid, row, values in rows_of(cur, table, cols):
            changed: dict[str, str] = {}
            for col, value in zip(cols, values):
                if not value or PREFIX not in value:
                    continue
                out = value
                for token in dict.fromkeys(TOKEN.findall(value)):
                    hit = resolver.resolve(table, col.name, row, token)
                    if hit is None:
                        counts[(table, col.name)]["unresolved"] += 1
                        if len(unresolved) < 20:
                            unresolved.append(f"{table}.{col.name} at ctid {ctid}")
                        continue
                    key, aad, plaintext = hit
                    counts[(table, col.name)][key.name] += 1
                    digests[aad] = hashlib.sha256(plaintext).digest()
                    if PREFIX.encode() in plaintext:
                        sys.exit(f"{table}.{col.name} at ctid {ctid} holds ciphertext inside ciphertext; not handled")
                    if new is not None and key is not new:
                        out = out.replace(token, new.seal(plaintext, aad))
                if out != value:
                    changed[col.name] = out
            if changed:
                updates.append((ctid, changed))
        if new is None or not updates:
            continue
        types = {c.name: c.type for c in cols}
        for ctid, changed in updates:
            assignments = sql.SQL(", ").join(
                sql.SQL("{} = %s::{}").format(sql.Identifier(name), sql.SQL(types[name])) for name in changed
            )
            cur.execute(
                sql.SQL("UPDATE {} SET {} WHERE ctid = %s::tid").format(sql.Identifier(table), assignments),
                [*changed.values(), ctid],
            )
            if cur.rowcount != 1:
                sys.exit(f"{table} at ctid {ctid}: updated {cur.rowcount} rows, expected 1")
    return counts, unresolved, digests


def report(title: str, counts, resolver: Resolver):
    print(title)
    for (table, column), c in sorted(counts.items()):
        shapes = resolver.columns[(table, column)].shapes
        detail = " ".join(f"{k}={v}" for k, v in sorted(c.items()))
        print(f"  {table}.{column}: {detail}  aad={shapes[0] if shapes else '?'}")


def main() -> int:
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode not in ("check", "run"):
        print("usage: rekey.py check|run", file=sys.stderr)
        return 2
    old = Key("old", os.environ["SILO_OLD_SECRET_KEY"])
    new = Key("new", os.environ["SILO_NEW_SECRET_KEY"])
    if old.check == new.check:
        sys.exit("the old and the new SECRET_KEY are the same")
    print(f"old key check value {old.check}")
    print(f"new key check value {new.check}")

    with psycopg.connect(os.environ["DATABASE_URL"], autocommit=False) as conn:
        cur = conn.cursor()
        if mode == "check":
            cur.execute("SET TRANSACTION READ ONLY")
        cur.execute("SET LOCAL lock_timeout = '10s'")
        cur.execute("SET LOCAL statement_timeout = 0")
        if mode == "run":
            cur.execute(
                """
                SELECT coalesce(nullif(application_name, ''), usename), client_addr::text
                FROM pg_stat_activity
                WHERE datname = current_database() AND pid <> pg_backend_pid()
                  AND backend_type = 'client backend'
                """
            )
            others = cur.fetchall()
            if others:
                sys.exit(f"other clients are connected to the database, stop Silo first: {others}")

        resolver = Resolver([old, new])
        counts, unresolved, before = sweep(conn, resolver, None if mode == "check" else new)
        report("before:" if mode == "check" else "re-sealed:", counts, resolver)
        if unresolved:
            conn.rollback()
            print("values whose AAD was not found (nothing changed):", file=sys.stderr)
            for u in unresolved:
                print(f"  {u}", file=sys.stderr)
            return 1
        if not counts:
            conn.rollback()
            print("no enc:v1: values found")
            return 0
        if mode == "check":
            conn.rollback()
            if all(set(c) <= {"new"} for c in counts.values()):
                print("every value already opens under the new key")
            return 0

        # Verify from scratch: a fresh resolver, only the new key, and the
        # same plaintext under every AAD as before.
        verifier = Resolver([new])
        counted, unresolved, after = sweep(conn, verifier, None)
        report("after:", counted, verifier)
        if unresolved or after != before:
            conn.rollback()
            print("verification failed; rolled back, nothing changed", file=sys.stderr)
            return 1
        conn.commit()
        print("committed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
