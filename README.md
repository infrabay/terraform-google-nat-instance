# NAT gateway on one Compute Engine VM

A Terraform and OpenTofu module for a self-managed NAT gateway in Google Cloud: private VMs and GKE nodes reach the internet
through a VM of your own.

- **One module call is one gateway**: a VM with a static internal and a static external address, a firewall rule and the routes.
- **Two gateways** in one zone or in two zones: both active, or one active and one in reserve.
- **A gateway that carries traffic is locked.** Terraform cannot delete or stop its VM until you take the traffic away.
- **No hidden state.** Every setting is an input, and the plan shows every change.

> **Status: before the first release.** The tests use the real Google provider, but not a real Google Cloud project yet.

## Do you need it?

[Cloud NAT](https://cloud.google.com/nat/docs/overview) is the better choice for most projects: Google runs it, and there is no VM to
replace. It charges for every GiB that it processes. This module makes sense when that charge is much higher than the price of two
VMs, or when you need your own software on the gateway. In return you take over the operation: updates, monitoring and
replacement.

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

For the second gateway add a second module block. Both have the same `route_priority`: both are active and share the traffic. The second
one has a higher number: it is the reserve. Do not use `for_each` or shared values for settings that replace or stop a VM: one change
would then hit both gateways.

Examples: [two gateways](examples/two-gateways), [one gateway](examples/single-gateway).

Clients without an external address need only the tag. The image must be a standard Ubuntu server image; the minimal image has no
`iptables`. The network driver workaround in the [startup script](templates/startup.sh.tftpl) is for the `gve` driver of Ubuntu.

## Change a gateway

| Change | What happens |
|---|---|
| `image`, `zone`, `disk_type`, `extra_startup_script`, `vm_revision`, a new startup script in a module version | new VM with the same addresses |
| `machine_type`, `service_account_email` | the same VM is stopped and started |
| `external_ip` | changed on the running VM, all open connections break |
| `labels`, `metadata`, `instance_tags` | changed on the running VM |
| `route_priority`, `client_tags`, `dest_ranges` | routes are deleted and created again, clients have no route for some seconds |
| `create_external_ip` | the external address is released, see [Take the external address out of the module](docs/replace-a-gateway.md#take-the-external-address-out-of-the-module) |
| `name`, `network`, `subnetwork`, `internal_ip`, another region | **do not change them**, create a new gateway |

The first three rows need three pull requests: take the traffic away (`route_enabled = false`), change the VM and check it, give the traffic
back. The steps are in [Replace a gateway](docs/replace-a-gateway.md). For the next two rows change one gateway at a time.

## What it does not do

- **No automatic failover for a VM that runs but does not work.** Google Cloud ignores a route only when its VM is stopped or deleted. If the host
  fails, this takes up to 90 seconds. If the VM runs but does not forward, clients lose this traffic until you stop the VM. Monitor real traffic through
  each gateway, not only the state of the VM.
- **No repair.** A deleted VM comes back with the next apply, a stopped VM only when you start it. Every plan warns about a stopped VM.
- **Open connections break when a client changes the gateway**, because each gateway has its own external address. New connections work.
- **The lock protects the VM, not the routes and not the external address.** For example, new `client_tags` in both blocks take the routes of both
  gateways away in one apply. The [policy](policy) finds this in the plan. Use it if you have two gateways in production.
- One external address has at most about 64,000 connections at the same time to one address and port on the internet.
- Traffic between zones [costs money](https://cloud.google.com/vpc/network-pricing). Put the gateways in the zone of the clients if you can.
- No Shared VPC, IPv6 or other operating systems yet.

## Things to know

- **GKE.** Use the network tag of the nodes as `client_tags`. If the cluster does not translate Pod addresses to node addresses (`disableDefaultSnat`),
  add the Pod range to `client_source_ranges`.
- **Google APIs** go through the gateway too, because the route covers all addresses. To keep that traffic away from the VM, use
  [Private Google Access](https://cloud.google.com/vpc/docs/configure-private-google-access) with its own routes.
- **Allow lists.** If other companies allow your external address, reserve it outside of the module and set `external_ip` and
  `create_external_ip = false`. The module can then never release it. How to take an address out of the module later:
  [Replace a gateway](docs/replace-a-gateway.md#take-the-external-address-out-of-the-module).
- **Your own software** (metrics, logs, a proxy) goes into `extra_startup_script`. It runs after NAT is ready. An error in it does not stop
  NAT, but it runs as root and can break the machine.
- **Kernel settings**: write a file to `/etc/sysctl.d/` in `extra_startup_script` and load it with `sysctl -p <file>`.

## Thanks

The startup script comes from [AspiraLimited/terraform-google-nat-gateway](https://github.com/AspiraLimited/terraform-google-nat-gateway),
a fork of [GoogleCloudPlatform/terraform-google-nat-gateway](https://github.com/GoogleCloudPlatform/terraform-google-nat-gateway).

## License

[Apache License 2.0](LICENSE)
