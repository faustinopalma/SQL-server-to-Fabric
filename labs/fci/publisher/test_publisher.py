from contextlib import closing
from decimal import Decimal
import io
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import unittest
from urllib.parse import parse_qs, urlsplit

import pyarrow.parquet as pq

from publisher import (FENCE_ID, METADATA, OneLake, PublisherError, SqlOrders, change_rows,
                       complete_batch, publish_once)


URL = ("https://onelake.dfs.fabric.microsoft.com/619ddc92-ee4f-4f69-8e96-e7386c77e087/"
       "ac235788-b353-4522-a9ce-6802121e1fac/Files/LandingZone")
AMOUNT = Decimal("125.40")
FENCE = "12345678901234567890"


def lsn(value):
    return value.to_bytes(10, "big")


def raw(commit, command, seq, operation, key, status="New"):
    return lsn(commit), command, lsn(seq), operation, key, status, AMOUNT


class FixtureSource:
    def seed(self, fence, limit):
        return "source", lsn(5), [(1, "New", AMOUNT)]

    def changes(self, source_id, previous, limit):
        if previous != lsn(5):
            raise AssertionError("Unexpected checkpoint")
        return lsn(9), [(1, "Paid", AMOUNT, 1), (2, "New", AMOUNT, 0), (1, "Paid", AMOUNT, 2)]


class NoSql:
    def __getattr__(self, _name):
        raise AssertionError("Recovery must use the journal without querying SQL.")


class FakeOneLake(OneLake):
    def __init__(self, root):
        super().__init__(URL, "fake-token")
        self.fake_root = root
        self.fake_root.mkdir(parents=True, exist_ok=True)
        self.calls = []

    def request(self, method, path, statuses, *, body=None, headers=None, read_limit=0):
        parsed = urlsplit(path)
        query = parse_qs(parsed.query)
        resource = query.get("resource", [None])[0]
        action = query.get("action", [None])[0]
        local = self.fake_root / parsed.path.removeprefix(self.root).lstrip("/")
        self.calls.append((method, path))
        response_headers, content = {}, b""
        if method == "HEAD":
            status = 200 if local.exists() else 404
            response_headers["x-ms-resource-type"] = "directory" if local.is_dir() else "file"
        elif method == "GET":
            status = 200 if local.is_file() else 404
            if status == 200:
                content = local.read_bytes()[:read_limit]
                response_headers["ETag"] = '"verified"'
        elif method == "PUT" and resource == "directory":
            self.assert_conditional(headers)
            status = 409 if local.exists() else 201
            local.mkdir(exist_ok=True)
        elif method == "PUT" and resource == "file":
            assert local.name.startswith("_pending_")
            local.write_bytes(b"")
            status = 201
        elif method == "PATCH" and action == "append":
            assert query["position"] == ["0"]
            local.write_bytes(body)
            status = 202
        elif method == "PATCH" and action == "flush":
            assert query["position"] == [str(local.stat().st_size)]
            status = 200
        elif method == "PUT" and headers and headers.get("x-ms-rename-source"):
            self.assert_conditional(headers)
            assert headers["x-ms-source-if-match"] == '"verified"'
            stage = self.fake_root / headers["x-ms-rename-source"].removeprefix(self.root).lstrip("/")
            status = 412 if local.exists() else 201
            if status == 201:
                stage.rename(local)
        else:
            raise AssertionError((method, path))
        if status not in statuses:
            raise AssertionError((method, path, status))
        return status, response_headers, content

    @staticmethod
    def assert_conditional(headers):
        assert headers["If-None-Match"] == "*"


class FixtureCursor:
    def __init__(self, results):
        self.results = iter(results)

    def execute(self, query, *params):
        expected, expected_params, self.result = next(self.results)
        assert expected in " ".join(query.split()), query
        assert params == expected_params, params
        return self

    def fetchone(self):
        return self.result

    def fetchall(self):
        return self.result

    def close(self):
        pass


class FixtureConnection:
    def __init__(self, results):
        self.results = results

    def cursor(self):
        return FixtureCursor(self.results)

    def close(self):
        pass


class CdcTests(unittest.TestCase):
    def source(self, query_results):
        source = SqlOrders("fci", "Lab")
        source.connect = lambda: FixtureConnection(query_results)
        return source

    def test_seed_requires_a_retained_captured_fence_and_reads_snapshot(self):
        results = [
            ("FROM sys.tables", (), ("fci", "Lab", 12, "2026-03-04 10:11:12.000")),
            ("WITH (TABLOCK, HOLDLOCK)", (11,), [(1, "New", AMOUNT)]),
            ("WHERE OrderId = ? AND Status = ?", (FENCE_ID, FENCE), [(lsn(7), 2), (lsn(7), 1)]),
            ("ORDER BY __$start_lsn DESC", (), (lsn(7),)),
            ("sys.fn_cdc_get_min_lsn", (), (lsn(3), lsn(9))),
        ]
        _, checkpoint, orders = self.source(results).seed(FENCE, 10)
        self.assertEqual((checkpoint, orders), (lsn(7), [(1, "New", AMOUNT)]))
        results[3] = ("ORDER BY __$start_lsn DESC", (), (lsn(8),))
        with self.assertRaisesRegex(PublisherError, "not the latest"):
            self.source(results).seed(FENCE, 10)
        results[2] = ("WHERE OrderId = ? AND Status = ?", (FENCE_ID, FENCE), [])
        with self.assertRaisesRegex(PublisherError, "Seed fence not found"):
            self.source(results).seed(FENCE, 10)

    def test_fails_for_existing_retention_gap_or_cleanup_during_read(self):
        source_id = '["fci","Lab",12,"2026-03-04 10:11:12.000"]'
        identity = ("FROM sys.tables", (), ("fci", "Lab", 12, "2026-03-04 10:11:12.000"))
        with self.assertRaisesRegex(PublisherError, "CDC retention gap"):
            self.source([identity, ("fn_cdc_increment_lsn", (lsn(5),), (lsn(6), lsn(7), lsn(9)))]
                        ).changes(source_id, lsn(5), 10)
        sources = [
            identity,
            ("fn_cdc_increment_lsn", (lsn(5),), (lsn(6), lsn(6), lsn(9))),
            ("ORDER BY __$start_lsn, __$command_id", (11, lsn(6), lsn(9)), [raw(7, 1, 1, 2, 1)]),
            ("fn_cdc_get_min_lsn", (), (lsn(7),)),
        ]
        with self.assertRaisesRegex(PublisherError, "CDC retention gap"):
            self.source(sources).changes(source_id, lsn(5), 10)

    def test_batches_do_not_split_commit_lsn(self):
        rows = [raw(6, 1, 1, 2, 1), raw(7, 1, 1, 3, 1), raw(7, 1, 1, 4, 1)]
        self.assertEqual(complete_batch(rows, 2, lsn(9)), (rows[:1], lsn(6)))
        self.assertEqual(complete_batch(rows, 3, lsn(9)), (rows, lsn(9)))
        with self.assertRaisesRegex(PublisherError, "exceeds"):
            complete_batch(rows[1:], 1, lsn(9))

    def test_orders_updates_key_changes_and_deletes_in_command_order(self):
        rows = [
            raw(6, 1, 9, 2, 1),
            raw(6, 2, 4, 3, 1), raw(6, 2, 4, 4, 1, "Paid"),
            raw(6, 3, 5, 3, 1, "Paid"), raw(6, 3, 5, 4, 2, "Paid"),
            raw(6, 4, 3, 1, 2, "Paid"),
        ]
        self.assertEqual([(i, s, m) for i, s, _, m in change_rows(rows)],
                         [(1, "New", 0), (1, "Paid", 1), (1, "Paid", 2),
                          (2, "Paid", 0), (2, "Paid", 2)])
        with self.assertRaisesRegex(PublisherError, "Unexpected CDC update images"):
            list(change_rows([raw(6, 2, 4, 4, 1)]))


class PublisherTests(unittest.TestCase):
    def setUp(self):
        from tempfile import TemporaryDirectory

        parent = Path(__file__).parent / ".test-tmp"
        parent.mkdir(exist_ok=True)
        temp = TemporaryDirectory(prefix="run-", dir=parent)
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.state = self.root / "state.sqlite"
        self.lake = FakeOneLake(self.root / "lake")
        self.table = self.lake.fake_root / "dbo.schema" / "Orders"
        self.source = FixtureSource()

    def checkpoint(self):
        with closing(sqlite3.connect(self.state)) as db:
            return db.execute("SELECT next_sequence, committed_lsn, pending_lsn, pending_file FROM stream"
                              ).fetchone()

    def test_seed_and_incremental_files_match_the_landing_contract(self):
        publish_once(self.state, self.source, self.lake, fence=FENCE)
        self.assertEqual((self.table / "_metadata.json").read_bytes(), METADATA)
        seed = pq.read_table(self.table / "00000000000000000001.parquet")
        self.assertEqual(seed.column_names, ["OrderId", "Status", "Amount"])
        self.assertEqual(seed.to_pylist(), [{"OrderId": 1, "Status": "New", "Amount": AMOUNT}])
        self.assertEqual(str(seed.schema.field("Amount").type), "decimal128(12, 2)")
        publish_once(self.state, self.source, self.lake)
        cdc = pq.read_table(self.table / "00000000000000000002.parquet")
        self.assertEqual(cdc.column_names, ["OrderId", "Status", "Amount", "__rowMarker__"])
        self.assertEqual(cdc["__rowMarker__"].to_pylist(), [1, 0, 2])
        self.assertEqual(cdc.schema.metadata[b"publisher.through_lsn"], lsn(9).hex().encode())
        self.assertEqual(self.checkpoint(), (3, lsn(9), None, None))

    def test_process_crash_after_upload_recovers_without_sql_or_remote_rewrite(self):
        publish_once(self.state, self.source, self.lake, fence=FENCE)
        child = subprocess.run([sys.executable, "-B", __file__, "--crash-fixture", str(self.root)],
                               check=False, capture_output=True)
        self.assertEqual(child.returncode, 75, child.stderr.decode())
        sequence, committed, pending, payload = self.checkpoint()
        self.assertEqual((sequence, committed, pending), (2, lsn(5), lsn(9)))
        final = self.table / "00000000000000000002.parquet"
        self.assertEqual(final.read_bytes(), payload)
        self.assertEqual(pq.read_table(io.BytesIO(payload)).num_rows, 3)
        self.lake.calls.clear()
        publish_once(self.state, NoSql(), self.lake)
        self.assertEqual(self.lake.calls, [("GET", f"{self.lake.table}/{final.name}")])
        self.assertEqual(self.checkpoint(), (3, lsn(9), None, None))

    def test_conflicting_file_is_not_overwritten_or_committed(self):
        publish_once(self.state, self.source, self.lake, fence=FENCE)
        conflicting_file = self.table / "00000000000000000002.parquet"
        conflicting_file.write_bytes(b"another publisher")
        with self.assertRaisesRegex(PublisherError, "refusing to overwrite"):
            publish_once(self.state, self.source, self.lake)
        self.assertEqual(self.checkpoint()[:3], (2, lsn(5), lsn(9)))
        self.assertEqual(conflicting_file.read_bytes(), b"another publisher")

    def test_empty_batch_advances_lsn_without_allocating_sequence(self):
        publish_once(self.state, self.source, self.lake, fence=FENCE)
        self.source.changes = lambda *_args: (lsn(9), [])
        self.lake.calls.clear()
        publish_once(self.state, self.source, self.lake)
        self.assertEqual(self.checkpoint(), (2, lsn(9), None, None))
        self.assertEqual(self.lake.calls, [])

    def test_url_rejects_non_fabric_authority_and_query(self):
        for value in (URL.replace("fabric.microsoft.com", "example.com"), URL + "?sig=x",
                      URL.replace("https://", "https://someone@"), URL.replace("https:", "http:")):
            with self.subTest(value=value), self.assertRaises(PublisherError):
                OneLake(value, "fake-token")


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--crash-fixture":
        root = Path(sys.argv[2])
        publish_once(root / "state.sqlite", FixtureSource(), FakeOneLake(root / "lake"),
                     after_publish=lambda: os._exit(75))
    else:
        unittest.main()
