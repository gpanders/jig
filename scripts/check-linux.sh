#!/bin/sh
set -eu

rev=${1:-@-}
root=$(cd "$(dirname "$0")/.." && pwd)
dockerfile=$root/scripts/linux/Dockerfile
cpus=$(sysctl -n hw.ncpu)

runtime=${JIG_CONTAINER:-}
if [ -z "$runtime" ]; then
    if command -v container >/dev/null && container system status >/dev/null 2>&1; then
        runtime=container
    elif command -v docker >/dev/null && docker info >/dev/null 2>&1; then
        runtime=docker
    else
        echo "check-linux: no container runtime runs. Run 'container system start' or 'colima start'." >&2
        exit 1
    fi
fi

resources=
case $runtime in
container)
    for volume in jig-linux-cache jig-linux-share; do
        container volume inspect "$volume" >/dev/null 2>&1 || container volume create "$volume" >/dev/null
    done
    resources="--cpus $cpus --memory 8G"
    ;;
docker)
    set -- $(docker info --format '{{.NCPU}} {{.MemTotal}}')
    if [ "$1" -lt 4 ] || [ "$2" -lt 8000000000 ]; then
        echo "check-linux: the VM has $1 CPUs and $(($2 >> 20)) MiB. Run 'colima start --cpu $cpus --memory 8'." >&2
    fi
    ;;
esac

tag=jig-linux:$(shasum -a 256 "$dockerfile" | cut -c1-12)
if ! $runtime image inspect "$tag" >/dev/null 2>&1; then
    $runtime build -t "$tag" -f "$dockerfile" "$root/scripts/linux"
fi

commit=$(jj -R "$root" log -r "$rev" --no-graph -T commit_id)
echo "check-linux: $commit on $runtime"
git --git-dir "$(jj -R "$root" git root)" archive "$commit" |
    $runtime run --rm -i $resources \
        -e CI=true -e MISE_TRUSTED_CONFIG_PATHS=/root/.cache/jig/work -e JIG_TEST_SLOW_S=10 -e JIG_TEST_BUDGET_S=100 \
        -v jig-linux-cache:/root/.cache -v jig-linux-share:/root/.local/share \
        "$tag" sh -c '
set -eu
mkdir -p /root/.cache/jig/work
cd /root/.cache/jig/work
find . -mindepth 1 -maxdepth 1 ! -name .zig-cache ! -name zig-pkg -exec rm -rf {} +
tar -x
begin=$(date +%s)
step() {
    start=$(date +%s)
    "$@"
    echo "check-linux: $* took $(($(date +%s) - start)) s"
}
step mise install
step mise run check
step mise run test-tsan -Dsingle-cpu
echo "check-linux: passed in $(($(date +%s) - begin)) s"
'
