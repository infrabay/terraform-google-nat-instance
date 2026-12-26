# NAT gateway on one Compute Engine VM

A Terraform and OpenTofu module for a self-managed NAT gateway in Google Cloud: private VMs and GKE nodes reach the internet
through a VM of your own.

- **One module call is one gateway**: a VM with a static internal and a static external address, its firewall rules and its routes.
- **Two or more gateways** in one zone or in different zones: all active, or some active and some in reserve.
- **A gateway that carries traffic is locked.** Terraform cannot delete or stop its VM until you take the traffic away.
- **No hidden state.** Every setting is an input, and the plan shows every change.

> **Status: before the first release.** The tests use the real Google provider, but not a real Google Cloud project yet.

## Do you need it?

[Cloud NAT](https://cloud.google.com/nat/docs/overview) is the better choice for most projects: Google runs it, and there is no VM to
replace. It charges for every GiB that it processes. This module makes sense when that charge is much higher than the price of two
VMs, or when you need your own software on the gateway. In return you take over the operation: updates, monitoring and
replacement.

One example: Ubuntu images install security updates by themselves, but do not restart. A new kernel starts to work at the next restart of the VM,
also after an unplanned one, and it can come to all gateways at the same time.

## Usage

```hcl
module "nat_a" {
  source  = "infrabay/nat-instance/google"
  version = "0.1.0"

  name         = "nat-a"
  zone         = "europe-west1-b"
  machine_type = "c4a-standard-1"
  image        = "projects/ubuntu-os-cloud/global/images/ubuntu-2604-resolute-arm64-v20261222"

  network     = "projects/my-project/global/networks/main"
  subnetwork  = "projects/my-project/regions/europe-west1/subnetworks/main"
  internal_ip = "10.0.0.2"

  # VMs and GKE nodes with this network tag use the gateway
  client_tags = ["use-nat"]
}
```

If VMs already use the tag, or if you use the [policy](policy), first create the gateway with `route_enabled = false` and check it:
[The first two gateways](docs/replace-a-gateway.md#the-first-two-gateways).

Add one more module block for each additional gateway. Gateways with the same `route_priority` are all active and share the traffic. A gateway with a higher
number is a reserve. All numbers must be lower than 1000: the default route of the network to the internet has 1000 and wins
against all higher numbers. Do not use `for_each` or shared values for settings that replace or stop a VM: one change
would then hit all gateways.

Give all gateways the same `client_tags`, `client_source_ranges` and `dest_ranges`. If only one gateway has a small range such as `198.51.100.0/24`, the others
do not take over: Google Cloud uses the most specific route also when its VM is stopped, and drops the traffic. Never give a gateway a tag of its
clients (`instance_tags`).

The number of gateways has no limit in the module. While one gateway is away, the others must be large enough for all the traffic. Every gateway needs one route
for each range in `dest_ranges`, and Google Cloud has a [quota](https://cloud.google.com/vpc/docs/quota) for the static routes of a network.

Examples: [two gateways](examples/two-gateways), [one gateway](examples/single-gateway).

A client needs only the tag. Give the tag only to VMs without an external address: other VMs would send their answers to the internet through the
gateway too, and connections to their own address would break. The network needs its default route to the internet, because the gateways use it.

The image must be a standard Ubuntu server image; the minimal image has no
`iptables`. The network driver workaround in the [startup script](templates/startup.sh.tftpl) is for the `gve` driver of Ubuntu.

## Change a gateway

| Change | What happens |
|---|---|
| `image`, `zone`, `disk_type`, `extra_startup_script`, `vm_revision`, a new startup script in a module version | new VM with the same addresses |
| `machine_type`, `service_account_email` | the same VM is stopped and started |
| `external_ip` | changed on the running VM, all open connections break |
| fewer `client_source_ranges` | the firewall no longer lets these clients in |
| `route_priority`, `client_tags`, `dest_ranges` | routes are deleted and created again, clients have no route to this gateway for some seconds |
| `labels`, `metadata`, `instance_tags`, more `client_source_ranges` | changed on the running VM |
| `create_external_ip` | the external address is released, see [Take the external address out of the module](docs/replace-a-gateway.md#take-the-external-address-out-of-the-module) |
| `name`, `network`, `subnetwork`, `internal_ip`, another region | **do not change them**, create a new gateway |

The first four rows need three pull requests: take the traffic away (`route_enabled = false`), change the gateway and check it, give the traffic
back. The steps are in [Replace a gateway](docs/replace-a-gateway.md). A source range that no client uses any more needs only one, but the policy
asks for an exception. For the next two rows change one gateway at a time.

The documents, the policy and the check script are in the repository of the module. Terraform also downloads them to `.terraform/modules/<name>/`.

## What it does not do

- **No automatic failover for a VM that does not work.** Google Cloud ignores a route only when its VM is stopped or deleted. If the VM runs but does
  not forward, clients lose the traffic of this gateway until you stop the VM. If the host fails, Google restarts the same VM, up to 90 seconds after
  it has noticed the failure. Expect that the traffic of this gateway is lost until the VM has started again.
  Monitor real traffic through each gateway, not only the state of the VM.
- **No repair.** A deleted VM comes back with the next apply, a stopped VM only when you start it. Every plan warns about a stopped VM.
- **Open connections break when a client changes the gateway**, because each gateway has its own external address. New connections work.
  When you add a gateway or take one away, Google Cloud [divides the connections again](https://cloud.google.com/vpc/docs/routes): connections through the
  other gateways can break too.
- **The lock protects the VM, not the routes and not the external address.** For example, new `client_tags` in all blocks take the routes of all
  gateways away in one apply. The [policy](policy) finds this in the plan. Use it if you have two or more gateways in production.
- One external address has at most about 64,000 connections at the same time to one address and port on the internet.
- Traffic between zones [costs money](https://cloud.google.com/vpc/network-pricing). Put the gateways in the zone of the clients if you can.
- No Shared VPC, IPv6 or other operating systems yet.

## Things to know

- **GKE.** Use the network tag of the nodes as `client_tags`. If Pods keep their own address for the internet, for example with `disableDefaultSnat`,
  add the Pod range to `client_source_ranges`.
- **Google APIs** go through the gateway too, because the route covers all addresses. To keep that traffic away from the VM, use
  [Private Google Access](https://cloud.google.com/vpc/docs/configure-private-google-access) with its own routes.
- **Allow lists.** If other companies allow your external addresses, they need the address of every gateway. Reserve each one outside of the module and set `external_ip` and
  `create_external_ip = false`. The module can then never release it. It must be in the project and in the region of the gateway, and in the network tier of
  the project (Premium by default). How to take an address out of the module later:
  [Replace a gateway](docs/replace-a-gateway.md#take-the-external-address-out-of-the-module).
- **Your own software** (metrics, logs, a proxy) goes into `extra_startup_script`. It runs after NAT is ready. An error in it does not stop
  NAT, but it runs as root and can break the machine.
- **Kernel settings**: write a file to `/etc/sysctl.d/` in `extra_startup_script` and load it with `sysctl -p <file>`.

## Thanks

The startup script comes from [AspiraLimited/terraform-google-nat-gateway](https://github.com/AspiraLimited/terraform-google-nat-gateway),
a fork of [GoogleCloudPlatform/terraform-google-nat-gateway](https://github.com/GoogleCloudPlatform/terraform-google-nat-gateway).

## License

[Apache License 2.0](LICENSE)
