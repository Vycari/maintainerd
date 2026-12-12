# The repo profile contract: one standard, many repos

`.claude/maintainerd.json` describes **one repo**. A **repo profile** describes **the standard every
repo in a fleet is held to** — the merge methods, the branch protection, the labels, the CI shape,
the coverage policy — as one versioned JSON file, so that "our repos are all set up the same way" is
a file rather than a habit.

It is an **argument, never a location**. Maintainerd ships no profile and knows no org: `new-repo`
and `doctor --profile` are handed a path, and everything they apply comes out of it. A fleet keeps
its profile wherever it keeps its own tooling; a [workspace](config-schema.md#workspace-scope-the-workspace-block)
points at it with `workspace.profile`.

Two skills read it, and they split cleanly along the line that matters:

| Skill | What it does with the profile |
| --- | --- |
| [`new-repo`](../skills/new-repo/SKILL.md) | **Applies** it: scaffolds the files, creates the labels, and — interactively, with a human's own token — applies the GitHub settings. |
| [`doctor --profile`](../skills/doctor/SKILL.md) | **Compares** against it: checks 14, 15 and 16. Report-only, forever. It prints the `gh api` call that would fix each difference and never runs one. |

That asymmetry is deliberate and permanent. Branch protection, merge methods and merge queues are
org configuration with the blast radius of a production write, so the write half of the standard
belongs to a person at a keyboard. See **Who applies what** below.

---

## The shape

```jsonc
{
  "profileVersion": 1,             // shape of this file; readers refuse a major they don't know
  "org": "my-org",                 // GitHub org or user the standard covers — informational

  // Fixed org-wide. These keys appear ONLY here: a standard that lets one repo quietly be
  // public, or skip reviews, is not a standard. The one named exception is `visibility`,
  // which a repoOverrides entry may declare — see "Visibility is a declared exception".
  "defaults": {
    "private": true,
    "defaultBranch": "main",
    "merge": { "squash": true, "mergeCommit": false, "rebase": false, "deleteBranchOnMerge": true },
    "mergeQueue": { "enabled": true, "mergeMethod": "squash" },
    "protection": {
      "requiredLinearHistory": true,
      "allowForcePushes": false,
      "allowDeletions": false,
      "strictRequiredChecks": false,          // optional; see "Fields"
      "requiredReviews": { "count": 1, "countsBotApproval": true, "dismissStale": true },
      "enforceAdmins": false
    },
    "labels": ["architecture", "test-quality", "security", "dependencies", "automated"],
    "review": { "bots": ["some-reviewer[bot]"], "approvalThreshold": "approved" },
    "requireIssueForDeferredWork": true,
    "files": { "prTemplate": true, "codeowners": "* @a-maintainer", "greptileRules": true },
    "publicRepos": {                           // optional; requirements that apply only to a public repo
      "secretScanning": true,
      "pushProtection": true,
      "forkPrApproval": "all_external_contributors",
      "files": { "license": true }
    },
    "claudeSettings": {                        // optional; without it, check 14 can't judge settings.json
      "marketplaces": ["my-org/maintainerd"],
      "plugins": ["maintainerd-core@maintainerd", "repo-ops@maintainerd"]
    }
  },

  // Per language. ONLY the six resolvable keys may appear here.
  "languages": {
    "python-service": {
      "requiredChecks": ["ci", "docs"],
      "coverage": { "mode": "ratchet", "target": 70 },
      "commands": {
        "format": "uv run ruff format --check",
        "lint": "uv run ruff check",
        "typecheck": "uv run ty check {source}",
        "test": "uv run pytest",
        "coverage": "uv run pytest --cov --cov-report=json:coverage-summary.json"
      },
      "dependabot": ["pip", "github-actions", "docker"]
    },
    "shell": {
      "requiredChecks": ["ci"],
      "coverage": null,                        // explicit null: a complete exemption
      "commands": { "format": null, "lint": "shellcheck -x $(git ls-files '*.sh')",
                    "typecheck": null, "test": null, "coverage": null },
      "dependabot": ["github-actions", "docker"]
    },
    "none": {                                  // tracked but not built here
      "requiredChecks": [], "coverage": null, "commands": {}, "dependabot": ["github-actions"]
    }
  },

  // Per repo. The pressure-relief valve. The same six keys, same rules, plus `visibility`.
  "repoOverrides": {
    "app":  { "requiredChecks": ["migration-collision"] },   // ADDED to the language's list
    "site": { "coverage": null,
              "commands": { "test": "npm run build && npm run linkcheck", "coverage": null },
              "mergeQueue": { "enabled": false },        // merges by key: only `enabled` changes
              "protection": { "enforceAdmins": true } },  // stricter than the fleet, declared in the open
    "cli":  { "visibility": "public" }                       // a declared exception to defaults.private
  }
}
```

A complete, resolvable example ships alongside this file as
[`example-profile.json`](example-profile.json). It is the fixture the resolution tests run against,
so it is a working profile rather than an illustration.

---

## Resolution: the effective values for one repo

**A repo's effective settings are `defaults`, then its language block, then its override — merged
key by key.** Everything `new-repo` scaffolds and everything `doctor --profile` compares against is
read from that one merged object, never from a layer directly. `profile-resolve.sh` computes it, and
the skills call the script rather than re-implementing the merge in prose.

```bash
plugins/core/scripts/profile-resolve.sh --profile repo-profile.json --repo my-org/site --language typescript-web
```

### The six resolvable keys

Exactly six keys may vary between repos:

| Key | Why it varies |
| --- | --- |
| `requiredChecks` | A repo carries checks nobody else does (a migration-collision guard, an invariants suite). |
| `coverage` | Some repos have nothing under test. |
| `commands` | Format/lint/typecheck/test/coverage are language-shaped. |
| `dependabot` | Ecosystems differ per repo. |
| `mergeQueue` | A repo's deployment shape can make a queue pure latency (a push to the default branch *is* the deploy, with no staging and nothing to parallelize). Object; merges key by key. |
| `protection` | A repo may deliberately differ from the fleet — typically stricter (e.g. it enforces admins). Object; merges key by key, so an override names only the sub-key it changes. |

`mergeQueue` and `protection` must be objects whose known sub-keys are correctly typed, in
`defaults` as much as in a language or repo block
(booleans for the flags, an integer of at least 0 for `requiredReviews.count`, `SQUASH`/`MERGE`/`REBASE`
for `mergeQueue.mergeMethod`) — a string `"false"` is rejected rather than read as true.
`mergeQueue` and `protection` must be objects — there is no `null` exemption for them. Turning the
queue off is `{"mergeQueue": {"enabled": false}}`, which still states the decision in the open. Like
`defaults.mergeQueue.enabled: false` already does, it means *the standard does not require a queue*:
`doctor --profile` does not report a queue the repo keeps anyway, any more than it reports other
settings that are stricter than the profile. An override may also differ in the looser direction;
that is the point of declaring it in the open. Neither
is an exemption from the standard: both are *declared*, in a block a reviewer reads, and that is the
difference between an override and an exemption. `settings-diff.sh` reads both from the effective
object, so an override changes what `doctor --profile` check 15 compares against and what `new-repo`
writes, with no other change.

**A `languages` or `repoOverrides` block containing any other key is an error, not a warning**,
with one exception described below. That is how "fixed org-wide" is mechanized: if `private` were
settable per repo, the profile would document a standard nobody is held to. `profile-resolve.sh`
fails on it, naming the key and the block it appeared in.

**Visibility is a declared exception.** A `repoOverrides` entry, and only a `repoOverrides` entry,
may carry `"visibility": "public"` (or `"private"`, in a fleet whose default is public). It is not
a seventh resolvable key: it has no language form and no `defaults` form, and `private` itself is
still rejected in every block. A repo that is public by accident is drift, and is still reported
as drift. A repo that is public by override is *declared*, in a block a reviewer reads, and that is
the difference between an override and an exemption. The standard still names every public repo;
what it no longer does is force a fleet to choose between a false drift report and no drift
report at all. `doctor --profile` reports such a repo as public by override and diffs every other
setting as usual.

- **Validation.** `visibility` must be the string `"public"` or `"private"` (`"internal"` is not
  accepted: `defaults.private` is a boolean and `settings-diff.sh` reads only the live `private`
  boolean). In a `languages` block or in `defaults` it is an error with its own message. `private`
  in an override stays an error, and the message points at `visibility`.
- **Resolution.** If the override carries `visibility`, `effective.private` is set to
  `visibility == "private"` and `effective.visibility` is kept. Without it, `effective` has no
  `visibility` key. `effective.private` therefore stays the single answer to "should this repo be
  private"; read it from the effective object, never from `defaults.private` directly, which is
  wrong for an overridden repo.
- **Reporting.** `settings-diff.sh` has a fourth severity, `NOTE`, for a repo whose live visibility
  matches its override: `repos/<slug> is public by override (repoOverrides.<key>.visibility)`. A
  `NOTE` is not counted in the summary and does not change the exit status, so a repo with only
  `NOTE` lines is conformant. A live visibility that disagrees with the resolved value is a
  `FAIL`. When the profile wants the repo public and it is private (override or fleet default), the
  `FAIL` names the two resolutions in words and prints **no** `gh api` call: publishing a repo
  exposes its full history and cannot be undone, so it stays a deliberate act outside the tool.
  The profile-side resolution it names is an override of `"private"`, which holds under either
  fleet default; removing a `"public"` override is enough only where `defaults.private` is `true`.
  A public repo with no override stays a `FAIL` with today's `PATCH`, plus a line naming the
  override as the other fix.
- **Upgrade order.** An older `profile-resolve.sh` rejects a profile carrying `visibility`, for
  every repo, with `carries "visibility", which is fixed org-wide`. Upgrade maintainerd in
  every consumer before adding the key to a profile.

### Conditional on visibility: `defaults.publicRepos`

An optional block of requirements that apply only to a repo that is **public**. It is fleet policy:
legal only in `defaults`, and rejected in a `languages` block or a `repoOverrides` entry with the
fixed-org-wide message plus `publicRepos is fleet policy and is legal only in defaults`. A repo's
override declares a fact (`"visibility": "public"`), not a security posture, and a requirement one
repo could switch off is the exemption this schema rules out. A relaxation may be added later as an
optional key without a version bump; the design records why it is not there yet
(`docs/design/public-repo-settings.md` in the maintainerd repo).

- **When it applies.** `settings-diff.sh` applies the block when `effective.private` is `false`
  **or** the live repo's `private` is `false`, so a private-by-profile repo made public by accident
  is held to it too (and also gets the visibility `FAIL`; fixing the visibility clears the second
  set). Private on both measures prints one `NOTE  publicRepos: not applicable (repo is private)`,
  uncounted. Visibility unknown (repo settings not read) is a `SKIP`. The resolver does not decide
  this: it never reads the live repo, and `effective.publicRepos` is just `defaults.publicRepos`.
- **Every key is a requirement or absent, and a requirement never turns a setting off.** `false`
  means no opinion, the same as leaving the key out.
- **Keys.** `secretScanning`, `pushProtection` (`true` needs `secretScanning: true`, a validation
  error otherwise) and `privateVulnerabilityReporting`, all booleans; `forkPrApproval`, one of
  `first_time_contributors_new_to_github`, `first_time_contributors`, `all_external_contributors`,
  loosest to strictest, which is a floor (a stricter repo conforms); and `files.license`,
  `files.securityPolicy`, `files.contributing`, booleans that require the file to exist, never its
  content. An unknown key anywhere in the block is a validation error.
- **Reads.** `repos/{slug}` (`security_and_analysis`, shown to an admin or security manager only),
  `repos/{slug}/private-vulnerability-reporting` (`--vuln-reporting`) and
  `repos/{slug}/actions/permissions/fork-pr-contributor-approval` (`--fork-approval`). An input not
  passed, a failed read, or a missing `security_and_analysis` is `SKIP`, never a pass and never
  "disabled". The `files.*` requirements are not read by `settings-diff.sh`, which prints an
  uncounted `NOTE` saying so; `doctor` checks file existence (check 14).
- **Upgrade order.** An older `profile-resolve.sh` has no allow-list for `defaults`, so it ignores
  the block: a fleet can add it first, and older readers just do not report on it.

`defaults` may also carry the resolvable keys, as the base layer for every language. Most
profiles don't need to; the layer exists so the merge has one rule rather than two.

### The rules, in order

1. **Objects merge key by key, at every depth.** `commands` in an override replaces only the
   sub-keys it names — `{"commands": {"test": "npm run build"}}` leaves `lint` and `format` as the
   language block set them. So does `protection.requiredReviews`.
2. **Arrays and scalars replace wholesale.** `dependabot` and `labels` are values, not merge
   targets: an override's `["npm"]` is the whole list, not an addition. The single exception is
   `requiredChecks`, below.
3. **`null` is a value; absent is not.** An explicit `"coverage": null` in a layer **overrides** the
   layer beneath it and means *exempt*. A `coverage` key simply **missing** from that layer inherits
   whatever the layer beneath it said. This distinction is the whole reason the site repo above can
   be exempt while every other TypeScript repo ratchets, so a resolver that treats missing and null
   alike is wrong in the one case anybody wrote an override for.
4. **`requiredChecks` is additive, and deduplicated.** The effective list is the language's checks
   followed by any override entries not already in it, in that order. `["ci","docs"]` plus an
   override of `["ci","migration-collision"]` is `["ci","docs","migration-collision"]`.
   **There is no way to remove a check with an override**, by design: a standard whose required
   checks can be subtracted per repo is a suggestion. A repo that genuinely shouldn't run a check
   belongs in a different language block, and a `languages` table growing a one-repo entry is the
   honest version of that request.
5. **An unknown language is an error.** A repo whose `language` has no entry in `languages` is a
   hard failure in both skills, naming the value and listing the keys that do exist. Never a silent
   skip and never a fallback to `defaults`: the repo with no profile entry is exactly the repo that
   gets missed when the standard is applied.
6. **Override keys are matched by repo short name, then by full slug.** `repoOverrides` is keyed by
   the repo name — the part of an `owner/name` slug after the `/` — which is also what
   `workspace.repos[].name` holds. A key written as a full `owner/name` slug is also honored and
   **wins** over a short-name key when a profile carries both. Two keys resolving to the same repo
   is a warning worth printing, since one of them is dead weight the author thinks is live.

### Worked example

For `site` (`typescript-web`) in the profile above:

| Effective key | Value | From |
| --- | --- | --- |
| `private` | `true` | `defaults` (an override's `visibility` would replace it) |
| `requiredChecks` | `["ci"]` | language (override adds nothing) |
| `coverage` | `null` | override's explicit `null` beats the language's ratchet |
| `commands.lint` | `npm run lint` | language (override didn't name it) |
| `commands.test` | `npm run build && npm run linkcheck` | override |
| `commands.coverage` | `null` | override — and it would be ignored anyway, since `coverage` is `null` |
| `dependabot` | `["npm", "github-actions"]` | language |

**When `coverage` resolves to `null`, `commands.coverage` is ignored** wherever it came from: the
scaffolded CI workflow omits the coverage step and the gate entirely, `bootstrap` writes no
`coverage.floor`, and `doctor`'s check 13 reports the repo exempt. An exemption is the absence of a
gate, not a floor of zero.

**Dependabot ecosystems need a manifest.** A language block's `dependabot` list is what the repo
*may* use, not what it must have: `doctor` requires an `updates` entry only for an ecosystem whose
manifest exists in the repo (npm: `package.json`; pip/uv: `pyproject.toml` or `requirements*.txt`;
github-actions: `.github/workflows/`) and reports the rest as `n/a (no manifest)`.

---

## Required checks must have a producer

A required status check that nothing produces blocks every merge in the repo forever, and it looks
identical to a correctly configured one until the first PR sits there. So **both** skills verify,
before a check name is written into branch protection or reported as conformant, that something
produces it:

```bash
# a job in a workflow on the default branch...
git show "origin/<defaultBranch>:.github/workflows/<file>.yml"
# ...or a check run that actually appeared on the default branch's latest commit
gh api "repos/<slug>/commits/<defaultBranch>/check-runs" --paginate --jq '.check_runs[].name'
```

The name to match is **the check run's name, which is per job and not per workflow**: a job's `name:`
if it has one, else its key under `jobs:`. A matrix job appears once per combination as
`<name> (<values>)`, and a job reached through a reusable workflow (`uses:`) reports under the
*calling* job's name. A workflow file named `ci.yml` produces no check called `ci` unless a job in it
is called that.

- No matching job **and** no matching check run → **error** in `doctor` (check 16), and `new-repo`
  refuses to write that name into protection.
- A match found only in the check-run list (a matrix combination, an external app like a coverage
  service) → fine, and reported as such, since the workflow scan alone can't see it.
- The check-run list is empty because the default branch has no run yet — a repo `new-repo` just
  created — → **couldn't verify**, not an error. Say so; don't call an empty repo conformant either.

### One scaffolded job, and every other check is the repo's

`new-repo` scaffolds **one** workflow with **one** job, keyed `ci`, running `commands.format`,
`lint`, `typecheck`, `test` and — when `coverage` is non-null — the four coverage-ratchet steps. That
is the only job the profile can honestly produce: `commands` describes exactly one pipeline, so
scaffolding a second job named after a second required check would mean inventing what it runs, and a
required check whose job does nothing is worse than one that doesn't exist.

So an effective check that isn't `ci` — `docs`, an invariants suite, a migration guard — names a
workflow **the repo already carries**. Adding it to a language's `requiredChecks` is a statement that
every repo of that language has that workflow; until one does, this section is what stops the name
from reaching branch protection. If a fleet finds itself wanting a second scaffolded job for every
repo, that is a request for a profile key that doesn't exist yet, not a reason to loosen this.

**Shell repos: `commands.lint` runs from the repo root.** The `shell` language's
`shellcheck -x $(git ls-files '*.sh')` (and the `ci` job that runs it as-is) executes at the root, so
every `# shellcheck source=<path>` directive in the repo must be **root-relative**, not relative to
the file carrying it. A file-relative directive passes a solo `shellcheck -x path/to/file.sh` run but
stops being followed (SC1091) under the profile's invocation.

---

## Fields

### Top level

| Key | Required | Meaning |
| --- | --- | --- |
| `profileVersion` | yes | Integer. The shape of this file. A reader that sees a version above the one it knows **refuses** rather than guessing. Currently `1`. |
| `org` | yes | GitHub org or user. Informational for maintainerd — every repo is addressed by full slug — but it is what a fleet tool uses to build calls the profile doesn't spell out. |
| `defaults` | yes | The fixed, org-wide half of the standard. |
| `languages` | yes | Non-empty object; each value carries only the six resolvable keys. |
| `repoOverrides` | no | Defaults to `{}`. The same six keys as `languages`, plus the optional `visibility` (`"public"` or `"private"`), which is legal here and nowhere else. |

### `defaults`

| Key | Type | Meaning and where it lands |
| --- | --- | --- |
| `private` | bool | `PATCH repos/{slug}` `private`. A single repo may declare an exception with `repoOverrides.<key>.visibility`; this key itself is never settable per repo. |
| `publicRepos` | object, optional | Requirements that apply only to a public repo — see "Conditional on visibility". Absent: nothing changes for any repo. |
| `defaultBranch` | string | The branch protection is applied to, and what `bootstrap` writes as `defaultBranch`. |
| `merge.squash` / `.mergeCommit` / `.rebase` | bool | `allow_squash_merge` / `allow_merge_commit` / `allow_rebase_merge`. |
| `merge.deleteBranchOnMerge` | bool | `delete_branch_on_merge`. |
| `mergeQueue.enabled` | bool | A **ruleset** rule, not a branch-protection key — see **Merge queue lives in a ruleset**. |
| `mergeQueue.mergeMethod` | `SQUASH`\|`MERGE`\|`REBASE`, case-insensitive | The queue's merge method. |
| `mergeQueue.maxEntriesToBuild` | int 1-100, optional | The ruleset's `max_entries_to_build` (build concurrency). Used when `settings-diff` prints the ruleset `POST`, default `5`; an existing ruleset that differs is a finding. Absent: no opinion, nothing is reported. |
| `mergeQueue.checkTimeoutMinutes` | int 1-360, optional | The ruleset's `check_response_timeout_minutes`. Same handling as above, default `60` in the `POST`. |
| `protection.requiredLinearHistory` | bool | `required_linear_history`. |
| `protection.allowForcePushes` | bool | `allow_force_pushes`. |
| `protection.allowDeletions` | bool | `allow_deletions`. |
| `protection.strictRequiredChecks` | bool, optional, default `false` | `required_status_checks.strict` — "branches must be up to date before merging". Default `false` on purpose: with a merge queue enabled, `strict` is both redundant and a good way to make a busy repo unmergeable. |
| `protection.requiredReviews.count` | int ≥ 0 | `required_approving_review_count`. `0` means reviews aren't required. |
| `protection.requiredReviews.dismissStale` | bool | `dismiss_stale_reviews`. |
| `protection.requiredReviews.countsBotApproval` | bool | **No GitHub counterpart** — see **What the profile does not govern**. |
| `protection.enforceAdmins` | bool | `enforce_admins`. |
| `protectionFloors` | array of strings, optional | Protection keys whose profile value is a **minimum**, not an exact value — see **Floors**. A sibling of `protection`, not inside it, so readers that predate it ignore it rather than reject it. |
| `labels` | array of strings | Labels that must exist. Missing ones are a finding; **extra ones are not** — a repo's own labels are its business. |
| `review` | object | Passed through to the repo config's `review` block by `bootstrap` (`bots`, `approvalThreshold`, `scoreSource`, `responderTier`, `impasseRounds`, `sameFileRoundCap` — the schema for them is in [`config-schema.md`](config-schema.md)). Not a GitHub setting. |
| `requireIssueForDeferredWork` | bool | Passed through to `createPr.requireIssueForDeferredWork`. Not a GitHub setting. |
| `files.prTemplate` | bool | `.github/PULL_REQUEST_TEMPLATE.md` must exist. Existence only. |
| `files.greptileRules` | bool | `.greptile/rules.md` must exist. Existence only. |
| `files.claudeMd` | bool, optional | `CLAUDE.md` must exist. Existence only. |
| `files.codeowners` | string \| `null` | `.github/CODEOWNERS` must exist **and contain this line**. The one file whose content the profile owns, because an ownership rule that varies per repo isn't one. |
| `files.prTemplateHeadings` | array of non-empty strings, optional | Headings the PR template must carry, checked as exact lines (e.g. `"## Human overview"`) — no markdown parsing. `doctor --profile` check 14 runs [`pr-template-check.sh`](../scripts/pr-template-check.sh) `--headings`, which names whichever ones are missing. Absent → today's existence-only check, unchanged. `profile-resolve.sh --validate` rejects the key if it's present but not an array, or contains a non-string or empty-string element — a malformed value here is read by *type*, not by presence, downstream, so it fails at the profile rather than being silently treated as no headings to check. See **The one content check** below. |
| `files.prTemplateSource` | non-empty string, optional | Path to the canonical PR template, resolved against **the profile's own plugin root** — see **Resolving `prTemplateSource`** below. `bootstrap` copies this file verbatim when scaffolding a PR template, instead of its built-in minimal one, whenever it resolves. Named in `doctor`'s fix hint for a missing heading, since the fix is a copy, not free text. `profile-resolve.sh --validate` rejects a present-but-non-string or empty-string value — in particular `false`, which `.prTemplateSource // empty` would otherwise read exactly like an absent key. |
| `claudeSettings.marketplaces` | array of strings, optional | Marketplaces `.claude/settings.json` must declare. |
| `claudeSettings.plugins` | array of strings, optional | Plugins it must enable, as `<plugin>@<marketplace>`. |

**Existence-only, and why.** For every file but `CODEOWNERS`, the profile says *that* it exists, not
what is in it. A PR template and a review-rules file are prose the repo's maintainer writes; a
profile that pinned their text would make every repo's improvement a profile edit, and `doctor` would
report a better template as drift. `new-repo` scaffolds a starting version; the repo owns it after
that.

**The one content check** (`files.prTemplateHeadings`). A fleet can standardize the *shape* of a PR
template — e.g. one section for a human reviewer and a denser one for an AI reviewer — while leaving
its prose to each repo, the same way `files.codeowners` standardizes one line without pinning the
rest of `CODEOWNERS`. `prTemplateHeadings` is how: a list of headings, matched as exact lines against
the template `files.prTemplate` already requires exists. It is deliberately not markdown-aware —
`grep -qxF`, not a parser — because a heading is either on its own line verbatim or it isn't, and
that is all the check promises. Neither key names what the headings mean; maintainerd learns that a
list of required lines exists, never what a fleet decided to put in them.

**Resolving `prTemplateSource`**. `prTemplateSource` is always a *relative* path when the profile is
also organized the way every current caller organizes it — a plugin's own skill loading its own
profile with `--profile <path>`, where that path is `<pluginRoot>/references/<name>.json` (the same
layout `${CLAUDE_PLUGIN_ROOT}` resolves) — because then `"references/pr-template.md"` means
`<pluginRoot>/references/pr-template.md`: two directories up from the profile file, then back down
through the given path. That is what lets the canonical template resolve in a standalone clone that
only has the profile-owning plugin installed, not only in an umbrella checkout that happens to have
every repo cloned side by side.

That derivation is **conditional on the layout, not a fact about paths in general** — a profile
loaded from anywhere else has no "two levels up" that means anything. So the rule checks its own
precondition rather than assuming it: `prTemplateSource` resolves against the directory two levels
above the profile file **only when the profile's immediate parent directory is literally named
`references`**; otherwise resolution fails closed; naming the fix (an absolute path, or moving the
profile to that layout) rather than silently deriving a directory nothing guarantees is meaningful.
An absolute `prTemplateSource` (leading `/`) skips derivation entirely and is used as given — the
one shape that works regardless of where the profile lives, and the fix a profile outside the
`references/` layout should reach for.

Both `doctor` and `bootstrap` call the same script for this rather than each carrying its own copy
of the rule — [`../scripts/pr-template-check.sh`](../scripts/pr-template-check.sh) `--resolve-source`
— for the reason `profile-resolve.sh` exists at all: two prose copies of a resolution rule are two
resolution rules. A source path that doesn't resolve (wrong layout, or the profile names a file that
doesn't exist) is reported, never silently swallowed — `bootstrap` falls through to its built-in
template and says why; `doctor` reports it as its own finding, since a `prTemplateSource` nothing can
copy is exactly as broken as a missing heading.

### `claudeSettings` is optional, and its absence is reported

A profile with no `claudeSettings` block gets no verdict on `.claude/settings.json` from check 14 —
it reports "not specified by the profile" rather than inventing an expected plugin set. Maintainerd
has no way to know which plugins a fleet installs, and a check that guesses would flag every repo.

---

## Merge queue lives in a ruleset

The classic branch-protection API (`repos/{slug}/branches/{branch}/protection`) has no merge-queue
key. Merge queues are configured as a **ruleset rule** (`"type": "merge_queue"`) or from the UI, so:

- **Reading:** `gh api "repos/{slug}/rulesets?includes_parents=true"`, then each ruleset by id, and
  look for an active `merge_queue` rule whose ruleset targets the default branch. An org-level parent
  ruleset can supply it, which is why `includes_parents=true` is not optional.
- **Reporting:** `mergeQueue.enabled: true` with no such rule is a finding whose fix is a ruleset
  `POST`, not a protection `PUT`.
- **Reading it can require admin.** When the rulesets read fails with a permissions error, that is
  **couldn't verify**, not a finding. A drift report that turns "your token is read-only" into six
  fabricated diffs is worse than no report.

The same caveat applies to required status checks: a ruleset can require checks that classic
protection doesn't list. Check 15 reads both and treats a requirement from either as satisfied.

---

## Branch protection is replaced, never patched

`PUT /repos/{slug}/branches/{branch}/protection` **replaces the whole object**. Every key absent from
the body is cleared, so a call that "fixes" one diverging key by sending only that key silently
switches off everything else the branch had.

So when check 15 finds *any* protection difference, the fix it prints is **one call carrying the
complete desired protection**, not one call per difference:

```bash
gh api --method PUT "repos/my-org/app/branches/main/protection" --input - <<'JSON'
{
  "required_status_checks": { "strict": false, "contexts": ["ci", "docs"] },
  "enforce_admins": false,
  "required_pull_request_reviews": { "required_approving_review_count": 1, "dismiss_stale_reviews": true },
  "restrictions": null,
  "required_linear_history": true,
  "allow_force_pushes": false,
  "allow_deletions": false
}
JSON
```

The per-key differences are still listed individually — that is what a human reads — but they are
listed as *reasons for the one call*, with the current value beside the wanted one. Repo-level
settings (`PATCH repos/{slug}`) genuinely are a patch, so those are printed per key.

**The body is built from the branch as it is, with the profile's opinions laid over it.** The
profile governs seven keys; branch protection has more. Every key the profile does *not* name — a
locked branch, blocked creations, required conversation resolution, fork syncing, push restrictions,
code-owner review, last-push approval — keeps the value the branch already had, so that fixing a
merge method never quietly switches off a safeguard.

Three consequences worth stating, because each is a case where the obvious implementation is wrong:

- **A profile that is silent about a key has not asked for it to be off.** Silence inherits; only an
  explicit value in the profile changes anything. (Written out rather than reached with jq's `//`,
  which treats `false` as empty and would promote every disabled setting to the fallback.)
- **`requiredReviews.count: 0` is a statement about approvals, not about the object they live in.**
  Code-owner review, last-push approval and the bypass allowances share
  `required_pull_request_reviews` with the approval count, and a body that nulls the whole object to
  express "no approvals required" switches those off too.
- **The values whose GET shape differs from their PUT shape are translated, not dropped.** Three
  keys are actor lists — push restrictions, dismissal restrictions and review bypass allowances —
  and all three come back as user/team/app objects and go out as logins and slugs. That covers
  `required_pull_request_reviews` completely: all six of its fields are carried, the two the profile
  has an opinion on and the four it does not. App-pinned required checks come back as `checks[{context, app_id}]`, a shape the PUT
  accepts alongside the deprecated-but-still-required `contexts` list, so both are sent and each pin
  is carried across — an unpinned check omitting `app_id` entirely, since the request schema takes an
  optional integer there and `null` is the response's spelling. A warning printed above a call that
  still loses the thing is a warning read after the paste.

### Floors

`defaults.protection.*` is otherwise an exact value, so a profile saying `enforceAdmins: false`
would generate a PUT that switches `enforce_admins` **off** on a repo that has it on deliberately.
For keys where stricter is always acceptable, the value is a floor instead:

```jsonc
"defaults": {
  "protection": { "enforceAdmins": false, … },
  "protectionFloors": ["enforceAdmins"]      // these values are minima, not exact values
}
```

Entries name profile-side protection keys, dotted for nested ones. For a listed key, a branch whose
value is **stricter** is conformant — no finding, and the PUT carries the branch's existing value —
while a **looser** one is still a finding. Which direction is stricter is a fixed table, not
inferred from the value's type:

| Key | Stricter is |
| --- | --- |
| `requiredLinearHistory`, `enforceAdmins`, `strictRequiredChecks`, `requiredReviews.dismissStale` | `true` |
| `allowForcePushes`, `allowDeletions` | `false` |
| `requiredReviews.count` | the larger number |

Only those keys may be listed (`profile-resolve.sh --validate` rejects any other, including
`requiredReviews.countsBotApproval`, which has no GitHub setting). Nothing is a floor unless listed:
more required approvals in a one-maintainer org is a deadlock rather than a tightening, so a profile
opts in per key. `protectionFloors` is fixed org-wide like the rest of `defaults`; it is additive and
optional and does not bump `profileVersion`. `new-repo` has no existing branch to be stricter, so it
applies the profile's value.

**Loosening is labelled.** Whether or not a key is a floor, any difference whose fix would make the
branch *less* protected — `enforce_admins true → false` on a key that is not a floor, a required
check the PUT would drop — is reported in its own `LOOSENING` section above the call:

```text
LOOSENING — applying the call below would make the branch LESS protected here:
  LOOSENS — main enforce_admins true → false (profile value; not a floor)
```

Without the label a weakening diff reads exactly like a tightening one, and the workflow is a human
pasting the call. The report is still report-only.

The one widening nothing can avoid is a check the **profile adds** to a branch whose existing checks
are app-pinned: there is no pin to carry across, so any app could satisfy it. That is one warning
naming the added checks, and it is the only protection warning left.

**And a failed read is not an unprotected branch.** GitHub answers both with a JSON object carrying
`message`, and only its not-protected message means the branch is open. A permissions error, a 404
on the repo, a rate limit — each of those means the current state was never established, so the diff
reports `couldn't verify` and prints **no** replacement call. A PUT computed from a read that failed
is a guess with the blast radius of a write.

---

## What the profile does not govern

- **`protection.requiredReviews.countsBotApproval` has no GitHub setting behind it.** GitHub has no
  toggle for "a bot's approval satisfies the review requirement". The key records the fleet's
  intent for the maintainerd review skills (`review.approvalThreshold` and the `address-review`
  loop), and check 15 **explicitly skips it** rather than diffing it against something invented.
  It is listed in the report's "not checked here" line so its absence isn't read as a pass.
- **Repo content beyond existence** — see above.
- **Labels a repo has and the profile doesn't.** Not drift.
- **Anything in the repo's own `.claude/maintainerd.json` that the profile has no opinion on.** The
  profile seeds `bootstrap`; it does not own the file afterwards.

---

## Who applies what

| | Files in the repo | Labels | GitHub settings |
| --- | --- | --- | --- |
| `new-repo` (interactive, human's token) | writes | creates, on confirmation | applies, on confirmation, after showing every call |
| `new-repo` (non-interactive) | **refuses the whole run** | — | — |
| `doctor --profile` | reports | reports | reports, with the fixing call |

`doctor --profile` never mutates GitHub — not with `--fix`, not with a flag that doesn't exist yet.
`--fix` remains what it already was: offering to create missing labels, the one mutation `bootstrap`
also offers. Settings live outside that boundary permanently.

---

## Versioning

`profileVersion` follows the same rules as `workspace.contractVersion`
([`config-schema.md`](config-schema.md#the-versioned-contract)):

- Adding an **optional** key — to `defaults`, to a language block, to an entry — does **not** bump it.
- Removing a key, renaming one, making an optional key required, or changing what a key means
  **does**.
- A reader seeing a version above the one it knows **refuses to read the file**. Guessing at a shape
  is how a standard gets applied wrong to every repo at once.

**Version 1 guarantees:** `profileVersion`, `org`, `defaults` and `languages` are present;
`languages` is a non-empty object; `languages` values carry only the six resolvable keys
(`requiredChecks`, `coverage`, `commands`, `dependabot`, `mergeQueue`, `protection`) and
`repoOverrides` values carry those six plus the optional `visibility`; `coverage` is either `null` or an object
with `mode: "ratchet"`; `requiredChecks` is an array of strings; `defaults.publicRepos`, when present, is an
object of the keys above and appears nowhere else.

---

## The helpers

All three are bash 3.2 + `jq`, no other dependency, and all fail closed.

| Script | What it does |
| --- | --- |
| [`../scripts/profile-resolve.sh`](../scripts/profile-resolve.sh) | Validates the profile's shape, then prints one repo's effective settings as JSON. `--validate` checks the file alone. Every rule above lives here rather than in prose the two skills would drift on. |
| [`../scripts/settings-diff.sh`](../scripts/settings-diff.sh) | Diffs the effective settings against `gh api` output the caller has already captured, and prints each difference with the exact call that fixes it. It reads files, never the network, so the same diff can be dry-run, tested, and reviewed before anything is applied. |
| [`../scripts/pr-template-check.sh`](../scripts/pr-template-check.sh) | `--headings`: checks `effective.files.prTemplateHeadings` against a template file, naming whichever headings are missing. `--resolve-source`: resolves `effective.files.prTemplateSource` per **Resolving `prTemplateSource`** above, or fails closed with the reason. Both `doctor` and `bootstrap` call it rather than carrying their own copy of either rule. |

Unlike the coverage scripts, these are **not vendored into consuming repos**: they run inside a
skill, where the plugin is installed, and never in the consuming repo's CI.

---

## The intended consumer: a weekly drift issue

A standard nobody measures is a document. The cadence these checks are built for is **weekly, one
issue per drifted repo**:

- A scheduled job runs `doctor --profile` once per repo in the fleet's repo list.
- A repo with findings gets **one** issue, titled `chore: repo standard drift`, labeled `automated`,
  whose body is the report: every difference with the `gh api` call that fixes it.
- **The issue is updated in place, not reopened or duplicated.** One issue per repo, edited each
  week — the same discipline a review bot uses on its comment. Search for the open issue by title
  and label before opening one.
- When the repo conforms, the issue is **closed**, with the run that found it clean.
- A human pastes the calls. Nothing in the loop applies a settings change.

Maintainerd ships the check, not the scheduler. Wiring it to a cron — a scheduled Claude Code
routine, a fleet-automation job, a CI workflow — is the fleet's, because that is where the repo list
and the credentials live.
