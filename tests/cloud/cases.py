"""The cases. Each one starts from a finished state, changes inputs or the cloud, and compares what happens.

A new case is a function with @case. t is a Case of run.py: see plan(), apply() and expect_cloud() there.
Every plan() and apply() gets the full inputs, like a pull request: an input that is not there has its default again.
"""

CASES = []


def case(start):
    """start: "empty", "live" (both gateways have routes) or "drained" (nat_b has route_enabled = false)."""
    return lambda function: CASES.append((function.__name__, start, function))


VM_A, VM_B = "nat_a.instance.gateway", "nat_b.instance.gateway"
ROUTE_A, ROUTE_B = 'nat_a.route.clients["0.0.0.0/0"]', 'nat_b.route.clients["0.0.0.0/0"]'
FIREWALL_A, FIREWALL_B = "nat_a.firewall.clients", "nat_b.firewall.clients"
RANGES_A, RANGES_B = "nat_a.firewall.client_ranges[0]", "nat_b.firewall.client_ranges[0]"  # only with client_source_ranges
INTERNAL_A, INTERNAL_B = "nat_a.address.internal", "nat_b.address.internal"
EXTERNAL_A, EXTERNAL_B = "nat_a.address.external[0]", "nat_b.address.external[0]"
ALL_A = [VM_A, ROUTE_A, FIREWALL_A, INTERNAL_A, EXTERNAL_A]
ALL_B = [VM_B, ROUTE_B, FIREWALL_B, INTERNAL_B, EXTERNAL_B]

BOTH_VMS = ["nat-a", "nat-b"]
BOTH_ROUTES = ["nat-a-0-0-0-0-0", "nat-b-0-0-0-0-0"]

DRAINED = {"route_enabled": False}
NEW_IMAGE = {"image": "projects/ubuntu-os-cloud/global/images/ubuntu-2604-resolute-arm64-v20260201"}
NEW_REVISION = {"vm_revision": "2026-01-01"}
BIGGER = {"machine_type": "c4a-standard-2"}
SERVICE_ACCOUNT = {"service_account_email": "nat@example-project.iam.gserviceaccount.com"}
OTHER_SUBNETWORK = {"subnetwork": "other"}
NEW_PLACE = {"subnetwork": "other", "internal_ip": "10.0.1.12"}
ANY_INTERNAL_IP = {"internal_ip": None}
OTHER_NETWORK = {"network": "other", "subnetwork": "in-other-network", "internal_ip": "10.0.2.11"}
PODS = {"client_source_ranges": ["10.0.8.0/22"]}
PODS_AND_AN_ADDRESS = {"client_source_ranges": ["10.0.8.0/22", "10.0.16.5"]}
ADDRESS_OF_THE_CALLER = {"create_external_ip": False, "external_ip": "203.0.113.200"}

NEW_VM = ["delete instances/nat-b", "insert instances/nat-b"]
NEW_VM_AND_INTERNAL_ADDRESS = [
    "delete instances/nat-b",
    "delete addresses/nat-b-internal",
    "insert addresses/nat-b-internal",
    "setLabels addresses/nat-b-internal",
    "insert instances/nat-b",
]

# Messages of policy/nat_gateway.rego
CUTS_TRAFFIC_A = "module.nat_a: the plan deletes or stops a VM that has routes"
CUTS_TRAFFIC_B = "module.nat_b: the plan deletes or stops a VM that has routes"
UNCHECKED_VM_A = "module.nat_a: a new or changed VM would get traffic before anybody has checked it"
UNCHECKED_VM_B = "module.nat_b: a new or changed VM would get traffic before anybody has checked it"
STILL_LOCKED_B = "module.nat_b: the VM is still locked in the state"
LOST_ADDRESS_A = "module.nat_a.google_compute_address.external[0]: the external address"
LOST_ADDRESS_B = "module.nat_b.google_compute_address.external[0]: the external address"
LOCKED_OUT_A = "module.nat_a: the firewall would no longer let in"
LOCKED_OUT_B = "module.nat_b: the firewall would no longer let in"
NO_GATEWAY_LEFT = "No running gateway keeps the traffic to 0.0.0.0/0"

# Errors of the provider and of Google Cloud
VM_IS_LOCKED = "Deletion Protection is enabled"
STOP_NOT_ALLOWED = "please set allow_stopping_for_update = true"
ADDRESS_IN_USE = "resourceInUseByAnotherResource"


# The normal way


@case("live")
def no_change(t):
    t.plan({})


@case("live")
def replace_a_gateway_in_three_steps(t):
    t.apply(
        {ROUTE_B: "delete", VM_B: "update"},
        b=DRAINED,
        requests=["delete routes/nat-b-0-0-0-0-0", "setDeletionProtection instances/nat-b"],
    )
    t.apply({VM_B: "replace"}, b=DRAINED | NEW_IMAGE, requests=NEW_VM)
    t.apply(
        {VM_B: "update", ROUTE_B: "create"},
        b=NEW_IMAGE,
        requests=["setDeletionProtection instances/nat-b", "insert routes/nat-b-0-0-0-0-0"],
    )
    t.plan({}, b=NEW_IMAGE)


@case("empty")
def first_create(t):
    everything = {resource: "create" for resource in ALL_A + ALL_B}
    t.plan(everything, policy=[UNCHECKED_VM_A, UNCHECKED_VM_B])

    # The precondition of the caller does not allow two drained gateways, also not at the start
    t.plan(None, a=DRAINED, b=DRAINED, error="No NAT gateway would have routes")
    del everything[ROUTE_A], everything[ROUTE_B]
    t.apply(
        everything,
        a=DRAINED,
        b=DRAINED,
        precondition=False,
        order=["insert addresses/nat-b-internal", "insert instances/nat-b"],
    )
    t.apply({VM_A: "update", ROUTE_A: "create", VM_B: "update", ROUTE_B: "create"})
    t.plan({})


@case("live")
def destroy(t):
    everything = {resource: "delete" for resource in ALL_A + ALL_B}
    t.apply(
        everything,
        destroy=True,
        policy=[CUTS_TRAFFIC_A, CUTS_TRAFFIC_B, NO_GATEWAY_LEFT, LOST_ADDRESS_A, LOST_ADDRESS_B],
        error=VM_IS_LOCKED,
    )
    t.expect_cloud(instances=BOTH_VMS, routes=[])

    # The right way: drain first
    t.apply(None, a=DRAINED, b=DRAINED, precondition=False)
    del everything[ROUTE_A], everything[ROUTE_B]
    t.apply(
        everything,
        destroy=True,
        a=DRAINED,
        b=DRAINED,
        precondition=False,
        policy=[LOST_ADDRESS_A, LOST_ADDRESS_B],
        order=["delete instances/nat-b", "delete addresses/nat-b-internal"],
    )
    t.expect_cloud(instances=[], routes=[], addresses=[], firewalls=[], disks=[])


# What the module builds


@case("live")
def inputs_reach_the_cloud(t):
    inputs = SERVICE_ACCOUNT | {
        "client_source_ranges": ["10.0.8.0/22"],
        "dest_ranges": ["198.51.100.0/24"],
        "instance_tags": ["more"],
        "labels": {"team": "network"},
        "metadata": {"key": "value"},
        "route_priority": 900,
    }
    t.apply(None, b=inputs | DRAINED)
    t.apply(None, b=inputs)
    t.plan({}, b=inputs)

    t.expect_fields("instances/nat-b", {
        "canIpForward": True,
        "deletionProtection": True,
        "labels.team": "network",
        "metadata.items.0": {"key": "key", "value": "value"},
        "networkInterfaces.0.networkIP": "10.0.0.12",
        "networkInterfaces.0.accessConfigs.0.natIP": t.cloud.get("addresses/nat-b-external")["address"],
        "serviceAccounts.0.email": "nat@example-project.iam.gserviceaccount.com",
        "tags.items": ["more", "nat-b"],
    })
    t.expect_fields("firewalls/nat-b-clients", {
        "allowed": [{"IPProtocol": "all"}],
        "sourceTags": ["use-nat"],
        "targetTags": ["nat-b"],
    })
    t.expect_fields("firewalls/nat-b-client-ranges", {
        "allowed": [{"IPProtocol": "all"}],
        "sourceRanges": ["10.0.8.0/22"],
        "targetTags": ["nat-b"],
    })
    t.expect_fields("routes/nat-b-198-51-100-0-24", {
        "destRange": "198.51.100.0/24",
        "nextHopIp": "10.0.0.12",
        "priority": 900,
        "tags": ["use-nat"],
    })


@case("live")
def routes_wait_for_the_vm_and_the_firewall(t):
    """Every other case only sees a missing dependency if the request before the route is slow."""
    firewall = [FIREWALL_B, "nat_b.firewall.client_ranges"]
    t.expect_dependencies("nat_b.route.clients", [VM_B, *firewall, INTERNAL_B, "nat_b.address.external"])


@case("live")
def network_as_a_name_or_a_link(t):
    """The VM has the network next to the subnetwork. Google Cloud answers with a link: this is no change."""
    link = "projects/example-project/global/networks/main"
    for network in ("main", link, f"https://www.googleapis.com/compute/v1/{link}"):
        t.plan({}, both={"network": network})


@case("empty")
def subnetwork_of_another_network(t):
    """Routes in the network "other" would not reach this VM."""
    t.apply(None, b={"network": "other"}, error="The subnetwork main is not in the network other")
    t.expect_cloud(instances=["nat-a"], routes=["nat-a-0-0-0-0-0"])


# Changes of the VM


@case("drained")
def changes_that_build_a_new_vm(t):
    t.plan({VM_B: "replace"}, b=DRAINED | {"zone": "europe-west1-d"})
    t.plan({VM_B: "replace"}, b=DRAINED | {"disk_type": "pd-balanced"})
    t.plan({VM_B: "replace"}, b=DRAINED | {"extra_startup_script": "echo extra"})
    t.apply({VM_B: "replace"}, b=DRAINED | NEW_REVISION, requests=NEW_VM)


@case("drained")
def changes_that_stop_the_vm(t):
    t.apply(
        {VM_B: "update"},
        b=DRAINED | BIGGER,
        requests=["stop instances/nat-b", "setMachineType instances/nat-b", "start instances/nat-b"],
    )
    t.apply(
        {VM_B: "update"},
        b=DRAINED | BIGGER | SERVICE_ACCOUNT,
        requests=["stop instances/nat-b", "setServiceAccount instances/nat-b", "start instances/nat-b"],
    )


@case("live")
def changes_on_the_running_vm(t):
    t.apply(
        {VM_B: "update"},
        b={"labels": {"team": "network"}, "metadata": {"key": "value"}, "instance_tags": ["more"]},
        requests=["setMetadata instances/nat-b", "setTags instances/nat-b", "setLabels instances/nat-b"],
    )


@case("live")
def changes_that_would_stop_a_live_vm(t):
    t.apply({VM_B: "update"}, b=BIGGER, policy=[CUTS_TRAFFIC_B], error=STOP_NOT_ALLOWED, requests=[])
    t.apply({VM_B: "update"}, b=SERVICE_ACCOUNT, policy=[CUTS_TRAFFIC_B], error=STOP_NOT_ALLOWED, requests=[])
    t.plan({})


@case("live")
def shared_image_change(t):
    """The lock is the last barrier when nobody runs the policy."""
    t.apply(
        {VM_A: "replace", VM_B: "replace"},
        both=NEW_IMAGE,
        policy=[CUTS_TRAFFIC_A, CUTS_TRAFFIC_B],
        error=VM_IS_LOCKED,
        requests=[],
    )
    t.expect_cloud(instances=BOTH_VMS, routes=BOTH_ROUTES)
    t.plan({})


@case("drained")
def shared_image_change_with_one_drained_gateway(t):
    t.apply(
        {VM_A: "replace", VM_B: "replace"},
        both=NEW_IMAGE,
        b=DRAINED,
        policy=[CUTS_TRAFFIC_A],
        error=VM_IS_LOCKED,
        requests=NEW_VM,
    )
    t.expect_cloud(instances=BOTH_VMS, routes=["nat-a-0-0-0-0-0"])


@case("drained")
def image_family(t):
    """A newer image in the family does not replace the VM, but every new VM gets it."""
    family = DRAINED | {"image": "projects/ubuntu-os-cloud/global/images/family/ubuntu-2604-lts-arm64"}
    t.plan({}, b=family)
    t.apply({VM_B: "replace"}, b=family | NEW_REVISION, requests=NEW_VM)
    t.expect_fields("disks/nat-b", {"sourceImage": "https://www.googleapis.com/compute/v1/" + NEW_IMAGE["image"]})
    t.plan({}, b=family | NEW_REVISION)


# Steps that are joined in one change


@case("live")
def drain_and_replace_in_one_change(t):
    t.apply(
        {ROUTE_B: "delete", VM_B: "replace"},
        b=DRAINED | NEW_IMAGE,
        policy=[CUTS_TRAFFIC_B],
        error=VM_IS_LOCKED,
        requests=["delete routes/nat-b-0-0-0-0-0"],
    )
    t.expect_cloud(instances=BOTH_VMS, routes=["nat-a-0-0-0-0-0"])

    # The same change again does not help. The way out: only drain, then replace.
    t.plan({VM_B: "replace"}, b=DRAINED | NEW_IMAGE, policy=[STILL_LOCKED_B])
    t.apply({VM_B: "update"}, b=DRAINED, requests=["setDeletionProtection instances/nat-b"])
    t.apply({VM_B: "replace"}, b=DRAINED | NEW_IMAGE)


@case("drained")
def replace_and_routes_on_in_one_change(t):
    t.apply(
        {VM_B: "replace", ROUTE_B: "create"},
        b=NEW_IMAGE,
        policy=[UNCHECKED_VM_B],
        requests=["delete instances/nat-b", "insert instances/nat-b", "insert routes/nat-b-0-0-0-0-0"],
    )


@case("drained")
def restart_and_routes_on_in_one_change(t):
    """With the lock the provider refuses to stop the VM. An unlocked gateway gets traffic at once."""
    change = {VM_B: "update", ROUTE_B: "create"}
    t.plan(change, b=BIGGER, policy=[UNCHECKED_VM_B])
    t.apply(
        change,
        b=BIGGER | {"deletion_protection": False},
        policy=[UNCHECKED_VM_B],
        requests=[
            "stop instances/nat-b",
            "setMachineType instances/nat-b",
            "start instances/nat-b",
            "insert routes/nat-b-0-0-0-0-0",
        ],
    )


@case("drained")
def swap_in_one_change(t):
    """Terraform does not know that one gateway must be ready before the other one is drained."""
    t.plan({ROUTE_A: "delete", VM_A: "update", ROUTE_B: "create", VM_B: "update"}, a=DRAINED, policy=[NO_GATEWAY_LEFT])


@case("drained")
def both_gateways_drained(t):
    t.plan(None, a=DRAINED, b=DRAINED, error="No NAT gateway would have routes")
    t.plan({ROUTE_A: "delete", VM_A: "update"}, a=DRAINED, b=DRAINED, precondition=False, policy=[NO_GATEWAY_LEFT])


@case("live")
def unlocked_gateway(t):
    """deletion_protection = false: one change replaces the VM, and the route stays."""
    unlocked = {"deletion_protection": False}
    t.apply({VM_B: "update"}, b=unlocked, requests=["setDeletionProtection instances/nat-b"])
    t.apply({VM_B: "replace"}, b=unlocked | NEW_IMAGE, policy=[CUTS_TRAFFIC_B], requests=NEW_VM)


# Failures and work by hand


@case("live")
def vm_deleted_by_hand(t):
    t.cloud.delete_vm("nat-b")
    t.plan({VM_B: "create"}, policy=[UNCHECKED_VM_B])
    t.plan({VM_B: "create"}, b=NEW_IMAGE, policy=[UNCHECKED_VM_B])
    t.plan({VM_B: "create", ROUTE_B: "replace"}, b={"route_priority": 900}, policy=[UNCHECKED_VM_B])
    t.apply(
        {ROUTE_B: "delete", VM_B: "create"},
        b=DRAINED,
        requests=["delete routes/nat-b-0-0-0-0-0", "insert instances/nat-b"],
    )
    t.apply({VM_B: "update", ROUTE_B: "create"})


@case("live")
def vm_stopped_by_hand(t):
    t.cloud.stop_vm("nat-b")
    stopped = "nat-b: the VM is TERMINATED, so this gateway carries no traffic"
    t.apply({}, warning=stopped, requests=[])
    t.plan({ROUTE_A: "delete", VM_A: "update"}, a=DRAINED, warning=stopped, policy=[NO_GATEWAY_LEFT])

    # The way out without a start by hand: drain, then a new VM
    t.apply({ROUTE_B: "delete", VM_B: "update"}, b=DRAINED, warning=stopped)
    t.plan(
        {VM_B: "update", ROUTE_B: "create"},
        warning=stopped,
        policy=["module.nat_b: the VM is TERMINATED, routes to it would carry no traffic"],
    )
    t.apply({VM_B: "replace"}, b=DRAINED | NEW_REVISION)
    t.apply({VM_B: "update", ROUTE_B: "create"}, b=NEW_REVISION)


@case("live")
def both_vms_stopped_by_hand(t):
    t.cloud.stop_vm("nat-a")
    t.cloud.stop_vm("nat-b")
    t.plan({}, warning="nat-a: the VM is TERMINATED")
    # Nothing to lose: the routes of a stopped VM carry no traffic
    t.plan({ROUTE_B: "delete", VM_B: "update"}, b=DRAINED, warning="nat-b: the VM is TERMINATED")


@case("drained")
def partner_stops_while_the_other_gateway_is_drained(t):
    """The way back must be open: the routes of nat_b can be switched on again."""
    t.cloud.stop_vm("nat-a")
    t.apply({VM_B: "update", ROUTE_B: "create"}, warning="nat-a: the VM is TERMINATED")


@case("drained")
def new_vm_fails_after_the_delete(t):
    t.cloud.failures["insert instances/nat-b"] = "ZONE_RESOURCE_POOL_EXHAUSTED"
    t.apply(
        {VM_B: "replace"},
        b=DRAINED | NEW_IMAGE | {"machine_type": "c4a-standard-4"},
        error="ZONE_RESOURCE_POOL_EXHAUSTED",
        requests=["delete instances/nat-b", "insert instances/nat-b (failed)"],
    )
    t.expect_cloud(instances=["nat-a"], routes=["nat-a-0-0-0-0-0"])
    t.apply({VM_B: "create"}, b=DRAINED | NEW_IMAGE | BIGGER, requests=["insert instances/nat-b"])
    t.apply({VM_B: "update", ROUTE_B: "create"}, b=NEW_IMAGE | BIGGER)


@case("drained")
def vm_does_not_start_with_a_new_machine_type(t):
    t.cloud.failures["start instances/nat-b"] = "ZONE_RESOURCE_POOL_EXHAUSTED"
    t.apply({VM_B: "update"}, b=DRAINED | BIGGER, error="ZONE_RESOURCE_POOL_EXHAUSTED")

    # The next apply does not start it, only a new VM or a start by hand helps
    t.apply({}, b=DRAINED | BIGGER, warning="nat-b: the VM is TERMINATED", requests=[])
    t.apply({VM_B: "replace"}, b=DRAINED | NEW_REVISION)
    t.plan({}, b=DRAINED | NEW_REVISION)


# Network


@case("live")
def changes_of_the_routes(t):
    tags = {"client_tags": ["use-nat", "more"]}
    t.plan(
        {ROUTE_A: "replace", FIREWALL_A: "update", ROUTE_B: "replace", FIREWALL_B: "update"},
        both=tags,
        policy=[NO_GATEWAY_LEFT],
    )
    t.plan({ROUTE_B: "replace", FIREWALL_B: "update"}, b=tags)
    t.plan({ROUTE_B: "replace"}, b={"route_priority": 900})


@case("live")
def client_tags_of_one_gateway_after_the_other(t):
    tags = {"client_tags": ["use-nat", "more"]}
    t.apply({ROUTE_B: "replace", FIREWALL_B: "update"}, b=tags)
    t.plan({ROUTE_A: "delete", VM_A: "update"}, a=DRAINED, b=tags)  # nat_b serves all clients of nat_a, and more
    t.apply({ROUTE_A: "replace", FIREWALL_A: "update"}, both=tags)

    # And back. The second gateway is the last one for clients with the tag "more".
    t.apply({ROUTE_B: "replace", FIREWALL_B: "update"}, a=tags)
    t.plan({ROUTE_A: "replace", FIREWALL_A: "update"}, policy=[f"{NO_GATEWAY_LEFT} for clients with the tag more "])


@case("live")
def gateway_with_the_client_tag_of_the_other_gateway(t):
    """The module compares only the tags of one gateway. Two gateways could send their traffic to each other in a loop."""
    is_client_of_a = ["module.nat_b: its VM has the client tag nat-b of module.nat_a"]
    t.plan({ROUTE_A: "replace", FIREWALL_A: "update"}, a={"client_tags": ["use-nat", "nat-b"]}, policy=is_client_of_a)

    # The same with routes that do not change
    a, b = {"client_tags": ["tag-a"]}, {"client_tags": ["tag-b"]}
    t.apply(None, a=a, b=b)
    t.plan(
        {VM_A: "update", VM_B: "update"},
        a=a | {"instance_tags": ["tag-b"]},
        b=b | {"instance_tags": ["tag-a"]},
        policy=[
            "module.nat_a: its VM has the client tag tag-b of module.nat_b",
            "module.nat_b: its VM has the client tag tag-a of module.nat_a",
        ],
    )


@case("live")
def client_tag_that_is_not_known_before_the_apply(t):
    t.add_file("case.tf", """
        resource "terraform_data" "tag" { input = "use-nat" }
    """)
    t.add_file("case_override.tf", 'module "nat_b" { instance_tags = [terraform_data.tag.output] }')
    t.plan(
        {"terraform_data.tag": "create", VM_B: "update"},
        policy=["module.nat_b.google_compute_instance.gateway: its network tags are not known before the apply"],
    )


@case("drained")
def last_source_range_is_removed(t):
    """The provider does not send an empty list, so the rule must be deleted. Otherwise the range stays open."""
    t.apply({RANGES_B: "create"}, b=DRAINED | PODS, requests=["insert firewalls/nat-b-client-ranges"])
    t.plan({RANGES_B: "delete", VM_B: "update", ROUTE_B: "create"})  # no client used nat_b, so nobody loses anything
    t.apply({RANGES_B: "delete"}, b=DRAINED, requests=["delete firewalls/nat-b-client-ranges"])
    t.plan({}, b=DRAINED)


@case("live")
def source_ranges_of_live_gateways(t):
    """The routes stay, but the firewall does not let the clients in any more."""
    t.apply({RANGES_A: "create", RANGES_B: "create"}, both=PODS)
    t.apply({RANGES_A: "update", RANGES_B: "update"}, both=PODS_AND_AN_ADDRESS)
    t.plan({}, both=PODS_AND_AN_ADDRESS)
    t.plan({RANGES_A: "update", RANGES_B: "update"}, both={"client_source_ranges": ["10.0.0.0/16"]})  # all of them and more

    t.plan({RANGES_A: "update", RANGES_B: "update"}, both=PODS, policy=[LOCKED_OUT_A, LOCKED_OUT_B])
    t.plan({RANGES_A: "delete", RANGES_B: "delete"}, policy=[LOCKED_OUT_A, LOCKED_OUT_B])
    t.plan({RANGES_B: "update"}, a=PODS_AND_AN_ADDRESS, b=PODS, policy=[LOCKED_OUT_B])

    # Without its routes a gateway can lose a range. But then the firewall of the other gateway must not change.
    drain = {ROUTE_B: "delete", VM_B: "update", RANGES_B: "update"}
    t.plan(drain, a=PODS_AND_AN_ADDRESS, b=PODS | DRAINED)
    t.plan(drain | {RANGES_A: "update"}, a=PODS, b=PODS | DRAINED, policy=[LOCKED_OUT_A, NO_GATEWAY_LEFT])


@case("live")
def firewall_rule_of_live_gateways(t):
    """No input does this, but a new version of the module could."""
    for change in ("disabled = true", 'source_tags = ["others"]'):
        t.add_file("module/case_override.tf", f'resource "google_compute_firewall" "clients" {{ {change} }}')
        t.plan({FIREWALL_A: "update", FIREWALL_B: "update"}, policy=[LOCKED_OUT_A, LOCKED_OUT_B])
    t.add_file("module/case_override.tf", "")

    # Somebody has disabled or deleted a rule by hand. One plan would repair it and take the traffic from the other gateway.
    drain_b = {ROUTE_B: "delete", VM_B: "update"}
    t.cloud.get("firewalls/nat-a-clients")["disabled"] = True
    t.plan(drain_b | {FIREWALL_A: "update"}, b=DRAINED, policy=[NO_GATEWAY_LEFT])
    t.cloud.remove(t.cloud.find("firewalls/nat-a-clients"))
    t.plan(drain_b | {FIREWALL_A: "create"}, b=DRAINED, policy=[NO_GATEWAY_LEFT])
    t.apply({FIREWALL_A: "create"})
    t.plan(drain_b, b=DRAINED)

    # A replaced rule is closed for a moment
    t.run("taint", "module.nat_b.google_compute_firewall.clients")
    t.plan({FIREWALL_B: "replace"}, policy=[LOCKED_OUT_B])


@case("live")
def shared_subnetwork_change(t):
    """The provider wants to move the VMs, but the old addresses are in use."""
    t.apply(
        {INTERNAL_A: "replace", VM_A: "update", INTERNAL_B: "replace", VM_B: "update"},
        both=OTHER_SUBNETWORK,
        policy=[CUTS_TRAFFIC_A, CUTS_TRAFFIC_B],
        error=ADDRESS_IN_USE,
        requests=["delete addresses/nat-a-internal (refused)", "delete addresses/nat-b-internal (refused)"],
    )
    t.expect_cloud(instances=BOTH_VMS, routes=BOTH_ROUTES)
    t.plan({})


@case("live")
def shared_subnetwork_change_if_used_addresses_can_be_deleted(t):
    """With a fixed internal_ip the routes stay, and the revert reserves the same addresses again."""
    t.cloud.refuse_delete_of_used_address = False
    t.apply(
        {INTERNAL_A: "replace", VM_A: "update", INTERNAL_B: "replace", VM_B: "update"},
        both=OTHER_SUBNETWORK,
        policy=[CUTS_TRAFFIC_A, CUTS_TRAFFIC_B],
        error="outside of the range",
    )
    t.expect_cloud(instances=BOTH_VMS, routes=BOTH_ROUTES, addresses=["nat-a-external", "nat-b-external"])
    t.apply({INTERNAL_A: "create", INTERNAL_B: "create"})
    t.plan({})


@case("live")
def shared_subnetwork_change_without_fixed_internal_ip(t):
    """The new address is not known, so the routes are deleted before the apply fails. The revert brings them back."""
    t.plan({}, both=ANY_INTERNAL_IP)
    t.apply(
        {INTERNAL_A: "replace", VM_A: "update", ROUTE_A: "replace", INTERNAL_B: "replace", VM_B: "update", ROUTE_B: "replace"},
        both=ANY_INTERNAL_IP | OTHER_SUBNETWORK,
        policy=[CUTS_TRAFFIC_A, CUTS_TRAFFIC_B, NO_GATEWAY_LEFT],
        error=ADDRESS_IN_USE,
    )
    t.expect_cloud(instances=BOTH_VMS, routes=[])
    t.apply({ROUTE_A: "create", ROUTE_B: "create"}, both=ANY_INTERNAL_IP)


@case("live")
def shared_subnetwork_change_without_fixed_internal_ip_if_used_addresses_can_be_deleted(t):
    """The worst one: the revert gets other addresses and does not work. The way out: set the addresses of the VMs."""
    t.cloud.refuse_delete_of_used_address = False
    t.apply(
        {INTERNAL_A: "replace", VM_A: "update", ROUTE_A: "replace", INTERNAL_B: "replace", VM_B: "update", ROUTE_B: "replace"},
        both=ANY_INTERNAL_IP | OTHER_SUBNETWORK,
        policy=[CUTS_TRAFFIC_A, CUTS_TRAFFIC_B, NO_GATEWAY_LEFT],
        error=STOP_NOT_ALLOWED,
    )
    t.expect_cloud(instances=BOTH_VMS, routes=[])
    t.apply(None, both=ANY_INTERNAL_IP, error="Provider produced inconsistent final plan")
    t.expect_cloud(instances=BOTH_VMS, routes=[])

    fixed = {INTERNAL_A: "replace", ROUTE_A: "create", INTERNAL_B: "replace", ROUTE_B: "create"}
    t.apply(fixed, a={"internal_ip": "10.0.0.11"}, b={"internal_ip": "10.0.0.12"})
    t.plan({})


@case("drained")
def subnetwork_of_a_drained_gateway(t):
    """It needs a new VM: only this deletes the VM before its address."""
    t.apply({INTERNAL_B: "replace", VM_B: "update"}, b=DRAINED | NEW_PLACE, error=ADDRESS_IN_USE)
    t.apply(
        {INTERNAL_B: "replace", VM_B: "replace"},
        b=DRAINED | NEW_PLACE | NEW_REVISION,
        requests=NEW_VM_AND_INTERNAL_ADDRESS,
    )


@case("drained")
def subnetwork_of_a_drained_gateway_if_used_addresses_can_be_deleted(t):
    t.cloud.refuse_delete_of_used_address = False
    t.apply(
        {INTERNAL_B: "replace", VM_B: "update"},
        b=DRAINED | NEW_PLACE,
        requests=[
            "delete addresses/nat-b-internal",
            "insert addresses/nat-b-internal",
            "setLabels addresses/nat-b-internal",
            "stop instances/nat-b",
            "updateNetworkInterface instances/nat-b",
            "start instances/nat-b",
        ],
    )
    t.plan({}, b=DRAINED | NEW_PLACE)


@case("live")
def internal_ip_of_a_live_gateway(t):
    t.apply(
        {INTERNAL_B: "replace", VM_B: "replace", ROUTE_B: "replace"},
        b={"internal_ip": "10.0.0.99"},
        policy=[CUTS_TRAFFIC_B],
        error=VM_IS_LOCKED,
        requests=["delete routes/nat-b-0-0-0-0-0"],
    )
    t.apply({ROUTE_B: "create"})


@case("drained")
def internal_ip_of_a_drained_gateway(t):
    t.apply(
        {INTERNAL_B: "replace", VM_B: "replace"},
        b=DRAINED | {"internal_ip": "10.0.0.99"},
        requests=NEW_VM_AND_INTERNAL_ADDRESS,
    )


@case("live")
def external_address_moves_to_the_caller(t):
    t.add_file("case.tf", """
        resource "google_compute_address" "nat_b" {
          name   = "nat-b-external"
          region = "europe-west1"
        }
        moved {
          from = module.nat_b.google_compute_address.external[0]
          to   = google_compute_address.nat_b
        }
    """)
    t.add_file("case_override.tf", """
        module "nat_b" {
          create_external_ip = false
          external_ip        = google_compute_address.nat_b.address
        }
    """)
    t.apply({"address.nat_b": "move"}, requests=[])
    t.plan({})


@case("drained")
def external_address_of_the_module_is_replaced_by_another_one(t):
    """The old address is lost, and it is in use until the VM is deleted. So it also needs a new VM."""
    t.cloud.reserve_external_address("allowed", "203.0.113.200")
    other = DRAINED | ADDRESS_OF_THE_CALLER
    t.apply({EXTERNAL_B: "delete", VM_B: "update"}, b=other, policy=[LOST_ADDRESS_B], error=ADDRESS_IN_USE)
    t.apply(
        {EXTERNAL_B: "delete", VM_B: "replace"},
        b=other | NEW_REVISION,
        policy=[LOST_ADDRESS_B],
        requests=["delete instances/nat-b", "delete addresses/nat-b-external", "insert instances/nat-b"],
    )


@case("live")
def external_address_of_a_live_gateway_if_used_addresses_can_be_deleted(t):
    """The lock does not protect the address: only the policy sees that it is lost."""
    t.cloud.refuse_delete_of_used_address = False
    t.cloud.reserve_external_address("allowed", "203.0.113.200")
    t.apply(
        {EXTERNAL_B: "delete", VM_B: "update"},
        b=ADDRESS_OF_THE_CALLER,
        policy=[CUTS_TRAFFIC_B, LOST_ADDRESS_B],
        requests=[
            "delete addresses/nat-b-external",
            "deleteAccessConfig instances/nat-b",
            "addAccessConfig instances/nat-b",
        ],
    )


@case("empty")
def external_ip_of_a_live_gateway(t):
    """It changes on the running VM, but the policy does not allow it for a gateway with routes."""
    t.cloud.reserve_external_address("old", "203.0.113.200")
    t.cloud.reserve_external_address("new", "203.0.113.201")
    t.apply(None, b=ADDRESS_OF_THE_CALLER)
    t.apply(
        {VM_B: "update"},
        b=ADDRESS_OF_THE_CALLER | {"external_ip": "203.0.113.201"},
        policy=[CUTS_TRAFFIC_B],
        requests=["deleteAccessConfig instances/nat-b", "addAccessConfig instances/nat-b"],
    )


@case("live")
def external_address_is_forgotten(t):
    """Google Cloud would give the VM an address that changes with every new VM."""
    t.plan(None, b={"create_external_ip": False}, error="Set either create_external_ip = true or external_ip")


@case("live")
def existing_gateway_is_imported(t):
    t.run("state", "rm", "module.nat_b")
    t.add_file("case.tf", """
        import {
          to = module.nat_b.google_compute_address.internal
          id = "projects/example-project/regions/europe-west1/addresses/nat-b-internal"
        }
        import {
          to = module.nat_b.google_compute_address.external[0]
          id = "projects/example-project/regions/europe-west1/addresses/nat-b-external"
        }
        import {
          to = module.nat_b.google_compute_instance.gateway
          id = "projects/example-project/zones/europe-west1-c/instances/nat-b"
        }
        import {
          to = module.nat_b.google_compute_firewall.clients
          id = "projects/example-project/global/firewalls/nat-b-clients"
        }
        import {
          to = module.nat_b.google_compute_route.clients["0.0.0.0/0"]
          id = "projects/example-project/global/routes/nat-b-0-0-0-0-0"
        }
    """)
    t.apply({VM_B: "update", INTERNAL_B: "update", EXTERNAL_B: "update"})
    t.plan({})


# Configuration of the caller


@case("drained")
def caller_with_create_before_destroy_reads_an_output(t):
    t.add_file("case.tf", """
        resource "terraform_data" "consumer" {
          input = module.nat_b.internal_ip
          lifecycle { create_before_destroy = true }
        }
    """)
    t.apply({VM_B: "replace", "terraform_data.consumer": "create"}, b=DRAINED | NEW_IMAGE, requests=NEW_VM)


@case("drained")
def caller_with_create_before_destroy_depends_on_the_module(t):
    t.add_file("case.tf", """
        resource "terraform_data" "consumer" {
          depends_on = [module.nat_b]
          lifecycle { create_before_destroy = true }
        }
    """)
    t.apply(
        {VM_B: "replace, create first", "terraform_data.consumer": "create"},
        b=DRAINED | NEW_IMAGE,
        policy=["module.nat_b: the new VM would be created before the old one is deleted"],
        error="already exists",
        requests=["insert instances/nat-b (refused)"],
    )
    t.expect_cloud(instances=BOTH_VMS)


@case("live")
def vpn_server_in_another_module(t):
    """It has a VM "gateway" with a route, but it is no NAT gateway. It may be a client of the NAT gateways."""
    t.add_file("case.tf", 'module "vpn" { source = "./vpn" }')
    t.add_file("vpn/main.tf", """
        resource "google_compute_instance" "gateway" {
          name           = "vpn"
          zone           = "europe-west1-b"
          machine_type   = "e2-small"
          can_ip_forward = true
          tags           = ["use-nat"]
          boot_disk { auto_delete = true }
          network_interface { network = "main" }
        }
        resource "google_compute_route" "vpn" {
          name              = "vpn"
          network           = "main"
          dest_range        = "10.8.0.0/24"
          tags              = ["office"]
          next_hop_instance = google_compute_instance.gateway.id
        }
    """)
    t.run("get")
    t.plan({"vpn.instance.gateway": "create", "vpn.route.vpn": "create"})


@case("live")
def vpn_server_with_the_names_of_a_gateway(t):
    """The policy takes it for a gateway. But its firewall is closed for the clients of nat_b, so it cannot take over."""
    t.cloud.reserve_external_address("office", "203.0.113.200")
    t.add_file("case.tf", 'module "vpn" { source = "./vpn" }')
    t.add_file("vpn/main.tf", """
        resource "google_compute_address" "internal" {
          name         = "vpn"
          region       = "europe-west1"
          address_type = "INTERNAL"
          subnetwork   = "main"
        }
        resource "google_compute_instance" "gateway" {
          name           = "vpn"
          zone           = "europe-west1-b"
          machine_type   = "e2-small"
          can_ip_forward = true
          boot_disk {
            initialize_params { image = "projects/debian-cloud/global/images/debian-13" }
          }
          network_interface {
            subnetwork = "main"
            network_ip = google_compute_address.internal.address
            access_config { nat_ip = "203.0.113.200" }
          }
        }
        resource "google_compute_firewall" "clients" {
          name        = "vpn"
          network     = "main"
          source_tags = ["office"]
          allow { protocol = "all" }
        }
        resource "google_compute_route" "clients" {
          name        = "vpn"
          network     = "main"
          dest_range  = "0.0.0.0/0"
          priority    = 900
          tags        = ["use-nat"]
          next_hop_ip = google_compute_address.internal.address
        }
    """)
    t.run("get")
    t.apply(None)
    t.cloud.stop_vm("nat-a")
    t.plan(
        {ROUTE_B: "delete", VM_B: "update"},
        b=DRAINED,
        warning="nat-a: the VM is TERMINATED",
        policy=[NO_GATEWAY_LEFT],
    )


@case("empty")
def network_that_is_not_known_before_the_apply(t):
    """The first apply also creates the network. The check for a loop then takes it for the same network."""
    t.add_file("case.tf", 'resource "terraform_data" "network" { input = "main" }')
    t.add_file("case_override.tf", """
        module "nat_a" { network = terraform_data.network.output }
        module "nat_b" { network = terraform_data.network.output }
    """)
    t.plan(
        dict.fromkeys(ALL_A + ALL_B + ["terraform_data.network"], "create"),
        a={"client_tags": ["use-nat", "more"]},
        b={"instance_tags": ["more"]},
        policy=[UNCHECKED_VM_A, UNCHECKED_VM_B, "module.nat_b: its VM has the client tag more of module.nat_a"],
    )


@case("empty")
def partner_in_another_project(t):
    partner_is_no_partner(t, {"project_id": "other-project"})


@case("empty")
def partner_in_another_network(t):
    partner_is_no_partner(t, OTHER_NETWORK)


def partner_is_no_partner(t, place):
    """The same tag means other clients there. So nat_a does not help nat_b, and nat_b may have a client tag of nat_a."""
    a, tag = place | {"client_tags": ["use-nat", "more"]}, {"instance_tags": ["more"]}
    t.apply(None, a=a, b=tag)
    t.plan({ROUTE_B: "delete", VM_B: "update"}, a=a, b=tag | DRAINED, policy=[NO_GATEWAY_LEFT])


@case("live")
def partner_with_other_traffic(t):
    """nat_a cannot take over from nat_b if its routes are for other clients or destinations."""
    for a in ({"client_tags": ["others"]}, {"dest_ranges": ["198.51.100.0/24"]}):
        t.apply(None, a=a)
        t.plan({ROUTE_B: "delete", VM_B: "update"}, a=a, b=DRAINED, policy=[NO_GATEWAY_LEFT])


@case("live")
def three_gateways(t):
    """One gateway that stays is enough for the policy, also if two others go away. It does not know how large it is."""
    nat_c = """
        module "nat_c" {{
          source        = "./module"
          name          = "nat-c"
          zone          = "europe-west1-b"
          network       = "main"
          subnetwork    = "main"
          machine_type  = "c4a-standard-1"
          image         = "projects/ubuntu-os-cloud/global/images/ubuntu-2604-resolute-arm64-v20260101"
          client_tags   = ["use-nat"]
          route_enabled = {}
        }}
    """
    vm_c, route_c = VM_A.replace("nat_a", "nat_c"), ROUTE_A.replace("nat_a", "nat_c")
    t.add_file("case.tf", nat_c.format("false"))
    t.run("get")
    t.apply({resource.replace("nat_a", "nat_c"): "create" for resource in ALL_A if resource != ROUTE_A})
    t.add_file("case.tf", nat_c.format("true"))
    t.apply({vm_c: "update", route_c: "create"})

    drain_a_and_b = {ROUTE_A: "delete", VM_A: "update", ROUTE_B: "delete", VM_B: "update"}
    t.plan(drain_a_and_b, a=DRAINED, b=DRAINED, precondition=False)
    t.add_file("case.tf", nat_c.format("false"))
    drain_all = drain_a_and_b | {route_c: "delete", vm_c: "update"}
    t.plan(drain_all, a=DRAINED, b=DRAINED, precondition=False, policy=[NO_GATEWAY_LEFT])

    t.add_file("case.tf", nat_c.format("true"))
    t.cloud.stop_vm("nat-a")
    t.plan({ROUTE_B: "delete", VM_B: "update"}, b=DRAINED, warning="nat-a: the VM is TERMINATED")
    t.cloud.stop_vm("nat-c")
    t.plan({ROUTE_B: "delete", VM_B: "update"}, b=DRAINED, warning="nat-c: the VM is TERMINATED", policy=[NO_GATEWAY_LEFT])
