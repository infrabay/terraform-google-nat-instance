# Two gateways, as a user of the module has them. run.py sets the version of the provider and the variables.

terraform {
  required_version = ">= 1.9"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 7.44, < 9.0"
    }
  }
}

variable "endpoint" {
  description = "Address of the fake Compute Engine API."
  type        = string
}

variable "a" {
  description = "Inputs of nat_a that differ from the defaults below."
  type        = any
  default     = {}
}

variable "b" {
  description = "Inputs of nat_b that differ from the defaults below."
  type        = any
  default     = {}
}

variable "both" {
  description = "Inputs of both gateways that differ from the defaults below."
  type        = any
  default     = {}
}

variable "precondition" {
  description = "false: a caller that forgot the precondition."
  type        = bool
  default     = true
}

provider "google" {
  project                 = "example-project"
  access_token            = "fake"
  compute_custom_endpoint = var.endpoint
}

locals {
  defaults = {
    project_id            = null
    zone                  = null # below
    network               = "main"
    subnetwork            = "main"
    internal_ip           = null # below
    machine_type          = "c4a-standard-1"
    disk_type             = "hyperdisk-balanced"
    image                 = "projects/ubuntu-os-cloud/global/images/ubuntu-2604-resolute-arm64-v20260101"
    create_external_ip    = true
    external_ip           = null
    client_tags           = ["use-nat"]
    client_source_ranges  = []
    instance_tags         = []
    dest_ranges           = ["0.0.0.0/0"]
    route_priority        = 800
    route_enabled         = true
    deletion_protection   = true
    vm_revision           = ""
    extra_startup_script  = ""
    metadata              = {}
    labels                = {}
    service_account_email = null
  }
  a = merge(local.defaults, { zone = "europe-west1-b", internal_ip = "10.0.0.11" }, var.both, var.a)
  b = merge(local.defaults, { zone = "europe-west1-c", internal_ip = "10.0.0.12" }, var.both, var.b)
}

module "nat_a" {
  source = "../../../"

  name                  = "nat-a"
  project_id            = local.a.project_id
  zone                  = local.a.zone
  network               = local.a.network
  subnetwork            = local.a.subnetwork
  internal_ip           = local.a.internal_ip
  machine_type          = local.a.machine_type
  disk_type             = local.a.disk_type
  image                 = local.a.image
  create_external_ip    = local.a.create_external_ip
  external_ip           = local.a.external_ip
  client_tags           = local.a.client_tags
  client_source_ranges  = local.a.client_source_ranges
  instance_tags         = local.a.instance_tags
  dest_ranges           = local.a.dest_ranges
  route_priority        = local.a.route_priority
  route_enabled         = local.a.route_enabled
  deletion_protection   = local.a.deletion_protection
  vm_revision           = local.a.vm_revision
  extra_startup_script  = local.a.extra_startup_script
  metadata              = local.a.metadata
  labels                = local.a.labels
  service_account_email = local.a.service_account_email
}

module "nat_b" {
  source = "../../../"

  name                  = "nat-b"
  project_id            = local.b.project_id
  zone                  = local.b.zone
  network               = local.b.network
  subnetwork            = local.b.subnetwork
  internal_ip           = local.b.internal_ip
  machine_type          = local.b.machine_type
  disk_type             = local.b.disk_type
  image                 = local.b.image
  create_external_ip    = local.b.create_external_ip
  external_ip           = local.b.external_ip
  client_tags           = local.b.client_tags
  client_source_ranges  = local.b.client_source_ranges
  instance_tags         = local.b.instance_tags
  dest_ranges           = local.b.dest_ranges
  route_priority        = local.b.route_priority
  route_enabled         = local.b.route_enabled
  deletion_protection   = local.b.deletion_protection
  vm_revision           = local.b.vm_revision
  extra_startup_script  = local.b.extra_startup_script
  metadata              = local.b.metadata
  labels                = local.b.labels
  service_account_email = local.b.service_account_email
}

output "external_ips" {
  value = [module.nat_a.external_ip, module.nat_b.external_ip]

  precondition {
    condition     = !var.precondition || module.nat_a.route_enabled || module.nat_b.route_enabled
    error_message = "No NAT gateway would have routes. Change one gateway at a time."
  }

  precondition {
    condition     = length(setsubtract(keys(merge(var.both, var.a, var.b)), keys(local.defaults))) == 0
    error_message = "A test case sets an input that tests/cloud/root/main.tf does not pass to the module."
  }
}
