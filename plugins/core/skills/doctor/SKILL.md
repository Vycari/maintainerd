---
name: doctor
description: Validate a repo's Maintainerd setup and report what's wrong — the companion to `bootstrap`. Checks that `.claude/maintainerd.json` exists, parses, and conforms to the schema; that the configured paths, commands, and guidelines files resolve; that the GitHub labels the skills apply actually exist; that the daily-update roster only names installed skills; that the auto-dev state labels exist when the pipeline is enabled; that release config is coherent; and that the coverage ratchet holds — a floor is recorded, CI enforces it, the default branch's latest run is above it, and no commit has ever lowered it. With `--profile <path>` it additionally holds the repo to a fleet's repo profile: the files the profile requires, its GitHub settings (merge methods, branch protection, rulesets, labels) diffed key by key with the exact `gh api` call that fixes each difference, and a producer for every required check. That profile mode is report-only and never mutates GitHub. In an umbrella repo whose config carries a `workspace` block, `--workspace` additionally validates that block and then runs the whole check once per cloned repo in the list, emitting one combined report. Read-only diagnosis by default, grouped PASS/WARN/FAIL with a concrete fix for each finding; offers to create missing labels and points at `/bootstrap` or the guidelines files for the rest. Use when the user asks to "run doctor", "check the maintainerd setup", "validate the config", "why isn't <skill> working", "diagnose the agent-skills config", or after onboarding a repo to confirm it's wired correctly.
---

# Diagnose a repo's Maintainerd setup

This skill is the companion to `bootstrap`: where `bootstrap` **creates** the config contract,
`doctor` **validates** it and everything it points at. It's what you run when a skill misbehaves
("audit-architecture says no config", "daily-update tried to run a skill that isn't installed",
"my audit PRs have no label") or right after onboarding a repo to confirm it's wired correctly.

**It is read-only by default.** It diagnoses and reports; it does not rewrite your config or
guidelines. The one mutation it will *offer* (with confirmation) is creating missing GitHub labels,
since that's the same safe action `bootstrap` offers. Everything else it routes: "run `/bootstrap`
to regenerate X", "fill in `invariants.md`", "fix this key by hand".

## When GitHub's GraphQL API is blocked

Some sandboxes allow GitHub's REST API and refuse its GraphQL one. Every `gh` call this skill makes
is `gh api` against a repo-scoped REST endpoint (the repo's merge-method flags and archived state
are read from `repos/<owner>/<name>`, not `gh repo view`, for exactly this reason), so the checks run
unchanged in either mode. `gh label create` is REST too. If a call does fail with 403 or a proxy error,
report that check as **could not verify** with the call that failed; never report it as passing. See
[`../../references/gh-rest-fallbacks.md`](../../references/gh-rest-fallbacks.md).

## Inputs

- `/doctor` — full read-only check, print the report.
- `/doctor --fix` — additionally offer to create any missing GitHub labels (still asks first).
- `/doctor --run` — additionally *execute* `config.commands.*` to confirm they work (slower, has
  side effects: runs the test/build). Default is the static check (the command's script is defined),
  not running it.
- `/doctor --profile <path>` — additionally run checks 14-16 against a
  [repo profile](../../references/profile-schema.md): the files it requires, its GitHub settings, and
  a producer for every required check. **Report-only** — it prints the `gh api` call that fixes each
  difference and runs none of them, and `--fix` does not change that. Needs the repo's language,
  which it takes from the workspace entry, from `--language <key>`, or by asking.
- `/doctor --workspace` — only in a repo whose config carries a `workspace` block: validate that
  block (check 12), then run every per-repo check once per **cloned** repo in the list and print one
  combined report. Composes with the others — `--workspace --fix` still confirms each label creation, per
  repo; `--workspace --run` executes every repo's commands, which is slow enough to be worth saying
  out loud before you start; `--workspace --profile` holds every listed repo to the profile, with each
  repo's `language` coming from its own entry in `workspace.repos`. With `--workspace` and no
  `--profile`, the profile at `workspace.profile` is used when the block names one — the workspace
  already declared which standard it holds its repos to, and an explicit `--profile` overrides it.

## The check

Read `.claude/maintainerd.json` and the schema (`../../references/config-schema.md`) — the schema is
the source of truth for what's valid. Then run every check below, collecting findings as
**PASS / WARN / FAIL**:

- **FAIL** — a skill *will* break: no config, invalid JSON, a missing required key, a label a skill
  applies that doesn't exist, a daily-update roster entry that isn't installed.
- **WARN** — degraded but not broken: a path that doesn't resolve, a command whose script is
  undefined, a stubbed `invariants.md`, an unverifiable schedule, an unknown (likely typo'd) key.
- **PASS** — fine; list briefly, don't pad.

### 1. Config presence and validity
- `.claude/maintainerd.json` exists. If not → **FAIL**: "Run `/bootstrap`." Stop here; nothing else
  can be checked.
- It parses as JSON (`jq . .claude/maintainerd.json`). If not → **FAIL** with the parse error and the
  offending line.

### 2. Schema conformance
- Required top-level keys present: `repo`, `defaultBranch`, `language`, `commands`, `paths`,
  `guidelines`. Missing → **FAIL**.
- `language` is an open string. `python` | `typescript` get dedicated audit rules. Any other value is
  **info** (not WARN) when a profile is in play and resolves it (check 14 verifies the resolution), and
  **WARN** only when no profile resolves it: audits fall back to language-generic checks either way.
- Types match the schema (arrays are arrays, caps are numbers, `commands.*` are strings or `null`).
- `review.mechanicalCommits`, when present, is an array of objects that each carry `name`, `author`
  and `trailer` as non-empty strings and `verify` as a non-empty array of strings → else **WARN**
  naming the entry (an entry with a missing or mistyped field is ignored by the wait tools, so its
  commits keep making a score stale). Also **WARN** when no `verify` element contains `{sha}`
  (the check would not look at the commit it is vouching for), and when `author` is not
  `*[bot]`-shaped and not an exact login you recognise (advisory).
- `autoMerge`, when present, validated per the `autoMerge.*` entry in the schema: not an object,
  a list key that is not a list of strings, a non-string or non-compiling `naPattern`, or
  `paths.allowlist` that is neither `null` nor a list of strings → **FAIL** (the gate holds every PR
  in the repo). A non-integer cap or non-boolean `enabled`/`paths.allow*` → **WARN** (the gate
  substitutes the default). Floor relationships, since a repo may be more cautious than the defaults
  and never less: `settleMinutes` < 30, `maxChangedFiles` > 20, `maxChangedLines` > 400 → **WARN**
  naming the key and the default; `enabled: true` with empty `maintainers` → **WARN** (merges
  nothing). Absent block → no finding (it means off). Prose rule only: no script backs it.
- **Unknown keys** not in the schema → **WARN** (usually a typo, e.g. `commands.tests` for `test`;
  the skill reading it will silently miss the value).

### 3. Paths resolve

**Umbrella exemption:** if the config carries a `workspace` block *and* its top-level `language` is
`"none"`, this check and check 4 are `n/a (umbrella repo)` — a workspace repo holds config and docs,
not a source tree, and `paths.source`/`paths.tests` are legitimately `null` there. Report them as
n/a; never as PASS (nothing was verified) and never as FAIL. Everything else is checked as usual.

**Coverage exemption:** when the effective `coverage` is `null` (a complete exemption — a repo with
no tests) and `paths.tests` is `null`, `paths.tests` is `n/a (coverage exempt)`: there is no test
tree to resolve. A `paths.tests` that is set is still checked, and a `null` `paths.tests` with a
non-null `coverage` is still a finding.

For each `config.paths.*`: the directory/file exists in the repo. `designDocs`/`productDocs` are
arrays — check each entry. A configured `prTemplate` that doesn't exist → **WARN**. `source`/`tests`
not existing → **FAIL** (the audits sweep nothing). `skillsDir` missing is fine (it may not exist yet).

### 4. Commands
For each non-`null` `config.commands.*`: confirm it's plausibly runnable.
- **TypeScript**: an `npm run <x>` command → `<x>` exists in `package.json` `scripts`. Missing → **FAIL**.
- **Python**: the tool (`ruff`, `pytest`, …) is on `PATH` or declared in `pyproject.toml` dev deps.
- With `--run`: actually execute each and report pass/fail (this is the real proof, but slow).

### 5. Guidelines health
- Each file named in `config.guidelines.*` exists. Missing → **WARN** (the skill that reads it falls
  back to generic checks).
- `invariants.md` is more than a stub — flag if it's empty or still all `TODO`/template
  (**WARN**: "audit-architecture is only as good as the invariants listed here").
- `guidelines.release` present iff `config.release` is non-null (a versioned-release repo should have
  release gates documented; a `release: null` repo shouldn't need the file).

### 6. GitHub labels exist
```bash
# --paginate, NOT `gh label list`: that caps at 30 by default, and a truncated
# list makes existing labels report as missing (a FAIL the maintainer can't reproduce).
gh api "repos/<config.repo>/labels" --paginate --jq '.[].name'
```
Every label in `config.labels.*` must exist. Missing → **FAIL** (the skill's `gh ... --label` call
errors at runtime). With `--fix`, offer to create the missing ones (same `gh label create` as
`bootstrap`). If `config.autoDev.enabled`, the `config.autoDev.stateLabels.*` and `config.autoDev.prLabel`
(default `auto:pr`) and every `config.autoDev.extraPrLabels` entry must also exist. If `config.depsFlow.enabled`, so must
`config.depsFlow.blockedLabel` (default `deps:blocked`).

### 7. daily-update roster
Every skill in `config.dailyUpdate.subSkills` must be installed/available (a Maintainerd skill name,
or a repo-local skill that exists). A roster entry that resolves to nothing → **FAIL** ("daily-update
will try to invoke a missing skill"). Cross-check against the plugins actually installed.

### 8. auto-dev coherence (only if `config.autoDev.enabled`)
- All six `stateLabels.*` exist on GitHub (covered in check 6).
- `marker` is a non-empty HTML comment; `branchPrefix` is set; `excludedLabels` is an array.
- `prLabel` (default `auto:pr` if absent) exists on GitHub — **FAIL** with the `gh label create` fix
  (same severity as check 6, which covers it). The pipeline stamps it on every PR it opens so the
  maintainer can configure external review tooling to skip automated PRs; while it's missing, every
  automated PR is unlabeled and that tooling reviews all of them.
- `extraPrLabels` (default `[]` if absent), when present, is an array of strings → else **WARN**; each entry exists on GitHub (same severity as `prLabel`, covered in check 6).
- `fallbackReviewMinutes` (default `60` if absent), when present, is a positive number → else **WARN**.
- `maxPrsInFlight` (default `1` if absent), when present, is an integer ≥ 1 → else **WARN**.
- `orphanReclaimMinutes` (default `90` if absent), when present, is a positive number → else **WARN**.
- **The CodeRabbit ignore rule is wired up** — the consuming half of `prLabel`. Check this **only**
  when `config.review.bots` includes `coderabbitai[bot]` — the key is optional and its default
  includes it, so treat absent as included — and a `.coderabbit.yaml` (or `.coderabbit.yml`) exists
  in the repo root. If **both** spellings exist, report **WARN** naming both paths and check neither
  — which one CodeRabbit honors isn't knowable from here, so a verdict read off the wrong file is
  worse than no verdict. Otherwise read `reviews.auto_review.labels`; if it does not
  contain a negative match for `prLabel` (`!auto:pr` by default) → **WARN**: "automated PRs carry
  `<prLabel>`, but CodeRabbit isn't configured to skip them — it reviews every pipeline PR alongside
  auto-dev's own review." The fix is the `labels: ["!<prLabel>"]` key; with `--fix`, propose the edit
  and apply it only on confirmation — never merge into an existing `labels` value unprompted (the
  matchers combine, so a blind append can silence review on PRs the maintainer wants reviewed).

  **If no `.coderabbit.yaml` exists, report nothing** — not even an INFO. CodeRabbit is equally
  configurable from its web dashboard, so an absent file is not evidence of a missing rule, and a
  finding that can't distinguish "misconfigured" from "configured elsewhere" is noise that trains
  the maintainer to ignore the report. Other bots in `review.bots` have their own ignore
  mechanisms and are out of scope here.
- If `autoDev.enabled` is `false`, skip — note it as a PASS ("auto-dev disabled").

### 9. deps-flow coherence

First, the disabled path — **always checked**, so it always reports:

- `depsFlow` absent, or `enabled` not `true` → PASS ("automated dependency merging disabled"). Say so
  explicitly rather than silently skipping: a maintainer who thinks it's on should see that it isn't.
  Then skip the rest of this section.

**When `config.depsFlow.enabled` is `true`**, run the checks below. The `dependabot` skill merges
PRs, so a misconfiguration here has real blast radius — check it harder than the rest.

- `blockedLabel` (default `deps:blocked`) exists on GitHub → else **FAIL**: the skill can't mark a
  diagnosed PR, so every run would re-diagnose the same failure. Fix: `/doctor --fix`.
- `labels.dependencies` and `labels.automated` exist (covered by check 6) — the skill labels its
  broken-update issues with both.
- `autoMergeSemver` is an array whose entries are all in `patch|minor|major`. An unknown entry →
  **WARN** (it will never match, silently narrowing the policy). Containing `"major"` → **WARN**,
  not a failure: "majors auto-merge here; green CI doesn't prove a breaking API change is safe."
- `mergeMethod` is one of `squash|merge|rebase` **and** is enabled on the repo:

  ```bash
  gh api "repos/<config.repo>" --jq '{allow_squash_merge, allow_merge_commit, allow_rebase_merge}'
  ```

  A method the repo forbids → **FAIL** (every merge attempt errors).
- `botLogins` is a non-empty array of `*[bot]`-shaped logins → else **WARN** (a typo'd login means
  the skill silently sees an empty queue forever).
- `maxMergesPerRun` ≥ 1, `rebaseNudgeMinutes` > 0, `drainPollMinutes` > 0, `drainMaxMinutes` > 0 →
  else **WARN**.
- Branch protection on `config.defaultBranch` requires status checks → advisory **WARN** if not:
  without required checks the skill's own gate is the only thing standing between a red build and
  the default branch. It still checks every check itself, so this is a defense-in-depth note, not a
  failure.

### 10. release coherence
- `config.release` is `null` → PASS ("continuous-deploy repo, no versioned releases").
- Non-null → `notesFile` (if set) exists; `versionCommand` references a real mechanism (an
  `npm version`/script that exists, a tool on PATH); `versionPushesTag` is a boolean. Gaps → **WARN**.

### 11. Schedules (best-effort, advisory)
Scheduled runs live in Claude Code's scheduling config, not the repo, so this can't always be
verified from here. Don't fail on it. Advise: the audits and `daily-update` are designed to run on a
schedule — list which skills the repo has installed that *want* scheduling, and suggest the user
confirm they're wired via the `schedule` skill. Mark **WARN** only if you can positively tell an
expected schedule is absent.

### 12. Workspace block and fan-out (`--workspace` only)

Skipped entirely without the flag — with one exception: when the config **does** carry a `workspace`
block and the flag was **not** passed, close the report with one line noting it
("this repo carries a workspace block listing <n> repos; `/doctor --workspace` checks them too"), so
a workspace's repos are never silently unchecked because nobody knew the flag existed.

With `--workspace` and **no** `workspace` block: **stop**. Print
"this repo isn't a workspace — no `workspace` block in `.claude/maintainerd.json`" and the pointer to
the schema. Do not fall back to a plain run, and never infer a repo list from sibling directories.

The full contract for the block is in [`../../references/config-schema.md`](../../references/config-schema.md).
Validate it first — a fan-out driven by a broken list produces confident nonsense:

- **`contractVersion`** is an integer this version of maintainerd knows (currently `1`). Absent →
  **WARN**, read as `1`, and say so. A version *above* what's known → **FAIL**: "this config was
  written for a newer contract; upgrade maintainerd rather than reading it as v1."
- **`org`** is a non-empty string → else **WARN** (nothing in maintainerd needs it, but the tools
  reading the list downstream do).
- **`repos`** is a non-empty array → else **FAIL**.
- **`name` is unique across the list** → a duplicate is a **FAIL**, not a WARN: two entries claiming
  the same checkout directory means one of them is silently never visited.
- **`name` is a single path segment** — no `/`, no `.` or `..` → else **FAIL**. It becomes a
  directory path under `root`.
- **`repo` matches `owner/name`** and resolves on GitHub:

  ```bash
  gh api "repos/<entry.repo>" --jq '.full_name + (if .archived then " (archived)" else "" end)'
  ```

  Doesn't resolve → **FAIL** (every `gh --repo` against it will error). Resolves but is **archived** →
  **WARN**: a fan-out will keep visiting a repo nobody can merge to. If `gh` is unauthenticated,
  report "couldn't verify" for the whole batch — not a FAIL per repo, which would read as 6 broken
  slugs when the real finding is one missing token.
- **`clone`**, where present, is a boolean → else **WARN** (a string `"false"` is truthy, so the repo
  would be cloned and swept exactly against the maintainer's intent).
- **`profile`**, where set, points at a file that exists and is a valid repo profile
  ([the contract](../../references/profile-schema.md); `profile-resolve.sh --validate` is the check)
  → else **FAIL** (the
  `language` values it is the only validator for go unchecked). Then every entry's `language` is a
  key in the profile's `languages` table → else **FAIL**, naming the unknown value and the keys that
  do exist. A repo whose language has no profile entry is an error, not a silent skip: it is exactly
  the repo that will be missed when the profile is applied.
- **`profile` absent** → report it once, plainly: "no profile configured — `repos[].language` values
  are unvalidated." Don't imply they were checked.
- **Checkouts** — for each `clone: true` entry, `<root>/<name>` exists and is a git working tree
  (`git -C <path> rev-parse --git-dir`) → else **FAIL** for that repo ("not checked out; fan-out
  skipped it"). For a `clone: false` entry, a checkout that happens to exist is **not** a finding —
  `clone` records the default for a fresh workspace, not a prohibition.

### The fan-out

Then, for each entry with `clone` not `false` whose checkout resolved, run **checks 1–11 and 13 in
that repo** — plus **14–16 when a profile is in play**, with that entry's `language` — exactly as a
plain `/doctor` would: `cd` into `<root>/<name>` and read *that repo's*
`.claude/maintainerd.json`. Never carry a value across the boundary — the umbrella repo's labels,
branch and roster describe the umbrella repo and nothing else.

- A listed repo with **no** `.claude/maintainerd.json` is one finding, not a dozen: **FAIL**, "not
  bootstrapped — run `/bootstrap` there", and move to the next repo.
- **One repo's failure never aborts the run.** An unhandled error against a repo is captured as that
  repo's finding; the remaining repos still get checked. A fan-out that dies on repo two has told you
  less than no fan-out at all.
- **No recursion.** A listed repo carrying its own `workspace` block is checked as an ordinary repo.
- The umbrella repo itself is checked only if the list names it.

### 13. Coverage ratchet

`coverage.floor` in `.claude/maintainerd.json` is the line coverage this repo has promised not to
drop below (the contract is in [`../../references/config-schema.md`](../../references/config-schema.md)).
This check answers three questions: is there a floor, does CI enforce it, and is the default branch
currently above it — plus a fourth the other three can't see, whether the floor has ever been
*lowered*.

**When it runs.** `config.commands.coverage` is `null` → PASS ("exempt from the coverage ratchet"),
skip the rest. That is a complete exemption, not a floor of zero, and it's the right answer for a
config repo, a static site or a docs repo. Say it out loud rather than skipping silently, for the
same reason check 9 does: a maintainer who thinks the gate is on should see that it isn't. Where a
repo profile is available and its language block says `coverage: null`, that exempts the repo too.

**a. The floor exists.** `config.coverage.floor` present → else **WARN**, as **one** finding:

> coverage ratchet not yet adopted — no `coverage.floor` in `.claude/maintainerd.json`.
> Fix: `/bootstrap --adopt` (measures `origin/<defaultBranch>` and records the floor)

That is the whole finding. Don't also report the missing CI step, the missing artifact and the
un-checkable history — they are all the same fact, and a repo that hasn't adopted the ratchet yet is
not violating it. **Stop this check there.**

Otherwise: `floor` is a whole number in 0–100 → else **FAIL** (`coverage-check.sh` refuses to run
against it, so every build fails). `coverage.floorCommit` present and resolvable
(`git cat-file -e <sha>^{commit}`) → else **WARN**: the number is still enforced, but nothing records
what it was measured against, so nobody can reproduce it.

If `coverage.workflow` is present, it must match `^[A-Za-z0-9._-]+\.(yml|yaml)$` (no slashes,
`..`, quotes, or shell/jq metacharacters), and `.github/workflows/<workflow>` must exist → else
**FAIL**. Default when absent: `ci.yml`. If `coverage.cadence` is present, it must be `"required"`
or `"scheduled"` → else **FAIL**. Default when absent: `"required"`.

On any **FAIL** in 13a (`floor`, `workflow`, or `cadence` invalid), **stop check 13 there** — do
not run 13b or 13c against an invalid workflow filename or cadence.

**b. CI enforces it.** The scaffolded gate is two things, and both must be present:

```bash
# When coverage.workflow is set, inspect .github/workflows/<coverage.workflow> directly;
# otherwise scan .github/workflows/ for candidate workflows — then READ them:
grep -rl "coverage-check" .github/workflows/
ls .claude/maintainerd/coverage-check.sh .claude/maintainerd/coverage-adapt.sh
```

**The grep only narrows the search; it never settles the question.** `coverage-check` appearing
somewhere in a workflow file is not evidence that anything runs it — the match can be in a `#`
comment, in a job gated `if: false`, in a workflow triggered only by `workflow_dispatch`, or in a
step whose own `if:` never holds on the expected trigger. Read the matching file(s) (specifically
`.github/workflows/<coverage.workflow>` when `coverage.workflow` is set) and confirm all four
before calling it enforced:

1. the match is a **`run:` step**, not a comment or a string in some other key;
2. its **job** isn't disabled — no `if: false`, and:
   - when `coverage.cadence` is `"required"` (or absent): the job is reachable from the workflow's
     `on:` triggers for merges or pushes to the default branch (`push` and/or `merge_group`);
   - when `coverage.cadence` is `"scheduled"`: the workflow carries a `schedule:` (`cron:`) trigger
     and the job is reachable on `schedule` (a `workflow_dispatch`-only workflow still fails,
     because nothing runs it automatically);
3. the **step** carries no `if:` that excludes those runs, and no `continue-on-error: true`,
   which turns the gate into a notification;
4. **branch-protection enforcement** (depends on `coverage.cadence`):
   - when `coverage.cadence` is `"required"` (or absent): the **job that contains the step** is a
     required check — a gate nobody must pass is advice. Required checks are named per *job*, not
     per workflow, so "this workflow has a required job in it" proves nothing: a workflow whose
     `build` job is required and whose `coverage` job is not will merge a red coverage job all day.
     Match the containing job's check-run name against the required contexts:

     ```bash
     gh api "repos/<config.repo>/branches/<config.defaultBranch>/protection/required_status_checks" \
       --jq '.contexts[]'
     # ...and, where the repo uses rulesets instead:
     gh api "repos/<config.repo>/rulesets?includes_parents=true"
     ```

     The context is the job's `name:` if it has one, else its key in `jobs:`; a matrix job appears
     once per combination as `<name> (<values>)`, so requiring only some combinations leaves the
     rest advisory. A job that reaches the gate through a reusable workflow (`uses:`) reports under
     the *calling* job's name — read that, not the callee's.

     Protection is readable only with admin on many repos, and rulesets can grant the requirement
     from an org-level parent. When either read fails, say **couldn't verify** for this criterion
     and report the other three; don't assume enforcement, and don't call it a failure either.
   - when `coverage.cadence` is `"scheduled"`: skip the required-check lookup (a scheduled workflow
     cannot be a branch-protection context), and state explicitly in the report that coverage is
     enforced on a **schedule** via `<workflow>` rather than as a per-merge required gate — never
     silently report a scheduled check as a merge gate.

**b2. The vendored scripts are current.** Each canonical coverage script carries a
`# maintainerd-core: <version>` stamp, rewritten by the release tooling, so a copy's stamp says which
version it was taken from. Run, from the repo root:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/vendored-stamp-check.sh"
```

It compares `.claude/maintainerd/coverage-adapt.sh` and `coverage-check.sh` with the loaded plugin's
scripts and prints one line each. `MODIFIED`, `STALE` or `UNSTAMPED` (the stamp matches but the
script differs, the stamp differs **and** the script differs, or a pre-stamp copy that differs) →
**WARN**, quoting the line, which carries the `cp`
command that re-copies it. `MISSING` is the same severity as a missing vendored script above.
`behind` or `unstamped` with identical content → **PASS** with a note that the stamp lags but the
script is unchanged. Exit 2 (no `CLAUDE_PLUGIN_ROOT`, or an unreadable canonical) → say **couldn't
verify**, not a pass. Report-only: never copy over a vendored script, because a repo may carry a
deliberate local edit, and the diff of a re-copy is the maintainer's to read.

Nothing that actually runs it → **FAIL**: "`coverage.floor` is recorded but nothing enforces it —
the ratchet is decorative." Report *which* of the four failed, because "the step is there but the
job is `if: false`" and "there is no step" have different fixes. A referenced-but-missing vendored
script is the same severity, since the step errors on every run. Fix for the missing pieces:
`/bootstrap --adopt`, which writes the scripts and prints the workflow snippet.

**c. The default branch is above its own floor.** Read the `coverage` artifact from the **latest**
run of the configured coverage workflow (`coverage.workflow`, default `ci.yml`) on the default
branch using the workflow-scoped runs endpoint (never an unscoped repo-wide listing, where
high-frequency workflows on a busy repo push a low-frequency scheduled workflow past page 1):

```bash
# <workflow> is the validated filename from 13a (default: ci.yml).
# If coverage.workflow is absent and ci.yml does not exist (404), fall back to resolving the
# workflow id whose .name == "ci" via repos/<config.repo>/actions/workflows.
# When coverage.cadence is "scheduled", append &event=schedule so manual workflow_dispatch runs
# neither mask a stalled cron schedule nor falsely fail artifact checks on a dispatch that skips
# coverage. Keep the unfiltered query when coverage.cadence is "required".
event_filter=""
if [ "$cadence" = "scheduled" ]; then event_filter="&event=schedule"; fi
gh api "repos/<config.repo>/actions/workflows/<workflow>/runs?branch=<config.defaultBranch>${event_filter}&per_page=10" \
  --jq '[.workflow_runs[]]
        | sort_by([.run_number, .run_attempt]) | last
        | {id, run_number, run_attempt, event, status, conclusion, created_at, head_sha, html_url}'
gh run download <id> --repo <config.repo> --name coverage --dir "$tmp"
jq -r '.percent' "$tmp/coverage-summary.json"
```

**Latest means latest, and a rerun of the same commit is newer than the original.** Sort by
`run_number` and then `run_attempt`, and take the last — never `--status success`, never the newest
green. A stale green run is exactly the run that hides the regression this check exists to catch, so
falling back to one turns the check into a rubber stamp. For `"scheduled"` cadence, scoping the
query to `event=schedule` ensures the staleness window and artifact check measure the actual
scheduled runs rather than unrelated manual `workflow_dispatch` runs.

- `percent` ≥ `floor` → **PASS**. If `percent` floored to a whole number is **greater** than
  `coverage.floor`, append the suggestion: "measured <n>%, floor <m>% — consider raising the floor to
  <n> in `.claude/maintainerd.json`". **Suggest it; never apply it.** doctor is report-only, and a
  ratchet that tightens itself turns the next unrelated red build into a mystery.
  - When `coverage.cadence` is `"scheduled"`, derive the staleness window from the workflow's
    `schedule:` `cron:` expression as **2× the longest gap between consecutive scheduled runs**
    (minimum 48 hours — e.g. 48h for daily, 144h for Mon–Fri where Fri→Mon is 72h, 14 days for
    weekly). If the latest run's `created_at` exceeds that window → **WARN** naming the run's age
    and URL (scheduled workflows can stop firing or be auto-disabled after inactivity). If the cron
    period cannot be derived cleanly, note the run's age without warning.
- `percent` < `floor` → **FAIL**: "the default branch is below its own floor" — naming both numbers
  and the run URL.
- The latest run **failed or was cancelled** → **FAIL** in its own words: "the default branch's
  latest `<workflow>` run is red — coverage is unknown, and the run before it doesn't answer for
  this commit." Report the run URL. Don't reach back for an older run to salvage a number.
- The latest run has **no `coverage` artifact** → **FAIL**: "CI is not producing the coverage
  summary" — the upload step is missing, or the coverage command failed before writing one.
- The latest run is still `in_progress`/`queued` → **couldn't verify**, not a FAIL and not a PASS.
  It will have an answer in a few minutes.
- The artifact has **expired** (`gh run download` reports it gone on an old run) → **couldn't
  verify**, naming the run's age. Expiry is a retention setting, not a coverage problem.
- No run of `<workflow>` on the default branch at all → **WARN**: nothing has enforced the floor
  yet.

**d. The floor has never been lowered.** The ratchet direction can't be seen at `HEAD` — a lowered
floor looks exactly like a floor. Check it against history:

```bash
git fetch origin "<config.defaultBranch>"
git log --reverse --format='%H' "origin/<config.defaultBranch>" -- .claude/maintainerd.json
# for each commit, in order:
git show "<sha>:.claude/maintainerd.json" | jq -r '.coverage.floor // empty'
```

Walk the values forward and keep the highest seen. If any earlier commit's floor is **higher** than
the floor at `HEAD` → **FAIL**, naming the commit that lowered it and both numbers:

> `coverage.floor` was lowered from 78 to 71 in a1b2c3d ("chore: relax coverage", 2026-08-14).
> The floor is a ratchet. Fix: restore it to 78 and add tests, or — if the drop was deliberate and
> reviewed — say so in the issue this drift report opens.

A commit where the floor first *appears* is adoption, not a lowering. A commit that **removes** the
block is a lowering to nothing: **FAIL**, same finding. If the history isn't present (a shallow
clone — `git rev-parse --is-shallow-repository` is `true`), report **couldn't verify** and name
`--unshallow`; don't read one commit's worth of history as a clean ratchet.

### 14. Files vs profile (`--profile` only)

Every file the profile requires exists, and the two files the profile has an opinion about say what
it says. Resolve first — everything here reads `effective`, never the profile directly:

```bash
plugins/core/scripts/profile-resolve.sh --profile <path> --repo <config.repo> --language <key>
```

The resolver **fails** on a profile whose shape is wrong, and on a language with no entry in the
profile's `languages`. Both are a **FAIL** for this repo, reported as one finding with the resolver's
message, and checks 14–16 stop there: nothing downstream can be judged against a standard that didn't
resolve. Name the known language keys — the value is usually a typo or a language nobody added.

Then, against `effective`:

| Condition | Checked | Missing → |
| --- | --- | --- |
| `files.prTemplate` | `.github/PULL_REQUEST_TEMPLATE.md` exists, **and**, when `files.prTemplateHeadings` is also set, contains every listed heading as an exact line | **FAIL** |
| `files.codeowners` non-null | `.github/CODEOWNERS` exists **and contains that line** | **FAIL** |
| `files.greptileRules` | `.greptile/rules.md` exists | **FAIL** |
| `files.claudeMd` | `CLAUDE.md` exists | **FAIL** |
| `ci` is an effective check | `.github/workflows/ci.yml` exists and has a job producing the `ci` check | **FAIL** |
| `dependabot` non-empty | `.github/dependabot.yml` exists, with an `updates` entry per listed ecosystem **whose manifest exists** (npm: `package.json`; pip/uv: `pyproject.toml` or `requirements*.txt`; github-actions: `.github/workflows/`) | **FAIL** for the file, **WARN** per missing ecosystem |
| `claudeSettings` present | `.claude/settings.json` declares each named marketplace and plugin | **WARN** per missing entry |
| always | `.claude/maintainerd.json` agrees with the effective `commands` and `coverage` | **WARN** per key |
| `publicRepos.files.license` | A licence file at the root: `LICENSE`, `LICENSE.md`, `LICENSE.txt` or `COPYING` | **FAIL** |
| `publicRepos.files.securityPolicy` | `SECURITY.md` at the root, in `.github/`, or in `docs/` | **FAIL** |
| `publicRepos.files.contributing` | `CONTRIBUTING.md` in one of the same three places | **FAIL** |

**The three `publicRepos.files.*` rows run only when the repo is public by the same rule check 15
uses**: `effective.private` is `false`, **or** the live `repos/<slug>` response says `private: false`.
Read visibility from that same response check 15 captures, so both checks agree on whether the block
applies. A private repo on both measures skips the rows (report `n/a (repo is private)`), and a
repo whose visibility could not be read reports them as couldn't verify. Existence only: the profile
requires that a licence exists, never which one.

**An ecosystem with no manifest is skipped, not required.** Before reporting a missing `updates`
entry, look for the ecosystem's manifest (the table above names them; for any other ecosystem, its
usual manifest). With none present, report that ecosystem as `n/a (no manifest)` — never WARN or
FAIL — since an entry for it would only fail on every scheduled run. A listed ecosystem whose
manifest does exist and has no entry is still a WARN.

**A language with no required checks scaffolds no workflow.** A `none`-language repo — tracked but
not built here — has an empty `requiredChecks` and no `commands`, so there is no `ci` job to look for
and its absence is not a finding. Check 16 has nothing to verify there either, and says so rather
than reporting a clean run it didn't perform.

**Existence, not content** — for every file but `CODEOWNERS` and the one content check below. A PR
template and a review-rules file are the repo's prose; the profile says they exist, and a check that
diffed their text would report every improvement as drift. `CODEOWNERS` is the exception because an
ownership rule that varies per repo isn't one.

**`files.prTemplateHeadings`, when the profile sets it, checks the template's shape without checking
its prose.** After confirming `files.prTemplate`'s path exists (above), confirm each listed heading
is present as a literal line — no markdown parsing. Call the helper rather than re-deriving this in
shell here: a heading like `"## Human overview"` is one array element with a space in it, and an
unquoted `for h in $(jq -r ...)` splits it into three separately meaningless grep targets before the
loop body ever runs — a bug worth fixing once, not retyping correctly every time this check runs:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/pr-template-check.sh" --effective "$tmp/eff.json" --headings \
  --template .github/PULL_REQUEST_TEMPLATE.md
```

Any line printed (`missing: <heading>`) → **FAIL**, naming every one that's missing (not just the
first — a template missing both sections should say so once, not report the first FAIL and hide the
second behind it). The fix is a copy-paste, not free text to write from scratch: when
`effective.files.prTemplateSource` is also set, name it — "copy `<prTemplateSource>` over
`.github/PULL_REQUEST_TEMPLATE.md`" — rather than asking the maintainer to reconstruct the missing
section by hand. Without `prTemplateSource`, the fix is exactly the missing-heading list above.

Exit `0` with nothing printed covers two cases the report should tell apart: every heading present,
or `prTemplateHeadings` absent from `effective.files` — the latter is today's existence-only check,
unchanged. Don't report a content finding for a profile that has no opinion on content.

**`files.prTemplateSource` set but unresolvable is its own finding.** The same helper resolves it:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/pr-template-check.sh" --effective "$tmp/eff.json" --resolve-source \
  --profile <path>
```

No output and exit `0` covers both "not set" and "resolved, and the file exists" — nothing to
report either way. A non-zero exit means it's set but couldn't be resolved (stderr says why — see
[`../../references/profile-schema.md`](../../references/profile-schema.md)'s **Resolving
`prTemplateSource`**) or resolved to a path that doesn't exist: **FAIL** — "the profile points
`bootstrap` at `<prTemplateSource>`, which is unresolvable or missing (stderr has the exact reason);
a repo bootstrapped against it right now would silently fall back to the built-in template" —
independent of whether this repo's own template currently passes the heading check.

**A `files.*` key the profile doesn't carry is not a requirement.** Report it as not specified, never
as a pass and never as a missing file. Same for an absent `claudeSettings`: maintainerd cannot know
which plugins a fleet installs, and a check that guessed would flag every repo. Say "not specified by
the profile" so nobody reads silence as approval.

**`maintainerd.json` vs the profile is a WARN, not a FAIL.** The profile seeds `bootstrap`; it
doesn't own the file afterwards, and a repo that has moved its test command on purpose is a
conversation, not a break. Name both values and the fix (`/bootstrap`, or update the profile).

### 15. GitHub settings vs profile (`--profile` only) — report-only, forever

Read the settings, diff them against `effective`, and print **every** difference with the exact
`gh api` call that fixes it. **This check never mutates GitHub. Not with `--fix`, not with any flag.**
`--fix` remains what it always was — offering to create missing labels — and settings live outside
that boundary permanently, for the same reason `new-repo`'s mutating half needs a human: branch
protection and merge methods are org configuration with the blast radius of a production write.

Capture the reads, then hand them to the helper:

```bash
gh api "repos/<config.repo>"                                          > "$tmp/repo.json"
gh api "repos/<config.repo>/branches/<branch>/protection"             > "$tmp/prot.json"    # 404 body is fine
gh api "repos/<config.repo>/rulesets?includes_parents=true"                                 # then each by id
gh api "repos/<config.repo>/labels" --paginate --jq '[.[].name]'      > "$tmp/labels.json"
# only when effective.publicRepos is set (a failed read is fine: it becomes couldn't verify)
gh api "repos/<config.repo>/private-vulnerability-reporting"          > "$tmp/vuln.json"
gh api "repos/<config.repo>/actions/permissions/fork-pr-contributor-approval" > "$tmp/fork.json"

plugins/core/scripts/settings-diff.sh --repo <config.repo> --effective "$tmp/eff.json" \
  --repo-settings "$tmp/repo.json" --protection "$tmp/prot.json" \
  --rulesets "$tmp/rules.json" --labels "$tmp/labels.json" \
  --vuln-reporting "$tmp/vuln.json" --fork-approval "$tmp/fork.json"
```

When the profile has a `publicRepos` block, the helper reports a `publicRepos` section: findings only
when the repo is public by profile or live (a private-by-profile repo that is live public gets the
visibility FAIL **and** these findings), one `NOTE` when it is private on both measures, and
`couldn't verify` for any requirement whose read failed or whose `security_and_analysis` field is
absent (GitHub shows it to an admin or security manager only). The fix calls follow the same rule as
every other: printed, never run.

Report its output as findings — each difference a **FAIL**, each `couldn't verify` as exactly that,
each `NOTE` a **PASS** that carries the note's text and is surfaced by name, not folded into a count.
Four things the helper encodes that a hand-rolled diff gets wrong:

- **A read that failed is `couldn't verify`, not a finding.** Protection and rulesets need admin on
  most repos, and GitHub answers "you may not read this" and "this branch has no protection" with
  the same JSON shape — only its not-protected message means the branch is open. Everything else is
  a read that never established the current state: no diff, and no replacement call. A drift report
  that turns a read-only token into six fabricated diffs is worse than no report, and it is the
  failure that gets weekly drift issues muted.
- **Branch protection is replaced by its PUT, not patched.** One consolidated call carrying the whole
  desired state, with the per-key differences listed above it as its reasons. A call that sends only
  the diverging key clears every key it omits — including, on a bad day, the required checks. The body
  is built from the branch **as read**, with the profile's opinions laid over it, so every key the
  profile doesn't name — a locked branch, blocked creations, conversation resolution, push
  restrictions, code-owner review — keeps the value it had. A profile that is silent about a key has
  not asked for it to be switched off. Push restrictions, review bypass allowances and app-pinned
  required checks are **translated** into the shapes the PUT accepts rather than dropped — a warning
  above a call that still loses the thing is a warning read after the paste.
- **A protection value can be a floor.** Keys named in `effective.protectionFloors` are minima: a
  branch stricter than the profile on one is conformant (no finding), and the one PUT carries the
  branch's own value for it. Only a *looser* value is a finding.
- **A diff whose fix would loosen the branch is labelled.** Any difference where applying the
  profile's value would weaken protection — a listed key or not — is reported in its own `LOOSENING`
  section above the call, e.g. `LOOSENS — main enforce_admins true → false (profile value; not a
  floor)`, and so is a required check the PUT would drop. Surface that section verbatim: it is what
  tells the human pasting the call that it makes the branch weaker. Still report-only; the fix for a
  repo that should stay stricter is a floor (or a protection override) in the profile, not the call.
- **The merge queue is a ruleset rule, not a protection key.** `rulesets?includes_parents=true`,
  because an org-level parent ruleset can be what supplies it. The fix is a ruleset `POST`.
  A ruleset can also supply required checks that classic protection doesn't list; a requirement from
  either satisfies this check.
- **Visibility is a declared exception, not drift.** A `repoOverrides` entry may carry `visibility`;
  when the live repo matches it, the helper prints a `NOTE` ("public by override") instead of a
  difference, so the report shows which repos are public by declaration, and every other setting is
  still diffed. A `NOTE` is not counted and does not fail the check. A public repo with **no**
  override is still a **FAIL**, and its finding names two fixes: make the repo private, or declare it
  with a `visibility` override. An override that says public on a repo that is private is also a
  **FAIL**, and it carries **no** `gh api` call: publishing exposes the full history and cannot be
  undone, so the finding names the resolutions in words (publish deliberately, or set the
  override to `"private"`; removing it is enough only where `defaults.private` is true) and the
  doctor never prints the command that flips a repo to public.
- **`protection.requiredReviews.countsBotApproval` is not checked**, because GitHub has no setting
  behind it. It records the fleet's intent for the review skills. Say so in the report rather than
  passing it silently — an unchecked key that reads as a pass is how a report loses its meaning.

Labels: missing ones are a **FAIL** (covered by check 6 too, and named once). **Labels the repo has
and the profile doesn't are not drift** — never report them and never offer to delete one.

### 16. Required-check producers (`--profile` only)

For every name in `effective.requiredChecks`, something must produce a check run by that name.
**A required check with no producer blocks every merge in the repo forever**, and it is invisible
until someone opens a PR and watches it sit there.

```bash
# jobs in the default branch's workflows...
git show "origin/<config.defaultBranch>:.github/workflows/<file>.yml"
# ...and check runs that actually appeared on its latest commit
gh api "repos/<config.repo>/commits/<config.defaultBranch>/check-runs" --paginate --jq '.check_runs[].name'
```

Match on the **check-run name, which is per job and not per workflow**: a job's `name:` if it has
one, else its key under `jobs:`; a matrix job appears once per combination as `<name> (<values>)`; a
job reached through a reusable workflow (`uses:`) reports under the *calling* job's name. A workflow
file called `ci.yml` produces no check called `ci` unless a job in it is called that — this is the
same rule check 13b uses, and the same mistake it exists to catch.

- Produced by a job in a workflow on the default branch → **PASS**.
- Not in any workflow, but present in the check-run list → **PASS**, and say where it came from: a
  matrix combination, or an external app the workflow scan can't see.
- Neither → **FAIL**: "`<name>` is required but nothing produces it — every PR will wait on a check
  that never runs." The fix is to add the workflow **or** to remove the name from the profile, and
  the report should say both, because which one is right isn't doctor's call.
- The default branch has **no runs at all** → the check-run list proves nothing. Report
  **couldn't verify** for the names the workflow scan didn't cover; don't call the repo conformant
  and don't call it broken.
- A name required on the branch that the profile doesn't list is check 15's finding, not this one.

## Report

```text
maintainerd doctor — <repo>   (<config.language>, default branch <config.defaultBranch>)

FAIL (<n>) — skills will break until fixed:
  - labels: `security` missing on GitHub — audit-security's PRs will error.   Fix: /doctor --fix  (or gh label create security)
  - daily-update roster lists `triage-issues`, which isn't installed.          Fix: install it, or drop it from config.dailyUpdate.subSkills

WARN (<n>) — degraded:
  - guidelines/invariants.md is still the bootstrap stub.                       Fix: fill in the repo's load-bearing invariants
  - paths.prTemplate (.github/PULL_REQUEST_TEMPLATE.md) doesn't exist.          Fix: create it, or set the key to null

PASS (<n>): config parses · schema OK · source/tests resolve · commands defined · 4/5 labels present · release: null (continuous-deploy)

Summary: <n> FAIL, <n> WARN — fix the FAILs before relying on the affected skills.
```

If everything passes: `maintainerd doctor — all green. <n> checks passed.` Don't pad a clean run.

### The combined workspace report

With `--workspace`, print the workspace findings first, then a **roll-up line per repo**, then the
per-repo detail for every repo that isn't clean. A clean repo gets its roll-up line and nothing more —
the point of the combined report is that a maintainer can read the first ten lines and know where to
look.

```text
maintainerd doctor --workspace — my-org   (7 repos: 6 cloned, 1 tracked)

Workspace (contract v1):
  FAIL  repos[3].language "typescript-service" isn't in profiles/repo-profile.json
        (known: python-service, typescript-web, shell, none)
  FAIL  app is listed with clone: true but <root>/app isn't a git working tree — not checked
  WARN  site resolves but is archived — fan-out will keep visiting a repo nobody can merge to

Per repo:
  app       — not checked out (see above)
  worker    ✅ all green (11 checks)
  site      ⚠️  1 WARN     invariants.md is still the bootstrap stub
  infra     ❌ 2 FAIL      labels: `security`, `automated` missing on GitHub
  docs-hub  ❌ 1 FAIL      no .claude/maintainerd.json — run /bootstrap there
  toolkit   — skipped (clone: false)

infra — 2 FAIL:
  - labels: `security` missing on GitHub — audit-security's PRs will error.  Fix: /doctor --fix (in infra)
  - labels: `automated` missing on GitHub — every skill that labels unattended work will error.

site — 1 WARN:
  - guidelines/invariants.md is still the bootstrap stub.  Fix: fill in the repo's invariants

Summary: 6 repos checked, 2 clean · 3 FAIL, 1 WARN across the workspace, plus 2 workspace-level FAIL.
```

**A repo that couldn't be checked is never counted as clean.** "6 repos checked" counts the ones the
fan-out actually reached; the unreachable ones are named on their own line. The failure this guards
against is a workspace that reports green because four of its repos were quietly invisible.

Fixes name the repo they belong to, since the maintainer will run them somewhere other than where
they're reading the report.

### The profile report, and the weekly drift issue

Profile findings are reported in the same PASS/WARN/FAIL shape, in their own block, with **the fixing
call under each difference** — that is the deliverable, not a footnote:

```text
Profile: repo-profile.json (v1) — language python-service, override "app"

FAIL (4) — this repo is off the standard:
  - repos/my-org/app allow_merge_commit is true, profile wants false
        gh api --method PATCH "repos/my-org/app" -F allow_merge_commit=false
  - main does not require the check "docker-smoke"
        (see the single protection PUT below — it replaces the whole object)
  - `docs` is required but nothing produces it — every PR will wait on a check that never runs.
        Add the workflow, or drop "docs" from the profile's python-service requiredChecks.
  - .github/PULL_REQUEST_TEMPLATE.md is missing required heading(s): "## AI reviewer"
        Copy references/pr-template.md from the profile's plugin root over the repo's template.

Couldn't verify (1): rulesets — the token lacks admin, so the merge queue is unchecked.
Not checked here: protection.requiredReviews.countsBotApproval — GitHub has no setting behind it.
```

**This report is built to be an issue body.** The cadence it exists for is weekly, one issue per
drifted repo: a scheduled run over a fleet's repo list, one issue per repo with findings titled
`chore: repo standard drift` and labeled `automated`, **updated in place** rather than reopened or
duplicated, and **closed** when the repo conforms. A human pastes the calls; nothing in the loop
applies one. Maintainerd ships the check, not the scheduler — the repo list and the credentials live
with the fleet. The full pattern is in
[`../../references/profile-schema.md`](../../references/profile-schema.md).

## What not to do

- **Don't rewrite the config or guidelines.** doctor diagnoses; `bootstrap` (or the user) fixes.
  The only mutations it performs are creating missing labels and adding the CodeRabbit ignore rule,
  both only with `--fix` + confirmation.
- **Don't merge into an existing `.coderabbit.yaml` unprompted.** Show the proposed change and let
  the user apply it. That file isn't maintainerd's, and its label matchers combine — a blind append
  can silence review on PRs the maintainer wants reviewed.
- **Don't run `config.commands.*` without `--run`.** They have side effects (and can be slow); the
  default check is static.
- **Don't fail on things it can't verify** (schedules) — mark advisory, not FAIL.
- **Don't report PASS for a check it skipped** — if a tool needed to verify something is missing, say
  "couldn't verify", not "OK".
- **Don't raise `coverage.floor`, and don't fall back to an older CI run to find a green one.**
  Raising the floor is a suggestion for the maintainer; reading a stale green run is how a coverage
  regression reports as clean.
- **Don't create labels silently** — always confirm, like `bootstrap`.
- **Don't apply a settings change.** Check 15 prints `gh api` calls; a person runs them. This is not
  a missing feature waiting for a `--fix` flag — settings writes are org configuration with the blast
  radius of a production write, and `new-repo`, run interactively by a human with their own token, is
  where they belong.
- **Don't report a failed read as a difference.** Protection and rulesets need admin on most repos;
  "couldn't verify" is the honest answer and a fabricated diff is how a drift report gets muted.
- **Don't report labels the repo has and the profile doesn't**, and never offer to delete one. The
  profile says what must exist, not what may.
- **Don't fall back to the profile's `defaults` for an unknown language.** It's a FAIL naming the
  known keys — the repo the profile doesn't name is the one that gets missed when it's applied.
- **Don't infer a workspace.** `--workspace` runs off the `workspace` block and nothing else — not
  sibling directories, not `gh repo list <org>`. An inferred list is a list nobody reviewed.
- **Don't let a workspace run report green with repos it never reached.** An unreachable repo is a
  finding of its own; it is never folded into the passing count.
- **Don't read one repo's config while checking another.** Each repo's findings come from its own
  `.claude/maintainerd.json`, or it is reported as not bootstrapped.
