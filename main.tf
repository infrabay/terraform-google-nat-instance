# One module call is one NAT gateway: two addresses, one VM, its firewall rules and its routes.
# There is no hidden state: every setting comes from the inputs, and the plan shows every change.

locals {
  region      = join("-", slice(split("-", var.zone), 0, 2))
  external_ip = var.create_external_ip ? google_compute_address.external[0].address : var.external_ip
  locked      = var.route_enabled && var.deletion_protection
}

resource "google_compute_address" "internal" {
  project      = var.project_id
  name         = "${var.name}-internal"
  region       = local.region
  address_type = "INTERNAL"
  subnetwork   = var.subnetwork
  address      = var.internal_ip
}

resource "google_compute_address" "external" {
  count = var.create_external_ip ? 1 : 0

  project = var.project_id
  name    = "${var.name}-external"
  region  = local.region
}

resource "google_compute_instance" "gateway" {
  project        = var.project_id
  name           = var.name
  zone           = var.zone
  machine_type   = var.machine_type
  can_ip_forward = true
  tags           = concat([var.name], var.instance_tags)
  labels         = var.labels
  metadata       = var.metadata

  # A changed script replaces the VM. metadata["startup-script"] would only wait for the next, unplanned reboot.
  metadata_startup_script = templatefile("${path.module}/templates/startup.sh.tftpl", {
    vm_revision          = var.vm_revision
    extra_startup_script = var.extra_startup_script
  })

  # A gateway with routes carries traffic: its VM must not be deleted or stopped.
  # A delete needs an earlier apply with route_enabled = false, because the provider reads this flag from the state.
  deletion_protection       = local.locked
  allow_stopping_for_update = !local.locked

  boot_disk {
    initialize_params {
      image = var.image
      type  = var.disk_type
    }
  }

  # Both, so that Google Cloud refuses a subnetwork of another network. The routes would not reach the VM.
  network_interface {
    network    = var.network
    subnetwork = var.subnetwork
    network_ip = google_compute_address.internal.address

    access_config {
      nat_ip = local.external_ip
    }
  }

  # How long Google waits before it restarts the VM of a failed host. 90 s is the minimum, the default is 330 s.
  scheduling {
    host_error_timeout_seconds = 90
  }

  dynamic "service_account" {
    for_each = var.service_account_email[*]
    content {
      email  = service_account.value
      scopes = ["cloud-platform"]
    }
  }
}

resource "google_compute_firewall" "clients" {
  project     = var.project_id
  name        = "${var.name}-clients"
  network     = var.network
  source_tags = var.client_tags
  target_tags = [var.name]

  allow {
    protocol = "all"
  }
}

# A rule of its own: the provider does not send an empty source_ranges, so a removed range would stay open.
resource "google_compute_firewall" "client_ranges" {
  count = length(var.client_source_ranges) > 0 ? 1 : 0

  project       = var.project_id
  name          = "${var.name}-client-ranges"
  network       = var.network
  source_ranges = var.client_source_ranges
  target_tags   = [var.name]

  allow {
    protocol = "all"
  }
}

resource "google_compute_route" "clients" {
  for_each = var.route_enabled ? toset(var.dest_ranges) : toset([])

  project    = var.project_id
  name       = "${var.name}-${replace(each.value, "/[./]/", "-")}"
  network    = var.network
  dest_range = each.value
  priority   = var.route_priority
  tags       = var.client_tags

  next_hop_ip = google_compute_address.internal.address

  # Terraform deletes routes before it deletes or stops the VM, and creates them after it.
  depends_on = [google_compute_instance.gateway, google_compute_firewall.clients, google_compute_firewall.client_ranges]
}

# A warning in every plan. The module does not start a VM that somebody has stopped.
check "vm_is_running" {
  assert {
    condition     = google_compute_instance.gateway.current_status == "RUNNING"
    error_message = "${var.name}: the VM is ${google_compute_instance.gateway.current_status}, so this gateway carries no traffic. Start it by hand. For a new VM first apply route_enabled = false."
  }
}
