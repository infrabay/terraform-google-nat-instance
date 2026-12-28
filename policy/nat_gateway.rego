# Rules for the plan of two or more NAT gateways (terraform show -json plan.bin).
# The one idea: while one gateway changes, every destination stays on another gateway that does not change.
# A gateway is a call of this module: a VM "gateway" and an address "internal", with their routes and firewall rules.
# Nothing else counts. For example, a VPN server also forwards packets, but it can be a client of the gateways.
#
# How to read Rego: all lines of a block must be true. If blocks have the same name, one of them is enough.
# "some x in list" tries every x. Every "deny" that is true refuses the plan with its message.
package main

import rego.v1

# Updates that neither stop the VM nor touch its network. Everything else needs a drained gateway.
# (A changed metadata_startup_script is no update: it replaces the VM. Only an import updates it.)
harmless := {
	"allow_stopping_for_update", "deletion_protection",
	"effective_labels", "labels", "metadata", "metadata_startup_script", "tags", "terraform_labels",
}

changes(type) := [rc | some rc in input.resource_changes; rc.type == type; rc.module_address; not rc.deposed]

vms := [rc |
	some rc in changes("google_compute_instance")
	rc.name == "gateway"
	some a in changes("google_compute_address")
	a.name == "internal"
	a.module_address == rc.module_address
]

routes := [rc | some rc in changes("google_compute_route"); some vm in vms; vm.module_address == rc.module_address]

# when: "before" or "after" the apply
has_routes(gateway, when) if {
	some r in routes
	r.module_address == gateway
	r.change[when] != null
}

# Set values with their paths. null, "", false and 0 are the same: old states have null in new fields.
leaves(object) := {[path, value] |
	walk(object, [path, value])
	not is_object(value)
	not is_array(value)
	not value in {null, "", false, 0}
}

changed(rc) := {path[0] | some [path, _] in ((leaves(rc.change.before) - leaves(rc.change.after)) | (leaves(rc.change.after) - leaves(rc.change.before)))}

disruptive(vm) if "delete" in vm.change.actions

disruptive(vm) if {
	vm.change.actions == ["update"]
	count(changed(vm) - harmless) > 0
}

short(link) := regex.replace(link, ".*/", "")

# What a route does, one key for each client tag: the same traffic on two gateways gives the same key
traffic(route) := {key |
	some tag in route.tags
	key := sprintf("%s for clients with the tag %s in network %s of project %s", [route.dest_range, tag, short(route.network), route.project])
}

# The plan must be made with refresh: it then knows that somebody has stopped a VM.
running(gateway) if {
	some vm in vms
	vm.module_address == gateway
	vm.change.before.current_status == "RUNNING"
}

# Source tags or source ranges of a firewall rule. A rule that is disabled or does not exist lets nobody in.
sources(rule, field) := {source |
	not rule.disabled == true
	some source in rule[field]
}

# A rule that is replaced also lets nobody in for a moment
after(rule) := {} if {
	"delete" in rule.change.actions
} else := rule.change.after

# {gateway: sources that its firewall no longer lets in, although its routes still bring them}
locked_out[rule.module_address] contains range if {
	some rule in changes("google_compute_firewall")
	has_routes(rule.module_address, "before")
	has_routes(rule.module_address, "after")
	some range in (sources(rule.change.before, "source_ranges") - sources(after(rule), "source_ranges"))
	every other in sources(after(rule), "source_ranges") { not net.cidr_contains(other, range) }
}

locked_out[rule.module_address] contains tag if {
	some rule in changes("google_compute_firewall")
	some r in routes
	r.module_address == rule.module_address
	some tag in (sources(rule.change.before, "source_tags") - sources(after(rule), "source_tags"))
	tag in r.change.after.tags # new client_tags change the rule and the routes together
}

# Until the apply the rule may be closed, for example because somebody has disabled it by hand
firewall_changes(gateway) if {
	some rule in changes("google_compute_firewall")
	rule.module_address == gateway
	rule.change.actions != ["no-op"]
}

removed contains key if {
	some r in routes
	"delete" in r.change.actions
	running(r.module_address) # a stopped gateway carries nothing: its route can always go
	some key in traffic(r.change.before)
}

# Another module can have the names of a gateway, for example a VPN server. Its firewall is closed for the clients.
lets_in(gateway, tag) if {
	some rule in changes("google_compute_firewall")
	rule.module_address == gateway
	tag in sources(rule.change.before, "source_tags")
}

kept contains key if {
	some r in routes
	r.change.actions == ["no-op"]
	running(r.module_address)
	not firewall_changes(r.module_address)
	every tag in r.change.before.tags { lets_in(r.module_address, tag) }
	some key in traffic(r.change.before)
}

cuts_traffic(vm) if {
	disruptive(vm)
	has_routes(vm.module_address, "before")
}

deny contains msg if {
	some vm in vms
	cuts_traffic(vm)
	msg := sprintf("%s: the plan deletes or stops a VM that has routes, or changes its network. Merge a change with only route_enabled = false first.", [vm.module_address])
}

unchecked(vm) if "create" in vm.change.actions

unchecked(vm) if disruptive(vm)

deny contains msg if {
	some vm in vms
	unchecked(vm)
	not cuts_traffic(vm)
	has_routes(vm.module_address, "after")
	msg := sprintf("%s: a new or changed VM would get traffic before anybody has checked it. Set route_enabled = false, apply, check the VM, then switch the routes on.", [vm.module_address])
}

deny contains msg if {
	some key in (removed - kept)
	msg := sprintf("No running gateway keeps the traffic to %s. Change one gateway per pull request. If another one is stopped or its firewall rule is not as in the code, repair it first.", [key])
}

deny contains msg if {
	some vm in vms
	vm.change.before != null
	not running(vm.module_address)
	some r in routes
	r.module_address == vm.module_address
	r.change.actions == ["create"]
	msg := sprintf("%s: the VM is %s, routes to it would carry no traffic. Start it or build a new one first.", [vm.module_address, vm.change.before.current_status])
}

deny contains msg if {
	some vm in vms
	vm.change.actions == ["create", "delete"]
	msg := sprintf("%s: the new VM would be created before the old one is deleted, but both have the same name and addresses. Remove create_before_destroy from the resource that depends on this module.", [vm.module_address])
}

deny contains msg if {
	some a in changes("google_compute_address")
	some vm in vms
	vm.module_address == a.module_address
	a.change.before.address_type == "EXTERNAL"
	"delete" in a.change.actions
	msg := sprintf("%s: the external address %s would be lost. It may be on allow lists of other companies.", [a.address, a.change.before.address])
}

deny contains msg if {
	some vm in vms
	"delete" in vm.change.actions
	vm.change.before.deletion_protection
	not has_routes(vm.module_address, "before")
	msg := sprintf("%s: the VM is still locked in the state, so the apply will fail. Apply a change with only route_enabled = false first. If the VM is tainted, switch its deletion protection off in Google Cloud.", [vm.module_address])
}

deny contains msg if {
	some gateway, clients in locked_out
	msg := sprintf("%s: the firewall would no longer let in %s, but the routes still send these clients to the gateway. Merge a change with only route_enabled = false first.", [gateway, concat(", ", clients)])
}

# If a value is not known before the apply, these lines are not true, and it counts as the same place.
elsewhere(vm, route) if route.change.after.project != vm.change.after.project

elsewhere(vm, route) if short(route.change.after.network) != short(vm.change.after.network_interface[0].network)

# The module compares only its own tags. Here are the tags of all gateways, also of those that do not change.
deny contains msg if {
	some vm in vms
	some r in routes
	not elsewhere(vm, r)
	some tag in vm.change.after.tags
	tag in r.change.after.tags
	msg := sprintf("%s: its VM has the client tag %s of %s, so a gateway would send its own traffic to a gateway, maybe in a loop. Use another tag.", [vm.module_address, tag, r.module_address])
}

deny contains msg if {
	some rc in array.concat(vms, routes)
	walk(rc.change.after_unknown.tags, [_, true])
	msg := sprintf("%s: its network tags are not known before the apply, so nobody can check them. Write them as text, or apply the change that they come from first.", [rc.address])
}
