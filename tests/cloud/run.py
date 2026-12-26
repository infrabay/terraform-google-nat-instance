#!/usr/bin/env python3
"""Runs the cases in cases.py: the module with the real Google provider against fake_gce.py. See README.md."""

import argparse
import difflib
import json
import os
import shutil
import subprocess
import sys
import time
import traceback
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from cases import CASES, DRAINED
from fake_gce import FakeGCE

HERE = Path(__file__).resolve().parent
MODULE = HERE.parent.parent
POLICY = MODULE / "policy" / "nat_gateway.rego"
WORK = HERE / ".work"
CONFTEST_IMAGE = "openpolicyagent/conftest:v0.71.1"
CASES_AT_ONCE = min(20, 4 * (os.cpu_count() or 1))  # the provider sleeps for 5 seconds after it creates a VM
TIMEOUT = 300  # seconds for one command of Terraform, normally 1 to 10


class Failed(Exception):
    pass


class Case:
    """One case: a directory with configuration and state, and a cloud."""

    def __init__(self, name, start, directory, cli, resources):
        self.name, self.cli = name, cli
        self.directory = Path(shutil.copytree(start, directory, symlinks=True))
        self.cloud = FakeGCE(resources)
        self.endpoint = self.cloud.start()
        self.step = 0
        self.plans = []  # (step, plan file, expected policy messages): run.py checks them at the end
        self.failure = None

    def plan(self, changes, policy=(), error=None, warning=None, destroy=False, **variables):
        """Plan and compare the result.

        changes: {resource: action} without the resources that stay as they are. None: compare nothing, also not the policy.
        policy: the first words of every message of policy/nat_gateway.rego
        error: the plan must fail with this text
        warning: the plan must warn with this text that a VM is not running
        variables: the variables of root/main.tf: a, b, both, precondition
        """
        self.step += 1
        (self.directory / "terraform.tfvars.json").write_text(json.dumps(variables | {"endpoint": self.endpoint}, indent=2))
        output = self.run("plan", "-out=plan.bin", *(["-destroy"] if destroy else []), error=error)
        if error:
            return
        plan_file = self.directory / f"step-{self.step}-plan.json"
        plan_file.write_text(self.run("show", "-json", "plan.bin"))
        if changes is None:
            return
        self.plans.append((self.step, plan_file, policy))
        self.compare("changes", as_lines(changes), as_lines(changes_of(json.loads(plan_file.read_text()))))
        if bool(warning) != ("Check block assertion failed" in output) or (warning or "") not in output:
            expected = f"this warning: {warning}" if warning else "no warning"
            raise Failed(f"step {self.step}: plan: expected {expected}. See step-{self.step}-plan.txt")

    def apply(self, changes, policy=(), error=None, requests=None, order=None, **options):
        """Plan and compare as plan() does. Then apply this plan.

        error: the plan is good, but the apply must fail with this text
        requests: all write requests in their order. The gateways work in parallel, so each one is compared for itself.
        order: these requests must come in this order. Other requests are allowed.
        """
        self.plan(changes, policy, **options)
        self.cloud.requests.clear()
        self.run("apply", "plan.bin", error=error)
        done = self.cloud.requests
        if requests is not None:
            self.compare("requests", sorted(requests, key=gateway_of), sorted(done, key=gateway_of))
        if order is not None:
            self.compare("order of requests", order, [r for r in done if r in order])

    def expect_cloud(self, **names):
        """Compare what exists, for example expect_cloud(instances=["nat-a"], routes=[])."""
        for collection, expected in names.items():
            self.compare(f"{collection} in the cloud", expected, self.cloud.names(collection))

    def expect_fields(self, resource, fields):
        """Compare fields of a resource, for example expect_fields("routes/nat-b-0-0-0-0-0", {"priority": 800})."""
        body = self.cloud.get(resource)
        self.compare(resource, as_lines(fields), as_lines({path: field(body, path) for path in fields}))

    def expect_dependencies(self, resource, expected):
        """Compare what Terraform creates before this resource and deletes after it. It writes this into the state."""
        state = json.loads((self.directory / "terraform.tfstate").read_text())
        dependencies = {
            short(f"{entry.get('module')}.{entry['type']}.{entry['name']}"): entry["instances"][0].get("dependencies", [])
            for entry in state["resources"]
        }
        self.compare(f"dependencies of {resource}", sorted(expected), sorted(map(short, dependencies[resource])))

    def add_file(self, name, text):
        """More configuration for the root module. The blocks of a file *_override.tf are merged into root/main.tf,
        and the blocks of module/*_override.tf into the module. A new module block needs run("get")."""
        file = self.directory / name
        file.parent.mkdir(exist_ok=True)
        file.write_text(text)

    def run(self, *command, error=None):
        options = {"cwd": self.directory, "env": environment(), "timeout": TIMEOUT}
        result = subprocess.run([self.cli, *command], capture_output=True, text=True, **options)
        if command[0] == "show" and result.returncode == 0:
            return result.stdout
        text = result.stdout + result.stderr
        (self.directory / f"step-{self.step}-{command[0]}.txt").write_text(text)
        output = " ".join(text.split())  # Terraform breaks long lines
        if bool(error) != bool(result.returncode) or (error or "") not in output:
            expected = f"this error: {error}" if error else "no error"
            raise Failed(f"step {self.step}: {command[0]}: expected {expected}\n{text[-3000:]}")
        return output

    def compare(self, what, expected, actual):
        if list(expected) != list(actual):
            raise Failed(f"step {self.step}: {what} {diff(expected, actual)}")


def changes_of(plan):
    """For example {"nat_b.instance.gateway": "update"}."""
    names = {"delete,create": "replace", "create,delete": "replace, create first"}
    changes = {}
    for resource in plan.get("resource_changes", []):
        action = ",".join(resource["change"]["actions"])
        if action == "no-op" and "previous_address" in resource:
            action = "move"
        if action != "no-op":
            changes[short(resource["address"])] = names.get(action, action)
    return changes


def short(address):
    return address.removeprefix("module.").replace("google_compute_", "")


def gateway_of(request):
    """Terraform works on both gateways at the same time, so only the order inside of one gateway is compared."""
    return next((gateway for gateway in ("nat-a", "nat-b") if gateway in request), "")


def field(body, path):
    """field(vm, "disks.0.source") is vm["disks"][0]["source"]."""
    for key in path.split("."):
        body = body[int(key)] if isinstance(body, list) else body.get(key)
    return body


def as_lines(changes):
    return sorted(f"{resource}: {action}" for resource, action in changes.items())


def diff(expected, actual):
    lines = [line for line in difflib.ndiff(list(expected), list(actual)) if not line.startswith("?")]
    return "\n".join(["(- expected, + actual)", *lines])


def environment():
    """No credentials, no settings of the user, and no internet: the proxy does not exist. 127.0.0.1 needs no proxy."""
    drop = ("GOOGLE_", "GCLOUD_", "CLOUDSDK_", "TF_")
    env = {name: value for name, value in os.environ.items() if not name.startswith(drop) or name == "TF_CLI_CONFIG_FILE"}
    return env | {"CHECKPOINT_DISABLE": "1", "TF_CLI_ARGS": "-no-color", "TF_INPUT": "0", "HTTPS_PROXY": "http://127.0.0.1:1"}


def init(directory, cli, provider):
    """The root module with a copy of the module. Only this step needs the internet, for the provider."""
    shutil.copytree(MODULE / "templates", directory / "module" / "templates")
    for file in MODULE.glob("*.tf"):
        shutil.copy(file, directory / "module")
    root = (HERE / "root" / "main.tf").read_text()
    (directory / "main.tf").write_text(root.replace('"../../../"', '"./module"'))
    google = {"source": "hashicorp/google", "version": provider}
    (directory / "provider_override.tf.json").write_text(json.dumps({"terraform": {"required_providers": {"google": google}}}))

    env = environment() | {"TF_PLUGIN_CACHE_MAY_BREAK_DEPENDENCY_LOCK_FILE": "1"}
    env["HTTPS_PROXY"] = os.environ.get("HTTPS_PROXY", "")
    env["TF_PLUGIN_CACHE_DIR"] = os.environ.get("TF_PLUGIN_CACHE_DIR", str(WORK / "providers"))
    Path(env["TF_PLUGIN_CACHE_DIR"]).mkdir(parents=True, exist_ok=True)
    result = subprocess.run([cli, "init"], cwd=directory, env=env, capture_output=True, text=True)
    if result.returncode:
        sys.exit(result.stdout + result.stderr)


def start_states(work, cli, provider):
    """What the cases start from: {name: (directory, resources in the cloud)}. Made with real applies."""
    empty = work / "start-empty"
    init(empty, cli, provider)
    live = Case("live", empty, work / "start-live", cli, {})
    live.apply(changes=None)
    drained = Case("drained", live.directory, work / "start-drained", cli, live.cloud.resources)
    drained.apply(changes=None, b=DRAINED)
    return {
        "empty": (empty, {}),
        "live": (live.directory, live.cloud.resources),
        "drained": (drained.directory, drained.cloud.resources),
    }


def run_case(name, start, function, work, cli):
    directory, resources = start
    case = Case(name, directory, work / name, cli, resources)
    try:
        function(case)
    except Failed as failure:
        case.failure = str(failure)
    except Exception:  # a mistake in the case: the other cases go on
        case.failure = traceback.format_exc()
    finally:
        case.cloud.stop()
    return case


def policy_messages(plan_files):
    """{plan file: messages}. One call for all plans, because a container needs a moment to start."""
    command = ["conftest"]
    if not shutil.which("conftest"):
        mounts = [f"--volume={path}:{path}:ro" for path in (WORK, POLICY.parent)]
        command = ["docker", "run", "--rm", *mounts, CONFTEST_IMAGE]
    command += ["test", "--output=json", f"--policy={POLICY}", *map(str, plan_files)]
    result = subprocess.run(command, capture_output=True, text=True)
    if not result.stdout.startswith("["):
        sys.exit(f"conftest failed. Install conftest or Docker, or use --no-policy.\n{result.stderr}")
    files = json.loads(result.stdout)
    return {Path(file["filename"]): [failure["msg"] for failure in file.get("failures") or []] for file in files}


def check_policy(case, messages):
    failures = []
    for step, plan_file, expected in case.plans:
        # Shorten a message to its expected first words, so that the rest is the difference
        actual = [next((words for words in expected if message.startswith(words)), message) for message in messages[plan_file]]
        if sorted(actual) != sorted(expected):
            failures.append(f"step {step}: policy messages {diff(sorted(expected), sorted(actual))}")
    return "\n".join(failures)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", default="terraform", help="terraform, tofu or a path to one of them")
    parser.add_argument("--provider", default="8.12.0", help="version of hashicorp/google")
    names = [name for name, _, _ in CASES]
    parser.add_argument("--case", action="append", choices=names, metavar="NAME", help="only this case, can be repeated")
    parser.add_argument("--no-policy", action="store_true", help="do not check policy/nat_gateway.rego")
    args = parser.parse_args()

    began = time.time()
    cli = shutil.which(args.cli) or parser.error(f"{args.cli} not found")
    cli = os.path.abspath(cli)
    work = WORK / f"{Path(cli).name}-{args.provider}"
    shutil.rmtree(work, ignore_errors=True)
    try:
        start = start_states(work, cli, args.provider)
    except Failed as failure:
        sys.exit(f"The start state for the cases failed.\n{failure}")
    selected = [case for case in CASES if not args.case or case[0] in args.case]
    with ThreadPoolExecutor(CASES_AT_ONCE) as pool:
        cases = list(pool.map(lambda case: run_case(case[0], start[case[1]], case[2], work, cli), selected))

    plan_files = [plan_file for case in cases for _, plan_file, _ in case.plans]
    if not args.no_policy and plan_files:
        messages = policy_messages(plan_files)
        for case in cases:
            case.failure = case.failure or check_policy(case, messages)

    for case in cases:
        print(f"{'FAIL' if case.failure else 'ok  '} {case.name}")
        if case.failure:
            print("     " + case.failure.replace("\n", "\n     ") + f"\n     see {case.directory}")
    failed = sum(1 for case in cases if case.failure)
    version = subprocess.run([cli, "version"], capture_output=True, text=True, env=environment()).stdout.splitlines()[0]
    print(f"{len(cases)} cases, {failed} failed, {version}, google {args.provider}, {time.time() - began:.0f} seconds")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
