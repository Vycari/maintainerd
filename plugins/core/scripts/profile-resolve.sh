#!/usr/bin/env bash
#
# profile-resolve.sh — validate a repo profile, and resolve one repo's effective settings.
#
# A repo profile is the standard a fleet of repos is held to, as one versioned JSON file.
# A repo's effective settings are `defaults`, then its language block, then its override,
# merged key by key. The rules are subtle enough — an explicit null overrides while an
# absent key inherits, requiredChecks is additive rather than replacing — that both
# `new-repo` and `doctor --profile` call this instead of re-deriving them in prose. Two
# prose copies of a merge rule are two merge rules.
#
# Canonical source: maintainerd, plugins/core/scripts/profile-resolve.sh
# The full contract is in the plugin's references/profile-schema.md. Unlike the coverage
# scripts, this one is NOT vendored into consuming repos: it runs inside a skill, where
# the plugin is installed, never in the consuming repo's CI.
#
#   profile-resolve.sh --profile p.json --validate
#   profile-resolve.sh --profile p.json --repo my-org/site --language typescript-web
#   profile-resolve.sh --profile p.json --languages          # list the known language keys
#
# Requires: bash 3.2+, jq.
#
# Exit status: 0 valid/resolved, 1 the profile or the request is bad, 2 usage.
#
# Fails closed on everything it cannot resolve with certainty — an unknown language above
# all. A repo whose language has no profile entry is exactly the repo that gets missed
# when the standard is applied, so it is an error and never a fallback to the defaults.

set -euo pipefail
export LC_ALL=C

# The profileVersion this script understands. A file claiming a higher one is refused
# rather than read as this shape: guessing at a standard applies it wrong to every repo
# at once.
KNOWN_VERSION=1

# The only keys a `languages` or `repoOverrides` block may carry. Everything else in a
# profile is fixed org-wide, and that is not a convention — it is this list.
RESOLVABLE='["requiredChecks","coverage","commands","dependabot","mergeQueue","protection"]'

# The protection keys `defaults.protectionFloors` may name. Each has a defined strict
# direction in settings-diff.sh; `requiredReviews.countsBotApproval` has no GitHub setting
# behind it, so it cannot be a floor.
FLOORABLE='["requiredLinearHistory","allowForcePushes","allowDeletions","enforceAdmins","strictRequiredChecks","requiredReviews.count","requiredReviews.dismissStale"]'

# The keys `defaults.publicRepos` may carry, the keys of its `files` block, and the
# `forkPrApproval` values from loosest to strictest (settings-diff.sh ranks by this order).
PUBLIC_KEYS='["secretScanning","pushProtection","privateVulnerabilityReporting","forkPrApproval","files"]'
PUBLIC_FILES='["license","securityPolicy","contributing"]'
FORK_POLICIES='["first_time_contributors_new_to_github","first_time_contributors","all_external_contributors"]'

usage() {
  cat >&2 <<'USAGE'
usage: profile-resolve.sh --profile FILE (--validate | --languages | --repo SLUG --language KEY)

  --profile   the repo profile JSON. Required.
  --validate  check the profile's shape and exit; resolve nothing.
  --languages print the profile's language keys, one per line.
  --repo      the repo, as `owner/name` or a bare name. Selects the repoOverrides entry.
  --language  the repo's language, a key in the profile's `languages`.

Prints, for a resolve: {"repo","name","language","overrideKey","effective"}.
USAGE
}

die() { printf 'profile-resolve: %s\n' "$1" >&2; shift; for l in "$@"; do printf '  %s\n' "$l" >&2; done; exit 1; }

profile=""
repo=""
language=""
mode=resolve

while [ $# -gt 0 ]; do
  case "$1" in
    --profile)   [ $# -ge 2 ] || { echo "profile-resolve: --profile needs a value" >&2; exit 2; }; profile="$2"; shift 2 ;;
    --repo)      [ $# -ge 2 ] || { echo "profile-resolve: --repo needs a value" >&2; exit 2; }; repo="$2"; shift 2 ;;
    --language)  [ $# -ge 2 ] || { echo "profile-resolve: --language needs a value" >&2; exit 2; }; language="$2"; shift 2 ;;
    --validate)  mode=validate; shift ;;
    --languages) mode=languages; shift ;;
    -h|--help)   usage; exit 0 ;;
    *) echo "profile-resolve: unknown argument: $1" >&2; usage; exit 2 ;;
  esac
done

[ -n "$profile" ] || { echo "profile-resolve: --profile is required" >&2; usage; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "profile-resolve: jq is not installed" >&2; exit 2; }
[ -f "$profile" ] || die "no such profile: $profile"
jq -e 'type == "object"' "$profile" >/dev/null 2>&1 \
  || die "$profile is not a JSON object — it may be truncated, or the wrong file."

# ── Shape ────────────────────────────────────────────────────────────────────
# One jq pass, emitting one message per problem so a broken profile is fixed in one
# round rather than one error at a time.
errors="$(jq -r --argjson known "$KNOWN_VERSION" --argjson resolvable "$RESOLVABLE" --argjson floorable "$FLOORABLE" \
  --argjson pubkeys "$PUBLIC_KEYS" --argjson pubfiles "$PUBLIC_FILES" --argjson forkpolicies "$FORK_POLICIES" '
  def is_str_array: type == "array" and (all(.[]; type == "string"));
  def is_nonempty_str_array: type == "array" and (all(.[]; type == "string" and length > 0 and (test("\\n") | not)));

  # mergeQueue / protection sub-key typing, applied to `defaults` and to every language and
  # repo block alike: a typo in the fleet default is the same silent misread.
  def nested_errors($where):
    . as $b
    | ( if ($b | has("mergeQueue")) and (($b.mergeQueue | type) != "object")
              then ["\($where).mergeQueue must be an object"]
            elif ($b | has("mergeQueue")) then
              ( ( if ($b.mergeQueue | has("enabled")) and (($b.mergeQueue.enabled | type) != "boolean")
                    then ["\($where).mergeQueue.enabled must be a boolean"] else [] end )
              + ( if ($b.mergeQueue | has("mergeMethod"))
                     and ((($b.mergeQueue.mergeMethod | type) != "string")
                          or (($b.mergeQueue.mergeMethod | ascii_downcase) as $m | ["squash","merge","rebase"] | index([$m]) | not))
                    then ["\($where).mergeQueue.mergeMethod must be one of SQUASH, MERGE, REBASE"] else [] end )
              + ( if ($b.mergeQueue | has("maxEntriesToBuild"))
                     and ((($b.mergeQueue.maxEntriesToBuild | type) != "number")
                          or ($b.mergeQueue.maxEntriesToBuild != ($b.mergeQueue.maxEntriesToBuild | floor))
                          or ($b.mergeQueue.maxEntriesToBuild < 1) or ($b.mergeQueue.maxEntriesToBuild > 100))
                    then ["\($where).mergeQueue.maxEntriesToBuild must be an integer from 1 to 100"] else [] end )
              + ( if ($b.mergeQueue | has("checkTimeoutMinutes"))
                     and ((($b.mergeQueue.checkTimeoutMinutes | type) != "number")
                          or ($b.mergeQueue.checkTimeoutMinutes != ($b.mergeQueue.checkTimeoutMinutes | floor))
                          or ($b.mergeQueue.checkTimeoutMinutes < 1) or ($b.mergeQueue.checkTimeoutMinutes > 360))
                    then ["\($where).mergeQueue.checkTimeoutMinutes must be an integer from 1 to 360"] else [] end ) )
            else [] end )
        # Typed per sub-key: jq reads any string as true, so `"enabled": "false"` would
        # otherwise validate and then silently mean the opposite of what it says.
+ ( if ($b | has("protection")) and (($b.protection | type) != "object")
              then ["\($where).protection must be an object"]
            elif ($b | has("protection")) then
              ( [ $b.protection as $p
                  | [ "requiredLinearHistory","allowForcePushes","allowDeletions","strictRequiredChecks","enforceAdmins" ][]
                  | select(. as $k | ($p | has($k)) and (($p[$k] | type) != "boolean"))
                  | "\($where).protection.\(.) must be a boolean" ]
              + ( if ($b.protection | has("requiredReviews")) and (($b.protection.requiredReviews | type) != "object")
                    then ["\($where).protection.requiredReviews must be an object"]
                  elif ($b.protection | has("requiredReviews")) then
                    ( $b.protection.requiredReviews as $r
                    | ( if ($r | has("count")) and ((($r.count | type) != "number") or ($r.count | floor) != $r.count or $r.count < 0)
                          then ["\($where).protection.requiredReviews.count must be an integer of at least 0"] else [] end )
                    + [ [ "dismissStale","countsBotApproval" ][]
                        | select(. as $k | ($r | has($k)) and (($r[$k] | type) != "boolean"))
                        | "\($where).protection.requiredReviews.\(.) must be a boolean" ] )
                  else [] end ) )
            else [] end );

  # defaults.publicRepos: requirements that apply only to a public repo (settings-diff.sh
  # decides whether they apply, since that needs the live repo). Every key is a requirement
  # or absent, so each is typed here: an unknown key in a security block must fail at the
  # profile, not be silently ignored by the diff.
  def public_errors:
    . as $p
    | if type != "object" then ["defaults.publicRepos must be an object"] else
        ( ($p | keys_unsorted) - $pubkeys
          | map("defaults.publicRepos carries \"\(.)\", expected one of " + ($pubkeys | join(", "))) )
        + [ ["secretScanning","pushProtection","privateVulnerabilityReporting"][]
            | select(. as $k | ($p | has($k)) and (($p[$k] | type) != "boolean"))
            | "defaults.publicRepos.\(.) must be a boolean" ]
        + ( if ($p | has("forkPrApproval")) and (($p.forkPrApproval | type) != "string"
              or ($forkpolicies | index([$p.forkPrApproval]) | not))
              then ["defaults.publicRepos.forkPrApproval is \($p.forkPrApproval | tojson), expected one of " + ($forkpolicies | join(", "))]
              else [] end )
        + ( if ($p | has("files")) | not then []
            elif ($p.files | type) != "object" then ["defaults.publicRepos.files must be an object"]
            else ( ($p.files | keys_unsorted) - $pubfiles
                   | map("defaults.publicRepos.files carries \"\(.)\", expected one of " + ($pubfiles | join(", "))) )
                 + [ $pubfiles[] | select(. as $k | ($p.files | has($k)) and (($p.files[$k] | type) != "boolean"))
                     | "defaults.publicRepos.files.\(.) must be a boolean" ]
            end )
        + ( if $p.pushProtection == true and $p.secretScanning != true
              then ["defaults.publicRepos.pushProtection is true without secretScanning: true — GitHub has no push protection without secret scanning"]
              else [] end )
      end;

  # `$kind` is "languages" or "override". One allow-list serves both, with `visibility`
  # legal only in an override: adding it to $resolvable would legalize it per language.
  def block_errors($where; $kind):
    . as $b
    | ( if type != "object" then ["\($where) is \(type), expected an object"] else [] end )
    + ( if type != "object" then [] else
          ( ($b | keys_unsorted) - $resolvable
            | map(select(. != "visibility" or $kind != "override"))
            | map(if . == "visibility"
                    then "\($where) carries \"visibility\", which is legal only in a repoOverrides entry — visibility is a per-repo exception, not a property of a language"
                  else "\($where) carries \"\(.)\", which is fixed org-wide — only "
                       + ($resolvable | join(", ")) + " may vary per language or repo"
                       + ( if . == "private" and $kind == "override"
                             then ". To declare this one repo public, use \"visibility\": \"public\""
                           elif . == "publicRepos"
                             then " — publicRepos is fleet policy and is legal only in defaults"
                             else "" end ) end) )
        + ( if $kind == "override" and ($b | has("visibility"))
                and (($b.visibility | type) != "string" or (["public","private"] | index([$b.visibility]) | not))
              then ["\($where).visibility is \($b.visibility | tojson), expected \"public\" or \"private\""] else [] end )
        + ( if ($b | has("requiredChecks")) and (($b.requiredChecks | is_str_array) | not)
              then ["\($where).requiredChecks must be an array of strings"] else [] end )
        + ( if ($b | has("coverage")) and ($b.coverage != null)
              then ( if ($b.coverage | type) != "object"
                       then ["\($where).coverage must be null or an object"]
                     elif ($b.coverage.mode != "ratchet")
                       then ["\($where).coverage.mode is \($b.coverage.mode | tojson), and \"ratchet\" is the only mode"]
                     else [] end )
              else [] end )
        + ( if ($b | has("commands")) and (($b.commands | type) != "object")
              then ["\($where).commands must be an object"] else [] end )
        + ( if ($b | has("commands")) and (($b.commands | type) == "object")
              then ($b.commands | to_entries | map(select(.value != null and (.value | type) != "string")
                                                   | "\($where).commands.\(.key) must be a string or null"))
              else [] end )
        + ( if ($b | has("dependabot")) and (($b.dependabot | is_str_array) | not)
              then ["\($where).dependabot must be an array of strings"] else [] end )
        + ($b | nested_errors($where))
        end );

  [ ( if (.profileVersion | type) != "number" or (.profileVersion | floor) != .profileVersion
        then ["profileVersion is missing or not an integer"]
      elif .profileVersion > $known
        then ["profileVersion \(.profileVersion) is newer than this maintainerd knows (\($known)) — upgrade maintainerd rather than reading it as v\($known)"]
      elif .profileVersion < 1
        then ["profileVersion must be at least 1"]
      else [] end )
  , ( if (.org | type) != "string" or (.org | length) == 0 then ["org must be a non-empty string"] else [] end )
  , ( if (.defaults | type) != "object" then ["defaults must be an object"] else [] end )
  , ( if (.defaults | type) == "object" then (.defaults | nested_errors("defaults")) else [] end )
  , ( if (.defaults | type) == "object" and (.defaults | has("publicRepos"))
        then (.defaults.publicRepos | public_errors) else [] end )
  , ( if (.defaults | type) == "object" and (.defaults | has("visibility"))
        then ["defaults carries \"visibility\" — the fleet-wide value is defaults.private; visibility is legal only in a repoOverrides entry"] else [] end )
  # `files.prTemplateHeadings`/`files.prTemplateSource` are the two keys pr-template-check.sh
  # reads by value type rather than by presence, so a malformed one cannot pass silently
  # through resolution and be read as "not set" downstream (jq treats `false` the same as
  # absent through the `//` operator — the exact bug this validates against, one layer up
  # from where the helper script also has to guard the same case).
  , ( if (.defaults | type) == "object" and (.defaults.files? | type) == "object"
        then
          ( if (.defaults.files | has("prTemplateHeadings")) and (.defaults.files.prTemplateHeadings != null)
                and ((.defaults.files.prTemplateHeadings | is_nonempty_str_array) | not)
              then ["defaults.files.prTemplateHeadings must be an array of non-empty single-line strings"] else [] end )
          + ( if (.defaults.files | has("prTemplateSource")) and (.defaults.files.prTemplateSource != null)
                and (((.defaults.files.prTemplateSource | type) != "string") or (.defaults.files.prTemplateSource | length) == 0)
              then ["defaults.files.prTemplateSource must be a non-empty string"] else [] end )
        else [] end )
  # `protectionFloors` marks protection values as minima (see profile-schema.md). The
  # strict direction is a fixed table in settings-diff.sh, so a key outside it would be
  # silently ignored there — reject it here, where the author can still fix it.
  , ( if (.defaults | type) == "object" and (.defaults | has("protectionFloors"))
        then ( if ((.defaults.protectionFloors | type) != "array")
                 then ["defaults.protectionFloors must be an array of protection key names"]
               else [ .defaults.protectionFloors[]
                      | select(. as $k | $floorable | index([$k]) | not)
                      | "defaults.protectionFloors names \(. | tojson), which is not a key that can be a floor — one of: "
                        + ($floorable | join(", ")) ] end )
        else [] end )
  , ( if (.languages | type) != "object" then ["languages must be an object"]
      elif (.languages | length) == 0 then ["languages is empty — nothing can resolve against this profile"]
      else [] end )
  , ( if has("repoOverrides") and ((.repoOverrides | type) != "object")
        then ["repoOverrides must be an object"] else [] end )
  , ( if (.languages | type) == "object"
        then [ .languages | to_entries[] | .key as $k | .value | block_errors("languages.\($k)"; "languages") ] | add // []
        else [] end )
  , ( if (.repoOverrides? | type) == "object"
        then [ .repoOverrides | to_entries[] | .key as $k | .value | block_errors("repoOverrides.\($k)"; "override") ] | add // []
        else [] end )
  ] | add | .[]
' "$profile")"

if [ -n "$errors" ]; then
  printf 'profile-resolve: %s is not a valid repo profile:\n' "$profile" >&2
  printf '%s\n' "$errors" | sed 's/^/  - /' >&2
  exit 1
fi

# A repo reachable through two override keys (its short name and its full slug) means one
# of them is dead weight the author believes is live. Not fatal — the precedence is
# defined — but always worth saying.
dupes="$(jq -r '
  (.repoOverrides // {}) | keys_unsorted
  | map({ key: ., short: (. | split("/") | last) })
  | group_by(.short) | map(select(length > 1)) | .[]
  | "two repoOverrides keys resolve to the same repo: " + (map(.key) | join(", ")) + " — the full slug wins"
' "$profile")"
[ -z "$dupes" ] || printf '%s\n' "$dupes" | sed 's/^/profile-resolve: warning: /' >&2

case "$mode" in
  validate)
    printf 'profile-resolve: %s is a valid repo profile (v%s, %s languages)\n' \
      "$profile" "$(jq -r '.profileVersion' "$profile")" "$(jq -r '.languages | length' "$profile")"
    exit 0 ;;
  languages)
    jq -r '.languages | keys_unsorted[]' "$profile"
    exit 0 ;;
esac

# ── Resolve ──────────────────────────────────────────────────────────────────
[ -n "$repo" ]     || { echo "profile-resolve: --repo is required to resolve" >&2; usage; exit 2; }
[ -n "$language" ] || { echo "profile-resolve: --language is required to resolve" >&2; usage; exit 2; }

jq -e --arg l "$language" '.languages | has($l)' "$profile" >/dev/null 2>&1 || die \
  "language \"$language\" has no entry in $profile." \
  "Known languages: $(jq -r '.languages | keys_unsorted | join(", ")' "$profile")" \
  "A repo whose language the profile doesn't name is an error, not a silent skip — it is" \
  "the repo that gets missed when the standard is applied. Add the language, or fix the repo's."

jq --arg repo "$repo" --arg lang "$language" '
  ($repo | split("/") | last) as $name
  | (.repoOverrides // {}) as $ov
  # An exact match on what the caller passed wins; a full slug therefore beats the short
  # name whenever a profile carries both keys.
  | (if ($ov | has($repo)) then $repo
     elif ($ov | has($name)) then $name
     else null end) as $key
  | .defaults as $d
  | .languages[$lang] as $l
  | (if $key == null then {} else $ov[$key] end) as $o
  # `*` is jq'\''s recursive object merge: objects merge key by key at every depth, arrays
  # and scalars are replaced by the right-hand side, and an explicit null on the right
  # wins over whatever the left held. That is rules 1-3 of the contract, exactly.
  | ($d * $l * $o) as $merged
  # requiredChecks is the one additive key: language order first, then override entries
  # not already present. There is deliberately no way to subtract one.
  | ( [ ($d.requiredChecks // [])[], ($l.requiredChecks // [])[], ($o.requiredChecks // [])[] ]
      | reduce .[] as $c ([]; if index([$c]) != null then . else . + [$c] end) ) as $checks
  | ($merged + { requiredChecks: $checks }) as $merged
  # A coverage exemption is the absence of a gate, not a floor of zero: when coverage
  # resolves to null the coverage command is ignored wherever it came from, so it is
  # nulled here rather than left for each consumer to remember.
  | (if $merged.coverage == null and (($merged.commands? | type) == "object")
       then $merged | .commands.coverage = null
       else $merged end) as $merged
  # An override'\''s `visibility` is the one declared exception to the fixed `private`:
  # effective.private stays the single answer to "should this repo be private", and
  # effective.visibility is present exactly when that answer came from an override.
  | (if ($merged | has("visibility"))
       then $merged | .private = (.visibility == "private")
       else $merged end) as $merged
  | { repo: $repo, name: $name, language: $lang, overrideKey: $key, effective: $merged }
' "$profile"
