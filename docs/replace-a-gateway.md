# Replace a gateway

Example: a new image for `nat_b`. The other gateway, `nat_a`, must work and must be large enough for all the traffic.
With more than two gateways the steps are the same: one gateway after the other.

Do it at a quiet time. Connections that are open through `nat_b` break in step 1, and some connections break again in step 3.
With an active gateway and a reserve, start with the reserve: it has no traffic, and you see first if the change is good.

## Three steps, three pull requests

**1. Take the traffic away.** In the block `nat_b` set only `route_enabled = false`.

- Plan: the routes of `nat_b` are deleted, its VM is updated in place.
- After the apply check that the clients work through `nat_a`.
- To go back, set `route_enabled = true` again. The old VM is still there.

**2. Change the VM.** In the block `nat_b` change `image`, the module `version`, `machine_type` or a script. For a new VM without any other change
set `vm_revision` to the date of today.

- Plan: only the VM of `nat_b`. No address, no route.
- After the apply [check the gateway](#check-the-gateway). If something is wrong, correct it with one more pull request: no client uses this VM.

**3. Give the traffic back.** Set `route_enabled = true`.

- Plan: the routes are created, the VM is updated in place.
- After the apply check the traffic on both gateways.

Then do the same for `nat_a`. Do not put step 3 of one gateway and step 1 of the other into one pull request: Terraform does not know that one must
come before the other.

## Check the gateway

A request from the gateway itself proves nothing: it does not go through NAT. Check from a client, for example from a Pod in GKE:

```sh
scripts/check-gateway.sh nat-b --project my-project --zone europe-west1-c --client-tag use-nat
```

The script creates a temporary route for one test address through `nat-b`, starts a Pod, looks which external address the internet sees, and
downloads large files. Then it removes the route and the Pod. The route is called `nat-check-<address>`, so a project can have only one check of an address
at a time. The description of the route names the gateway.

For up to 5 minutes all clients with this tag reach the test address only through `nat-b`. If the gateway does not work, they cannot reach this address at all
until the route is gone. The default is an address of `speed.cloudflare.com`, and Cloudflare can use it for other sites too. Set `--address` if your clients
need it. Do not create another route to the test address while the check runs: the result can then be wrong.

| Result | Meaning |
|---|---|
| `OK` | The internet sees the address of `nat-b`, and all downloads are complete. |
| `FAIL` | The traffic does not get through. The gateway does not work, or the client has no tag and no other way to the internet, or it is slower than 10 Mbit/s. |
| `ERROR` | The check has no answer, for example because the client has no tag and uses another way to the internet, the test site has a limit, or another check uses the address. |

If the output ends with two `gcloud` commands, the script could not remove the route, or it does not know if the route exists. Run the first command now and
again in 5 minutes: it shows only the route of this run. If the route is there, run the second one. A forgotten route is dangerous: when `nat-b` is stopped,
clients cannot reach this address at all, they do not use the other gateway. After Ctrl-C or a closed terminal the script still removes the route. After `kill -9`
it cannot, so it prints the command before it creates the route.

The Pod must run on a node with the client tag, and the script does not choose the node. If not all nodes have the tag, or without Kubernetes, use a VM with the tag:

```sh
scripts/check-gateway.sh nat-b --project my-project --zone europe-west1-c --client-tag use-nat \
  --client "gcloud compute ssh client-1 --project my-project --zone europe-west1-c --tunnel-through-iap -- sh"
```

You need the rights to read the VM, to list, create and delete routes (`compute.routes.*`, `compute.networks.updatePolicy`), and to run a Pod.

## The first two gateways

If VMs already use the client tag, for example because you move from Cloud NAT, or if you use the [policy](../policy), create the gateways with
`route_enabled = false`. Check them, then switch them on one by one. A new VM gets traffic before NAT is ready if its routes exist already.

The precondition in the [example](../examples/two-gateways) is for gateways that already work. Add it after you have switched the gateways on.

## Remove a gateway

Do not delete the module block of a gateway that has routes: Terraform deletes the routes, and then the lock stops the rest. First set `route_enabled = false`,
apply, and then delete the block. If the module created the external address, it is deleted too, and Google can give it to somebody else. The policy refuses
this plan. To keep the address, [take it out of the module](#take-the-external-address-out-of-the-module) first. If nobody needs it, make an exception by hand.

## When something goes wrong

| What you see | What to do |
|---|---|
| The apply says `Deletion Protection is enabled` | Step 1 is missing or it is in the same change as step 2. Take the other change back, apply only `route_enabled = false`, continue with step 2. |
| The apply asks for `allow_stopping_for_update` | Step 1 is missing. Take the change back and start with step 1. |
| The plan says that the VM `is tainted, so must be replaced`, but it has routes | An earlier apply stopped in the middle. Run `terraform untaint 'module.nat_b.google_compute_instance.gateway'` and continue with step 1. Without this, step 1 already tries to delete the locked VM. If the VM does not work, set a new `vm_revision` in step 2. |
| Step 2 deleted the VM and could not create the new one | Correct the value and apply again. For a temporary error, such as no capacity in the zone, run the same apply again. |
| A plan warns that the VM is `TERMINATED` | Somebody stopped it, or Google had no capacity after a new `machine_type`. The module never starts it. Start it by hand, or do step 1 and then set a new `vm_revision`. Do not take the traffic away from the other gateway before that. |
| The VM was deleted by hand | Set `route_enabled = false`: this also creates the VM again. Check it, then set `route_enabled = true`. |
| The gateways lost their routes after a change of `subnetwork`, `network` or `name` | Revert the change. This works if `internal_ip` is set. If it is not set, the VM is still locked with its old address: set `internal_ip` to that address and apply. |
| `Error 409 ... already exists` for the VM | Another resource with `create_before_destroy` depends on the whole module (`depends_on`). Remove that dependency. The old VM is still there. Outputs of the module are safe to use. |

## Take the external address out of the module

The module created the address, and now it is on allow lists. Do not only set `create_external_ip = false`: Google then releases the address, also if the
VM is locked. Add this next to the module, in one pull request:

```hcl
resource "google_compute_address" "nat_b" {
  project = "my-project" # the project of the gateway
  name    = "nat-b-external"
  region  = "europe-west1"
}

moved {
  from = module.nat_b.google_compute_address.external[0]
  to   = google_compute_address.nat_b
}
```

In the block `nat_b` set `create_external_ip = false` and `external_ip = google_compute_address.nat_b.address`. The plan must say
`0 to add, 0 to change, 0 to destroy`.

## Rename a module block

Add a `moved` block from the old to the new name, for example `from = module.nat_b`, `to = module.nat_reserve`. Without it Terraform deletes one
gateway and creates another one. Do not change the input `name`.
