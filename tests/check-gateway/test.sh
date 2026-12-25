#!/usr/bin/env bash
# Offline test of scripts/check-gateway.sh. The commands in stubs/ replace gcloud, kubectl, curl and sleep.
# To add a case, copy an "expect" line. The variables before "expect" change the stubs: see there for their values.
# With the real test site: put only the stub of gcloud on PATH, set STATE to an empty directory, and use the option
# --client "docker run -i --rm curlimages/curl:8.24.0 sh". There is no route, so it must end with "not through the
# gateway" after a minute.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script=$here/../../scripts/check-gateway.sh
gateway=(nat-a --project example-project --zone europe-west1-b --client-tag use-nat --address 203.0.113.80)
lock=nat-check-203-0-113-80 # the name of the route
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
# LAST_LINE is a pattern. EXISTS has routes from before, one "NAME NETWORK RANGE DESCRIPTION" per line. LEFT has the
# names of all routes that are there at the end. Default: none.
expect() {
  local route network range description
  new_case "$1"
  while read -r route network range description; do
    [[ -z $route ]] || add_route "$route" "$network" "$range" "$description"
  done <<<"${EXISTS:-}"
  "$BASH" "$script" "${gateway[@]}" "${@:4}" >"$STATE/output" 2>&1
  check_result $? "$2" "$3"
}

add_route() { # NAME NETWORK RANGE DESCRIPTION
  echo "https://www.googleapis.com/compute/v1/projects/example-project/global/networks/$2 $3 $4" >"$STATE/route.$1"
}

# interrupt TITLE SIGNAL FILE EXIT_CODE LAST_LINE
# Sends the signal when a stub has written FILE, to all processes of the script, as a terminal does.
interrupt() {
  new_case "$1"
  set -m # a process group for the script
  # perl: a test that runs in the background ignores Ctrl-C, and the script would inherit that
  perl -e '$SIG{INT} = $SIG{QUIT} = "DEFAULT"; exec @ARGV' "$BASH" "$script" "${gateway[@]}" >"$STATE/output" 2>&1 &
  wait_for "$3"
  kill "-$2" -- "-$!"
  { wait $!; } 2>/dev/null # without the message about a killed job
  check_result $? "$4" "$5"
}

wait_for() { # FILE
  for _ in {1..100}; do
    [[ ! -s $STATE/$1 ]] || break
    /bin/sleep 0.1
  done
}

# two_runs TITLE GATEWAY CREATE_WAITS
# Two checks of the same address, and both see no route before they create one. "routes create" of the check of GATEWAY
# waits, see the stub. The client of the check that gets the route waits until the other check has ended.
two_runs() {
  local first second winner=output loser=output2
  new_case "$1"
  POD=waits CREATE_WAITS=$3 "$BASH" "$script" "$2" "${gateway[@]:1}" >"$STATE/output2" 2>&1 &
  second=$!
  wait_for creating
  POD=waits "$BASH" "$script" "${gateway[@]}" >"$STATE/output" 2>&1 &
  first=$!
  while kill -0 "$first" 2>/dev/null && kill -0 "$second" 2>/dev/null; do /bin/sleep 0.1; done
  check_routes "$lock"
  not_called "routes delete"
  touch "$STATE/go"
  wait "$first"
  first=$?
  wait "$second"
  second=$?
  [[ $first != 2 ]] || winner=output2 loser=output
  [[ $first$second =~ ^(02|20)$ ]] || problem "exit codes $first and $second, expected one 0 and one 2"
  [[ $(tail -n 1 "$STATE/$winner") == "OK: "* ]] || problem "no OK from the check that has the route"
  [[ $(tail -n 1 "$STATE/$loser") == "ERROR: another check uses this address: $lock"* ]] ||
    problem "no ERROR from the other check"
  ! grep -q "route.*route" "$STATE/routes_after_create" || problem "two routes at the same time"
  once "routes delete"
  check_routes ""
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
  [[ $routes == "$1" ]] || problem "routes at the end: ${routes:-none}, expected: ${1:-none}"
}

called() { grep -qF -- "$1" "$STATE/calls" || problem "no call: $1"; }
not_called() { ! grep -qF -- "$1" "$STATE/calls" || problem "unexpected call: $1"; }
client_stopped() { ! kill -0 "$(cat "$STATE/client_pid")" 2>/dev/null || problem "the client still runs"; }
once() { [[ $(grep -c -- "$1" "$STATE/calls") == 1 ]] || problem "not one call: $1"; }
printed() { grep -qF -- "$1" "$STATE/output" || problem "not in the output: $1"; }

expect "gateway works" 0 "OK: the test site sees 203.0.113.2, and 3 downloads of 25000000 bytes are complete"
called "gcloud compute routes create $lock --project example-project --network https://"
grep -qE "description Temporary.* gateway\\\\ nat-a.* run\\\\ [0-9]+ " "$STATE/calls" ||
  problem "no owner in the description"
grep -qE "kubectl .* run nat-a-check-[0-9]{2,10} " "$STATE/calls" ||
  problem "no pod with a suffix that also fits a gateway name with 42 characters"
called " --destination-range 203.0.113.80/32 --next-hop-address 10.0.0.2 --tags use-nat "
called "kubectl --namespace default delete pod nat-a-check-"
called " --wait=false"
printed "all of them reach 203.0.113.80 only through nat-a"

expect "context and namespace" 0 "OK: *" --context "my cluster" --namespace nat-test
called "kubectl --namespace nat-test --context my\\ cluster run "
called "kubectl --namespace nat-test --context my\\ cluster delete pod "

SITE=wrong-ip expect "client without the tag" 2 \
  "ERROR: not through the gateway: the test site sees 203.0.113.9, not 203.0.113.2. *"
SITE=gateway expect "client is the gateway" 2 "ERROR: the client is the gateway itself*"
SITE=no-connection expect "no connection" 1 \
  "FAIL: no connection: curl: (28) SSL connection timeout. Broken gateway, or no tag on the VM/node[?]"
SITE=no-body expect "only the headers of the answer get through" 1 \
  "FAIL: no connection: curl: (28) Operation timed out. *"
SITE=short expect "short download" 1 \
  "FAIL: *download 1 of 3 has 1048576 of 25000000 bytes, 84000 kB/s, curl exit code 28 (*slower*"
SITE=reset expect "curl error after all bytes" 1 "FAIL: *has 25000000 of 25000000 bytes, 84000 kB/s, curl exit code 56"
SITE=limit expect "HTTP 429" 2 "ERROR: the test site answers HTTP 429, not a gateway problem *"
SITE=download-limit expect "HTTP 429 for a download" 2 "ERROR: the test site answers HTTP 429, not a gateway problem *"

VM_STATUS=TERMINATED expect "VM is not running" 2 "ERROR: the VM nat-a is TERMINATED *"
not_called "routes create"
VM_ADDRESS='' expect "VM without external address" 2 "ERROR: the VM nat-a has no external address"
not_called "routes create"

other_check="Temporary, from check-gateway.sh, gateway nat-b, run 7"
EXISTS="old-name main 203.0.113.80/32 $other_check" LEFT=old-name \
  expect "route of a check exists" 2 "ERROR: another check uses this address: old-name*gateway nat-b, run 7. Wait *"
printed "gcloud compute routes delete old-name --project example-project"
not_called "routes delete"
not_called "routes create"
EXISTS="a main 203.0.113.80/32 for the office
$lock main 203.0.113.80/32 $other_check" LEFT="a $lock" \
  expect "another route exists" 2 "ERROR: a route that is not from a check is in the way: a*for the office. Set *"
not_called "routes create"
EXISTS="a main-2 203.0.113.80/32
b old-main 203.0.113.80/32
c main 203.0.113.0/24
$lock-2 main-2 203.0.113.80/32 for the office" LEFT="a b c $lock-2" \
  expect "routes in other networks, to other ranges, with a similar name" 0 "OK: *"

LIST_FAILS="destRange*" expect "routes cannot be listed" 2 "ERROR: cannot list the routes"
not_called "routes create"

show="  gcloud compute routes list --project example-project --filter description~"
remove="  gcloud compute routes delete $lock --project example-project --quiet"
CREATE_FAILS=yes expect "route cannot be created" 2 "$remove"
printed "ERROR: cannot create the route $lock"
printed "refused to create the route (permission, quota, wrong value), there is no route."
printed "$show"
not_called "kubectl"
not_called "routes delete"
EXISTS="$lock main-2 203.0.113.80/32 $other_check" LEFT=$lock \
  expect "another check has the name" 2 \
  "ERROR: another check uses this address: $lock*nat-b, run 7. Wait *: gcloud compute routes delete $lock *"
not_called "routes delete"
EXISTS="$lock main-2 203.0.113.80/32 for the office" LEFT=$lock \
  expect "a route that is not from a check has the name" 2 \
  "ERROR: a route that is not from a check is in the way: $lock*"
ROUTE_LATE=0 expect "route is created, but with an error" 2 "ERROR: cannot create the route $lock"
ROUTE_LATE=2 expect "route appears late, during the cleanup" 2 "ERROR: cannot create the route $lock"
ROUTE_LATE=4 LEFT=$lock expect "route appears late, after the cleanup" 2 "$remove"

DELETE_FAILS=late expect "route is removed, but with an error" 0 "OK: *"
DELETE_FAILS=yes LEFT=$lock expect "cleanup fails" 2 "$remove"
printed "OK: the test site sees 203.0.113.2"
printed "MAY STILL BE THERE"
printed "they do not fall back to the other gateway"
printed "$show"

LIST_FAILS="name*" LEFT=$lock expect "cleanup cannot list the routes" 2 "$remove"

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
once "routes delete"
ROUTE_LATE=0 SLOW=look interrupt "Ctrl-C while the cleanup looks" INT looking 2 "ERROR: cannot create the route $lock"
once "filter=name"
SLOW=create interrupt "Ctrl-C while the route is created" INT creating 2 "ERROR: interrupted"
once "routes delete"
printed "Removing the route of this check"

echo "nobody reads the output any more" # as after "| tee" and Ctrl-C. "head" ends before the client starts.
new_case "- stdout"
"$BASH" "$script" "${gateway[@]}" 2>"$STATE/output" | head -n 4 >/dev/null
check_result "${PIPESTATUS[0]}" 0 "OK: *"
printed "Removing the route of this check"
new_case "- stdout and stderr"
POD=breaks "$BASH" "$script" "${gateway[@]}" 2>&1 | head -n 4 >"$STATE/output"
check_result "${PIPESTATUS[0]}" 2 "If this script is killed, *"

new_case "gcloud asks for a password during the cleanup" # python: it needs a terminal
DELETE_FAILS=asks perl -e 'alarm 30; exec @ARGV' \
  python3 -c 'import os, pty, sys; sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))' \
  "$BASH" "$script" "${gateway[@]}" </dev/null 2>&1 | tr -d '\r' >"$STATE/output"
LEFT=$lock check_result "${PIPESTATUS[0]}" 2 "$remove"

POD=hangs LEFT=$lock interrupt "the script is killed, then the next run finds its route" KILL client_pid 137 \
  "If this script is killed, *"
killed=$(sed -n 's/^If this script is killed, remove the route: //p' "$STATE/output")
"$BASH" "$script" nat-b "${gateway[@]:1}" >"$STATE/output" 2>&1
LEFT=$lock check_result $? 2 "ERROR: another check uses this address: $lock*gateway nat-a, run *"
once "routes create"
not_called "routes delete"
eval "$killed"
check_routes ""

# The scenario of a review: without the lock the clients of both checks use both gateways, and the first check says OK.
two_runs "slow create of a second check ends while the first one downloads" nat-b "1 client_pid"
two_runs "two gateways at the same time" nat-b "2 creating"
two_runs "the same gateway twice at the same time" nat-a "2 creating"

# by_hand TITLE LAST_LINE [DESCRIPTION]
# Somebody removes the route while the client runs. DESCRIPTION: and another check creates its own one.
by_hand() {
  new_case "$1"
  POD=waits "$BASH" "$script" "${gateway[@]}" >"$STATE/output" 2>&1 &
  wait_for client_pid
  rm "$STATE/route.$lock"
  [[ -z ${3:-} ]] || add_route "$lock" main 203.0.113.80/32 "$3"
  touch "$STATE/go"
  wait $!
  check_result $? 2 "$2"
  not_called "routes delete"
}
by_hand "the route is removed by hand" "$remove"
LEFT=$lock by_hand "the route is removed by hand, and another check runs" \
  "ERROR: another check uses this address: $lock*gateway nat-b, run 7. *" "$other_check"

((failures == 0)) || { echo "$failures problems"; exit 1; }
echo "all cases passed"
