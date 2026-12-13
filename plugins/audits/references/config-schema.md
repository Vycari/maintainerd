<!-- GENERATED COPY — DO NOT EDIT.
     Canonical source: plugins/core/references/config-schema.md
     Vendored here because cross-plugin relative links do not resolve in an installed
     marketplace layout. Edit the canonical, then run scripts/sync-references.sh. -->

# The repo config contract: `.claude/maintainerd.json`

Every Maintainerd skill is **repo-agnostic**. The repo-specific details — slug, branch,
language, paths, commands, label names, caps — live in a config file the consuming repo checks
in. This document is the canonical schema. The `bootstrap` skill generates the file; the other
skills read it.

There are two halves to the contract:

1. **`.claude/maintainerd.json`** — structured scalars (this document).
2. **`.claude/guidelines/*.md`** — free-form repo rules the skills read as prose (see
   [Guidelines files](#guidelines-files)).

---

## The "read your repo config" preamble

Every skill in this toolkit starts the same way. When a skill says *"load the repo config (see
config-schema.md)"*, it means exactly this:

1. Read `.claude/maintainerd.json` from the repo root.
2. If it does not exist, **stop** and tell the user:
   > This repo has no `.claude/maintainerd.json`. Run `/bootstrap` to generate it, then re-run me.
   Do not guess values or hardcode another repo's settings.
3. Read only the keys the skill needs. Treat a `null` command as *"this repo has no such step —
   skip it"* (e.g. a Python repo has `commands.build: null`; don't invent a build step).
4. For any key a skill needs that is **absent** (older config, optional section), fall back to the
   documented default below and mention the fallback in your run report so the user can add it.
5. When a skill needs repo-specific *rules* (coding standards, test conventions, invariants),
   read the markdown file named in `guidelines.*` rather than relying on built-in assumptions.

Read with whatever is convenient — the `Read` tool, or `jq` for a single value, e.g.
`jq -r '.defaultBranch' .claude/maintainerd.json`.

---

## Full schema

```jsonc
{
  // ── Identity ────────────────────────────────────────────────────────────
  "repo": "owner/name",            // GitHub slug, e.g. "Vycari/pepper". Used in every `gh ... --repo`.
  "defaultBranch": "main",         // Branch PRs target and audits check out. "main" | "master" | ...
  "language": "python",            // Open string; "python" | "typescript" get dedicated audit rules, any other
                                   // value must resolve against the profile in use and gets generic audit rules.

  // ── Commands ────────────────────────────────────────────────────────────
  // The shell commands a skill runs for pre-flight gates. null = step not applicable; skip it.
  "commands": {
    "format":   "uv run ruff format --check",   // formatting check (non-mutating)
    "lint":     "uv run ruff check",            // linter; null if folded into format
    "build":    null,                           // e.g. "npm run build"; null for interpreted repos
    "test":     "uv run pytest",                // the test suite
    "coverage": "uv run pytest --cov --cov-report=json", // optional; used by audit-tests
    "typecheck": null,                          // e.g. "npm run typecheck:test"; null if covered elsewhere
    "migrationGraph": "uv run python scripts/check_migrations.py" // optional; exits non-zero when the migration chain is broken. null/absent = no migrations, renumber-migration is inert
  },

  // ── Coverage ratchet (optional; ABSENT = not yet adopted, never "no floor") ──
  // Written by `bootstrap --adopt`, read by the CI gate and by doctor's check 13.
  "coverage": {
    "floor":       78,         // whole percent of LINE coverage CI must not drop below. Ratchet: may rise, never fall.
    "floorCommit": "9f2c1ab",  // the default-branch commit the floor was measured on, so the number is traceable
    "workflow":    "ci.yml",   // optional; workflow filename under .github/workflows/ that runs the ratchet and uploads `coverage`. Default: "ci.yml"
    "cadence":     "required"  // optional; "required" (default: required check on merges/pushes) or "scheduled" (cron `schedule:` workflow on the default branch)
  },

  // ── Paths ───────────────────────────────────────────────────────────────
  "paths": {
    "source":       "src/pepper/",              // root of source the audits sweep
    "tests":        "tests/",                    // root of the test tree
                                                 // null when the repo has no tests AND coverage is null (exempt)
    "designDocs":   ["planning/"],               // design/architecture docs (audit-design-docs)
    "productDocs":  ["docs/", "README.md", "AGENTS.md"], // user-facing docs (audit-product-docs)
    "changelogDir": "planning/changelog/",       // where daily-changelog writes YYYY-MM-DD.md
    "researchRadarDir": "planning/research-radar/", // where research-radar writes its digests
    "changelogRadarDir": "planning/changelog-radar/", // where changelog-radar keeps state
    "prTemplate":   ".github/PULL_REQUEST_TEMPLATE.md", // PR body template create-pr enforces; null = repo uses no template
    "skillsDir":    ".claude/skills/",           // local skill scaffolding dir; pre-flight clean-tree exception
    "migrations":   "migrations/versions/"       // migration files directory; required when commands.migrationGraph is set
  },

  // ── Guidelines (free-form rule files; see below) ─────────────────────────
  "guidelines": {
    "coding":     ".claude/guidelines/coding.md",
    "testing":    ".claude/guidelines/testing.md",
    "invariants": ".claude/guidelines/invariants.md",
    "release":    ".claude/guidelines/release.md"  // optional; repo-specific release gates + caveats (read by `release`)
  },

  // ── GitHub labels ────────────────────────────────────────────────────────
  "labels": {
    "architecture": "architecture",  // applied to audit-architecture PRs/issues
    "testQuality":   "test-quality", // applied to audit-tests PRs/issues
    "security":      "security",     // applied to audit-security PRs/issues
    "dependencies":  "dependencies", // applied to audit-deps PRs/issues
    "automated":     "automated"     // applied to anything a skill opens unattended
  },

  // ── Per-run caps for the audits (keep review load sustainable) ───────────
  "audits": {
    "enabled":    false, // opt-in: true = this repo's audits are scheduled to run unattended. A
                       // roster signal for whatever schedules them, like autoDev.enabled; the
                       // block's presence alone says nothing. Default false if absent.
    "prCap":      3,   // audit-architecture: max PRs opened per run
    "issueCap":   5,   // audit-architecture: max issues filed per run
    "testPrCap":  2,   // audit-tests: max PRs per run
    "testIssueCap": 2, // audit-tests: max issues per run
    "securityPrCap":    3, // audit-security: max PRs per run
    "securityIssueCap": 5, // audit-security: max issues per run (Critical/High over cap still reported)
    "depsPrCap":    3, // audit-deps: max PRs per run (a batched routine-bump PR counts as one)
    "depsIssueCap": 5, // audit-deps: max issues per run

    // OPTIONAL extra label names applied to every PR (not issue) any audit opens, alongside the
    // audit's own category label and labels.automated, wherever those are applied (create, the
    // follow-up `gh pr edit`, the REST fallback). Use it for a label that hands the PR to
    // downstream automation, e.g. ["foreman:watch"] so a response loop answers its review.
    // Each must already exist; the audits check once per run, drop a missing one and report it,
    // and never create labels (audits plugin: references/extra-pr-labels.md). Default [] if absent.
    "extraPrLabels": [],

    // audit-architecture: oversized-file line-count threshold, shared across every language
    // block (Python, TypeScript, and the language-generic fallback). Raise it on a repo with
    // many large-but-legitimate files rather than let the category flag dozens of files and
    // find nothing worth a PR. Per-file-type bumps (a models/router file, a main entry file)
    // stay relative to this number — see references/language-detection.md in the audits plugin.
    "oversizedLines": 500,

    // Pattern promotion (audit-architecture/-tests/-security): when the same specific
    // pattern has been fixed/filed this many times within the lookback window, the audit
    // files ONE human-gated issue proposing it become a guideline rule. See the audits
    // plugin's references/pattern-promotion.md. Both optional; defaults shown.
    "promoteThreshold":    3,  // recurrences (incl. this run) before a promotion is proposed
    "promoteLookbackDays": 90  // how far back to count prior actioned instances
  },

  // ── Model tiers (optional) — bind tier labels to model ids for scheduled routines ──
  // Absent, or a tier set to "inherit" → no override (use the routine/session model).
  // See this plugin's references/model-tiers.md for which routine wants which tier.
  "models": {
    "fast":    "claude-haiku-4-5",  // mechanical, high-volume, low-judgment (e.g. audit-deps)
    "capable": "claude-opus-4-8",   // judgment, code generation, security (e.g. auto-dev, audit-security)
    "default": "inherit"            // fallback when a skill names no tier
  },

  // ── daily-update meta-skill ──────────────────────────────────────────────
  "dailyUpdate": {
    "subSkills":    ["daily-changelog", "audit-product-docs"], // roster; ONLY list installed skills
    "branchPrefix": "daily-update-",
    "commitSubject": "chore(daily): {date} daily update"       // {date} -> YYYY-MM-DD
  },

  // ── auto-dev pipeline ─────────────────────────────────────────────────────
  "autoDev": {
    "enabled":      true,
    "branchPrefix": "auto/issue-",
    "marker":       "<!-- auto-dev -->",  // HTML comment stamped on bot comments so the pipeline recognizes its own
    "stateLabels": {
      "needsInfo":  "auto:needs-info",
      "planned":    "auto:planned",
      "ready":      "auto:ready",
      "inProgress": "auto:in-progress",
      "parked":     "auto:parked",
      "skip":       "auto:skip"
    },
    "excludedLabels": ["epic", "question", "wontfix", "duplicate", "invalid"], // never auto-build these
    "digestBodyMarkers": ["<!-- auto-dev-shadow-digest ", "<!-- auto-dev-digest "], // an open issue whose body STARTS with one of these (non-empty strings; empty ones are ignored) is a planner's rolling digest, not work: the tick never triages it. Default as shown if absent.
    "openPrsAsDraft": true,
    "prLabel":        "auto:pr",  // applied to every PR the pipeline opens, so external tooling (e.g. CodeRabbit) can treat automated PRs specially. Distinct from labels.automated (which the audits also use). Must already exist; bootstrap creates it.
    "extraPrLabels":  [],         // OPTIONAL extra label names (e.g. ["team:triage"]) applied to every PR the pipeline opens, alongside prLabel, everywhere prLabel is applied (create, re-stamp, REST fallbacks). Each must already exist; bootstrap creates them. For routing/ownership labels that do NOT gate review. Default [] if absent.
    "fallbackReviewMinutes": 60,  // how long a ready, CI-green automated PR may sit with zero review activity before auto-dev posts a fallback self-review (CodeRabbit normally reviews within minutes; past this, assume it's rate-limited). Default 60 if absent.
    "maxPrsInFlight": 1,          // how many automated PRs may be open at once. 1 = classic single-PR pipeline (an open PR blocks new builds until it merges). >1 lets the queue drain into several built-but-unmerged PRs awaiting review. Never merges/closes anything. Default 1 if absent.
    "closedSweepDays": 14,         // window for the per-tick sweep that removes a stale In-progress label from recently CLOSED issues (reconcile otherwise reads open issues only). Default 14 if absent.
    "closedSweepMax": 20,          // cap on issues cleaned per tick by that sweep (one REST page). 0 turns the sweep off (no request is sent). Default 20 if absent.
    "orphanReclaimMinutes": 90,    // min age of a PR-less in-progress issue before a tick treats it as a crashed build (and rebuilds) rather than one running concurrently in an overlapping tick (and leaves it alone). Default 90 if absent.
    "maintainers":         []      // OPTIONAL extra logins whose comments count as decisions/approvals. Default: a commenter is a maintainer iff their repo permission is admin/maintain/write (`gh api repos/<repo>/collaborators/<login>/permission`). List logins here only where the token can't read that (the call 403s/404s). Never a way to widen who decides beyond people you'd give write access.
  },

  // ── deps-flow (the `dependabot` skill) — the ONE skill that merges ─────────
  // Absent, or `enabled` not true, = disabled. There is no permissive default here:
  // merge authority is granted explicitly or not at all.
  "depsFlow": {
    "enabled":         false,                  // explicit opt-in to letting the skill merge in this repo
    "botLogins":       ["dependabot[bot]"],    // whose PRs it may act on; add "renovate[bot]" if applicable
    "marker":          "<!-- deps-flow -->",   // HTML comment stamped on its own comments/issues
    "autoMergeSemver": ["patch", "minor"],     // bump levels eligible for auto-merge; anything else is held for the human
    "holdPackages":    [],                     // package names (exact or *-globbed) never auto-merged at any level
    "mergeMethod":     "squash",               // "squash" | "merge" | "rebase" — must be allowed by the repo's settings, and must name the merge queue's own merge_method (compared case-insensitively) where the target branch has a merge-queue rule
    "requireApproval": false,                  // true = also require reviewDecision == APPROVED, not just "nothing blocking"
    "maxMergesPerRun": 5,                      // hard cap on merges per invocation (drain mode included)
    "rebaseNudgeMinutes": 30,                  // how long a stale PR sits before a single `@dependabot rebase` nudge
    "blockedLabel":    "deps:blocked",         // applied to a PR whose failure was diagnosed + filed; future runs skip it
    "drainPollMinutes": 5,                     // pause between passes in `/dependabot drain`
    "drainMaxMinutes":  90                     // wall-clock ceiling on a drain run
  },

  // ── research-radar ─────────────────────────────────────────────────────────
  "researchRadar": {
    "themes":        "derive",  // "derive" (infer from repo) | ["explicit", "theme", "list"]
    "categories":    ["cs.AI", "cs.CL", "cs.HC", "cs.MA"], // arXiv categories the prefilter keeps
    "interestsFile": "planning/research-radar/interests.md", // optional; default <researchRadarDir>/interests.md
    "userAgent":     "research-radar/1.0 (mailto:you@example.com)" // arXiv API courtesy UA
  },

  // ── changelog-radar (optional) ───────────────────────────────────────────
  // Absent → defaults to the GitHub Changelog feed.
  "changelogRadar": {
    "feed":      "https://github.blog/changelog/feed/", // custom RSS/Atom changelog feed URL
    "interests": ["actions", "runner"] // explicit extra interest keywords
  },

  // ── auto-merge gate (optional; read by an external merge gate, not by a maintainerd skill) ──
  // TOP-LEVEL, not under `autoDev`: it governs any maintainer-authored PR, not only the auto-dev
  // pipeline's. Absent, or `enabled` anything other than `true` = off. Every key below is optional
  // and every default is the conservative one: a repo that merely HAS this block merges nothing.
  "autoMerge": {
    "enabled":       false,        // explicit opt-in; must be read from the default branch, never a PR head
    "maintainers":   [],           // logins whose PRs may be merged; [] = merge nothing. Humans only: a bot login never matches
    "settleMinutes": 30,           // minutes the review verdict must hold, unchanged, on the PR's head before it counts
    "vetoLabel":     "auto:no-merge", // a person applies it to hold a PR out of the gate; a hard exclude
    "maxChangedFiles": 20,         // PRs touching more files are held
    "maxChangedLines": 400,        // PRs changing more lines (additions + deletions) are held
    "naPattern":     "(?i)\\bn/?a\\b|not applicable|done", // regex: an unchecked "Human required" item whose text matches is treated as done
    "humanActionPhrases": [],      // regexes; [] = the gate's built-in list. A PR body matching one needs a person
    "toolMarkers":   null,         // single-line markers the gate ignores as tool output; null/absent = the gate's built-in list, [] = none
    "paths": {
      "allowTests":  true,         // diffs touching only the tests tree
      "allowDocs":   false,        // diffs touching only docs / markdown
      "allowSrc":    false,        // ordinary source changes
      "allowDependencyManifests": false, // lockfiles and dependency manifests (they have their own flow)
      "allowlist":   null          // globs; when set (even []) ONLY matching diffs are eligible; null = unset
    }
  },

  // ── create-pr gates (optional) ───────────────────────────────────────────
  // Absent → the whole block defaults, which is today's behavior: no extra gate.
  "createPr": {
    // false (default) = no deferred-work gate. true = `create-pr` refuses to open a PR whose
    // body or branch commit messages promise follow-up work without naming an issue, and
    // `address-review` holds a review reply that does the same. An explicit
    // `<!-- no-deferred-work -->` marker in the body bypasses the gate for that PR.
    "requireIssueForDeferredWork": false,

    // false (default) = repo-ops' `merge-guard` hook warns whenever a Bash command runs `gh pr
    // merge` or the equivalent merge API/GraphQL call ("agents never merge"). true = the repo has
    // deliberately delegated merging to agents and the hook stays silent. Advisory either way:
    // the hook never denies.
    "agentsMayMerge": false
  },

  // ── review feedback (address-review) ─────────────────────────────────────────
  "review": {
    // Automated-reviewer logins to recognize. Humans need no listing — any reviewer
    // who isn't the PR author is treated as a human reviewer. Optional; defaults to these two.
    "bots": ["coderabbitai[bot]", "gemini-code-assist[bot]"],

    // Review policy. All optional; the defaults below are the pre-policy behavior.
    "approvalThreshold": "approved", // what "done" means. "approved" = reviewDecision == APPROVED.
                                     // A "<n>/<m>" string (e.g. "5/5") makes the SCORE the gate
                                     // instead: it must be found, be for the current head, and be
                                     // at or above <n>. A score that can't be found is a halt,
                                     // never a pass.
    "scoreSource":       null,       // optional hint: "body" | "comment" | "review" — where the
                                     // scoring bot publishes in this repo, which pins the rung
                                     // address-review tries first. null/absent = search all three
                                     // in that order.
    "responderTier":     null,       // models.* tier the response loop wants ("fast" | "capable" | ...);
                                     // null = inherit whatever model the session/routine already runs.
    "impasseRounds":     2,          // rounds on one disputed finding before the loop halts + escalates
    "sameFileRoundCap":  3,          // consecutive rounds rewriting the same file before the loop halts,
                                     // whether or not it agrees with each finding
    "waitTimeoutMinutes": 20,        // hard deadline for repo-ops' wait-for-review / wait-for-checks;
                                     // they print `timeout` rather than ever "still waiting"
    "checkName":         null,       // optional. Name of a check run carrying the reviewer's verdict
                                     // (rung 0 of repo-ops' wait-for-review). Requires checkApp.
    "checkApp":          null,       // optional. Slug of the GitHub App that must have created that
                                     // check run — a run is never trusted by name alone.
    "blockMarker":       "<!-- greptile_comment -->", // opening marker of the PR-description score block
    "skipLabel":         null        // optional. A label that marks a PR as exempt from automated
                                     // review (a prose/config-only change). null/absent = no such
                                     // label in this repo. Read by the repo-ops `skip-label-race-guard`
                                     // hook, which warns when `gh pr create` carries this label
                                     // without `--draft` — the bot schedules its review on the open
                                     // event, before a label applied in the same command lands.
                                     // address-review treats a non-draft PR carrying it, with no
                                     // score found, as done once checks pass.
    "mechanicalCommits": [],         // optional. Verified mechanical bot commits that do not make a
                                     // passing score stale; see the key's entry below. Absent/empty
                                     // = any commit after the scored sha is stale.
    "replyNamesCommit":  false,      // opt-in. true = the repo-ops `review-reply-postcondition` hook
                                     // requires a review reply that claims a fix to name a commit
                                     // reachable from HEAD. false/absent = the hook says nothing.

    // First-line review (two-stage address-review). Everything below is inert until "mode" is
    // "first-line": absent or any other value = the single-stage loop above, unchanged.
    "mode":              null,       // "first-line" = a first-line reviewer answers first, then ONE final
                                     // scored review (review.bots / approvalThreshold). null/absent = off.
    "rereviewCommand":   "@greptileai review", // the final reviewer's re-review mention. In first-line the
                                     // first-line reviewer or a human posts it; address-review never does.
    "onOpen":            true,       // read by the first-line reviewer's dispatcher, not by any skill here
    "pushCooldownMinutes": 5,        // likewise (dispatcher). Documented so the config has one home.
    "firstLine": {                   // read only when mode == "first-line"
      "bots":               ["vycari-review[bot]"], // first-line reviewer logins (threads to answer)
      "checkName":          "Vycari Review",        // its check run; carries the verdict JSON
      "checkApp":           "vycari-review",        // slug of the App that must own that check run
      "maxRounds":          3,       // first-line rounds on a PR before the reviewer hands off anyway
      "unavailableMinutes": 45,      // how long a due round may stay unconcluded before "unavailable"
      "disputePrefix":      "Disputed:" // a reply starting with this is a dispute of a P0/P1 finding
    }
  },

  // ── release (the `release` skill) — null/omitted = repo ships continuously, no versioned release ──
  "release": {
    "versionCommand":   "npm version {level}", // {level} -> patch|minor|major; null = tag manually
    "versionPushesTag": true,                   // true if that command also commits+tags+pushes (e.g. npm postversion)
    "notesFile":        "src/release-notes.json", // changelog/notes file to update; null = GitHub-release notes only
    "readmeSection":    "What's New",           // a README heading to keep in sync; null = skip
    "githubRelease":    true                     // create/publish a GitHub release from the tag
  },

  // ── deploy (optional) — where THIS repo's `GET /versionz` build-report endpoint lives, so an
  // agent can answer "is my PR deployed?" by fetching it instead of ssh/docker inspect.
  // null/omitted = no deployed-state check for this repo — the honest answer is "can't check,"
  // never a silent fallback to a shell on the host. See references/deployed-check.md (repo-ops).
  "deploy": {
    "versionz": "https://{prodHost}:8443/versionz" // URL template for GET /versionz, whose
                                                    // contract is {"service","commit","short",
                                                    // "image_tag","built_at","alembic_head",
                                                    // "db_revision"}. `{prodHost}` is a literal
                                                    // placeholder resolved from the user-level
                                                    // config's `deploy.prodHost` (see "User-level
                                                    // config" below) — never hardcode a real
                                                    // hostname here; this file is checked in. A
                                                    // loopback URL (e.g.
                                                    // "http://127.0.0.1:8002/versionz") is a valid
                                                    // value too and marks the endpoint host-only:
                                                    // reachable only from a shell on the host
                                                    // itself, never from a workspace session.
  },

  // ── journal (optional) — maps THIS repo to its project in the user's vault (used by `worklog`) ──
  // The vault itself is user-scoped and lives in the user-level config (see "User-level config" below).
  "journal": {
    "project":  "my-project",                              // project folder name under the vault's projectsGlob
    "hubNote":  "Projects/my-project/my-project.md"        // explicit vault-relative hub note; optional (else inferred)
  }
}
```

---

## Field reference

### Identity

| Key | Meaning | Example |
| --- | --- | --- |
| `repo` | GitHub `owner/name`; passed to every `gh --repo`. | `Vycari/pepper` |
| `defaultBranch` | Branch PRs target; audits `git checkout` it before sweeping. | `main`, `master` |
| `language` | An open string. `python` and `typescript` select the language-specific detection rules in `audit-architecture`, `audit-tests`, `audit-security` and `audit-deps`; any other value (`static-site`, `shell`, …) must be a key in the profile's `languages` table when a profile is in use, and the audits fall back to their language-generic checks. | `python`, `typescript`, `static-site` |

`language` is deliberately not an enum: the profile owns the list of build shapes a fleet names, and a
closed list here would duplicate it. The one hard requirement is that the value resolves against the
profile (`profile-resolve.sh` fails closed on a language with no entry); `doctor` check 2 reports a
value outside `python`/`typescript` as informational when a profile resolves it, and as **WARN** only
when no profile is in play. Per-language adapters (coverage, scaffolded CI, audit rules) stay keyed
on what maintainerd actually ships.

### `commands`

Each value is a shell command or `null`. A skill that needs a step whose command is `null`
**skips that step** (and says so). Skills must never substitute a different repo's command.

| Key | Used by | Notes |
| --- | --- | --- |
| `format` | create-pr, audits | Non-mutating format check. |
| `lint` | create-pr, audits | May be `null` if the formatter also lints. |
| `build` | create-pr, auto-dev | `null` for interpreted languages with no build. |
| `test` | create-pr, audit-tests, auto-dev | The suite that gates PRs. |
| `coverage` | audit-tests, the CI ratchet gate | Optional; `null` = this repo is exempt from the coverage ratchet. Non-null **must** leave `coverage-summary.json` in the repo root — the contract below. |
| `typecheck` | create-pr, auto-dev | Optional separate type-check pass. |
| `migrationGraph` | renumber-migration | Optional. Exits non-zero when the repo's migration chain is broken (two heads, a duplicate id). Run from the repo root after a renumber. **Its presence is what turns `renumber-migration` on:** `null` or absent = the repo has no migration graph, and the tool reports `not-configured` and exits 0. Needs `paths.migrations`. |

### `paths`

All paths are repo-root-relative. `designDocs` and `productDocs` are **arrays** (a repo can have
several doc roots; entries may be directories or individual files). `skillsDir` names the directory
where untracked skill scaffolding may legitimately appear — the audits treat untracked files there
as benign rather than "a human is mid-work."

`migrations` is the directory `renumber-migration` renumbers within. It has **no default**: it is
required once `commands.migrationGraph` is set (the tool refuses to guess a framework's layout) and
ignored otherwise. The tool assumes sequential numeric revision ids, files named `<id>_<slug>.<ext>`,
and `revision` / `down_revision` assignments in the file — see `repo-ops`' README.

`tests` may be `null` for a repo with no tests, provided the effective `coverage` is also `null` (a
complete exemption, see `profile-schema.md`); `doctor` then reports the path `n/a (coverage exempt)`
instead of failing on a directory that cannot exist. With a non-null `coverage`, `tests` must resolve.

`prTemplate` may be `null`: the repo deliberately uses no PR template, and `create-pr` (and
anything else that writes PR bodies) falls back to its built-in Summary / Changes / Checklist
structure. A non-null value must point at a file that exists — bootstrap offers to scaffold one
when the repo has none, and `doctor` flags a dangling path.

### `guidelines`

Pointers to the markdown rule files. See [Guidelines files](#guidelines-files).

### `coverage`, `labels`, `audits`, `models`, `dailyUpdate`, `autoDev`, `depsFlow`, `autoMerge`, `researchRadar`, `changelogRadar`, `review`, `release`, `deploy`

- `coverage.*` *(optional; absent = the ratchet has not been adopted here)* — `floor`, the whole
  percent of line coverage CI refuses to drop below, and `floorCommit`, the default-branch commit it
  was measured on (both written by `bootstrap --adopt`, and the floor may only ever **rise**), plus
  optional human-edited `workflow` (filename under `.github/workflows/`, default `"ci.yml"`) and
  `cadence` (`"required"` default, or `"scheduled"` for a cron workflow). `bootstrap --adopt`
  preserves existing `workflow`/`cadence` keys when raising `floor`. The mechanism is in
  [The coverage ratchet](#the-coverage-ratchet) below.
- `labels.*` — GitHub label names the skills apply. They must already exist in the repo (bootstrap
  offers to create them).
- `audits.enabled` *(optional; default `false`)* — the per-repo opt-in for **scheduled** audits,
  the counterpart of `autoDev.enabled`. `true` means the maintainer wants this repo's audits run
  unattended, and a scheduler that sweeps several repos builds its roster from it, not from the
  presence of the `audits` block: bootstrap writes the caps block into nearly every repo, so the
  block alone over-selects. Absent or `false` = not scheduled. It does not stop an audit a person
  invokes by hand: the audit skills read the caps below either way, and only a scheduler reads this
  key.
- `audits.*` — per-run caps, plus the two pattern-promotion knobs. Cap defaults `3/5`
  (architecture), `2/2` (test), `3/5` (security), and `3/5` (deps) if absent. `audit-security` still
  *reports* Critical/High findings that exceed its cap;
  `audit-deps` counts a batched routine-bump PR as a single PR. `oversizedLines` (default `500`) is
  the line-count threshold `audit-architecture`'s oversized-files category flags against, shared by
  every language block (Python, TypeScript, language-generic); absent means the default, not "no
  threshold". `promoteThreshold` (default `3`) and
  `promoteLookbackDays` (default `90`) govern **pattern promotion** — when the guideline-checking
  audits (architecture/tests/security) have fixed the same specific pattern `promoteThreshold` times
  within the window, they file one human-gated issue proposing it become a guideline rule; if a rule
  already exists and keeps being violated, they instead propose the corresponding **mechanical guard**
  (a lint/CI check). The mechanism is documented in `references/pattern-promotion.md` in the
  **audits** plugin, where the audits that run it can link it directly.
- `models.*` *(optional)* — tier→model bindings. `fast` / `capable` (optionally a `mid` rung) map a
  tier to a concrete model id; **`default` is not a tier — it's the fallback key** used when a skill
  names no tier. Any of them set to `"inherit"` means no override. Declarative reference config: it
  records which concrete model backs each tier so scheduled routines are tiered consistently, and
  subagent-spawning skills can read it. Absent → every routine inherits its scheduled model
  (pre-tiering behavior). See [`model-tiers.md`](model-tiers.md) for which routine wants which tier.
- `dailyUpdate.subSkills` — the ordered roster `daily-update` runs. **Only list skills that are
  actually installed in this repo**, or `daily-update` will try to invoke a missing skill.
  `{date}` in `commitSubject` is replaced with the ISO date.
- `autoDev.*` — the `auto:*` state-machine label names, the bot comment `marker`, the branch
  prefix, the labels that exclude an issue from auto-building, and whether PRs open as drafts.
  `prLabel` *(default `auto:pr`)* is stamped on **every** PR the pipeline opens — at creation time,
  since review bots fire on the `opened` webhook — so external tooling can single out automated PRs
  and leave them to auto-dev's own review loop. In CodeRabbit that's a negative match in
  `.coderabbit.yaml`: `reviews.auto_review.labels: ["!auto:pr"]`. It's deliberately separate from the
  generic `labels.automated` the audits share, so silencing automated *development* PRs doesn't also
  silence review on audit PRs. `extraPrLabels` *(default `[]`)* is an optional array of further label
  names applied to every automated PR alongside `prLabel`, at creation, in the per-tick re-stamp and in
  the REST fallbacks; each must already exist (bootstrap creates them, `doctor` checks them). Use it for
  routing or ownership labels that do **not** gate review — with GraphQL blocked they can only be
  applied after the `opened` webhook (see `gh-rest-fallbacks.md`). `fallbackReviewMinutes` *(default `60`)* is how long
  a ready, CI-green automated PR may sit with no review activity before auto-dev posts a one-per-PR
  **fallback self-review** to fill the gap when CodeRabbit is rate-limited. `maxPrsInFlight`
  *(default `1`)* caps how many automated PRs may be open at once — `1` is the classic single-PR
  pipeline (an open PR blocks new builds until it merges); a higher cap lets the pipeline drain the
  Ready queue into several built-but-unmerged PRs awaiting review (it still never merges or closes
  anything). `orphanReclaimMinutes` *(default `90`)* is the minimum age of a PR-less in-progress
  issue before a tick treats it as a crashed build to rebuild, rather than one running concurrently
  in an overlapping tick (which it leaves alone) — the guard against two ticks racing on the same
  build. `maintainers` *(default `[]`)* is an **optional** allowlist of logins whose comments count
  as approvals, parks and decision answers; by default that test is the commenter's repo permission
  (`admin`, `maintain` or `write`, read with
  `gh api repos/<repo>/collaborators/<login>/permission`), and the list exists only for repos where
  the token cannot read collaborator permissions. It widens who decides, never who may comment — on
  a public repo everyone else's comments are still read, as information rather than as decisions.
  `closedSweepDays` *(default `14`)* and `closedSweepMax` *(default `20`)* bound step 1's sweep of
  recently closed issues that still carry the In-progress label: only issues closed or updated in
  the window are read, one search page of at most `closedSweepMax` per tick, with issues carrying
  Skip or an `excludedLabels` label excluded in the query itself (so they never fill the page).
  Where `search/issues` is refused (a GraphQL-blocking proxy), the sweep falls back to the
  repo-scoped `issues?state=closed&labels=<inProgress>&since=…` listing, at most 5 pages of 100,
  filtering opted-out issues client-side and paging past them until `closedSweepMax` are collected. Each is matched to its automated PRs (by branch) through its
  own timeline, never a page of recent PRs: merged or none → the label is removed; all closed
  unmerged → step 1's Skip label and comment; open, or any read failed → left alone. `0` disables
  it and sends no request at all (GitHub reads `per_page=0` as 30).
  A backlog older than the window is a one-off cleanup, not tick work.
  All optional; absent → the documented defaults.
- `autoMerge.*` *(optional; **the second block whose absence means "off"**)* — the opt-in and
  caps for an external gate that enqueues maintainer-authored PRs for merge once review is stable
  and nothing needs a person. No maintainerd skill reads it; it is documented here because it
  lives in this file and `doctor` validates it. It is a **top-level** block, not `autoDev.autoMerge`
  (an earlier draft nested it; the gate reads the top level). The gate reads exactly these keys,
  each optional, plus existing ones: `review.approvalThreshold`, `review.bots`, `review.checkName`,
  `review.blockMarker`, `review.skipLabel`, `labels.security` and `paths.prTemplate`.
  - `enabled` *(`false`)* — only the literal `true` opts in; anything else is off. **Read from the
    default branch**, never the PR's own head, and the gate treats `.claude/maintainerd.json` as a
    path it never merges, so a PR cannot widen its own authority.
  - `maintainers` *(`[]`)* — logins whose PRs are eligible, matched exactly (case-insensitive). A
    bot login never matches. Must be a list of strings; `[]` merges nothing. The deployment running
    the gate keeps its own list and a PR's author must be named in both.
  - `settleMinutes` *(`30`)* — how long the head commit and review verdict must stay unchanged. A
    **floor**: the deployment has its own minimum and the larger of the two applies, so a repo may
    raise it and can never lower it.
  - `vetoLabel` *(`"auto:no-merge"`)* — a label a person applies to keep a PR out; must already
    exist.
  - `maxChangedFiles` *(`20`)* / `maxChangedLines` *(`400`)* — size ceilings; a larger diff is held.
    These bound review attention, not safety. Lowering one is the cautious direction; raising one
    past its default widens the gate and is a reviewable decision.
  - `naPattern` *(`(?i)\bn/?a\b|not applicable|done`)* — regex deciding when an unchecked item in
    the PR template's *Human required* list counts as not applicable. `humanActionPhrases` *(`[]`)*
    — regexes; a PR body matching one is held for a person, and `[]` means the gate's built-in list,
    not "none". `toolMarkers` — single-line markers ignored as tool output; absent or `null` means
    the built-in list, `[]` means none.
  - `paths.allowTests` *(`true`)*, `paths.allowDocs`, `paths.allowSrc`,
    `paths.allowDependencyManifests` *(each `false`)* — which classes of diff are eligible; only the
    literal `true` enables one. `paths.allowlist` *(`null`)* — when a list of globs is present, only
    diffs entirely inside it are eligible (`[]` admits nothing); `null` or absent means unset.
  - **Validation** (`doctor` check 2): the block must be an object; `maintainers`,
    `humanActionPhrases`, `toolMarkers` and `paths.allowlist` lists of strings; `naPattern` a string
    that compiles as a regex; the numeric keys integers; the `allow*` keys and `enabled` booleans.
    A wrong shape in the first group makes the gate hold every PR in the repo rather than guess, so
    those are **FAIL**; a non-integer number or non-boolean, which the gate silently replaces with
    the default, is **WARN**. Relationships against the defaults above: `settleMinutes` below `30`
    is **WARN** (a lowering the gate ignores); `maxChangedFiles` above `20` or `maxChangedLines`
    above `400` is **WARN** (a widening); `enabled: true` with empty `maintainers` is **WARN** (opts
    in and merges nothing). Keys not listed here are unknown keys (**WARN**).
- `depsFlow.*` *(the `dependabot` skill — the only maintainerd skill that merges)* — **the one block
  whose absence means "off", not "use the defaults".** A missing block, or `enabled` anything other
  than `true`, disables the skill entirely; merge authority is never acquired by omission. Once
  enabled, the rest have the defaults shown: `botLogins` *(`["dependabot[bot]"]`)* is whose PRs the
  skill may touch — authorship is checked by login, never inferred from a branch or title;
  `autoMergeSemver` *(`["patch","minor"]`)* is the bump levels eligible for auto-merge, everything
  else (majors, and `0.x` minors, which the skill classifies as major) is **held for the human**;
  `holdPackages` *(`[]`)* never auto-merges regardless of level; `mergeMethod` *(`"squash"`)* must be
  a method the repo allows — and where the target branch carries a merge-queue rule it must name that
  queue's own `merge_method` (compared case-insensitively: the config is lowercase, the API uppercase),
  since the queue merges with its method and not the one the skill passes; a mismatch merges nothing and is reported rather than silently overridden; `requireApproval` *(`false`)* additionally demands an explicit approving
  review; `maxMergesPerRun` *(`5`)* caps merges per invocation including drain mode;
  `rebaseNudgeMinutes` *(`30`)* is how long a stale PR waits before one `@dependabot rebase` nudge
  (Dependabot usually rebases unprompted, so the default action is to wait); `blockedLabel`
  *(`"deps:blocked"`)* marks a PR whose CI failure has been diagnosed and filed as an issue, and is
  the cross-run memory that stops re-diagnosis; `drainPollMinutes` *(`5`)* and `drainMaxMinutes`
  *(`90`)* bound `/dependabot drain`. The skill files its issues under `labels.dependencies` +
  `labels.automated`, so it dedups against `audit-deps` findings for free.
- `researchRadar.themes` — `"derive"` to infer themes from the repo, or an explicit string array.
- `researchRadar.categories` *(optional)* — the arXiv categories (`cs.AI`, `q-bio.NC`, …) that
  scope the research-radar prefilter. When it is absent, the skill picks categories from the repo's
  domain for that run and suggests setting the key.
- `researchRadar.interestsFile` *(optional; default `<researchRadarDir>/interests.md`)* — pinned
  interests, one per line, merged into the interest profile alongside the phrases derived from
  recent PRs and design docs. A missing file is not an error.
- `changelogRadar.feed` *(optional; default `https://github.blog/changelog/feed/`)* — custom RSS or Atom
  changelog feed URL.
- `changelogRadar.interests` *(optional)* — explicit list of extra keyword strings to match against changelog
  entries.
- `review.bots` *(optional)* — extra automated-reviewer logins `address-review` should recognize.
  Defaults to `["coderabbitai[bot]", "gemini-code-assist[bot]"]`. Humans are auto-detected (any
  reviewer who isn't the PR author), so only bots go here.
- `review.approvalThreshold` *(optional; default `"approved"`)* — what **done** means for
  `address-review`'s loop. `"approved"` is the GitHub answer: `reviewDecision == APPROVED`. A
  `"<n>/<m>"` string — `"5/5"` is the common one — says the repo's bar is a **score**: every login
  in `review.bots` that publishes a score of that shape must be at or above `n`, on the PR's
  **current head**. It replaces `reviewDecision` as the gate rather than adding to it — a scoring
  bot grades instead of approving, so a repo with no human reviewer would otherwise never reach
  `APPROVED` at any score — but an outstanding human `CHANGES_REQUESTED` still blocks.
  Scoring bots **revise one artifact in place** rather than publishing a new one each round, so the
  score is re-read from its source every round; a cached one is stale by construction.
  **A score that cannot be found is a halt, not a pass.** If none of the three places
  `address-review` looks carries one — or the only one has a denominator that can't be compared to
  the threshold — the gate was not evaluated, which is not the same as the gate being met: the
  skill stops and names the three places it searched rather than falling back to `"approved"`
  semantics (the fallback it used to do reported a 4/5 PR as done against a 5/5 bar).
- `review.scoreSource` *(optional; default `null`)* — a hint telling `address-review` where the
  scoring bot publishes in this repo, so it tries that rung first: `"body"` (the bot edits the PR
  **description** and keeps its verdict in a marker block there — current Greptile), `"comment"` (a
  bot-authored issue comment edited in place — older Greptile, CodeRabbit), or `"review"` (a review
  body). `null`/absent searches all three in that order, which is the right default; the key exists
  for a repo that knows its answer and doesn't want the other two rungs matching a stray `n/m`
  token. It is a **hint, not a restriction** — if the named rung is empty the skill still walks the
  others and reports that the hint didn't match, so a stale value degrades to the default instead
  of manufacturing a "no score found" halt.
- `review.responderTier` *(optional; default `null`)* — the `models.*` tier the review-response loop
  wants (see [`model-tiers.md`](model-tiers.md)). It exists because responding to review is
  judgment-heavy — adjudicating whether a finding is right — even when the PR it is responding on was
  built by a cheaper tier, and a repo shouldn't have to re-decide that in prose every time. In
  `review.mode: "first-line"` it covers **both** stages. Same
  honest limit as every other tier: a running skill cannot change its own model, so this binds the
  **subagents** the loop spawns and is otherwise a recommendation the skill reports. `null` = inherit.
- `review.impasseRounds` *(optional; default `2`)* — how many rounds one **disputed** finding may
  survive before `address-review` stops and escalates to the human instead of churning. A finding is
  disputed once you have replied disagreeing and the reviewer has re-raised the same point; the
  counter is per finding, not per PR, and resets when the finding is dropped or conceded.
- `review.sameFileRoundCap` *(optional; default `3`)* — how many **consecutive** review rounds may
  rewrite the same file before the loop halts, regardless of whether it agreed with every finding
  along the way. This is the cap that catches the churn `impasseRounds` cannot see: agreeing with
  each individual finding is what disguises a file being rewritten in circles.
- `review.waitTimeoutMinutes` *(optional; default `20`)* — the hard deadline, in minutes, for the
  `repo-ops` wait tools (`wait-for-review.sh`, `wait-for-checks.sh`). They poll no more often than
  every 3 minutes and, when the deadline passes with no verdict, print `timeout` and exit instead of
  waiting on. A non-negative integer; anything else is a configuration error (exit 3), not a default.
  The tools also read `review.approvalThreshold`, `review.bots` and `review.skipLabel` as described
  above, and never fix, label, reply or merge — they only report.
- `review.checkName` and `review.checkApp` *(optional; default `null`; set both or neither)* — opt in
  to **rung 0** of `wait-for-review.sh`: a check run named `checkName` on the PR's head commit, whose
  check suite belongs to the GitHub App with slug `checkApp`, is the verdict. Any App can create a
  check run with any name, so the slug is matched as well and a name without an App (or an App
  without a name) is a configuration error (exit 3), never a name-only match. The run's
  `output.text` must carry a fenced JSON object `{"score", "max", "reviewed_sha", ...}`; `score/max`
  is compared with `review.approvalThreshold` exactly as a bot's score is, open review threads still
  yield `findings:<n>`, and it replaces the `review.bots` ladder for that poll. A `reviewed_sha`
  that is not the head is stale (keep waiting), and the newest matching run *by creation* (its
  check-run id) is the one read, so a queued re-run that is not yet completed keeps the wait going
  even when an older run completed. Check suites or runs truncated by the query's page limits also
  keep the wait going rather than letting the lower rungs decide. A shadow-mode run (conclusion `NEUTRAL`, or `"mode": "shadow"` in its JSON) is never a verdict and is ignored the same way. A run whose text is missing or does not parse (non-integer score, no sha, no JSON) is
  ignored so the lower rungs — the body block, then the bot's comment, then its review — decide.
  Unset = no check-run query is sent and behaviour is unchanged. (Separately, in first-line mode the
  verified read below looks for a run of this name, `"Greptile Review"` when unset, from a
  `review.bots` App on the head; see `review.firstLine.*`.)
- `review.blockMarker` *(optional; default `"<!-- greptile_comment -->"`)* — the opening marker of the
  score block in the PR description that `wait-for-review.sh` scopes its
  search to. The closing marker is derived by adding a slash (`<!-- /greptile_comment -->`). The
  block still counts only when a configured bot last edited the description.
- `review.bots` logins are compared with a leading `app/` and a trailing `[bot]` stripped, so
  `greptile-apps`, `greptile-apps[bot]` and `app/greptile-apps` all name the same bot.
- `review.skipLabel` *(optional; default `null`)* — the label a repo uses to mark a PR as exempt
  from automated review (a prose/config-only change, say). Purely declarative here: maintainerd
  never decides *when* a PR qualifies, and no maintainerd skill applies or removes it. It exists so
  the `repo-ops` `skip-label-race-guard` hook (see that plugin's README) knows which label to watch
  for on a `gh pr create` — many review bots schedule their run on the `opened` webhook, before a
  label applied in the same command lands, so the label alone doesn't reliably suppress the review.
  `null`/absent = this repo has no such label; the hook says nothing.
  `address-review` reads it too: a non-draft PR carrying the label, on which no score is found, is
  done once its checks pass (the score gate is waived and the round summary says so), rather than
  halting on "no score found". A score that is found on such a PR is still evaluated normally.
- `review.mechanicalCommits` *(optional; default absent = off)* — an array of entries that let a
  score survive small, verified, machine-made commits (a bot that renumbers a migration, say).
  Each entry has four required fields: `name` (a label for the round summary), `author` (the bot's
  GitHub login, `<slug>[bot]` for an App, compared exactly; `app/<slug>` is read as `<slug>[bot]`.
  The suffix is not stripped, because a user can own the bare `<slug>` login), `trailer` (a commit-message trailer
  key, matched case-sensitively at the start of a line as `<trailer>:`), and `verify` (a non-empty
  argv array of strings, with `{sha}` replaced by each commit's full sha). Example:
  `{"name": "renumber", "author": "example-bot[bot]", "trailer": "Example-Bot", "verify": ["some",
  "command", "--verify-commit", "{sha}"]}`. Under a numeric `review.approvalThreshold`, a score at or
  above it on commit G is **not stale** for a head H (a score below the threshold is never covered).
  Under `approvalThreshold: "approved"` there is no score bar to meet: the gate is GitHub's review
  decision, so any score on G counts as the bot having looked at G, and the decision must still be
  `APPROVED` at the end. G is **not stale** for a head H when G..H is one linear chain (each
  commit's only parent is the commit before it, the first's is G, the last is H) and every commit in it (a) is authored by the entry's
  `author`, (b) is committed by that login or by `web-flow` (GitHub committing on its behalf), (c)
  has GitHub `verification.verified == true` with `reason == "valid"`, (d) carries the trailer,
  (e) was put on the PR branch by a push whose actor is the entry's `author` (the repository
  activity API), and (f) passes `verify`. One entry must cover the whole range.

  **Whose config.** The entries that count are the ones in `.claude/maintainerd.json` at the PR's
  base commit (`baseRefOid`, read through the contents API), not the working tree's: the checkout
  is usually the PR branch, and a PR must not add an entry, or loosen a verifier, before the scored
  commit and then cover its own later commits with it. For the same reason a PR whose changes from
  its merge base to the head (one compare page, under 300 files) touch the config or any file a
  `verify` argument names is never covered.

  **Why the push actor.** Author and committer logins and the signature are not, together, proof
  that the bot made a commit: when a person rebases a branch in GitHub's web UI ("Update branch"),
  GitHub re-creates the commits with `web-flow` as committer and signs them, so a commit a person
  caused can be authored by the bot, committed by `web-flow` and verified. Who pushed it is what
  tells a bot's own commit from one a person rewrote or forged, so a commit no bot push accounts
  for is not covered. A push from `before` to `after` accounts for every chain commit after
  `before` up to `after` when `before` is on the chain; otherwise only for `after` itself.

  **Where `verify` runs.** It runs in a detached worktree of the checkout at the PR's base commit
  (`baseRefOid`). G and the head are fetched from `origin` along with it when missing locally.
  - `{sha}` is replaced by each commit's full sha.
  - stdin, stdout and stderr are `/dev/null`.
  - It must exit 0.

  The verifier and every file it reads (a sourced library, a Makefile, a package script) are
  therefore the base branch's, the same commit the entry was read from. Nothing the PR changed is in
  that tree, so a PR cannot loosen a dependency the argv does not name, and a verifier the base has
  tightened since the PR branched applies at once. The PR's commits are objects in the shared store,
  so the verifier inspects `{sha}` through git (`git show {sha}`, `git diff {sha}^ {sha}`), not
  through the files on disk.

  Before each call the worktree is reset to a clean checkout of the base (`checkout -f`,
  `clean -fdx`), so one call cannot leave anything for the next. Git runs there without hooks, LFS
  smudge or prompts. The fetch, the worktree setup and each reset are bounded by the wait's
  deadline, and the deadline is checked before every API read and every commit.

  As a second guard, a range that changes a file named by any `verify` argument (a leading `./`
  ignored) is refused outright.

  **Time limit.** Each call gets at most 120 seconds (`wait-for-review.sh --verify-seconds N` tunes
  it), clipped to what is left of the wait's deadline. The call runs in its own process group:
  - At the limit, the whole group gets TERM, then KILL 2 seconds later.
  - A call stopped at its limit fails even if it then exits 0.
  - Anything the call left running in its group is killed when it returns.
  - A process that moves itself into another session is out of reach.

  **Caching.** A result is remembered for the run, keyed by the base commit, the entry's whole
  content and the commit sha. So a commit is verified once rather than once per poll, and an entry or
  base that changes during the wait is verified afresh. A timed-out or signal-killed run is not
  remembered.

  After the whole range passes, the PR head, base, review decision, open review threads and the
  bots' scores are read again, because they were read before `verify` ran (up to 120 seconds per
  commit). A head or base that moved means not covered: a moved base may have dropped the entry or
  tightened the verifier. So does a review decision, a set of open threads or a set of scores that
  differs from what the poll judged on (a late "changes requested", a new thread, a new score on the
  head); the wait then decides on its next
  read, and never falls back to first-line covered staleness on the old one. So does an answer that
  arrives after the deadline. More generally, a poll that ran `verify` (or fetched commits for it)
  and is not covered, for whatever reason (a verify that fails or runs out of time included), decides
  nothing: it holds, and the next poll judges from a fresh read. In first-line mode with no open
  thread, the poll after a hold tries first-line covered staleness first, before anything slow runs,
  so a verifier that keeps hanging or a fetch that keeps failing delays an approval by one interval,
  not the whole wait. A worktree setup or reset that fails holds the same way, since it may have
  used its whole bound. A verifier that hangs until the deadline leaves no time for that next poll:
  the wait then reports `timeout`, never an approval. No covered approval
  (mechanical or first-line) is reported once the deadline has passed.

  **First-line mode.** Mechanical coverage waives only the condition that the score names the head.
  An approval still needs no open review thread and a completed, happy first-line round on the head
  itself. An open thread is reported as `findings:<n>`, as in any mode; with none open and no happy
  round on the head, the score stays stale and the wait keeps going. The first-line read must also
  show the same open threads and review decision the poll judged on; a thread that opened since, or
  a "changes requested" that landed since, is not covered. After a happy first-line read, the head,
  the review decision and the bots' scores are read once more and must also be unchanged, so a
  below-bar score that lands while the first-line path runs is never approved over.

  `address-review` and `wait-for-review.sh` then do not wait for or request a re-review, and say so
  (`covered:` line; the round summary). **Fail closed:** any doubt makes the score stale exactly as
  without the key — an entry missing a field (it is ignored), a `verify` that is absent, errors or
  times out, a person's or unverified commit anywhere in the range, a commit no bot push accounts
  for, an entry missing from the PR base's config, a PR that edits the config or a verifier
  anywhere from its merge base, a range that is not one chain, a compare or activity result that is unreadable or truncated
  (more than 250 commits or 300 files; one page of 100 branch activity events), a range that edits
  `.claude/maintainerd.json` (it could have rewritten the entry that vouches for it) or the
  verifier, a PR from a fork (its pushes are not this repo's activity), G or the base missing locally after the fetch, the head
  or base moving during the check, or a config fetched for a repo that is not the working checkout (there
  is nothing to run `verify` in). Open review threads and a non-met score still decide as usual.
  Works in every `review.mode`. `verify` is a command from the base branch's config, run from the
  base branch's tree, so it is as trusted as the base branch itself. Keep it a read-only check.
- `review.replyNamesCommit` *(optional; default `false`)* — opt in to the `repo-ops`
  `review-reply-postcondition` hook (see that plugin's README). When `true`, a `gh pr comment` or
  inline-thread reply (`gh api …/pulls/N/comments/ID/replies`, or the GraphQL
  `addPullRequestReviewThreadReply`) whose body claims a fix — "fixed", "addressed", "resolved",
  "done in", … — must name a 7–40 hex-digit commit SHA that exists in the local checkout and is
  reachable from `HEAD` or its upstream; otherwise the hook hands the agent a correction (with the
  diff of any repo file the reply names) to rewrite the reply from the diff. A claim an agent makes
  about its own change is a postcondition, not a sentence. Default `false` because the hook can
  only judge from a git checkout and from reply text it can read; a repo opts in once its reviewers
  and agents post replies from the PR's own worktree.

  Either breaker takes `null` to disable **that** breaker; the other keeps working. Neither takes
  `0` — a cap of zero would halt before the first round, which is not a policy anyone wants and is
  read as a misconfiguration, so `address-review` treats a non-positive number as `null` and says
  so. Disabling is not recommended in either direction: an uncapped loop is the failure mode both
  keys exist for.
- `review.mode` *(optional; default `null`)* — `"first-line"` turns `address-review` into a **two-stage
  loop**: a first-line reviewer (an automated reviewer that reviews every push, configured under
  `review.firstLine`) is answered first, then one final scored review (`review.bots`,
  `review.approvalThreshold`) is answered as before. `null`, absent, or any other value leaves the
  single-stage loop exactly as it was; none of the keys in this group is read in that case. In
  first-line mode `address-review` **never requests the final review itself** (see
  `review.rereviewCommand`) and reads the first-line reviewer's verdict from its check run rather than
  computing it. `responderTier` covers both stages.
- `review.rereviewCommand` *(optional; default `"@greptileai review"`)* — the one spelling of the
  re-review mention for the final reviewer. In first-line mode only the first-line reviewer or a
  human posts it. A skill reading this key to post it is a bug; it exists so every document and
  tool names the same string.
- `review.onOpen` *(optional; default `true`)* and `review.pushCooldownMinutes` *(optional; default
  `5`)* — when the first-line reviewer's dispatcher starts a round. No skill or script in this
  repository reads them; they are listed so a repo's `review` block has one documented home.
- `review.firstLine.*` *(optional; read only when `review.mode` is `"first-line"`)*:
  `bots` *(default `["vycari-review[bot]"]`)* are the logins whose inline threads `address-review`'s
  first stage answers (compared with `app/` and `[bot]` stripped, like `review.bots`);
  `checkName` *(default `"Vycari Review"`)* and `checkApp` *(default `"vycari-review"`)* name the
  check run `wait-for-review.sh --stage vr` reads — matched by the App slug as well as the name,
  never by name alone; `maxRounds` *(default `3`)* is the number of first-line rounds after which the
  reviewer hands the PR on with findings still open; `unavailableMinutes` *(default `45`)* is how
  long a due round may go unconcluded before the reviewer reports itself unavailable (and
  `wait-for-review.sh --stage vr` uses it plus five minutes as its default deadline);
  `disputePrefix` *(default `"Disputed:"`)* is what a reply on a P0/P1 thread starts with to dispute
  the finding; `verifyGateFixes` *(default `false`)* turns on the reviewer's verified hand-off
  (foreman's `docs/design/vr-one-greptile-round.md` §3): when the head fixes every final-review
  finding on an ancestor in at most `verifyMaxLines` *(default `200`)* changed lines, touches no
  review-memory risky path and leaves no finding disputed, the reviewer publishes `gate_fix_verified`
  and posts no `review.rereviewCommand`. Foreman's publisher and merge gate and `ws prs` read these
  two keys; nothing in this repository does. Set `verifyGateFixes` to `false`, or remove it, to roll
  back. `vrOnlyMaxLines` *(positive integer; absent, `0` or invalid = off)* turns on the VR-only
  hand-off (foreman's `docs/design/vr-only-small-prs.md`): a PR whose additions + deletions (GitHub's
  pulls API, at the reviewed head) are strictly under it, that touches no review-memory risky path
  and whose round ran on the first-line reviewer's primary engine, is reviewed by the first-line
  reviewer alone: it posts no `review.rereviewCommand`, its summary's hand-off line starts
  `VR only:`, and its check run carries `vr_only: {lines, max_lines, stage_set, round}`.
  `vrOnlyAuditEvery` *(positive integer, default `4`)* sends every PR whose number is a multiple of it
  to the final reviewer anyway, to keep the rate measured (`1` audits every PR); an audited PR gets
  the ordinary hand-off. As with `verifyGateFixes`, the publisher, the merge gate and `ws prs` read
  these keys; this repository's only reader is `wait-for-review.sh`, which reads `vrOnlyMaxLines`.
  Around every push, `address-review` also answers every unresolved inline thread by a
  `review.bots` login: `Fixed in <sha>`, or a reply starting `disputePrefix`, `Declined:` or `Deferred:`
  (the last with an issue reference); the first-line reviewer holds its hand-off until they are
  answered. The verdict JSON in the check run's `output.text` is
  `{score, max, reviewed_sha, round, mode: "first-line", open: {p0,p1,p2}, findings: [ids],
  disputed: [ids], escalated: [ids], happy: bool, greptile_requested: sha|null,
  gate_fix_verified?: {verdict_sha, score, findings, delta_lines}}`; a title beginning
  `Needs maintainer: P0 dispute` also marks an escalation, `Review unavailable` an unavailable
  reviewer, and `unchanged since` a pure-rebase re-post that counts as the earlier round's verdict.
  **Happy is the reviewer's to compute**; nothing here recomputes it.

  **Covered and verified staleness** (`wait-for-review.sh`'s default stage, first-line mode only).
  *Covered*: a final-review score at or above the threshold on an ancestor of the head still yields
  `approved` (with a `covered:` line) when no review thread is open and the first-line reviewer is
  happy on the head. *Verified* (foreman's `docs/design/vr-one-greptile-round.md` §3-§4, inert until
  the reviewer publishes it, which it does only with `review.firstLine.verifyGateFixes` on): a score **below** the threshold on an ancestor G yields `approved` (with
  a `verified:` line) when the first-line reviewer's check run on the head (`checkName` from
  `checkApp`, concluded `success`, happy, `reviewed_sha` the head itself) carries
  `"gate_fix_verified": {"verdict_sha": G, ...}`: it confirmed each final-review finding on G fixed
  and asked for no second round. The summary comment's `Verified:` line is never read, since anyone
  can write a comment. Verified also needs exactly one published score, G a proper ancestor of the
  head, no open review thread and no "changes requested", and no check run named
  `review.checkName` (default `"Greptile Review"`) from a `review.bots` App on the head, in any
  state: a final review of the head is waited for and scored as usual. Read last, right before
  approving: no issue comment, review body or inline review comment (a reply in a resolved thread
  included) by anyone but the reviewers carries the `review.rereviewCommand` mention, dated from its
  last edit, at or after the cutoff. The cutoff is the earliest of that round's start, the head
  commit's committer date, the head's earliest check suite and the start of the final reviewer's
  own `review.checkName` run on G (from a `review.bots` App). Those last two are GitHub's times, and
  the run on G predates the head's push, so a future-dated commit cannot hide a request: any
  person's request since the final reviewer took up G counts. An item with no readable time counts
  as recent, and any read that fails, no such run on G, or a cutoff that cannot be read keeps the
  wait going. Both read the head, decision, threads
  and scores again before approving, as for mechanical commits, and neither is reported past the
  deadline. Any doubt keeps the wait going, as without them. `address-review`
  treats both alike: no re-review request, no waiting.

  **VR only** (same stage and mode; inert unless `vrOnlyMaxLines` is set): with no score published
  at all, no open review thread and no "changes requested", the first-line reviewer's check run alone
  yields `approved` (with a `vr-only:` line) when it concluded `success`, is happy, names the head
  itself and carries `"vr_only": {"lines": N, ...}` with N under `vrOnlyMaxLines` (and under its own
  `max_lines`), and the PR's own additions + deletions, read again, are under it too. As for
  *verified*, no check run named `review.checkName` from a `review.bots` App may exist on the head in
  any state (a final review of the head is waited for and scored as usual), the head, decision and
  threads, base and size are read again before approving, and last, no one but the reviewers may
  ever have carried the `review.rereviewCommand` mention on the PR: no score exists, so no request
  has been answered, and an old request keeps the wait going whatever its date. The summary comment's `VR only:` line is never read, since anyone can write a
  comment. Any doubt, a Greptile score on the PR included, keeps the wait going or leaves the PR to
  the ordinary flow.
- `release.*` *(optional; `null`/omitted = no versioned releases — the repo ships continuously)* —
  the version-bump mechanism (`versionCommand` with `{level}`, `versionPushesTag`), the notes file
  to update (`notesFile`), an optional README section to sync (`readmeSection`), and whether to
  create a GitHub release (`githubRelease`). Repo-specific gates/caveats live in
  `guidelines.release`, not here.
- `deploy.*` *(optional; absent/null = no deployed-state check for this repo)* — `versionz`, a URL
  template for the repo's `GET /versionz` build-report endpoint (own route, not folded into
  `/healthz`, since a commit sha is a small free gift to anyone fingerprinting a public health
  check). `{prodHost}` resolves from the user-level config (see
  [User-level config](#user-level-config)); a loopback URL (`http://127.0.0.1:<port>/versionz`)
  is valid and marks the endpoint host-only. Read by `repo-ops`'s `deployed-check` reference for
  "is my PR deployed?" — a repo that omits the key gets an honest "can't check," never a fallback
  to ssh/docker inspect.
- `journal.*` *(optional)* — maps this repo to its project in the user's Obsidian vault for
  `worklog`: `project` (folder name) and/or `hubNote` (explicit vault-relative path). Absent → the
  project is inferred from the repo name. The **vault itself is not here** — it's user-scoped; see
  [User-level config](#user-level-config).

---

### `createPr`

One optional block, read by the two repo-ops skills that write PR text (and, for `agentsMayMerge`, by the `merge-guard` hook). Absent → the defaults
below, which are the pre-gate behavior for the two skills; the `merge-guard` hook is active by default (it warns on any merge until `agentsMayMerge` is `true`).

| Key | Default | Meaning |
| --- | --- | --- |
| `requireIssueForDeferredWork` | `false` | When `true`, text that promises follow-up work must also name an issue. `create-pr` refuses to open the PR otherwise; `address-review` holds the reply. |
| `agentsMayMerge` | `false` | When `false`, repo-ops' `merge-guard` hook warns (never denies) on any Bash command that merges a PR — `gh pr merge`, the REST merge endpoint, or a GraphQL merge mutation. `true` silences it for a repo that has deliberately delegated merging. |

The rule it mechanizes is *"a follow-up that lives only in a PR dies with the PR"* — a "we'll
handle X in a follow-up" in a PR body is invisible the moment the PR merges, and the honest fix is
cheap: file the issue and cite its number in the same sentence.

**What the gate reads.** `create-pr` checks the PR body it is about to submit plus the subjects and
bodies of the commits on the branch; `address-review` checks each reply before it posts it. Both
look for a **deferral cue** — a heading like `Deferred work` / `Follow-ups` / `Future work` /
`Out of scope`, or a phrase like *follow-up*, *deferred*, *in a later PR*, *out of scope*, *TODO* —
and then require an **issue reference** in the same unit of text. In a PR body the unit is small —
the sentence or list item holding the phrase, or, under a matching heading, each list item or
paragraph in that section — because a body is many paragraphs about many things. In a review reply
it is the whole reply, which is a few sentences about one finding (each list item, in a multi-item
round summary). An issue reference is `#123`, `owner/name#123`, or a full GitHub issue URL.

**Its limits, which are real.** This is a lint over prose, not comprehension, and it is wrong in
both directions:

- It matches words, not intent. "We can look at the caching layer later" trips it whether or not
  anything was promised; "the retry path needs another pass" promises follow-up work and sails
  through, because no cue word appears.
- It checks that a number is *present*, not that it is *right*. `#1` in the same sentence satisfies
  the gate whether or not that issue exists or has anything to do with the deferred work.
- It reads text, never the diff. A `TODO` added in code is not what this gate is about; that is an
  audit's job.

Which is why the bypass is explicit rather than clever: an `<!-- no-deferred-work -->` marker
anywhere in the PR body turns the gate off **for that PR**, for the case where the "later" is prose
rather than a promise. It is deliberately per-PR and not per-sentence — a per-sentence escape hatch
ends up pasted next to every sentence, and then the gate is decoration. The skill says in its run
report that a marker was honored, so the bypass is visible in the transcript rather than silent.

The full gate, including the refusal message and worked examples, is in the repo-ops plugin's
`create-pr` and `address-review` skills.

## The coverage ratchet

`coverage.floor` is the whole contract's one number: **the line coverage this repo will not drop
below.** It is measured once, from the repo as it actually is, and after that it may only rise. That
is what makes coverage adoptable in a repo that already exists — nobody has to hit an aspirational
target to turn the gate on, and the gate still catches the change that quietly deletes tests.

The number lives in `.claude/maintainerd.json`, not in a workflow flag or a tool's config, for one
reason: **lowering it should be a reviewable diff to a tracked file.** A threshold passed on a
command line moves in a workflow edit nobody reads.

### The summary contract

A repo's `commands.coverage` must leave a file named `coverage-summary.json` in the repo root:

```json
{"metric": "lines", "percent": 87.43}
```

That is the entire contract, and it has exactly three readers: adoption, the CI gate, and `doctor`.
`metric` is always `"lines"` — **branch coverage is not gated**, because it moves for reasons that
have nothing to do with test quality and a ratchet on it ratchets on noise.

### The adapters

No coverage tool emits that shape natively, so maintainerd-core ships an adapter that translates
the ones it knows into it: `plugins/core/scripts/coverage-adapt.sh`.

| Language | Tool | Native output | The key it reads |
| --- | --- | --- | --- |
| Python | pytest-cov / coverage.py `--cov-report=json` | `coverage.json` | `.totals.percent_covered` |
| TypeScript | vitest / jest / nyc `json-summary` | `coverage/coverage-summary.json` | `.total.lines.pct` |
| Swift | `llvm-cov export` JSON (SwiftPM: `swift test --enable-code-coverage`, then the file `--show-codecov-path` prints) | `coverage.json` | `.data[0].totals.lines.percent` |
| Kotlin / Java (Gradle) | JaCoCo XML: the Gradle `jacoco` plugin's `jacocoTestReport`, or Kover's `koverXmlReport` | `jacoco.xml`, `build/reports/kover/report.xml` or `build/reports/jacoco/test/jacocoTestReport.xml` | the report's own top-level `<counter type="LINE" missed=.. covered=../>`, as `covered / (missed + covered)` |

```bash
coverage-adapt.sh                                   # detect the shape, rewrite coverage-summary.json in place
coverage-adapt.sh --tool istanbul --input coverage/coverage-summary.json
coverage-adapt.sh --tool llvm-cov --input coverage.json
coverage-adapt.sh --tool jacoco --input build/reports/kover/report.xml
```

With no `--input` it takes whichever **one** of `coverage-summary.json`, `coverage.json`,
`coverage/coverage-summary.json`, `jacoco.xml`, `build/reports/kover/report.xml` or
`build/reports/jacoco/test/jacocoTestReport.xml` holds a measurement. Two or more is an error, not a ranking: one of
them is almost certainly left over from an earlier run, and gating this commit on a previous
commit's number is the single failure the ratchet exists to prevent. Pass `--input`, or clear the
stale file before the coverage step. Its **own** normalized output doesn't count as a rival — the
native file stays on disk after the first pass, and a retried CI step has to keep working.

One script rather than one file per language: the translations are a single `jq` path each, and
a second copy of the argument handling and the fail-closed rules is a second place for them to
drift. JaCoCo is the one XML input: it is read with `awk` (the counter that is a direct child of
`<report>`, since packages, classes and methods carry their own), so no XML tool is needed. A
multi-module build must hand it **one** aggregated report (Kover's merged report, or a JaCoCo
aggregation task); a report with no, or more than one, top-level `LINE` counter fails. `--tool` selects the format explicitly; the default detects it from the file's shape. Either way
the adapter recognizes its **own** output at the output path, so re-running the step (with or
without `--tool`) is a no-op rather than an error.

It fails, and writes nothing, on anything it cannot read with certainty — a missing file, malformed
JSON, an unrecognized shape, a percentage outside 0–100, or istanbul's literal `"Unknown"` (what it
writes when it measured no lines at all), llvm-cov's `lines.count` of 0 (which it reports as 0
percent), a JaCoCo report whose top-level `LINE` counter measures 0 lines (`missed + covered` is 0;
lines measured and none covered is a real 0%), and JaCoCo XML that is not one well-formed
`<report>` document (a second root, mismatched or unterminated tags, a counter only inside a
comment). A coverage gate that guesses a number is worse than one that stops.

### The gate

`plugins/core/scripts/coverage-check.sh` reads the normalized summary and `coverage.floor`, and
fails the job when the measured percentage is below it. **Equal passes** — the floor is the lowest
acceptable value, not a value to beat.

It fails closed on a missing summary, malformed JSON, a summary still in a tool's native shape, and
on an absent `coverage.floor`. Every one of those states is indistinguishable from "the suite never
ran", and a gate that waves them through is a gate that has never once fired. A repo that is exempt
drops the step rather than relying on it to no-op.

### In the workflow

Both scripts are vendored into the consuming repo — `bootstrap` writes them to
`.claude/maintainerd/` — because CI runs without the plugin installed and a workflow that curls a
script from a branch is a supply chain nobody reviewed. They are checked in, so the version CI ran
is the version in the diff.

Each script carries a `# maintainerd-core: <version>` stamp, rewritten by the release tooling
(`scripts/bump-version.py`) on every core bump, so a copy records which version it came from. `doctor`
runs `scripts/vendored-stamp-check.sh`, which compares each vendored copy with the loaded plugin's
script and prints the `cp` command for one that has fallen behind. It never overwrites a copy.

```yaml
      - name: Coverage
        run: uv run pytest --cov --cov-report=json:coverage-summary.json   # commands.coverage

      - name: Normalize the coverage summary
        run: .claude/maintainerd/coverage-adapt.sh --tool pytest-cov

      # Before the gate, so a regression still publishes the number that proves it.
      - name: Upload the coverage summary
        uses: actions/upload-artifact@v4
        with:
          name: coverage                 # doctor's check 13 looks for this exact name
          path: coverage-summary.json
          if-no-files-found: error

      - name: Coverage ratchet
        run: .claude/maintainerd/coverage-check.sh
```

The artifact name is load-bearing: `doctor` reads the `coverage` artifact from the latest
default-branch run of the configured coverage workflow (`coverage.workflow`, defaulting to `ci.yml`)
to tell whether the branch is currently above its own floor. Uploading **before** the gate is what
makes a failing run diagnosable — an artifact-less red run tells `doctor` only that something broke.

### Scheduled enforcement (`coverage.workflow` and `coverage.cadence`)

By default (`coverage.cadence` absent or `"required"`, `coverage.workflow` absent or `"ci.yml"`),
`doctor` requires `coverage-check.sh` to run inside a required branch-protection check reachable from
merges or pushes to the default branch.

For repos with large test suites where coverage instrumentation is too expensive to run on every PR
or merge-queue entry, a repo may opt into scheduled enforcement on the default branch instead:

```json
"coverage": {
  "floor": 78,
  "floorCommit": "9f2c1ab",
  "workflow": "coverage.yml",
  "cadence": "scheduled"
}
```

Putting both fields in `.claude/maintainerd.json` beside `coverage.floor` keeps switching to
scheduled enforcement an explicit, reviewable diff to a tracked file (surfaced explicitly by
`doctor` check 13b) rather than silent workflow drift — unlike `coverage.floor`, `cadence` is a
declared posture rather than a one-way history ratchet. Under `"cadence": "scheduled"`, `doctor`
still fails closed if the workflow lacks a `schedule:` (`cron:`) trigger, if the job or step is
disabled, or if `continue-on-error: true` is set; it reads the `coverage` artifact from the latest
default-branch run of `coverage.workflow` via the workflow-scoped Actions runs endpoint, warns if
the latest scheduled run is older than twice the cron's longest inter-run gap (minimum 48 hours),
and reports the scheduled posture explicitly rather than claiming per-merge gating.

### Adoption, and the direction of travel

`bootstrap --adopt` measures the default branch on a **fresh worktree of `origin/<defaultBranch>`**
— never the operator's working copy, which carries uncommitted work — floors the percentage to a
whole number, and writes `coverage.floor` with the `floorCommit` it measured.

After that the number is one-directional. `doctor` walks the default branch's history of
`.claude/maintainerd.json` and reports any commit that lowered the floor, naming it. Raising the
floor to the currently measured value is **suggested, never applied**: a ratchet that tightens
itself turns an unrelated red build into a mystery.

### Exemption

**A repo with no coverage gate sets `commands.coverage: null` and carries no `coverage` block.**
That is a complete exemption, not a floor of zero: no CI step, no gate, and `doctor` skips check 13
entirely rather than reporting an un-adopted ratchet forever. Config repos, static sites and
docs-only repos are exempt for the same honest reason — there is nothing under test.

An **absent** `coverage` block in a repo whose `commands.coverage` is non-null means something
different: the ratchet applies here and has not been adopted yet. `doctor` reports that as one
finding naming `/bootstrap --adopt`, never as a ratchet violation.

### The profile side

A [workspace](#workspace-scope-the-workspace-block) that governs several repos from one
repo profile carries the *policy* there, per language, while the measured number stays in each
repo:

```jsonc
"languages": {
  "python-service": {
    "coverage": { "mode": "ratchet", "target": 70 },   // target is aspirational; it gates nothing
    "commands": { "coverage": "uv run pytest --cov --cov-report=json:coverage-summary.json" }
  },
  "shell": { "coverage": null }                        // complete exemption, as above
}
```

The full profile contract — its shape, the `defaults` + language + override resolution, and what it
deliberately does not govern — is a document of its own, `profile-schema.md`, shipped beside this one
in **maintainerd-core**. It is named rather than linked here because this file is vendored into every
plugin that reads it, and the profile is core's alone: a link would resolve in core's copy and dangle
in the other six.

`mode: "ratchet"` is the only mode: the effective floor is whatever the repo measured at adoption
and may only rise. `target` records where the coverage should land and is never a gate — a number
that fails a build has to be one the repo has already met. `coverage: null` exempts every repo of
that language, and any `commands.coverage` left in the merged block is ignored.

---

## Guidelines files

Long-form, judgment-heavy rules don't belong in JSON. They live in markdown files named by
`guidelines.*` and are read by the skills as prose.

| File | Read by | Holds |
| --- | --- | --- |
| `coding.md` | `audit-architecture`, `auto-dev`'s self-review, any reviewer you point at it | The coding standards a senior reviewer enforces here — error-handling conventions, logging (`logger` vs `print`/`console`), typing expectations, naming, banned patterns. |
| `testing.md` | `audit-tests`, `auto-dev`'s self-review, any reviewer you point at it | Test conventions — the DB/fixture pattern, what may and may not be mocked, isolation rules, assertion expectations, naming. |
| `invariants.md` | `audit-architecture` | The **load-bearing, repo-specific invariants** that CI doesn't catch. This is the file that replaces the hardcoded repo-specific prose the old per-repo audits carried (e.g. pepper's `app.state` lifespan wiring + `SecretStr` rule; an Obsidian plugin's "use `plugin.logger`, never `console`" + "don't touch the generated-help file"). The audit reads each rule here and checks the diff against it. |
| `release.md` *(optional)* | `release` | Repo-specific release gates and caveats: a runtime/smoke test the unit suite can't cover, dependency caveats, release-name formatting a registry enforces, notes-rendering quirks, artifact specifics (e.g. an Obsidian plugin's live-transport smoke gate + the "release title must contain full X.Y.Z" rule). |

A skill that finds a guidelines file missing or still full of `TODO` markers should note that in
its report (the rule coverage is only as good as these files) and proceed with the
language-generic checks it can still perform.

---

## User-level config

Almost everything above is **repo-scoped** — it lives in each repo's `.claude/maintainerd.json`,
because it describes *that repo*. A few settings are **user-scoped**: they're the same across every
repo the user works in, so pinning them per-repo would be redundant and wrong. Those live in a
**user-level** file at `~/.claude/maintainerd.json`, read once regardless of which repo you're in.

Today this holds the `journal` category's vault, and the `deploy` category's production host:

```jsonc
// ~/.claude/maintainerd.json  (per-user, not checked into any repo)
{
  "journal": {
    "vault":        "/Users/you/Obsidian/my-vault", // Obsidian vault root — required by `worklog`
    "projectsGlob": "Projects/**",                   // where project folders live (optional; default "Projects/**")
    "sweep": {                                       // optional; read only by `worklog --daily`
      "repos": [                                     // the repos one daily sweep covers
        { "repo": "my-org/app",    "project": "App" },   // project: folder under projectsGlob; optional,
        { "repo": "my-org/worker", "project": "App" }    // defaults to a folder named like the repo
      ]
    }
  },
  "deploy": {
    "prodHost": "prod-01.your-tailnet.ts.net" // fills the `{prodHost}` placeholder in every
                                               // repo's `deploy.versionz` template — required only
                                               // by the repo-ops `deployed-check` reference, and
                                               // only for a repo whose template actually uses it
  }
}
```

The split rule: **repo-scoped settings → repo config; user-scoped settings → user config.** `worklog`
bridges them — it reads the vault from here, and the *optional* per-repo `journal.project`/`hubNote`
pointer (above) from the repo config to know which vault project *this* repo maps to. `journal.sweep.repos`
is the one place a repo list lives for `worklog --daily`: a headless sweep has no meaningful working
directory, so it cannot learn its repos from one. Several repos may name the same `project`; the daily
note keeps one bullet per project, so their PRs share it. Absent, a sweep covers the current repo only. If the user-level
file or `journal.vault` is absent, `worklog` asks for the vault path and offers to write it here.

The same split is why `deploy.prodHost` lives here rather than in any repo's `deploy.versionz`: the
host is the same physical machine for every repo on it, and a real hostname is exactly the kind of
value this file's own preamble says never to check in — it belongs in the per-user file precisely
because it must **not** be checked into a repo. A repo's `deploy.versionz` template carries only the
literal placeholder `{prodHost}`; a loopback template (`http://127.0.0.1:<port>/versionz`) needs no
substitution at all and resolves the same with or without this key set.

A sample lives alongside this file as [`example-user.json`](example-user.json).

---

## Worked examples

A complete pepper (`python`) and obsidian-gemini (`typescript`) repo config live alongside this file
as [`example-pepper.json`](example-pepper.json) and [`example-obsidian.json`](example-obsidian.json),
and a user-level config as [`example-user.json`](example-user.json). An umbrella repo carrying a
`workspace` block lives as [`example-workspace.json`](example-workspace.json). They double as the
round-trip fixtures the verification step checks the schema against.

---

## Workspace scope: the `workspace` block

An **optional top-level block that belongs only in an umbrella repo** — a repo whose job is to hold
the other repos rather than to hold code. **Its presence is what makes a directory a workspace.**
A repo without it is just a repo, and every `--workspace` flag below refuses to run there rather
than guessing a repo list from what happens to be checked out.

```jsonc
{
  "workspace": {
    "contractVersion": 1,       // shape of `repos`; see "The versioned contract" below
    "org": "my-org",            // GitHub org (or user) the repos live under
    "root": ".",                // where the checkouts live, relative to this repo's root
    "profile": "profiles/repo-profile.json", // optional; the only thing that validates `language`

    // THE repo list. One list, read by every fan-out below and by tools outside maintainerd.
    "repos": [
      { "name": "app",     "repo": "my-org/app",     "language": "python-service", "role": "product" },
      { "name": "worker",  "repo": "my-org/worker",  "language": "python-service", "role": "service" },
      { "name": "site",    "repo": "my-org/site",    "language": "typescript-web", "role": "site" },
      { "name": "infra",   "repo": "my-org/infra",   "language": "shell",          "role": "infra" },
      { "name": "toolkit", "repo": "my-org/toolkit", "language": "none",           "role": "tooling",
        "clone": false }      // tracked, but not checked out here — fan-out skips it
    ]
  }
}
```

A complete umbrella-repo config lives alongside this file as
[`example-workspace.json`](example-workspace.json).

### Fields

| Key | Required | Default | Meaning |
| --- | --- | --- | --- |
| `contractVersion` | no | `1` | Version of the `repos` shape. Absent means "written before versioning" — read as `1`, and `doctor` says so. |
| `org` | yes | — | The GitHub org or user the repos live under. Informational for maintainerd (every entry already carries a full slug); it's what a fan-out tool uses to construct calls the list doesn't spell out. |
| `root` | no | `"."` | Directory holding the checkouts, relative to the umbrella repo root. Repo `name` is the directory name under it, so `app` is checked out at `<root>/app`. |
| `profile` | no | `null` | Path (repo-root-relative) to a repo-profile JSON. Absent → nothing validates `language`, and `doctor` reports that rather than implying the values are checked. |
| `repos[].name` | yes | — | Short name; **unique across the list**, and the checkout's directory name. Must be a single path segment — no `/`, no `.` or `..`. |
| `repos[].repo` | yes | — | GitHub `owner/name`, the same shape as the top-level `repo` key. This, not `name`, is what every `gh --repo` gets. |
| `repos[].language` | no | `null` | A **profile** language key (`python-service`, `typescript-web`, `shell`, `none`, …) — *not* the top-level `language` key, which is the narrower `python`/`typescript` the audits switch on. Meaningful only against a `profile`. |
| `repos[].role` | no | `null` | An opaque label for the humans and for downstream tooling (`product`, `service`, `site`, `infra`, `tooling`). Maintainerd never branches on it. |
| `repos[].clone` | no | `true` | Whether this repo is checked out in the workspace by default. |

**Why one list and not a `repos.toml`.** A second file is a second thing to drift. The repo list
lives in the config every skill already reads.

**`language` here is not the top-level `language`.** The top-level key selects language-specific
audit rules (`python` | `typescript` get dedicated ones; anything else is open, see above). A `repos[].language` is a key into the *profile's*
language table, which is a larger vocabulary (it names build/CI shapes, and includes
`none` for a repo that is tracked but not built). They are deliberately separate namespaces; a repo
config carries the first, the workspace list carries the second.

### `clone` semantics

`clone` answers exactly one question: **is this repo checked out in the workspace?**

- **`clone: true` (the default, and what an absent key means)** — the repo is expected at
  `<root>/<name>`. Every `--workspace` fan-out runs there.
- **`clone: false`** — the repo is *tracked but not checked out*. It stays in the list because the
  list is the org's inventory: an inventory that omits a repo is how a repo ends up ungoverned. Fan-out
  **never** runs in it (there is nothing to run in), and `doctor` still validates its list entry —
  unique name, resolvable slug, known `language` — because those are properties of the entry, not of
  a working tree.

Two things `clone` does *not* mean. It is **not** "unimportant" — a `clone: false` repo is still
audited by anything that works over the GitHub API. And it is **not** a lock: checking the repo out
by hand is fine, and a checkout that exists for a `clone: false` entry is not a finding. The key
records the default for a fresh workspace, not a prohibition.

Conversely, a `clone: true` repo whose directory is **missing** is a finding, not a silent skip — a
fan-out that quietly covers four of six repos and reports a clean run is worse than one that says
which two it couldn't reach.

### The versioned contract

`workspace.repos` is **a published interface, not an implementation detail.** Tools that are not
maintainerd read it directly — a fan-out automation, a CI job, a dashboard — precisely so they don't
have to import maintainerd or re-derive the repo list. That makes its shape a compatibility
surface, and `contractVersion` is what lets a reader tell whether it still understands it.

**Rules for readers:**

- **Ignore keys you don't recognize.** Entries gain optional keys over time; a reader that rejects
  unknown keys breaks on every additive change.
- **Check `contractVersion` before parsing, and refuse a version you don't know** rather than
  guessing. An absent `contractVersion` means `1`.
- Treat `repo` as identity. `name` is a local label (a directory name); the slug is the thing that
  identifies the repo everywhere else.

**Rules for writers (this schema):**

- Adding an **optional** key, to the block or to an entry, does **not** bump `contractVersion` —
  that's what the "ignore unknown keys" rule buys.
- Removing a key, renaming one, making an optional key required, or changing what an existing key
  means **does** bump it. Repurposing a key without a bump is the one change that silently corrupts
  every downstream reader, so it is never done.

**Version 1 guarantees:** `repos` is an array of objects; every entry has a `name` (unique, a single
path segment) and a `repo` (`owner/name`); `language`, `role` and `clone` are optional with the
defaults in the field table; `clone` defaults to `true`.

### Fan-out: the `--workspace` flag

`doctor`, `review-queue` and `daily-update` each accept `--workspace`. It is **not a new skill and
not new per-repo behavior**: the skill runs exactly as it always does, once per listed repo, and
emits one combined report instead of one report.

The rules are the same for all three:

1. **The flag requires the block.** No `workspace` block in the current repo's config → stop and say
   so ("this repo isn't a workspace; run me without `--workspace`, or add a `workspace` block").
   Never infer a repo list from sibling directories.
2. **`clone: false` entries are skipped**, and named in the report as skipped-by-config.
3. **A missing checkout is a finding, not a skip.** For a `clone: true` entry, `<root>/<name>` must
   exist and be a git working tree; if it isn't, report that repo as unreachable and carry on.
4. **Each repo is read with its own `.claude/maintainerd.json`.** Never carry a value across the
   boundary — label names, markers, branch prefixes and default branches all differ per repo, and a
   cross-applied value is how a skill labels the wrong repo's issue. A listed repo with no config of
   its own is reported as "not bootstrapped", not defaulted.
5. **No recursion.** Only the current repo's block is expanded. A listed repo that carries a
   `workspace` block of its own is treated as an ordinary repo.
6. **The umbrella repo is included only if it lists itself.** The list is the list.
7. **One repo failing never aborts the rest.** Capture the error against that repo, continue, and
   report it. A fan-out that dies on repo two has told you less than no fan-out at all.
8. **One combined report**, grouped by repo, with a workspace-level summary line. Per-repo output
   keeps its usual shape underneath.

**The umbrella exemption.** An umbrella repo holds config and docs, not code, so the source-tree
checks don't apply to it. When a config carries a `workspace` block **and** its top-level `language`
is `"none"`, `doctor` skips its source/tests path checks and its command checks and reports them as
`n/a (umbrella repo)`. Everything else — JSON validity, guidelines, labels, rosters — is checked
normally. This exemption is scoped to that pair of conditions; it never applies to a listed repo.
