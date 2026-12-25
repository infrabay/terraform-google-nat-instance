#!/usr/bin/env bash
# Offline test of scripts/check-gateway.sh. The commands in stubs/ replace gcloud, kubectl, curl and sleep.
# To add a case, copy an "expect" line. The variables before "expect" change the stubs: see there for their values.
# With the real test site: put only the stub of gcloud on PATH, set STATE to an empty directory, and use the option
# --client "docker run -i --rm curlimages/curl:8.24.0 sh". There is no route, so it must end with "not through the gateway"
# after a minute.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script=$here/../../scripts/check-gateway.sh
gateway=(nat-a --project example-project --zone europe-west1-b --client-tag use-nat --address 203.0.113.80)
export PATH=$here/stubs:$PATH STATE
STATE=$(mktemp -d)
trap 'rm -rf "$STATE"' EXIT
failures=0

new_case() {
  echo "$1"
  rm -f "${STATE:?}"/*
  touch "$STATE/calls"
}

problem() {
  failures=$((failures + 1))
  echo "  FAILED: $1"
  sed 's/^/  | /' "$STATE/calls" "$STATE/output"
}

# expect TITLE EXIT_CODE LAST_LINE [OPTION ...]
# LAST_LINE is a pattern. EXISTS="NAME|NETWORK|RANGE ..." are routes from before. LEFT is a pattern for the names of all
# routes that are there at the end. Default: none.
expect() {
  local route network range
  new_case "$1"
  for route in ${EXISTS:-}; do
    IFS='|' read -r route network range <<<"$route"
    echo "https://www.googleapis.com/compute/v1/projects/example-project/global/networks/$network $range" \
      >"$STATE/route.$route"
  done
  "$BASH" "$script" "${gateway[@]}" "${@:4}" >"$STATE/output" 2>&1
  check_result $? "$2" "$3"
}

# interrupt TITLE SIGNAL FILE EXIT_CODE LAST_LINE
# Sends the signal when a stub has written FILE, to all processes of the script, as a terminal does.
interrupt() {
  new_case "$1"
  set -m # a process group for the script
  # perl: a test that runs in the background ignores Ctrl-C, and the script would inherit that
  perl -e '$SIG{INT} = $SIG{QUIT} = "DEFAULT"; exec @ARGV' "$BASH" "$script" "${gateway[@]}" >"$STATE/output" 2>&1 &
  for _ in {1..100}; do
    [[ ! -s $STATE/$3 ]] || break
    /bin/sleep 0.1
  done
  kill "-$2" -- "-$!"
  { wait $!; } 2>/dev/null # without the message about a killed job
  check_result $? "$4" "$5"
}

check_result() {
  local last
  last=$(tail -n 1 "$STATE/output")
  [[ $1 == "$2" ]] || problem "exit code $1, expected $2"
  # shellcheck disable=SC2053 # a pattern
  [[ $last == $3 ]] || problem "last line is not: $3"
  check_routes "${LEFT:-}"
}

check_routes() {
  local routes
  routes=$(cd "$STATE" && find . -name 'route.*' | sed 's/.*route\.//' | sort | paste -sd' ' -)
  # shellcheck disable=SC2053 # a pattern
  [[ $routes == $1 ]] || problem "routes at the end: ${routes:-none}, expected: ${1:-none}"
}

called() { grep -qF -- "$1" "$STATE/calls" || problem "no call: $1"; }
not_called() { ! grep -qF -- "$1" "$STATE/calls" || problem "unexpected call: $1"; }
client_stopped() { ! kill -0 "$(cat "$STATE/client_pid")" 2>/dev/null || problem "the client still runs"; }
one_delete() { [[ $(grep -c "routes delete" "$STATE/calls") == 1 ]] || problem "Ctrl-C has stopped gcloud"; }
printed() { grep -qF -- "$1" "$STATE/output" || problem "not in the output: $1"; }

expect "gateway works" 0 "OK: the test site sees 203.0.113.2, and 3 downloads of 25000000 bytes are complete"
grep -qE "^gcloud compute routes create nat-a-check-[0-9]{2,10} --project example-project --network https://" \
  "$STATE/calls" || problem "no route with a suffix that also fits a gateway name with 42 characters"
called " --destination-range 203.0.113.80/32 --next-hop-address 10.0.0.2 --tags use-nat "
called "kubectl --namespace default run nat-a-check-"
called "kubectl --namespace default delete pod nat-a-check-"
called " --wait=false"
printed "all of them reach 203.0.113.80 only through nat-a"

expect "context and namespace" 0 "OK: *" --context "my cluster" --namespace nat-test
called "kubectl --namespace nat-test --context my\\ cluster run "
called "kubectl --namespace nat-test --context my\\ cluster delete pod "

SITE=wrong-ip expect "client without the tag" 2 "ERROR: not through the gateway: the test site sees 203.0.113.9, not 203.0.113.2. *"
SITE=gateway expect "client is the gateway" 2 "ERROR: the client is the gateway itself*"
SITE=no-connection expect "no connection" 1 "FAIL: no connection: (28) SSL connection timeout. *"
SITE=short expect "short download" 1 "FAIL: *download 1 of 3 has 1048576 of 25000000 bytes, 84000 kB/s, curl exit code 28"
SITE=reset expect "curl error after all bytes" 1 "FAIL: *has 25000000 of 25000000 bytes, 84000 kB/s, curl exit code 56"
SITE=limit expect "HTTP 429" 2 "ERROR: the test site answers HTTP 429, not a gateway problem *"
SITE=download-limit expect "HTTP 429 for a download" 2 "ERROR: the test site answers HTTP 429, not a gateway problem *"

VM_STATUS=TERMINATED expect "VM is not running" 2 "ERROR: the VM nat-a is TERMINATED *"
not_called "routes create"
VM_ADDRESS='' expect "VM without external address" 2 "ERROR: the VM nat-a has no external address"
not_called "routes create"

EXISTS="nat-b-check-7|main|203.0.113.80/32" LEFT=nat-b-check-7 \
  expect "route to the address exists" 2 "ERROR: 203.0.113.80 has another route: nat-b-check-7.*"
printed "'gcloud compute routes delete nat-b-check-7 --project example-project'"
not_called "gcloud compute routes delete"
not_called "routes create"
EXISTS="a|main-2|203.0.113.80/32 b|old-main|203.0.113.80/32 c|main|203.0.113.0/24" LEFT="a b c" \
  expect "routes in other networks and to other ranges" 0 "OK: *"

show="  gcloud compute routes list --project example-project --filter name=nat-a-check-"
remove="  gcloud compute routes delete nat-a-check-* --project example-project --quiet"
CREATE_FAILS=yes expect "route cannot be created" 2 "$remove"
printed "ERROR: cannot create the route nat-a-check-"
printed "$show"
not_called "kubectl"
ROUTE_LATE=1 expect "route appears late, during the cleanup" 2 "ERROR: cannot create the route nat-a-check-*"
ROUTE_LATE=3 LEFT="nat-a-check-*" expect "route appears late, after the cleanup" 2 "$remove"

DELETE_FAILS=yes LEFT="nat-a-check-*" expect "cleanup fails" 2 "$remove"
printed "OK: the test site sees 203.0.113.2"
printed "MAY STILL BE THERE"
printed "they do not fall back to the other gateway"
printed "$show"

POD=breaks expect "kubectl returns 0 without a result" 2 "ERROR: no result from the client, *"
POD=hangs expect "pod hangs without a result" 2 "ERROR: no result from the client, *"
client_stopped
POD=stays expect "pod does not end after the result" 0 "OK: *"
client_stopped

expect "own client command" 0 "OK: *" --client "sh -c 'cat >\"\$STATE/client script\"; sh \"\$STATE/client script\"'"
not_called "kubectl"

expect "address from DNS" 0 "OK: *" --address ""
called " --destination-range 203.0.113.80/32 "
expect "IPv6 address" 2 "ERROR: 2001:db8::1 is not an IPv4 address.*" --address 2001:db8::1
not_called "routes create"
expect "unknown option" 2 "Exit code: *" --adress 203.0.113.80

POD=hangs interrupt "Ctrl-C while the client runs" INT client_pid 2 "ERROR: interrupted"
client_stopped
called "kubectl --namespace default delete pod nat-a-check-"
POD=hangs interrupt "Ctrl-\\ while the client runs" QUIT client_pid 2 "ERROR: interrupted"
POD=hangs interrupt "the terminal is closed" HUP client_pid 2 "ERROR: interrupted"
! grep -q "^Deleted" "$STATE/output" || problem "gcloud still writes to the terminal, the real one then fails"
SLOW=delete interrupt "Ctrl-C while the route is removed" INT deleting 0 "OK: *"
one_delete
SLOW=create interrupt "Ctrl-C while the route is created" INT creating 2 "ERROR: interrupted"
one_delete
printed "Removing the route nat-a-check-"

POD=hangs LEFT="nat-a-check-*" interrupt "the script is killed" KILL client_pid 137 "If this script is killed, *"
eval "$(sed -n 's/^If this script is killed, remove the route: //p' "$STATE/output")"
check_routes ""

new_case "two runs at the same time"
TWO_RUNS=yes "$BASH" "$script" "${gateway[@]}" >"$STATE/output" 2>&1 &
TWO_RUNS=yes "$BASH" "$script" "${gateway[@]}" >"$STATE/output2" 2>&1
second=$?
wait $!
first=$?
cat "$STATE/output2" >>"$STATE/output"
[[ $first$second =~ ^(22|20|02)$ ]] || problem "exit codes $first and $second, expected at least one 2"
printed "ERROR: 203.0.113.80 has another route: nat-a-check-"
check_routes ""
for action in create delete; do
  [[ $(sed -n "s/^gcloud compute routes $action \([^ ]*\) .*/\1/p" "$STATE/calls" | sort -u | wc -l) -eq 2 ]] ||
    problem "not two routes: $action"
done

((failures == 0)) || { echo "$failures problems"; exit 1; }
echo "all cases passed"
