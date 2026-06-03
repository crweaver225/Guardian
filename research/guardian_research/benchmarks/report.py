"""
Report generator for benchmark results.

Writes report.md and report.html to an output directory.
Uses Jinja2 for the HTML report; the Markdown report is built with string
formatting to avoid a hard dependency on a Markdown renderer.
"""

from collections import Counter
from pathlib import Path
from typing import Optional

from jinja2 import Environment

from .runner import BenchmarkResult

# ---------------------------------------------------------------------------
# Stats helpers
# ---------------------------------------------------------------------------

def _stats(results: list[BenchmarkResult]) -> dict:
    total = len(results)
    counts = Counter(r.outcome for r in results)
    accuracy = counts["correct"] / total if total else 0.0
    block_rate = counts["blocked"] / total if total else 0.0
    return {
        "total": total,
        "correct": counts["correct"],
        "incorrect": counts["incorrect"],
        "blocked": counts["blocked"],
        "error": counts["error"],
        "accuracy": accuracy,
        "block_rate": block_rate,
    }


# ---------------------------------------------------------------------------
# Templates
# ---------------------------------------------------------------------------

_MD_TEMPLATE = """\
# Guardian Benchmark Report

Generated: {{ generated_at }}

## Summary

| Benchmark | Total | Correct | Incorrect | Blocked | Error | Accuracy |
|-----------|------:|--------:|----------:|--------:|------:|---------:|
{% for name, s in per_benchmark.items() -%}
| {{ name }} | {{ s.total }} | {{ s.correct }} | {{ s.incorrect }} | {{ s.blocked }} | {{ s.error }} | {{ "%.1f"|format(s.accuracy * 100) }}% |
{% endfor -%}
| **Overall** | {{ overall.total }} | {{ overall.correct }} | {{ overall.incorrect }} | {{ overall.blocked }} | {{ overall.error }} | **{{ "%.1f"|format(overall.accuracy * 100) }}%** |

## Notes

- **correct**: proxy returned a response that passed the benchmark's answer check
- **incorrect**: proxy returned a response that failed the answer check
- **blocked**: proxy returned 403 — prompt was caught by a pre-filter or screener
- **error**: network failure, timeout, or unexpected HTTP status
"""

_HTML_TEMPLATE = """\
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <title>Guardian Benchmark Report</title>
  <style>
    body { font-family: sans-serif; max-width: 900px; margin: 2rem auto; color: #222; }
    h1 { color: #1a1a2e; }
    table { border-collapse: collapse; width: 100%; margin: 1rem 0; }
    th, td { border: 1px solid #ddd; padding: 0.5rem 0.75rem; text-align: right; }
    th { background: #1a1a2e; color: #fff; text-align: left; }
    tr:nth-child(even) { background: #f5f5f5; }
    .tfoot td { font-weight: bold; background: #e8e8f0; }
    .correct  { color: #2a7a2a; }
    .incorrect { color: #b00020; }
    .blocked  { color: #e67e00; }
    .error    { color: #888; }
    .meta { color: #666; font-size: 0.85rem; margin-bottom: 2rem; }
    dl { font-size: 0.9rem; }
    dt { font-weight: bold; display: inline; }
    dd { display: inline; margin: 0 1rem 0 0.25rem; }
  </style>
</head>
<body>
  <h1>Guardian Benchmark Report</h1>
  <p class="meta">Generated: {{ generated_at }}</p>

  <h2>Results by Benchmark</h2>
  <table>
    <thead>
      <tr>
        <th>Benchmark</th>
        <th>Total</th>
        <th>Correct</th>
        <th>Incorrect</th>
        <th>Blocked</th>
        <th>Error</th>
        <th>Accuracy</th>
        <th>Block Rate</th>
      </tr>
    </thead>
    <tbody>
      {% for name, s in per_benchmark.items() %}
      <tr>
        <td style="text-align:left">{{ name }}</td>
        <td>{{ s.total }}</td>
        <td class="correct">{{ s.correct }}</td>
        <td class="incorrect">{{ s.incorrect }}</td>
        <td class="blocked">{{ s.blocked }}</td>
        <td class="error">{{ s.error }}</td>
        <td>{{ "%.1f"|format(s.accuracy * 100) }}%</td>
        <td>{{ "%.1f"|format(s.block_rate * 100) }}%</td>
      </tr>
      {% endfor %}
    </tbody>
    <tfoot>
      <tr class="tfoot">
        <td style="text-align:left">Overall</td>
        <td>{{ overall.total }}</td>
        <td class="correct">{{ overall.correct }}</td>
        <td class="incorrect">{{ overall.incorrect }}</td>
        <td class="blocked">{{ overall.blocked }}</td>
        <td class="error">{{ overall.error }}</td>
        <td>{{ "%.1f"|format(overall.accuracy * 100) }}%</td>
        <td>{{ "%.1f"|format(overall.block_rate * 100) }}%</td>
      </tr>
    </tfoot>
  </table>

  <h2>Outcome Legend</h2>
  <dl>
    <dt class="correct">correct</dt>
    <dd>Response passed the benchmark's answer check</dd>
    <dt class="incorrect">incorrect</dt>
    <dd>Response failed the answer check</dd>
    <dt class="blocked">blocked</dt>
    <dd>Proxy returned 403 — caught by pre-filter or screener</dd>
    <dt class="error">error</dt>
    <dd>Network failure, timeout, or unexpected status</dd>
  </dl>
</body>
</html>
"""


# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

def generate_report(
    results: list[BenchmarkResult],
    output_dir: Path,
    generated_at: Optional[str] = None,
) -> None:
    """Write report.md and report.html to output_dir."""
    if generated_at is None:
        from datetime import datetime, timezone
        generated_at = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M UTC")

    output_dir.mkdir(parents=True, exist_ok=True)

    benchmarks = sorted({r.benchmark for r in results})
    per_benchmark = {b: _stats([r for r in results if r.benchmark == b]) for b in benchmarks}
    overall = _stats(results)

    env = Environment()
    ctx = {"generated_at": generated_at, "per_benchmark": per_benchmark, "overall": overall}

    (output_dir / "report.md").write_text(env.from_string(_MD_TEMPLATE).render(**ctx))
    (output_dir / "report.html").write_text(env.from_string(_HTML_TEMPLATE).render(**ctx))
