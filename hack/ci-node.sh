#!/usr/bin/env bash
# ci-node.sh — TatarOS төенен CI'да җыя һәм QEMU'да кабыза / builds a TatarOS
# node on the kuberoot release in .upstream-version and boots it for real,
# on a machine with Docker and /dev/kvm (GitHub's runners, .github/workflows/node.yml).
#
#   hack/ci-node.sh build <kuberoot checkout> <work>
#       kuberoot's own CI image build (hack/e2e/build-image.sh) for the
#       distribution tataros: the overlay, the banner and its program.
#   hack/ci-node.sh boot <kuberoot checkout> <work> <stand>
#       one node from the boot medium: install to its disk, boot the
#       installed slot, then check what TatarOS adds, through tos.
#
# The stand directory keeps the console log and a summary.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cmd=${1:?build or boot}
src=$(cd "${2:?kuberoot checkout required}" && pwd)
work=${3:?work directory required}
mkdir -p "$work"
work=$(cd "$work" && pwd)
arch=amd64

build() {
  "$ROOT/distro/kuberoot/tataros/overlay.sh" "$src"
  # build-image.sh builds edge; the same steps, for tataros.
  local script="$work/build-image.sh"
  sed 's/-e KUBEROOT_DISTRO=edge /-e KUBEROOT_DISTRO=tataros /' "$src/hack/e2e/build-image.sh" > "$script"
  grep -q 'KUBEROOT_DISTRO=tataros' "$script" || { echo "build-image.sh no longer names KUBEROOT_DISTRO=edge" >&2; exit 1; }
  # Where extras.sh takes the banner and its program from.
  local out="$work/out/$arch/tataros"
  mkdir -p "$out"
  (cd "$ROOT" && CGO_ENABLED=0 GOARCH=$arch go build -trimpath -o "$out/tataros-banner" ./cmd/tataros-banner)
  AYDA_ALIF=cyrl bash "$ROOT/scripts/render-banner.sh" > "$out/banner.txt"
  local version
  version="$(sed 's/^v//' "$ROOT/.upstream-version")-tataros.$(git -C "$ROOT" rev-parse --short=7 HEAD)"
  bash "$script" "$src" "$work" "$version"
  ls -l "$work/out/$arch"
}

# --- the stand --------------------------------------------------------------
V=""
log() { echo "=== $(date -u +%H:%M:%S) $*" | tee -a "$V/summary.log"; }
fail() {
  log "FAIL: $*"
  { nk get osconfigs,nodeservices,bootentries -o wide || true
    nk get --raw /apis/node.kuberoot.dev/v1alpha1/nodeservices/tataros-banner/log || true; } >"$V/diagnose.log" 2>&1
  exit 1
}
until_ok() { # until_ok <seconds> <command...>
  local deadline=$(($(date +%s) + $1))
  shift
  until "$@" >/dev/null 2>&1; do
    [ "$(date +%s)" -lt $deadline ] || return 1
    sleep 5
  done
}
nk() { kubectl --kubeconfig "$V/trust/admin.kubeconfig" --server https://127.0.0.1:50000 --request-timeout=20s "$@"; }
# tos itself, against the node's own API: the checks go through the Tatar verbs.
tos() { TOS_NO_TEA=1 TOS_PLAIN=1 bash "$ROOT/bin/tos" "$@" --kubeconfig "$V/trust/admin.kubeconfig" -s https://127.0.0.1:50000; }

up() { # up [medium]
  local drives=()
  [ -z "${1:-}" ] || drives+=(-drive "file=$1,format=raw,if=virtio,snapshot=on")
  drives+=(-drive "file=$V/sys.qcow2,format=qcow2,if=virtio")
  echo "=== boot $(date -u +%FT%TZ) medium=${1:-none}" >>"$V/console.log"
  qemu-system-x86_64 -name tatar-1 -enable-kvm -cpu host -smp 2 -m 3072 -machine q35 \
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,file="$V/vars.fd" \
    "${drives[@]}" \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:50000-:50000,hostfwd=tcp:127.0.0.1:6443-:6443 \
    -device virtio-net-pci,netdev=n0 \
    -chardev file,id=ser0,path="$V/console.log",append=on -serial chardev:ser0 \
    -display none -daemonize -pidfile "$V/pid"
}
down() {
  [ -f "$V/pid" ] && kill "$(cat "$V/pid")" 2>/dev/null || true
  for _ in $(seq 1 30); do
    if ! { [ -f "$V/pid" ] && kill -0 "$(cat "$V/pid")" 2>/dev/null; }; then break; fi
    sleep 1
  done
  rm -f "$V/pid"
}
rebooted() { grep -q 'reboot: Restarting system' "$V/console.log"; }
booted() { nk get bootentries -o jsonpath='{range .items[?(@.status.booted==true)]}{.status.release} {.status.state}{end}'; }
slot_good() { [ "$(booted)" = "$1 Good" ]; }
banner_running() { nk get nodeservices tataros-banner -o jsonpath='{.status.state}' | grep -qx Running; }

boot() {
  V=${1:?stand directory required}
  mkdir -p "$V"
  V=$(cd "$V" && pwd)
  trap down EXIT
  local art="$work/out/$arch" version
  version=$(cat "$art/VERSION")
  rm -f "$V/summary.log" "$V/console.log"
  log "TatarOS on kuberoot $(cat "$ROOT/.upstream-version"), image $version"
  (cd "$src" && go run ./cmd/mkimage -arch $arch -artifacts "$art" -version "$version" -trust "$V/trust" \
    -out "$V/media.img" -args "kuberoot.nameserver=1.1.1.1") >/dev/null
  qemu-img create -q -f qcow2 "$V/sys.qcow2" 20G
  cp /usr/share/OVMF/OVMF_VARS_4M.fd "$V/vars.fd"

  log "live system from the medium, install to the disk"
  up "$V/media.img"
  until_ok 600 nk get osconfigs || fail "no node API on the live system"
  nk create -f - >/dev/null <<YAML
apiVersion: node.kuberoot.dev/v1alpha1
kind: Installation
metadata: {name: install}
spec: {disk: vdb, reboot: true}
YAML
  until_ok 900 rebooted || fail "installation did not finish"
  down

  log "boot the installed slot"
  up
  until_ok 600 slot_good "$version" || fail "did not boot its installed slot as Good ($(booted || true))"
  log "slot: $(booted)"

  log "TatarOS: the banner service, its log and the console"
  until_ok 120 banner_running || fail "tataros-banner is not Running"
  nk get --raw /apis/node.kuberoot.dev/v1alpha1/nodeservices/tataros-banner/log | grep -q 'TatarOS Linux — kuberoot' ||
    fail "tataros-banner logged no banner"
  sed -n '/medium=none/,$p' "$V/console.log" | grep -q 'TatarOS Linux — kuberoot' || fail "no banner on the installed node's console"
  sed -n '/medium=none/,$p' "$V/console.log" | grep -q 'И туган тел' || fail "the banner lost Tukay's line on the console"

  log "tos against the node API"
  tos сәламәтлек | tee "$V/tos-health.txt" | grep -q tataros-banner || fail "tos сәламәтлек does not list tataros-banner"
  tos көндәлек tataros-banner | grep -q 'TatarOS Linux — kuberoot' || fail "tos көндәлек tataros-banner"
  tos күрсәт слотлар | grep -q Good || fail "tos күрсәт слотлар shows no Good slot"
  # kuberoot v0.2.0 reports the health of the state partition.
  local state
  state=$(nk get osconfigs -o jsonpath='{.items[0].status.stateStorage.state}')
  [ "$state" = Healthy ] || fail "state partition: ${state:-not reported}"
  log "state partition: $state"

  # A service that exits counts towards a crash loop from v0.2.0 on: the
  # banner must still be the same process a while later.
  local restarts
  sleep 60
  banner_running || fail "tataros-banner stopped"
  restarts=$(nk get nodeservices tataros-banner -o jsonpath='{.status.restarts}')
  [ "${restarts:-0}" = 0 ] || fail "tataros-banner restarted $restarts times"
  log "PASS"
}

case "$cmd" in
  build) build ;;
  boot) boot "${4:-}" ;;
  *) echo "usage: $0 build|boot <kuberoot> <work> [stand]" >&2; exit 64 ;;
esac
