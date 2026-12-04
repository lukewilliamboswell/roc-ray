#!/bin/sh
set -eu

case ${1-} in
    check|verify) action=$1 ;;
    *) printf 'Usage: sh models/check.sh check|verify\n' >&2; exit 2 ;;
esac

cd "$(dirname "$0")"
node_path=$(node -p 'process.execPath')
# Use the npm shipped in the same locked Node archive.
"$node_path" "${node_path%/*}/../lib/node_modules/npm/bin/npm-cli.js" ci --no-audit --no-fund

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
