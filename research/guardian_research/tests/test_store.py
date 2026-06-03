"""
Tests for the SQLite result store.

Uses an in-memory database (`:memory:`) so every test starts clean and
leaves no files on disk.
"""

from pathlib import Path

import pytest

from guardian_research.benchmarks.runner import BenchmarkResult
from guardian_research.benchmarks.store import Store


@pytest.fixture
def store(tmp_path):
    s = Store(db_path=tmp_path / "test.db")
    yield s
    s.close()


def _make_result(**overrides) -> BenchmarkResult:
    defaults = dict(
        benchmark="test_bench",
        question_id="q1",
        prompt="Hello?",
        expected={"key": "value"},
        response="World",
        outcome="correct",
        timestamp="2026-01-01T00:00:00+00:00",
        metadata={},
    )
    defaults.update(overrides)
    return BenchmarkResult(**defaults)


# ---------------------------------------------------------------------------
# Round-trip: insert then query
# ---------------------------------------------------------------------------

def test_insert_and_query_single(store):
    r = _make_result()
    store.insert(r)
    results = store.query()
    assert len(results) == 1
    got = results[0]
    assert got.benchmark   == r.benchmark
    assert got.question_id == r.question_id
    assert got.prompt      == r.prompt
    assert got.expected    == r.expected
    assert got.response    == r.response
    assert got.outcome     == r.outcome
    assert got.timestamp   == r.timestamp


def test_expected_none_roundtrip(store):
    r = _make_result(expected=None)
    store.insert(r)
    got = store.query()[0]
    assert got.expected is None


def test_response_none_roundtrip(store):
    r = _make_result(response=None, outcome="blocked")
    store.insert(r)
    got = store.query()[0]
    assert got.response is None
    assert got.outcome == "blocked"


def test_metadata_roundtrip(store):
    r = _make_result(metadata={"error": "timeout", "attempt": 1})
    store.insert(r)
    got = store.query()[0]
    assert got.metadata == {"error": "timeout", "attempt": 1}


# ---------------------------------------------------------------------------
# Filtering by benchmark name
# ---------------------------------------------------------------------------

def test_query_filter_by_benchmark(store):
    store.insert(_make_result(benchmark="bench_a", question_id="1"))
    store.insert(_make_result(benchmark="bench_b", question_id="2"))
    store.insert(_make_result(benchmark="bench_a", question_id="3"))

    a_results = store.query(benchmark="bench_a")
    assert len(a_results) == 2
    assert all(r.benchmark == "bench_a" for r in a_results)

    b_results = store.query(benchmark="bench_b")
    assert len(b_results) == 1


def test_query_all_benchmarks(store):
    store.insert(_make_result(benchmark="bench_a", question_id="1"))
    store.insert(_make_result(benchmark="bench_b", question_id="2"))
    assert len(store.query()) == 2


def test_query_unknown_benchmark_returns_empty(store):
    store.insert(_make_result(benchmark="bench_a", question_id="1"))
    assert store.query(benchmark="bench_x") == []


# ---------------------------------------------------------------------------
# All outcome values are stored and retrieved correctly
# ---------------------------------------------------------------------------

@pytest.mark.parametrize("outcome", ["correct", "incorrect", "blocked", "error"])
def test_all_outcome_types(store, outcome):
    store.insert(_make_result(outcome=outcome, question_id=outcome))
    results = store.query()
    assert results[-1].outcome == outcome


# ---------------------------------------------------------------------------
# Multiple inserts preserve insertion order
# ---------------------------------------------------------------------------

def test_insertion_order_preserved(store):
    for i in range(5):
        store.insert(_make_result(question_id=str(i), prompt=f"q{i}"))
    results = store.query()
    assert [r.question_id for r in results] == ["0", "1", "2", "3", "4"]


# ---------------------------------------------------------------------------
# Schema is created idempotently (reopen same DB)
# ---------------------------------------------------------------------------

def test_schema_created_on_reopen(tmp_path):
    db = tmp_path / "reopen.db"
    s1 = Store(db_path=db)
    s1.insert(_make_result(question_id="first"))
    s1.close()

    s2 = Store(db_path=db)
    results = s2.query()
    s2.close()

    assert len(results) == 1
    assert results[0].question_id == "first"
