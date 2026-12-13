#!/usr/bin/env bash
#
# coverage-adapt.sh — normalize a coverage tool's native JSON into the maintainerd
# coverage summary contract (JaCoCo is the one XML input; the rest are JSON):
#
#     {"metric": "lines", "percent": <float>}
#
# Canonical source: maintainerd, plugins/core/scripts/coverage-adapt.sh
# maintainerd-core: 0.6.48
# A consuming repo carries a copy at .claude/maintainerd/coverage-adapt.sh so CI can run
# it without the plugin installed. The `maintainerd-core:` line above is the version this
# copy was taken from; the release tooling rewrites it, and `doctor` compares it with the
# loaded plugin (scripts/vendored-stamp-check.sh). Re-copy when it reports a difference.
#
#   coverage-adapt.sh                                  # auto-detect the one input and its format
#   coverage-adapt.sh --tool pytest-cov                # force the pytest-cov (coverage.py) shape
#   coverage-adapt.sh --tool istanbul --input coverage/coverage-summary.json
#   coverage-adapt.sh --tool llvm-cov --input coverage.json   # llvm-cov export JSON (Swift)
#   coverage-adapt.sh --tool jacoco --input build/reports/kover/report.xml   # JaCoCo XML (Kotlin/Gradle)
#   coverage-adapt.sh --output build/coverage-summary.json
#
# Line coverage only. Branch coverage is deliberately not gated: it is noisier, moves for
# reasons unrelated to test quality, and a ratchet on it ratchets on noise.
#
# Requires: bash 3.2+, jq, awk. (JaCoCo XML is read with awk, so no XML tool is needed.)
#
# Exits non-zero — and writes nothing — on anything it cannot read with certainty. A
# coverage gate that guesses a number is worse than one that stops.

set -euo pipefail
# Float parsing and printing must not follow the runner's locale: a comma decimal
# separator turns 87.4 into 87 in awk, and the gate silently moves.
export LC_ALL=C

usage() {
  cat >&2 <<'USAGE'
usage: coverage-adapt.sh [--tool auto|pytest-cov|istanbul|llvm-cov|jacoco] [--input FILE] [--output FILE]

  --tool    input format. Default "auto": detect from the file's shape.
              pytest-cov  coverage.py / pytest-cov `--cov-report=json`  (.totals.percent_covered)
              istanbul    vitest / jest / nyc `json-summary`            (.total.lines.pct)
              llvm-cov    `llvm-cov export` JSON (SwiftPM codecov)      (.data[0].totals.lines.percent)
              jacoco      JaCoCo XML, from the Gradle `jacoco` plugin or Kover's `koverXmlReport`
                          (the report's own top-level LINE counter: covered / (missed + covered))
                          One report only: a multi-module build aggregates first.
  --input   the tool's native report. Default: whichever ONE of coverage-summary.json,
            coverage.json, coverage/coverage-summary.json, jacoco.xml,
            build/reports/kover/report.xml, build/reports/jacoco/test/jacocoTestReport.xml
            holds a measurement. Two or more
            is an error, not a ranking: one of them is a previous run's number. This
            script's own normalized output does not count as a rival measurement.
  --output  where to write the normalized summary. Default: coverage-summary.json
USAGE
}

tool=auto
input=""
output="coverage-summary.json"

while [ $# -gt 0 ]; do
  case "$1" in
    --tool)   [ $# -ge 2 ] || { echo "coverage-adapt: --tool needs a value" >&2; exit 2; }; tool="$2"; shift 2 ;;
    --input)  [ $# -ge 2 ] || { echo "coverage-adapt: --input needs a value" >&2; exit 2; }; input="$2"; shift 2 ;;
    --output) [ $# -ge 2 ] || { echo "coverage-adapt: --output needs a value" >&2; exit 2; }; output="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "coverage-adapt: unknown argument: $1" >&2; usage; exit 2 ;;
  esac
done

case "$tool" in
  auto|pytest-cov|istanbul|llvm-cov|jacoco) ;;
  *) echo "coverage-adapt: unknown --tool '$tool' (auto|pytest-cov|istanbul|llvm-cov|jacoco)" >&2; exit 2 ;;
esac

command -v jq >/dev/null 2>&1 || {
  echo "coverage-adapt: jq is not installed — the summary cannot be read" >&2; exit 2; }

# Discovery refuses to choose between two *measurements* rather than ranking them: a repo
# whose tool writes coverage.json while an unrelated coverage-summary.json is still lying
# around has two plausible inputs, and either ranking silently gates the current commit on
# a previous run's number — the one failure this whole gate exists to prevent.
#
# The adapter's own earlier output is the exception, and not a special case so much as the
# absence of one: an already-normalized file sitting at the output path is this script's
# work, not a rival measurement, so a native input beside it simply wins. That keeps the
# step re-runnable, which matters because CI steps get retried.
if [ -z "$input" ]; then
  found=""
  own_output=""
  count=0
  for candidate in coverage-summary.json coverage.json coverage/coverage-summary.json \
      jacoco.xml build/reports/kover/report.xml build/reports/jacoco/test/jacocoTestReport.xml; do
    [ -f "$candidate" ] || continue
    if [ "$candidate" = "$output" ] && jq -e \
        'type == "object" and .metric == "lines" and (.percent | type == "number")' \
        "$candidate" >/dev/null 2>&1; then
      own_output="$candidate"
      continue
    fi
    found="${found:+$found, }$candidate"
    input="$candidate"
    count=$((count + 1))
  done

  if [ "$count" -gt 1 ]; then
    echo "coverage-adapt: more than one coverage report is present ($found)." >&2
    echo "  One of them is probably left over from an earlier run, and gating on the wrong" >&2
    echo "  one would check this commit against a previous commit's number. Pass --input to" >&2
    echo "  name the file this run wrote, or delete the stale one before the coverage step." >&2
    exit 1
  fi
  # Nothing but our own output: the re-run no-op.
  if [ "$count" -eq 0 ] && [ -n "$own_output" ]; then input="$own_output"; fi
fi

if [ -z "$input" ] || [ ! -f "$input" ]; then
  echo "coverage-adapt: no coverage report found${input:+ at $input}." >&2
  echo "  Run the repo's commands.coverage first, or pass --input." >&2
  exit 1
fi

# JaCoCo is the one XML shape. A file whose first non-blank character is `<` is XML, and
# only the jacoco shape (forced, or by auto-detection) reads it; every JSON shape refuses it.
is_xml=0
if [ "$(LC_ALL=C tr -d ' \t\r\n' < "$input" | head -c 1)" = "<" ]; then is_xml=1; fi

# The input is this script's own earlier output (the output path, already normalized): the
# re-run no-op, whatever --tool says. With an explicit --tool the step otherwise fails on a
# retry, because the raw report it named was rewritten in place. Only the output path
# qualifies, so a normalized file named as some other input still fails the forced shape.
own=0
if [ "$is_xml" = 0 ] && [ -f "$output" ] && [ "$input" -ef "$output" ] && jq -e \
    'type == "object" and .metric == "lines" and (.percent | type == "number")' \
    "$input" >/dev/null 2>&1; then
  own=1
fi

if [ "$own" = 1 ]; then
  :
elif [ "$tool" = "jacoco" ] || { [ "$tool" = "auto" ] && [ "$is_xml" = 1 ]; }; then
  [ "$is_xml" = 1 ] || {
    echo "coverage-adapt: $input is not XML, and the jacoco shape reads a JaCoCo XML report." >&2; exit 1; }
else
  [ "$is_xml" = 0 ] || {
    echo "coverage-adapt: $input is XML; only --tool jacoco (or auto) reads XML." >&2; exit 1; }
  # `type == "object"` rather than a bare parse check: every shape below indexes the top
  # level, and indexing an array or a string is a jq *error*, which would surface as a raw
  # jq message rather than as this one.
  jq -e 'type == "object"' "$input" >/dev/null 2>&1 || {
    echo "coverage-adapt: $input is not a valid JSON object — refusing to guess a percentage." >&2
    exit 1; }
fi

# Each supported shape, as the jq path to its line-coverage percentage. The normalized
# shape is included so re-running the adapter on its own output is a no-op rather than an
# error: CI steps get re-run, and a step that only works once is a step that breaks.
percent=""
detected=""
# llvm-cov export wraps its totals in a one-element `data` array. A `count` of 0 means it
# measured no lines at all and reports 0 percent for it; like istanbul's "Unknown", that is
# "nothing was measured", not "0% covered", so it matches no shape and fails closed.
LLVM_COV_FILTER='select((.data | type == "array") and (.data[0].totals.lines.percent | type == "number")
                        and ((.data[0].totals.lines.count // 1) > 0)) | .data[0].totals.lines.percent'
try_shape() {
  local name="$1" filter="$2" value
  value="$(jq -r "$filter // empty" "$input" 2>/dev/null || true)"
  if [ -n "$value" ]; then detected="$name"; percent="$value"; return 0; fi
  return 1
}

# JaCoCo: the percentage is the report element's OWN top-level LINE counter, the one that
# is a direct child of <report>. Counters nest (package, class, method, sourcefile), so a
# plain grep for type="LINE" would read the first method's. The file is tokenized rather
# than split on "<", so no XML tool is needed and the parse is still a real one: comments,
# CDATA, processing instructions and the DOCTYPE are skipped whole (a counter inside a
# comment is not a counter), a tag ends at the first ">" outside quotes, every attribute
# must parse and appear at most once in its tag, closing tags must match their opening
# tags, and there is exactly one root element with nothing but whitespace, comments and
# PIs after it. Anything else is
# malformed and prints nothing. Prints "<missed> <covered>" for exactly one top-level LINE
# counter in a <report> root, and nothing otherwise, so a malformed, empty or ambiguous
# report fails closed. A total of 0 lines is "nothing measured", not "0%".
#
# The file is fed on stdin, never as an awk operand: awk treats an operand that looks like
# `name=value` (report=1.xml) as a variable assignment and would then read stdin instead.
# A newline is appended because records end at ">" and a file that ends on its final ">"
# would otherwise never hand that ">" back; trailing whitespace is harmless after the root.
jacoco_percent() {
  { cat < "$input"; printf '\n'; } | awk '
    BEGIN {
      q = sprintf("%c", 39)
      ws = "[ \t\r\n]"
      attr_re = "^" ws "+[A-Za-z_:][-A-Za-z0-9_:.]*" ws "*=" ws "*(\"[^\"]*\"|" q "[^" q "]*" q ")"
      RS = ">"; depth = 0; n = 0; root = ""; rootdone = 0; bad = 0; buf = ""
    }
    function fail() { bad = 1; exit }
    # Character text between tokens: only whitespace is allowed outside the root element.
    function text(t) { if (depth == 0 && t ~ /[^ \t\r\n]/) fail() }
    # Length of the tag starting at s[1] == "<", ending at the first ">" outside quotes
    # (and, for a DOCTYPE, outside its [internal subset]); 0 if it is not complete yet.
    function tag_len(s, i, c, quote, br) {
      quote = ""; br = 0
      for (i = 2; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (quote != "") { if (c == quote) quote = ""; continue }
        if (c == "\"" || c == q) quote = c
        else if (c == "[") br++
        else if (c == "]") br--
        else if (c == ">" && br <= 0) return i
      }
      return 0
    }
    function element(tag, name, rest, a, key, val, closing, selfclose, typ, mi, cv) {
      closing = (substr(tag, 1, 1) == "/")
      if (closing) {
        name = substr(tag, 2); sub(ws "+$", "", name)
        if (depth == 0 || name != stack[depth]) fail()
        depth--
        if (depth == 0) rootdone = 1
        return
      }
      selfclose = (tag ~ /\/$/)
      if (selfclose) tag = substr(tag, 1, length(tag) - 1)
      name = tag; sub(ws ".*", "", name)
      if (name !~ /^[A-Za-z_:][-A-Za-z0-9_:.]*$/) fail()
      if (depth == 0) { if (rootdone) fail(); root = name }
      rest = substr(tag, length(name) + 1)
      typ = ""; mi = ""; cv = ""; split("", seen)
      while (match(rest, attr_re)) {
        a = substr(rest, RSTART, RLENGTH); rest = substr(rest, RSTART + RLENGTH)
        sub("^" ws "+", "", a)
        key = a; sub(ws "*=.*", "", key)
        # A repeated attribute is not well-formed XML; keeping either value would be a guess.
        if (key in seen) fail()
        seen[key] = 1
        val = a; sub("^[^=]*=" ws "*", "", val); val = substr(val, 2, length(val) - 2)
        if (key == "type") typ = val
        else if (key == "missed") mi = val
        else if (key == "covered") cv = val
      }
      if (rest ~ /[^ \t\r\n]/) fail()
      if (name == "counter" && depth == 1 && root == "report" && typ == "LINE") {
        if (mi !~ /^[0-9]+$/ || cv !~ /^[0-9]+$/) fail()
        missed = mi; covered = cv; n++
      }
      if (selfclose) { if (depth == 0) rootdone = 1 }
      else stack[++depth] = name
    }
    # Consume every complete token in buf; leave an incomplete one for the next record.
    function drain(  p, s, e, body) {
      while (buf != "") {
        p = index(buf, "<")
        if (p == 0) { text(buf); buf = ""; return }
        if (p > 1) { text(substr(buf, 1, p - 1)); buf = substr(buf, p) }
        if (substr(buf, 1, 4) == "<!--") {
          e = index(substr(buf, 5), "-->"); if (e == 0) return
          buf = substr(buf, 4 + e + 3); continue
        }
        if (substr(buf, 1, 9) == "<![CDATA[") {
          if (depth == 0) fail()
          e = index(substr(buf, 10), "]]>"); if (e == 0) return
          buf = substr(buf, 9 + e + 3); continue
        }
        if (substr(buf, 1, 2) == "<?") {
          e = index(substr(buf, 3), "?>"); if (e == 0) return
          buf = substr(buf, 2 + e + 2); continue
        }
        e = tag_len(buf); if (e == 0) return
        body = substr(buf, 2, e - 2); buf = substr(buf, e + 1)
        if (substr(body, 1, 1) == "!") { if (root != "") fail(); continue }
        element(body)
      }
    }
    # Records end at ">", not at newlines: JaCoCo writes its whole report on one line, and a
    # line-sized buffer would make the scan quadratic. The ">" each record lost is put back
    # in front of the next, so a tag is only complete once the record after it arrives.
    { if (NR > 1) buf = buf ">"; buf = buf $0; drain() }
    END {
      if (bad || buf ~ /[^ \t\r\n]/) exit 1
      if (root == "report" && rootdone && depth == 0 && n == 1 && missed + covered > 0)
        printf "%d %d\n", missed, covered
    }'
}

if [ "$own" = 1 ]; then
  try_shape normalized '.percent' || true
else
case "$tool" in
  jacoco)
    counts="$(jacoco_percent 2>/dev/null || true)"
    if [ -n "$counts" ]; then
      detected=jacoco
      percent="$(awk -v c="$counts" 'BEGIN { split(c, a, " "); printf "%.10g", a[2] * 100 / (a[1] + a[2]) }')"
    fi ;;
  pytest-cov) try_shape pytest-cov 'select(.totals.percent_covered | type == "number") | .totals.percent_covered' || true ;;
  istanbul)   try_shape istanbul   'select(.total.lines.pct     | type == "number") | .total.lines.pct'             || true ;;
  llvm-cov)   try_shape llvm-cov   "$LLVM_COV_FILTER" || true ;;
  auto)
    if [ "$is_xml" = 1 ]; then
      counts="$(jacoco_percent 2>/dev/null || true)"
      if [ -n "$counts" ]; then
        detected=jacoco
        percent="$(awk -v c="$counts" 'BEGIN { split(c, a, " "); printf "%.10g", a[2] * 100 / (a[1] + a[2]) }')"
      fi
    else
    try_shape normalized 'select(.metric == "lines" and (.percent | type == "number")) | .percent' \
      || try_shape pytest-cov 'select(.totals.percent_covered | type == "number") | .totals.percent_covered' \
      || try_shape istanbul   'select(.total.lines.pct | type == "number") | .total.lines.pct' \
      || try_shape llvm-cov   "$LLVM_COV_FILTER" \
      || true
    fi
    ;;
esac
fi

if [ -z "$percent" ]; then
  echo "coverage-adapt: $input has no line-coverage percentage in the ${tool} shape." >&2
  echo "  Expected .totals.percent_covered (pytest-cov), .total.lines.pct (istanbul) or" >&2
  echo "  .data[0].totals.lines.percent (llvm-cov), as a number, or, for JaCoCo XML, exactly one" >&2
  echo "  top-level <counter type=\"LINE\" missed=.. covered=../> directly under <report>. istanbul" >&2
  echo "  writes \"Unknown\", llvm-cov a lines.count of 0 and JaCoCo a zero-line counter, when" >&2
  echo "  they measured no lines at all." >&2
  exit 1
fi

# 0-100 is the only range a percentage can be in. Anything else means the shape matched
# something that is not a percentage (a count, a ratio) and the gate would be nonsense.
awk -v p="$percent" 'BEGIN { exit !(p + 0 >= 0 && p + 0 <= 100) }' || {
  echo "coverage-adapt: $input yielded percent=$percent, which is not in 0-100." >&2; exit 1; }

outdir="$(dirname "$output")"
[ -d "$outdir" ] || mkdir -p "$outdir"

# The temp file is created beside the output, not in TMPDIR: mv is only atomic within one
# filesystem, and on CI runners TMPDIR is regularly on another. A reader — the gate, the
# artifact upload — must never see a half-written summary.
tmp="$(mktemp "$outdir/.coverage-summary.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
# Written through jq so the output is valid JSON with a real number, whatever the input's
# formatting. `-n` plus --argjson keeps the value numeric rather than a quoted string.
jq -n --argjson percent "$percent" '{metric: "lines", percent: $percent}' > "$tmp"
# mktemp creates the file 0600; the summary is uploaded as an artifact and read by the
# gate, so give it the ordinary readable mode a generated file would have.
chmod 644 "$tmp"
mv "$tmp" "$output"
trap - EXIT

echo "coverage-adapt: $input ($detected) -> $output  lines ${percent}%"
