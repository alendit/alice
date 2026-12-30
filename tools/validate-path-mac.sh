#!/bin/bash
# Private local tests. All processes use the same test-profile so run serially.
set -euo pipefail
cd "$(dirname "$0")/.."
run() { python3 tools/smoke-mac.py --app --timeout 150 "$@"; }
match() { run --map hatter1 --map wchess2 --map wforest --map potears1 --map fortress1 --map skool1 --frames 96 --fixed-rt "$@"; }
stage=${1:-all}
case "$stage" in all|maps|compare|profile|regression|controls|debug|report|sweep|noise|stability|campaign|panes) ;; *) echo 'Usage: bash tools/validate-path-mac.sh [all|maps|compare|profile|regression|controls|debug|report|sweep|noise|stability|campaign|panes]' >&2; exit 2;; esac
# The paired and reviewed-view suites require the private Ultra overlay.
# Include them automatically in a full validation when it is installed.
ultra=build/game/ultra/alice-relief.pk3
if [[ $stage == campaign || $stage == panes || ( $stage == all && -f $ultra ) ]]; then
    [[ -f $ultra ]] || { echo 'Build Ultra and run python3 tools/relief.py first' >&2; exit 1; }
    if pgrep -ix alice >/dev/null; then echo 'Quit Alice first' >&2; exit 1; fi
    if [[ $stage != campaign ]]; then
        python3 tools/test-mac-compare.py --app --validate-metal
        python3 tools/test-mac-control.py --app --side-by-side --map wchess2 --resolution 5
    fi
    if [[ $stage != panes ]]; then
        python3 tools/test-campaign.py
        python3 tools/test-surface-audit.py
        python3 tools/test-relief.py --library "$ultra"
        python3 tools/campaign.py --app
        python3 tools/surface_audit.py --campaign --sheet --output build/campaign-check build/campaign-check/shots
        # Exercise the other settings against the same technical checks.
        # Never overwrite an optional full 36-view study with these spot checks.
        python3 tools/campaign.py --app --look depth --map hatter2 --output build/campaign-spot-depth
        python3 tools/campaign.py --app --look local --map rchess1 --output build/campaign-spot-local
    fi
fi
# Controlled parallax, behind-camera motion, disappearing blocker, light step.
if [[ $stage == stability ]]; then
    fixture() { run --map wchess2 --metal 10 --frames 96 --stability "$@"; }
    fixture --legacy
    fixture
    fixture --samples 8 --no-history
    python3 tools/report-stability-mac.py --output build/reconstruction/stability.png
fi
# Measure fluctuations from new ray samples, without animation, UI or camera changes.
if [[ $stage == noise ]]; then
    materials=''
    if [[ -f build/game/relit/material-report.json ]]; then materials=--materials; fi
    run --metal 10 --quality balanced --frames 96 --noise $materials \
        --map wchess2 --map wforest --map utemple --map potears1 --map fortress1 \
        --map hatter1 --map gvillage --map potears2
fi
# Separate opt-in stage: 160 full-size private motion frames. No extra
# output in the default all-map coverage and timing suite.
if [[ $stage == sweep ]]; then
    suffix=''
    if [[ -f build/game/relit/material-report.json ]]; then
        suffix=-materials
    fi
    for preset in balanced native; do
        run --metal 10 --map wchess2 --map wforest --map hatter1 --map fortress1 \
            --resolution 3 --frames 96 --sweep --quality "$preset" ${suffix:+--materials}
    done
    python3 tools/report-sweep-mac.py "build/smoke-app-10${suffix}-balanced-sweep" \
                                     "build/smoke-app-10${suffix}-native-sweep"
fi
if [[ $stage == all || $stage == maps ]]; then
    run --metal 10 --all --motion --verify-bake --frames 96
    run --metal 9 --all --verify-bake --fixed-rt --frames 64
fi
if [[ $stage == all || $stage == compare ]]; then
    match --metal 10
    match --metal 10 --no-denoiser
    match --metal 10 --no-gi
    match --metal 11 --reference-spp 32 --bounces 6
    run --metal 11 --map hatter1 --bounces 8 --samples 4 --freeze --scale .5 --frames 96
    if [[ -f build/game/relit/material-report.json ]]; then
        run --metal 10 --materials --map wforest --map gvillage --map hatter1 --frames 96
    fi
fi
if [[ $stage == all || $stage == profile ]]; then
    for preset in performance balanced quality; do
        run --metal 10 --quality "$preset" --resolution 5 --profile --frames 1200 --map wchess2 --map fortress1
    done
fi
if [[ $stage == all || $stage == regression ]]; then
    run --metal 10 --transition --save-load --frames 96
    run --metal 10 --title
    run --metal 10 --audio --input --map gvillage --frames 96
    run --metal 1 --map gvillage --map hatter1 --map wforest --frames 96
    run --metal 0 --map gvillage --frames 96
    run --gl --map gvillage --frames 96
fi
if [[ $stage == all || $stage == controls ]]; then
    run --metal 0 --all --frames 96
    run --metal 10 --motion --map wchess2 --map wforest --frames 96 --no-history
    run --metal 10 --motion --map wchess2 --map wforest --frames 96 --no-restir
    run --metal 10 --motion --map wchess2 --map wforest --frames 96 --no-offscreen
    for opt in '--scale .5' '--scale .5 --metalfx' '--scale .5 --spatial' '--scale 1'; do
        # shellcheck disable=SC2086 # fixed option groups, never user input
        run --metal 10 --motion --map wchess2 --map wforest --resolution 3 --frames 96 $opt
    done
    # No --motion/--fixed-rt: exercise the native preset under normal budget pressure.
    run --metal 10 --quality native --resolution 3 --map wchess2 --frames 96
    run --metal 10 --resolution 0 --hidpi --map wchess2 --frames 72 --scale .5 --verify-bake
fi
if [[ $stage == all || $stage == debug ]]; then
    python3 tools/smoke-mac.py --asan --metal 10 --motion --all --frames 96 --timeout 120
fi
if [[ $stage == all || $stage == report ]]; then
    python3 tools/report-path-mac.py
fi
