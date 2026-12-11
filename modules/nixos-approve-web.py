"""Approve nixos branches from a phone: a passkey signs the merge commit as an OpenSSH webauthn-sk signature."""

import base64
import hashlib
import html
import json
import os
import secrets
import struct
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

REPO_URL = os.environ["REPO_URL"]
RP_ID = os.environ["RP_ID"]
ORIGIN = os.environ["ORIGIN"]
STATE = os.environ["STATE_DIRECTORY"]
SIGNERS = os.environ["ALLOWED_SIGNERS"]
SSH_KEYGEN = os.environ["SSH_KEYGEN"]
AUTHOR = os.environ["AUTHOR"]
PORT = int(os.environ["PORT"])
REGISTRATION = os.environ.get("REGISTRATION") == "1"

REPO = os.path.join(STATE, "repo.git")
CREDS = os.path.join(STATE, "credentials.json")
KEY_TYPE = b"sk-ecdsa-sha2-nistp256@openssh.com"
SIG_TYPE = b"webauthn-sk-ecdsa-sha2-nistp256@openssh.com"
GIT_ENV = {**os.environ, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "HOME": STATE}

lock = threading.Lock()
pending = {}


def git(*args, input=None, check=True):
    p = subprocess.run(["git", "-C", REPO, *args], input=input, capture_output=True, env=GIT_ENV)
    if check and p.returncode:
        raise RuntimeError(f"git {args[0]}: {p.stderr.decode(errors='replace').strip()}")
    return p


def out(*args):
    return git(*args).stdout.decode(errors="replace")


def fetch():
    if not os.path.isdir(REPO):
        subprocess.run(["git", "init", "-q", "--bare", REPO], check=True, env=GIT_ENV)
    git("fetch", "-q", "--prune", "--no-tags", REPO_URL, "+refs/heads/*:refs/remotes/origin/*")


def b64u(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def unb64u(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def sstr(b):
    return struct.pack(">I", len(b)) + b


def mpint(i):
    return sstr(i.to_bytes((i.bit_length() + 8) // 8, "big"))


def der_rs(der):
    """Splits an ASN.1 DER ECDSA signature into (r, s)."""
    if der[0] != 0x30:
        raise ValueError("bad signature")
    i = 3 if der[1] & 0x80 else 2
    vals = []
    for _ in range(2):
        if der[i] != 0x02:
            raise ValueError("bad signature")
        n = der[i + 1]
        vals.append(int.from_bytes(der[i + 2 : i + 2 + n], "big"))
        i += 2 + n
    return vals


def load_creds():
    try:
        with open(CREDS) as f:
            return json.load(f)
    except FileNotFoundError:
        return {}


def pubkey_blob(point):
    return sstr(KEY_TYPE) + sstr(b"nistp256") + sstr(point) + sstr(RP_ID.encode())


def tbs(payload):
    return b"SSHSIG" + sstr(b"git") + sstr(b"") + sstr(b"sha512") + sstr(hashlib.sha512(payload).digest())


def branches():
    main = out("rev-parse", "refs/remotes/origin/main").strip()
    rows = []
    for line in out("for-each-ref", "--sort=-committerdate", "--format=%(refname:lstrip=3) %(objectname) %(committerdate:relative)", "refs/remotes/origin/").splitlines():
        name, sha, when = line.split(" ", 2)
        if name in ("main", "HEAD"):
            continue
        ahead = int(out("rev-list", "--count", f"{main}..{sha}"))
        if ahead:
            rows.append((name, sha, when, ahead))
    return main, rows


def page(title, body):
    return f"""<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{html.escape(title)}</title><style>
body{{font:15px -apple-system,system-ui,sans-serif;margin:1em;max-width:60em}}
pre{{font:12px ui-monospace,monospace;overflow-x:auto;background:#f4f4f4;padding:.5em}}
button{{font-size:18px;padding:.6em 1.2em;margin:.5em 0}} .err{{color:#b00}} .ok{{color:#070}}
.add{{color:#070}} .del{{color:#b00}} a{{word-break:break-all}}
</style></head><body>{body}<script>
const b64u=b=>btoa(String.fromCharCode(...new Uint8Array(b))).replace(/\\+/g,'-').replace(/\\//g,'_').replace(/=+$/,'');
const unb64u=s=>Uint8Array.from(atob(s.replace(/-/g,'+').replace(/_/g,'/')),c=>c.charCodeAt(0));
async function post(u,d){{const r=await fetch(u,{{method:'POST',headers:{{'content-type':'application/json'}},body:JSON.stringify(d)}});const j=await r.json();if(!r.ok)throw new Error(j.error);return j}}
function say(t,c){{const e=document.getElementById('msg');e.className=c||'';e.textContent=t}}
</script></body></html>"""


def colour_diff(text):
    lines = []
    for ln in html.escape(text).splitlines():
        cls = "add" if ln.startswith("+") and not ln.startswith("+++") else "del" if ln.startswith("-") and not ln.startswith("---") else ""
        lines.append(f'<span class="{cls}">{ln}</span>' if cls else ln)
    return "\n".join(lines)


def index_page():
    with lock:
        fetch()
        main, rows = branches()
    items = "".join(
        f'<li><a href="/review?b={html.escape(n)}">{html.escape(n)}</a> — {a} commit{"s" if a != 1 else ""}, {html.escape(w)}</li>' for n, _, w, a in rows
    )
    body = f"<h1>nixos approvals</h1><p>main is <code>{main[:12]}</code>.</p>"
    body += f"<ul>{items}</ul>" if items else "<p>No branches ahead of main.</p>"
    if REGISTRATION:
        body += '<p><a href="/register">Register a passkey</a></p>'
    return page("nixos approvals", body)


def review_page(branch):
    with lock:
        fetch()
        base = out("rev-parse", "refs/remotes/origin/main").strip()
        tip = out("rev-parse", "--verify", f"refs/remotes/origin/{branch}^{{commit}}").strip()
        log = out("log", "--format=%h %s (%an, %ar)", f"{base}..{tip}")
        stat = out("diff", "--stat", f"{base}...{tip}")
        diff = out("diff", f"{base}...{tip}")
        behind = int(out("rev-list", "--count", f"{tip}..{base}"))
    if len(diff) > 400_000:
        diff = diff[:400_000] + "\n[... truncated ...]"
    e = html.escape
    note = f"<p>Branch is {behind} commit(s) behind main; approving merges it.</p>" if behind else ""
    body = f"""<h1>{e(branch)}</h1><p>Merge <code>{tip[:12]}</code> into main <code>{base[:12]}</code></p>{note}
<pre>{e(log)}</pre><pre>{e(stat)}</pre>
<details><summary>Full diff</summary><pre>{colour_diff(diff)}</pre></details>
<button id="go">Approve with passkey</button><p id="msg"></p>
<script>
document.getElementById('go').onclick=async()=>{{try{{
  say('Preparing merge commit…');
  const p=await post('/api/prepare',{{branch:{json.dumps(branch)},tip:{json.dumps(tip)},base:{json.dumps(base)}}});
  say('Waiting for passkey…');
  const c=await navigator.credentials.get({{publicKey:{{challenge:unb64u(p.challenge),rpId:{json.dumps(RP_ID)},
    allowCredentials:p.allow.map(id=>({{type:'public-key',id:unb64u(id)}})),userVerification:'required',timeout:120000}}}});
  const r=c.response;
  const f=await post('/api/finish',{{id:p.id,cred:b64u(c.rawId),authData:b64u(r.authenticatorData),
    clientData:b64u(r.clientDataJSON),sig:b64u(r.signature)}});
  say('Signed '+f.sha.slice(0,12)+'. Pushing to main…','ok');
  for(let i=0;i<30;i++){{await new Promise(r=>setTimeout(r,3000));
    const s=await post('/api/status',{{sha:f.sha}});
    if(s.pushed){{say('main is now '+f.sha.slice(0,12)+'. Deploy with: nixos-deploy','ok');return}}}}
  say('Signed '+f.sha.slice(0,12)+' but it is not on main yet; check nixos-approve-push on work.','err');
}}catch(e){{say(e.message,'err')}}}};
</script>"""
    return page(branch, body)


def register_page():
    body = f"""<h1>Register a passkey</h1><p>For <code>{html.escape(RP_ID)}</code>. Trusted only once its key is in
<code>home/core/signing-keys.nix</code> on main.</p><button id="go">Create passkey</button><p id="msg"></p><pre id="key"></pre>
<script>
document.getElementById('go').onclick=async()=>{{try{{
  const c=await navigator.credentials.create({{publicKey:{{rp:{{id:{json.dumps(RP_ID)},name:'nixos approve'}},
    user:{{id:crypto.getRandomValues(new Uint8Array(16)),name:'nixos-approve',displayName:'nixos approve ({html.escape(RP_ID.split('.')[0])})'}},
    challenge:crypto.getRandomValues(new Uint8Array(32)),pubKeyCredParams:[{{type:'public-key',alg:-7}}],
    authenticatorSelection:{{residentKey:'required',userVerification:'required'}},attestation:'none'}}}});
  const k=c.response.getPublicKey();
  if(!k)throw new Error('This browser did not return the public key.');
  const r=await post('/api/register',{{cred:b64u(c.rawId),spki:b64u(k)}});
  say('Registered. Add this to signing-keys.nix:','ok');document.getElementById('key').textContent=r.key;
}}catch(e){{say(e.message,'err')}}}};
</script>"""
    return page("Register a passkey", body)


def api_register(d):
    if not REGISTRATION:
        raise ValueError("registration is closed")
    spki = unb64u(d["spki"])
    if len(spki) != 91 or spki[26] != 0x04:
        raise ValueError("not a P-256 public key")
    point = spki[26:]
    creds = load_creds()
    if d["cred"] in creds:
        raise ValueError("this passkey is already registered")
    creds[d["cred"]] = b64u(point)
    tmp = CREDS + ".tmp"
    with open(tmp, "w") as f:
        json.dump(creds, f, indent=1)
    os.replace(tmp, CREDS)
    return {"key": KEY_TYPE.decode() + " " + base64.b64encode(pubkey_blob(point)).decode()}


def api_prepare(d):
    branch, tip, base = d["branch"], d["tip"], d["base"]
    with lock:
        fetch()
        if out("rev-parse", "refs/remotes/origin/main").strip() != base:
            raise ValueError("main moved; reload the page")
        if out("rev-parse", f"refs/remotes/origin/{branch}").strip() != tip:
            raise ValueError("branch moved; reload the page")
        p = git("merge-tree", "--write-tree", "--no-messages", base, tip, check=False)
        if p.returncode:
            raise ValueError("merge conflicts; rebase the branch onto main")
        tree = p.stdout.decode().split()[0]
    now = int(time.time())
    payload = (
        f"tree {tree}\nparent {base}\nparent {tip}\n"
        f"author {AUTHOR} {now} +0000\ncommitter {AUTHOR} {now} +0000\n\nMerge {branch}\n"
    ).encode()
    t = tbs(payload)
    pid = secrets.token_urlsafe(16)
    pending[pid] = (time.time(), payload, t)
    for k in [k for k, v in pending.items() if time.time() - v[0] > 600]:
        del pending[k]
    return {"id": pid, "challenge": b64u(t), "allow": list(load_creds())}


def api_finish(d):
    _, payload, t = pending.pop(d["id"])
    point = load_creds().get(d["cred"])
    if not point:
        raise ValueError("unknown passkey; register it first")
    auth, cd, der = unb64u(d["authData"]), unb64u(d["clientData"]), unb64u(d["sig"])
    c = json.loads(cd)
    if c.get("type") != "webauthn.get" or c.get("challenge") != b64u(t) or c.get("origin") != ORIGIN:
        raise ValueError("clientData does not match this request")
    if auth[:32] != hashlib.sha256(RP_ID.encode()).digest():
        raise ValueError("wrong RP ID")
    flags, counter = auth[32], struct.unpack(">I", auth[33:37])[0]
    r, s = der_rs(der)
    sig = sstr(SIG_TYPE) + sstr(mpint(r) + mpint(s)) + bytes([flags]) + struct.pack(">I", counter)
    sig += sstr(ORIGIN.encode()) + sstr(cd) + sstr(auth[37:])
    blob = b"SSHSIG" + struct.pack(">I", 1) + sstr(pubkey_blob(unb64u(point))) + sstr(b"git") + sstr(b"") + sstr(b"sha512") + sstr(sig)
    b = base64.b64encode(blob).decode()
    armored = ["-----BEGIN SSH SIGNATURE-----", *(b[i : i + 70] for i in range(0, len(b), 70)), "-----END SSH SIGNATURE-----"]
    head, rest = payload.split(b"\n\n", 1)
    obj = head + b"\ngpgsig " + "\n ".join(armored).encode() + b"\n\n" + rest
    with lock:
        sha = git("hash-object", "-t", "commit", "-w", "--stdin", input=obj).stdout.decode().strip()
        v = git(
            "-c", "gpg.format=ssh", "-c", f"gpg.ssh.allowedSignersFile={SIGNERS}", "-c", f"gpg.ssh.program={SSH_KEYGEN}",
            "verify-commit", sha, check=False,
        )
        if v.returncode:
            raise ValueError("signature not trusted: " + v.stderr.decode(errors="replace").strip())
        git("update-ref", "refs/approved/main", sha)
        tmp = os.path.join(STATE, "approved.tmp")
        with open(tmp, "w") as f:
            f.write(sha + "\n")
        os.replace(tmp, os.path.join(STATE, "approved"))
    return {"sha": sha}


def api_status(d):
    with lock:
        git("fetch", "-q", "--no-tags", REPO_URL, "+refs/heads/main:refs/remotes/origin/main")
        main = out("rev-parse", "refs/remotes/origin/main").strip()
    return {"pushed": main == d["sha"]}


class Handler(BaseHTTPRequestHandler):
    def send(self, code, body, ctype):
        data = body.encode()
        self.send_response(code)
        self.send_header("content-type", ctype)
        self.send_header("content-length", str(len(data)))
        self.send_header("cache-control", "no-store")
        self.send_header("content-security-policy", "default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; frame-ancestors 'none'")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        u = urlparse(self.path)
        try:
            if u.path == "/":
                return self.send(200, index_page(), "text/html; charset=utf-8")
            if u.path == "/review":
                return self.send(200, review_page(parse_qs(u.query)["b"][0]), "text/html; charset=utf-8")
            if u.path == "/register" and REGISTRATION:
                return self.send(200, register_page(), "text/html; charset=utf-8")
            self.send(404, "not found", "text/plain")
        except Exception as e:
            self.send(500, page("error", f'<p class="err">{html.escape(str(e))}</p>'), "text/html; charset=utf-8")

    def do_POST(self):
        routes = {"/api/register": api_register, "/api/prepare": api_prepare, "/api/finish": api_finish, "/api/status": api_status}
        fn = routes.get(urlparse(self.path).path)
        if not fn:
            return self.send(404, '{"error":"not found"}', "application/json")
        try:
            d = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))))
            self.send(200, json.dumps(fn(d)), "application/json")
        except Exception as e:
            self.send(400, json.dumps({"error": str(e)}), "application/json")


ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
