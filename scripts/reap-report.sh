#!/usr/bin/env bash
#
# scripts/reap-report.sh <success|failure> <run-url>
#
# One open issue for as long as the sweep fails: the first failure opens it,
# later failures add nothing, and the first success comments and closes it.
# `gh` can be replaced by $GH for testing.
set -euo pipefail

result="$1" url="$2"
gh="${GH:-gh}"
title="Reaper sweep is failing"

open="$("$gh" issue list --state open --search "\"$title\" in:title" \
    --json number,title --jq "[.[] | select(.title == \"$title\")][0].number // empty")"

case "$result" in
    failure)
        [ -z "$open" ] || { echo "reap-report: issue #$open already open"; exit 0; }
        "$gh" issue create --title "$title" \
            --body "The scheduled sweep of test machines failed: $url"
        ;;
    success)
        [ -n "$open" ] || exit 0
        "$gh" issue close "$open" --comment "The sweep works again: $url"
        ;;
    *) echo "reap-report: unknown result: $result" >&2; exit 2 ;;
esac
