#!/usr/bin/env bash
#
# Tests for the repo-profile helpers in plugins/core/scripts/.
#
# The profile is the standard a whole fleet of repos is held to, and these two scripts are
# what `new-repo` writes from and what `doctor --profile` reports from. So the cases that
# matter most are the ones where a bug would make a WRONG standard look applied: an
# explicit `null` read as an absent key (which would gate a repo everyone agreed was
# exempt), a required check silently dropped, a failed API read rendered as a settings
# difference somebody would then paste. Every one of those must be caught here rather than
# by a maintainer reading a drift issue.
#
#   ./scripts/test-profile.sh
#
# Requires: bash 3.2+, jq. No network — settings-diff.sh reads files by design, which is
# what makes the whole GitHub-settings diff testable offline.

set -uo pipefail
export LC_ALL=C

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RESOLVE="$ROOT/plugins/core/scripts/profile-resolve.sh"
DIFF="$ROOT/plugins/core/scripts/settings-diff.sh"
EXAMPLE="$ROOT/plugins/core/references/example-profile.json"

pass=0
fail=0
output=""
errout=""
status=0

ok()  { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL %s\n' "$1"; [ $# -lt 2 ] || printf '       %s\n' "$2"; }

# run <cmd...> -> sets $status, $output (stdout) and $errout (stderr).
# Kept apart on purpose: profile-resolve.sh prints JSON on stdout and diagnostics on
# stderr, and a test harness that merges them can'''t tell a resolved profile from a
# warning printed beside one — which is exactly the case being tested below.
run() {
  errfile="$(mktemp "${TMPDIR:-/tmp}/maintainerd-profile-err.XXXXXX")"
  output="$("$@" 2>"$errfile")"; status=$?
  errout="$(cat "$errfile")"; rm -f "$errfile"
}

expect_status() {
  local label="$1" want="$2"
  if [ "$status" = "$want" ]; then ok "$label"; else bad "$label" "expected exit $want, got $status: $output"; fi
}

# Matches against stdout and stderr together: a finding is a finding wherever it printed.
expect_match() {
  local label="$1" pattern="$2"
  case "$output$errout" in
    *"$pattern"*) ok "$label" ;;
    *) bad "$label" "expected '$pattern' in: $output" ;;
  esac
}

expect_no_match() {
  local label="$1" pattern="$2"
  case "$output$errout" in
    *"$pattern"*) bad "$label" "did not expect '$pattern' in: $output" ;;
    *) ok "$label" ;;
  esac
}

# expect_jq <label> <jq filter over $output>
expect_jq() {
  local label="$1" filter="$2"
  if printf '%s' "$output" | jq -e "$filter" >/dev/null 2>&1; then ok "$label"
  else bad "$label" "filter '$filter' failed against: $output"; fi
}

scratch() { mktemp -d "${TMPDIR:-/tmp}/maintainerd-profile.XXXXXX"; }
d="$(scratch)"
trap 'rm -rf "$d"' EXIT INT TERM

echo "both scripts parse"

# Both scripts embed a long single-quoted jq program, where one unescaped apostrophe in a
# comment silently ends the quote and turns the rest of the program into shell. `bash -n`
# catches that in a millisecond; without it the symptom is twenty unrelated assertion
# failures.
for script in "$RESOLVE" "$DIFF"; do
  run bash -n "$script"
  expect_status "$(basename "$script") is syntactically valid shell" 0
done

echo "profile-resolve.sh — shape"

run "$RESOLVE" --profile "$EXAMPLE" --validate
expect_status "the shipped example profile validates" 0
expect_match  "and says which version and how many languages" "v1, 4 languages"

run "$RESOLVE" --profile "$d/nope.json" --validate
expect_status "a missing profile is an error, not an empty standard" 1

printf 'not json{' > "$d/broken.json"
run "$RESOLVE" --profile "$d/broken.json" --validate
expect_status "malformed JSON fails closed" 1

printf '[]' > "$d/array.json"
run "$RESOLVE" --profile "$d/array.json" --validate
expect_status "a JSON array is not a profile" 1

jq '.profileVersion = 2' "$EXAMPLE" > "$d/future.json"
run "$RESOLVE" --profile "$d/future.json" --validate
expect_status "a newer profileVersion is refused, not guessed at" 1
expect_match  "and says to upgrade rather than downgrade the read" "upgrade maintainerd"

jq '.languages["shell"].private = false' "$EXAMPLE" > "$d/fixedkey.json"
run "$RESOLVE" --profile "$d/fixedkey.json" --validate
expect_status "a language block carrying a fixed org-wide key is an error" 1
expect_match  "naming the key" 'languages.shell carries "private"'

jq '.repoOverrides["site"].labels = ["extra"]' "$EXAMPLE" > "$d/ovkey.json"
run "$RESOLVE" --profile "$d/ovkey.json" --validate
expect_status "so is an override carrying one" 1
expect_match  "naming the block" 'repoOverrides.site carries "labels"'

jq '.languages["shell"].coverage = {"mode": "floor", "target": 80}' "$EXAMPLE" > "$d/mode.json"
run "$RESOLVE" --profile "$d/mode.json" --validate
expect_status "ratchet is the only coverage mode" 1
expect_match  "and the message says so" '"ratchet" is the only mode'

jq '.languages = {}' "$EXAMPLE" > "$d/nolangs.json"
run "$RESOLVE" --profile "$d/nolangs.json" --validate
expect_status "an empty languages table resolves nothing" 1

jq '.languages["shell"].requiredChecks = "ci"' "$EXAMPLE" > "$d/badchecks.json"
run "$RESOLVE" --profile "$d/badchecks.json" --validate
expect_status "requiredChecks must be an array" 1

echo "profile-resolve.sh — shape: files.prTemplateHeadings / files.prTemplateSource"

# These two are read by value TYPE downstream (pr-template-check.sh), not by presence, so a
# malformed one must be rejected here rather than pass through resolution and be read as
# "not set" — jq's `//` treats `false` the same as absent, which is exactly the shape a
# maintainer typo (or a profile generated by something other than a human) could produce.
jq '.defaults.files.prTemplateHeadings = "## Human overview"' "$EXAMPLE" > "$d/headings-scalar.json"
run "$RESOLVE" --profile "$d/headings-scalar.json" --validate
expect_status "prTemplateHeadings must be an array, not a bare string" 1
expect_match "naming the key" "defaults.files.prTemplateHeadings must be an array"

# A heading with an embedded newline would be read downstream as two headings (pr-template-check.sh
# reads `jq -r` output line by line), so one element could be satisfied by two separate lines.
jq '.defaults.files.prTemplateHeadings = ["## Human overview\n## AI reviewer"]' "$EXAMPLE" > "$d/headings-newline.json"
run "$RESOLVE" --profile "$d/headings-newline.json" --validate
expect_status "a heading containing a newline is rejected" 1
expect_match "naming the key" "defaults.files.prTemplateHeadings must be an array"

jq '.defaults.files.prTemplateHeadings = [1, 2]' "$EXAMPLE" > "$d/headings-numbers.json"
run "$RESOLVE" --profile "$d/headings-numbers.json" --validate
expect_status "an array of the wrong element type is still rejected" 1

jq '.defaults.files.prTemplateHeadings = ["## ok", ""]' "$EXAMPLE" > "$d/headings-emptyelem.json"
run "$RESOLVE" --profile "$d/headings-emptyelem.json" --validate
expect_status "an empty-string element is rejected — non-empty per element" 1

jq '.defaults.files.prTemplateHeadings = []' "$EXAMPLE" > "$d/headings-empty.json"
run "$RESOLVE" --profile "$d/headings-empty.json" --validate
expect_status "an empty array is valid shape (a profile with nothing to check, oddly written)" 0

jq '.defaults.files.prTemplateSource = false' "$EXAMPLE" > "$d/source-false.json"
run "$RESOLVE" --profile "$d/source-false.json" --validate
expect_status "prTemplateSource: false is rejected, not read as absent" 1
expect_match "naming the key" "defaults.files.prTemplateSource must be a non-empty string"

jq '.defaults.files.prTemplateSource = ""' "$EXAMPLE" > "$d/source-empty.json"
run "$RESOLVE" --profile "$d/source-empty.json" --validate
expect_status "prTemplateSource: an empty string is rejected too" 1

jq '.defaults.files.prTemplateSource = 42' "$EXAMPLE" > "$d/source-number.json"
run "$RESOLVE" --profile "$d/source-number.json" --validate
expect_status "prTemplateSource: a number is rejected" 1

jq 'del(.defaults.files.prTemplateHeadings, .defaults.files.prTemplateSource)' "$EXAMPLE" > "$d/nokeys.json"
run "$RESOLVE" --profile "$d/nokeys.json" --validate
expect_status "neither key set at all is still valid — both are optional" 0

echo "profile-resolve.sh — shape: repoOverrides visibility"

jq '.repoOverrides["site"].visibility = "private"' "$EXAMPLE" > "$d/vis-private.json"
run "$RESOLVE" --profile "$d/vis-private.json" --validate
expect_status "visibility \"private\" in a repoOverrides entry validates" 0
run "$RESOLVE" --profile "$EXAMPLE" --validate
expect_status "and so does \"public\", as the shipped example carries it" 0

for bad_value in '"internal"' 'true' 'null' '{"a":1}'; do
  jq --argjson v "$bad_value" '.repoOverrides["site"].visibility = $v' "$EXAMPLE" > "$d/vis-bad.json"
  run "$RESOLVE" --profile "$d/vis-bad.json" --validate
  expect_status "visibility $bad_value is rejected" 1
  expect_match  "naming the block and the value" \
    "repoOverrides.site.visibility is $(printf '%s' "$bad_value" | jq -c .), expected \"public\" or \"private\""
done

jq '.languages["shell"].visibility = "public"' "$EXAMPLE" > "$d/vis-lang.json"
run "$RESOLVE" --profile "$d/vis-lang.json" --validate
expect_status "visibility in a language block is rejected" 1
expect_match  "with the language-specific message" \
  'languages.shell carries "visibility", which is legal only in a repoOverrides entry'
expect_no_match "and not the generic fixed-org-wide one" 'languages.shell carries "visibility", which is fixed'

jq '.defaults.visibility = "public"' "$EXAMPLE" > "$d/vis-defaults.json"
run "$RESOLVE" --profile "$d/vis-defaults.json" --validate
expect_status "visibility in defaults is rejected" 1
expect_match  "naming defaults.private as the fleet-wide value" 'defaults carries "visibility" — the fleet-wide value is defaults.private'

jq '.repoOverrides["site"].private = false' "$EXAMPLE" > "$d/vis-private-key.json"
run "$RESOLVE" --profile "$d/vis-private-key.json" --validate
expect_status "private in an override is still rejected" 1
expect_match  "with today's message" 'repoOverrides.site carries "private", which is fixed org-wide'
expect_match  "and a pointer to visibility" 'To declare this one repo public, use "visibility": "public"'
run "$RESOLVE" --profile "$d/fixedkey.json" --validate
expect_no_match "private in a language block gets no pointer" 'To declare this one repo public'

jq '.languages["shell"].visibility = "x" | .defaults.visibility = "x" | .repoOverrides["site"].visibility = "x"' "$EXAMPLE" > "$d/vis-all.json"
run "$RESOLVE" --profile "$d/vis-all.json" --validate
expect_match  "all problems are reported in one pass (language)" 'languages.shell carries "visibility"'
expect_match  "(defaults)" 'defaults carries "visibility"'
expect_match  "(override)" 'repoOverrides.site.visibility is "x"'

echo "profile-resolve.sh — resolution"

run "$RESOLVE" --profile "$EXAMPLE" --repo my-org/worker --language typescript-web
expect_status "a repo with no override resolves" 0
expect_jq "and reports that no override applied" '.overrideKey == null'
expect_jq "fixed keys come from defaults" '.effective.private == true'
expect_jq "the language's checks are the effective checks" '.effective.requiredChecks == ["ci"]'
expect_jq "and its coverage policy is inherited" '.effective.coverage.target == 50'

run "$RESOLVE" --profile "$EXAMPLE" --repo my-org/app --language python-service
expect_status "an override resolves" 0
expect_jq "requiredChecks are ADDITIVE across language and override" \
  '.effective.requiredChecks == ["ci","docs","migration-collision","docker-smoke"]'
expect_jq "and deduplicated — the override repeated \"ci\"" \
  '([.effective.requiredChecks[] | select(. == "ci")] | length) == 1'
expect_jq "an override that names only requiredChecks leaves coverage alone" \
  '.effective.coverage.target == 70'

run "$RESOLVE" --profile "$EXAMPLE" --repo my-org/site --language typescript-web
expect_status "the exempt repo resolves" 0
expect_jq "an explicit null in an override beats the language's ratchet" '.effective.coverage == null'
expect_jq "commands merge key by key — test is the override's" \
  '.effective.commands.test == "npm run build && npm run linkcheck"'
expect_jq "...and lint is still the language's" '.effective.commands.lint == "npm run lint"'
expect_jq "a coverage exemption nulls commands.coverage wherever it came from" \
  '.effective.commands.coverage == null'

run "$RESOLVE" --profile "$EXAMPLE" --repo my-org/nothing-special --language shell
expect_jq "a language-level coverage null is an exemption too" '.effective.coverage == null'
# The literal is the profile's command text, not something to expand here.
# shellcheck disable=SC2016
expect_jq "and the shell lint command survives shell-quoting through jq" \
  '.effective.commands.lint == "shellcheck -x $(git ls-files '"'"'*.sh'"'"')"'

run "$RESOLVE" --profile "$EXAMPLE" --repo my-org/app --language no-such-language
expect_status "an unknown language is an error, never a fallback to defaults" 1
expect_match  "and the message lists the keys that do exist" "python-service, typescript-web, shell, none"

echo "profile-resolve.sh — files.prTemplateHeadings / files.prTemplateSource are opaque values"

# Neither key is one of the four resolvable keys, so they live only in `defaults` and pass
# straight through the merge untouched — maintainerd learns that the keys exist, never what
# a fleet put in them. The shipped example carries both; these assertions are the only place
# that would notice a resolver that started interpreting, dropping, or defaulting them.
run "$RESOLVE" --profile "$EXAMPLE" --repo my-org/worker --language typescript-web
expect_status "a repo resolves fine with both optional keys present in the profile" 0
expect_jq "prTemplateHeadings passes through as the array the profile wrote" \
  '.effective.files.prTemplateHeadings == ["## Human overview", "## AI reviewer"]'
expect_jq "prTemplateSource passes through as the exact string, unresolved and unmodified" \
  '.effective.files.prTemplateSource == "references/pr-template.md"'

# A profile that doesn't set them must not have them invented — an absent key means "today's
# existence-only check", not "empty list" or "null", either of which a consumer could read as
# an explicit (and different) instruction.
jq 'del(.defaults.files.prTemplateHeadings, .defaults.files.prTemplateSource)' "$EXAMPLE" > "$d/noheadings.json"
run "$RESOLVE" --profile "$d/noheadings.json" --repo my-org/worker --language typescript-web
expect_status "and a profile that omits them resolves too" 0
expect_jq "prTemplateHeadings stays absent rather than defaulting to something" \
  '(.effective.files | has("prTemplateHeadings")) | not'
expect_jq "so does prTemplateSource" '(.effective.files | has("prTemplateSource")) | not'

# repoOverrides.visibility: effective.private follows it, effective.visibility is present
# exactly when an override set it.
run "$RESOLVE" --profile "$EXAMPLE" --repo my-org/cli --language shell
expect_status "a repo with a visibility override resolves" 0
expect_jq "private follows the override" '.effective.private == false'
expect_jq "and visibility is carried" '.effective.visibility == "public"'
run "$RESOLVE" --profile "$EXAMPLE" --repo my-org/worker --language typescript-web
expect_jq "a repo without the override keeps defaults.private" '.effective.private == true'
expect_jq "and has no visibility key at all" '.effective | has("visibility") | not'
run "$RESOLVE" --profile "$EXAMPLE" --repo my-org/site --language typescript-web
expect_jq "an override without visibility leaves it absent" '.effective | has("visibility") | not'
jq '.defaults.private = false | .repoOverrides["site"].visibility = "private"' "$EXAMPLE" > "$d/vis-privdef.json"
run "$RESOLVE" --profile "$d/vis-privdef.json" --repo my-org/site --language typescript-web
expect_jq "private by override in a public-by-default fleet resolves to private" \
  '.effective.private == true and .effective.visibility == "private"'
jq '.repoOverrides["my-org/cli"] = {"visibility": "private"}' "$EXAMPLE" > "$d/vis-slug.json"
run "$RESOLVE" --profile "$d/vis-slug.json" --repo my-org/cli --language shell
expect_jq "the full-slug override key wins over the short name" \
  '.overrideKey == "my-org/cli" and .effective.private == true'
run "$RESOLVE" --profile "$d/vis-slug.json" --repo other-org/cli --language shell
expect_jq "and the short-name key still applies to a different org's repo" '.overrideKey == "cli"'

# A `languages` or `repoOverrides` block is not allowed to carry `files` at all — the same
# mechanism the `private` case above exercises, just naming the block these two keys
# actually live in, since that's the one a real profile edit is most likely to get wrong.
jq '.languages["shell"].files = {"prTemplateHeadings": ["## x"]}' "$EXAMPLE" > "$d/filesinlang.json"
run "$RESOLVE" --profile "$d/filesinlang.json" --validate
expect_status "files is fixed org-wide too — a language block may not carry it" 1
expect_match  "naming the key and the block" 'languages.shell carries "files"'

# A profile carrying both a short-name and a full-slug key for one repo: the slug wins,
# and the duplication is called out rather than silently resolved.
jq '.repoOverrides["my-org/site"] = {"requiredChecks": ["ci","slug-only"]}' "$EXAMPLE" > "$d/dupe.json"
run "$RESOLVE" --profile "$d/dupe.json" --repo my-org/site --language typescript-web
expect_status "a slug-keyed override resolves" 0
expect_jq "the full slug wins over the short name" '.overrideKey == "my-org/site"'
expect_jq "so the slug entry's checks are the effective ones" \
  '.effective.requiredChecks == ["ci","slug-only"]'
expect_match "and the duplication is reported" "two repoOverrides keys resolve to the same repo"

# `mergeQueue` and `protection` are resolvable: a repo's override (or a language block) may
# carry them, and they merge key by key so an override names only the sub-key it changes.
jq '.repoOverrides["site"].mergeQueue = {"enabled": false}
    | .repoOverrides["site"].protection = {"enforceAdmins": true}' "$EXAMPLE" > "$d/mq-prot.json"
run "$RESOLVE" --profile "$d/mq-prot.json" --validate
expect_status "a repo override may carry mergeQueue and protection" 0
run "$RESOLVE" --profile "$d/mq-prot.json" --repo my-org/site --language typescript-web
expect_jq "the override turns the queue off..." '.effective.mergeQueue.enabled == false'
expect_jq "...but the queue's other keys are still the defaults'" '.effective.mergeQueue.mergeMethod == "squash"'
expect_jq "the protection override changes only the sub-key it names" \
  '(.effective.protection.enforceAdmins == true) and (.effective.protection.requiredLinearHistory == true)
   and (.effective.protection.requiredReviews.count == 1)'
run "$RESOLVE" --profile "$d/mq-prot.json" --repo my-org/app --language python-service
expect_jq "a repo without the override still gets the fleet's values" \
  '(.effective.mergeQueue.enabled == true) and (.effective.protection.enforceAdmins == false)'

jq '.languages["shell"].mergeQueue = {"enabled": false}' "$EXAMPLE" > "$d/mq-lang.json"
run "$RESOLVE" --profile "$d/mq-lang.json" --repo my-org/nothing-special --language shell
expect_jq "a language block may carry mergeQueue too" '.effective.mergeQueue.enabled == false'

jq '.repoOverrides["site"].mergeQueue = null' "$EXAMPLE" > "$d/mq-null.json"
run "$RESOLVE" --profile "$d/mq-null.json" --validate
expect_status "a null mergeQueue is rejected — there is no exemption, only a declared value" 1
expect_match  "naming the key" 'repoOverrides.site.mergeQueue must be an object'
# Sub-keys are typed too: jq reads any string as true, so "false" would silently mean on.
jq '.repoOverrides["site"].mergeQueue = {"enabled": "false"}' "$EXAMPLE" > "$d/mq-strbool.json"
run "$RESOLVE" --profile "$d/mq-strbool.json" --validate
expect_status "a string where mergeQueue.enabled wants a boolean is rejected" 1
expect_match  "naming the sub-key" 'repoOverrides.site.mergeQueue.enabled must be a boolean'
jq '.repoOverrides["site"].mergeQueue = {"mergeMethod": "fast-forward"}' "$EXAMPLE" > "$d/mq-method.json"
run "$RESOLVE" --profile "$d/mq-method.json" --validate
expect_status "an unknown merge method is rejected" 1
jq '.repoOverrides["site"].protection = {"enforceAdmins": "yes", "requiredReviews": {"count": -1, "dismissStale": 1}}' "$EXAMPLE" > "$d/prot-types.json"
run "$RESOLVE" --profile "$d/prot-types.json" --validate
expect_status "mistyped protection sub-keys are rejected" 1
expect_match  "a non-boolean flag is named" 'repoOverrides.site.protection.enforceAdmins must be a boolean'
expect_match  "a negative count is named" 'protection.requiredReviews.count must be an integer of at least 0'
expect_match  "a non-boolean nested flag is named" 'protection.requiredReviews.dismissStale must be a boolean'
jq '.defaults.mergeQueue.enabled = "false"' "$EXAMPLE" > "$d/mq-default-str.json"
run "$RESOLVE" --profile "$d/mq-default-str.json" --validate
expect_status "the same typing applies to defaults" 1
expect_match  "naming it" 'defaults.mergeQueue.enabled must be a boolean'
jq '.repoOverrides["site"].protection = "strict"' "$EXAMPLE" > "$d/prot-str.json"
run "$RESOLVE" --profile "$d/prot-str.json" --validate
expect_status "a non-object protection is rejected" 1
expect_match  "naming the key" 'repoOverrides.site.protection must be an object'

run "$RESOLVE" --profile "$EXAMPLE" --languages
expect_match "--languages lists the keys" "typescript-web"

run "$RESOLVE" --profile "$EXAMPLE" --repo my-org/app
expect_status "resolving without a language is a usage error" 2

echo "settings-diff.sh"

"$RESOLVE" --profile "$EXAMPLE" --repo my-org/app --language python-service > "$d/eff-app.json"
"$RESOLVE" --profile "$EXAMPLE" --repo my-org/site --language typescript-web > "$d/eff-site.json"

# A fully conformant repo.
cat > "$d/repo-ok.json" <<'JSON'
{"private": true, "allow_squash_merge": true, "allow_merge_commit": false,
 "allow_rebase_merge": false, "delete_branch_on_merge": true}
JSON
cat > "$d/prot-ok.json" <<'JSON'
{"required_status_checks": {"strict": false, "contexts": ["ci","docs","migration-collision","docker-smoke"]},
 "enforce_admins": {"enabled": false},
 "required_pull_request_reviews": {"required_approving_review_count": 1, "dismiss_stale_reviews": true},
 "required_linear_history": {"enabled": true},
 "allow_force_pushes": {"enabled": false},
 "allow_deletions": {"enabled": false}}
JSON
cat > "$d/rules-ok.json" <<'JSON'
[{"id": 1, "enforcement": "active",
  "rules": [{"type": "merge_queue", "parameters": {"merge_method": "SQUASH"}}]}]
JSON
jq '.effective.labels + ["a-label-the-profile-never-heard-of"]' "$d/eff-app.json" > "$d/labels-ok.json"

run "$DIFF" --repo my-org/app --effective "$d/eff-app.json" \
  --repo-settings "$d/repo-ok.json" --protection "$d/prot-ok.json" \
  --rulesets "$d/rules-ok.json" --labels "$d/labels-ok.json"
expect_status "a conformant repo exits 0" 0
expect_match  "and reports no differences" "Summary: 0 difference(s)"
expect_no_match "a label the profile doesn't name is NOT drift" "a-label-the-profile-never-heard-of"
expect_no_match "and no protection PUT is printed when nothing differs" "method PUT"
expect_match  "the unenforceable key is named rather than passed silently" "countsBotApproval"

# Nothing read at all: every section is "couldn't verify", and that is not a difference.
run "$DIFF" --repo my-org/app --effective "$d/eff-app.json"
expect_status "reads that never happened are not differences" 0
expect_match  "protection is reported unverified" "branch protection on main not read"
expect_match  "and so are the rulesets" "rulesets not read"
expect_no_match "nothing is reported as FAIL" "FAIL"

# A repo that differs on every axis.
cat > "$d/repo-bad.json" <<'JSON'
{"private": false, "allow_squash_merge": true, "allow_merge_commit": true,
 "allow_rebase_merge": true, "delete_branch_on_merge": false}
JSON
cat > "$d/prot-bad.json" <<'JSON'
{"required_status_checks": {"strict": true, "contexts": ["ci","stale-check"]},
 "enforce_admins": {"enabled": true},
 "required_pull_request_reviews": {"required_approving_review_count": 0, "dismiss_stale_reviews": false},
 "required_linear_history": {"enabled": false},
 "allow_force_pushes": {"enabled": true},
 "allow_deletions": {"enabled": false}}
JSON
echo '[]' > "$d/rules-none.json"
echo '["architecture"]' > "$d/labels-thin.json"

run "$DIFF" --repo my-org/app --effective "$d/eff-app.json" \
  --repo-settings "$d/repo-bad.json" --protection "$d/prot-bad.json" \
  --rulesets "$d/rules-none.json" --labels "$d/labels-thin.json"
expect_status "a drifted repo exits 1" 1
expect_match "the merge-commit difference carries its PATCH call" \
  'gh api --method PATCH "repos/my-org/app" -F allow_merge_commit=false'
expect_match "so does the force-push difference — via the one PUT" "allow_force_pushes is true"
expect_match "a missing required check is named" 'does not require the check "migration-collision"'
expect_match "a check required on the branch but not in the profile warns that the PUT drops it" \
  "would REMOVE it"
expect_match "the merge queue's fix is a ruleset POST, not a protection PUT" \
  'method POST "repos/my-org/app/rulesets"'
expect_match "a missing label carries its create call" \
  "gh label create 'automated' --repo my-org/app"
expect_match "branch protection is fixed by ONE call carrying the whole object" \
  'method PUT "repos/my-org/app/branches/main/protection"'
expect_match "and the reason that call is whole-object is stated" \
  "sending only the diverging key would clear the rest"

# The PUT body must carry the full desired state, not just what differed.
body="$(printf '%s' "$output" | sed -n '/method PUT/,/^  JSON$/p' | sed '1d;$d')"
if printf '%s' "$body" | jq -e '
      (.required_status_checks.contexts == ["ci","docs","migration-collision","docker-smoke"])
      and (.required_linear_history == true) and (.allow_force_pushes == false)
      and (.required_pull_request_reviews.required_approving_review_count == 1)
      and (has("restrictions"))' >/dev/null 2>&1; then
  ok "the PUT body is the complete desired protection"
else
  bad "the PUT body is the complete desired protection" "$body"
fi

# No protection at all is a finding in its own words, not seven key-by-key ones.
echo '{"message": "Branch not protected", "documentation_url": "https://docs.github.com"}' > "$d/prot-404.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-app.json" --protection "$d/prot-404.json"
expect_status "an unprotected branch is a difference" 1
expect_match  "reported as the one fact it is" "has no branch protection at all"

# A failed protection read is NOT an unprotected branch. Same JSON shape, opposite fact:
# reporting drift from a read that never established the current state is how a weekly
# drift issue gets muted, and how a blind replacement gets pasted.
echo '{"message": "Must have admin rights to Repository.", "status": "403"}' > "$d/prot-403.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-app.json" --protection "$d/prot-403.json"
expect_status "a permissions error on the protection read is not a difference" 0
expect_match  "it is reported as a failed read" "returned an error (Must have admin rights"
expect_no_match "and no replacement call is printed from a state nobody read" "method PUT"

# The PUT replaces the whole object, so protections the profile has no opinion on have
# to be carried through — otherwise fixing a merge method silently unlocks a branch.
cat > "$d/prot-extras.json" <<'JSON'
{"required_status_checks": {"strict": false, "contexts": ["ci","docs","migration-collision","docker-smoke"]},
 "enforce_admins": {"enabled": false},
 "required_pull_request_reviews": {"required_approving_review_count": 1, "dismiss_stale_reviews": false,
                                   "require_code_owner_reviews": true, "require_last_push_approval": true},
 "required_linear_history": {"enabled": true},
 "allow_force_pushes": {"enabled": false},
 "allow_deletions": {"enabled": false},
 "required_conversation_resolution": {"enabled": true},
 "block_creations": {"enabled": true},
 "lock_branch": {"enabled": false},
 "restrictions": {"users": [{"login": "a-maintainer"}], "teams": [{"slug": "core"}], "apps": [{"slug": "some-app"}]}}
JSON
run "$DIFF" --repo my-org/app --effective "$d/eff-app.json" --protection "$d/prot-extras.json"
expect_status "the one profile-governed difference is reported" 1
body="$(printf '%s' "$output" | sed -n '/method PUT/,/^  JSON$/p' | sed '1d;$d')"
if printf '%s' "$body" | jq -e '
      (.required_conversation_resolution == true) and (.block_creations == true)
      and (.lock_branch == false)
      and (.restrictions.users == ["a-maintainer"]) and (.restrictions.teams == ["core"])
      and (.restrictions.apps == ["some-app"])
      and (.required_pull_request_reviews.require_code_owner_reviews == true)
      and (.required_pull_request_reviews.require_last_push_approval == true)
      and (.required_pull_request_reviews.dismiss_stale_reviews == true)' >/dev/null 2>&1; then
  ok "the replacement carries through every protection the profile has no opinion on"
else
  bad "the replacement carries through every protection the profile has no opinion on" "$body"
fi

# "Zero approvals required" is a statement about approvals, not about the three other
# safeguards that share the required_pull_request_reviews object.
jq '.effective.protection.requiredReviews.count = 0' "$d/eff-app.json" > "$d/eff-noreview.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-noreview.json" --protection "$d/prot-extras.json"
body="$(printf '%s' "$output" | sed -n '/method PUT/,/^  JSON$/p' | sed '1d;$d')"
if printf '%s' "$body" | jq -e '
      (.required_pull_request_reviews.required_approving_review_count == 0)
      and (.required_pull_request_reviews.require_code_owner_reviews == true)
      and (.required_pull_request_reviews.require_last_push_approval == true)' >/dev/null 2>&1; then
  ok "requiring zero approvals does not null out code-owner review"
else
  bad "requiring zero approvals does not null out code-owner review" "$body"
fi

# A profile with no opinion about a protection key must not switch it off. `//` would:
# it treats false as empty, so every disabled setting would fall through to the default.
jq 'del(.effective.protection.enforceAdmins, .effective.protection.allowDeletions)' \
   "$d/eff-app.json" > "$d/eff-silent.json"
jq '.enforce_admins.enabled = true | .allow_deletions.enabled = true' \
   "$d/prot-extras.json" > "$d/prot-strict.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-silent.json" --protection "$d/prot-strict.json"
body="$(printf '%s' "$output" | sed -n '/method PUT/,/^  JSON$/p' | sed '1d;$d')"
if printf '%s' "$body" | jq -e '(.enforce_admins == true) and (.allow_deletions == true)' >/dev/null 2>&1; then
  ok "a key the profile is silent on keeps the value the branch already had"
else
  bad "a key the profile is silent on keeps the value the branch already had" "$body"
fi

# ...and a profile that explicitly says false still means false, rather than falling
# through to the observed true.
run "$DIFF" --repo my-org/app --effective "$d/eff-app.json" --protection "$d/prot-strict.json"
body="$(printf '%s' "$output" | sed -n '/method PUT/,/^  JSON$/p' | sed '1d;$d')"
if printf '%s' "$body" | jq -e '(.enforce_admins == false) and (.allow_deletions == false)' >/dev/null 2>&1; then
  ok "an explicit false in the profile still wins over the observed value"
else
  bad "an explicit false in the profile still wins over the observed value" "$body"
fi

# Bypass allowances and app-pinned checks both round-trip into the PUT, so they survive
# the replacement rather than being warned about and then dropped by it. A warning above
# a call that still loses the thing is a warning that gets read after the paste.
jq '.required_pull_request_reviews.bypass_pull_request_allowances = {"users":[{"login":"someone"}],"teams":[{"slug":"admins"}],"apps":[]}
    | .required_pull_request_reviews.dismissal_restrictions = {"users":[{"login":"a-maintainer"}],"teams":[],"apps":[{"slug":"an-app"}]}
    | .required_status_checks.checks = [{"context":"ci","app_id":15368},{"context":"docs","app_id":15368}]' \
   "$d/prot-extras.json" > "$d/prot-pinned.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-app.json" --protection "$d/prot-pinned.json"
body="$(printf '%s' "$output" | sed -n '/method PUT/,/^  JSON$/p' | sed '1d;$d')"
if printf '%s' "$body" | jq -e '
      (.required_pull_request_reviews.bypass_pull_request_allowances.users == ["someone"])
      and (.required_pull_request_reviews.bypass_pull_request_allowances.teams == ["admins"])' >/dev/null 2>&1; then
  ok "review bypass allowances survive the replacement"
else
  bad "review bypass allowances survive the replacement" "$body"
fi
# The other actor list in the same object. Dropping it would broaden who may dismiss a
# review — quietly, as a side effect of fixing an unrelated key.
if printf '%s' "$body" | jq -e '
      (.required_pull_request_reviews.dismissal_restrictions.users == ["a-maintainer"])
      and (.required_pull_request_reviews.dismissal_restrictions.apps == ["an-app"])' >/dev/null 2>&1; then
  ok "so do dismissal restrictions, translated to logins and slugs"
else
  bad "so do dismissal restrictions, translated to logins and slugs" "$body"
fi
if printf '%s' "$body" | jq -e '
      (.required_status_checks.contexts == ["ci","docs","migration-collision","docker-smoke"])
      and ([.required_status_checks.checks[] | select(.context == "ci")] | .[0].app_id == 15368)
      and ([.required_status_checks.checks[] | select(.context == "docs")] | .[0].app_id == 15368)
      and ([.required_status_checks.checks[] | select(.context == "docker-smoke")] | .[0] | has("app_id") | not)' >/dev/null 2>&1; then
  ok "a pinned check keeps its pin; an added one omits app_id, and contexts is still sent"
else
  bad "a pinned check keeps its pin; an added one omits app_id, and contexts is still sent" "$body"
fi
expect_match "and the checks the profile adds without a pin are called out" \
  "with no pin — any app could satisfy those"

# ── merge queue tuning: maxEntriesToBuild / checkTimeoutMinutes ──────────────────
jq '.effective.mergeQueue.maxEntriesToBuild = 2 | .effective.mergeQueue.checkTimeoutMinutes = 360' "$d/eff-app.json" > "$d/eff-mq.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-mq.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-none.json" --labels "$d/labels-ok.json"
expect_match "a created queue ruleset takes max_entries_to_build from the profile" '"max_entries_to_build":2'
expect_match "and check_response_timeout_minutes" '"check_response_timeout_minutes":360'
run "$DIFF" --repo my-org/app --effective "$d/eff-app.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-none.json" --labels "$d/labels-ok.json"
expect_match "keys the profile does not set keep the defaults (5)" '"max_entries_to_build":5'
expect_match "and 60" '"check_response_timeout_minutes":60'

cat > "$d/rules-mq-default.json" <<'JSON'
[{"id": 1, "enforcement": "active",
  "rules": [{"type": "merge_queue", "parameters": {"merge_method": "SQUASH", "max_entries_to_build": 5, "check_response_timeout_minutes": 60}}]}]
JSON
run "$DIFF" --repo my-org/app --effective "$d/eff-mq.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-default.json" --labels "$d/labels-ok.json"
expect_status "an existing queue that differs from the profile's tuning is drift" 1
expect_match  "max entries to build is named" "max entries to build is 5, profile wants 2"
expect_match  "so is the check timeout" "check timeout (minutes) is 60, profile wants 360"
cat > "$d/rules-mq-match.json" <<'JSON'
[{"id": 1, "enforcement": "active",
  "rules": [{"type": "merge_queue", "parameters": {"merge_method": "SQUASH", "max_entries_to_build": 2, "check_response_timeout_minutes": 360}}]}]
JSON
run "$DIFF" --repo my-org/app --effective "$d/eff-mq.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-match.json" --labels "$d/labels-ok.json"
expect_status "an existing queue that matches is conformant" 0
run "$DIFF" --repo my-org/app --effective "$d/eff-app.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-default.json" --labels "$d/labels-ok.json"
expect_status "a profile that does not name the tuning has no opinion on it" 0

# Only a ruleset that covers the branch being checked counts: a release-branch queue listed
# first must not be the one the profile is compared with, nor stand in for a missing one.
cat > "$d/rules-mq-release-first.json" <<'JSON'
[{"id": 7, "enforcement": "active",
  "conditions": {"ref_name": {"include": ["refs/heads/release/*"], "exclude": []}},
  "rules": [{"type": "merge_queue", "parameters": {"merge_method": "MERGE", "max_entries_to_build": 5, "check_response_timeout_minutes": 60}}]},
 {"id": 8, "enforcement": "active",
  "conditions": {"ref_name": {"include": ["~DEFAULT_BRANCH"], "exclude": []}},
  "rules": [{"type": "merge_queue", "parameters": {"merge_method": "SQUASH", "max_entries_to_build": 2, "check_response_timeout_minutes": 360}}]}]
JSON
run "$DIFF" --repo my-org/app --effective "$d/eff-mq.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-release-first.json" --labels "$d/labels-ok.json"
expect_status "a release-branch queue listed first is not the default branch's queue" 0
expect_no_match "so its tuning is not reported" "max entries to build is 5"
expect_no_match "nor its merge method" "merges with MERGE"
jq '.[1].conditions.ref_name.include = ["refs/heads/main"]' "$d/rules-mq-release-first.json" > "$d/rules-mq-refname.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-mq.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-refname.json" --labels "$d/labels-ok.json"
expect_status "a queue named by refs/heads/<default> is the one compared" 0
jq '.[1].conditions.ref_name.exclude = ["refs/heads/main"]' "$d/rules-mq-release-first.json" > "$d/rules-mq-excluded.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-mq.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-excluded.json" --labels "$d/labels-ok.json"
expect_status "a ruleset that excludes the default branch does not cover it" 1
expect_match  "so the default branch has no queue" "no active ruleset carries a merge_queue rule for main"
jq '[.[0]]' "$d/rules-mq-release-first.json" > "$d/rules-mq-release-only.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-mq.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-release-only.json" --labels "$d/labels-ok.json"
expect_status "a queue on a release branch only is not a queue on the default branch" 1
expect_match  "and is reported as missing" "no active ruleset carries a merge_queue rule for main"
jq '.[0].conditions.ref_name.include = ["~ALL"] | .[1].conditions.ref_name.include = ["refs/heads/**"]' \
  "$d/rules-mq-release-first.json" > "$d/rules-mq-all.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-mq.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-all.json" --labels "$d/labels-ok.json"
expect_status "~ALL covers the default branch, so that queue is compared" 1
expect_match  "and its tuning is drift" "max entries to build is 5, profile wants 2"

# `**/` matches zero or more segments (GitHub's File.fnmatch with FNM_PATHNAME), so
# refs/heads/**/* and refs/heads/**/main both cover a top-level main.
jq '[.[1]] | .[0].conditions.ref_name.include = ["refs/heads/**/*"]' \
  "$d/rules-mq-release-first.json" > "$d/rules-mq-globstar.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-mq.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-globstar.json" --labels "$d/labels-ok.json"
expect_status "refs/heads/**/* covers main" 0
expect_no_match "so no duplicate queue ruleset is proposed" "no active ruleset carries a merge_queue rule"
jq '.[0].conditions.ref_name = {"include": ["~ALL"], "exclude": ["refs/heads/**/main"]}' \
  "$d/rules-mq-globstar.json" > "$d/rules-mq-globstar-excl.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-mq.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-globstar-excl.json" --labels "$d/labels-ok.json"
expect_status "an exclude of refs/heads/**/main excludes main" 1
expect_match  "so main has no queue" "no active ruleset carries a merge_queue rule for main"

# A `**/` inside a segment is not a zero-segment wildcard: its slash stays required, so
# refs/heads/release-**/main does not cover a branch named release-main.
jq '.[0].conditions.ref_name.include = ["refs/heads/release-**/main"]' \
  "$d/rules-mq-globstar.json" > "$d/rules-mq-midstar.json"
run "$DIFF" --repo my-org/app --branch release-main --effective "$d/eff-mq.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-midstar.json" --labels "$d/labels-ok.json"
expect_status "refs/heads/release-**/main does not cover release-main" 1
expect_match  "so release-main has no queue" "no active ruleset carries a merge_queue rule for release-main"

# Anywhere but a whole segment, `**` is just `*` and stays inside one segment; `?` is one
# character and `[...]` a class, as in File.fnmatch.
jq '.[0].conditions.ref_name.include = ["refs/heads/release-**"]' \
  "$d/rules-mq-globstar.json" > "$d/rules-mq-segstar.json"
run "$DIFF" --repo my-org/app --branch release-a/b --effective "$d/eff-mq.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-segstar.json" --labels "$d/labels-ok.json"
expect_status "refs/heads/release-** does not cross into release-a/b" 1
expect_match  "so release-a/b has no queue" "no active ruleset carries a merge_queue rule for release-a/b"
jq '.[0].conditions.ref_name.include = ["refs/heads/m?[a-z]n"]' \
  "$d/rules-mq-globstar.json" > "$d/rules-mq-qmark.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-mq.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-qmark.json" --labels "$d/labels-ok.json"
expect_status "refs/heads/m?[a-z]n covers main" 0
# A class never matches a slash, negated or ranged, as in File.fnmatch with FNM_PATHNAME.
for cls in '[!a]' '[^a]' '[.-0]'; do
  jq --arg p "refs/heads/release${cls}main" '.[0].conditions.ref_name.include = [$p]' \
    "$d/rules-mq-globstar.json" > "$d/rules-mq-classslash.json"
  run "$DIFF" --repo my-org/app --branch release/main --effective "$d/eff-mq.json" --repo-settings "$d/repo-ok.json" \
    --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-classslash.json" --labels "$d/labels-ok.json"
  expect_status "refs/heads/release${cls}main does not cover release/main" 1
  expect_match  "so release/main has no queue (${cls})" "no active ruleset carries a merge_queue rule for release/main"
done
jq '.[0].conditions.ref_name.include = ["refs/heads/release[!a]main"]' \
  "$d/rules-mq-globstar.json" > "$d/rules-mq-classok.json"
run "$DIFF" --repo my-org/app --branch release-main --effective "$d/eff-mq.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-classok.json" --labels "$d/labels-ok.json"
expect_status "refs/heads/release[!a]main still covers release-main" 0

# A class fnmatch accepts but the regex engine refuses, on an unrelated ruleset, must not
# abort the audit.
jq '. + [{"name": "odd", "target": "branch", "enforcement": "active",
          "conditions": {"ref_name": {"include": ["refs/heads/a[!]b", "refs/heads/[z-a]"], "exclude": []}},
          "rules": [{"type": "deletion"}]}]' "$d/rules-mq-globstar.json" > "$d/rules-mq-badclass.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-mq.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-badclass.json" --labels "$d/labels-ok.json"
expect_status "a regex-invalid class on an unrelated ruleset does not abort the audit" 0
jq '.[0].conditions.ref_name.include = ["refs/heads/[z-a]", "refs/heads/main"]' \
  "$d/rules-mq-globstar.json" > "$d/rules-mq-badclass-mq.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-mq.json" --repo-settings "$d/repo-ok.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-badclass-mq.json" --labels "$d/labels-ok.json"
expect_status "nor on the queue's own ruleset, whose other pattern still covers main" 0

# GitHub resolves ~DEFAULT_BRANCH against the repo's live default_branch, not the profile's
# defaultBranch: a repo whose default is master (profile says main) is read that way.
jq '.default_branch = "master"' "$d/repo-ok.json" > "$d/repo-master.json"
jq '[.[1]]' "$d/rules-mq-release-first.json" > "$d/rules-mq-dflt-only.json"
run "$DIFF" --repo my-org/app --branch master --effective "$d/eff-mq.json" --repo-settings "$d/repo-master.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-dflt-only.json" --labels "$d/labels-ok.json"
expect_status "~DEFAULT_BRANCH covers the live default (master) even when the profile says main" 0
expect_no_match "so no duplicate queue ruleset is proposed" "no active ruleset carries a merge_queue rule"
jq '.[0].conditions.ref_name = {"include": ["~ALL"], "exclude": ["~DEFAULT_BRANCH"]}' \
  "$d/rules-mq-dflt-only.json" > "$d/rules-mq-excl-dflt.json"
run "$DIFF" --repo my-org/app --branch master --effective "$d/eff-mq.json" --repo-settings "$d/repo-master.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-excl-dflt.json" --labels "$d/labels-ok.json"
expect_status "an exclude of ~DEFAULT_BRANCH excludes the live default (master)" 1
expect_match  "so master has no queue" "no active ruleset carries a merge_queue rule for master"
# The printed fix targets the branch being checked: ~DEFAULT_BRANCH only when that branch is
# the live default, otherwise an explicit refs/heads/<branch>.
run "$DIFF" --repo my-org/app --branch main --effective "$d/eff-mq.json" --repo-settings "$d/repo-master.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-dflt-only.json" --labels "$d/labels-ok.json"
expect_status "a ~DEFAULT_BRANCH queue does not cover main when the live default is master" 1
expect_match  "so the fix names refs/heads/main" '"include":["refs/heads/main"]'
run "$DIFF" --repo my-org/app --branch master --effective "$d/eff-mq.json" --repo-settings "$d/repo-master.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-excl-dflt.json" --labels "$d/labels-ok.json"
expect_match  "and for the live default the fix keeps ~DEFAULT_BRANCH" '"include":["~DEFAULT_BRANCH"]'
run "$DIFF" --repo my-org/app --effective "$d/eff-mq.json" --repo-settings "$d/repo-master.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-dflt-only.json" --labels "$d/labels-ok.json"
expect_status "a ~DEFAULT_BRANCH queue on a master-default repo does not cover main" 1
expect_match  "so main is reported without one" "no active ruleset carries a merge_queue rule for main"
run "$DIFF" --repo my-org/app --branch master --effective "$d/eff-mq.json" \
  --protection "$d/prot-ok.json" --rulesets "$d/rules-mq-dflt-only.json" --labels "$d/labels-ok.json"
expect_status "without repo settings ~DEFAULT_BRANCH falls back to the profile's defaultBranch" 1

jq '.defaults.mergeQueue.maxEntriesToBuild = 0' "$EXAMPLE" > "$d/mq-max0.json"
run "$RESOLVE" --profile "$d/mq-max0.json" --repo my-org/app --language shell
expect_status "maxEntriesToBuild out of range is rejected" 1
expect_match  "naming it" 'defaults.mergeQueue.maxEntriesToBuild must be an integer from 1 to 100'
jq '.defaults.mergeQueue.checkTimeoutMinutes = "60"' "$EXAMPLE" > "$d/mq-to-str.json"
run "$RESOLVE" --profile "$d/mq-to-str.json" --repo my-org/app --language shell
expect_status "a string checkTimeoutMinutes is rejected" 1
expect_match  "naming it" 'defaults.mergeQueue.checkTimeoutMinutes must be an integer from 1 to 360'
jq '.defaults.mergeQueue.maxEntriesToBuild = 2 | .defaults.mergeQueue.checkTimeoutMinutes = 360' "$EXAMPLE" > "$d/mq-ok.json"
run "$RESOLVE" --profile "$d/mq-ok.json" --repo my-org/app --language shell
expect_status "valid tuning resolves" 0
expect_jq "and lands in the effective block" '.effective.mergeQueue.maxEntriesToBuild == 2 and .effective.mergeQueue.checkTimeoutMinutes == 360'

# ── floors: stricter than the profile is conformant on a listed key ─────────────
jq '.enforce_admins.enabled = true' "$d/prot-ok.json" > "$d/prot-strict.json"
jq '.effective.protectionFloors = ["enforceAdmins"]' "$d/eff-app.json" > "$d/eff-floor.json"
floor_args=(--repo-settings "$d/repo-ok.json" --rulesets "$d/rules-ok.json" --labels "$d/labels-ok.json")

run "$DIFF" --repo my-org/app --effective "$d/eff-floor.json" --protection "$d/prot-strict.json" "${floor_args[@]}"
expect_status "a branch stricter than a listed floor is conformant" 0
expect_no_match "and nothing is labelled as loosening" "LOOSEN"

# The same branch with no floor listed is a finding, labelled as a loosening, above the call.
run "$DIFF" --repo my-org/app --effective "$d/eff-app.json" --protection "$d/prot-strict.json" "${floor_args[@]}"
expect_status "without the floor the stricter branch is a difference" 1
expect_match  "labelled with the direction and why" \
  "LOOSENS — main enforce_admins true → false (profile value; not a floor)"
case "$output" in
  *LOOSENING*'method PUT'*) ok "the LOOSENING section comes before the call" ;;
  *) bad "the LOOSENING section comes before the call" "$output" ;;
esac
expect_match  "the summary counts it" "1 of those would loosen the branch"

# A floor is a minimum, so a LOOSER branch is still an ordinary (tightening) finding, and the
# PUT body keeps the floor-held values of the keys that are met.
jq '.enforce_admins.enabled = false' "$d/prot-ok.json" > "$d/prot-loose.json"
jq '.effective.protectionFloors = ["enforceAdmins"] | .effective.protection.enforceAdmins = true' \
  "$d/eff-app.json" > "$d/eff-floor-true.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-floor-true.json" --protection "$d/prot-loose.json" "${floor_args[@]}"
expect_status "a branch looser than a floor is still a difference" 1
expect_match  "reported plainly" "protection enforce_admins is false, profile wants true"
expect_no_match "and not as a loosening, since the fix tightens" "LOOSEN"

# A floor the branch holds, alongside an unrelated difference: the PUT carries the repo's value.
jq '.allow_deletions.enabled = true' "$d/prot-strict.json" > "$d/prot-strict-drift.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-floor.json" --protection "$d/prot-strict-drift.json" "${floor_args[@]}"
expect_status "an unrelated difference is still reported next to a held floor" 1
expect_no_match "the held floor is not one of the reasons" "enforce_admins is true"
body="$(printf '%s' "$output" | sed -n '/method PUT/,/^  JSON$/p' | sed '1d;$d')"
if printf '%s' "$body" | jq -e '(.enforce_admins == true) and (.allow_deletions == false)' >/dev/null 2>&1; then
  ok "the PUT carries the branch's stricter value, not the profile's"
else
  bad "the PUT carries the branch's stricter value, not the profile's" "$body"
fi

# An integer floor: a larger review count is stricter; a smaller one is not.
jq '.required_pull_request_reviews.required_approving_review_count = 2' "$d/prot-ok.json" > "$d/prot-two.json"
jq '.effective.protectionFloors = ["requiredReviews.count"]' "$d/eff-app.json" > "$d/eff-count.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-count.json" --protection "$d/prot-two.json" "${floor_args[@]}"
expect_status "a larger review count meets a count floor" 0
run "$DIFF" --repo my-org/app --effective "$d/eff-app.json" --protection "$d/prot-two.json" "${floor_args[@]}"
expect_match "and without the floor, dropping 2 to 1 is labelled a loosening" \
  "LOOSENS — main required_approving_review_count 2 → 1"
# allow_force_pushes: false is the strict value, so a floor must read it the other way round.
jq '.effective.protectionFloors = ["allowForcePushes"] | .effective.protection.allowForcePushes = true' \
  "$d/eff-app.json" > "$d/eff-fp.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-fp.json" --protection "$d/prot-ok.json" "${floor_args[@]}"
expect_status "a branch forbidding force pushes is stricter than a profile allowing them" 0

# A required check the PUT would drop is a loosening too.
jq '.required_status_checks.contexts += ["extra"]' "$d/prot-ok.json" > "$d/prot-extra.json"
jq '.allow_deletions.enabled = true' "$d/prot-extra.json" > "$d/prot-extra-drift.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-app.json" --protection "$d/prot-extra-drift.json" "${floor_args[@]}"
expect_match "dropping a required check is labelled once the call is printed" 'LOOSENS — main drops the required check "extra"'

# Neither of these is a loosening the PUT would perform. A profile silent about
# strictRequiredChecks has no opinion for the PUT, so a strict branch is not "loosened"...
jq '.required_status_checks.strict = true' "$d/prot-ok.json" > "$d/prot-strictchecks.json"
jq 'del(.effective.protection.strictRequiredChecks)' "$d/eff-app.json" > "$d/eff-nostrict.json"
run "$DIFF" --repo my-org/app --effective "$d/eff-nostrict.json" --protection "$d/prot-strictchecks.json" "${floor_args[@]}"
expect_no_match "a profile silent on strictRequiredChecks never labels a stricter branch a loosening" "LOOSEN"
# ...and a dropped-check WARN with no PUT to go with it prints no section pointing at the call.
run "$DIFF" --repo my-org/app --effective "$d/eff-app.json" --protection "$d/prot-extra.json" "${floor_args[@]}"
expect_no_match "no LOOSENING section when no call is printed" "LOOSENING"
expect_no_match "and no pointer to a call that is not there" "method PUT"

# protectionFloors validation: only keys with a defined strict direction.
jq '.defaults.protectionFloors = ["enforceAdmins","requiredReviews.count"]' "$EXAMPLE" > "$d/floors-ok.json"
run "$RESOLVE" --profile "$d/floors-ok.json" --validate
expect_status "a profile listing floors validates" 0
run "$RESOLVE" --profile "$d/floors-ok.json" --repo my-org/app --language python-service
expect_jq "and the floors reach the effective object" \
  '.effective.protectionFloors == ["enforceAdmins","requiredReviews.count"]'
jq '.defaults.protectionFloors = ["requiredReviews.countsBotApproval"]' "$EXAMPLE" > "$d/floors-bad.json"
run "$RESOLVE" --profile "$d/floors-bad.json" --validate
expect_status "a key with no strict direction cannot be a floor" 1
expect_match  "and is named" 'defaults.protectionFloors names "requiredReviews.countsBotApproval"'
jq '.defaults.protectionFloors = "enforceAdmins"' "$EXAMPLE" > "$d/floors-str.json"
run "$RESOLVE" --profile "$d/floors-str.json" --validate
expect_status "protectionFloors must be an array" 1

# An exempt repo still has settings; the exemption is about coverage, not conformance.
run "$DIFF" --repo my-org/site --effective "$d/eff-site.json" --repo-settings "$d/repo-ok.json"
expect_status "a coverage-exempt repo is still held to the settings standard" 0

# ── visibility override ──────────────────────────────────────────────────────
echo "settings-diff.sh — visibility override"

"$RESOLVE" --profile "$EXAMPLE" --repo my-org/cli --language shell > "$d/eff-cli.json"
cat > "$d/repo-pub.json" <<'JSON'
{"private": false, "allow_squash_merge": true, "allow_merge_commit": false,
 "allow_rebase_merge": false, "delete_branch_on_merge": true}
JSON
cat > "$d/repo-pub-mc.json" <<'JSON'
{"private": false, "allow_squash_merge": true, "allow_merge_commit": true,
 "allow_rebase_merge": false, "delete_branch_on_merge": true}
JSON

run "$DIFF" --repo my-org/cli --effective "$d/eff-cli.json" --repo-settings "$d/repo-pub.json"
expect_status "public by override, live public: exit 0" 0
expect_match  "reported as a NOTE naming the override" \
  "NOTE  repos/my-org/cli is public by override (repoOverrides.cli.visibility)"
expect_match  "not counted anywhere: the 7 are the four unread publicRepos reads and the unread protection, rulesets and labels" \
  "Summary: 0 difference(s), 0 warning(s), 7 not verified."
expect_no_match "no call touching private is printed" "private="

run "$DIFF" --repo my-org/cli --effective "$d/eff-cli.json" --repo-settings "$d/repo-pub-mc.json"
expect_status "the same repo with a merge-method difference still fails" 1
expect_match  "the NOTE is still there" "is public by override"
expect_match  "and the merge-method difference carries its PATCH call" \
  'gh api --method PATCH "repos/my-org/cli" -F allow_merge_commit=false'
expect_match  "counting only that difference" "Summary: 1 difference(s)"

jq '.effective' "$d/eff-cli.json" > "$d/eff-cli-bare.json"
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli-bare.json" --repo-settings "$d/repo-pub.json"
expect_status "a bare effective object still produces the NOTE" 0
expect_match  "with the generic wording" "is public by override (a repoOverrides entry)"

# Live private, override says public: FAIL, and nothing that publishes it.
cat > "$d/repo-priv.json" <<'JSON'
{"private": true, "allow_squash_merge": true, "allow_merge_commit": false,
 "allow_rebase_merge": false, "delete_branch_on_merge": true}
JSON
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli.json" --repo-settings "$d/repo-priv.json"
expect_status "public by override, live private: FAIL" 1
expect_match  "reported as a difference" "FAIL  repos/my-org/cli private is true, profile wants false"
expect_match  "names the way to publish, in words" "publish the repo deliberately"
expect_match  "and the profile-side resolution, worded to hold under either fleet default" \
  'set repoOverrides.cli.visibility to "private" in the profile (removing it is enough only where defaults.private is true)'
expect_no_match "no publish call is printed" "private=false"
expect_no_match "and no fix line at all" "fix:"
expect_no_match "and no visibility NOTE" "NOTE  repos/"

# No override, live public: FAIL as today, with the added pointer.
run "$DIFF" --repo my-org/app --effective "$d/eff-app.json" --repo-settings "$d/repo-pub.json"
expect_status "no override, live public: still a FAIL" 1
expect_match  "with today's PATCH call" 'fix: gh api --method PATCH "repos/my-org/app" -F private=true'
expect_match  "and the override named as the other fix" \
  'repoOverrides.app.visibility = "public" in the profile'
run "$DIFF" --repo my-org/app --effective "$d/eff-app.json" --repo-settings "$d/repo-ok.json"
expect_no_match "no override, live private: nothing about visibility" "visibility"

# Private by override, in a fleet whose default is public.
jq '.defaults.private = false | .repoOverrides["site"].visibility = "private"' "$EXAMPLE" > "$d/vis-privdef2.json"
"$RESOLVE" --profile "$d/vis-privdef2.json" --repo my-org/site --language typescript-web > "$d/eff-site-priv.json"
run "$DIFF" --repo my-org/site --effective "$d/eff-site-priv.json" --repo-settings "$d/repo-ok.json"
expect_status "private by override, live private: exit 0" 0
expect_match  "NOTE rendered" "NOTE  repos/my-org/site is private by override (repoOverrides.site.visibility)"
run "$DIFF" --repo my-org/site --effective "$d/eff-site-priv.json" --repo-settings "$d/repo-pub.json"
expect_status "private by override, live public: FAIL" 1
expect_match  "with the usual PATCH call" 'fix: gh api --method PATCH "repos/my-org/site" -F private=true'
expect_no_match "and no pointer to declaring it public" "or, if this repo is meant to be public"

# Fleet default public, live private, no override: publishing is never offered as a call.
"$RESOLVE" --profile "$d/vis-privdef.json" --repo my-org/worker --language typescript-web > "$d/eff-worker-pub.json"
run "$DIFF" --repo my-org/worker --effective "$d/eff-worker-pub.json" --repo-settings "$d/repo-priv.json"
expect_status "wants public, is private, no override: FAIL" 1
expect_match  "reported as a difference" "FAIL  repos/my-org/worker private is true, profile wants false"
expect_match  "names the override that would declare it private" \
  'declare it private: repoOverrides.worker.visibility = "private" in the profile'
expect_no_match "and no publish call is printed" "private=false"
expect_no_match "and no fix line at all" "fix:"

# Fleet default public AND a (redundant) public override, live private. Removing the override
# would still resolve to public, so the report must not offer removal as the fix.
"$RESOLVE" --profile "$d/vis-privdef.json" --repo my-org/cli --language shell > "$d/eff-cli-pubdef.json"
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli-pubdef.json" --repo-settings "$d/repo-priv.json"
expect_status "public override in a public-by-default fleet, live private: FAIL" 1
expect_match  "the advice is the one that resolves it there too" \
  'set repoOverrides.cli.visibility to "private" in the profile'
expect_match  "removal is qualified by the fleet default" "removing it is enough only where defaults.private is true"
expect_no_match "removal is never offered unconditionally" "remove repoOverrides.cli.visibility from the profile"
expect_no_match "and no publish call is printed" "private=false"
# ...and following that advice does resolve it.
jq '.repoOverrides["cli"].visibility = "private"' "$d/vis-privdef.json" > "$d/vis-privdef-fixed.json"
"$RESOLVE" --profile "$d/vis-privdef-fixed.json" --repo my-org/cli --language shell > "$d/eff-cli-pubdef-fixed.json"
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli-pubdef-fixed.json" --repo-settings "$d/repo-priv.json"
expect_status "setting the override to private, as advised, clears the difference" 0
expect_match  "leaving the NOTE" "NOTE  repos/my-org/cli is private by override (repoOverrides.cli.visibility)"

# A bare effective object has no override key to name; the advice stays accurate.
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli-bare.json" --repo-settings "$d/repo-priv.json"
expect_status "bare effective object, public by override, live private: FAIL" 1
expect_match  "with the generic wording" \
  'set "visibility" to "private" in its repoOverrides entry in the profile'

# Settings not read: couldn't verify, and neither a NOTE nor a FAIL.
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli.json"
expect_status "repo settings not read: not a difference" 0
expect_match  "reported as unverified" "repo settings not read"
expect_no_match "no visibility NOTE" "NOTE  repos/"
expect_no_match "no FAIL" "FAIL"

run "$DIFF" --repo my-org/app --effective "$d/broken.json"
expect_status "a malformed effective object is a usage error, not a clean report" 2

run "$DIFF" --effective "$d/eff-app.json"
expect_status "--repo is required: the fix calls have to address something" 2


# ── publicRepos: validation ──────────────────────────────────────────────────
echo "profile-resolve.sh — shape: defaults.publicRepos"

run "$RESOLVE" --profile "$EXAMPLE" --repo my-org/app --language python-service
expect_jq "the example's block resolves into every repo's effective settings, with Q1's answer" \
  '.effective.publicRepos.forkPrApproval == "all_external_contributors" and .effective.publicRepos.secretScanning == true'
jq 'del(.defaults.publicRepos)' "$EXAMPLE" > "$d/pub-none.json"
run "$RESOLVE" --profile "$d/pub-none.json" --validate
expect_status "a profile with no block still validates (the key is optional)" 0
run "$RESOLVE" --profile "$d/pub-none.json" --repo my-org/app --language python-service
expect_jq "and its effective settings have no publicRepos key" '.effective | has("publicRepos") | not'

jq '.defaults.publicRepos = []' "$EXAMPLE" > "$d/pub-arr.json"
run "$RESOLVE" --profile "$d/pub-arr.json" --validate
expect_status "publicRepos as an array is rejected" 1
expect_match  "naming the key" "defaults.publicRepos must be an object"

jq '.defaults.publicRepos.secretScaning = true' "$EXAMPLE" > "$d/pub-typo.json"
run "$RESOLVE" --profile "$d/pub-typo.json" --validate
expect_status "an unknown key in the block is an error, not silently ignored" 1
expect_match  "naming it and the legal keys" 'defaults.publicRepos carries "secretScaning", expected one of secretScanning'

jq '.defaults.publicRepos.secretScanning = "yes"' "$EXAMPLE" > "$d/pub-str.json"
run "$RESOLVE" --profile "$d/pub-str.json" --validate
expect_status "a string where a boolean belongs is rejected" 1
expect_match  "naming the key" "defaults.publicRepos.secretScanning must be a boolean"

jq '.defaults.publicRepos.forkPrApproval = "everyone"' "$EXAMPLE" > "$d/pub-fork.json"
run "$RESOLVE" --profile "$d/pub-fork.json" --validate
expect_status "an unknown forkPrApproval value is rejected" 1
expect_match  "listing the three values" "expected one of first_time_contributors_new_to_github, first_time_contributors, all_external_contributors"
for v in first_time_contributors_new_to_github first_time_contributors all_external_contributors; do
  jq --arg v "$v" '.defaults.publicRepos.forkPrApproval = $v' "$EXAMPLE" > "$d/pub-fork-ok.json"
  run "$RESOLVE" --profile "$d/pub-fork-ok.json" --validate
  expect_status "forkPrApproval $v validates" 0
done

jq '.defaults.publicRepos.secretScanning = false' "$EXAMPLE" > "$d/pub-pp.json"
run "$RESOLVE" --profile "$d/pub-pp.json" --validate
expect_status "pushProtection true without secretScanning true is an error" 1
expect_match  "saying why" "pushProtection is true without secretScanning: true"
jq 'del(.defaults.publicRepos.secretScanning)' "$EXAMPLE" > "$d/pub-pp2.json"
run "$RESOLVE" --profile "$d/pub-pp2.json" --validate
expect_status "(absent secretScanning is the same error)" 1
jq '.defaults.publicRepos = {"secretScanning": true}' "$EXAMPLE" > "$d/pub-ss-only.json"
run "$RESOLVE" --profile "$d/pub-ss-only.json" --validate
expect_status "secretScanning alone is fine" 0

jq '.defaults.publicRepos.files = {"license": true, "readme": true}' "$EXAMPLE" > "$d/pub-files.json"
run "$RESOLVE" --profile "$d/pub-files.json" --validate
expect_status "an unknown files key is rejected" 1
expect_match  "naming it" 'defaults.publicRepos.files carries "readme"'
jq '.defaults.publicRepos.files.license = "LICENSE"' "$EXAMPLE" > "$d/pub-files2.json"
run "$RESOLVE" --profile "$d/pub-files2.json" --validate
expect_status "a files value that is not a boolean is rejected" 1
expect_match  "naming it" "defaults.publicRepos.files.license must be a boolean"

jq '.languages["shell"].publicRepos = {"secretScanning": true}' "$EXAMPLE" > "$d/pub-lang.json"
run "$RESOLVE" --profile "$d/pub-lang.json" --validate
expect_status "publicRepos in a language block is rejected" 1
expect_match  "with the fixed-org-wide message and the fleet-policy pointer" \
  'languages.shell carries "publicRepos", which is fixed org-wide'
expect_match  "saying it is legal only in defaults" "publicRepos is fleet policy and is legal only in defaults"
jq '.repoOverrides["site"].publicRepos = {"files": {"contributing": false}}' "$EXAMPLE" > "$d/pub-ov.json"
run "$RESOLVE" --profile "$d/pub-ov.json" --validate
expect_status "publicRepos in a repoOverrides entry is rejected (Q2: no per-repo relaxation)" 1
expect_match  "naming the entry" 'repoOverrides.site carries "publicRepos"'
expect_match  "and the pointer" "publicRepos is fleet policy and is legal only in defaults"
expect_no_match "other keys keep the plain message" 'carries "private", which is fixed org-wide — publicRepos'

# ── publicRepos: the diff ────────────────────────────────────────────────────
echo "settings-diff.sh — publicRepos"

"$RESOLVE" --profile "$EXAMPLE" --repo my-org/app --language python-service > "$d/eff-app2.json"
"$RESOLVE" --profile "$d/pub-none.json" --repo my-org/cli --language shell > "$d/eff-cli-nopub.json"
SAA_ON='{"secret_scanning":{"status":"enabled"},"secret_scanning_push_protection":{"status":"enabled"}}'
mkrepo() {  # mkrepo FILE PRIVATE [security_and_analysis-json]
  if [ $# -ge 3 ]; then
    jq -n --argjson p "$2" --argjson s "$3" '{private:$p, allow_squash_merge:true, allow_merge_commit:false, allow_rebase_merge:false, delete_branch_on_merge:true, security_and_analysis:$s}' > "$1"
  else
    jq -n --argjson p "$2" '{private:$p, allow_squash_merge:true, allow_merge_commit:false, allow_rebase_merge:false, delete_branch_on_merge:true}' > "$1"
  fi
}
echo '{"enabled": true}'  > "$d/vuln-on.json"
echo '{"enabled": false}' > "$d/vuln-off.json"
echo '{"approval_policy": "all_external_contributors"}' > "$d/fork-strict.json"
echo '{"approval_policy": "first_time_contributors"}'   > "$d/fork-mid.json"
echo '{"approval_policy": "first_time_contributors_new_to_github"}' > "$d/fork-loose.json"
echo '{"message": "Access to this GitHub Actions path is not permitted through this proxy."}' > "$d/fork-refused.json"

# Fully conformant public repo.
mkrepo "$d/r-pub-ok.json" false "$SAA_ON"
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli.json" --repo-settings "$d/r-pub-ok.json" \
  --vuln-reporting "$d/vuln-on.json" --fork-approval "$d/fork-strict.json"
expect_status "public by override, everything on: exit 0" 0
expect_no_match "a met requirement prints nothing" "SKIP  publicRepos"

# Nothing met: one FAIL each, each with its own fix.
mkrepo "$d/r-pub-bad.json" false '{"secret_scanning":{"status":"disabled"},"secret_scanning_push_protection":{"status":"disabled"}}'
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli.json" --repo-settings "$d/r-pub-bad.json" \
  --vuln-reporting "$d/vuln-off.json" --fork-approval "$d/fork-loose.json"
expect_status "public, nothing enabled: FAIL" 1
expect_match  "secret scanning is a difference" 'FAIL  repos/my-org/cli is public and secret scanning is "disabled", profile wants "enabled"'
expect_match  "with a PATCH body" '{"security_and_analysis":{"secret_scanning":{"status":"enabled"}}}'
expect_match  "push protection is a difference" 'push protection is "disabled"'
expect_match  "its fix also enables scanning, which it depends on" \
  '{"security_and_analysis":{"secret_scanning":{"status":"enabled"},"secret_scanning_push_protection":{"status":"enabled"}}}'
expect_match  "vulnerability reporting is a difference" "private vulnerability reporting is disabled"
expect_match  "with its PUT" 'fix: gh api --method PUT "repos/my-org/cli/private-vulnerability-reporting"'
expect_match  "fork approval is a difference naming both values" \
  'approval policy is "first_time_contributors_new_to_github", profile wants at least "all_external_contributors"'
expect_match  "with its PUT" \
  'fix: gh api --method PUT "repos/my-org/cli/actions/permissions/fork-pr-contributor-approval" -f approval_policy=all_external_contributors'
expect_match  "four differences, no skips among the publicRepos ones" "Summary: 4 difference(s)"

# Push protection's fix does not repeat scanning when scanning is already on.
mkrepo "$d/r-pub-pp.json" false '{"secret_scanning":{"status":"enabled"},"secret_scanning_push_protection":{"status":"disabled"}}'
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli.json" --repo-settings "$d/r-pub-pp.json" \
  --vuln-reporting "$d/vuln-on.json" --fork-approval "$d/fork-strict.json"
expect_status "only push protection off: FAIL" 1
expect_match  "the body is only push protection" '{"security_and_analysis":{"secret_scanning_push_protection":{"status":"enabled"}}}'
expect_no_match "scanning is not reported" "secret scanning is"

# Floor: stricter than required conforms; the middle value fails against the strictest.
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli.json" --repo-settings "$d/r-pub-ok.json" \
  --vuln-reporting "$d/vuln-on.json" --fork-approval "$d/fork-mid.json"
expect_status "first_time_contributors against a wants-strictest profile: FAIL" 1
jq '.defaults.publicRepos.forkPrApproval = "first_time_contributors"' "$EXAMPLE" > "$d/pub-fork-mid.json"
"$RESOLVE" --profile "$d/pub-fork-mid.json" --repo my-org/cli --language shell > "$d/eff-cli-mid.json"
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli-mid.json" --repo-settings "$d/r-pub-ok.json" \
  --vuln-reporting "$d/vuln-on.json" --fork-approval "$d/fork-strict.json"
expect_status "a stricter forkPrApproval than the floor is conformant" 0
expect_no_match "and silent" "forkPrApproval"
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli-mid.json" --repo-settings "$d/r-pub-ok.json" \
  --vuln-reporting "$d/vuln-on.json" --fork-approval "$d/fork-mid.json"
expect_status "an exactly-equal forkPrApproval is conformant" 0

# security_and_analysis missing: SKIP, never disabled, never a pass.
mkrepo "$d/r-pub-nosaa.json" false
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli.json" --repo-settings "$d/r-pub-nosaa.json" \
  --vuln-reporting "$d/vuln-on.json" --fork-approval "$d/fork-strict.json"
expect_status "no security_and_analysis in the read: not a difference" 0
expect_match  "secret scanning is unverified" "SKIP  publicRepos.secretScanning: the repo settings carry no security_and_analysis.secret_scanning"
expect_match  "push protection is unverified" "SKIP  publicRepos.pushProtection"
expect_no_match "and nothing is invented as disabled" '"disabled"'
expect_match  "counted as not verified (2 here plus protection, rulesets, labels)" "5 not verified"

# Unread or failed inputs: SKIP.
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli.json" --repo-settings "$d/r-pub-ok.json"
expect_status "vuln and fork reads not passed: not a difference" 0
expect_match  "vulnerability reporting not read" "SKIP  publicRepos.privateVulnerabilityReporting: not read"
expect_match  "fork approval not read" "SKIP  publicRepos.forkPrApproval: not read"
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli.json" --repo-settings "$d/r-pub-ok.json" \
  --vuln-reporting "$d/vuln-on.json" --fork-approval "$d/fork-refused.json"
expect_status "a refused fork-approval read is not a difference" 0
expect_match  "it is a SKIP carrying the refusal" "SKIP  publicRepos.forkPrApproval: the read returned no recognised approval_policy (Access to this GitHub Actions path"
echo '{"message": "Not Found"}' > "$d/vuln-404.json"
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli.json" --repo-settings "$d/r-pub-ok.json" \
  --vuln-reporting "$d/vuln-404.json" --fork-approval "$d/fork-strict.json"
expect_status "a failed vulnerability-reporting read is not a difference" 0
expect_match  "it is a SKIP" "SKIP  publicRepos.privateVulnerabilityReporting: the read returned no enabled flag (Not Found)"

# Applies-when: private on both measures gets one NOTE and no findings.
mkrepo "$d/r-priv-bad.json" true '{"secret_scanning":{"status":"disabled"}}'
run "$DIFF" --repo my-org/app --effective "$d/eff-app2.json" --repo-settings "$d/r-priv-bad.json"
expect_status "private by profile and live: exit 0" 0
expect_match  "one NOTE" "NOTE  publicRepos: not applicable (repo is private)"
expect_no_match "no publicRepos requirement is reported" "publicRepos."
expect_no_match "and nothing about scanning" "secret scanning"

# Accident case: private by profile, live public. Visibility FAIL and publicRepos findings both.
run "$DIFF" --repo my-org/app --effective "$d/eff-app2.json" --repo-settings "$d/r-pub-bad.json" \
  --vuln-reporting "$d/vuln-off.json" --fork-approval "$d/fork-loose.json"
expect_status "private by profile, live public: FAIL" 1
expect_match  "the visibility difference is reported" "FAIL  repos/my-org/app private is false, profile wants true"
expect_match  "and the publicRepos findings alongside it" 'repos/my-org/app is public and secret scanning is "disabled"'
expect_match  "all of them" "private vulnerability reporting is disabled"
expect_no_match "no NOTE: the block applies" "not applicable"

# The reverse direction: public by profile, private live. The message must not claim the repo is public.
mkrepo "$d/r-priv-pub-bad.json" true '{"secret_scanning":{"status":"disabled"}}'
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli.json" --repo-settings "$d/r-priv-pub-bad.json" \
  --vuln-reporting "$d/vuln-off.json" --fork-approval "$d/fork-loose.json"
expect_status "public by profile, live private: FAIL" 1
expect_match  "secret scanning says what is true" 'repos/my-org/cli should be public by profile (the live repo is not) and secret scanning is "disabled"'
expect_match  "so does vulnerability reporting" "(the live repo is not) and private vulnerability reporting is disabled"
expect_match  "and fork approval" "(the live repo is not) and its fork pull request approval policy"
expect_no_match "none of them claims the repo is public" "cli is public and"

# files.* is doctor's: settings-diff says so with an uncounted NOTE, only where the block applies.
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli.json" --repo-settings "$d/r-pub-ok.json" \
  --vuln-reporting "$d/vuln-on.json" --fork-approval "$d/fork-strict.json"
expect_match  "a public repo with required files gets the pointer" "NOTE  publicRepos.files is checked by doctor, not here"
expect_status "and it is not a difference" 0
run "$DIFF" --repo my-org/app --effective "$d/eff-app2.json" --repo-settings "$d/r-priv-bad.json"
expect_no_match "a private repo gets no files pointer" "checked by doctor"
jq '.defaults.publicRepos = {"privateVulnerabilityReporting": true}' "$EXAMPLE" > "$d/pub-vuln-only.json"
"$RESOLVE" --profile "$d/pub-vuln-only.json" --repo my-org/cli --language shell > "$d/eff-cli-vo.json"
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli-vo.json" --repo-settings "$d/r-pub-ok.json" --vuln-reporting "$d/vuln-on.json"
expect_status "a block with no files requirement runs cleanly" 0
expect_no_match "a block with no files requirement gets none" "checked by doctor"

# Visibility unknown (repo settings not read) and the profile says private.
run "$DIFF" --repo my-org/app --effective "$d/eff-app2.json"
expect_status "repo settings not read, profile private: not a difference" 0
expect_match  "SKIP: can't tell if it is public" "SKIP  publicRepos: couldn't tell whether the repo is public"

# No block in the profile: nothing at all, even on a public repo.
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli-nopub.json" --repo-settings "$d/r-pub-bad.json"
expect_status "no publicRepos block: a public repo is not held to one" 0
expect_no_match "no publicRepos output whatsoever" "publicRepos"
run "$DIFF" --repo my-org/app --effective "$d/eff-cli-nopub.json" --repo-settings "$d/r-priv-bad.json"
expect_no_match "and no NOTE for a private repo" "not applicable"

# Requirements the profile does not name are not checked.
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli-vo.json" --repo-settings "$d/r-pub-bad.json" --vuln-reporting "$d/vuln-on.json"
expect_status "a block naming one requirement checks only that one" 0
expect_no_match "scanning is not mentioned" "secret scanning"
jq '.defaults.publicRepos = {"secretScanning": false, "privateVulnerabilityReporting": false}' "$EXAMPLE" > "$d/pub-false.json"
"$RESOLVE" --profile "$d/pub-false.json" --repo my-org/cli --language shell > "$d/eff-cli-f.json"
run "$DIFF" --repo my-org/cli --effective "$d/eff-cli-f.json" --repo-settings "$d/r-pub-bad.json" --vuln-reporting "$d/vuln-off.json"
expect_status "false means no opinion: it never requires a setting off or on" 0

run "$DIFF" --repo my-org/cli --effective "$d/eff-cli.json" --vuln-reporting "$d/broken.json"
expect_status "a malformed --vuln-reporting file is a usage error" 2

echo
printf '%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
