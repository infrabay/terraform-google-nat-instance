# Wiring and inputs, without a cloud. A mock ignores "forces replacement": see tests/cloud for the real provider.
mock_provider "google" {
  mock_resource "google_compute_instance" {
    defaults = { current_status = "RUNNING" }
  }
}

variables {
  name               = "nat-b"
  zone               = "europe-west1-c"
  network            = "main"
  subnetwork         = "main"
  machine_type       = "c4a-standard-1"
  image              = "img-1"
  internal_ip        = "10.0.0.3"
  external_ip        = "203.0.113.3"
  create_external_ip = false
  client_tags        = ["use-nat"]
  dest_ranges        = ["0.0.0.0/0", "192.0.2.0/24"]
}

run "gateway_with_routes_is_locked" {
  assert {
    condition     = google_compute_instance.gateway.deletion_protection && !google_compute_instance.gateway.allow_stopping_for_update
    error_message = "a VM with routes must not be deleted or stopped"
  }
  assert {
    condition     = [for r in google_compute_route.clients : "${r.name} ${r.next_hop_ip}"] == ["nat-b-0-0-0-0-0 10.0.0.3", "nat-b-192-0-2-0-24 10.0.0.3"]
    error_message = "wrong routes"
  }
  assert {
    condition     = google_compute_address.internal.region == "europe-west1" && google_compute_instance.gateway.network_interface[0].network_ip == "10.0.0.3" && google_compute_instance.gateway.network_interface[0].access_config[0].nat_ip == "203.0.113.3"
    error_message = "the VM does not use the reserved addresses"
  }
  assert {
    condition     = output.internal_ip == "10.0.0.3" && output.external_ip == "203.0.113.3" && contains(google_compute_instance.gateway.tags, output.network_tag)
    error_message = "wrong outputs"
  }
}

run "drained_gateway_is_unlocked" {
  variables {
    route_enabled = false
  }
  assert {
    condition     = length(google_compute_route.clients) == 0 && !google_compute_instance.gateway.deletion_protection && google_compute_instance.gateway.allow_stopping_for_update
    error_message = "route_enabled = false must remove the routes and unlock the VM"
  }
}

run "revision_and_extra_script_are_in_the_script" {
  command = plan
  variables {
    vm_revision          = "2026-12-25"
    extra_startup_script = "echo extra"
  }
  assert {
    condition     = strcontains(google_compute_instance.gateway.metadata_startup_script, "# vm_revision: 2026-12-25\n") && strcontains(google_compute_instance.gateway.metadata_startup_script, "\necho extra\n")
    error_message = "the script must change with vm_revision"
  }
}

run "gateway_is_not_its_own_client" {
  command = plan
  variables {
    instance_tags = ["use-nat"]
  }
  expect_failures = [var.instance_tags]
}

run "new_external_address_by_default" {
  command = plan
  variables {
    external_ip        = null
    create_external_ip = true
  }
  assert {
    condition     = length(google_compute_address.external) == 1
    error_message = "the module must reserve an external address"
  }
}

run "unlocked_on_request" {
  command = plan
  variables {
    deletion_protection = false
  }
  assert {
    condition     = !google_compute_instance.gateway.deletion_protection && google_compute_instance.gateway.allow_stopping_for_update && length(google_compute_route.clients) == 2
    error_message = "deletion_protection = false must unlock a VM with routes"
  }
}

run "firewall_is_never_open_for_everybody" {
  command = plan
  variables {
    client_tags = []
  }
  expect_failures = [var.client_tags]
}

run "one_external_address" {
  command = plan
  variables {
    create_external_ip = true
  }
  expect_failures = [var.external_ip]
}

run "no_external_address" {
  command = plan
  variables {
    external_ip = null
  }
  expect_failures = [var.external_ip]
}

run "empty_external_address" {
  command = plan
  variables {
    external_ip = ""
  }
  expect_failures = [var.external_ip]
}

run "default_route_of_the_network_would_win" {
  command = plan
  variables {
    route_priority = 1000
  }
  expect_failures = [var.route_priority]
}

run "startup_script_belongs_to_the_module" {
  command = plan
  variables {
    metadata = { startup-script = "echo" }
  }
  expect_failures = [var.metadata]
}

run "cloud_init_does_not_change_a_running_vm" {
  command = plan
  variables {
    metadata = { user-data = "#cloud-config" }
  }
  expect_failures = [var.metadata]
}

run "no_destination" {
  command = plan
  variables {
    dest_ranges = []
  }
  expect_failures = [var.dest_ranges]
}

run "destination_with_host_bits" {
  command = plan
  variables {
    dest_ranges = ["0.0.0.0/0", "10.1.2.3/8"]
  }
  expect_failures = [var.dest_ranges]
}

run "destination_without_ipv4" {
  command = plan
  variables {
    dest_ranges = ["::/0"]
  }
  expect_failures = [var.dest_ranges]
}

run "inputs_do_not_break_the_startup_script" {
  command = plan
  variables {
    name                 = "nat-b-with-a-name-that-is-too-long-for-the-routes"
    vm_revision          = "1\nreboot"
    extra_startup_script = "echo\nEXTRA_STARTUP_SCRIPT\necho"
  }
  expect_failures = [var.name, var.vm_revision, var.extra_startup_script]
}
