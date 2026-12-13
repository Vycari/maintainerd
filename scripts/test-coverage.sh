#!/usr/bin/env bash
#
# Tests for the coverage-ratchet shell helpers in plugins/core/scripts/.
#
# They are shell, they run unattended in every consuming repo's CI, and they are the only
# thing standing between a coverage regression and main — so the cases that matter most
# here are the ones where a bug would make the gate *pass*: a missing summary, a truncated
# file, a percentage read out of the wrong key. Every one of those must fail closed.
#
#   ./scripts/test-coverage.sh
#
# Requires: bash 3.2+, jq. No network, no fixtures on disk — each case builds its own
# tree in a temp dir, so the tests cannot pass by reading this repo's state.

set -uo pipefail
export LC_ALL=C

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ADAPT="$ROOT/plugins/core/scripts/coverage-adapt.sh"
CHECK="$ROOT/plugins/core/scripts/coverage-check.sh"

pass=0
fail=0

ok()   { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL %s\n' "$1"; [ $# -lt 2 ] || printf '       %s\n' "$2"; }

# Run a command in a scratch dir, capturing status and output.
# Usage: run <dir> <cmd...>   -> sets $status and $output
run() {
  local dir="$1"; shift
  output="$(cd "$dir" && "$@" 2>&1)"
  status=$?
}

scratch() { mktemp -d "${TMPDIR:-/tmp}/maintainerd-cov.XXXXXX"; }

expect_status() {
  local label="$1" want="$2" got="$3" out="$4"
  if [ "$got" = "$want" ]; then ok "$label"; else bad "$label" "expected exit $want, got $got: $out"; fi
}

expect_match() {
  local label="$1" pattern="$2" text="$3"
  case "$text" in
    *"$pattern"*) ok "$label" ;;
    *) bad "$label" "expected to find '$pattern' in: $text" ;;
  esac
}

echo "coverage-adapt.sh"

# ── pytest-cov (coverage.py --cov-report=json) ───────────────────────────────
d="$(scratch)"
cat > "$d/coverage.json" <<'JSON'
{"meta": {"version": "7.6.1"},
 "files": {"src/a.py": {"summary": {"percent_covered": 91.5}}},
 "totals": {"covered_lines": 183, "num_statements": 200, "percent_covered": 91.5,
            "percent_covered_display": "92", "missing_lines": 17, "excluded_lines": 3}}
JSON
run "$d" "$ADAPT" --tool pytest-cov --input coverage.json
expect_status "pytest-cov: exits 0" 0 "$status" "$output"
expect_match "pytest-cov: normalizes to the contract shape" \
  '{"metric":"lines","percent":91.5}' "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -rf "$d"

# ── vitest / istanbul json-summary ───────────────────────────────────────────
d="$(scratch)"
mkdir -p "$d/coverage"
cat > "$d/coverage/coverage-summary.json" <<'JSON'
{"total": {"lines":      {"total": 400, "covered": 262, "skipped": 0, "pct": 65.5},
           "statements": {"total": 410, "covered": 268, "skipped": 0, "pct": 65.36},
           "functions":  {"total": 80,  "covered": 50,  "skipped": 0, "pct": 62.5},
           "branches":   {"total": 120, "covered": 60,  "skipped": 0, "pct": 50}},
 "src/index.ts": {"lines": {"total": 40, "covered": 30, "skipped": 0, "pct": 75}}}
JSON
run "$d" "$ADAPT" --tool istanbul --input coverage/coverage-summary.json
expect_status "istanbul: exits 0" 0 "$status" "$output"
expect_match "istanbul: takes lines.pct, not statements or branches" \
  '{"metric":"lines","percent":65.5}' "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -rf "$d"

# ── llvm-cov export (Swift: `swift test --enable-code-coverage --show-codecov-path`) ──
d="$(scratch)"
cat > "$d/coverage.json" <<'JSON'
{"type": "llvm.coverage.json.export", "version": "2.0.1",
 "data": [{"files": [{"filename": "Sources/A.swift",
                      "summary": {"lines": {"count": 10, "covered": 9, "percent": 90}}}],
           "totals": {"lines":     {"count": 200, "covered": 157, "percent": 78.5},
                      "functions": {"count": 40,  "covered": 20,  "percent": 50},
                      "regions":   {"count": 300, "covered": 120, "percent": 40, "notcovered": 180},
                      "instantiations": {"count": 40, "covered": 20, "percent": 50}}}]}
JSON
run "$d" "$ADAPT" --tool llvm-cov --input coverage.json
expect_status "llvm-cov: exits 0" 0 "$status" "$output"
expect_match "llvm-cov: takes data[0].totals.lines.percent, not functions, regions or a file's" \
  '{"metric":"lines","percent":78.5}' "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -rf "$d"

d="$(scratch)"
echo '{"data": [{"totals": {"lines": {"count": 8, "covered": 3, "percent": 37.5}}}]}' > "$d/coverage.json"
run "$d" "$ADAPT"
expect_status "auto: detects llvm-cov" 0 "$status" "$output"
expect_match "auto: names the llvm-cov shape" "(llvm-cov)" "$output"
expect_match "auto: llvm-cov keeps the fractional percentage" '{"metric":"lines","percent":37.5}' \
  "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
run "$d" "$ADAPT"
expect_status "llvm-cov beside its output: the retry succeeds too" 0 "$status" "$output"
rm -rf "$d"

# llvm-cov reports 0 percent for a build that measured no lines at all; that is not "0%
# covered", so it fails closed the way istanbul's "Unknown" does.
d="$(scratch)"
echo '{"data": [{"totals": {"lines": {"count": 0, "covered": 0, "percent": 0}}}]}' > "$d/coverage.json"
run "$d" "$ADAPT" --tool llvm-cov --input coverage.json
expect_status "llvm-cov with no measured lines: fails rather than reporting 0" 1 "$status" "$output"
expect_match "llvm-cov no lines: names the expected key" "data[0].totals.lines.percent" "$output"
rm -rf "$d"

d="$(scratch)"
echo '{"data": []}' > "$d/coverage.json"
run "$d" "$ADAPT" --tool llvm-cov --input coverage.json
expect_status "llvm-cov with an empty data array: fails" 1 "$status" "$output"
echo '{"totals": {"percent_covered": 50}}' > "$d/coverage.json"
run "$d" "$ADAPT" --tool llvm-cov --input coverage.json
expect_status "llvm-cov forced on another tool's shape: fails" 1 "$status" "$output"
echo '{"data": [{"totals": {"lines": {"count": 4, "covered": 4, "percent": 140}}}]}' > "$d/coverage.json"
run "$d" "$ADAPT" --tool llvm-cov --input coverage.json
expect_status "llvm-cov percentage above 100: fails" 1 "$status" "$output"
rm -rf "$d"

# ── JaCoCo XML (Kotlin/Gradle: the jacoco plugin, or Kover's koverXmlReport) ───────
# Nested counters (method, class, package) come first and must not be read: the number is
# the one that is a direct child of <report>.
d="$(scratch)"
cat > "$d/jacoco.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<!DOCTYPE report PUBLIC "-//JACOCO//DTD Report 1.1//EN" "report.dtd">
<report name="app">
  <sessioninfo id="host-1" start="1" dump="2"/>
  <package name="ai/vycari/app">
    <class name="ai/vycari/app/A" sourcefilename="A.kt">
      <method name="&lt;init&gt;" desc="()V" line="3">
        <counter type="INSTRUCTION" missed="0" covered="5"/>
        <counter type="LINE" missed="0" covered="1"/>
      </method>
      <counter type="LINE" missed="9" covered="1"/>
    </class>
    <sourcefile name="A.kt">
      <line nr="3" mi="0" ci="5" mb="0" cb="0"/>
      <counter type="LINE" missed="9" covered="1"/>
    </sourcefile>
    <counter type="LINE" missed="9" covered="1"/>
  </package>
  <counter type="INSTRUCTION" missed="40" covered="160"/>
  <counter type="BRANCH" missed="10" covered="10"/>
  <counter type="LINE" missed="43" covered="157"/>
  <counter type="METHOD" missed="5" covered="35"/>
</report>
XML
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco: exits 0" 0 "$status" "$output"
expect_match "jacoco: takes the report's own LINE counter, not a nested one or another type" \
  '{"metric":"lines","percent":78.5}' "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -f "$d/coverage-summary.json"
run "$d" "$ADAPT"
expect_status "jacoco: discovers jacoco.xml and auto-detects it" 0 "$status" "$output"
expect_match "jacoco: auto names the shape" "(jacoco)" "$output"
run "$d" "$ADAPT"
expect_status "jacoco beside its output: the retry succeeds too" 0 "$status" "$output"
rm -rf "$d"

# Kover's merged report and a one-line file with a fractional result.
d="$(scratch)"; mkdir -p "$d/build/reports/kover"
echo '<report name="k"><counter type="LINE" missed="5" covered="3"/></report>' > "$d/build/reports/kover/report.xml"
run "$d" "$ADAPT"
expect_status "jacoco: finds Kover's default report path" 0 "$status" "$output"
expect_match "jacoco: keeps the fractional percentage" '{"metric":"lines","percent":37.5}' \
  "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -rf "$d"

# Fail closed.
d="$(scratch)"
echo '<report name="e"><counter type="LINE" missed="0" covered="0"/></report>' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco with no measured lines: fails rather than reporting 0" 1 "$status" "$output"
expect_match "jacoco no lines: names the expected counter" 'type="LINE"' "$output"
echo '<report name="e"><package name="p"><counter type="LINE" missed="1" covered="1"/></package></report>' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco with only nested counters: fails" 1 "$status" "$output"
echo '<report name="e"><counter type="LINE" missed="1" covered="1"/><counter type="LINE" missed="2" covered="2"/></report>' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco with two top-level LINE counters: fails rather than picking one" 1 "$status" "$output"
echo '<coverage line-rate="0.9"><counter type="LINE" missed="1" covered="1"/></coverage>' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco on another XML root (Cobertura): fails" 1 "$status" "$output"
echo '<report name="e"><counter type="LINE" missed="1" covered="1"/>' > "$d/jacoco.xml"
echo '{"totals": {"percent_covered": 50}}' > "$d/coverage.json"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco on a truncated report (never closed): fails" 1 "$status" "$output"
run "$d" "$ADAPT" --tool jacoco --input coverage.json
expect_status "jacoco forced on a JSON file: fails" 1 "$status" "$output"
run "$d" "$ADAPT" --tool istanbul --input jacoco.xml
expect_status "a JSON shape forced on an XML file: fails" 1 "$status" "$output"
run "$d" "$ADAPT" --tool jacoco --input missing.xml
expect_status "jacoco with no such file: fails" 1 "$status" "$output"
rm -rf "$d"

# The parse is a real one, not a split on "<": comments, quoted ">" and a second root.
d="$(scratch)"
echo '<report name="e"><!-- <counter type="LINE" missed="0" covered="100"/> --></report>' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco: a LINE counter inside a comment is not a counter" 1 "$status" "$output"
echo '<report name="e"><!-- see <docs> --><counter type="LINE" missed="10" covered="90"/></report>' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco: a comment holding markup does not break the parse" 0 "$status" "$output"
expect_match "jacoco: comment with markup still reads the counter" '{"metric":"lines","percent":90}' \
  "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -f "$d/coverage-summary.json"
printf '%s\n' '<report name="e">' '<!--' '  <counter type="LINE" missed="0" covered="100"/>' '-->' \
  '<sessioninfo id="a>b" start="1" dump="2"/>' "<counter type='LINE' missed='10' covered='30'/>" '</report>' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco: a multi-line comment and a quoted '>' in an attribute" 0 "$status" "$output"
expect_match "jacoco: quoted '>' and single-quoted attributes read right" '{"metric":"lines","percent":75}' \
  "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -f "$d/coverage-summary.json"
echo '<report name="e"><counter note="type=&quot;LINE&quot;" type="BRANCH" missed="1" covered="1"/></report>' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco: type=\"LINE\" inside another attribute's value is not the type" 1 "$status" "$output"
echo '<report name="m1"></report><report name="m2"><counter type="LINE" missed="10" covered="90"/></report>' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco: two concatenated reports (a second root): fails" 1 "$status" "$output"
echo '<report name="m1"/><coverage><counter type="LINE" missed="10" covered="90"/></coverage>' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco: a self-closing root followed by another root: fails" 1 "$status" "$output"
echo '<report name="e"><counter type="LINE" missed="10" covered="90"/></report><counter type="LINE" missed="1" covered="1"/>' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco: an element after the root closes: fails" 1 "$status" "$output"
echo '<report name="e"><counter type="LINE" missed="10" covered="90"/></report>trailing' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco: text after the root closes: fails" 1 "$status" "$output"
echo '<report name="e"><package name="p"><counter type="LINE" missed="10" covered="90"/></report></package>' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco: mismatched closing tags: fails" 1 "$status" "$output"
echo '<report name="e"><counter type="LINE" missed="10" covered="90"/></report' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco: a truncated closing tag: fails" 1 "$status" "$output"
echo '<report name="e"><counter type="LINE" missed="10" covered="90"/><!-- unterminated </report>' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco: an unterminated comment: fails" 1 "$status" "$output"
# A repeated attribute is not well-formed: keeping the last (or first) value would be a guess.
for dup in 'missed="90" covered="10" missed="0"' 'missed="0" covered="10" covered="90"' \
           'type="BRANCH" missed="0" covered="10" type="LINE"'; do
  echo "<report name=\"e\"><counter type=\"LINE\" $dup/></report>" > "$d/jacoco.xml"
  [ "${dup#type}" = "$dup" ] || echo "<report name=\"e\"><counter $dup/></report>" > "$d/jacoco.xml"
  run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
  expect_status "jacoco: a repeated attribute fails closed ($dup)" 1 "$status" "$output"
done
echo '<report name="e" name="f"><counter type="LINE" missed="10" covered="90"/></report>' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco: a repeated attribute on any element fails closed" 1 "$status" "$output"
rm -rf "$d"

# The file name goes to awk on stdin: an operand like report=1.xml is an awk assignment.
d="$(scratch)"
echo '<report name="a"><counter type="LINE" missed="20" covered="80"/></report>' > "$d/report=1.xml"
run "$d" "$ADAPT" --tool jacoco --input report=1.xml
expect_status "jacoco: a file name containing '=' is read as a file" 0 "$status" "$output"
expect_match "jacoco: '=' file name reads its own counter" '{"metric":"lines","percent":80}' \
  "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -f "$d/coverage-summary.json"
output="$(cd "$d" && sleep 1 | "$ADAPT" --tool jacoco --input report=1.xml 2>&1)"; status=$?
expect_status "jacoco: '=' file name with an open stdin does not wait on stdin" 0 "$status" "$output"
printf '%s' '<?xml version="1.0"?><report name="a"><counter type="LINE" missed="1" covered="3"/></report>' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco: one line with no trailing newline (as JaCoCo writes it)" 0 "$status" "$output"
expect_match "jacoco: no trailing newline reads the counter" '{"metric":"lines","percent":75}' \
  "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -f "$d/coverage-summary.json"
printf '%s' '<report name="a"><counter type="LINE" missed="1" covered="3"/></report' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco: truncated inside the last tag with no newline: fails" 1 "$status" "$output"
echo '<report name="e"><counter type="LINE" missed="100" covered="0"/></report>' > "$d/jacoco.xml"
run "$d" "$ADAPT" --tool jacoco --input jacoco.xml
expect_status "jacoco: lines measured but none covered is 0%, not a failure" 0 "$status" "$output"
expect_match "jacoco: 0% covered" '{"metric":"lines","percent":0}' "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -rf "$d"

# ── an explicit --tool re-run on its own output (maintainerd#165) ─────────────
d="$(scratch)"
echo '{"totals": {"percent_covered": 77.25}}' > "$d/coverage-summary.json"
run "$d" "$ADAPT" --tool pytest-cov --input coverage-summary.json
expect_status "pytest-cov: rewrites in place" 0 "$status" "$output"
run "$d" "$ADAPT" --tool pytest-cov --input coverage-summary.json
expect_status "pytest-cov: re-running on its own output is a no-op" 0 "$status" "$output"
expect_match "pytest-cov: the no-op preserves the percentage" '"percent":77.25' "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -rf "$d"

d="$(scratch)"
echo '{"total": {"lines": {"pct": 64.5}}}' > "$d/coverage-summary.json"
run "$d" "$ADAPT" --tool istanbul --input coverage-summary.json
run "$d" "$ADAPT" --tool istanbul --input coverage-summary.json
expect_status "istanbul: re-running on its own output is a no-op" 0 "$status" "$output"
expect_match "istanbul: the no-op preserves the percentage" '"percent":64.5' "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -rf "$d"

d="$(scratch)"
echo '{"data": [{"totals": {"lines": {"percent": 58.5, "count": 10}}}]}' > "$d/coverage-summary.json"
run "$d" "$ADAPT" --tool llvm-cov --input coverage-summary.json
run "$d" "$ADAPT" --tool llvm-cov --input coverage-summary.json
expect_status "llvm-cov: re-running on its own output is a no-op" 0 "$status" "$output"
expect_match "llvm-cov: the no-op preserves the percentage" '"percent":58.5' "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -rf "$d"

d="$(scratch)"
printf '<report name="x"><counter type="LINE" missed="1" covered="3"/></report>\n' > "$d/coverage-summary.json"
run "$d" "$ADAPT" --tool jacoco --input coverage-summary.json
expect_status "jacoco in place: rewrites" 0 "$status" "$output"
run "$d" "$ADAPT" --tool jacoco --input coverage-summary.json
expect_status "jacoco: re-running on its own output is a no-op" 0 "$status" "$output"
expect_match "jacoco: the no-op preserves the percentage" '"percent":75' "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -rf "$d"

d="$(scratch)"
echo '{"metric": "lines", "percent": 90}' > "$d/other.json"
run "$d" "$ADAPT" --tool pytest-cov --input other.json
expect_status "forced shape: a normalized file that is not the output still fails" 1 "$status" "$output"
rm -rf "$d"

# ── auto-detection, both shapes and its own output ───────────────────────────
d="$(scratch)"
echo '{"totals": {"percent_covered": 77.25}}' > "$d/coverage-summary.json"
run "$d" "$ADAPT"
expect_status "auto: detects pytest-cov" 0 "$status" "$output"
expect_match "auto: rewrites in place" '"percent":77.25' "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
run "$d" "$ADAPT"
expect_status "auto: re-running on its own output is a no-op, not an error" 0 "$status" "$output"
expect_match "auto: the no-op preserves the percentage" '"percent":77.25' "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -rf "$d"

d="$(scratch)"
echo '{"total": {"lines": {"pct": 42}}}' > "$d/coverage.json"
run "$d" "$ADAPT"
expect_status "auto: detects istanbul" 0 "$status" "$output"
expect_match "auto: integer percentages stay numbers" '{"metric":"lines","percent":42}' \
  "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -rf "$d"

# ── failing closed ───────────────────────────────────────────────────────────
d="$(scratch)"
run "$d" "$ADAPT"
expect_status "no input anywhere: fails" 1 "$status" "$output"
expect_match "no input: says what to run" "commands.coverage" "$output"
rm -rf "$d"

# Two rival *measurements*: a leftover root summary in a tool's own shape beside the
# coverage.json this run wrote. Ranking either way gates this commit on a previous run's
# number, so neither is chosen.
d="$(scratch)"
echo '{"total": {"lines": {"pct": 99}}}' > "$d/coverage-summary.json"      # an older run's
echo '{"totals": {"percent_covered": 40}}' > "$d/coverage.json"            # this run's
run "$d" "$ADAPT"
expect_status "two candidate measurements: refuses to choose" 1 "$status" "$output"
expect_match "two candidates: names both" "coverage-summary.json, coverage.json" "$output"
expect_match "two candidates: leaves the files alone" '"pct": 99' "$(cat "$d/coverage-summary.json")"
run "$d" "$ADAPT" --input coverage.json
expect_status "--input resolves the ambiguity" 0 "$status" "$output"
expect_match "--input: the named file is the one that counts" '{"metric":"lines","percent":40}' \
  "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -rf "$d"

# ...but the adapter's OWN output is not a rival measurement. The native input stays on
# disk after the first run, so a retried CI step must still work — and must re-read the
# native file rather than no-opping on the previous normalization.
d="$(scratch)"
mkdir -p "$d/coverage"
echo '{"total": {"lines": {"pct": 65.5}}}' > "$d/coverage/coverage-summary.json"
run "$d" "$ADAPT"
expect_status "istanbul in coverage/: first run succeeds" 0 "$status" "$output"
run "$d" "$ADAPT"
expect_status "istanbul in coverage/: the retry is a no-op, not an ambiguity error" 0 "$status" "$output"
expect_match "the retry re-reads the native input" "coverage/coverage-summary.json (istanbul)" "$output"
expect_match "the retry's number is unchanged" '{"metric":"lines","percent":65.5}' \
  "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -rf "$d"

d="$(scratch)"
echo '{"totals": {"percent_covered": 88.25}}' > "$d/coverage.json"
run "$d" "$ADAPT"
expect_status "pytest-cov beside its output: first run succeeds" 0 "$status" "$output"
run "$d" "$ADAPT"
expect_status "pytest-cov beside its output: the retry succeeds too" 0 "$status" "$output"
expect_match "the retry's number is unchanged" '{"metric":"lines","percent":88.25}' \
  "$(jq -c . "$d/coverage-summary.json" 2>/dev/null)"
rm -rf "$d"

d="$(scratch)"
printf '{"totals": {"percent_cov' > "$d/coverage.json"     # truncated mid-write
run "$d" "$ADAPT" --input coverage.json
expect_status "malformed JSON: fails" 1 "$status" "$output"
expect_match "malformed JSON: refuses to guess" "refusing to guess" "$output"
if [ -f "$d/coverage-summary.json" ]; then
  bad "malformed JSON: writes no output" "wrote a summary anyway"
else
  ok "malformed JSON: writes no output"
fi
rm -rf "$d"

d="$(scratch)"
# istanbul writes the string "Unknown" when it measured no lines at all.
echo '{"total": {"lines": {"total": 0, "covered": 0, "pct": "Unknown"}}}' > "$d/coverage.json"
run "$d" "$ADAPT" --tool istanbul --input coverage.json
expect_status "istanbul \"Unknown\": fails rather than coercing to 0" 1 "$status" "$output"
rm -rf "$d"

d="$(scratch)"
echo '{"totals": {"percent_covered": 183}}' > "$d/coverage.json"
run "$d" "$ADAPT" --tool pytest-cov --input coverage.json
expect_status "a percentage above 100: fails" 1 "$status" "$output"
rm -rf "$d"

d="$(scratch)"
echo '{"coverage": "great"}' > "$d/coverage.json"
run "$d" "$ADAPT" --input coverage.json
expect_status "an unrecognized shape: fails" 1 "$status" "$output"
expect_match "unrecognized shape: names the keys it looked for" "percent_covered" "$output"
rm -rf "$d"

d="$(scratch)"
echo '{"totals": {"percent_covered": 50}}' > "$d/coverage.json"
run "$d" "$ADAPT" --tool cobertura --input coverage.json
expect_status "an unknown --tool: usage error (2), not a coverage failure" 2 "$status" "$output"
run "$d" "$ADAPT" --input
expect_status "a flag with no value: usage error" 2 "$status" "$output"
rm -rf "$d"

echo
echo "coverage-check.sh"

# A repo tree: .claude/maintainerd.json with a floor, plus a summary.
mkrepo() {
  local dir floor percent
  dir="$(scratch)"; floor="$1"; percent="${2:-}"
  mkdir -p "$dir/.claude"
  if [ "$floor" = "none" ]; then
    printf '{"repo": "o/r"}\n' > "$dir/.claude/maintainerd.json"
  else
    printf '{"repo": "o/r", "coverage": {"floor": %s, "floorCommit": "abc1234"}}\n' "$floor" \
      > "$dir/.claude/maintainerd.json"
  fi
  [ -z "$percent" ] || printf '{"metric": "lines", "percent": %s}\n' "$percent" > "$dir/coverage-summary.json"
  printf '%s' "$dir"
}

d="$(mkrepo 80 92.4)"
run "$d" "$CHECK"
expect_status "above the floor: passes" 0 "$status" "$output"
expect_match "above the floor: reports both numbers" "92.4% (floor 80%)" "$output"
rm -rf "$d"

d="$(mkrepo 85 85)"
run "$d" "$CHECK"
expect_status "exactly at the floor: passes" 0 "$status" "$output"
rm -rf "$d"

d="$(mkrepo 85 85.0)"
run "$d" "$CHECK"
expect_status "at the floor as a float: passes" 0 "$status" "$output"
rm -rf "$d"

d="$(mkrepo 85 84.99)"
run "$d" "$CHECK"
expect_status "a fraction below the floor: fails" 1 "$status" "$output"
expect_match "below the floor: says the ratchet may not be lowered" "may rise, never fall" "$output"
rm -rf "$d"

d="$(mkrepo 0 0)"
run "$d" "$CHECK"
expect_status "a floor of 0 with 0% measured: passes" 0 "$status" "$output"
rm -rf "$d"

d="$(mkrepo 80)"                                    # config, but no summary written
run "$d" "$CHECK"
expect_status "missing summary: fails closed" 1 "$status" "$output"
expect_match "missing summary: says why it failed closed" "never ran" "$output"
rm -rf "$d"

d="$(mkrepo 80)"
printf '{"metric": "lines", "perce' > "$d/coverage-summary.json"
run "$d" "$CHECK"
expect_status "malformed summary: fails closed" 1 "$status" "$output"
expect_match "malformed summary: names the file" "coverage-summary.json is not a JSON object" "$output"
rm -rf "$d"

d="$(mkrepo 80)"
echo '{"totals": {"percent_covered": 91.5}}' > "$d/coverage-summary.json"
run "$d" "$CHECK"
expect_status "un-normalized summary: fails rather than reading a native shape" 1 "$status" "$output"
expect_match "un-normalized summary: points at the adapter" "coverage-adapt.sh" "$output"
rm -rf "$d"

d="$(mkrepo 80)"
echo '{"metric": "lines", "percent": "91.5"}' > "$d/coverage-summary.json"
run "$d" "$CHECK"
expect_status "a stringified percentage: fails" 1 "$status" "$output"
rm -rf "$d"

d="$(mkrepo none 91.5)"
run "$d" "$CHECK"
expect_status "no coverage.floor: fails closed" 1 "$status" "$output"
expect_match "no floor: names the adopt invocation" "/bootstrap --adopt" "$output"
rm -rf "$d"

d="$(scratch)"
printf '{"metric": "lines", "percent": 91.5}\n' > "$d/coverage-summary.json"
run "$d" "$CHECK"
expect_status "no config at all: fails closed" 1 "$status" "$output"
rm -rf "$d"

d="$(mkrepo '"eighty"' 91.5)"
run "$d" "$CHECK"
expect_status "a non-numeric floor: fails" 1 "$status" "$output"
rm -rf "$d"

d="$(mkrepo 120 91.5)"
run "$d" "$CHECK"
expect_status "a floor above 100: fails" 1 "$status" "$output"
rm -rf "$d"

d="$(mkrepo 80 70)"
run "$d" "$CHECK" --floor 60
expect_status "--floor overrides the config" 0 "$status" "$output"
rm -rf "$d"

d="$(mkrepo 80 92.4)"
run "$d" env GITHUB_ACTIONS=true "$CHECK" --summary coverage-summary.json
expect_status "an explicit --summary path resolves" 0 "$status" "$output"
rm -rf "$d"

d="$(mkrepo 95 92.4)"
run "$d" env GITHUB_ACTIONS=true "$CHECK"
expect_match "on Actions, a failure is annotated" "::error::" "$output"
rm -rf "$d"

# A JSON document that is valid but not an object: every read below indexes the top level,
# and jq *errors* on indexing an array. The finding must survive that.
d="$(mkrepo 80)"
echo '[{"percent": 91.5}]' > "$d/coverage-summary.json"
run "$d" "$CHECK"
expect_status "a JSON array where the summary should be: fails with a finding" 1 "$status" "$output"
expect_match "a JSON array: names the file, not a jq error" "is not a JSON object" "$output"
rm -rf "$d"

d="$(mkrepo 80 91.5)"
printf '["not a config"]\n' > "$d/.claude/maintainerd.json"
run "$d" "$CHECK"
expect_status "a config that is not an object: fails with a finding" 1 "$status" "$output"
rm -rf "$d"

d="$(mkrepo 80 91.5)"
printf '{"coverage":{"floor":80,"floorCommit":"9f2c1ab","workflow":"coverage.yml","cadence":"scheduled"}}\n' > "$d/.claude/maintainerd.json"
run "$d" "$CHECK"
expect_status "config with coverage.workflow and coverage.cadence: passes" 0 "$status" "$output"
rm -rf "$d"

d="$(scratch)"
echo '[1, 2, 3]' > "$d/coverage.json"
run "$d" "$ADAPT" --input coverage.json
expect_status "adapter, a JSON array: fails with a finding" 1 "$status" "$output"
expect_match "adapter, a JSON array: names the shape" "not a valid JSON object" "$output"
rm -rf "$d"

echo
echo "version stamps and vendored-stamp-check.sh"

STAMPCHK="$ROOT/plugins/core/scripts/vendored-stamp-check.sh"
BUMP="$ROOT/scripts/bump-version.py"
CANON_DIR="$ROOT/plugins/core/scripts"

core_version="$(jq -r '.version' "$ROOT/plugins/core/.claude-plugin/plugin.json")"
for f in coverage-adapt.sh coverage-check.sh; do
  stamp="$(sed -n 's/^# maintainerd-core: \([0-9][0-9.]*\)$/\1/p' "$CANON_DIR/$f")"
  if [ "$stamp" = "$core_version" ]; then ok "$f stamp matches the core plugin version"
  else bad "$f stamp matches the core plugin version" "stamp '$stamp' vs plugin.json '$core_version': run scripts/bump-version.py or fix the stamp"; fi
done

d="$(scratch)"; mkdir -p "$d/v"
cp "$CANON_DIR/coverage-adapt.sh" "$CANON_DIR/coverage-check.sh" "$d/v/"
run "$d" "$STAMPCHK" --vendored-dir "$d/v" --canonical-dir "$CANON_DIR"
expect_status "an exact copy: reports current, exit 0" 0 "$status" "$output"
expect_match "an exact copy: says current" "current" "$output"

echo '# local edit' >> "$d/v/coverage-adapt.sh"
run "$d" "$STAMPCHK" --vendored-dir "$d/v" --canonical-dir "$CANON_DIR"
expect_status "a current stamp on a changed script: MODIFIED, exit 1" 1 "$status" "$output"
expect_match "a current stamp on a changed script: says MODIFIED" "MODIFIED" "$output"
expect_match "MODIFIED: prints the copy command" "fix: cp " "$output"
cp "$CANON_DIR/coverage-adapt.sh" "$d/v/"

sed -i.bak 's/^# maintainerd-core: .*/# maintainerd-core: 0.0.1/' "$d/v/coverage-check.sh"; rm -f "$d/v/coverage-check.sh.bak"
run "$d" "$STAMPCHK" --vendored-dir "$d/v" --canonical-dir "$CANON_DIR"
expect_status "an old stamp on an unchanged script: behind, still exit 0" 0 "$status" "$output"
expect_match "an old stamp on an unchanged script: says behind" "behind" "$output"

echo '# local edit' >> "$d/v/coverage-check.sh"
run "$d" "$STAMPCHK" --vendored-dir "$d/v" --canonical-dir "$CANON_DIR"
expect_status "an old stamp and a changed script: STALE, exit 1" 1 "$status" "$output"
expect_match "STALE: prints the copy command" "fix: cp " "$output"

grep -v '^# maintainerd-core: ' "$CANON_DIR/coverage-adapt.sh" > "$d/v/coverage-adapt.sh"
echo '# local edit' >> "$d/v/coverage-adapt.sh"
run "$d" "$STAMPCHK" --vendored-dir "$d/v" --canonical-dir "$CANON_DIR"
expect_match "a pre-stamp copy that differs: UNSTAMPED" "UNSTAMPED" "$output"

rm -f "$d/v/coverage-adapt.sh"
run "$d" "$STAMPCHK" --vendored-dir "$d/v" --canonical-dir "$CANON_DIR"
expect_match "a missing copy: MISSING" "MISSING" "$output"
expect_status "a missing copy: exit 1" 1 "$status" "$output"

run "$d" "$STAMPCHK" --vendored-dir "$d/v" --canonical-dir "$d/nowhere"
expect_status "an unreadable canonical: fails with exit 2, never passes" 2 "$status" "$output"
rm -rf "$d"

# bump-version.py rewrites the stamp: build a one-plugin tree around a copy of the script.
d="$(scratch)"; mkdir -p "$d/scripts" "$d/.claude-plugin" "$d/plugins/core/.claude-plugin" "$d/plugins/core/scripts"
cp "$BUMP" "$d/scripts/bump-version.py"
printf '{\n  "plugins": [\n    {\n      "name": "maintainerd-core",\n      "source": "./plugins/core",\n      "version": "1.2.3"\n    }\n  ]\n}\n' > "$d/.claude-plugin/marketplace.json"
printf '{\n  "name": "maintainerd-core",\n  "version": "1.2.3"\n}\n' > "$d/plugins/core/.claude-plugin/plugin.json"
printf '#!/usr/bin/env bash\n# maintainerd-core: 1.2.3\n# not a stamp: maintainerd-core: 9.9.9\n' > "$d/plugins/core/scripts/x.sh"
printf 'no stamp here\n' > "$d/plugins/core/scripts/y.sh"
run "$d" python3 scripts/bump-version.py core
expect_status "bump-version on a stamped plugin: succeeds" 0 "$status" "$output"
expect_match "bump-version rewrites the stamp to the new version" "# maintainerd-core: 1.2.4" "$(cat "$d/plugins/core/scripts/x.sh")"
expect_match "bump-version leaves a stamp-shaped comment mid-line alone" "not a stamp: maintainerd-core: 9.9.9" "$(cat "$d/plugins/core/scripts/x.sh")"
expect_match "bump-version leaves an unstamped script alone" "no stamp here" "$(cat "$d/plugins/core/scripts/y.sh")"
rm -rf "$d"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
