#!/bin/bash
# Local, sequential validation of a source-built Alice.app and its original data.
# All processes share build/game/test-profile. Do not start another smoke job.
set -euo pipefail
cd "$(dirname "$0")/.."
run() { python3 tools/smoke-mac.py --app "$@"; }
match() { run --motion --frames 96 --map hatter1 --map wforest "$@"; }
stage=${1:-all}
case "$stage" in all|maps|compare|profile|report) ;; *) echo 'Usage: bash tools/validate-render-mac.sh [all|maps|compare|profile|report]' >&2; exit 2;; esac
if [[ $stage == all || $stage == maps ]]; then
    run --roundtrip --all --transition --frames 60
    run --motion --all --frames 96
fi
if [[ $stage == all || $stage == compare ]]; then
    match --gl
    match --metal 0
    match --no-gi
    match --no-offscreen
    match --metal 3
    match --metal 3 --no-history
    match --metal 3 --samples 8 --timeout 120
    for view in 2 4 5 6 7 8; do run --metal "$view" --fixed-rt --map fortress2 --frames 85; done
    run --title
    run --map gvillage --audio --input --frames 96
fi
if [[ $stage == all || $stage == profile ]]; then
    for view in 0 1; do
        run --profile --metal "$view" --map wchess2 --map fortress1 --resolution 5 --frames 1200 --timeout 150
    done
fi
if [[ $stage == all || $stage == report ]]; then
    python3 tools/report-mac.py --app --verify --roundtrip --motion --compare hatter1 --compare wforest >build/mac-report.tmp
    mv build/mac-report.tmp build/mac-report.json
    echo 'Validated: build/mac-report.json'
fi
