# Replace a gateway

Example: a new image for `nat_b`. The other gateway, `nat_a`, must work and must be large enough for all the traffic.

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
downloads large files. Then it removes the route and the Pod. During the check all clients with this tag reach the test address only through `nat-b`.
Use an address that they do not need (`--address`). The Pod must run on a node with the client tag.

The last line is `OK`, `FAIL` (the gateway does not work) or `ERROR` (the check has no answer, for example because the test site has a limit).

Without Kubernetes use a VM with the client tag:

```sh
scripts/check-gateway.sh nat-b --project my-project --zone europe-west1-c --client-tag use-nat \
  --client "gcloud compute ssh client-1 --project my-project --zone europe-west1-c --tunnel-through-iap -- sh"
```

You need the rights to read the VM and to create and delete routes.

## The first two gateways

If VMs already use the client tag, for example because you move from Cloud NAT, create the gateways with `route_enabled = false`. Check them, then
switch them on one by one. A new VM gets traffic before NAT is ready if its routes exist already.

The precondition in the [example](../examples/two-gateways) and the [policy](../policy) are for gateways that already work. Add the precondition after
you have switched the gateways on. The policy refuses to create a VM together with its routes, also the first time.

## When something goes wrong

| What you see | What to do |
|---|---|
| The apply says `Deletion Protection is enabled` or asks for `allow_stopping_for_update` | Step 1 is missing or it is in the same change as step 2. Take the other change back, apply only `route_enabled = false`, continue with step 2. |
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
  name   = "nat-b-external"
  region = "europe-west1"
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
