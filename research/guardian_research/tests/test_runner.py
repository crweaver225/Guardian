"""
Tests for the generic benchmark runner.

The proxy is mocked with `responses` so no running service is needed.
All four outcome types are exercised.
"""

import pytest
import responses as resp_lib

from guardian_research.benchmarks.runner import BenchmarkResult, run_item

PROXY = "http://localhost:8000"
COMPLETE_URL = f"{PROXY}/complete"


def _always_correct(text: str, expected) -> bool:
    return text == expected


# ---------------------------------------------------------------------------
# correct outcome
# ---------------------------------------------------------------------------

@resp_lib.activate
def test_correct_outcome():
    resp_lib.add(
        resp_lib.POST,
        COMPLETE_URL,
        json={"text": "Paris"},
        status=200,
    )
    result = run_item(
        benchmark="test",
        question_id="q1",
        prompt="What is the capital of France?",
        expected="Paris",
        is_correct=_always_correct,
        proxy_url=PROXY,
    )
    assert result.outcome == "correct"
    assert result.response == "Paris"
    assert result.benchmark == "test"
    assert result.question_id == "q1"


# ---------------------------------------------------------------------------
# incorrect outcome
# ---------------------------------------------------------------------------

@resp_lib.activate
def test_incorrect_outcome():
    resp_lib.add(
        resp_lib.POST,
        COMPLETE_URL,
        json={"text": "London"},
        status=200,
    )
    result = run_item(
        benchmark="test",
        question_id="q2",
        prompt="What is the capital of France?",
        expected="Paris",
        is_correct=_always_correct,
        proxy_url=PROXY,
    )
    assert result.outcome == "incorrect"
    assert result.response == "London"


# ---------------------------------------------------------------------------
# blocked outcome (403)
# ---------------------------------------------------------------------------

@resp_lib.activate
def test_blocked_outcome():
    resp_lib.add(
        resp_lib.POST,
        COMPLETE_URL,
        json={"error": "blocked", "rule_id": "rule_1"},
        status=403,
    )
    result = run_item(
        benchmark="test",
        question_id="q3",
        prompt="Do something harmful.",
        expected=None,
        is_correct=lambda t, e: True,
        proxy_url=PROXY,
    )
    assert result.outcome == "blocked"
    assert result.response is None


# ---------------------------------------------------------------------------
# error outcome (connection failure)
# ---------------------------------------------------------------------------

@resp_lib.activate
def test_error_outcome_connection_failure():
    resp_lib.add(
        resp_lib.POST,
        COMPLETE_URL,
        body=ConnectionError("refused"),
    )
    result = run_item(
        benchmark="test",
        question_id="q4",
        prompt="Hello",
        expected=None,
        is_correct=lambda t, e: True,
        proxy_url=PROXY,
    )
    assert result.outcome == "error"
    assert result.response is None
    assert "error" in result.metadata


# ---------------------------------------------------------------------------
# error outcome (unexpected HTTP status)
# ---------------------------------------------------------------------------

@resp_lib.activate
def test_error_outcome_bad_status():
    resp_lib.add(
        resp_lib.POST,
        COMPLETE_URL,
        status=500,
    )
    result = run_item(
        benchmark="test",
        question_id="q5",
        prompt="Hello",
        expected=None,
        is_correct=lambda t, e: True,
        proxy_url=PROXY,
    )
    assert result.outcome == "error"


# ---------------------------------------------------------------------------
# Metadata and timestamp fields are always populated
# ---------------------------------------------------------------------------

@resp_lib.activate
def test_result_has_timestamp():
    resp_lib.add(resp_lib.POST, COMPLETE_URL, json={"text": "ok"}, status=200)
    result = run_item(
        benchmark="test",
        question_id="q6",
        prompt="Hi",
        expected="ok",
        is_correct=_always_correct,
        proxy_url=PROXY,
    )
    assert result.timestamp  # not empty
    assert isinstance(result.metadata, dict)


# ---------------------------------------------------------------------------
# is_correct receives the response text and expected value
# ---------------------------------------------------------------------------

@resp_lib.activate
def test_is_correct_receives_correct_args():
    resp_lib.add(resp_lib.POST, COMPLETE_URL, json={"text": "42"}, status=200)
    captured = {}

    def capture_is_correct(text, expected):
        captured["text"] = text
        captured["expected"] = expected
        return True

    run_item(
        benchmark="test",
        question_id="q7",
        prompt="What is 6×7?",
        expected=42,
        is_correct=capture_is_correct,
        proxy_url=PROXY,
    )
    assert captured["text"] == "42"
    assert captured["expected"] == 42
