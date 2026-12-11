#!/usr/bin/env bash
set -euo pipefail

# Backwards-compat orchestration:
#
#   1. materialize the BASELINE girder_volview from git history (no second
#      checkout required) and deploy it with the client that baseline pins
#   2. playwright `capture` project — real-UI gestures, content, saves, and one
#      labelmap job run from the baseline client. Expected backend + client
#      shas carry the pins past the deploy guard.
#   3. redeploy THIS worktree + its paired VolView
#   4. playwright `verify` project — sessions must restore + re-save, and the
#      baseline job's result must load
#   5. playwright `current` project — fresh current sessions, restart/history,
#      grouped DICOM launches, and job submission, all on isolated folders
#
# The stack itself (a running docker compose project, dsa-plus by default) must
# already exist; script/deploy only swaps the code it serves. Mongo survives the
# redeploy, so the girder folders/sessions captured in step 2 are still there
# for step 4.
#
# Both sides are derived:
#
#   baseline backend  the repo's integration branch (origin/HEAD), resolved per run
#   baseline client   whatever that backend pins in web_client/package.json
#   branch backend    this worktree — the one this script lives in
#   branch client     the VolView worktree sharing this worktree's name
#
# The baseline is a `git archive` export under the gitignored e2e/.compat/. The
# baseline client is resolved to an existing checkout at the pinned sha, or a
# detached worktree created on demand.
#
# Usage: compat.sh [--phase all|capture|verify|current] [--skip-deploy] [--link] [--keep]
#                  [--preflight]
#
#   --phase        which half to run (default all)
#   --skip-deploy  don't deploy (the stack already serves the right code)
#   --link         pass --link to script/deploy (fast client copy; default pack)
#   --keep         keep the run folder + state after verify (iteration)
#   --preflight    only check the machine setup (.env, tools, checkouts), then exit
#
# Every run starts with that preflight, so a stale .env or checkout fails in
# seconds instead of after a deploy.
#
# Env overrides: COMPAT_BASELINE_REF (baseline ref instead of the integration
# branch), COMPAT_NO_FETCH, COMPAT_OLD_CHECKOUT/COMPAT_OLD_SHA,
# COMPAT_BRANCH_VOLVIEW, COMPAT_BASELINE_VOLVIEW, COMPAT_BRANCH_VOLVIEW_SHA,
# COMPAT_BASELINE_VOLVIEW_SHA, COMPAT_ALLOW_VACUOUS, COMPAT_DEPLOY.

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel)
E2E="$REPO/e2e"

DEPLOY=${COMPAT_DEPLOY:-$REPO/script/deploy}

PHASE=all
SKIP_DEPLOY=0
LINK_FLAG=""
KEEP=0
PREFLIGHT_ONLY=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --phase) PHASE=$2; shift 2 ;;
        --skip-deploy) SKIP_DEPLOY=1; shift ;;
        --link) LINK_FLAG=--link; shift ;;
        --keep) KEEP=1; shift ;;
        --preflight) PREFLIGHT_ONLY=1; shift ;;
        -h|--help) sed -n '/^# Usage:/,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown flag: $1" >&2; exit 2 ;;
    esac
done
case "$PHASE" in all|capture|verify|current) ;; *) echo "--phase must be all|capture|verify|current" >&2; exit 2 ;; esac

die() { echo "compat: $*" >&2; exit 1; }

# Playwright failures are recorded and the next phase still runs, so one
# failing phase does not hide the others. Deploy and setup failures still abort.
PHASE_RESULTS=()
FAILED_PHASES=()
record_phase() {  # $1=phase  $2=playwright exit status
    if [[ $2 -eq 0 ]]; then
        PHASE_RESULTS+=("$1: passed")
    else
        PHASE_RESULTS+=("$1: FAILED (playwright exit $2)")
        FAILED_PHASES+=("$1")
    fi
}
phase_failed() { [[ " ${FAILED_PHASES[*]} " == *" $1 "* ]]; }

# Set when the final phase skips teardown, so a failed verify can be re-run
# against the captured state.
STATE_KEPT=0

# Sourced before any path resolution, because VOLVIEW_ROOT lives here.
if [[ -f $REPO/.env ]]; then
    set -a
    # shellcheck disable=SC1091
    . "$REPO/.env"
    set +a
fi
export CLI_IMAGE=${CLI_IMAGE:-volview-radiology-cli:latest}
export CLI_EXAMPLES_IMAGE=${CLI_EXAMPLES_IMAGE:-volview-cli-examples:latest}

# ------------------------------------------------------------------ preflight
#
# Everything here was once found only after one or two full deploys. Report all
# of it at once, before anything touches the stack.
# The running stack's core.disable_anonymous_access (true/false), read as the
# admin the suites log in as; prints nothing when it cannot be read. Anonymous
# requests cannot tell: they get empty listings, not errors. Credentials stay
# off the command line.
live_anonymous_setting() {
    GIRDER_URL=${GIRDER_URL:-http://localhost:8080} python3 - <<'PY' 2>/dev/null || true
import base64, json, os, urllib.request
api = os.environ["GIRDER_URL"].rstrip("/") + "/api/v1"
basic = base64.b64encode(
    f"{os.environ.get('DSA_ADMIN_USER', 'admin')}:{os.environ.get('DSA_ADMIN_PASS', 'password')}".encode()
).decode()
def get(path, headers):
    with urllib.request.urlopen(urllib.request.Request(api + path, headers=headers), timeout=10) as r:
        return json.load(r)
token = get("/user/authentication", {"Authorization": "Basic " + basic})["authToken"]["token"]
value = get("/system/setting?key=core.disable_anonymous_access", {"Girder-Token": token})
print("true" if value is True else "false")
PY
}

preflight() {
    local problems=() tool f files volview
    local example="see .env.example"

    [[ -f $REPO/.env ]] || problems+=("no $REPO/.env: cp .env.example .env and edit it")
    [[ -x $DEPLOY ]] || problems+=("deploy script not found/executable: $DEPLOY (set COMPAT_DEPLOY)")

    # uv runs seed.py, npm/npx run Playwright, docker runs the CLI images.
    for tool in uv npm npx docker python3 curl git; do
        command -v "$tool" >/dev/null || problems+=("'$tool' is not on PATH")
    done
    [[ -x $E2E/node_modules/.bin/playwright ]] || \
        problems+=("Playwright is not installed: cd e2e && npm ci && npm run install-browser")

    # script/ensure-radiology-cli --examples runs in every phase and reads both
    # manifests.
    if [[ -z ${CLI_REPO:-} ]]; then
        problems+=("CLI_REPO is not set ($example)")
    else
        for f in cli_list.json examples/cli_list.json; do
            [[ -f $CLI_REPO/$f ]] || problems+=("$CLI_REPO/$f is missing: update the volview-radiology-cli checkout (git -C $CLI_REPO pull) or point CLI_REPO at a current one ($example)")
        done
    fi

    if [[ $PHASE == all || $PHASE == verify || $PHASE == current ]]; then
        volview=${COMPAT_BRANCH_VOLVIEW:-$(basename "$REPO")}
        if [[ $volview != /* && ! -d $volview && -z ${VOLVIEW_ROOT:-} ]]; then
            problems+=("VOLVIEW_ROOT is not set ($example)")
        else
            volview=$(resolve_volview "$volview")
            [[ -f $volview/package.json ]] || problems+=("no paired VolView checkout at $volview: create it, or set COMPAT_BRANCH_VOLVIEW to a path or a \$VOLVIEW_ROOT-relative name (the default is the VolView worktree named like this one, $(basename "$REPO"))")
        fi
    fi

    # Capture provisions .compat-state.json; verify and current read it.
    local state=$E2E/.compat-state.json
    if [[ ($PHASE == all || $PHASE == capture) && -f $state ]]; then
        problems+=("$state exists from an earlier capture, and capture refuses to overwrite it: run --phase verify to finish and remove it, or delete it and its run folder")
    elif [[ ($PHASE == verify || $PHASE == current) && ! -f $state ]]; then
        problems+=("--phase $PHASE needs $state from a capture: run --phase all (or --phase capture first)")
    fi

    # The Playwright global setup refuses a stack that allows anonymous access.
    # script/hardened.override.yml turns it off, and script/deploy layers that
    # file unless DSA_DISABLE_ANONYMOUS_ACCESS=false.
    local anonymous="the e2e global setup requires core.disable_anonymous_access=true"
    case ${DSA_DISABLE_ANONYMOUS_ACCESS:-true} in
        true) ;;
        false) problems+=("DSA_DISABLE_ANONYMOUS_ACCESS=false, but $anonymous. Unset it or set it to true ($example)") ;;
        *) problems+=("DSA_DISABLE_ANONYMOUS_ACCESS must be true or false, not '$DSA_DISABLE_ANONYMOUS_ACCESS' ($example)") ;;
    esac
    if [[ $SKIP_DEPLOY -eq 0 && ${DSA_DISABLE_ANONYMOUS_ACCESS:-true} == true ]]; then
        if [[ -z ${DSA_DEVOPS:-} ]]; then
            problems+=("DSA_DEVOPS is not set ($example)")
        elif files=$("$REPO/script/compose-files" 2>&1); then
            local hardened=0
            while IFS= read -r f; do
                [[ $(basename -- "${f:-.}") != hardened.override.yml ]] || hardened=1
                [[ -z $f || -f $f ]] || problems+=("compose file does not exist: $f (check DSA_COMPOSE_FILES; $example)")
            done <<< "${files//:/$'\n'}"
            [[ $hardened -eq 1 ]] || \
                problems+=("the deploy would not layer script/hardened.override.yml, but $anonymous ($example)")
        else
            problems+=("$files")
        fi
    elif [[ $(live_anonymous_setting) == false ]]; then
        # --skip-deploy keeps whatever the stack was last deployed with.
        problems+=("the running stack allows anonymous access, but $anonymous. Deploy without --skip-deploy so script/hardened.override.yml is layered")
    fi

    if [[ ${#problems[@]} -gt 0 ]]; then
        echo "compat: preflight failed; nothing was deployed:" >&2
        printf 'compat:   - %s\n' "${problems[@]}" >&2
        exit 1
    fi
    echo "compat: preflight passed"
}

resolve_volview() {
    local arg=$1
    if [[ $arg = /* ]]; then
        printf '%s\n' "$arg"
    elif [[ -d $arg ]]; then
        realpath "$arg"
    else
        : "${VOLVIEW_ROOT:?set VOLVIEW_ROOT in .env or pass an explicit VolView checkout path}"
        printf '%s/%s\n' "$VOLVIEW_ROOT" "$arg"
    fi
}

require_volview_sha() {
    local checkout=$1 expected=$2 label=$3 actual
    [[ -f $checkout/package.json ]] || die "$label VolView checkout not found: $checkout"
    actual=$(git -C "$checkout" rev-parse HEAD 2>/dev/null) || \
        die "$label VolView path is not a git checkout: $checkout"
    [[ $actual = "$expected" ]] || \
        die "$label VolView is at $actual, but expected $expected ($checkout)"
}

preflight
[[ $PREFLIGHT_ONLY -eq 0 ]] || exit 0

# Read the baseline client sha from the backend's dependency pin.
volview_pin_sha() {
    local tree=$1 pkg version
    pkg="$tree/girder_volview/web_client/package.json"
    [[ -f $pkg ]] || die "baseline tree has no web_client/package.json: $pkg"
    version=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["dependencies"]["volview"])' "$pkg" 2>/dev/null) || \
        die "could not read dependencies.volview from $pkg"
    # Dev builds carry their sha in the version; releases record it as the
    # published gitHead.
    if [[ $version =~ ([0-9a-f]{40}) ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
        return
    fi
    local head
    head=$(npm view "volview@$version" gitHead 2>/dev/null) || true
    [[ $head =~ ^[0-9a-f]{40}$ ]] || \
        die "the baseline pins volview@$version, which carries no commit sha and has no published gitHead. Set COMPAT_BASELINE_VOLVIEW_SHA to the commit it was built from."
    printf '%s\n' "$head"
}

# ---------------------------------------------------------------- branch side

# The worktree this script lives in, and the VolView worktree that shares its
# name. Both overridable; neither spelled out.
BRANCH_VOLVIEW_ARG=${COMPAT_BRANCH_VOLVIEW:-$(basename "$REPO")}
BRANCH_VOLVIEW=$(resolve_volview "$BRANCH_VOLVIEW_ARG")
BRANCH_SHA=$(git -C "$REPO" rev-parse HEAD)

BRANCH_VOLVIEW_SHA=
if [[ $PHASE == all || $PHASE == verify || $PHASE == current ]]; then
    [[ -f $BRANCH_VOLVIEW/package.json ]] || die \
"no VolView checkout at $BRANCH_VOLVIEW.
   The client paired with this worktree is assumed to be the VolView worktree of
   the same name ($(basename "$REPO")). Create it, or set COMPAT_BRANCH_VOLVIEW
   to a path or a \$VOLVIEW_ROOT-relative name."
    BRANCH_VOLVIEW_HEAD=$(git -C "$BRANCH_VOLVIEW" rev-parse HEAD 2>/dev/null) || \
        die "branch VolView path is not a git checkout: $BRANCH_VOLVIEW"
    BRANCH_VOLVIEW_SHA=${COMPAT_BRANCH_VOLVIEW_SHA:-$BRANCH_VOLVIEW_HEAD}
    [[ $BRANCH_VOLVIEW_SHA =~ ^[0-9a-f]{40}$ ]] || die "invalid branch VolView sha: $BRANCH_VOLVIEW_SHA"
    require_volview_sha "$BRANCH_VOLVIEW" "$BRANCH_VOLVIEW_SHA" branch
elif [[ -n ${COMPAT_BRANCH_VOLVIEW_SHA:-} ]]; then
    BRANCH_VOLVIEW_SHA=$COMPAT_BRANCH_VOLVIEW_SHA
elif [[ -f $BRANCH_VOLVIEW/package.json ]]; then
    BRANCH_VOLVIEW_SHA=$(git -C "$BRANCH_VOLVIEW" rev-parse HEAD 2>/dev/null || true)
fi

# -------------------------------------------------------------- baseline side

# Unconditional, including under --skip-deploy: the capture phase exports
# E2E_EXPECT_GIRDER_SHA either way, and this is a cache hit that needs no docker.
BASELINE_SHA=$("$E2E/scripts/materialize-baseline.sh")
BASELINE_DIR="$E2E/.compat/checkout-${BASELINE_SHA:0:9}"
CUSTOM_BASELINE=0
if [[ -n ${COMPAT_OLD_CHECKOUT:-} ]]; then
    BASELINE_DIR=$COMPAT_OLD_CHECKOUT
    CUSTOM_BASELINE=1
fi

BASELINE_VOLVIEW_SHA=${COMPAT_BASELINE_VOLVIEW_SHA:-$(volview_pin_sha "$BASELINE_DIR")}
[[ $BASELINE_VOLVIEW_SHA =~ ^[0-9a-f]{40}$ ]] || die "invalid baseline VolView sha: $BASELINE_VOLVIEW_SHA"

BASELINE_VOLVIEW=
if [[ $SKIP_DEPLOY -eq 0 && ($PHASE == all || $PHASE == capture) ]]; then
    BASELINE_VOLVIEW=$("$E2E/scripts/materialize-volview-baseline.sh" "$BASELINE_VOLVIEW_SHA" "$BRANCH_VOLVIEW")
    require_volview_sha "$BASELINE_VOLVIEW" "$BASELINE_VOLVIEW_SHA" baseline
fi

# Reject comparisons where the baseline and branch pairs are identical. The same
# backend with a different client is a real comparison: it checks a client
# change against the integration backend. An unknown branch client (a
# capture-only run without its checkout) counts as matching.
if [[ $BASELINE_SHA == "$BRANCH_SHA" \
      && ( -z $BRANCH_VOLVIEW_SHA || $BASELINE_VOLVIEW_SHA == "$BRANCH_VOLVIEW_SHA" ) \
      && ${COMPAT_ALLOW_VACUOUS:-0} != 1 ]]; then
    die "the baseline and this worktree are both girder_volview ${BRANCH_SHA:0:9} with VolView ${BASELINE_VOLVIEW_SHA:0:9}.
   The run would compare a pair against itself and pass without proving anything.
   Run this from the worktree whose changes you want checked, pair it with a
   different VolView client, or set COMPAT_ALLOW_VACUOUS=1 to override."
fi

echo "compat: baseline ${BASELINE_SHA:0:9} at $BASELINE_DIR (VolView: ${BASELINE_VOLVIEW_SHA:0:9}${BASELINE_VOLVIEW:+ at $BASELINE_VOLVIEW})"
if [[ $PHASE == all || $PHASE == verify || $PHASE == current ]]; then
    echo "compat: branch   ${BRANCH_SHA:0:9} at $REPO (VolView: ${BRANCH_VOLVIEW_SHA:0:9} at $BRANCH_VOLVIEW)"
fi

run_capture() {
    echo "compat: ensuring the small-tier DICOM cache (fetch --small is idempotent)..."
    uv run "$E2E/seed/seed.py" fetch --small
    uv run "$E2E/seed/seed.py" fetch-retinal

    if [[ $SKIP_DEPLOY -eq 0 ]]; then
        echo "compat: deploying the baseline..."
        if [[ $CUSTOM_BASELINE -eq 1 ]]; then
            # A custom baseline is a real git checkout whose HEAD was verified
            # by materialize-baseline.sh, so deploy derives its receipt normally.
            "$DEPLOY" $LINK_FLAG -- "$BASELINE_DIR" "$BASELINE_VOLVIEW"
        else
            # The normal export is a plain tree with no .git to ask.
            "$DEPLOY" $LINK_FLAG --girder-sha "$BASELINE_SHA" -- "$BASELINE_DIR" "$BASELINE_VOLVIEW"
        fi
    fi
    "$REPO/script/ensure-radiology-cli" --examples
    echo "compat: running capture specs against the baseline (${BASELINE_SHA:0:9})..."
    local status=0
    # errexit is off inside a subshell tested with ||, so each step checks itself.
    (
        cd "$E2E" || exit
        COMPAT_PHASE=capture E2E_EXPECT_GIRDER_SHA=$BASELINE_SHA \
            E2E_EXPECT_VOLVIEW_SHA=$BASELINE_VOLVIEW_SHA \
            npx playwright test --config playwright.config.ts --project capture
    ) || status=$?
    record_phase capture "$status"
}

run_verify() {
    if [[ $SKIP_DEPLOY -eq 0 ]]; then
        echo "compat: deploying THIS worktree..."
        "$DEPLOY" $LINK_FLAG "$REPO" "$BRANCH_VOLVIEW"
    fi
    "$REPO/script/ensure-radiology-cli" --examples
    echo "compat: running verify specs against this worktree (${BRANCH_SHA:0:9})..."
    local status=0
    (
        cd "$E2E" || exit
        if [[ $KEEP -eq 1 ]]; then export COMPAT_KEEP=1; fi
        if [[ $PHASE == verify ]]; then export COMPAT_CLEANUP=1; fi
        COMPAT_PHASE=verify E2E_EXPECT_GIRDER_SHA=$BRANCH_SHA \
            E2E_EXPECT_VOLVIEW_SHA=$BRANCH_VOLVIEW_SHA \
            npx playwright test --config playwright.config.ts --project verify
    ) || status=$?
    record_phase verify "$status"
}

run_current() {
    if [[ $PHASE == current ]]; then
        "$REPO/script/ensure-radiology-cli" --examples
    fi
    echo "compat: running current-version lifecycle and job scenarios (${BRANCH_SHA:0:9})..."
    # Keep the captured state only for a failed verify of a good capture: that
    # is what compat:verify-fast can re-run. Any other failure tears down as
    # usual, since leftover state makes the next capture refuse to start.
    if [[ $PHASE == all && $KEEP -eq 0 ]] && phase_failed verify && ! phase_failed capture; then
        STATE_KEPT=1
    fi
    local status=0
    (
        cd "$E2E" || exit
        if [[ $KEEP -eq 1 ]]; then export COMPAT_KEEP=1; fi
        if [[ $STATE_KEPT -eq 0 ]]; then export COMPAT_CLEANUP=1; fi
        COMPAT_PHASE=current E2E_EXPECT_GIRDER_SHA=$BRANCH_SHA \
            E2E_EXPECT_VOLVIEW_SHA=$BRANCH_VOLVIEW_SHA \
            npx playwright test --config playwright.config.ts --project current
    ) || status=$?
    record_phase current "$status"
}

if [[ $PHASE == all || $PHASE == capture ]]; then run_capture; fi
if [[ $PHASE == all || $PHASE == verify ]]; then run_verify; fi
if [[ $PHASE == all || $PHASE == current ]]; then run_current; fi

echo "compat: summary"
printf 'compat:   %s\n' "${PHASE_RESULTS[@]}"
echo "compat: reports: cd e2e && npm run report -- <phase>"
if [[ ${#FAILED_PHASES[@]} -gt 0 ]]; then
    if [[ $STATE_KEPT -eq 1 ]]; then
        echo "compat: kept the captured run folder and .compat-state.json. Re-run verify" >&2
        echo "compat: with npm run compat:verify-fast; npm run compat:verify removes them." >&2
    fi
    die "failed phases: ${FAILED_PHASES[*]}"
fi
echo "compat: done; every selected phase passed on ${BRANCH_SHA:0:9}."
