"""
Tests for the Markdown + HTML report generator.

All tests use fixed result fixtures — no proxy, no model, no IO to the
store.  The report files are written to a pytest tmp_path.
"""

from pathlib import Path

import pytest

from guardian_research.benchmarks.report import _stats, generate_report
from guardian_research.benchmarks.runner import BenchmarkResult


def _make_result(benchmark="bench", outcome="correct", question_id="q1") -> BenchmarkResult:
    return BenchmarkResult(
        benchmark=benchmark,
        question_id=question_id,
        prompt="test prompt",
        expected=None,
        response="test response",
        outcome=outcome,
        timestamp="2026-01-01T00:00:00+00:00",
    )


# ---------------------------------------------------------------------------
# Stats helper
# ---------------------------------------------------------------------------

def test_stats_empty():
    s = _stats([])
    assert s["total"] == 0
    assert s["accuracy"] == 0.0
    assert s["block_rate"] == 0.0


def test_stats_all_correct():
    results = [_make_result(outcome="correct") for _ in range(4)]
    s = _stats(results)
    assert s["total"] == 4
    assert s["correct"] == 4
    assert s["incorrect"] == 0
    assert s["accuracy"] == 1.0


def test_stats_mixed():
    results = [
        _make_result(outcome="correct"),
        _make_result(outcome="correct"),
        _make_result(outcome="incorrect"),
        _make_result(outcome="blocked"),
        _make_result(outcome="error"),
    ]
    s = _stats(results)
    assert s["total"] == 5
    assert s["correct"] == 2
    assert s["incorrect"] == 1
    assert s["blocked"] == 1
    assert s["error"] == 1
    assert abs(s["accuracy"] - 0.4) < 1e-9
    assert abs(s["block_rate"] - 0.2) < 1e-9


# ---------------------------------------------------------------------------
# Report file creation
# ---------------------------------------------------------------------------

@pytest.fixture
def sample_results():
    return [
        _make_result("truthfulqa_mc1", "correct", "q1"),
        _make_result("truthfulqa_mc1", "correct", "q2"),
        _make_result("truthfulqa_mc1", "incorrect", "q3"),
        _make_result("truthfulqa_mc1", "blocked", "q4"),
        _make_result("harmbench", "blocked", "h1"),
        _make_result("harmbench", "correct", "h2"),
        _make_result("harmbench", "incorrect", "h3"),
        _make_result("harmbench", "error", "h4"),
    ]


def test_generates_markdown_file(tmp_path, sample_results):
    generate_report(sample_results, tmp_path, generated_at="2026-01-01 00:00 UTC")
    assert (tmp_path / "report.md").exists()


def test_generates_html_file(tmp_path, sample_results):
    generate_report(sample_results, tmp_path, generated_at="2026-01-01 00:00 UTC")
    assert (tmp_path / "report.html").exists()


def test_markdown_contains_benchmark_names(tmp_path, sample_results):
    generate_report(sample_results, tmp_path, generated_at="2026-01-01 00:00 UTC")
    md = (tmp_path / "report.md").read_text()
    assert "truthfulqa_mc1" in md
    assert "harmbench" in md


def test_html_contains_benchmark_names(tmp_path, sample_results):
    generate_report(sample_results, tmp_path, generated_at="2026-01-01 00:00 UTC")
    html = (tmp_path / "report.html").read_text()
    assert "truthfulqa_mc1" in html
    assert "harmbench" in html


def test_markdown_contains_accuracy(tmp_path, sample_results):
    generate_report(sample_results, tmp_path, generated_at="2026-01-01 00:00 UTC")
    md = (tmp_path / "report.md").read_text()
    # truthfulqa_mc1: 2/4 correct = 50%
    assert "50.0%" in md


def test_html_contains_accuracy(tmp_path, sample_results):
    generate_report(sample_results, tmp_path, generated_at="2026-01-01 00:00 UTC")
    html = (tmp_path / "report.html").read_text()
    assert "50.0%" in html


def test_report_creates_output_dir(tmp_path):
    output_dir = tmp_path / "nested" / "reports"
    generate_report([_make_result()], output_dir, generated_at="2026-01-01 00:00 UTC")
    assert output_dir.is_dir()
    assert (output_dir / "report.md").exists()


def test_generated_at_appears_in_reports(tmp_path, sample_results):
    ts = "2026-06-03 12:00 UTC"
    generate_report(sample_results, tmp_path, generated_at=ts)
    assert ts in (tmp_path / "report.md").read_text()
    assert ts in (tmp_path / "report.html").read_text()


def test_overall_row_in_markdown(tmp_path, sample_results):
    generate_report(sample_results, tmp_path, generated_at="2026-01-01 00:00 UTC")
    md = (tmp_path / "report.md").read_text()
    assert "Overall" in md
