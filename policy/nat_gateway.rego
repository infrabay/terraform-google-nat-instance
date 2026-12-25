# Rules for the plan of a pair of NAT gateways (terraform show -json plan.bin).
# The one idea: while one gateway changes, every destination stays on another gateway that does not change.
# A gateway is a module call with a VM that forwards packets and with routes.
package main

import rego.v1

# Updates that neither stop the VM nor touch its network. Everything else needs a drained gateway.
# (A changed metadata_startup_script is no update: it replaces the VM. Only an import updates it.)
harmless := {
	"allow_stopping_for_update", "deletion_protection",
	"effective_labels", "labels", "metadata", "metadata_startup_script", "tags", "terraform_labels",
}

changes(type) := [rc | some rc in input.resource_changes; rc.type == type; rc.module_address; not rc.deposed]

vms := [rc | some rc in changes("google_compute_instance"); object.union(object_or_empty(rc.change.before), object_or_empty(rc.change.after)).can_ip_forward]

routes := [rc | some rc in changes("google_compute_route"); some vm in vms; vm.module_address == rc.module_address]

object_or_empty(x) := x if is_object(x)

object_or_empty(x) := {} if not is_object(x)

had_routes(gateway) if {
	some r in routes
	r.module_address == gateway
	r.change.before != null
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

# What a route does: the same traffic on two gateways gives the same key
traffic(route) := sprintf("%s for clients with tags %v in network %s of project %s", [route.dest_range, sort(route.tags), regex.replace(route.network, ".*/", ""), route.project])

# The plan must be made with refresh: it then knows that somebody has stopped a VM.
running(gateway) if {
	some vm in vms
	vm.module_address == gateway
	vm.change.before.current_status == "RUNNING"
}

removed contains traffic(r.change.before) if {
	some r in routes
	"delete" in r.change.actions
	running(r.module_address) # a stopped gateway carries nothing: its route can always go
}

kept contains traffic(r.change.before) if {
	some r in routes
	r.change.actions == ["no-op"]
	running(r.module_address)
}

cuts_traffic(vm) if {
	disruptive(vm)
	had_routes(vm.module_address)
}

deny contains msg if {
	some vm in vms
	cuts_traffic(vm)
	msg := sprintf("%s: the plan deletes or stops a VM that has routes, or changes its network. Merge a change with only route_enabled = false first.", [vm.module_address])
}

deny contains msg if {
	some vm in vms
	"create" in vm.change.actions
	not cuts_traffic(vm)
	some r in routes
	r.module_address == vm.module_address
	not "delete" in r.change.actions
	msg := sprintf("%s: a new VM would get traffic before anybody has checked it. Set route_enabled = false, apply, check the VM, then switch the routes on.", [vm.module_address])
}

deny contains msg if {
	some t in (removed - kept)
	msg := sprintf("No running gateway keeps its route for %s. Change one gateway per pull request, and start a stopped one first.", [t])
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
	not had_routes(vm.module_address)
	msg := sprintf("%s: the VM is still locked in the state, so the apply will fail. Apply a change with only route_enabled = false first. If the VM is tainted, switch its deletion protection off in Google Cloud.", [vm.module_address])
}

deny contains msg if {
	some f in changes("google_compute_firewall")
	"delete" in f.change.actions
	had_routes(f.module_address)
	msg := sprintf("%s: the firewall rule of a gateway with routes would be deleted.", [f.address])
}
