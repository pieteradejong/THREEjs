#!/usr/bin/env bash
# Every check in one place. Exit 0 = all green = safe to commit.
# CI runs `./test.sh --ci`; `./run.sh test` runs this script.
#
#   ./test.sh                everything; the browser step runs when Playwright is installed
#   ./test.sh --no-browser   skip the browser render step (about 20 s)
#   ./test.sh --ci           skip the local security gate (CI runs it in its own job) and the browser step
#   ./test.sh -v|--verbose   stream each step's full output as it runs (the default under CI)
#   ./test.sh -q|--quiet     a passing step shows only its last line of output
#   ./test.sh --list         print each step and what it proves; run nothing
#   ./test.sh <step>         run one step by name
#
# A run prints a preamble (project, branch @ commit, mode, tool versions, log dir, the plan), then
# for each step "[n/N] ▶ name  what it proves", the command, a heartbeat every HEARTBEAT seconds
# (default 10, 0 turns it off) and a result line with the time and the step's last lines of
# output. A failure shows its last 40 lines, the full log and the command that reruns it. Every
# step runs even after an earlier failure; a table of all of them and the counts end the run.
# Nothing here touches the Pi or the network: run.sh's ssh is a stub, the "Pi" is a fake /proc tree.
# Colour on a terminal or under CI; NO_COLOR=1 turns it off, FORCE_COLOR=1 on.
# Emoji are on; NO_EMOJI=1 turns them off. They sit beside ✓ ✗ ▷ ▶, never instead of them.
#
# bash 3.2 compatible.
set -uo pipefail
cd "$(dirname "$0")" || exit 1

PROJECT="THREEjs"              # the name in the preamble
TOOLS="bash git node python3 shellcheck"   # the tools whose versions the preamble prints

CI_MODE=0; BROWSER=1; LIST=0; ONLY=""; VERBOSE="${VERBOSE:-}"; TAIL=3; ARGS="$*"
for arg in "$@"; do
    case "$arg" in
        --ci) CI_MODE=1 ;;
        --no-browser) BROWSER=0 ;;
        --list) LIST=1 ;;
        -v|--verbose) VERBOSE=1 ;;
        -q|--quiet) VERBOSE=0; TAIL=1 ;;
        -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
        -*) echo "Unknown option: $arg (see ./test.sh --help)"; exit 2 ;;
        *) ONLY="$arg" ;;
    esac
done
# A CI log is read after the run, by someone who was not watching: stream everything there.
if [ -z "$VERBOSE" ]; then
    if [ "${CI:-}" = true ] || [ "${GITHUB_ACTIONS:-}" = true ]; then VERBOSE=1; else VERBOSE=0; fi
fi

# Colour, decided once: off for NO_COLOR, on for FORCE_COLOR or GitHub Actions, else a terminal.
if [ -n "${NO_COLOR:-}" ]; then COLOR=0
elif [ "${FORCE_COLOR:-0}" != 0 ] || [ "${GITHUB_ACTIONS:-}" = true ]; then COLOR=1
elif [ -t 1 ] && [ "${TERM:-dumb}" != dumb ]; then COLOR=1
else COLOR=0; fi
if [ "$COLOR" -eq 1 ]; then
    BOLD=$'\033[1m'; DIM=$'\033[2m'; RED=$'\033[31m'; GREEN=$'\033[32m'
    YELLOW=$'\033[33m'; BLUE=$'\033[34m'; CYAN=$'\033[36m'; RESET=$'\033[0m'
else
    BOLD=''; DIM=''; RED=''; GREEN=''; YELLOW=''; BLUE=''; CYAN=''; RESET=''
fi
# Emoji, decided once: state only (claude/CLAUDE.md § Progress), next to the symbol, never alone.
if [ -n "${NO_EMOJI:-}" ]; then
    E_SUITE=''; E_RUN=''; E_WAIT=''; E_PASS=''; E_FAIL=''; E_SKIP=''; E_GREEN=''; E_RED=''; E_YELLOW=''
else
    E_SUITE='🧪 '; E_RUN='🔵 '; E_WAIT='⏳ '; E_PASS='✅ '; E_FAIL='❌ '; E_SKIP='⚠️  '
    E_GREEN='🟢 '; E_RED='🔴 '; E_YELLOW='🟡 '
fi
HEARTBEAT="${HEARTBEAT:-10}"
case "$HEARTBEAT" in ''|*[!0-9]*) HEARTBEAT=10 ;; esac

# Parallel indexed arrays (bash 3.2 has no associative arrays).
NAMES=(); RESULTS=(); SECONDS_TAKEN=()
record() { NAMES+=("$1"); RESULTS+=("$2"); SECONDS_TAKEN+=("$3"); }

# What each step proves, in one line: shown as the step starts and by --list.
step_what() {
    case "$1" in
        tools)    echo "node >= 22 and python3 >= 3.10 are there (node --test, ES modules, sys.stdlib_module_names)" ;;
        shell)    echo "every script parses under bash and macOS bash 3.2; shellcheck -S warning is clean" ;;
        secrets)  echo "no env file is tracked or about to be" ;;
        pins)     echo "third-party actions are SHA-pinned; pi-crystal has no dependencies to pin" ;;
        vendor)   echo "vendored three.js matches SHA256SUMS, nothing unlisted, and is the version the README names" ;;
        js)       echo "every own .js/.mjs file parses (node --check)" ;;
        js-unit)  echo "mapping.js and source.js unit tests pass (node --test)" ;;
        imports)  echo "every import resolves to a repo file via path or the import map; nothing off-site" ;;
        page)     echo "pi-crystal page: lang, title, zoomable viewport, every id main.js uses, README links it" ;;
        privacy)  echo "public repo: no IP (except loopback/any) or MAC address in pi-crystal, run.sh, README" ;;
        py)       echo "telemetry.py: parsers, fake-root sampler, live server end to end, stdlib only (warnings = errors)" ;;
        run-sh)   echo "run.sh pi-deploy/pi-serve/serve call stub ssh/python3 right and refuse hostile PI_HOST/PI_USER" ;;
        render)   echo "WebKit: mock, hot, live (fake Pi via telemetry.py), unreachable and phone states render, no console error" ;;
        gate)     echo "the security gate finds no secret, personal value or forbidden file in the tree" ;;
        *)        echo "(no description: add one to step_what)" ;;
    esac
}

# suite() runs twice: PHASE=plan counts the steps for [n/N] and the preamble, then PHASE=run runs
# them (or PHASE=list prints them). wanted <name> <skip reason or "">: true when the step runs now.
PHASE=plan; TOTAL=0; STEP_N=0; PLANNED=""; PLAN_SKIPS=0
wanted() {
    [ -z "$ONLY" ] || [ "$ONLY" = "$1" ] || return 1
    case "$PHASE" in
        plan) TOTAL=$((TOTAL + 1)); PLANNED="$PLANNED $1"
              [ -z "$2" ] || PLAN_SKIPS=$((PLAN_SKIPS + 1)); return 1 ;;
        list) printf '%s%-10s%s %s%s\n' "$BOLD" "$1" "$RESET" "$(step_what "$1")" \
                  "${2:+  ${YELLOW}(skipped: $2)${RESET}}"; return 1 ;;
    esac
    STEP_N=$((STEP_N + 1))
}

info() { printf '   %s%-7s%s %s\n' "$DIM" "$1" "$RESET" "$2"; }

tool_version() {
    [ "$1" = bash ] && { echo "$BASH_VERSION"; return; }
    command -v "$1" > /dev/null 2>&1 || { echo "not installed"; return; }
    "$1" --version 2>&1 | grep -oE '[0-9]+(\.[0-9]+)+' | head -n 1
}

# What is about to be tested, and where: enough to tell two runs' logs apart.
preamble() {
    local here t tools="" branch sha dirty
    here="$(pwd -P)"
    # shellcheck disable=SC2088 # a literal ~ for display, not a path to expand
    case "$here" in "$HOME"/*) here="~/${here#"$HOME"/}" ;; esac
    printf '%s%s%s%s  test suite\n' "$BOLD" "$E_SUITE" "$PROJECT" "$RESET"
    if git rev-parse --is-inside-work-tree > /dev/null 2>&1; then
        branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)"
        sha="$(git rev-parse --short HEAD 2>/dev/null || echo 'no commits')"
        dirty="$(git status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
        info repo "$here  ($branch @ $sha, $dirty uncommitted)"
    else
        info repo "$here  (not a git repo)"
    fi
    if [ "$VERBOSE" -eq 1 ]; then info mode "${ARGS:-default} · verbose: streaming every step"
    else info mode "${ARGS:-default} · pass -v to stream every step's output"; fi
    for t in $TOOLS; do tools="$tools${tools:+ · }$t $(tool_version "$t")"; done
    info tools "$tools"
    info logs "$LOG_DIR"
    if [ "$PLAN_SKIPS" -gt 0 ]; then info plan "$TOTAL step(s):$PLANNED  ($PLAN_SKIPS to be skipped)"
    else info plan "$TOTAL step(s):$PLANNED"; fi
}

# run_step <name> <command...>: announces the step, runs it with its output in a log (streamed with
# -v), keeps a heartbeat while it is quiet, and reports the result. Never aborts the script.
run_step() {
    local name="$1"; shift
    wanted "$name" "" || return 0
    local log="$LOG_DIR/$name.log" start rc took last size prev=-1 a cmd=""
    printf '\n%s%s[%s/%s] ▶ %s%s  %s\n' "$BOLD$CYAN" "$E_RUN" "$STEP_N" "$TOTAL" "$name" "$RESET" "$(step_what "$name")"
    if [ "$(type -t "$1")" = function ]; then
        printf '  %sƒ %s  (a function in test.sh)%s\n' "$DIM" "$1" "$RESET"
    else
        for a in "$@"; do case "$a" in *[[:space:]]*) cmd="$cmd '$a'" ;; *) cmd="$cmd $a" ;; esac; done
        printf '  %s$%s%s\n' "$DIM" "$cmd" "$RESET"
    fi
    start=$SECONDS
    : > "$log"
    if [ "$VERBOSE" -eq 1 ]; then
        ( ( "$@" ) 2>&1 | tee "$log" | sed "s/^/    ${DIM}│${RESET} /"; exit "${PIPESTATUS[0]}" ) &
    else
        ( "$@" ) > "$log" 2>&1 &
    fi
    local pid=$! next=$((SECONDS + HEARTBEAT))
    while kill -0 "$pid" 2>/dev/null; do
        sleep 0.2
        if [ "$HEARTBEAT" -gt 0 ] && [ "$SECONDS" -ge "$next" ] && kill -0 "$pid" 2>/dev/null; then
            size="$(wc -c < "$log" | tr -d ' ')"
            # Streamed lines are progress already; the heartbeat speaks when the step is quiet.
            if [ "$VERBOSE" -eq 0 ] || [ "$size" = "$prev" ]; then
                last="$(awk 'NF { l = $0 } END { print l }' "$log" | cut -c1-80)"
                printf '  %s%s… [%s/%s] still running %s (%ss)%s%s\n' "$BLUE" "$E_WAIT" "$STEP_N" "$TOTAL" \
                    "$name" "$((SECONDS - start))" "$RESET" "${last:+  ${DIM}· ${last}${RESET}}"
            fi
            prev="$size"; next=$((SECONDS + HEARTBEAT))
        fi
    done
    wait "$pid"; rc=$?
    took=$((SECONDS - start))
    if [ "$rc" -eq 0 ]; then
        record "$name" PASS "$took"
        printf '  %s%s✓ pass%s  %s%s in %ss%s\n' "$GREEN" "$E_PASS" "$RESET" "$DIM" "$name" "$took" "$RESET"
        # Not streamed: the step's last lines of output, which is what it concluded.
        if [ "$VERBOSE" -eq 0 ]; then
            if [ -s "$log" ]; then
                awk 'NF' "$log" | tail -n "$TAIL" | cut -c1-120 | sed "s/^/    ${DIM}│ /; s/\$/${RESET}/"
            else
                printf '    %s│ (no output)%s\n' "$DIM" "$RESET"
            fi
        fi
    else
        record "$name" FAIL "$took"
        KEEP_LOGS=1
        printf '  %s%s✗ FAIL%s  %s exited %s after %ss; last 40 lines:\n' "$BOLD$RED" "$E_FAIL" "$RESET" "$name" "$rc" "$took"
        tail -n 40 "$log" | sed "s/^/    ${RED}│${RESET} /"
        printf '    %sfull log: %s\n    rerun:    ./test.sh %s%s\n' "$DIM" "$log" "$name" "$RESET"
    fi
}

# skip_step <name> <reason>: the reason names the flag or the tool that would enable the step.
skip_step() {
    wanted "$1" "$2" || return 0
    printf '\n%s%s[%s/%s] ▷ %s%s  %s\n  %sskipped: %s%s\n' "$YELLOW" "$E_SKIP" "$STEP_N" "$TOTAL" "$1" "$RESET" \
        "$(step_what "$1")" "$DIM" "$2" "$RESET"
    record "$1" "SKIP: $2" 0
}

summary() {
    local i=0 failed=0 skipped=0 color mark total reruns=""
    printf '\n%s%-10s %-6s %s%s\n' "$BOLD" STEP TIME RESULT "$RESET"
    while [ "$i" -lt "${#NAMES[@]}" ]; do
        case "${RESULTS[$i]}" in
            PASS) color="$GREEN"; mark="$E_GREEN" ;;
            FAIL) color="$RED"; mark="$E_RED"; failed=$((failed + 1)); reruns="$reruns ./test.sh ${NAMES[$i]};" ;;
            *)    color="$YELLOW"; mark="$E_YELLOW"; skipped=$((skipped + 1)) ;;
        esac
        printf '%-10s %-6s %s%s%s%s\n' "${NAMES[$i]}" "${SECONDS_TAKEN[$i]}s" "$color" "$mark" "${RESULTS[$i]}" "$RESET"
        i=$((i + 1))
    done
    total=$((SECONDS - T0))
    if [ "$failed" -gt 0 ]; then
        printf '\n%s%s✗ %s of %s step(s) failed%s in %ss (%s passed, %s skipped). Logs kept in %s\n' \
            "$BOLD$RED" "$E_RED" "$failed" "${#NAMES[@]}" "$RESET" "$total" \
            "$((${#NAMES[@]} - failed - skipped))" "$skipped" "$LOG_DIR"
        printf '  %srerun:%s%s\n' "$DIM" "${reruns%;}" "$RESET"
        return 1
    fi
    if [ "$skipped" -gt 0 ]; then mark="$E_YELLOW"; else mark="$E_GREEN"; fi
    printf '\n%s%s✓ All checks passed%s  %s%s step(s), %s skipped, in %ss%s\n' \
        "$BOLD$GREEN" "$mark" "$RESET" "$DIM" "${#NAMES[@]}" "$skipped" "$total" "$RESET"
}

# Own files, tracked or new (not ignored); vendor/ is third-party and checked by `vendor`.
own_files() { git ls-files -co --exclude-standard -- "$@" | grep -v '^vendor/' || true; }

# --- step bodies -------------------------------------------------------------------------------

check_tools() {
    set -e   # errexit inside the step, as before: a broken file mid-loop fails it
    command -v node > /dev/null || { echo "node not found (nvm install 26)"; return 1; }
    node -e 'const m = +process.versions.node.split(".")[0]; if (m < 22) { console.error(`node ${m} < 22`); process.exit(1) } console.log(`node ${process.versions.node}`)'
    python3 -c 'import sys; assert sys.version_info >= (3, 10), sys.version; print("python", sys.version.split()[0])'
}

check_shell() {
    set -e   # errexit inside the step, as before: a broken file mid-loop fails it
    local f n=0
    command -v shellcheck > /dev/null || { echo "shellcheck not installed (brew install shellcheck)"; return 1; }
    for f in ./*.sh tests/*.sh; do
        bash -n "$f"; /bin/bash -n "$f"
        n=$((n + 1))
    done
    shellcheck -S warning ./*.sh tests/*.sh
    echo "$n scripts parse; shellcheck clean"
}

check_secrets() {
    set -e   # errexit inside the step, as before: a broken file mid-loop fails it
    local tracked
    tracked="$(git ls-files -co --exclude-standard | grep -E '(^|/)\.env(\..+)?$' | grep -vE '\.env\.(example|template)$' || true)"
    if [ -n "$tracked" ]; then echo "env files must never be tracked:"; echo "$tracked"; return 1; fi
    echo "no env files tracked or untracked-unignored"
}

check_pins() {
    set -e   # errexit inside the step, as before: a broken file mid-loop fails it
    local bad
    # Third-party actions by 40-hex SHA; the workspace's own reusable workflow may ride @main.
    bad="$(grep -hE '^[[:space:]]*-?[[:space:]]*uses:' .github/workflows/*.yml \
        | sed -E 's/^[[:space:]]*-?[[:space:]]*uses:[[:space:]]*//; s/[[:space:]]+#.*$//' \
        | grep -vE '^pieteradejong/' | grep -vE '@[0-9a-f]{40}$' || true)"
    if [ -n "$bad" ]; then echo "actions not pinned by SHA:"; echo "$bad"; return 1; fi
    node -e '
        const p = require("./pi-crystal/package.json");
        const deps = ["dependencies", "devDependencies", "peerDependencies", "optionalDependencies"].filter((k) => p[k]);
        if (deps.length) { console.error("pi-crystal/package.json declares " + deps.join(", ") + ": pin exactly and justify, or remove"); process.exit(1) }
        if (p.type !== "module" || p.license !== "MIT" || p.private !== true) { console.error("pi-crystal/package.json: want private, type module, license MIT"); process.exit(1) }
    '
    echo "actions SHA-pinned; pi-crystal has no dependencies"
}

check_vendor() {
    set -e   # errexit inside the step, as before: a broken file mid-loop fails it
    local listed actual
    ( cd vendor/three && shasum -a 256 -c SHA256SUMS --quiet ) || { echo "vendor/three: checksum mismatch"; return 1; }
    listed="$(awk '{ print $2 }' vendor/three/SHA256SUMS | LC_ALL=C sort)"
    actual="$(cd vendor/three && find . -type f ! -name SHA256SUMS ! -name README.md | sed 's|^\./||' | LC_ALL=C sort)"
    if [ "$listed" != "$actual" ]; then
        echo "vendor/three: files and SHA256SUMS differ:"; diff <(echo "$listed") <(echo "$actual") || true; return 1
    fi
    # A generic ignore rule (build/) once hid three.module.min.js: on disk, but never committed.
    local ignored
    ignored="$(cd vendor/three && echo "$listed" | git check-ignore --stdin || true)"
    if [ -n "$ignored" ]; then echo "vendor/three: gitignored, so a clone would miss them:"; echo "$ignored"; return 1; fi
    grep -q '`three@0.170.0`' vendor/three/README.md || { echo "vendor/three/README.md does not name three@0.170.0"; return 1; }
    grep -q '"170"' vendor/three/build/three.module.min.js || { echo "three.module.min.js is not REVISION 170"; return 1; }
    grep -q 'MIT License' vendor/three/LICENSE || { echo "vendor/three/LICENSE is not the MIT text"; return 1; }
    echo "$(echo "$listed" | wc -l | tr -d ' ') files match SHA256SUMS; three r170"
}

check_js() {
    set -e   # errexit inside the step, as before: a broken file mid-loop fails it
    local f n=0
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        node --check "$f"
        n=$((n + 1))
    done <<< "$(own_files '*.js' '*.mjs')"
    [ "$n" -ge 9 ] || { echo "only $n JS files found: the file list is broken"; return 1; }
    echo "$n file(s) parse"
}

check_py() {
    set -e   # errexit inside the step, as before: a broken file mid-loop fails it
    python3 -I -W error -m unittest discover -s pi-crystal/pi -v 2>&1
}

# --- the suite ------------------------------------------------------------------------------------

PW_DIR="${PLAYWRIGHT_DIR:-$HOME/.claude/skills/mobile-vetting}"
GATE="$HOME/dev/dotfiles/security/gate.sh"

suite() {
    run_step tools check_tools
    run_step shell check_shell
    run_step secrets check_secrets
    run_step pins check_pins
    run_step vendor check_vendor
    run_step js check_js
    run_step js-unit node --test pi-crystal/tests/mapping.test.mjs pi-crystal/tests/source.test.mjs
    run_step imports node tests/static.mjs imports
    run_step page node tests/static.mjs page
    run_step privacy node tests/static.mjs privacy
    run_step py check_py
    run_step run-sh tests/run-sh.sh

    if [ "$CI_MODE" -eq 1 ]; then
        skip_step render "--ci (no browser in CI; run ./test.sh locally)"
    elif [ "$BROWSER" -eq 0 ]; then
        skip_step render "--no-browser"
    elif [ ! -d "$PW_DIR/node_modules/playwright" ]; then
        skip_step render "Playwright not found in $PW_DIR (set PLAYWRIGHT_DIR)"
    else
        run_step render node tests/render.mjs
    fi

    if [ "$CI_MODE" -eq 1 ]; then
        skip_step gate "--ci (CI runs the gate in its security job)"
    elif [ ! -x "$GATE" ]; then
        skip_step gate "security gate not installed"
    else
        run_step gate "$GATE" scan-tree
    fi
}

suite
[ "$TOTAL" -gt 0 ] || { echo "No step named '$ONLY' (see ./test.sh --list)"; exit 2; }
if [ "$LIST" -eq 1 ]; then PHASE=list; suite; exit 0; fi

LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/$PROJECT-test.XXXXXX")"
KEEP_LOGS=0   # a failed step sets this: its full log is worth reading
trap '[ "$KEEP_LOGS" -eq 1 ] || rm -rf "$LOG_DIR"' EXIT
T0=$SECONDS
preamble
PHASE=run; suite
summary
