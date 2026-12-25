# Rules for the plan

`nat_gateway.rego` reads a Terraform plan and refuses changes that would take clients off the internet. The module cannot do this itself, because one
module call does not see the other gateway. Run it with [Conftest](https://www.conftest.dev):

```sh
terraform plan -out=plan.bin
terraform show -json plan.bin > plan.json
conftest test plan.json --policy policy
rm plan.json
```

Both files contain the secrets of your configuration in plain text. Do not commit them and do not keep them longer than you need them.

Run it for the pull request, and again for the plan that you really apply: two pull requests can be fine alone and wrong together. The plan must be made with refresh
(the default). Otherwise the rules do not know that somebody has stopped a VM.

It refuses a plan that

- deletes or stops a VM that has routes, or changes its network;
- gives routes to a VM that is stopped, or that the same plan creates, stops or connects to another network;
- takes routes away when no other running gateway keeps the same traffic;
- closes the firewall of a gateway for clients that its routes still send there, for example with fewer `client_source_ranges`;
- gives the VM of a gateway a client tag of any gateway in the same network, because gateways could then send traffic to each other in a loop;
- deletes a VM that is still locked, because this apply would fail;
- creates the new VM before the old one is deleted;
- deletes an external address of the module.

It looks only at gateways that are calls of this module. Other VMs that forward packets, for example a VPN server, do not count.

It also refuses some changes that you may want: to remove the last gateway or its last client tag, or to cut one source range into smaller ones while the
gateway has routes. Make an exception for them by hand.

It does not see

- a VM that runs but does not forward traffic;
- that the two gateways have different `client_source_ranges`: without the other gateway some clients then have no internet;
- that somebody deleted the firewall rule of a gateway by hand, if the same plan repairs it. Repair it in a change of its own, before you take the traffic
  away from the other gateway.
