# ephemeral-ci

Per-run CI runners for every repository in this organization. A job asks for a
runner, gets a machine that has never run anything else, and the machine is
destroyed when the job ends.

## Where test machines run today

On Amazon EC2 (us-west-2). deckdumpster, pokedumpster, dumpstar and spira all set
`spill: ec2-only`. No repository starts a machine on Proxmox. The Proxmox path in
`provision` and `teardown` still works, but the sweep does not call it unless the
repository variable `REAP_PROXMOX` is `true`. Set that variable before any
repository goes back to Proxmox; the sweep's GitHub runner must be able to reach
the API.

## How a machine ends

1. The caller's `teardown` job.
2. **The machine itself.** From first boot it asks GitHub every two minutes about
   the run attempt that launched it (`scripts/guest/run-watch.sh`) and powers off,
   which terminates it, once that attempt is `completed`: cancelled, failed while
   provisioning, or finished without a teardown. The request is anonymous, so
   this needs a public repository; with a private one only 1 and 3 apply.
3. The sweep (`reap.yml`, `scripts/reap.sh`), by finished run and by age, for
   what 1 and 2 miss. GitHub runs its schedule far less often than asked.

A failed sweep opens the issue "Reaper sweep is failing" in this repository; the
next sweep that works closes it. The `Run-end check` workflow launches a machine
and leaves it without a teardown, to show 2 on a real run.

Two composite actions and the scripts behind them. Adopting it is about fifty
lines of workflow in your repository; nothing is vendored and nothing is copied.

## What a consuming repository looks like

```yaml
name: CI
on:
  pull_request:
    branches: [main]      # or [master] -- match your base branch
  workflow_dispatch:

permissions:
  contents: read

jobs:
  provision:
    runs-on: ubuntu-latest
    outputs:
      vmid:     ${{ steps.vm.outputs.vmid }}
      label:    ${{ steps.vm.outputs.label }}
      vm-token: ${{ steps.vm.outputs.vm-token }}
    steps:
      - uses: DeckDumpster/ephemeral-ci/provision@v2
        id: vm
        with:
          ts-oauth-client-id: ${{ secrets.TS_OAUTH_CLIENT_ID }}
          ts-oauth-secret:    ${{ secrets.TS_OAUTH_SECRET }}
          runner-reg-pat:     ${{ secrets.RUNNER_REG_PAT }}
          pve-token-id:       ${{ secrets.PVE_TOKEN_ID }}
          pve-token-secret:   ${{ secrets.PVE_TOKEN_SECRET }}
          pve-api-host:       ${{ vars.PVE_API_HOST }}
          pve-node:           ${{ vars.PVE_NODE }}
          template-vmid:      ${{ vars.TEMPLATE_VMID }}
          spill:              ec2-only
          spill-after-seconds: '0'
          spill-max-instances: '4'
          aws-role-to-assume: ${{ secrets.AWS_SPILL_ROLE_ARN }}

  test:
    needs: provision
    runs-on: [self-hosted, "${{ needs.provision.outputs.label }}"]
    steps:
      - uses: actions/checkout@v4
      - name: Confirm the job landed on the ephemeral VM
        run: test "$RUNNER_NAME" = "${{ needs.provision.outputs.label }}"
      - run: bash deploy/runner-deps.sh     # yours
      - run: bash deploy/ci.sh              # yours

  teardown:
    needs: [provision, test]
    if: always()
    runs-on: ubuntu-latest
    steps:
      - uses: DeckDumpster/ephemeral-ci/teardown@v2
        with:
          vmid:     ${{ needs.provision.outputs.vmid }}
          label:    ${{ needs.provision.outputs.label }}
          vm-token: ${{ needs.provision.outputs.vm-token }}
          consumer-result:    ${{ needs.test.result }}
          runner-reg-pat:     ${{ secrets.RUNNER_REG_PAT }}
          ts-oauth-client-id: ${{ secrets.TS_OAUTH_CLIENT_ID }}
          ts-oauth-secret:    ${{ secrets.TS_OAUTH_SECRET }}
          pve-token-id:       ${{ secrets.PVE_TOKEN_ID }}
          pve-token-secret:   ${{ secrets.PVE_TOKEN_SECRET }}
          pve-api-host:       ${{ vars.PVE_API_HOST }}
          pve-node:           ${{ vars.PVE_NODE }}
```

### EC2 spill

Set `spill: ec2` on the provision step to enable overflow onto EC2. When Proxmox
capacity is exhausted, `provision` launches a `c7i.2xlarge` in us-west-2 and
registers it as the run's runner; teardown terminates it. `spill-after-seconds`
sets how long to wait for Proxmox before spilling — leave it at `0` to exhaust
the full `capacity-timeout-seconds` first. `spill-max-instances` caps concurrent
EC2 runners from this run (default 4); the reaper terminates any instance older
than 8 hours.

A hand-launched lab instance is tagged `spill:owner=ephemeral-ci` and
`ephemeral-ci:lab=<name>`. The reaper terminates it once it is 8 hours old, or on
its next pass if it is stopped.
Without the lab tag it is an orphan and goes after 15 minutes.

The `Lab machine` workflow (`lab.yml`, dispatched with `ssh-public-key`) launches
such a lab from the image `/ephemeral-ci/spill/LabImageId` names and joins it to
the tailnet; its log and job summary print `lab-host: ubuntu@<FQDN>`. The value is
an image id, or `canonical` for Canonical's current image of the release asked;
anything else refuses the run. The run asks for an Ubuntu release (`ubuntu-release`,
26.04 by default, the release the Spira host runs; or 24.04) and prints the one the
host reports as `ubuntu-release: <VERSION_ID>`. A host on another release fails the
run and is terminated: dispatch with `ubuntu-release` set to the image's release, or
with `from-canonical` true (Canonical's image for the release, whatever `LabImageId`
holds) and then image that lab with `lab-image.yml`. It needs that parameter, the `ephemeral-ci-lab-join` document
and its grants from `infra/terraform` applied.

The `Lab image` workflow (`lab-image.yml`, dispatched with the lab's `name`)
makes a running lab that image. It cleans the lab with the
`ephemeral-ci-lab-image-prep` SSM document and refuses to image it while any
identity or install item remains. Then it stops and images the lab, writes the new
id to `LabImageId`, terminates the lab, and removes every image tagged
`ephemeral-ci:lab-image=true` except the new one and the one it replaced.
**The lab is spent:** once the prep is accepted it is terminated whether or not
the image succeeds.

**EC2 spill costs money.** On-demand `c7i.2xlarge` in us-west-2 is roughly
$0.40/hr; spot is about a third of that and is the default, falling back to
on-demand when spot is refused. A spot reclaim mid-job ends that job red with no
defect behind it (sp-vh7mju); re-run it. The default is one switch, the
org-level Actions variable `SPILL_MARKET` (`spot` | `on-demand`). A composite action
cannot read the `vars` context, so each caller workflow passes it in:

```yaml
- uses: DeckDumpster/ephemeral-ci/provision@v1
  with:
    spill-market: ${{ vars.SPILL_MARKET }}   # empty when unset, which means spot
```

Set the variable:

```
gh variable set SPILL_MARKET --org DeckDumpster --body spot --visibility all
```

Flip it to `on-demand` the same way; every caller's next job follows. An account-wide $100/month budget is in
place, with email alerts at 80% of actual spend and when the month's forecasted
total exceeds the limit. `SPILL_MAX_INSTANCES` (the `spill-max-instances` input)
is the main lever for bounding cost per run.

`spill: ec2-only` skips Proxmox entirely, and is what every repository sets
today.

The spill role's OIDC trust currently covers ephemeral-ci, pokedumpster,
household, spira, and deckdumpster. Per-repository setup is required before spill
works; see "One-time setup" below.

#### Round AMI build (consumer variables)

A repository that builds its round-VM AMI with the spill role (spira's
`round-ami-build.yml`) sets these repository variables from the
`EphemeralCiSpill` stack outputs (`aws cloudformation describe-stacks`; region
`us-west-2`; the stack goes when `scripts/tf-retire-stack.sh` retires it, after
which the same values are the Terraform outputs in `infra/terraform/outputs.tf`):

| Variable | Source |
| --- | --- |
| `ROUND_AMI_REGION` | `us-west-2` |
| `ROUND_AMI_ROLE_ARN` | output `AmiBuildRoleArn` |
| `ROUND_AMI_SUBNET` | one entry of output `SubnetIds` |
| `ROUND_AMI_SECURITY_GROUP` | output `SecurityGroupId` |
| `ROUND_AMI_INSTANCE_PROFILE` | output `InstanceProfileName` |
| `ROUND_AMI_INSTANCE_TYPE` | `c7i.2xlarge` (the only type the role may launch) |
| `ROUND_AMI_BASE_PARAM` | output `RoundAmiBaseParam` |
| `ROUND_AMI_STAGING_BUCKET` | output `RoundAmiStagingBucket` (objects expire after one day) |

#### Spill ids are SSM parameters

`provision.sh`, `ami-build.sh`, `ec2-diag.sh`, `check-spill-permissions.sh` and
`test-reap.sh` read the spill infrastructure ids from SSM Parameter Store, in
one `aws ssm get-parameters-by-path --path /ephemeral-ci/spill/` (region
`us-west-2`), not from CloudFormation. `infra/terraform/ssm.tf` writes them
(`String`, same names as the former stack outputs); the spill and ami-build roles
may `ssm:GetParametersByPath` on that path only. `scripts/spill-params.sh` is
the shared reader.

| Parameter | Value |
| --- | --- |
| `/ephemeral-ci/spill/SubnetIds` | the three AZ subnets, comma-separated |
| `/ephemeral-ci/spill/SecurityGroupId` | the spill security group |
| `/ephemeral-ci/spill/LaunchTemplateId` | the spill launch template id |
| `/ephemeral-ci/spill/LaunchTemplateName` | `ephemeral-ci-spill` |
| `/ephemeral-ci/spill/InstanceProfileName` | the instance profile |
| `/ephemeral-ci/spill/DeliverDocumentName` | SSM document that delivers the runner token |
| `/ephemeral-ci/spill/DiagnoseDocumentName` | SSM document `ec2-diag.sh` runs |
| `/ephemeral-ci/spill/LabJoinDocumentName` | SSM document the lab launch waits on |
| `/ephemeral-ci/spill/LabImagePrepDocumentName` | SSM document `lab-image` cleans a lab with |
| `/ephemeral-ci/spill/LabImageId` | the lab's image id, or `canonical`; Terraform sets it once, `lab-image` rewrites it |

#### Round VMs hold the hypervisor (`ROUND_VM_TAG`)

Two full-suite runs must not share the Proxmox host. `provision` reads the
Proxmox tag `round-vm` (env `ROUND_VM_TAG`) on **running** VMs from the same
`/qemu` list the capacity gate uses; Spira's round-VM provisioning must set it.
While any VM carries it, `spill: ec2` goes straight to EC2 without a Proxmox
clone and logs `spilled: round VM <id> active`; with spill off, provision waits
(up to `capacity-timeout-seconds`). `spill: ec2-only` is unaffected.

#### Joining the tailnet (`spill-tailnet`)

By default a spill runner sits in a public subnet with internet egress and no
tailnet membership, so a job that builds against a cache served over the tailnet
(Spira's sccache-dav) would build cold. Set `spill-tailnet: 'true'` on the
provision step and the instance joins the tailnet for the length of its job:

- `provision` mints a **single-use, ephemeral, pre-approved `tag:round-vm`** auth
  key from the Tailscale OAuth client the action already takes (expires in 15
  minutes unused) and hands it to the instance as user-data. The node is named
  `spill-<vm-token>`.
- Runner registration waits up to 90 seconds for the join. On timeout it
  registers anyway: the `tailnet` output reads `unavailable`, a warning is
  annotated and the job runs cold instead of failing. `up` means it joined.
- The node leaves when the instance terminates (ephemeral); `teardown` also
  deletes it by name, and the reaper removes any `spill-*` `tag:round-vm` device
  with no live instance behind it (kept for 5 minutes after it joins to avoid
  racing `describe-instances`). The reaper only touches names starting `spill-`,
  because Spira's own round VMs carry `tag:round-vm` too.
- The default is `false`; callers that do not set it are unchanged. The Proxmox
  path ignores it.
- `tailscale` is installed at first boot if the AMI lacks it. Baking it into the
  AMI would shave the install from the join.

The Tailscale OAuth client (`TS_OAUTH_CLIENT_ID` / `TS_OAUTH_SECRET`) needs two
additions beyond `tag:ci` for this: scope `auth_keys` (write) with tag
`tag:round-vm`, and `devices:core` (write) for teardown and the reaper.
`tag:ci` must own `tag:round-vm` in `tagOwners`.

**ACL.** `tag:round-vm` may reach only the Spira host's sccache-dav port, and
accept SSH from that host. Nothing else on the tailnet. Replace `tag:spira-host`
and the port with the real ones:

```jsonc
{
  "tagOwners": {
    "tag:round-vm": ["tag:ci"]
  },
  "acls": [
    // a spill runner reaches the cache and nothing else
    {"action": "accept", "src": ["tag:round-vm"], "dst": ["tag:spira-host:<sccache-dav-port>"]},
    // the Spira host may SSH to it
    {"action": "accept", "src": ["tag:spira-host"], "dst": ["tag:round-vm:22"]}
  ]
}
```

Keep any broader rule that names `tag:round-vm` as a source out of the policy:
a spill runner executes code from the calling repository's pull requests, and
whatever the ACL lets it reach, that code reaches.

The `EC2 spill probe` workflow runs with `spill-tailnet: 'true'`. It asserts the
instance appears as `tag:round-vm`, reaches `vars.SPILL_PROBE_CACHE_ADDR`
(`host:port`) and is gone from the tailnet after teardown.

## The line between here and your repository

| Here | Your repository |
|---|---|
| Cloning and destroying the VM | What runs on it |
| Runner registration and deregistration | `deploy/runner-deps.sh` — the system packages your suite needs |
| Ending a machine whose run is over, and the sweep behind it | `deploy/ci.sh` — the gate itself |
| Tailnet and Proxmox credentials plumbing | The `test` job's name, which your ruleset requires |

Dependencies stay with the repository that needs them **on purpose**. Baked into
the template they go back to being invisible, and every change to them needs a
manual hypervisor pass; declared in your repo they are reviewed in a pull
request like anything else. The scripts are idempotent, so a template that
already has everything makes that step a few `command -v` calls.

## One-time setup for a new repository

1. **Add it to the runner group.** An org-level runner is eligible for jobs from
   every repository in the organization unless a restricted group says
   otherwise. `ephemeral-ci` is `visibility: selected`:

   ```sh
   gh api -X PUT /orgs/DeckDumpster/actions/runner-groups/3/repositories/<repo-id>
   ```

2. **`RUNNER_REG_PAT` must be visible to it.** An org secret is the right shape:
   set it once and every current and future repository inherits it. The other
   four secrets and three variables are already org-wide.

3. **Point the ruleset at the right check name.** The `test` job reports as
   `test`. If your required check is called something else, rename one of them.

4. **Enable EC2 spill for the repository (if using it).** The spill prerequisites
   are per-repository and invisible — missing any one produces a failure whose
   error message names none of them:

   - **Named in the spill role's OIDC trust policy.** The spill IAM role accepts
     tokens only from repositories whose sub prefix appears in its trust list.
     Currently trusted: ephemeral-ci, pokedumpster, household, spira, and
     deckdumpster. A repository not on that list receives a silent
     `AssumeRoleWithWebIdentity` denial — no indication of which principal or
     trust condition failed.

   - **`AWS_SPILL_ROLE_ARN` must be visible to it.** The org secret is
     scoped to selected repositories. A repository that can assume the role but
     cannot read the secret gets an empty `aws-role-to-assume` and a
     missing-role error from the credential step. The OIDC trust list and the
     secret's repository scope must name the same repositories.

   - **On the runner group's list.** Already required for basic operation
     (step 1 above). An EC2 runner registers into the same restricted group, so
     a repository missing from the group's list cannot use its EC2 runner —
     same symptom, same fix.

## Things that will waste your afternoon

**The runner group must allow public repositories.** GitHub silently refuses to
schedule a public repository's job onto a self-hosted runner whose group has
`allows_public_repositories=false`. No error, no annotation: the job sits queued
forever beside an idle, correctly-labelled, online runner, which looks exactly
like a label mismatch and is not one.

```sh
gh api -X PATCH /orgs/DeckDumpster/actions/runner-groups/3 \
  -f name=ephemeral-ci -F allows_public_repositories=true
```

**...and the repository must be IN that group.** Same symptom exactly — a job
queued forever beside an idle, online, correctly-labelled runner, with no error
and no annotation — and a different cause, which is what makes it expensive:
`ephemeral-ci` is `visibility: selected`, so a repository missing from its list
cannot use the runner even though the runner registered *into* that group and is
sitting there idle. Someone who reads the paragraph above, checks
`allows_public_repositories`, finds it already `true` and stops has eliminated
the wrong one of the two. Check both, in this order:

```sh
# the runner is in the group and the group allows public repos...
gh api /orgs/DeckDumpster/actions/runner-groups/3/runners --jq '.runners[].name'
# ...AND the repository is on the group's list
gh api /orgs/DeckDumpster/actions/runner-groups/3/repositories --jq '.repositories[].full_name'
```

The fix is step 1 of the one-time setup above, which is easy to skip precisely
because nothing fails until a run is already halfway through: `provision`
succeeds, the VM boots, the runner registers and comes online, and only the
`test` job never starts.

That is safe **only because these runners are per-run**. `provision` needs repo
secrets, a fork pull request does not receive them, so a fork can never cause a
runner to exist — its `test` job would queue against a label that is never
registered and time out. Do not put a long-lived runner in this group.

**`RUNNER_REG_PAT` is organization "Self-hosted runners: Read and write" and
nothing else.** Not repository `Administration: write`. That would also grant
repository deletion, collaborator management and branch-protection changes — far
more than a CI job should hold on a repo whose required status checks are the
thing stopping unreviewed work from landing. Registering at the org level needs
only the runner permission; the restricted group is what confines the runner.

**`gh run rerun <id> --failed` hangs when the runner died mid-job.** If the VM
died after `provision` succeeded, `--failed` does not re-run `provision` — it
was not the step that failed. Only `test` is re-queued, against
`runs-on: [self-hosted, <label>]` for a runner that `teardown` already
destroyed. The job sits queued indefinitely looking exactly like a runner that
has not been picked up yet. A full re-run is refused too: GitHub refuses to
rerun a workflow whose runner connection was lost.

The working recovery is a new run:

```sh
gh workflow run CI --ref <branch>
```

Or close and reopen the pull request.

**`if: always()` on teardown is load-bearing.** A cancelled or failed run
otherwise leaves the VM alive and the hourly reaper becomes the only thing that
cleans up — which is a backstop, not a plan.

**A long-lived runner has undeclared state, and the VM is where you find out.**
Every repository that moves here was passing on a box somebody had been fixing
by hand for months. Nothing recorded those fixes, so the first ephemeral run
surfaces them all at once, and they do not look like missing dependencies —
they look like your code broke. Budget for a round of this, and treat each one
as a line to add to an executable dependency list in the repo, not as a thing
to fix on the VM.

The nastiest are the dependencies that fail *silently*. A missing shared
library stops the process and names itself; a missing **font** renders happily
in a substitute, so a visual-regression suite fails as a pixel diff and reads
as a CSS regression. Resist the urge to re-record the baselines: that bakes the
substitute in and destroys the signal for whoever hits it next. Measure what
changed — if the page chrome around the changed pixels is byte-identical, it is
the environment, not the page. Two that catch people, because a browser resolves
both outside the page's own font stack:

- a metric-compatible **Arial** (`fonts-liberation`) — form controls are drawn
  through the Arial alias, not from the page's CSS, so without it every route
  with an `<input>`, `<select>` or `<button>` moves and every route without one
  does not;
- an **emoji** face (`fonts-noto-color-emoji`) — emoji in your own copy render
  as tofu boxes on a base cloud image.

Assert the property rather than the package (`fc-match`, `fc-list :charset=…`),
so a box that satisfies it another way is not forced onto your choice.

**`timeout-minutes` does not bound a queued job.** A job waiting for a runner —
because Proxmox is full and spill is off, or because the EC2 path is stalled —
is waiting, not running. GitHub's job timeout starts only when the job acquires a
runner. The ceiling on queue wait is `capacity-timeout-seconds`, not
`timeout-minutes`.

**A launch template's default version is not moved by CloudFormation.** Deploying
a new launch template version via CloudFormation leaves the template's default
version pointing at the previous one unless `DefaultVersionNumber` is explicitly
updated. Pass `Version=$Latest` in the RunInstances call to name the latest
version directly rather than relying on the template default.

**SSM documents cannot reference SecureString parameters.** An SSM `Command`
document that tries to resolve a `SecureString` from Parameter Store fails at
execution — the SSM engine does not resolve references at runtime. Token delivery
passes the registration token as a plain `String` directly via `--parameters` in
`send-command` instead.

**`ec2:ResourceTag` is the wrong condition key for SSM-authorized actions.** For
`ssm:SendCommand` and related SSM API calls, the tag-condition key is
`aws:ResourceTag`. The EC2-service-only key `ec2:ResourceTag` is not populated
for SSM actions — a policy that uses it in an SSM statement is permanently
unsatisfiable.

**Immutable OIDC subjects change the `sub` claim, so a name-based trust pattern
silently stops matching.** GitHub OIDC subject claims default to
`repo:ORG/REPO:ref:...`. Enabling immutable subjects switches the claim to a
numeric-ID form (`repo:ORG@OWNERID/REPO@REPOID:...`). A trust policy using a
name-based `StringLike` pattern stops matching without any warning — the
`AssumeRoleWithWebIdentity` call simply returns a denial. Re-read the sub claim
from the API (`gh api repos/ORG/REPO/actions/oidc/customization/sub`) before
extending or modifying an OIDC trust list.

**A cold VM has no caches.** Anything your suite relied on surviving between
runs (a warm build directory, a checkout, a tree-hash cache) is gone every time.
That is usually the right trade — it also removes the shared-state corruption
that a single reused runner quietly permits — but measure before you assume the
cost is small.

## Versioning

Consumers pin `@v2`. `v2` adds the tailnet join on spill runners and
`kernel.threads-max` before registration. `v1` is retired: no consumer pinned it.
The tag moves only through the Advance workflow (`advance-v1.yml`), never by hand.
The tag moves; breaking changes get a new major. Because a
consumer's `test` job name is part of its branch policy, nothing here will ever
change a job name in a consuming repository — that is why this ships as
composite actions rather than a reusable workflow, which would rename every
required check to `<caller-job> / <called-job>`.

Running `advance-v1` requires a `V1_TAG_PAT` repository or organisation secret:
a Personal Access Token with `workflow` and `repo` scopes. `GITHUB_TOKEN` cannot
push a tag that moves across a workflow file change (a GitHub App restriction).
Only the tag-push step uses this PAT; every other step uses `GITHUB_TOKEN`.
Do not reuse `RUNNER_REG_PAT` — its purpose is runner registration only, and
coupling both capabilities to one credential widens the blast radius of a leak.

The workflow fails loudly at the tag-push step when `V1_TAG_PAT` is absent rather
than falling back to `GITHUB_TOKEN`, because the probe has already provisioned and
torn down a real VM by that point and a silent failure there is the most expensive
place to discover a missing secret.

## Layout

```
provision/action.yml   clone, register, wait for the runner to come online
teardown/action.yml    destroy the VM, remove a registration it left behind
scripts/               the Proxmox and guest-side implementation
scripts/test-*.sh      its regression suites, gated by this repo's own CI
docs/DESIGN.md         why each piece is shaped the way it is, and what it cost
docs/TEMPLATE.md       how to build the Proxmox template the clones come from
.github/workflows/reap.yml   hourly orphan sweep
```
