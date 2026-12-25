# Rules for the plan

`nat_gateway.rego` reads a Terraform plan and refuses changes that would take clients off the internet. The module cannot do this itself, because one
module call does not see the other gateway. Run it with [Conftest](https://www.conftest.dev):

```sh
terraform plan -out=plan.bin
terraform show -json plan.bin > plan.json
conftest test plan.json --policy policy
```

Run it for the pull request, and again for the plan that you really apply: two pull requests can be fine alone and wrong together. The plan must be made with refresh
(the default). Otherwise the rules do not know that somebody has stopped a VM.

It refuses a plan that

- deletes or stops a VM that has routes, or changes its network;
- gives routes to a VM that is new or stopped;
- takes routes away when no other running gateway keeps the same traffic;
- deletes a VM that is still locked, because this apply would fail;
- creates the new VM before the old one is deleted;
- deletes an external address or the firewall rule of a gateway with routes.

It does not see a VM that runs but does not forward traffic. It also refuses some changes that you may want, for example to remove the last gateway.
Make an exception for them by hand.
