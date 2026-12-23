#!/usr/bin/env bash
# Tests of issue_watch.py: pytest with 100% coverage, ruff and mypy --strict, in a private environment (made on the first
# run, ~/.cache/ai-tooling-venv; needs the network then). About 15 s. Usage: hooks/test-issue-watch.sh
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
V="${AI_TOOLING_VENV:-$HOME/.cache/ai-tooling-venv}"
[ -d "$HERE/tests" ] || { echo "run it from the ai-tooling checkout (hooks/test-issue-watch.sh)" >&2; exit 2; }
[ -x "$V/bin/mypy" ] || { python3 -m venv "$V" && "$V/bin/pip" -q install pytest pytest-cov ruff mypy; } || exit 2
export PYTHONDONTWRITEBYTECODE=1 COVERAGE_FILE=/tmp/issue-watch-$$.cov
cd "$HERE"; rc=0   # ruff.toml here holds the style
"$V/bin/ruff" check --no-cache -q issue_watch.py tests || rc=1
"$V/bin/ruff" format --no-cache --check -q issue_watch.py tests || rc=1
"$V/bin/mypy" --strict --cache-dir=/dev/null issue_watch.py tests | tail -5; [ "${PIPESTATUS[0]}" = 0 ] || rc=1
"$V/bin/python" -m pytest -q -p no:cacheprovider --cov=issue_watch --cov-report=term-missing --cov-fail-under=100 tests | tail -15
[ "${PIPESTATUS[0]}" = 0 ] || rc=1
rm -f "$COVERAGE_FILE"; [ $rc = 0 ] && echo "issue-watch: all passed" || echo "issue-watch: FAILED"; exit $rc
