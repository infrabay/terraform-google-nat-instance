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

result=$(mktemp) run=$RANDOM$RANDOM client_pid='' created='' code=2 text="ERROR: unexpected error, see above"
signals=(INT TERM HUP QUIT PIPE)
pod=$name-check-$run
description="Temporary, from check-gateway.sh, gateway $name, run $run" # says which run is the owner of the route
routes() { no_ctrl_c gcloud compute routes list --project "$project" --filter="$1" --format='value(name,description)'; }
kubectl=(kubectl --namespace "$namespace")
[[ -z $context ]] || kubectl+=(--context "$context")

# Every run ends here: the EXIT trap cleans up and then prints the text.
finish() { code=$1 text=$2; exit "$code"; }

# The text for a route of somebody else. $1: its name, a tab, its description.
other_route() {
  case $1 in
    *"from check-gateway.sh"*) echo "ERROR: another check uses this address: $1. Wait 5 minutes and try again. If you \
then see the same run number, the check was killed. Then remove the route: \
gcloud compute routes delete ${1%%$'\t'*} --project $project" ;;
    *) echo "ERROR: a route that is not from a check is in the way: $1. Set another --address." ;;
  esac
}

# Ctrl-C must not stop gcloud: the route could still appear, even after the cleanup. gcloud stops also if the signal is
# ignored, so "set -m" puts it into its own process group: Ctrl-C does not go there.
no_ctrl_c() (
  trap '' "${signals[@]}" TTIN TTOU # the last two: gcloud must fail and not stop for ever if it asks for a password
  set -m
  "$@" </dev/null &
  set +m # before "wait": bash 3.2 would take the terminal away from the shell of the user
  wait $!
)

# Reads the owner before every delete, even if we created the route: somebody can remove it by hand, and then another
# check can use the name. Tries again: the API can fail for a moment, and after an error the route can appear late.
remove_route() {
  # "( )": if the terminal is closed, bash 3.2 keeps the text and adds it to the next "$(...)", here to the owner.
  (echo "Removing the route of this check. Please wait, Ctrl-C does not work now." >&2)
  for _ in 1 2 3 4; do
    found=$(routes "name~^$route$") && case $found in # not "name=": gcloud would also find NAME-2
      *"$description") created=yes; no_ctrl_c "${delete_route[@]}" && return ;;
      '') [[ $created != yes ]] || return ;; # the last delete worked, but gcloud returned an error
      *) code=2 text+=$'\n'$(other_route "$found"); return ;;
    esac
    sleep 3
  done
  code=2 text+="
ERROR: THE ROUTE $route MAY STILL BE THERE OR APPEAR LATER. Clients then reach $address only through $name.
When this VM is stopped or deleted, they cannot reach $address at all: they do not fall back to the other gateway.
If gcloud said above that it refused to create the route (permission, quota, wrong value), there is no route.
Look for the route now and again in 5 minutes. If it is there, remove it:
  gcloud compute routes list --project $project --filter description~$run
  ${delete_route[*]}"
}

cleanup() {
  trap '' "${signals[@]}" # a second Ctrl-C must not stop the cleanup
  set +e
  [[ -z $client_pid ]] || kill "$client_pid" 2>/dev/null
  [[ -z $created ]] || remove_route
  # Not "run --rm": it keeps the pod when it is killed. "--wait=false": the pod of a lost node is never gone.
  [[ -z $client_pid || -n $client ]] || "${kubectl[@]}" delete pod "$pod" --ignore-not-found --now --wait=false
  rm -f "$result"
  (echo "$text") 2>/dev/null || echo "$text" >&2 # after "| tee" and Ctrl-C nobody reads stdout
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
    error=$(echo "$answer" | grep ^curl) &&
      result "FAIL: no connection: $error. Broken gateway, or no tag on the VM/node?"
    [ "$code" = 200 ] || site_error "$code"
    result "ERROR: not through the gateway: the test site sees $ip, not $expected. Is the tag on the VM/node?"
  done
  ! echo "$answer" | grep -qxF "client=$gateway" || result "ERROR: the client is the gateway itself, use another one"

  for n in $(seq "$downloads"); do
    set -- $(get --max-time 20 --output /dev/null --write-out '%{http_code} %{size_download} %{speed_download}' \
      "$site/__down?bytes=$bytes"; echo " $?")
    download="download $n of $downloads has $2 of $bytes bytes, $((${3%.*} / 1000)) kB/s, curl exit code $4"
    [ "$4" != 28 ] || download="$download (more than 20 s: a client slower than 10 Mbit/s is also possible)"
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

# Other routes to this address would share the traffic. The message is about the first one.
other=$(routes "destRange=$address/32 AND network~/${network##*/}$") || finish 2 "ERROR: cannot list the routes"
other=${other%%$'\n'*}
[[ -z $other ]] || finish 2 "$(other_route "$other")"

# The name is a lock: a project can have it only once. So there are never two checks of the same address.
route=nat-check-${address//./-}
delete_route=(gcloud compute routes delete "$route" --project "$project" --quiet)
echo "Creating the route $route: $address/32 to $name ($internal_ip) for clients with the tag $client_tag."
echo "For up to 5 minutes all of them reach $address only through $name. It must be an address that they do not need."
echo "Client: ${client:-pod $pod, namespace $namespace, context: ${context:-current}}"
echo "If this script is killed, remove the route: ${delete_route[*]}"
created=unknown # "yes" only when the cleanup sees our route: without it the result proves nothing
no_ctrl_c gcloud compute routes create "$route" --project "$project" --network "$network" \
  --destination-range "$address/32" --next-hop-address "$internal_ip" --tags "$client_tag" \
  --description "$description" --quiet --format=none || finish 2 "ERROR: cannot create the route $route"

run_client < <(client_script) >"$result" &
client_pid=$!
# Do not wait for the end of the client: a pod with a sidecar never ends.
for _ in {1..200}; do
  sleep 1
  if grep -q '^RESULT ' "$result" || ! kill -0 "$client_pid" 2>/dev/null; then break; fi
done

verdict=$(sed -n 's/^RESULT //p' "$result" | tail -n 1)
[[ $verdict != OK:* ]] || finish 0 "$verdict"
[[ $verdict != FAIL:* ]] || finish 1 "$verdict"
finish 2 "${verdict:-ERROR: no result from the client, see its messages above. This says nothing about the gateway.}"
