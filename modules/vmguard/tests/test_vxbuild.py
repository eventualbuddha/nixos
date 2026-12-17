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
os.environ.pop("GH_PAT", None)  # vxbuild must load without a credential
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

OUTER, INNER = ("192.168.125.1", 8080), ("192.168.125.1", 8081)
os.environ["VMGUARD_INNER_PORT"] = "8081"

def run(gf, host, path, method="GET", body=b"", port=OUTER, hook="request", header=None):
    base = path.split("?")[0]
    flow = types.SimpleNamespace(request=types.SimpleNamespace(
        pretty_host=header or host, host=host, method=method, path=path, path_components=[c for c in base.split("/") if c],
        query={}, headers={}, get_content=lambda: body), client_conn=types.SimpleNamespace(sockname=port))
    flow.response = None
    if hook == "http_connect":
        gf.EgressFilter().http_connect(flow)
        return "deny" if flow.response is not None else "allow"
    gf.EgressFilter().request(flow)
    return "deny" if flow.response is not None else "allow"

def pkt(line):
    return b"%04x" % (len(line) + 4) + line
def push_body(ref):
    return pkt(f"{'0'*40} {'a'*40} {ref}".encode() + b"\0report-status\n") + b"0000PACK"

for observe in (False, True):
    gf = load(observe)
    t = "obs" if observe else "strict"
    check(f"{t}/write_orgs", gf.WRITE_ORGS, set())
    check(f"{t}/no_pat", (gf.PAT, gf.AUTH), (None, None))
    check(f"{t}/no_github_handlers", gf.HOST_HANDLERS, {})
    # plain HTTP to GitHub is GET/HEAD only; HTTPS is tunnelled and checked at CONNECT below
    check(f"{t}/push_votingworks", run(gf, "github.com", "/votingworks/vxsuite-build-system/git-receive-pack", "POST", push_body("refs/heads/x")), "deny")
    check(f"{t}/api_write_votingworks", run(gf, "api.github.com", "/repos/votingworks/vxsuite-build-system/pulls", "POST"), "deny")
    check(f"{t}/clone_public", run(gf, "github.com", "/torvalds/linux/info/refs?service=git-upload-pack"), "allow")
    check(f"{t}/circleci_gone", run(gf, "circleci.com", "/api/v2/me", "GET"), "deny" if not observe else "allow")
    check(f"{t}/copilot_post_gone", run(gf, "api.githubcopilot.com", "/chat/completions", "POST"), "deny")
    check(f"{t}/launchpad_post_gone", run(gf, "launch.moonrepo.app", "/moon/check_version", "POST"), "deny")
    check(f"{t}/vxsuite_ro_host", run(gf, "registry.npmjs.org.evil.com", "/react"), "allow" if observe else "deny")
    check(f"{t}/listed_npm", run(gf, "registry.npmjs.org", "/react"), "allow")
    check(f"{t}/listed_npm_put", run(gf, "registry.npmjs.org", "/react", "PUT"), "deny")
    check(f"{t}/unknown_get", run(gf, "example.org", "/"), "allow" if observe else "deny")
    check(f"{t}/listed_get", run(gf, "deb.debian.org", "/debian/dists/bookworm/Release"), "allow")
    check(f"{t}/listed_post", run(gf, "deb.debian.org", "/x", "POST"), "deny")
    check(f"{t}/umu_mirror", run(gf, "laotzu.ftp.acc.umu.se", "/cdimage/x.iso"), "allow")
    check(f"{t}/umu_lookalike", run(gf, "laotzu.ftp.acc.umu.se.evil.com", "/x"), "allow" if observe else "deny")
    check(f"{t}/unknown_put", run(gf, "example.com", "/x", "PUT"), "deny")

    # nested build VMs: tunnelled, never bumped, never credentialed
    check(f"{t}/inner_connect", run(gf, "github.com", "", "CONNECT", port=INNER, hook="http_connect"), "allow")
    check(f"{t}/inner_connect_unlisted", run(gf, "example.org", "", "CONNECT", port=INNER, hook="http_connect"), "allow" if observe else "deny")
    check(f"{t}/inner_connect_proxy_itself", run(gf, "192.168.125.1", "", "CONNECT", port=INNER, hook="http_connect"), "allow" if observe else "deny")
    for h in ("github.com", "api.github.com", "codeload.github.com", "registry.npmjs.org", "api.anthropic.com", "chatgpt.com", "laotzu.ftp.acc.umu.se"):
        check(f"{t}/outer_connect_{h}", run(gf, h, "", "CONNECT", hook="http_connect"), "allow")
    check(f"{t}/outer_connect_unlisted", run(gf, "example.org", "", "CONNECT", hook="http_connect"), "allow" if observe else "deny")
    check(f"{t}/outer_connect_lookalike", run(gf, "github.com.evil.com", "", "CONNECT", hook="http_connect"), "allow" if observe else "deny")
    check(f"{t}/outer_connect_spoofed", run(gf, "evil.com", "", "CONNECT", hook="http_connect", header="github.com"), "deny")
    check(f"{t}/inner_connect_spoofed", run(gf, "evil.com", "", "CONNECT", port=INNER, hook="http_connect", header="github.com"), "deny")
    check(f"{t}/outer_http_spoofed", run(gf, "evil.com", "/", header="deb.debian.org"), "deny")
    check(f"{t}/inner_http_get", run(gf, "votingworks-apt-snapshots.s3.us-west-2.amazonaws.com", "/x", port=INNER), "allow")
    check(f"{t}/inner_http_unlisted", run(gf, "example.org", "/x", port=INNER), "allow" if observe else "deny")
    for h in ("xlibre-deb.github.io", "www.openssl.org", "cloud.debian.org", "update.code.visualstudio.com",
              "vscode.download.prss.microsoft.com", "pkgs.tailscale.com", "www.postgresql.org",
              "apt.postgresql.org", "apt-archive.postgresql.org"):
        check(f"{t}/inner_connect_{h}", run(gf, h, "", "CONNECT", port=INNER, hook="http_connect"), "allow")
        check(f"{t}/outer_{h}", run(gf, h, "/"), "allow")
    check(f"{t}/inner_http_post", run(gf, "example.com", "/x", "POST", port=INNER), "deny")
    ch = types.SimpleNamespace(context=types.SimpleNamespace(client=types.SimpleNamespace(sockname=INNER)), ignore_connection=False)
    gf.EgressFilter().tls_clienthello(ch)
    check(f"{t}/inner_tls_passthrough", ch.ignore_connection, True)
    co = types.SimpleNamespace(context=types.SimpleNamespace(client=types.SimpleNamespace(sockname=OUTER)), ignore_connection=False)
    gf.EgressFilter().tls_clienthello(co)
    check(f"{t}/outer_tls_tunnelled", co.ignore_connection, True)
    hdrs = {}
    f = types.SimpleNamespace(request=types.SimpleNamespace(pretty_host="github.com", host="github.com", method="GET", path="/votingworks/vxsuite",
        path_components=["votingworks", "vxsuite"], query={}, headers=hdrs), client_conn=types.SimpleNamespace(sockname=INNER), response=None)
    gf.EgressFilter().request(f)
    check(f"{t}/inner_github_no_pat", "authorization" in hdrs, False)
    for h in ("github.com", "api.github.com", "codeload.github.com"):
        hdrs = {}
        f = types.SimpleNamespace(request=types.SimpleNamespace(pretty_host=h, host=h, method="GET", path="/votingworks/vxsuite",
            path_components=["votingworks", "vxsuite"], query={}, headers=hdrs), client_conn=types.SimpleNamespace(sockname=OUTER), response=None)
        gf.EgressFilter().request(f)
        check(f"{t}/outer_{h}_no_pat", (f.response is None, "authorization" in hdrs), (True, False))

# an error at CONNECT denies the tunnel (NOTES 80)
gf = load(False)
def _raise(host):
    raise ValueError("boom")
gf._is_read_only_host = _raise
check("fc80/connect_raises", run(gf, "github.com", "", "CONNECT", hook="http_connect"), "deny")
check("fc80/request_raises", run(gf, "deb.debian.org", "/debian/"), "deny")

print(f"\n{'ALL PASS' if _fails == 0 else str(_fails) + ' FAILED'}")
sys.exit(1 if _fails else 0)
