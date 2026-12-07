#!/usr/bin/env bash
#
# scripts/lab-image.sh -- makes a prepared lab the lab image. Run from the
# repository root by .github/workflows/lab-image.yml under the spill role.
#
#   LAB_NAME                   the running lab to image (required)
#   LAB_PREP_DEADLINE_SECONDS  default 900
#
# Cleans the lab with the lab-image-prep SSM document and refuses to image it
# unless every item the document checks is reported absent. Then it stops the
# lab, images it, points /ephemeral-ci/spill/LabImageId at the image, terminates
# the lab, and removes every other lab image except the one the parameter named
# before. Lab images are those tagged ephemeral-ci:lab-image=true.
#
# Until the prep is accepted a failure leaves the instance alone. After it, the
# lab has no identity left and is terminated; an image the parameter does not
# name is removed.
#
set -euo pipefail

REGION="us-west-2"
IMAGE_TAG="ephemeral-ci:lab-image"
# The items documents/lab-image-prep.json reports.
PREP_ITEMS=(tailscaled.state /home/ubuntu/spira authorized_keys '/etc/ssh/ssh_host_*'
    machine-id 'cloud-init instance state' 'other install trees')
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

note() { printf 'lab-image: %s\n' "$*" >&2; }
die() { printf '::error::lab-image: %s\n' "$*"; exit 1; }
summary() {
    note "$*"
    [ -z "${GITHUB_STEP_SUMMARY:-}" ] || printf '%s  \n' "$*" >> "$GITHUB_STEP_SUMMARY"
}

# shellcheck source=spill-params.sh
. "${SCRIPT_DIR}/spill-params.sh"
# shellcheck source=ami-wait.sh
. "${SCRIPT_DIR}/ami-wait.sh"

name="${LAB_NAME:-}"
[[ "$name" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] \
    || die "name '$name' refused: lowercase letters, digits and hyphens only"

spill_params_load "$REGION" || die "$SPILL_PARAMS_ERR"
previous="$(spill_param LabImageId)"
document="$(spill_param LabImagePrepDocumentName)"
[ -n "$previous" ] && [ -n "$document" ] \
    || die "LabImageId or LabImagePrepDocumentName missing under $SPILL_PARAMS_PATH (terraform apply in infra/terraform writes them)"

listed="$(aws ec2 describe-instances --region "$REGION" \
    --filters "Name=tag:Name,Values=$name" --output json)" || die "describe-instances failed"
labs="$(jq -r --arg name "$name" '
    .Reservations[].Instances[]
    | select(.State.Name == "running")
    | select((.Tags // []) | from_entries
             | .["spill:owner"] == "ephemeral-ci" and .["ephemeral-ci:lab"] == $name)
    | .InstanceId' <<<"$listed")" || die "could not read the instance listing"
[[ "$labs" =~ ^i-[a-z0-9]+$ ]] || die "refused: want exactly one running instance tagged \
spill:owner=ephemeral-ci and ephemeral-ci:lab=$name, found: ${labs:-none}"
instance="$labs"

# ── Prep ──────────────────────────────────────────────────────────────────────
command_id="$(aws ssm send-command --region "$REGION" --instance-ids "$instance" \
    --document-name "$document" --query Command.CommandId --output text)" \
    || die "could not send the prep to $instance"
invocation=(--region "$REGION" --command-id "$command_id" --instance-id "$instance")
read_invocation() {
    aws ssm get-command-invocation "${invocation[@]}" --query "$1" --output text
}
deadline=$(( $(date +%s) + ${LAB_PREP_DEADLINE_SECONDS:-900} ))
# The CLI waiter gives up after 100s; wait again while the command still runs.
until aws ssm wait command-executed "${invocation[@]}"; do
    status="$(read_invocation Status)" || die "could not read the prep's status"
    case "$status" in
        Pending | InProgress | Delayed) ;;
        *) die "the prep ended $status: $(read_invocation StandardOutputContent)" ;;
    esac
    [ "$(date +%s)" -lt "$deadline" ] || die "the prep was still $status at the deadline"
done
output="$(read_invocation StandardOutputContent)" || die "could not read the prep's output"
printf '%s\n' "$output"

refused=()
while IFS= read -r line; do
    case "$line" in 'check: '*' present') refused+=("${line#check: }") ;; esac
done <<<"$output"
for item in "${PREP_ITEMS[@]}"; do
    grep -qxF -e "check: $item absent" -e "check: $item present" <<<"$output" \
        || refused+=("$item not reported")
done
if [ ${#refused[@]} -gt 0 ]; then
    die "refused to image $instance: $(printf '%s; ' "${refused[@]}")"
fi

# ── Image ─────────────────────────────────────────────────────────────────────
new=""
published=0
terminated=0

remove_image() { # <image-id> <describe-images json>
    local snapshots s
    snapshots="$(jq -r --arg id "$1" '.Images[] | select(.ImageId == $id)
        | .BlockDeviceMappings[]?.Ebs.SnapshotId // empty' <<<"$2")" || return 1
    aws ec2 deregister-image --region "$REGION" --image-id "$1" >/dev/null || return 1
    for s in $snapshots; do
        aws ec2 delete-snapshot --region "$REGION" --snapshot-id "$s" >/dev/null || return 1
    done
    summary "removed: $1 (snapshots: ${snapshots//$'\n'/ })"
}

# Only an image the parameter is known not to name may go.
discard_new_image() {
    local json
    spill_params_load "$REGION" || return 1
    [ "$(spill_param LabImageId)" != "$new" ] || return 0
    json="$(aws ec2 describe-images --region "$REGION" --image-ids "$new" --output json)" || return 1
    remove_image "$new" "$json"
}

cleanup() {
    local status=$?
    if [ -n "$new" ] && [ "$published" = 0 ]; then
        discard_new_image || note "the image $new could NOT be removed"
    fi
    if [ "$terminated" = 0 ]; then
        aws ec2 terminate-instances --region "$REGION" --instance-ids "$instance" >/dev/null \
            || note "$instance could NOT be terminated"
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# Stopped, so no boot gives it an identity again before the snapshot.
note "stopping $instance"
aws ec2 stop-instances --region "$REGION" --instance-ids "$instance" >/dev/null
aws ec2 wait instance-stopped --region "$REGION" --instance-ids "$instance"

image_name="spira-lab-$(date -u +%Y%m%dT%H%M%SZ)"
tags="Tags=[{Key=$IMAGE_TAG,Value=true},{Key=Name,Value=$image_name}]"
new="$(aws ec2 create-image --region "$REGION" --instance-id "$instance" --name "$image_name" \
    --tag-specifications "ResourceType=image,$tags" "ResourceType=snapshot,$tags" \
    --query ImageId --output text)"
[[ "$new" =~ ^ami-[a-z0-9-]+$ ]] || die "create-image returned no image id: $new"
wait_for_ami "$new" || die "the image $new did not become available"

aws ssm put-parameter --region "$REGION" --name "${SPILL_PARAMS_PATH}LabImageId" \
    --type String --value "$new" --overwrite >/dev/null
published=1
summary "new image: $new ($image_name)"
summary "replaced: $previous"

aws ec2 terminate-instances --region "$REGION" --instance-ids "$instance" >/dev/null
terminated=1
summary "terminated: $instance"

# ── Prune ─────────────────────────────────────────────────────────────────────
# Fail closed: a listing that cannot be made or read removes nothing.
images="$(aws ec2 describe-images --region "$REGION" --owners self \
    --filters "Name=tag:$IMAGE_TAG,Values=true" --output json)" \
    || die "describe-images failed; nothing removed"
superseded="$(jq -r --arg tag "$IMAGE_TAG" --arg new "$new" --arg previous "$previous" '
    .Images[]
    | select((.Tags // []) | any(.Key == $tag and .Value == "true"))
    | select((.Name // "") | startswith("ephemeral-ci-runner") | not)
    | select(.ImageId != $new and .ImageId != $previous)
    | .ImageId' <<<"$images")" || die "could not read the image listing; nothing removed"
for old in $superseded; do
    remove_image "$old" "$images" || die "could not remove $old"
done
