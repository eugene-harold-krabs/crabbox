#!/usr/bin/env bash
set -euo pipefail
export KUBECONFIG="$RUNNER_TEMP/proof.config"
test "$(kubectl config current-context)" = kind-proof
export XDG_STATE_HOME="$RUNNER_TEMP/state" XDG_CONFIG_HOME="$RUNNER_TEMP/config"
export CRABBOX_AGENT_SANDBOX_KUBECTL="$(command -v kubectl)"
export CRABBOX_AGENT_SANDBOX_CONTEXT=kind-proof CRABBOX_AGENT_SANDBOX_NAMESPACE=proof
export CRABBOX_AGENT_SANDBOX_WARM_POOL=proof CRABBOX_AGENT_SANDBOX_CONTAINER=worker
export CRABBOX_AGENT_SANDBOX_WORKDIR=/tmp/proof-work
cli="$RUNNER_TEMP/crabbox"
mkdir "$RUNNER_TEMP/fixture"
cd "$RUNNER_TEMP/fixture"
git init -q
echo example >fixture
git add fixture
git -c user.name=Example -c user.email=example@example.com commit -qm fixture
id=cbx_0123456789ab
k() { kubectl -n proof "$@"; }
on_error() {
  k get sandboxclaims,sandboxes,pods -o wide || :
  k get events --field-selector type=Warning | tail -15 || :
}
trap on_error ERR
echo "Reviewed revision: $HEAD_TO_TEST"
"$cli" warmup --provider agent-sandbox --lease-id "$id" --slug sandbox-fixture --network public --tailscale=false
claim=$(k get sandboxclaims -o json | jq -er 'select(.items|length==1)|.items[0].metadata.name')
sandbox=$(k get sandboxclaim "$claim" -o jsonpath='{.status.sandbox.name}')
selector=$(k get sandbox "$sandbox" -o jsonpath='{.status.selector}')
test -n "$selector"
pod=$(k get pods -l "$selector" -o json | jq -er 'select(.items|length==1)|.items[0].metadata.name')
k get pod "$pod" -o json | jq -r '.status.containerStatuses[] | "worker: \(.image) \(.imageID)"'
identity() {
  k get "sandboxclaim/$claim" "sandbox/$sandbox" "pod/$pod" -o json |
    jq -er 'select(.items|length==3) | [.items[].metadata.uid] | join(":")' | sha256sum | cut -d' ' -f1
}
initial=$(identity)
echo "Initial claim/sandbox/pod UID fingerprint: $initial"
clean() {
  test "$(identity)" = "$initial"
  k exec "$pod" -c worker -- /bin/bash -ec 'cd /tmp/proof-work; shopt -s nullglob; files=(.crabbox-script.*); echo "staged scripts remaining: ${#files[@]}"; test "${#files[@]}" = 0'
  echo "$1: same claim/sandbox/pod; fingerprint=$initial"
}
export PROOF_VALUE=forwarded-ok
args=(run --provider agent-sandbox --network public --tailscale=false --id "$id" --keep --no-sync --allow-env PROOF_VALUE)
arg='two words; $(echo expanded) *'
run_script() {
  local mode=$1 want=$2 rc=0
  shift 2
  echo "crabbox ${args[*]} $* -- '$arg'"
  "$cli" "${args[@]}" "$@" -- "$arg" >"$mode.out" 2>"$mode.err" || rc=$?
  sed 's/^/stdout | /' "$mode.out"
  sed 's/^/stderr | /' "$mode.err"
  echo "exit: $rc"
  test "$rc" = "$want"
  test "$(cat "$mode.out")" = "$mode: literal-arg=ok env=forwarded-ok staged=700"
  grep -Fxq "$mode: stderr-marker" "$mode.err"
  if grep -Fq 'literal-arg=' "$mode.err"; then exit 1; fi
  clean "$mode"
}
run_script bash 0 --script-stdin <<'SCRIPT'
set -eu
[[ -n "$BASH_VERSION" && $# == 1 && "$1" == 'two words; $(echo expanded) *' ]]
[[ "$PROOF_VALUE" == forwarded-ok && "$PWD" == /tmp/proof-work && "$0" == ./.crabbox-script.* ]]
printf 'bash: literal-arg=ok env=%s staged=%s\n' "$PROOF_VALUE" "$(stat -c %a "$0")"
echo 'bash: stderr-marker' >&2
SCRIPT
cat >check.sh <<'SCRIPT'
#!/bin/dash -e
test "$(readlink /proc/$$/exe)" -ef /bin/dash
test "$#" = 1
test "$1" = 'two words; $(echo expanded) *'
test "$PROOF_VALUE" = forwarded-ok
test "$PWD" = /tmp/proof-work
printf 'dash: literal-arg=ok env=%s staged=%s\n' "$PROOF_VALUE" "$(stat -c %a "$0")"
echo 'dash: stderr-marker' >&2
exit 37
SCRIPT
run_script dash 37 --script ./check.sh
"$cli" stop --provider agent-sandbox --id "$id"
for obj in "sandboxclaim/$claim" "sandbox/$sandbox" "pod/$pod"; do
  remaining=$(k get "$obj" --ignore-not-found -o name)
  test -z "$remaining"
done
echo 'PASS: original claim, sandbox and pod absent after stop'
