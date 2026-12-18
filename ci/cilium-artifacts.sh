#!/usr/bin/env bash
#
# Renders the Cilium manifests genesis applies before ArgoCD exists, in the layout the
# bucket serves under fluid-kube/<branch>/:
#
#   <out-dir>/cilium.yaml                  the legacy path, cni/cilium
#   <out-dir>/cilium/<version dir>.yaml    one per cni/cilium/versions/<ver>/
#
#   bash ci/cilium-artifacts.sh <out-dir>
#
# The validate job runs it too, so a mislabelled directory fails the pull request
# rather than the publish after merge.

set -euo pipefail

ROOT=${FLUID_REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}
CILIUM=$ROOT/cni/cilium
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

die()  { echo "error: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null || die "$1 not found on PATH"; }

# Native binaries on Windows cannot read an MSYS path.
native() {
    if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi
}

# The registry reads a cluster's version back from the directory name, so a chart that
# disagrees with it would run one version while every cluster on it reports another.
check_labels() { # version-dir
    local dir=$1 key field got upstream
    key=$(basename "$dir")
    # Only the wrapper carries the optional configuration revision.
    [[ $key =~ ^([0-9]+\.[0-9]+\.[0-9]+)(-[1-9][0-9]*)?$ ]] \
        || die "invalid Cilium directory '$key' (expected X.Y.Z or X.Y.Z-N with N >= 1)"
    upstream=${BASH_REMATCH[1]}
    for field in .version .appVersion; do
        got=$(yq "$field" "$(native "$dir/Chart.yaml")")
        [[ $got == "$key" ]] \
            || die "$dir/Chart.yaml: $field is '$got', but the directory says $key"
    done
    got=$(yq '.dependencies[] | select(.name == "cilium") | .version' "$(native "$dir/Chart.yaml")")
    [[ $got == "$upstream" ]] \
        || die "$dir/Chart.yaml: cilium dependency is '$got', expected $upstream for $key"
}

render_to() { # chart-dir dest
    local chart
    # Built in a copy, so a local run leaves no Chart.lock or charts/ in the tree.
    chart=$(mktemp -d "$WORK/chart.XXXXXX")
    cp -R "$1"/. "$chart"/
    helm dependency build "$(native "$chart")" >/dev/null

    # The bucket is public, and before 1.15 every render generates the hubble and
    # cilium CA keys. ArgoCD renders each cluster its own when it first syncs, and the
    # agent waits for the hubble cert files rather than failing without them.
    helm template cilium "$(native "$chart")" -f "$(native "$chart/values.yaml")" -n kube-system \
        | yq 'select(.kind != "Secret")' - > "$2"
}

[[ $# -eq 1 ]] || die "usage: cilium-artifacts.sh <out-dir>"
out=$1
need helm
need yq
[[ -f $CILIUM/Chart.yaml ]] || die "$CILIUM/Chart.yaml not found"

mkdir -p "$out/cilium"
for version in "$CILIUM"/versions/*/; do
    [[ -d $version ]] || continue
    version=${version%/}
    check_labels "$version"
    render_to "$version" "$out/cilium/$(basename "$version").yaml"
    echo "ok    cilium/$(basename "$version").yaml"
done

# The legacy artifact, for clusters not yet on a version directory.
render_to "$CILIUM" "$out/cilium.yaml"
echo "ok    cilium.yaml"
