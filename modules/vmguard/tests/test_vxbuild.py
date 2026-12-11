#!/usr/bin/env python3
"""Offline tests for the vxbuild profile of egress_filter.py (NOTES 73); see test_filter.py for how to run."""
import types, sys, os, importlib.util

HERE = os.path.dirname(os.path.abspath(__file__))
ADDON = os.path.normpath(os.path.join(HERE, "..", "egress_filter.py"))

mit = types.ModuleType("mitmproxy")
http = types.ModuleType("mitmproxy.http")
http.Response = type("R", (), {"make": staticmethod(lambda *a, **k: object())})
mit.http = http
sys.modules["mitmproxy"] = mit
sys.modules["mitmproxy.http"] = http
os.environ.setdefault("GH_PAT", "dummy-pat-for-tests")
os.environ.setdefault("VMGUARD_DENYLOG", os.path.join(HERE, "test-requests.log"))
os.environ["VMGUARD_PROFILE"] = "vxbuild"

def load(observe):
    os.environ["VMGUARD_OBSERVE"] = "1" if observe else "0"
    spec = importlib.util.spec_from_file_location(f"gf_{observe}", ADDON)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m

_fails = 0
def check(name, got, want):
    global _fails
    ok = got == want
    _fails += not ok
    print(f"[{'PASS' if ok else 'FAIL'}] {name}: {got!r}" + ("" if ok else f"  (want {want!r})"))

def run(gf, host, path, method="GET", body=b""):
    base = path.split("?")[0]
    flow = types.SimpleNamespace(request=types.SimpleNamespace(
        pretty_host=host, method=method, path=path, path_components=[c for c in base.split("/") if c],
        query={}, headers={}, get_content=lambda: body))
    flow.response = None
    gf.EgressFilter().request(flow)
    return "deny" if flow.response is not None else "allow"

def pkt(line):
    return b"%04x" % (len(line) + 4) + line
def push_body(ref):
    return pkt(f"{'0'*40} {'a'*40} {ref}".encode() + b"\0report-status\n") + b"0000PACK"

for observe in (False, True):
    gf = load(observe)
    t = "obs" if observe else "strict"
    check(f"{t}/write_orgs", gf.WRITE_ORGS, {"votingworks"})
    check(f"{t}/push_votingworks", run(gf, "github.com", "/votingworks/vxsuite-build-system/git-receive-pack", "POST", push_body("refs/heads/x")), "allow")
    check(f"{t}/push_eventualbuddha", run(gf, "github.com", "/eventualbuddha/nixos/git-receive-pack", "POST", push_body("refs/heads/x")), "deny")
    check(f"{t}/push_other_org", run(gf, "github.com", "/torvalds/linux/git-receive-pack", "POST", push_body("refs/heads/x")), "deny")
    check(f"{t}/api_write_eventualbuddha", run(gf, "api.github.com", "/repos/eventualbuddha/nixos/pulls", "POST"), "deny")
    check(f"{t}/api_write_votingworks", run(gf, "api.github.com", "/repos/votingworks/vxsuite-build-system/pulls", "POST"), "allow")
    check(f"{t}/clone_public", run(gf, "github.com", "/torvalds/linux/info/refs?service=git-upload-pack"), "allow")
    check(f"{t}/circleci_gone", run(gf, "circleci.com", "/api/v2/me", "GET"), "deny" if not observe else "allow")
    check(f"{t}/copilot_post_gone", run(gf, "api.githubcopilot.com", "/chat/completions", "POST"), "deny")
    check(f"{t}/launchpad_post_gone", run(gf, "launch.moonrepo.app", "/moon/check_version", "POST"), "deny")
    check(f"{t}/vxsuite_ro_host", run(gf, "registry.npmjs.org", "/react"), "allow" if observe else "deny")
    check(f"{t}/unknown_get", run(gf, "deb.debian.org", "/debian/dists/bookworm/Release"), "allow" if observe else "deny")
    check(f"{t}/unknown_post", run(gf, "deb.debian.org", "/x", "POST"), "deny")
    check(f"{t}/unknown_put", run(gf, "example.com", "/x", "PUT"), "deny")

print(f"\n{'ALL PASS' if _fails == 0 else str(_fails) + ' FAILED'}")
sys.exit(1 if _fails else 0)
