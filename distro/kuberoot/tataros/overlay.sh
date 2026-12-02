#!/usr/bin/env bash
# overlay.sh — kuberoot чыганагына distros/tataros өсти / adds distros/tataros
# to a kuberoot source tree: TatarOS' profile rendered from edge's
# (profile.py), edge's addons and extras.sh. hack/kuberoot.sh (the builder)
# and hack/ci-node.sh (CI) both build from a tree made this way.
# Usage: distro/kuberoot/tataros/overlay.sh <kuberoot tree>
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tree=${1:?kuberoot tree required}
d="${tree}/distros/tataros"
mkdir -p "${d}/addons"
python3 "${here}/profile.py" "${tree}/distros/edge/profile.yaml" > "${d}/profile.yaml"
cp "${tree}"/distros/edge/addons/* "${d}/addons/"
cp "${here}/extras.sh" "${d}/"
