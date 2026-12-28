# Rules for the plan

`nat_gateway.rego` reads a Terraform plan and refuses changes that would take clients off the internet. The module cannot do this itself, because one
module call does not see the other gateways. Run it with [Conftest](https://www.conftest.dev):

```sh
terraform plan -out=plan.bin
terraform show -json plan.bin > plan.json
conftest test plan.json --policy policy
rm plan.json # after the apply also plan.bin
```

Both files contain the secrets of your configuration in plain text. Do not commit them.

Run it for the pull request, and again for the plan that you really apply: two pull requests can be fine alone and wrong together. The plan must be made with refresh
(the default). Otherwise the rules do not know that somebody has stopped a VM.

It refuses a plan that

- deletes or stops a VM that has routes, or changes its network;
- gives routes to a VM that is stopped, or that the same plan creates, stops or connects to another network;
- takes routes away when no other running gateway keeps the same traffic, or when the same plan changes the firewall rules of that gateway;
- closes the firewall of a gateway for clients that its routes still send there, for example with fewer `client_source_ranges`;
- gives the VM of a gateway a client tag of any gateway in the same network, because gateways could then send traffic to each other in a loop;
- deletes a VM that is still locked, because this apply would fail;
- creates the new VM before the old one is deleted;
- deletes an external address of the module;
- has network tags of a gateway that are not known before the apply.

A gateway is a module call with a VM named `gateway` and an address named `internal`, as in this module. Other VMs that forward packets, for example a VPN
server, do not count. If another module has both names, the rules check it like a gateway, but it can keep the traffic of a gateway only if its firewall
lets in the same client tags.

It also refuses some changes that can be fine. Look at the plan and make an exception by hand

- to remove the last gateway, or its last client tag;
- to remove a gateway with an external address that the module created, if nobody needs the address any more;
- to remove a source range that no client uses any more, or to cut a range into smaller ones, while the gateway has routes;
- to change or drain a gateway when the others have a larger range in `dest_ranges` and not exactly the same one.

It does not see

- a VM that runs but does not forward traffic;
- whether the gateways that stay are large enough for all the traffic. With three gateways it allows a plan that takes two of them away;
- different `client_source_ranges` on the gateways. If all are active, clients in a range that only one gateway lets in lose the connections that go to
  the others. If one is a reserve, they lose all of them when it takes over;
- different `dest_ranges` on the gateways. See [Usage](../README.md#usage).
