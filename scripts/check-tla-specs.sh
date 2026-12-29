#!/usr/bin/env bash
# Parse (SANY) and model-check (TLC) every TLA+ spec/config pair under specs/.
#
# Usage:
#   scripts/check-tla-specs.sh                 # every module and every .cfg under specs/
#   scripts/check-tla-specs.sh PATH...         # only these .cfg/.tla files or folders (searched
#                                              # recursively: a module folder, an area, specs/)
#   scripts/check-tla-specs.sh --deep          # also run the configs tagged `TIER: deep`
#   scripts/check-tla-specs.sh --deep-only     # run only the deep configs
#   scripts/check-tla-specs.sh --list          # print the configs that would run
#
# Each TLC run is a `<Name>.cfg` file. Its first lines declare the run:
#   \* SPEC: DownloadsSessionCore            (module to check; default: the .cfg basename)
#   \* EXPECT: pass                          (default)
#   \* EXPECT: violation FinishedBodyNotLost (TLC must report exactly this invariant or action
#                                             property violated)
#   \* EXPECT: violation DEADLOCK
#   \* EXPECT: violation TEMPORAL            (the config's one PROPERTY fails as a liveness check)
#   \* EXPECT: violation TEMPORAL Settles    (required when the config lists several properties)
#   \* TIER: deep                            (default: default)
# An "EXPECT: violation" config is a faithfulness or known-finding check: the run fails when TLC
# passes, or when it reports a different property. Counterexamples are always printed.
# TLC reports a failed liveness property only as "Temporal properties were violated", without the
# name. So a config with several properties must name the one that fails, and the script then
# runs TLC twice from copies of the config: once with only that property (it must be violated)
# and once with the others (they must hold). An unnamed TEMPORAL expectation over several
# properties is a failure, not a guess.
# A result counts only when TLC's exit status, its banner and a clean finish agree (see
# classify_tlc): a crash, an out-of-memory error, a killed JVM, an evaluation error or a
# truncated log fails the config whatever was printed first, for every kind of EXPECT.
# A deep config is skipped unless --deep, --deep-only or TLC_TIER asks for it, or the .cfg file
# itself is named on the command line. Every module is parsed whatever the tier.
#
# Layout: specs/<area>/<module>/ holds a module, its helper modules and its configs;
# specs/<area>/base/ holds the modules they share. SANY and TLC run inside the config's (or
# module's) own folder with -DTLA-Library pointing at that area's base/, so `EXTENDS` and a
# `SPEC:` header resolve from the folder first and from base/ second.
#
# Each config's TLC log is kept at build/tla/<area>/<module>/<cfg>/tlc.log, and each module's
# parse log beside them as <Module>.sany.log (build/ is gitignored). A split TEMPORAL check adds
# tlc.others.log and the two config copies there. TLC's state files are written to <cfg>/states/
# during the run and deleted when it ends.
#
# Environment:
#   JAVA            java binary (default: Homebrew's keg-only openjdk; /usr/bin/java is a stub)
#   TLA_CACHE_DIR   where the pinned tla2tools.jar is cached and the logs are written
#                   (default: build/tla, gitignored)
#   TLC_TIER        default (skip deep configs), deep (run them too) or deep-only
#   TLC_WORKERS     TLC -workers value (default: auto)
#   TLC_HEAP        JVM max heap (default: 4g)
#   TLC_PASSED_DIR  absolute path of a folder for passed TLC checks (default: unset, off). A check
#                   that already passed there with exactly the same inputs is reported as `reuse`
#                   and not run again. See specs/README.md, "Reusing passed checks".
#
# Exit status: 0 all checks passed; 1 a check failed; 2 the checks could not run (no Java, no
# tla2tools.jar, a bad argument or header).
set -euo pipefail

TLA_VERSION="v1.7.4"
TLA_JAR_SHA256="936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88"
TLA_JAR_URL="https://github.com/tlaplus/tlaplus/releases/download/${TLA_VERSION}/tla2tools.jar"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TLA_CONFIGS_PY="${TLA_CONFIGS_PY:-$SCRIPT_DIR/tla_configs.py}"
SPECS_DIR="$ROOT/specs"
CACHE_DIR="${TLA_CACHE_DIR:-$ROOT/build/tla}"
GENERATED_CFGS_DIR="$CACHE_DIR/generated-cfgs"
JAR="$CACHE_DIR/tla2tools-${TLA_VERSION}.jar"
WORKERS="${TLC_WORKERS:-auto}"
HEAP="${TLC_HEAP:-4g}"
PASSED_DIR="${TLC_PASSED_DIR:-}"

die() { printf 'check-tla-specs: %s\n' "$*" >&2; exit 2; }

# TLC needs a JDK. A missing one is an error (exit 2), never a skipped check.
NO_JAVA_HELP="TLC needs a JDK and none was found, so no spec was checked. Install Homebrew openjdk (brew install openjdk) or set JAVA=/path/to/bin/java."

find_java() {
  local candidate="" prefix
  if [[ -n "${JAVA:-}" ]]; then
    [[ -x "$JAVA" ]] || die "JAVA=$JAVA is not executable. $NO_JAVA_HELP"
    candidate="$JAVA"
  elif prefix="$(brew --prefix openjdk 2>/dev/null)" && [[ -x "$prefix/bin/java" ]]; then
    candidate="$prefix/bin/java"
  elif [[ "$(uname -s)" != Darwin ]] && command -v java >/dev/null 2>&1; then
    # Off macOS there is no /usr/bin/java stub to avoid, so a java on PATH is a real JDK.
    candidate="$(command -v java)"
  else
    die "$NO_JAVA_HELP"
  fi
  "$candidate" -version >/dev/null 2>&1 \
    || die "$candidate does not run (\`$candidate -version\` failed). $NO_JAVA_HELP"
  printf '%s\n' "$candidate"
}

# Alpine provides sha256sum through BusyBox. Older macOS has only shasum.
# Read stdin so the digest is independent of filename escaping in either tool.
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum
  else
    shasum -a 256
  fi | awk '{print $1}'
}

ensure_jar() {
  if [[ -f "$JAR" && "$(sha256_of <"$JAR")" == "$TLA_JAR_SHA256" ]]; then
    return
  fi
  mkdir -p "$CACHE_DIR"
  local tmp="$JAR.download.$$"
  printf 'check-tla-specs: downloading tla2tools.jar %s\n' "$TLA_VERSION" >&2
  curl --fail --silent --show-error --location --output "$tmp" "$TLA_JAR_URL" \
    || { rm -f "$tmp"; die "download failed: $TLA_JAR_URL"; }
  local actual
  actual="$(sha256_of <"$tmp")"
  if [[ "$actual" != "$TLA_JAR_SHA256" ]]; then
    rm -f "$tmp"
    die "SHA-256 mismatch for tla2tools.jar $TLA_VERSION: expected $TLA_JAR_SHA256, got $actual"
  fi
  mv "$tmp" "$JAR"
}

# Value of a `\* KEY: value` header line in a .cfg file (empty when absent).
cfg_header() {
  awk -v key="$2" '
    /^[[:space:]]*\\\*/ {
      sub(/^[[:space:]]*\\\*[[:space:]]*/, "")
      if (index($0, key ":") != 1) next
      sub(/^[^:]*:[[:space:]]*/, "")
      sub(/[[:space:]]+$/, "")
      if (key == "EXPECT" && (seen || !$0)) {
        print FILENAME ": duplicate or empty EXPECT header" > "/dev/stderr"
        exit 2
      }
      if (!seen++) print
    }
  ' "$1"
}

# The code that runs and judges a check. Bash and each python3 call may read it at different
# times, so a run whose code changed since it started reuses and saves nothing.
runner_digest() { cat "${BASH_SOURCE[0]}" "$TLA_CONFIGS_PY" | sha256_of; }

# `lookup` or `save` ($1) a passed TLC check for the config in the main loop. More arguments go to
# tla_configs.py, which lists what the fingerprint covers. Fails when the check must run or its
# result must not be saved.
passed_check() {
  local command="$1" java_version folder folders=() search=(--search "$dir")
  shift
  if [[ "$(runner_digest)" != "$RUNNER_DIGEST" ]]; then
    printf 'check-tla-specs: not reusing or saving %s: the check scripts changed during this run\n' \
      "$display" >&2
    return 1
  fi
  # A version manager's java can depend on the folder, so ask where TLC runs.
  java_version="$(cd "$dir" && "$JAVA_BIN" -version 2>&1)" || return 1
  if [[ -n "$lib" ]]; then
    IFS=":" read -r -a folders <<<"$lib"
    for folder in "${folders[@]}"; do search+=(--search "$folder"); done
  fi
  python3 "$TLA_CONFIGS_PY" "$command" --folder "$PASSED_DIR" --name "$display" \
    --config "$cfg" --spec "$spec" --expect "$expect" --jar "$JAR" "${search[@]}" --file "$JAVA_BIN" \
    --value "$RUNNER_DIGEST" --value "$java_version" --value "$WORKERS" --value "$HEAP" \
    "$@"
}

GENERATED_DIR="$CACHE_DIR/generated"
NEEDS_TABLES=0

# Build only tables imported by the selected checks. The Swift suite also verifies each digest
# independently of TLC, including when a matching table is cached here.
ensure_table() {
  local relative="$1" test="$2" env_name="$3" name expected actual
  local sha="$SPECS_DIR/downloads/$relative.sha256"
  name="${relative##*/}"
  local generated="$GENERATED_DIR/$name.tla"
  grep -Fxq "$name" <<<"$IMPORTED_MODULES" || return 0
  [[ -f "$sha" ]] || die "missing digest for $name.tla: $sha"
  NEEDS_TABLES=1
  expected="$(tr -d '[:space:]' <"$sha")"
  if [[ -f "$generated" && "$(sha256_of <"$generated")" == "$expected" ]]; then
    return 0
  fi
  mkdir -p "$GENERATED_DIR"
  printf 'check-tla-specs: generating %s from PMSKit\n' "${generated#"$ROOT"/}" >&2
  env "$env_name=$generated" python3 "$ROOT/scripts/limit-test-run.py" -- swift test --package-path "$ROOT/PMSKit" --no-parallel \
    --filter "$test" >/dev/null || die "failed to generate $name.tla from PMSKit"
  [[ -f "$generated" ]] || die "$test did not generate $name.tla"
  actual="$(sha256_of <"$generated")"
  if [[ "$actual" != "$expected" ]]; then
    rm -f "$generated"
    die "generated $name.tla SHA-256 mismatch: expected $expected, got $actual"
  fi
}

# The shared-module folder for files in directory $1: the `base` folder beside it
# (specs/<area>/base for specs/<area>/<module>). Empty when there is none, or $1 is that folder.
library_dir() {
  local base
  base="$(dirname "$1")/base"
  if [[ -d "$base" && "$base" != "$1" ]]; then printf '%s\n' "$base"; fi
}

# Colon-separated -DTLA-Library path for SANY/TLC, including build/tla/generated only when
# this run needs a Swift conformance table.
tla_library_path() {
  local base parts=()
  base="$(library_dir "$1")"
  if [[ -n "$base" ]]; then parts+=("$base"); fi
  if [[ "$NEEDS_TABLES" -eq 1 ]]; then parts+=("$GENERATED_DIR"); fi
  if [[ ${#parts[@]} -gt 0 ]]; then
    local IFS=":"
    printf '%s\n' "${parts[*]}"
  fi
}

# Where a spec or config's logs go: build/tla/<path under specs/, without the extension>.
# Files outside specs/ use the run's temporary directory.
output_path() {
  local file="${1%.*}"
  case "$file" in
    *"/.."*|*"/../"*|".."*) die "refusing unsafe output path: $1" ;;
    "$SPECS_DIR"/*) printf '%s\n' "$CACHE_DIR/${file#"$SPECS_DIR"/}" ;;
    *) printf '%s\n' "$WORK/$(printf '%s' "$file" | sha256_of | cut -c 1-12)-$(basename "$file")" ;;
  esac
}

# The names a config lists under PROPERTY / PROPERTIES, space-separated.
cfg_properties() {
  awk '
    BEGIN {
      split("CONSTANT CONSTANTS INIT NEXT SPECIFICATION INVARIANT INVARIANTS PROPERTY PROPERTIES " \
            "SYMMETRY CONSTRAINT CONSTRAINTS ACTION_CONSTRAINT ACTION_CONSTRAINTS VIEW " \
            "CHECK_DEADLOCK POSTCONDITION ALIAS", words, " ")
      for (w in words) keyword[words[w]] = 1
    }
    {
      # Strip comments before splitting fields, including inline PROPERTY lists.
      line = $0
      sub(/\\\*.*/, "", line)
      n = split(line, fields, " ")
      first = 1
      if (fields[1] in keyword) { inside = (fields[1] == "PROPERTY" || fields[1] == "PROPERTIES"); first = 2 }
      if (inside) for (i = first; i <= n; i++) names = names (names == "" ? "" : " ") fields[i]
    }
    END { print names }
  ' "$1"
}

LIST_ONLY=0
TIER_MODE="${TLC_TIER:-default}"
TARGETS=()
for arg in "$@"; do
  case "$arg" in
    --list) LIST_ONLY=1 ;;
    --deep) TIER_MODE=deep ;;
    --deep-only) TIER_MODE=deep-only ;;
    -h|--help)
      awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "${BASH_SOURCE[0]}"
      exit 0 ;;
    -*) die "unknown option: $arg" ;;
    *) TARGETS+=("$arg") ;;
  esac
done
case "$TIER_MODE" in
  default|deep|deep-only) ;;
  *) die "unknown tier: $TIER_MODE (use default, deep or deep-only)" ;;
esac
if [[ ${#TARGETS[@]} -eq 0 ]]; then
  [[ -d "$SPECS_DIR" ]] || die "no specs/ directory at $SPECS_DIR"
  TARGETS=("$SPECS_DIR")
fi

[[ -f "$TLA_CONFIGS_PY" ]] || die "missing helper: $TLA_CONFIGS_PY"
if [[ -n "$PASSED_DIR" && "$LIST_ONLY" -eq 0 ]]; then
  [[ "$PASSED_DIR" == /* ]] || die "TLC_PASSED_DIR must be an absolute path: $PASSED_DIR"
  mkdir -p "$PASSED_DIR" || die "TLC_PASSED_DIR cannot be created: $PASSED_DIR"
  RUNNER_DIGEST="$(runner_digest)"
fi
RESOLVE_ARGS=(--specs-root "$SPECS_DIR" --tier "$TIER_MODE")
if [[ "$LIST_ONLY" -eq 0 ]]; then
  RESOLVE_ARGS+=(--out-dir "$GENERATED_CFGS_DIR")
fi
RESOLVED="$(python3 "$TLA_CONFIGS_PY" resolve "${RESOLVE_ARGS[@]}" "${TARGETS[@]}")" || exit $?

MODULE_LIST=""
IMPORTED_MODULES=""
CONFIG_RECORDS=""
SKIPPED_RECORDS=""
while IFS=$'\t' read -r kind f1 f2 f3 f4; do
  case "$kind" in
    IMPORT) IMPORTED_MODULES+="$f1"$'\n' ;;
    MOD) MODULE_LIST+="$f1"$'\n' ;;
    CFG) CONFIG_RECORDS+="${f1}"$'\t'"${f2}"$'\t'"${f3}"$'\t'"${f4}"$'\n' ;;
    SKIP) SKIPPED_RECORDS+="${f1}"$'\t'"${f2}"$'\n' ;;
  esac
done <<<"$RESOLVED"

[[ -n "$MODULE_LIST" ]] || die "no .tla modules found"

if [[ "$LIST_ONLY" -eq 1 ]]; then
  while IFS=$'\t' read -r _actual logical _dir _mod; do
    [[ -n "$logical" ]] && printf '%s\n' "$logical"
  done <<<"$CONFIG_RECORDS"
  exit 0
fi

JAVA_BIN="$(find_java)"
ensure_jar
ensure_table base/DownloadsReducerTable DownloadsFormalModelReducerTests.checkedInTableMatchesTheReducer \
  LABSTREAM_WRITE_REDUCER_TABLE_PATH
ensure_table status/DownloadsPresentationTable DownloadsFormalModelStatusTests.presentationMatchesModel \
  LABSTREAM_WRITE_PRESENTATION_TABLE_PATH

FAILURES=0
FAILED_MODULES=""
SUMMARY=()
RAN=0
REUSED=0
WORK="$(mktemp -d "${TMPDIR:-/tmp}/check-tla-specs.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# The tools extract standard modules such as TLC.tla into java.io.tmpdir
# and delete them on exit. Isolate concurrent runs in separate worktrees.
JAVA_CMD=("$JAVA_BIN" "-Djava.io.tmpdir=$(cd "$WORK" && pwd -P)")

# --- SANY: every module must parse and pass semantic analysis. ---
while IFS= read -r module; do
  [[ -n "$module" ]] || continue
  [[ -f "$module" ]] || die "module not found: $module"
  log="$(output_path "$module").sany.log"
  mkdir -p "$(dirname "$log")"
  lib="$(tla_library_path "$(dirname "$module")")"
  if (cd "$(dirname "$module")" \
        && "${JAVA_CMD[@]}" ${lib:+"-DTLA-Library=$lib"} -cp "$JAR" tla2sany.SANY \
            "$(basename "$module")") >"$log" 2>&1 \
      && ! grep -Eq '(\*\*\* Errors|Parsing or semantic analysis failed|Fatal errors|Could not find module)' "$log"; then
    SUMMARY+=("ok    parse  ${module#"$ROOT"/}")
  else
    cat "$log"
    SUMMARY+=("FAIL  parse  ${module#"$ROOT"/}")
    FAILED_MODULES+="$module"$'\n'
    FAILURES=$((FAILURES + 1))
  fi
done <<<"$MODULE_LIST"

# --- TLC: every config must end the way its EXPECT header says. ---

# Run TLC on config $1 (a name in $dir, or an absolute path) with its log at $2.
# Sets TLC_STATUS to the process exit status.
run_tlc() {
  local meta="$out/states"
  mkdir -p "$meta"
  set +e
  # TLC finds $spec.tla in this folder, or through TLA-Library when it is a shared module.
  (cd "$dir" && "${JAVA_CMD[@]}" "-Xmx$HEAP" -XX:+UseParallelGC ${lib:+"-DTLA-Library=$lib"} \
      -cp "$JAR" tlc2.TLC -workers "$WORKERS" -metadir "$meta" -config "$1" \
      "$spec.tla") >"$2" 2>&1
  TLC_STATUS=$?
  set -e
  rm -rf "$meta"
}

# What a finished TLC run established, from its exit status ($2) AND its log ($1). Sets the typed
# RESULT_KIND and, for a violation, the property in RESULT:
#   pass       (RESULT=pass)       exit 0, the "No error has been found" line, no error line
#   violation  (RESULT=<Name>)     exactly that invariant or action property violated, or
#              (RESULT=TEMPORAL | DEADLOCK) a liveness violation, a deadlock
#   broken     (RESULT=BROKEN)     anything else: RESULT_WHY says what. Never a pass, never a
#                                  violation, and never what a config expects.
# Callers compare RESULT_KIND first and the property only for a violation, so no property name
# (not even one spelled "pass" or "BROKEN") can stand for another kind of outcome.
# TLC's exit statuses (tlc2.output.EC.ExitStatus): 0 success, 11 deadlock, 12 safety (invariant)
# violation, 13 liveness violation, which TLC 1.7 also uses for an action property; everything
# else (75-77 evaluation failures, 150-153 parse/config errors, 255 an internal error, 137 a
# killed JVM) means TLC did not complete the check. A violation counts only when the status,
# the banner and a clean finish agree: the banner alone can be followed by a crash.
classify_tlc() {
  local log="$1" status="$2" banners count stray
  RESULT_SUBTYPE=""
  RESULT=BROKEN
  RESULT_KIND=broken
  RESULT_WHY=""
  if grep -Eq 'java\.lang\.[A-Za-z]*(Error|Exception)|Exception in thread|TLC threw an unexpected exception' "$log"; then
    RESULT_WHY="TLC crashed (exit $status): $(grep -Eom1 'java\.lang\.[A-Za-z]*(Error|Exception)|Exception in thread|TLC threw an unexpected exception' "$log")"
    return
  fi
  if ! grep -q '^Finished in ' "$log"; then
    RESULT_WHY="TLC did not finish (exit $status)"
    return
  fi
  banners="$(sed -n \
      -e 's/^Error: Invariant \([A-Za-z0-9_]*\) is violated.*/invariant \1/p' \
      -e 's/^Error: Action property \([A-Za-z0-9_]*\) is violated.*/action \1/p' \
      -e 's/^Error: Temporal properties were violated.*/temporal TEMPORAL/p' \
      -e 's/^Error: Deadlock reached.*/deadlock DEADLOCK/p' "$log")"
  count="$(grep -c . <<<"$banners" || true)"
  # Besides the banner, a counterexample has only these two "Error:" lines.
  stray="$(grep '^Error:' "$log" | grep -Ev \
      '^Error: (Invariant [A-Za-z0-9_]* is violated|Action property [A-Za-z0-9_]* is violated|Temporal properties were violated|Deadlock reached|The behavior up to this point is:|The following behavior constitutes a counter-example:)' \
      | head -n 1 || true)"
  if [[ -n "$stray" ]]; then
    RESULT_WHY="TLC reported an error (exit $status): ${stray#Error: }"
    return
  fi
  if [[ "$status" -eq 0 ]]; then
    if [[ "$count" -eq 0 ]] && grep -q 'Model checking completed. No error has been found.' "$log"; then
      RESULT=pass
      RESULT_KIND=pass
    else
      RESULT_WHY="TLC exited 0 without a clean \"No error has been found\""
    fi
    return
  fi
  if [[ "$count" -ne 1 ]]; then
    RESULT_WHY="TLC exit $status with $count violation banners"
    return
  fi
  case "${banners%% *}:$status" in
    invariant:12|action:12|action:13|temporal:13|deadlock:11)
      RESULT_SUBTYPE="${banners%% *}"
      RESULT="${banners#* }"
      RESULT_KIND=violation ;;
    *) RESULT_WHY="TLC exit $status does not match its banner (${banners#* })" ;;
  esac
}

# Copy config $1 to $2 with its PROPERTY list replaced by the names in $3.
cfg_with_properties() {
  awk -v keep="$3" '
    BEGIN {
      split("CONSTANT CONSTANTS INIT NEXT SPECIFICATION INVARIANT INVARIANTS PROPERTY PROPERTIES " \
            "SYMMETRY CONSTRAINT CONSTRAINTS ACTION_CONSTRAINT ACTION_CONSTRAINTS VIEW " \
            "CHECK_DEADLOCK POSTCONDITION ALIAS", words, " ")
      for (w in words) keyword[words[w]] = 1
    }
    {
      line = $0
      sub(/\\\*.*/, "", line)
      n = split(line, field, " ")
      if (n > 0 && (field[1] in keyword)) inside = (field[1] == "PROPERTY" || field[1] == "PROPERTIES")
      if (inside && n > 0) next
      print
    }
    END { if (keep != "") print "PROPERTY " keep }
  ' "$1" >"$2"
}

print_report() {
  # TLC's report from the first error on (the counterexample trace), or the whole log.
  if grep -q '^Error:' "$1"; then sed -n '/^Error:/,$p' "$1"; else cat "$1"; fi
}

while IFS=$'\t' read -r cfg logical_cfg dir cfg_module; do
  [[ -n "$cfg" ]] || continue
  display="${logical_cfg#"$ROOT"/}"
  name="$(basename "$logical_cfg" .cfg)"
  spec="$(cfg_header "$cfg" SPEC)"
  spec="${spec:-$name}"
  expect="$(cfg_header "$cfg" EXPECT)"
  expect="${expect:-pass}"
  properties="$(cfg_properties "$cfg")"
  # wanted_kind: pass or violation. wanted: the violated property (TEMPORAL for liveness),
  # empty for a pass. named: the temporal property EXPECT names.
  named=""
  wanted=""
  case "$expect" in
    pass) wanted_kind=pass ;;
    "violation TEMPORAL") wanted_kind=violation; wanted=TEMPORAL ;;
    "violation TEMPORAL "*)
      wanted_kind=violation
      wanted=TEMPORAL
      named="${expect#violation TEMPORAL }"
      [[ "$named" =~ ^[A-Za-z0-9_]+$ && " $properties " == *" $named "* ]] \
        || die "$display: EXPECT names $named, which is not in the config's PROPERTY list ($properties)"
      ;;
    "violation "*)
      wanted_kind=violation
      wanted="${expect#violation }"
      [[ "$wanted" =~ ^[A-Za-z0-9_]+$ ]] || die "$display: unrecognized EXPECT header: $expect"
      ;;
    *) die "$display: unrecognized EXPECT header: $expect" ;;
  esac
  # The outcome words are not property names: `violation BROKEN` would otherwise accept a crash.
  if [[ -n "$wanted" ]]; then
    for reserved in $wanted $named; do
      case "$reserved" in
        pass|PASS|broken|BROKEN|violation)
          die "$display: EXPECT names the reserved word $reserved as a property: $expect" ;;
      esac
    done
  fi
  if grep -Fxq -- "$cfg_module" <<<"$FAILED_MODULES"; then
    SUMMARY+=("FAIL  tlc    $display  [expect: $expect; not run: $spec.tla does not parse]")
    FAILURES=$((FAILURES + 1))
    continue
  fi
  if [[ "$wanted" == TEMPORAL && -z "$named" && "$properties" == *" "* ]]; then
    # TLC reports a liveness failure without the property's name, so with several properties
    # an unnamed expectation cannot be checked.
    SUMMARY+=("FAIL  tlc    $display  [expect: $expect; not run: the config checks several properties (${properties// /, }); name the violated one: EXPECT: violation TEMPORAL <Property>]")
    FAILURES=$((FAILURES + 1))
    continue
  fi
  out="$(output_path "$logical_cfg")"
  log="$out/tlc.log"
  lib="$(tla_library_path "$dir")"
  before=""
  if [[ -n "$PASSED_DIR" ]] && found="$(passed_check lookup)"; then
    # The first line is the fingerprint. A second line is the saved pass.
    { read -r before; IFS=$'\t' read -r passed_at got states || true; } <<<"$found"
    if [[ -n "$passed_at" ]]; then
      REUSED=$((REUSED + 1))
      SUMMARY+=("reuse tlc    $display  [expect: $expect; got: $got; $states; passed $passed_at, not run again]")
      continue
    fi
  fi
  RAN=$((RAN + 1))
  rm -rf "$out"
  mkdir -p "$out"
  started=$SECONDS
  others=""
  rest_log=""
  if [[ -n "$named" && "$properties" != "$named" ]]; then
    # Several properties: check the named one alone, then the others without it, so the
    # expected violation is this property's and no other property is violated with it.
    others="$(printf '%s\n' $properties | grep -Fxv -- "$named" | tr '\n' ' ')"
    others="${others% }"
    cfg_with_properties "$cfg" "$out/only-$named.cfg" "$named"
    cfg_with_properties "$cfg" "$out/without-$named.cfg" "$others"
    run_tlc "$out/only-$named.cfg" "$log"
  elif [[ "$cfg" == "$dir/$name.cfg" ]]; then
    run_tlc "$name.cfg" "$log"
  else
    run_tlc "$cfg" "$log"
  fi
  classify_tlc "$log" "$TLC_STATUS"
  states="$(sed -n 's/^\([0-9][0-9]*\) states generated, \([0-9][0-9]*\) distinct states found.*/\2 distinct/p' "$log" | tail -n 1)"
  case "$RESULT_KIND:$RESULT" in
    pass:*) got="no violation" ;;
    broken:*) got="$RESULT_WHY" ;;
    violation:TEMPORAL)
      # TLC does not say which temporal property failed; the PROPERTY list of the run does.
      if [[ -n "$named" ]]; then got="TEMPORAL ($named)"
      elif [[ -n "$properties" ]]; then got="TEMPORAL ($properties)"
      else got="TEMPORAL"; fi ;;
    *) got="$RESULT" ;;
  esac
  outcome="FAIL"
  # A broken run never matches; a violation matches only the expected property.
  if [[ "$RESULT_KIND" == "$wanted_kind" ]] \
      && { [[ "$wanted_kind" == pass ]] || [[ "$RESULT" == "$wanted" ]]; }; then
    case "$wanted:$RESULT_SUBTYPE" in
      DEADLOCK:deadlock|TEMPORAL:temporal) outcome="ok" ;;
      DEADLOCK:*|TEMPORAL:*) got="$RESULT_SUBTYPE $RESULT" ;;
      *) outcome="ok" ;;
    esac
  fi
  if [[ "$outcome" == ok && -n "$others" ]]; then
    rest_log="$out/tlc.others.log"
    run_tlc "$out/without-$named.cfg" "$rest_log"
    classify_tlc "$rest_log" "$TLC_STATUS"
    case "$RESULT_KIND" in
      pass) got+="; the others hold (${others// /, })" ;;
      broken) outcome="FAIL"; got+="; checking the others (${others// /, }): $RESULT_WHY" ;;
      *) outcome="FAIL"; got+="; also violated among the others (${others// /, }): $RESULT" ;;
    esac
  fi
  elapsed=$((SECONDS - started))
  # A split check has several properties, so lookup never offers one for reuse.
  if [[ "$outcome" == ok && -n "$before" && -z "$others" ]]; then
    # A result that can't be saved is still a result, so go on.
    passed_check save --before "$before" --log "$log" \
      --got "$got" --states "${states:-? states}" || true
  fi
  if [[ "$outcome" == "ok" && "$expect" == "pass" ]]; then
    :
  else
    printf '\n===== %s (%s; expected: %s) =====\n' "$display" "$spec" "$expect"
    print_report "$log"
    if [[ -n "$rest_log" && "$outcome" != ok ]]; then
      printf '\n----- the other properties (%s) -----\n' "$others"
      print_report "$rest_log"
    fi
  fi
  if [[ "$outcome" != "ok" ]]; then FAILURES=$((FAILURES + 1)); fi
  SUMMARY+=("$(printf '%-5s tlc    %s  [expect: %s; got: %s; %s; %ss]' "$outcome" \
      "$display" "$expect" "$got" "${states:-? states}" "$elapsed")")
done <<<"$CONFIG_RECORDS"

while IFS=$'\t' read -r logical_cfg skipped_tier; do
  [[ -n "$logical_cfg" ]] || continue
  SUMMARY+=("skip  tlc    ${logical_cfg#"$ROOT"/}  [tier: $skipped_tier; not in this run]")
done <<<"$SKIPPED_RECORDS"

printf '\n===== check-tla-specs summary (tla2tools %s; tier: %s) =====\n' "$TLA_VERSION" "$TIER_MODE"
printf '%s\n' "${SUMMARY[@]}"
if [[ -n "$PASSED_DIR" ]]; then
  printf 'TLC checks: %d run now, %d reused from earlier runs\n' "$RAN" "$REUSED"
fi
if [[ $FAILURES -gt 0 ]]; then
  printf '%d check(s) failed\n' "$FAILURES"
  exit 1
fi
printf 'all checks passed\n'
