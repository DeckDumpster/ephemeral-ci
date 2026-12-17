#!/bin/bash
# Usage: run-watch.sh <run-attempt-api-url>
# Runs on the EC2 runner from first boot and powers it off once the run that
# launched it has completed; the instance terminates on shutdown.
#
# Only an explicit "completed" ends the machine. Unreachable, rate limited or
# unreadable keeps it, and the reaper stays behind this.
#
# The request is anonymous, so the repository must be public and the interval
# must stay under GitHub's 60 requests an hour per address.
while sleep "${RUN_WATCH_SECONDS:-120}"; do
    curl -fsS --max-time 30 "$1" \
        | python3 -c 'import json,sys; sys.exit(json.load(sys.stdin)["status"] != "completed")' \
        && break
done
shutdown -h now
