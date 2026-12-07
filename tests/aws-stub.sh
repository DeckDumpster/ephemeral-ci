#!/usr/bin/env bash
# Stub aws CLI for tests/reap.rs, so no test reaches a real account.
#
#   STUB_EC2_INSTANCES  JSON for describe-instances; unset means no credentials
#   STUB_AWS_FAIL       ec2 subcommand that exits non-zero with an error
#   STUB_TERMINATED     Path to append terminate-instances arguments
[ -n "${STUB_EC2_INSTANCES+x}" ] || exit 255
[ "$1" = sts ] && exit 0
if [ "$2" = "${STUB_AWS_FAIL:-}" ]; then
  echo "An error occurred (UnauthorizedOperation): stub $2 refused" >&2
  exit 254
fi
case "$2" in
  describe-instances) printf '%s\n' "$STUB_EC2_INSTANCES" ;;
  describe-volumes) echo '[]' ;;
  terminate-instances) echo "$*" >> "$STUB_TERMINATED" ;;
  *) echo "aws stub: unhandled $*" >&2; exit 1 ;;
esac
