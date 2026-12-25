#!/usr/bin/env bash
# Proves that a gateway VM forwards traffic, before clients use it again (route_enabled is still false).
# Only a large download from a real client proves it. A known driver problem broke only big forwarded packets: small
# requests, and all requests from the gateway itself, still worked.
# shellcheck disable=SC2329 # shellcheck does not see that the EXIT trap calls functions
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
Usage: check-gateway.sh NAME --project P --zone Z --client-tag TAG [OPTIONS]
  --client-tag TAG   network tag of the clients. The VM or node that runs the check must have it.
  --context NAME     kubectl context for the test pod. Default: the current one.
  --namespace NAME   namespace for the test pod. Default: "default".
  --client COMMAND   instead of a pod: any command that runs a shell script from stdin on a client, for example
                     "gcloud compute ssh client-1 --zone Z --tunnel-through-iap -- sh"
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

route=$name-check
delete_route=(gcloud compute routes delete "$route" --project "$project" --quiet)
find_routes() { gcloud compute routes list --project "$project" --filter="$1" --format='value(name)'; }

pod=$name-check-$$
kubectl=(kubectl --namespace "$namespace")
[[ -z $context ]] || kubectl+=(--context "$context")
# Not "run --rm": it keeps the pod when it is killed. "--wait=false": the pod of a lost node is never gone.
delete_pod=("${kubectl[@]}" delete pod "$pod" --ignore-not-found --now --wait=false)

result=$(mktemp)
client_pid='' route_may_exist='' pod_may_exist=''
code=2 text="ERROR: unexpected error, see above"
signals=(INT TERM HUP QUIT PIPE)

# Every run ends here: the EXIT trap cleans up and then prints the text.
finish() { code=$1 text=$2; exit "$code"; }

# Tries again: the API can fail for a moment. If "routes create" has failed, there may be nothing to delete.
remove_route() {
  local found
  for _ in 1 2 3; do
    "${delete_route[@]}" && return 0 # not only "return": in a trap that is the exit code from before the trap
    sleep 3
  done
  found=$(find_routes "name~^$route$") && [[ -z $found ]]
}

cleanup() {
  trap '' "${signals[@]}" # a second Ctrl-C must not stop the cleanup
  set +e
  [[ -z $client_pid ]] || kill "$client_pid" 2>/dev/null
  if [[ -n $route_may_exist ]]; then
    echo "Removing the route $route. Please wait, Ctrl-C does not work now."
    remove_route || code=2 text+="
ERROR: THE ROUTE $route MAY STILL BE THERE. Clients then reach $address only through $name. Remove it now:
  ${delete_route[*]}"
  fi
  [[ -z $pod_may_exist ]] || "${delete_pod[@]}" # no error if this fails: the pod has a deadline
  rm -f "$result"
  echo "$text"
  exit "$code"
}
trap cleanup EXIT
trap 'finish 2 "ERROR: interrupted"' "${signals[@]}"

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
      200) result "ERROR: not through the gateway: the test site sees $ip and not $expected. Has the client the tag?" ;;
      000) result "FAIL: no connection: $(echo "$answer" | sed -n 's/^curl: //p'). Can the client reach other sites?" ;;
      *) site_error "$code" ;;
    esac
  done
  ! echo "$answer" | grep -qxF "client=$gateway" || result "ERROR: the client is the gateway itself, use another one"

  for n in $(seq "$downloads"); do
    # shellcheck disable=SC2046
    set -- $(get --max-time 20 --output /dev/null --write-out '%{http_code} %{size_download} %{speed_download}' \
      "$site/__down?bytes=$bytes")
    download="download $n of $downloads has $2 of $bytes bytes, $((${3%.*} / 1000)) kB/s"
    echo "  HTTP $1, $download" >&2
    case $1 in
      200 | 000) [ "$2" = "$bytes" ] || result "FAIL: small requests work, but $download" ;;
      *) site_error "$1" ;;
    esac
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
  exec "${kubectl[@]}" run "$pod" -i --quiet --restart=Never --image=curlimages/curl:8.24.0 \
    --override-type=strategic --overrides='{"spec": {
      "activeDeadlineSeconds": 240, "automountServiceAccountToken": false,
      "securityContext": {"runAsNonRoot": true, "runAsUser": 100, "seccompProfile": {"type": "RuntimeDefault"}},
      "containers": [{"name": "'"$pod"'", "resources": {"requests": {"cpu": "50m", "memory": "32Mi"}},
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

# Two routes to the same address would share the traffic, so another check must not use it either.
existing=$(find_routes "name~^$route$ OR destRange=$address/32") || finish 2 "ERROR: cannot list the routes of $project"
[[ -z $existing ]] || finish 2 "ERROR: the route $existing already exists. If a killed check has left it, remove it: \
'gcloud compute routes delete $existing --project $project'. If not, wait for the other check or set another --address."

echo "Creating the route $route: $address/32 to $name ($internal_ip) for clients with the tag $client_tag."
echo "For up to 4 minutes all of them reach $address only through $name. It must be an address that they do not need."
echo "Client: ${client:-pod $pod, namespace $namespace, context: ${context:-current}}"
route_may_exist=yes
# Ctrl-C waits until gcloud is done: after a killed gcloud the route can still appear, and later than the cleanup.
(
  trap '' "${signals[@]}"
  gcloud compute routes create "$route" --project "$project" --network "$network" --destination-range "$address/32" \
    --next-hop-address "$internal_ip" --tags "$client_tag" --description "Temporary, from check-gateway.sh" --quiet
) >/dev/null || finish 2 "ERROR: cannot create the route $route"

[[ -n $client ]] || pod_may_exist=yes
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
  ERROR:*) finish 2 "$verdict" ;;
  *) finish 2 "ERROR: no result from the client, see its messages above. This says nothing about the gateway." ;;
esac
