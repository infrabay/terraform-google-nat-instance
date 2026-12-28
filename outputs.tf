# No output reads the VM: create_before_destroy of a caller resource must not reach it.

output "internal_ip" {
  description = "Internal address of the gateway. Do not use it for your own routes: route_enabled does not switch them off."
  value       = google_compute_address.internal.address
}

output "external_ip" {
  description = "Address that the internet sees, for allow lists."
  value       = local.external_ip
}

output "network_tag" {
  description = "Network tag of the VM, for your own firewall rules."
  value       = var.name
}

output "route_enabled" {
  description = "For a precondition in your configuration: at least one gateway must have routes."
  value       = var.route_enabled
}
