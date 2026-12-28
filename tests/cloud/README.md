# Tests with the real Google provider and a fake cloud

`tests/gateway.tftest.hcl` uses a mock provider. A mock does not know which change replaces a VM, and it has no apply
that fails halfway. These tests use the real `hashicorp/google` provider. It talks to a small fake of the
Compute Engine API on `127.0.0.1`, so there are no credentials, no project and no costs.
Wrong inputs (`validation` blocks) are tested in `tests/gateway.tftest.hcl`, not here.

| File | What it is |
|---|---|
| `cases.py` | The cases: change something, then compare |
| `root/main.tf` | A root module with two gateways, `nat_a` and `nat_b` |
| `fake_gce.py` | The fake API. It keeps the resources in memory and writes down every write request |
| `run.py` | Starts everything and compares the results |

## Run

You need Python 3.9 or newer, Terraform or OpenTofu, and `conftest` or Docker for the policy.

```bash
python3 tests/cloud/run.py                                # all cases, about a minute
python3 tests/cloud/run.py --cli tofu --provider 7.46.2   # --cli can also be a path
python3 tests/cloud/run.py --case no_change               # one case, can be repeated
python3 tests/cloud/run.py --no-policy                    # without policy/nat_gateway.rego
```

The first run downloads the provider to `tests/cloud/.work/providers`. The exit code is 1 if a case fails.
A failed case shows the difference and its directory with all plans and outputs (`step-1-plan.txt`, ...).
Two runs with the same `--cli` and `--provider` use the same directory: do not start them at the same time.

## Add a case

Write a function in `cases.py`:

```python
@case("drained")
def bigger_machine_type(t):
    t.apply(
        {VM_B: "update"},
        b=DRAINED | {"machine_type": "c4a-standard-2"},
        requests=["stop instances/nat-b", "setMachineType instances/nat-b", "start instances/nat-b"],
    )
```

- `@case` names the start: `empty`, `live` (both gateways have routes) or `drained` (`nat_b` has `route_enabled = false`).
- `t.plan(...)` and `t.apply(...)` compare the changes of the plan and the messages of the policy. No `policy=` means
  that the policy must allow the plan. `apply` can also compare the write requests and their order.
- `a`, `b` and `both` are inputs of the module. Give all of them in every step: a missing one has its default again.
  A new input of the module must be added to `root/main.tf` first.
- `error="..."` is for a step that must fail. `t.expect_cloud(...)` compares what exists after it,
  `t.expect_fields(...)` compares fields of one resource.
- `t.cloud` is the fake: stop or delete a VM by hand, let the next request of one kind fail, and more.

Start with `t.plan({})`, run the case, and check that the difference is what you expect.
If the provider sends a request that the fake does not know, the error says which one. Add it to `fake_gce.py`.

## What this cannot prove

- That Google Cloud answers like the fake. It checks which addresses are free or reserved, the network of a subnetwork,
  the lock, and which changes need a stopped VM. Quotas, permissions, slow operations and all other checks are missing:
  a machine type or an image with a wrong name works here.
- What happens when Terraform deletes an address that a VM still uses. Google documents for
  [internal](https://docs.cloud.google.com/vpc/docs/reserve-static-internal-ip-address) and for
  [external](https://docs.cloud.google.com/vpc/docs/reserve-static-external-ip-address) addresses that the API allows it and
  that the VM keeps the address. The fake refuses it, until a test in a real project shows the answer. The refusal hides
  problems: it stops a wrong change early, and without it the same change goes on and the address is lost. Cases that end
  with `_if_used_addresses_can_be_deleted` show this: they set `t.cloud.refuse_delete_of_used_address = False`.
- That packets flow. "Running" is only a word here: no VM boots, and the startup script never runs.
- How long NAT is down. Only the order of the requests is real, not their time.
