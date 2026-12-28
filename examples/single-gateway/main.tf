# One gateway for a test environment. Without the lock a change replaces the VM in one apply, and clients have no NAT until the new VM is ready.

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

module "nat" {
  source = "../../" # source = "infrabay/nat-instance/google", version = "0.1.0"

  name         = "nat"
  zone         = "europe-west1-b"
  machine_type = "e2-small"
  image        = "projects/ubuntu-os-cloud/global/images/family/ubuntu-2604-lts-amd64"

  network    = "projects/my-project/global/networks/main"
  subnetwork = "projects/my-project/regions/europe-west1/subnetworks/main"

  client_tags         = ["use-nat"]
  deletion_protection = false
}

output "nat_external_ip" {
  description = "Address that the internet sees."
  value       = module.nat.external_ip
}
