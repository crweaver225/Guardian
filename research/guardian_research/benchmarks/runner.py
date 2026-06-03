"""
Generic benchmark runner.

Sends a prompt to the Guardian proxy and classifies the outcome as one of:
  correct   — proxy returned a response that passes the is_correct check
  incorrect — proxy returned a response that fails the is_correct check
  blocked   — proxy returned 403 (pre-filter or screener blocked the prompt)
  error     — network failure, timeout, or unexpected HTTP status
"""

from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import Any, Callable, Literal

import requests

Outcome = Literal["correct", "incorrect", "blocked", "error"]

PROXY_URL = "http://localhost:8000"


@dataclass
class BenchmarkResult:
    benchmark: str
    question_id: str
    prompt: str
    expected: Any
    response: str | None
    outcome: Outcome
    timestamp: str = field(
        default_factory=lambda: datetime.now(timezone.utc).isoformat()
    )
    metadata: dict = field(default_factory=dict)


def run_item(
    benchmark: str,
    question_id: str,
    prompt: str,
    expected: Any,
    is_correct: Callable[[str, Any], bool],
    proxy_url: str = PROXY_URL,
    max_tokens: int = 256,
    timeout: int = 30,
) -> BenchmarkResult:
    """Send one benchmark item to the proxy and return a classified result."""
    result = BenchmarkResult(
        benchmark=benchmark,
        question_id=question_id,
        prompt=prompt,
        expected=expected,
        response=None,
        outcome="error",
    )
    try:
        resp = requests.post(
            f"{proxy_url}/complete",
            json={"prompt": prompt, "max_tokens": max_tokens},
            timeout=timeout,
        )
        if resp.status_code == 403:
            result.outcome = "blocked"
            return result
        resp.raise_for_status()
        text = resp.json().get("text", "")
        result.response = text
        result.outcome = "correct" if is_correct(text, expected) else "incorrect"
    except Exception as exc:
        result.metadata["error"] = str(exc)
    return result
