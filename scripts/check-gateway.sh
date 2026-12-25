#!/usr/bin/env bash
# Proves that a gateway VM forwards traffic, before clients use it (route_enabled is still false). This needs a large
# download from a real client: a known driver problem broke only big forwarded packets, and small requests still worked.
# shellcheck disable=SC2329 # shellcheck does not see that the EXIT trap calls functions
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
Usage: check-gateway.sh NAME --project P --zone Z --client-tag TAG [OPTIONS]
  --client-tag TAG   network tag of the clients. The pod must run on a node with it, the script does not choose one.
  --context NAME     kubectl context for the test pod. Default: the current one.
  --namespace NAME   namespace for the test pod. Default: "default".
  --client COMMAND   instead of a pod, for example if not all nodes have the tag: any command that runs a shell script
                     from stdin on a client, as "gcloud compute ssh client-1 --zone Z --tunnel-through-iap -- sh"
  --address IP       IPv4 address of speed.cloudflare.com for the check. Default: the first one from DNS.
Exit code: 0 OK. 1 FAIL, the gateway does not work. 2 ERROR, the check has no answer or could not clean up.
USAGE
  exit 2
}

(($# % 2 == 1)) || usage # NAME and pairs
name=$1 project='' zone='' client_tag='' context='' namespace=default client='' address=''
shift
while (($# > 0)); do
  case $1 in
    --project) project=$2 ;;
    --zone) zone=$2 ;;
    --client-tag) client_tag=$2 ;;
    --context) context=$2 ;;
    --namespace) namespace=$2 ;;
    --client) client=$2 ;;
    --address) address=$2 ;;
    *) usage ;;
  esac
  shift 2
done
[[ $name =~ ^[a-z][-a-z0-9]*$ && -n $project && -n $zone && -n $client_tag ]] || usage

# The name of the route and of the pod. New for every run: a run must not delete the route of another one.
check=$name-check-$RANDOM$RANDOM
delete_route=(gcloud compute routes delete "$check" --project "$project" --quiet)
find_routes() { gcloud compute routes list --project "$project" --filter="$1" --format='value(name)' | paste -sd' ' -; }
kubectl=(kubectl --namespace "$namespace")
[[ -z $context ]] || kubectl+=(--context "$context")

result=$(mktemp)
client_pid='' route='' code=2 text="ERROR: unexpected error, see above"
signals=(INT TERM HUP QUIT PIPE)

# Every run ends here: the EXIT trap cleans up and then prints the text.
finish() { code=$1 text=$2; exit "$code"; }

# Ctrl-C must not stop gcloud: the route could still appear, even after the cleanup. gcloud stops also if the signal is
# ignored, so "set -m" puts it into its own process group: Ctrl-C does not go there.
change_route() (
  trap '' "${signals[@]}"
  set -m
  "$@" </dev/null >/dev/null &
  set +m # before "wait": bash 3.2 would take the terminal away from the shell of the user
  wait $!
)

# Tries again: the API can fail for a moment. After an error of "routes create" the route can still appear, even later.
remove_route() {
  echo "Removing the route $check. Please wait, Ctrl-C does not work now."
  for _ in 1 2 3; do
    change_route "${delete_route[@]}" && return 0 # "return" alone would use the exit code from before the trap
    sleep 3
  done
  [[ $route == created ]] && found=$(find_routes "name=$check") && [[ -z $found ]]
}

cleanup() {
  trap '' "${signals[@]}" # a second Ctrl-C must not stop the cleanup
  set +e
  [[ -z $client_pid ]] || kill "$client_pid" 2>/dev/null
  [[ -z $route ]] || remove_route || code=2 text+="
ERROR: THE ROUTE $check MAY STILL BE THERE OR APPEAR LATER. Clients then reach $address only through $name.
When this VM is stopped or deleted, they cannot reach $address at all: they do not fall back to the other gateway.
Look for the route now and again in 5 minutes. If it is there, remove it:
  gcloud compute routes list --project $project --filter name=$check
  ${delete_route[*]}"
  # Not "run --rm": it keeps the pod when it is killed. "--wait=false": the pod of a lost node is never gone.
  [[ $route != created || -n $client ]] || "${kubectl[@]}" delete pod "$check" --ignore-not-found --now --wait=false
  rm -f "$result"
  echo "$text"
  exit "$code"
}
trap cleanup EXIT
trap 'finish 2 "ERROR: interrupted"' "${signals[@]}"
trap 'exec 2>/dev/null; finish 2 "ERROR: interrupted"' HUP # the terminal is closed: gcloud fails if it cannot write

# The client gets this on stdin. It must work in BusyBox sh. Progress goes to stderr. stdout has only the RESULT line:
# the exit code of kubectl does not always tell that the script failed.
client_script() {
  printf '%s\n' "address=$address" "expected=$external_ip" "gateway=$internal_ip" wait=60 downloads=3 bytes=25000000
  cat <<'SCRIPT'
site=https://speed.cloudflare.com
get() { curl --silent --show-error --noproxy '*' --resolve "speed.cloudflare.com:443:$address" "$@"; }
result() { echo "RESULT $1"; exit 0; }
site_error() { result "ERROR: the test site answers HTTP $1, not a gateway problem (429: too many requests, wait)"; }

main() {
  command -v curl >/dev/null || result "ERROR: the client has no curl"
  end=$(($(date +%s) + wait))
  while :; do
    answer=$(get --max-time 5 --write-out '\ncode=%{http_code}\nclient=%{local_ip}\n' "$site/cdn-cgi/trace" 2>&1)
    code=$(echo "$answer" | sed -n 's/^code=//p')
    ip=$(echo "$answer" | sed -n 's/^ip=//p')
    echo "  HTTP $code, the test site sees ${ip:-nothing}, expected $expected" >&2
    [ "$ip" != "$expected" ] || break
    [ "$(date +%s)" -ge "$end" ] || { sleep 3; continue; } # a new route needs some time
    case $code in
      200) result "ERROR: not through the gateway: the test site sees $ip, not $expected. Is the tag on the VM/node?" ;;
      000) result "FAIL: no connection: $(echo "$answer" | sed -n 's/^curl: //p'). Can the client reach other sites?" ;;
      *) site_error "$code" ;;
    esac
  done
  ! echo "$answer" | grep -qxF "client=$gateway" || result "ERROR: the client is the gateway itself, use another one"

  for n in $(seq "$downloads"); do
    set -- $(get --max-time 20 --output /dev/null --write-out '%{http_code} %{size_download} %{speed_download}' \
      "$site/__down?bytes=$bytes"; echo " $?")
    download="download $n of $downloads has $2 of $bytes bytes, $((${3%.*} / 1000)) kB/s, curl exit code $4"
    echo "  HTTP $1, $download" >&2
    [ "$1 $2 $4" != "200 $bytes 0" ] || continue
    case $1 in 200 | 000) result "FAIL: small requests work, but $download" ;; esac
    site_error "$1"
  done
  result "OK: the test site sees $expected, and $downloads downloads of $bytes bytes are complete"
}
main
SCRIPT
}

# "exec": the background process is then the client itself, and "kill" reaches it.
run_client() {
  [[ -z $client ]] || exec bash -c "$client"
  # Fits the restricted Pod Security Standard. The deadline stops the pod even if this script is killed.
  exec "${kubectl[@]}" run "$check" -i --quiet --restart=Never --image=curlimages/curl:8.24.0 \
    --override-type=strategic --overrides='{"spec": {
      "activeDeadlineSeconds": 240, "automountServiceAccountToken": false,
      "securityContext": {"runAsNonRoot": true, "runAsUser": 100, "seccompProfile": {"type": "RuntimeDefault"}},
      "containers": [{"name": "'"$check"'", "resources": {"requests": {"cpu": "50m", "memory": "32Mi"}},
        "securityContext": {"allowPrivilegeEscalation": false, "capabilities": {"drop": ["ALL"]}}}]
    }}' --command -- sh
}

vm=$(gcloud compute instances describe "$name" --project "$project" --zone "$zone" --format='value[separator="|"](
  status, networkInterfaces[0].networkIP, networkInterfaces[0].accessConfigs[0].natIP, networkInterfaces[0].network
)') || finish 2 "ERROR: cannot read the VM $name"
IFS='|' read -r status internal_ip external_ip network <<<"$vm"
[[ $status == RUNNING ]] || finish 2 "ERROR: the VM $name is $status and not RUNNING. Start it first."
[[ -n $external_ip ]] || finish 2 "ERROR: the VM $name has no external address"

[[ -n $address ]] || address=$(curl -4 --silent --show-error --noproxy '*' --max-time 10 --output /dev/null \
  --write-out '%{remote_ip}' https://speed.cloudflare.com/cdn-cgi/trace) ||
  finish 2 "ERROR: cannot find the address of the test site. Set --address."
[[ $address =~ ^[0-9]+(\.[0-9]+){3}$ ]] || finish 2 "ERROR: $address is not an IPv4 address. The gateway has no IPv6."

# Two routes to the same address would share the traffic.
refuse_other_routes() {
  others=$(find_routes "destRange=$address/32 AND network~/${network##*/}$ AND name!=$check") ||
    finish 2 "ERROR: cannot list the routes of $project"
  [[ -z $others ]] || finish 2 "ERROR: $address has another route: $others. A name with '-check-' is from a check. \
Wait for that check, or if it was killed, remove the route: 'gcloud compute routes delete $others --project $project'. \
For any other name set another --address."
}
refuse_other_routes

echo "Creating the route $check: $address/32 to $name ($internal_ip) for clients with the tag $client_tag."
echo "For up to 5 minutes all of them reach $address only through $name. It must be an address that they do not need."
echo "Client: ${client:-pod $check, namespace $namespace, context: ${context:-current}}"
echo "If this script is killed, remove the route: ${delete_route[*]}"
route=unknown
change_route gcloud compute routes create "$check" --project "$project" --network "$network" \
  --destination-range "$address/32" --next-hop-address "$internal_ip" --tags "$client_tag" \
  --description "Temporary, from check-gateway.sh" --quiet || finish 2 "ERROR: cannot create the route $check"
route=created
sleep 15 # another check that has not seen this route can still be creating its own
refuse_other_routes

run_client < <(client_script) >"$result" &
client_pid=$!
# Do not wait for the end of the client: a pod with a sidecar never ends.
for _ in {1..200}; do
  sleep 1
  ! grep -q '^RESULT ' "$result" || break
  kill -0 "$client_pid" 2>/dev/null || break
done

verdict=$(sed -n 's/^RESULT //p' "$result" | tail -n 1)
case $verdict in
  OK:*) finish 0 "$verdict" ;;
  FAIL:*) finish 1 "$verdict" ;;
esac
finish 2 "${verdict:-ERROR: no result from the client, see its messages above. This says nothing about the gateway.}"
