"""A small fake of the Compute Engine REST API: only the requests that the Google provider makes for this module.

All resources are in one dictionary: the path of a resource -> its JSON body.
Every operation is done at once, so the provider never asks for the state of an operation.
"""

import copy
import ipaddress
import json
import threading
import time
import traceback
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

API = "https://www.googleapis.com/compute/v1/"
SUBNETWORKS = {  # name: (network, range)
    "main": ("main", "10.0.0.0/24"),
    "other": ("main", "10.0.1.0/24"),
    "in-other-network": ("other", "10.0.2.0/24"),
}
EXTERNAL_RANGE = "203.0.113.0/24"
NEWEST_IMAGES = {"family/ubuntu-2604-lts-arm64": "ubuntu-2604-resolute-arm64-v20260201"}
COLLECTIONS = ("addresses", "firewalls", "instances", "routes")  # what the module creates
NEED_A_STOPPED_VM = ("setMachineType", "setServiceAccount", "updateNetworkInterface")
ACCESS_CONFIG = {"name": "external-nat", "type": "ONE_TO_ONE_NAT", "networkTier": "PREMIUM"}


class Refused(Exception):
    """The answer is an HTTP error."""

    def __init__(self, code, reason, message):
        super().__init__(message)
        self.code, self.reason, self.message = code, reason, message


class Server(ThreadingHTTPServer):
    # Terraform opens up to 10 connections at once. Python before 3.15 lets only 5 wait: macOS then breaks the other ones
    # ("broken pipe"), and Linux makes them slow.
    request_queue_size = 128


class FakeGCE:
    def __init__(self, resources):
        self.resources = copy.deepcopy(resources)
        self.requests = []  # write requests in order, for example "insert instances/nat-b"
        self.failures = {}  # the next request of this kind fails, for example {"start instances/nat-b": "error code"}
        # Google documents False: the API deletes an address in use, and the VM keeps it. See README.md, why True is here.
        self.refuse_delete_of_used_address = True
        self.lock = threading.Lock()
        self.server = None

    # For the cases

    def start(self):
        self.server = Server(("127.0.0.1", 0), type("CloudHandler", (Handler,), {"cloud": self}))
        threading.Thread(target=self.server.serve_forever, args=(0.05,), daemon=True).start()
        return f"http://127.0.0.1:{self.server.server_port}/compute/v1/"

    def stop(self):
        self.server.shutdown()
        self.server.server_close()

    def names(self, collection):
        return sorted(body["name"] for path, body in self.resources.items() if f"/{collection}/" in path)

    def find(self, name):
        """The path of a resource, for example of "instances/nat-b"."""
        return next(path for path in self.resources if path.endswith(f"/{name}"))

    def get(self, name):
        return self.resources[self.find(name)]

    def stop_vm(self, name):
        self.get(f"instances/{name}")["status"] = "TERMINATED"

    def delete_vm(self, name):
        self.remove(self.find(f"instances/{name}"))

    def reserve_external_address(self, name, address):
        path = f"projects/example-project/regions/europe-west1/addresses/{name}"
        self.resources[path] = {"name": name, "address": address, "addressType": "EXTERNAL"}

    # The API

    def answer(self, method, path, query, body):
        """The JSON answer to one request. The path is projects/<project>/<scope>/<collection>/<name>/<action>."""
        if method == "GET":
            return self.read(path)
        parts = path.split("/")
        scope_length = 3 if parts[2] == "global" else 4  # global, zones/<zone> or regions/<region>
        scope, rest = "/".join(parts[:scope_length]), parts[scope_length:]
        if method == "POST" and len(rest) == 1:
            return self.write("insert", scope, rest[0], body["name"], query, body)
        if method in ("DELETE", "PATCH") and len(rest) == 2:
            return self.write(method.lower(), scope, *rest, query, body)
        if len(rest) == 3:
            collection, name, action = rest
            return self.write(action, scope, collection, name, query, body)
        raise unknown(f"{method} {path}")

    def read(self, path):
        collection, name = path.split("/")[-2:]
        with self.lock:
            if collection in (*COLLECTIONS, "disks"):
                if path not in self.resources:
                    raise not_found(path)
                body = self.resources[path]
                return body | self.usage(body) if collection == "addresses" else body
        # What the module uses but does not create: images, zones and so on. Every name exists.
        body = {"name": name, "selfLink": API + path}
        if collection == "subnetworks":
            body |= {"ipCidrRange": range_of(path), "network": network_of(path)}
        return body

    def write(self, action, scope, collection, name, query, body):
        path, request = f"{scope}/{collection}/{name}", f"{action} {collection}/{name}"
        time.sleep(seconds(action, collection))
        with self.lock:
            operation = {"name": f"operation-{len(self.requests)}", "status": "DONE"}
            try:
                if collection not in COLLECTIONS:
                    raise unknown(request)
                if request in self.failures:
                    error = self.failures.pop(request)
                    operation["error"] = {"errors": [{"code": error, "message": f"{request} failed: {error}"}]}
                    request += " (failed)"
                elif action == "insert":
                    self.insert(scope, collection, path, body)
                elif path not in self.resources:
                    raise not_found(path)
                elif action == "delete":
                    self.delete(collection, path)
                elif action == "setLabels":
                    self.resources[path]["labels"] = body.get("labels", {})
                elif (action, collection) == ("patch", "firewalls"):
                    self.resources[path].update(body)
                elif collection == "instances":
                    self.change_vm(scope, path, action, query, body)
                else:
                    raise unknown(request)
            except Refused:
                request += " (refused)"
                raise
            finally:
                self.requests.append(request)
            return operation

    def insert(self, scope, collection, path, body):
        if path in self.resources:
            raise Refused(409, "alreadyExists", f"The resource '{path}' already exists")
        body |= {"id": str(1000 + len(self.requests)), "selfLink": API + path, "creationTimestamp": "2026-01-01T00:00:00Z"}
        if collection == "addresses":
            self.fill_address(scope, body)
        if collection == "instances":
            self.fill_vm(scope, path, body)
        self.resources[path] = body

    def delete(self, collection, path):
        if collection == "instances" and self.resources[path].get("deletionProtection"):
            raise Refused(400, "invalidUsage", f"The resource '{path}' is protected against deletion")
        if collection == "addresses" and self.refuse_delete_of_used_address:
            for user in self.usage(self.resources[path])["users"]:
                raise Refused(400, "resourceInUseByAnotherResource", f"The resource '{path}' is already being used by '{user}'")
        self.remove(path)

    def remove(self, path):
        body = self.resources.pop(path)
        if "/instances/" in path and body["disks"][0]["autoDelete"]:
            del self.resources[path.replace("/instances/", "/disks/")]

    def fill_address(self, scope, body):
        body["region"] = API + scope
        body.setdefault("networkTier", "PREMIUM")
        cidr = range_of(body["subnetwork"]) if body["addressType"] == "INTERNAL" else EXTERNAL_RANGE
        reserved = {resource.get("address") for resource in self.resources.values()}
        if not body.get("address"):
            used = reserved | {address for vm in self.vms() for address in addresses_of(vm)}
            body["address"] = next(host for host in hosts_of(cidr) if host not in used)
        if body["address"] in reserved:
            raise already_used(body["address"])
        if body["address"] not in hosts_of(cidr):
            raise Refused(400, "invalid", f"The address {body['address']} is outside of the range {cidr}")

    def fill_vm(self, scope, path, body):
        body |= {"status": "RUNNING", "zone": API + scope, "labelFingerprint": "1"}
        body["tags"]["fingerprint"] = body["metadata"]["fingerprint"] = "1"
        card = body["networkInterfaces"][0]
        card |= {"name": "nic0", "fingerprint": "1", "network": card.get("network") or network_of(card["subnetwork"])}
        card["accessConfigs"] = [ACCESS_CONFIG | config for config in card["accessConfigs"]]
        self.check_addresses(scope, body)

        # The boot disk is a resource of its own
        disk = body["disks"][0]
        settings = disk.pop("initializeParams")
        disk_path = path.replace("/instances/", "/disks/")
        if disk_path in self.resources:
            raise Refused(409, "alreadyExists", f"The resource '{disk_path}' already exists")
        project, image = settings["sourceImage"].replace(API, "").split("/global/images/")
        disk |= {"source": API + disk_path, "deviceName": "persistent-disk-0"}
        self.resources[disk_path] = {
            "name": body["name"],
            "selfLink": API + disk_path,
            "zone": API + scope,
            "sizeGb": "10",
            "type": API + settings.get("diskType", f"{scope}/diskTypes/pd-standard").replace(API, ""),
            "sourceImage": f"{API}{project}/global/images/{NEWEST_IMAGES.get(image, image)}",
        }

    def change_vm(self, scope, path, action, query, body):
        vm = copy.deepcopy(self.resources[path])
        if action in NEED_A_STOPPED_VM and vm["status"] != "TERMINATED":
            raise Refused(400, "resourceNotReady", f"{action} needs a stopped VM")
        act_on_vm(vm, action, query, body)
        if action in ("addAccessConfig", "updateNetworkInterface"):
            self.check_addresses(scope, vm)
        self.resources[path] = vm

    def check_addresses(self, scope, vm):
        """The fake has no ephemeral addresses: the module must send both, and the external one must be reserved."""
        card = vm["networkInterfaces"][0]
        if card.get("networkIP") not in hosts_of(range_of(card["subnetwork"])):
            raise Refused(400, "invalid", f"The address {card.get('networkIP')} is outside of the subnetwork")
        if last(card["network"]) != last(network_of(card["subnetwork"])):
            raise Refused(400, "invalid", f"The subnetwork {last(card['subnetwork'])} is not in the network {last(card['network'])}")
        region = scope.replace("/zones/", "/regions/").rsplit("-", 1)[0]
        reserved = {body["address"] for path, body in self.resources.items() if path.startswith(f"{region}/addresses/")}
        for config in card["accessConfigs"]:
            if config.get("natIP") not in reserved:
                raise Refused(400, "invalid", f"The external address {config.get('natIP')} was not found in {last(region)}")
        for other in self.vms():
            for address in set(addresses_of(other)) & set(addresses_of(vm)):
                if other["selfLink"] != vm["selfLink"]:
                    raise already_used(address)

    def vms(self):
        return [body for path, body in self.resources.items() if "/instances/" in path]

    def usage(self, address):
        users = [vm["selfLink"] for vm in self.vms() if address["address"] in addresses_of(vm)]
        return {"users": users, "status": "IN_USE" if users else "RESERVED"}


def act_on_vm(vm, action, query, body):
    if action == "stop":
        vm["status"] = "TERMINATED"
    elif action == "start":
        vm["status"] = "RUNNING"
    elif action == "setMachineType":
        vm["machineType"] = body["machineType"]
    elif action == "setDeletionProtection":
        vm["deletionProtection"] = query["deletionProtection"] == "true"
    elif action == "setMetadata":
        vm["metadata"] = body | {"fingerprint": "1"}
    elif action == "setTags":
        vm["tags"] = body | {"fingerprint": "1"}
    elif action == "setServiceAccount":
        vm["serviceAccounts"] = [body] if body else []
    elif action == "updateNetworkInterface":
        vm["networkInterfaces"][0] |= body
    elif action == "deleteAccessConfig":
        vm["networkInterfaces"][0]["accessConfigs"] = []
    elif action == "addAccessConfig":
        vm["networkInterfaces"][0]["accessConfigs"] = [ACCESS_CONFIG | body]
    else:
        raise unknown(action)


def seconds(action, collection):
    """Slow requests show a missing dependency: a request that does not wait for a slow one is before it in the log."""
    if (action, collection) == ("delete", "routes"):
        return 0.3
    return 0.15 if collection == "instances" else 0


def addresses_of(vm):
    card = vm["networkInterfaces"][0]
    return [card["networkIP"]] + [config["natIP"] for config in card["accessConfigs"]]


def range_of(subnetwork):
    if last(subnetwork) not in SUBNETWORKS:
        raise not_found(subnetwork)
    return SUBNETWORKS[last(subnetwork)][1]


def hosts_of(cidr):
    return [str(host) for host in ipaddress.ip_network(cidr).hosts()][1:]  # the first one is the router


def network_of(subnetwork):
    project = "/".join(subnetwork.replace(API, "").split("/")[:2])
    return f"{API}{project}/global/networks/{SUBNETWORKS[last(subnetwork)][0]}"


def last(path):
    return path.split("/")[-1]


def not_found(path):
    return Refused(404, "notFound", f"The resource '{path}' was not found")


def already_used(address):
    return Refused(400, "invalidResourceUsage", f"IP '{address}' is already being used by another resource")


def unknown(request):
    return Refused(501, "notImplemented", f"tests/cloud/fake_gce.py does not know this request yet: {request}")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    cloud = None

    def handle_request(self):
        url = urllib.parse.urlsplit(self.path)
        query = dict(urllib.parse.parse_qsl(url.query))
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or "{}")
        try:
            code, answer = 200, self.cloud.answer(self.command, url.path.replace("/compute/v1/", ""), query, body)
        except Exception as error:
            if not isinstance(error, Refused):  # a mistake in this file: without an answer the provider tries for minutes
                error = Refused(501, "mistakeInTheFake", traceback.format_exc())
            code = error.code
            details = {"code": code, "message": error.message, "errors": [{"reason": error.reason, "message": error.message}]}
            answer = {"error": details}
        data = json.dumps(answer).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = do_POST = do_PATCH = do_DELETE = handle_request

    def log_message(self, *args):
        pass
