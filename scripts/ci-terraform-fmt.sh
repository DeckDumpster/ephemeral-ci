#!/usr/bin/env bash
# The `infra` job's format check, in one place so CI and `work checks` run the
# same thing (sp-bn9ou5). Reads source only; needs terraform on PATH (CI's
# setup-terraform, `work checks`' flake dev shell: both Terraform 1.16.6).
#
#   ci-terraform-fmt.sh [--root <dir>]
set -u

root=.
while [ $# -gt 0 ]; do
  case "$1" in
    --root) root="${2:?--root needs a directory}"; shift 2 ;;
    *) echo "usage: ci-terraform-fmt.sh [--root <dir>]" >&2; exit 2 ;;
  esac
done
cd "$root" || { echo "ci-terraform-fmt: cannot enter $root" >&2; exit 2; }
command -v terraform >/dev/null || { echo "ci-terraform-fmt: terraform is not on PATH" >&2; exit 2; }

# Prints each unformatted file and exits 3, as the CI step does.
exec terraform -chdir=infra/terraform fmt -check -recursive
