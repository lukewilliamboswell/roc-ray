#!/bin/sh
set -eu

case ${1-} in
    check|verify|traces) action=$1 ;;
    *) printf 'Usage: sh models/check.sh check|verify|traces\n' >&2; exit 2 ;;
esac

cd "$(dirname "$0")"
node_path=$(node -p 'process.execPath')
# Use the npm shipped in the same locked Node archive.
"$node_path" "${node_path%/*}/../lib/node_modules/npm/bin/npm-cli.js" ci --no-audit --no-fund

if [ "$action" = traces ]; then
    mkdir -p traces
    run_mbt() {
        model=$1
        seed=$2
        out=$3
        node_modules/.bin/quint run "$model" --mbt --invariant=allInvariants \
            --max-steps=18 --max-samples=50 --seed="$seed" --out-itf="$out" --verbosity=0
    }
    run_counterexample() {
        model=$1
        inv=$2
        seed=$3
        out=$4
        if node_modules/.bin/quint run "$model" --mbt --invariant="$inv" \
            --max-steps=20 --max-samples=2000 --seed="$seed" --out-itf="$out" --verbosity=0; then
            printf 'Expected counterexample violation for %s (%s)\n' "$model" "$inv" >&2
            exit 1
        fi
    }
    run_mbt pcm_stream_queue.qnt 0x10101 traces/pcm_stream_mbt_0.itf.json
    run_mbt pcm_stream_queue.qnt 0x30303 traces/pcm_stream_mbt_1.itf.json
    run_mbt pcm_stream_queue.qnt 0x40404 traces/pcm_stream_mbt_2.itf.json
    run_mbt pcm_stream_queue.qnt 0x60606 traces/pcm_stream_mbt_3.itf.json
    run_mbt pcm_stream_queue.qnt 0xf0f0f traces/pcm_stream_mbt_4.itf.json
    run_mbt tcp_lifecycle.qnt 0xa1001 traces/tcp_lifecycle_mbt_0.itf.json
    run_mbt tcp_lifecycle.qnt 0xa1002 traces/tcp_lifecycle_mbt_1.itf.json
    run_mbt tcp_lifecycle.qnt 0xb1004 traces/tcp_lifecycle_mbt_2.itf.json
    run_mbt tcp_lifecycle.qnt 0xc3003 traces/tcp_lifecycle_mbt_3.itf.json
    run_mbt tcp_lifecycle.qnt 0xd4004 traces/tcp_lifecycle_mbt_4.itf.json
    run_counterexample tcp_lifecycle.qnt noFullDuplexDeferredClose 0xfd0001 traces/tcp_counterexample_full_duplex_close.itf.json
    run_counterexample tcp_lifecycle.qnt noBudgetSaturationThenRecovery 0xbd0002 traces/tcp_counterexample_budget_pressure.itf.json
    run_counterexample pcm_stream_queue.qnt noRateSwitchPreservesQueuedBlock 0xaa0003 traces/pcm_counterexample_rate_switch_queued.itf.json
    exit 0
fi

set -- ./*.qnt
if [ ! -f "$1" ]; then
    printf 'No Quint models found in models/\n' >&2
    exit 1
fi

for model do
    printf '\n%s %s\n' "$action" "$model"
    if [ "$action" = check ]; then
        node_modules/.bin/quint typecheck "$model"
        node_modules/.bin/quint test "$model"
        node_modules/.bin/quint run "$model" --invariant=allInvariants --observation=coverageWitness \
            --max-steps=20 --max-samples=2000 --verbosity=1
    else
        # Quint launches one Apalache server for each translation. An old
        # Java process can still own its port as the next translation starts.
        port=$("$node_path" -e '
            const server = require("node:net").createServer();
            server.listen(0, "127.0.0.1", () => {
                console.log(server.address().port);
                server.close();
            });
        ')
        node_modules/.bin/quint verify "$model" --backend=tlc --invariant=allInvariants \
            --server-endpoint="127.0.0.1:$port"
    fi
done
