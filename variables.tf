variable "name" {
  description = "Name of the gateway. Also the prefix of its addresses, routes and firewall rules, and its network tag."
  type        = string

  validation {
    condition     = can(regex("^[a-z]([-a-z0-9]{0,40}[a-z0-9])?$", var.name))
    error_message = "Use up to 42 characters: small letters, digits and hyphens, a letter first. The names of the routes get a suffix."
  }
}

variable "project_id" {
  description = "Project of all resources. Default: the project of the provider."
  type        = string
  default     = null
}

variable "zone" {
  description = "Zone of the VM. A change replaces the VM."
  type        = string
}

variable "network" {
  description = "Name or self link of the VPC network."
  type        = string
}

variable "subnetwork" {
  description = "Self link of the subnetwork of the VM."
  type        = string
}

variable "internal_ip" {
  description = "Internal address that the module reserves. Default: Google Cloud picks one. Set it in production: a mistake can then be reverted, see docs/replace-a-gateway.md."
  type        = string
  default     = null
}

variable "external_ip" {
  description = "External address that already exists, for example one on allow lists. Needs create_external_ip = false."
  type        = string
  default     = null

  validation {
    condition     = var.create_external_ip == (var.external_ip == null)
    error_message = "Set either create_external_ip = true or external_ip."
  }

  validation {
    condition     = var.external_ip == null || can(cidrnetmask("${var.external_ip}/32"))
    error_message = "Set an IPv4 address. With an empty text Google Cloud would pick an address that can change."
  }
}

variable "create_external_ip" {
  description = "The module reserves a new external address."
  type        = bool
  default     = true
}

variable "machine_type" {
  description = "Machine type. A change stops and starts the VM, so it needs route_enabled = false first."
  type        = string
}

variable "image" {
  description = "Boot image: a standard Ubuntu server image, not a minimal one. A change replaces the VM. Pin a version: a family gives a recreated VM the newest image."
  type        = string
}

variable "disk_type" {
  description = "Boot disk type. A change replaces the VM. Default: Google picks one that fits the machine type."
  type        = string
  default     = null
}

variable "client_tags" {
  description = "Network tags of the VMs that use this gateway."
  type        = list(string)

  validation {
    condition     = length(var.client_tags) > 0
    error_message = "Set at least one client tag: a route without tags also catches the traffic of the gateways."
  }
}

variable "client_source_ranges" {
  description = "More source ranges that the firewall lets in, for example GKE Pod ranges."
  type        = list(string)
  default     = []
}

variable "instance_tags" {
  description = "More network tags for the VM."
  type        = list(string)
  default     = []

  validation {
    condition     = length(setintersection(concat([var.name], var.instance_tags), var.client_tags)) == 0
    error_message = "A gateway must not be a client: two gateways would send traffic to each other in a loop."
  }
}

variable "dest_ranges" {
  description = "Destinations that go through this gateway."
  type        = list(string)
  default     = ["0.0.0.0/0"]

  validation {
    condition     = length(var.dest_ranges) > 0 && alltrue([for r in var.dest_ranges : try(cidrsubnet(r, 0, 0) == r && !strcontains(r, ":"), false)])
    error_message = "Set at least one IPv4 range, with the first address of the range: 10.0.0.0/8 and not 10.1.2.3/8."
  }
}

variable "route_priority" {
  description = "Gateways with the same number are all active and share the traffic. A gateway with a higher number is a reserve."
  type        = number
  default     = 800

  validation {
    condition     = var.route_priority >= 0 && var.route_priority < 1000
    error_message = "Use a number from 0 to 999. The default route of a network to the internet has 1000 and wins against all higher numbers: clients would lose the internet."
  }
}

variable "route_enabled" {
  description = "false removes the routes (drain) and unlocks the VM. While true, a change that deletes or stops the VM fails, see deletion_protection."
  type        = bool
  default     = true
}

variable "deletion_protection" {
  description = "Lock the VM while route_enabled = true. false: one gateway or a test, a change may replace the VM at once, NAT is down until it is ready."
  type        = bool
  default     = true
}

variable "vm_revision" {
  description = "Any text, for example a date. A change replaces the VM, even if nothing else changes."
  type        = string
  default     = ""

  validation {
    condition     = !strcontains(var.vm_revision, "\n")
    error_message = "Use one line: it is a comment in the startup script."
  }
}

variable "extra_startup_script" {
  description = "Bash code that runs as root after the NAT setup, on every boot. A change replaces the VM."
  type        = string
  default     = ""

  validation {
    condition     = !contains(split("\n", var.extra_startup_script), "EXTRA_STARTUP_SCRIPT")
    error_message = "A line with only EXTRA_STARTUP_SCRIPT would end the script too early."
  }
}

variable "metadata" {
  description = "Metadata of the VM. It changes on the running VM, so startup scripts are refused here."
  type        = map(string)
  default     = {}

  validation {
    condition     = length(setintersection(keys(var.metadata), ["startup-script", "startup-script-url", "user-data", "user-data-encoding"])) == 0
    error_message = "Use extra_startup_script instead: it replaces the VM, so that you can check the change before clients use it."
  }
}

variable "labels" {
  description = "Labels of the VM."
  type        = map(string)
  default     = {}
}

variable "service_account_email" {
  description = "Service account of the VM. Default: none."
  type        = string
  default     = null
}
