#!/usr/bin/env bash
# Stub aws CLI for tests/reap.rs, tests/lab.rs and tests/lab_image.rs, so no test reaches a real account.
#
#   STUB_EC2_INSTANCES  JSON for describe-instances; unset means sts rejects the caller
#   STUB_AWS_FAIL       ec2 subcommand that exits non-zero with an error
#   STUB_TERMINATED     Path to append terminate-instances arguments
#   STUB_AWS_ARGV       Path to append each call's arguments, one call per line
#
# The lab launch (tests/lab.rs):
#   STUB_RUN_ARGV       Path to write run-instances arguments to, one per line
#   STUB_USERDATA       Path to copy the run-instances user-data file to
#   STUB_FULL_SUBNET    subnet whose run-instances answers InsufficientInstanceCapacity
#   STUB_JOIN_STATUS    join command status (default Success)
#   STUB_WAITER_EXPIRES path; the first `ssm wait` runs out of attempts, later ones succeed
#   STUB_WAITER_BLOCKS  `ssm send-command` or `ssm wait` that never returns
#   STUB_LAB_IMAGE      the LabImageId parameter (default ami-lab); empty means absent
#   STUB_AGENT_LATE     path; the first `ssm send-command` finds no SSM agent, later ones do
#   STUB_AGENT_ABSENT   non-empty: no `ssm send-command` ever finds the SSM agent
#   STUB_JOIN_FQDN      the tailnet name the instance reports
#   STUB_JOIN_RELEASE   the VERSION_ID the instance reports (default 26.04); empty means no line
#
# The lab image (tests/lab_image.rs):
#   STUB_PREP_OUTPUT    what the prep command printed
#   STUB_IMAGES         path to the describe-images JSON
#   STUB_IMAGE_STATE    state of the image just created (default available)
#   STUB_IMAGE_LIST_FAILS  non-empty: listing the images fails
#   STUB_SNAPSHOTS      path to the describe-snapshots JSON
#   STUB_PUT_PARAMETER  path to write the put-parameter value to; LabImageId then reads it
[ -n "${STUB_AWS_ARGV:-}" ] && echo "$*" >> "$STUB_AWS_ARGV"
if [ -z "${STUB_EC2_INSTANCES+x}" ]; then
  echo "An error occurred (InvalidClientTokenId): stub sts refused" >&2
  exit 254
fi
[ "$1" = sts ] && exit 0
if [ "$2" = "${STUB_AWS_FAIL:-}" ]; then
  echo "An error occurred (UnauthorizedOperation): stub $2 refused" >&2
  exit 254
fi
case "$1 $2" in
  "ssm get-parameters-by-path")
    for kv in SubnetIds=subnet-a,subnet-b SecurityGroupId=sg-1 \
              LaunchTemplateName=ephemeral-ci-spill LabJoinDocumentName=ephemeral-ci-lab-join \
              LabImagePrepDocumentName=ephemeral-ci-lab-image-prep; do
      printf '/ephemeral-ci/spill/%s\t%s\n' "${kv%%=*}" "${kv#*=}"
    done
    image="${STUB_LAB_IMAGE-ami-lab}"
    [ -s "${STUB_PUT_PARAMETER:-}" ] && image="$(cat "$STUB_PUT_PARAMETER")"
    [ -n "$image" ] && printf '/ephemeral-ci/spill/LabImageId\t%s\n' "$image"
    exit 0 ;;
  "ssm get-parameter")
    case "$*" in
      */ubuntu/server/24.04/*) echo ami-canonical-24.04 ;;
      */ubuntu/server/26.04/*) echo ami-canonical-26.04 ;;
      *) echo ami-canonical ;;
    esac
    exit 0 ;;
  "ec2 run-instances")
    if [[ " $* " == *" --subnet-id ${STUB_FULL_SUBNET:-none} "* ]]; then
      echo "An error occurred (InsufficientInstanceCapacity): stub" >&2
      exit 254
    fi
    printf '%s\n' "$@" > "$STUB_RUN_ARGV"
    while [ $# -gt 0 ]; do
      [ "$1" = --user-data ] && cp "${2#file://}" "$STUB_USERDATA"
      shift
    done
    printf 'i-lab\t2026-12-07T10:00:00+00:00\n'
    exit 0 ;;
  "ec2 wait" | "ssm wait")
    [ "${STUB_WAITER_BLOCKS:-}" = "$1 $2" ] && exec sleep 60
    [ "$1" = ec2 ] && exit 0
    if [ -n "${STUB_WAITER_EXPIRES:-}" ] && [ ! -e "$STUB_WAITER_EXPIRES" ]; then
      : > "$STUB_WAITER_EXPIRES"
      echo "Waiter CommandExecuted failed: Max attempts exceeded" >&2
      exit 255
    fi
    [ "${STUB_JOIN_STATUS:-Success}" = Success ] && exit 0
    echo "Waiter CommandExecuted failed: stub terminal failure" >&2
    exit 255 ;;
  "ssm send-command")
    [ "${STUB_WAITER_BLOCKS:-}" = "$1 $2" ] && exec sleep 60
    late="${STUB_AGENT_LATE:-}"
    if [ -n "${STUB_AGENT_ABSENT:-}" ] || { [ -n "$late" ] && [ ! -e "$late" ]; }; then
      [ -n "$late" ] && : > "$late"
      echo "An error occurred (InvalidInstanceId) when calling the SendCommand operation: stub" >&2
      exit 254
    fi
    echo cmd-1; exit 0 ;;
  "ssm get-command-invocation")
    case "$*" in
      *StandardOutputContent*)
        if [ -n "${STUB_PREP_OUTPUT+x}" ]; then printf '%s\n' "$STUB_PREP_OUTPUT"
        else
          release="${STUB_JOIN_RELEASE-26.04}"
          [ -n "$release" ] && printf 'ubuntu-release: %s\n' "$release"
          printf 'tailnet-fqdn: %s\n' "${STUB_JOIN_FQDN:-}"
        fi ;;
      *) [ -n "${STUB_WAITER_EXPIRES:-}" ] && { echo InProgress; exit 0; }
         echo "${STUB_JOIN_STATUS:-Success}" ;;
    esac
    exit 0 ;;
  "ssm put-parameter")
    while [ $# -gt 0 ]; do
      [ "$1" = --value ] && printf '%s' "$2" > "$STUB_PUT_PARAMETER"
      shift
    done
    exit 0 ;;
  "ec2 stop-instances" | "ec2 deregister-image" | "ec2 delete-snapshot") exit 0 ;;
  "ec2 create-image") echo ami-new; exit 0 ;;
  "ec2 describe-snapshots") cat "$STUB_SNAPSHOTS"; exit 0 ;;
  "ec2 describe-images")
    case "$*" in
      *"Images[0].State"*) echo "${STUB_IMAGE_STATE:-available}" ;;
      *) if [ -n "${STUB_IMAGE_LIST_FAILS:-}" ]; then
           echo "An error occurred (RequestLimitExceeded): stub" >&2; exit 254
         fi
         cat "$STUB_IMAGES" ;;
    esac
    exit 0 ;;
esac
case "$2" in
  describe-instances) printf '%s\n' "$STUB_EC2_INSTANCES" ;;
  describe-volumes) echo '[]' ;;
  terminate-instances) echo "$*" >> "$STUB_TERMINATED" ;;
  *) echo "aws stub: unhandled $*" >&2; exit 1 ;;
esac
