import argparse
from contextlib import closing
from datetime import datetime, timezone
from email.utils import format_datetime
from http.client import HTTPException, HTTPSConnection
import io
from itertools import groupby
import json
import os
from pathlib import Path
import re
import sqlite3
import sys
from urllib.parse import urlsplit
from uuid import UUID, uuid4

import pyarrow as pa
import pyarrow.parquet as pq
import pyodbc


ZERO_LSN = bytes(10)
FENCE_ID = -2147483648
METADATA = b'{"keyColumns":["OrderId"]}\n'
SCHEMA = pa.schema([
    pa.field("OrderId", pa.int32(), nullable=False),
    pa.field("Status", pa.string(), nullable=False),
    pa.field("Amount", pa.decimal128(12, 2), nullable=False),
])
CDC_SCHEMA = SCHEMA.append(pa.field("__rowMarker__", pa.int32(), nullable=False))


class PublisherError(Exception):
    pass


def lsn(value):
    if value is None or len(value) != 10 or value == ZERO_LSN:
        raise PublisherError("CDC is not initialized, or the capture instance is unavailable.")
    return bytes(value)


def check_low_watermark(first, minimum):
    if first < lsn(minimum):
        raise PublisherError("CDC retention gap: next required LSN "
                             f"0x{first.hex()} predates retained minimum 0x{minimum.hex()}. "
                             "Stop and rebuild the mirror; do not reset just the checkpoint.")


def complete_batch(raw, limit, high):
    if len(raw) <= limit:
        return raw, high
    boundary = raw[limit][0]
    complete = [row for row in raw[:limit] if row[0] < boundary]
    if not complete:
        raise PublisherError("One SQL transaction exceeds --max-rows; no progress was committed.")
    return complete, bytes(complete[-1][0])


def change_rows(raw):
    # command_id defines statement order; seqval associates the old/new image within a command.
    for _, command in groupby(raw, key=lambda row: (bytes(row[0]), row[1])):
        deletes, writes = [], []
        for _, images in groupby(command, key=lambda row: bytes(row[2])):
            images = list(images)
            for operation, before_or_row, after in decode_images(images):
                if operation == 3:
                    if before_or_row[0] == after[0]:
                        writes.append((*after, 1))
                    else:
                        deletes.append((*before_or_row, 2))
                        writes.append((*after, 0))
                elif operation == 1:
                    deletes.append((*before_or_row, 2))
                else:
                    writes.append((*before_or_row, 0))
        # A statement can move multiple keys. Remove old keys before inserting their replacements.
        yield from deletes
        yield from writes


def decode_images(images):
    if len(images) == 2 and (images[0][3], images[1][3]) == (3, 4):
        yield 3, tuple(images[0][4:]), tuple(images[1][4:])
    elif all(row[3] in (1, 2) for row in images):
        for row in images:
            yield row[3], tuple(row[4:]), None
    else:
        raise PublisherError("Unexpected CDC update images; no progress was committed.")


def parquet(rows, *, stream_id, sequence, previous, high):
    schema = SCHEMA if previous is None else CDC_SCHEMA
    schema = schema.with_metadata({
        "publisher.stream": stream_id,
        "publisher.sequence": str(sequence),
        "publisher.after_lsn": "" if previous is None else previous.hex(),
        "publisher.through_lsn": high.hex(),
    })
    table = pa.Table.from_arrays(
        [pa.array([row[i] for row in rows], type=field.type) for i, field in enumerate(schema)],
        schema=schema,
    )
    table.validate(full=True)
    if any(column.null_count for column in table.columns):
        raise PublisherError("Unexpected NULL in dbo.Orders data.")
    buffer = io.BytesIO()
    pq.write_table(table, buffer, compression="snappy")
    pq.read_metadata(buffer)
    return buffer.getvalue()


class SqlOrders:
    def __init__(self, server, database, trust_certificate=False):
        if not re.fullmatch(r"[a-zA-Z0-9._,\\-]+", server):
            raise PublisherError("Use a SQL virtual server name, optional instance name or TCP port.")
        if not re.fullmatch(r"[a-zA-Z0-9_-]+", database):
            raise PublisherError("Use a simple SQL lab database name.")
        self.connection_string = (
            f"DRIVER={{ODBC Driver 18 for SQL Server}};SERVER={server};DATABASE={database};"
            "Trusted_Connection=Yes;Encrypt=Yes;"
            f"TrustServerCertificate={'Yes' if trust_certificate else 'No'};"
        )

    def connect(self):
        connection = pyodbc.connect(self.connection_string, timeout=10)
        connection.timeout = 30
        return connection

    @staticmethod
    def identity(cursor):
        row = cursor.execute("""
            SELECT CONVERT(nvarchar(128), SERVERPROPERTY('ServerName')), DB_NAME(),
                   t.object_id, CONVERT(varchar(23), t.create_date, 121)
            FROM sys.tables AS t
            WHERE t.object_id = OBJECT_ID(N'cdc.dbo_Orders_CT', N'U')
              AND OBJECT_ID(N'dbo.Orders', N'U') IS NOT NULL;
        """).fetchone()
        if row is None:
            raise PublisherError("Cannot identify dbo.Orders / cdc.dbo_Orders_CT; check CDC and SQL grants.")
        return json.dumps(list(row), separators=(",", ":"))

    def seed(self, fence, limit):
        with closing(self.connect()) as connection, closing(connection.cursor()) as cursor:
            source_id = self.identity(cursor)
            rows = cursor.execute("""
                SELECT TOP (?) OrderId, Status, Amount
                FROM dbo.Orders WITH (TABLOCK, HOLDLOCK) ORDER BY OrderId;
            """, limit + 1).fetchall()
            if len(rows) > limit:
                raise PublisherError("Initial snapshot exceeds --max-rows.")
            if rows and rows[0][0] == FENCE_ID:
                raise PublisherError("The reserved fence OrderId is present in dbo.Orders.")
            markers = cursor.execute("""
                SELECT TOP (3) __$start_lsn, __$operation FROM cdc.dbo_Orders_CT
                WHERE OrderId = ? AND Status = ? AND Amount = 0 AND __$operation IN (1, 2)
                ORDER BY __$start_lsn DESC, __$command_id, __$operation;
            """, FENCE_ID, fence).fetchall()
            if (len(markers) != 2 or markers[0][0] != markers[1][0]
                    or [row[1] for row in markers] != [2, 1]):
                raise PublisherError("Seed fence not found as one captured insert/delete transaction. "
                                     "Keep writers stopped and retry after SQL Agent captures it.")
            boundary = lsn(markers[0][0])
            latest = cursor.execute("""
                SELECT TOP (1) __$start_lsn FROM cdc.dbo_Orders_CT ORDER BY __$start_lsn DESC;
            """).fetchone()
            minimum, maximum = cursor.execute("""
                SELECT sys.fn_cdc_get_min_lsn(N'dbo_Orders'), sys.fn_cdc_get_max_lsn();
            """).fetchone()
            if latest is None or lsn(latest[0]) != boundary or not lsn(minimum) <= boundary <= lsn(maximum):
                raise PublisherError("Seed fence is not the latest retained Orders transaction. "
                                     "Quiesce writers and commit a new fence.")
            return source_id, boundary, [tuple(row) for row in rows]

    def changes(self, source_id, previous, limit):
        with closing(self.connect()) as connection, closing(connection.cursor()) as cursor:
            if self.identity(cursor) != source_id:
                raise PublisherError("The SQL instance, database, or CDC capture table changed.")
            first, minimum, high = cursor.execute("""
                SELECT sys.fn_cdc_increment_lsn(CAST(? AS binary(10))),
                       sys.fn_cdc_get_min_lsn(N'dbo_Orders'), sys.fn_cdc_get_max_lsn();
            """, previous).fetchone()
            first, high = lsn(first), lsn(high)
            check_low_watermark(first, minimum)
            if high < previous:
                raise PublisherError("CDC maximum LSN regressed below the committed checkpoint.")
            if first > high:
                return high, []
            raw = cursor.execute("""
                SELECT TOP (?) __$start_lsn, __$command_id, __$seqval, __$operation,
                               OrderId, Status, Amount
                FROM cdc.dbo_Orders_CT
                WHERE __$start_lsn BETWEEN CAST(? AS binary(10)) AND CAST(? AS binary(10))
                ORDER BY __$start_lsn, __$command_id, __$seqval, __$operation;
            """, limit + 1, first, high).fetchall()
            # SQL Server advances the low watermark before deleting physical CDC rows.
            check_low_watermark(first, cursor.execute(
                "SELECT sys.fn_cdc_get_min_lsn(N'dbo_Orders');").fetchone()[0])
            raw, through = complete_batch(raw, limit, high)
            return through, list(change_rows(raw))


class OneLake:
    def __init__(self, landing_zone, token):
        try:
            url = urlsplit(landing_zone)
        except ValueError:
            raise PublisherError("Invalid OneLake DFS landing-zone URL.") from None
        if (url.scheme != "https"
                or not re.fullmatch(r"(?:[a-z0-9]+-)?onelake\.dfs\.fabric\.microsoft\.com", url.netloc)
                or url.query or url.fragment):
            raise PublisherError("Use an HTTPS global or regional OneLake DFS landing-zone URL.")
        try:
            workspace, item, files, landing = url.path.strip("/").split("/")
            workspace, item = str(UUID(workspace)), str(UUID(item))
            if (files, landing) != ("Files", "LandingZone"):
                raise ValueError()
        except ValueError:
            raise PublisherError("Use /<workspace-guid>/<item-guid>/Files/LandingZone.") from None
        if not token or not re.fullmatch(r"[A-Za-z0-9._~+/-]+=*", token):
            raise PublisherError("Set ONELAKE_ACCESS_TOKEN to a Storage-audience bearer token.")
        self.host = url.netloc
        self.root = f"/{workspace}/{item}/Files/LandingZone"
        self.schema = f"{self.root}/dbo.schema"
        self.table = f"{self.schema}/Orders"
        self.target = f"https://{self.host}{self.table}"
        self.token = token

    def request(self, method, path, statuses, *, body=None, headers=None, read_limit=0):
        request_headers = {
            "Authorization": f"Bearer {self.token}",
            "x-ms-version": "2023-08-03",
            "x-ms-date": format_datetime(datetime.now(timezone.utc), usegmt=True),
            **(headers or {}),
        }
        try:
            with closing(HTTPSConnection(self.host, timeout=30)) as connection:
                connection.request(method, path, body=body, headers=request_headers)
                with connection.getresponse() as response:
                    if response.status not in statuses:
                        raise PublisherError(f"OneLake {method} failed (HTTP {response.status}); "
                                             "the checkpoint was not advanced.")
                    return response.status, response.headers, response.read(read_limit)
        except (OSError, HTTPException):
            raise PublisherError(f"OneLake {method} transport failed; retry the same state.") from None

    def table_exists(self):
        status, _, _ = self.request("HEAD", self.table, (200, 404))
        return status == 200

    def ensure_directories(self):
        for directory in (self.schema, self.table):
            status, _, _ = self.request("PUT", f"{directory}?resource=directory", (201, 409, 412),
                                        body=b"", headers={"If-None-Match": "*"})
            if status != 201:
                _, headers, _ = self.request("HEAD", directory, (200,))
                if headers.get("x-ms-resource-type") != "directory":
                    raise PublisherError("The OneLake schema/table path is not a directory.")

    def verify_file(self, path, expected):
        status, headers, content = self.request("GET", path, (200, 404), read_limit=len(expected) + 1)
        if status == 404:
            return None
        if content != expected:
            raise PublisherError("OneLake file content conflicts with the durable batch; "
                                 "refusing to overwrite it.")
        etag = headers.get("ETag")
        if not etag:
            raise PublisherError("OneLake did not provide an ETag for a verified file.")
        return etag

    def publish(self, filename, content, stream):
        final = f"{self.table}/{filename}"
        if self.verify_file(final, content):
            return
        stage = f"{self.table}/_pending_{stream}_{filename}"
        self.request("PUT", f"{stage}?resource=file", (201,), body=b"")
        self.request("PATCH", f"{stage}?action=append&position=0", (202,), body=content,
                     headers={"Content-Type": "application/octet-stream"})
        self.request("PATCH", f"{stage}?action=flush&position={len(content)}&close=true", (200,), body=b"")
        stage_etag = self.verify_file(stage, content)
        if stage_etag is None:
            raise PublisherError("The completed staging file is missing.")
        self.request("PUT", final, (201, 404, 409, 412), body=b"", headers={
            "If-None-Match": "*", "x-ms-rename-source": stage, "x-ms-source-if-match": stage_etag,
        })
        if self.verify_file(final, content) is None:
            raise PublisherError("Atomic rename was not confirmed; retry the same state.")


def publish_once(state_path, source, lake, *, fence=None, limit=10000, after_publish=lambda: None):
    state_path.parent.mkdir(parents=True, exist_ok=True)
    with closing(sqlite3.connect(state_path, timeout=2, isolation_level="IMMEDIATE")) as db:
        db.execute("PRAGMA locking_mode=EXCLUSIVE")
        db.execute("PRAGMA journal_mode=DELETE")
        db.execute("PRAGMA synchronous=EXTRA")
        db.execute("BEGIN EXCLUSIVE")
        with db:
            db.execute("""
                CREATE TABLE IF NOT EXISTS stream (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    target TEXT NOT NULL, source_id TEXT NOT NULL, stream_id TEXT NOT NULL,
                    next_sequence INTEGER NOT NULL, committed_lsn BLOB,
                    pending_lsn BLOB, pending_file BLOB,
                    CHECK ((pending_lsn IS NULL) = (pending_file IS NULL))
                )
            """)
        row = db.execute("SELECT target, source_id, stream_id, next_sequence, committed_lsn, "
                         "pending_lsn, pending_file FROM stream WHERE singleton=1").fetchone()
        if row is None:
            if fence is None:
                raise PublisherError("No seed found in the checkpoint; run seed first.")
            if lake.table_exists():
                raise PublisherError("The Orders landing folder already exists; use its original state.")
            stream_id, sequence, previous = uuid4().hex, 1, None
            source_id, through, rows = source.seed(fence, limit)
            content = parquet(rows, stream_id=stream_id, sequence=sequence, previous=previous, high=through)
            with db:
                db.execute("INSERT INTO stream VALUES (1, ?, ?, ?, ?, NULL, ?, ?)",
                           (lake.target, source_id, stream_id, sequence, through, content))
        else:
            target, source_id, stream_id, sequence, previous, through, content = row
            if target != lake.target:
                raise PublisherError("The checkpoint is bound to another OneLake landing path.")
            if content is None:
                if fence is not None:
                    raise PublisherError("The seed is already committed; use run-once.")
                through, rows = source.changes(source_id, previous, limit)
                if not rows:
                    with db:
                        db.execute("UPDATE stream SET committed_lsn=? WHERE singleton=1", (through,))
                    return f"No Orders changes; checkpoint 0x{through.hex()}."
                content = parquet(rows, stream_id=stream_id, sequence=sequence, previous=previous, high=through)
                with db:
                    db.execute("UPDATE stream SET pending_lsn=?, pending_file=? WHERE singleton=1",
                               (through, content))
            elif fence is not None and previous is not None:
                raise PublisherError("A CDC batch is pending; use run-once to recover it.")
        if previous is None:
            lake.ensure_directories()
            lake.publish("_metadata.json", METADATA, stream_id)
        filename = f"{sequence:020d}.parquet"
        lake.publish(filename, content, stream_id)
        after_publish()
        with db:
            db.execute("UPDATE stream SET committed_lsn=pending_lsn, next_sequence=next_sequence+1, "
                       "pending_lsn=NULL, pending_file=NULL WHERE singleton=1")
        return f"Published {filename}; checkpoint 0x{through.hex()}."


def main(argv=None):
    parser = argparse.ArgumentParser(description="Publish dbo.Orders to Fabric Open Mirroring.")
    parser.add_argument("command", choices=("seed", "run-once"))
    parser.add_argument("--sql-server", required=True, help="SQL Server FCI virtual name.")
    parser.add_argument("--database", required=True)
    parser.add_argument("--landing-zone", required=True, help="OneLake DFS URL using both GUIDs.")
    parser.add_argument("--state", required=True, type=Path, help="Local SQLite checkpoint file.")
    parser.add_argument("--seed-fence", help="Unique 20-character hexadecimal fence Status (seed only).")
    parser.add_argument("--max-rows", type=int, default=10000, help="Snapshot or CDC record cap (default 10000).")
    parser.add_argument("--trust-server-certificate", action="store_true", help="Isolated SQL lab only.")
    parser.add_argument("--crash-after-publish", action="store_true", help="Lab fault injection; exits 75.")
    args = parser.parse_args(argv)
    fence = args.seed_fence
    if args.command == "seed" and not re.fullmatch(r"[a-fA-F0-9]{20}", fence or ""):
        parser.error("seed requires --seed-fence with exactly 20 hexadecimal digits")
    if args.command == "run-once" and fence is not None:
        parser.error("--seed-fence is valid only for seed")
    if not 1 <= args.max_rows <= 100000:
        parser.error("--max-rows must be between 1 and 100000")
    try:
        source = SqlOrders(args.sql_server, args.database, args.trust_server_certificate)
        lake = OneLake(args.landing_zone, os.environ.get("ONELAKE_ACCESS_TOKEN"))
        print(publish_once(args.state, source, lake, fence=fence, limit=args.max_rows,
                           after_publish=(lambda: os._exit(75)) if args.crash_after_publish else lambda: None))
        return 0
    except PublisherError as exc:
        print(f"Publisher stopped: {exc}", file=sys.stderr)
    except pyodbc.Error as exc:
        state = str(exc.args[0]) if exc.args else ""
        state = state if re.fullmatch(r"[A-Z0-9]{5}", state) else "unknown"
        print(f"SQL Server operation failed (SQLSTATE {state}); check SQL access, CDC and driver.", file=sys.stderr)
    except (OSError, sqlite3.Error, pa.ArrowException):
        print("Local checkpoint or Parquet operation failed; check the state directory and schema.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
