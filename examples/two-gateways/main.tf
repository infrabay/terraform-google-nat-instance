# Two active gateways in two zones. For one active gateway and a reserve, give nat_b a higher route_priority, for example 900.
#
# Almost every value is written in both blocks on purpose: one pull request changes one gateway.
#
# If VMs already use the client tag, or if you use the policy, set route_enabled = false in both blocks for the first apply and leave
# the precondition out.
# Check both gateways, then switch them on one by one. See docs/replace-a-gateway.md.

terraform {
  required_version = ">= 1.9"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 7.44, < 9.0"
    }
  }
}

provider "google" {
  project = "my-project"
}

module "nat_a" {
  source = "../../" # source = "infrabay/nat-instance/google", version = "0.1.0"

  name         = "nat-a"
  zone         = "europe-west1-b"
  machine_type = "c4a-standard-1"
  image        = "projects/ubuntu-os-cloud/global/images/ubuntu-2604-resolute-arm64-v20261222"

  network     = "projects/my-project/global/networks/main"
  subnetwork  = "projects/my-project/regions/europe-west1/subnetworks/main"
  internal_ip = "10.0.0.2"

  client_tags    = ["use-nat"]
  route_priority = 800
  route_enabled  = true
}

module "nat_b" {
  source = "../../" # source = "infrabay/nat-instance/google", version = "0.1.0"

  name         = "nat-b"
  zone         = "europe-west1-c"
  machine_type = "c4a-standard-1"
  image        = "projects/ubuntu-os-cloud/global/images/ubuntu-2604-resolute-arm64-v20261222"

  network     = "projects/my-project/global/networks/main"
  subnetwork  = "projects/my-project/regions/europe-west1/subnetworks/main"
  internal_ip = "10.0.0.3"

  client_tags    = ["use-nat"]
  route_priority = 800
  route_enabled  = true
}

output "nat_external_ips" {
  description = "Addresses that the internet sees, for allow lists."
  value       = [module.nat_a.external_ip, module.nat_b.external_ip]

  # Keep this check if you copy the example: it stops a plan that takes the traffic away from both gateways.
  precondition {
    condition     = module.nat_a.route_enabled || module.nat_b.route_enabled
    error_message = "No NAT gateway would have routes. Change one gateway at a time."
  }
}
