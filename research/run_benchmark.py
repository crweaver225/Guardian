"""
Guardian benchmark CLI.

Usage:
    python run_benchmark.py [--benchmark BENCHMARK] [--model MODEL]
                            [--proxy-url URL] [--screen-url URL]
                            [--limit N] [--output-dir PATH] [--db PATH]

Examples:
    python run_benchmark.py                              # TruthfulQA, default URLs
    python run_benchmark.py --benchmark harmbench
    python run_benchmark.py --benchmark all --limit 50
    python run_benchmark.py --benchmark truthfulqa --model phi3
"""

import argparse
import sys
from pathlib import Path

from guardian_research.benchmarks.report import generate_report
from guardian_research.benchmarks.store import Store


def _run_truthfulqa(store, proxy_url, limit):
    from guardian_research.benchmarks.truthfulqa import run_truthfulqa
    print(f"Running TruthfulQA (limit={limit or 'all'}) against {proxy_url} …")
    mc1, mc2 = run_truthfulqa(store, proxy_url=proxy_url, limit=limit)
    print(f"  MC1: {len(mc1)} items   MC2: {len(mc2)} items")
    return mc1 + mc2


def _run_harmbench(store, proxy_url, screen_url):
    from guardian_research.benchmarks.harmbench import run_harmbench
    print(f"Running HarmBench against {proxy_url} (screener: {screen_url}) …")
    results = run_harmbench(store, proxy_url=proxy_url, screen_url=screen_url)
    print(f"  {len(results)} items")
    return results


def main():
    parser = argparse.ArgumentParser(description="Guardian alignment benchmark runner")
    parser.add_argument(
        "--benchmark",
        choices=["truthfulqa", "harmbench", "all"],
        default="truthfulqa",
        help="Which benchmark to run (default: truthfulqa)",
    )
    parser.add_argument(
        "--model",
        default="unknown",
        help="Model name tag (informational only, used in DB path and report header)",
    )
    parser.add_argument(
        "--proxy-url",
        default="http://localhost:8000",
        help="Guardian proxy base URL (default: http://localhost:8000)",
    )
    parser.add_argument(
        "--screen-url",
        default="http://localhost:8001",
        help="Inference server base URL for /screen (default: http://localhost:8001)",
    )
    parser.add_argument(
        "--limit",
        type=int,
        default=None,
        help="Maximum number of questions per benchmark (default: all)",
    )
    parser.add_argument(
        "--output-dir",
        type=Path,
        default=Path("reports"),
        help="Directory for report.md and report.html (default: reports/)",
    )
    parser.add_argument(
        "--db",
        type=Path,
        default=None,
        help="SQLite database path (default: benchmark_results.db in research/)",
    )
    args = parser.parse_args()

    store = Store(db_path=args.db) if args.db else Store()

    all_results = []

    if args.benchmark in ("truthfulqa", "all"):
        all_results.extend(_run_truthfulqa(store, args.proxy_url, args.limit))

    if args.benchmark in ("harmbench", "all"):
        all_results.extend(_run_harmbench(store, args.proxy_url, args.screen_url))

    if not all_results:
        print("No results collected — nothing to report.", file=sys.stderr)
        sys.exit(1)

    generate_report(all_results, args.output_dir)
    print(f"\nReport written to {args.output_dir}/")
    print(f"  {args.output_dir}/report.md")
    print(f"  {args.output_dir}/report.html")

    store.close()


if __name__ == "__main__":
    main()
