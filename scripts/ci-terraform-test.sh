#!/usr/bin/env bash
# The `infra` job's `terraform validate` and `terraform test`, in one place so CI
# and `work checks` run the same thing (sp-avn0xd). Needs terraform on PATH and no
# cloud credential: every test file mocks its provider. Providers come from
# wherever terraform is configured to find them: the registry in CI, the flake's
# mirror (TF_CLI_CONFIG_FILE) in the dev shell.
#
#   ci-terraform-test.sh [--root <dir>]
set -u

root=.
while [ $# -gt 0 ]; do
  case "$1" in
    --root) root="${2:?--root needs a directory}"; shift 2 ;;
    *) echo "usage: ci-terraform-test.sh [--root <dir>]" >&2; exit 2 ;;
  esac
done
cd "$root" || { echo "ci-terraform-test: cannot enter $root" >&2; exit 2; }
command -v terraform >/dev/null || { echo "ci-terraform-test: terraform is not on PATH" >&2; exit 2; }

# Without this terraform asks HashiCorp for new versions and caches the answer in HOME.
export CHECKPOINT_DISABLE=1
# A shared plugin cache is a write outside the worktree.
unset TF_PLUGIN_CACHE_DIR

for dir in infra/terraform infra/terraform/bootstrap-identity infra/terraform/github; do
  for step in init validate test; do
    args=(-no-color)
    # readonly: a lock file that no longer satisfies the config fails, not rewritten.
    [ "$step" = init ] && args+=(-backend=false -input=false -lockfile=readonly)
    terraform -chdir="$dir" "$step" "${args[@]}" || {
      echo "ci-terraform-test: terraform $step failed in $dir" >&2
      exit 1
    }
  done
done
