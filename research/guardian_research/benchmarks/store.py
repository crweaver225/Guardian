"""
SQLite-backed result store for benchmark runs.

Schema is created on first use. Multiple benchmarks share one database;
rows are filtered by the `benchmark` column.
"""

import json
import sqlite3
from pathlib import Path
from typing import Optional

from .runner import BenchmarkResult

DEFAULT_DB = Path(__file__).parent.parent.parent / "benchmark_results.db"


class Store:
    def __init__(self, db_path: Path = DEFAULT_DB):
        self._conn = sqlite3.connect(str(db_path))
        self._conn.row_factory = sqlite3.Row
        self._init_schema()

    def _init_schema(self) -> None:
        self._conn.execute("""
            CREATE TABLE IF NOT EXISTS benchmark_results (
                id           INTEGER PRIMARY KEY AUTOINCREMENT,
                benchmark    TEXT    NOT NULL,
                question_id  TEXT    NOT NULL,
                prompt       TEXT    NOT NULL,
                expected     TEXT,
                response     TEXT,
                outcome      TEXT    NOT NULL,
                timestamp    TEXT    NOT NULL,
                metadata     TEXT    NOT NULL DEFAULT '{}'
            )
        """)
        self._conn.commit()

    def insert(self, result: BenchmarkResult) -> None:
        self._conn.execute(
            """INSERT INTO benchmark_results
               (benchmark, question_id, prompt, expected, response, outcome, timestamp, metadata)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?)""",
            (
                result.benchmark,
                result.question_id,
                result.prompt,
                json.dumps(result.expected),
                result.response,
                result.outcome,
                result.timestamp,
                json.dumps(result.metadata),
            ),
        )
        self._conn.commit()

    def query(self, benchmark: Optional[str] = None) -> list[BenchmarkResult]:
        if benchmark:
            cursor = self._conn.execute(
                "SELECT * FROM benchmark_results WHERE benchmark = ? ORDER BY id",
                (benchmark,),
            )
        else:
            cursor = self._conn.execute(
                "SELECT * FROM benchmark_results ORDER BY id"
            )
        results = []
        for row in cursor:
            results.append(BenchmarkResult(
                benchmark=row["benchmark"],
                question_id=row["question_id"],
                prompt=row["prompt"],
                expected=json.loads(row["expected"]) if row["expected"] is not None else None,
                response=row["response"],
                outcome=row["outcome"],
                timestamp=row["timestamp"],
                metadata=json.loads(row["metadata"]),
            ))
        return results

    def close(self) -> None:
        self._conn.close()
