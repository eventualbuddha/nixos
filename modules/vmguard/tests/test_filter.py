#!/usr/bin/env python3
"""Offline unit tests for egress_filter.py.

No mitmproxy install and no network needed: we stub the `mitmproxy` module and mock the
node-ID -> org resolver. The host has no system python, so run it through nix-shell:
  nix-shell -p python3 --run 'GH_PAT=dummy VMGUARD_DENYLOG=/tmp/t.log python3 tests/test_filter.py'
"""
import types, sys, json, os, importlib.util

HERE = os.path.dirname(os.path.abspath(__file__))
ADDON = os.path.normpath(os.path.join(HERE, "..", "egress_filter.py"))  # was ../artifacts/ in the Fedora staging layout

# --- stub mitmproxy so the addon imports standalone ---
mit = types.ModuleType("mitmproxy")
http = types.ModuleType("mitmproxy.http")
class _Resp:
    @staticmethod
    def make(*a, **k):
        return object()
http.Response = _Resp
mit.http = http
sys.modules["mitmproxy"] = mit
sys.modules["mitmproxy.http"] = http

# the addon reads these at import time
os.environ.setdefault("GH_PAT", "dummy-pat-for-tests")
os.environ.setdefault("CIRCLE_TOKEN", "dummy-circle-token-for-tests")
os.environ.setdefault("VMGUARD_DENYLOG", os.path.join(HERE, "test-requests.log"))

spec = importlib.util.spec_from_file_location("gf", ADDON)
gf = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gf)

# grabbed before decide() below monkey-patches the module attribute away
_real_resolve = gf._resolve_owners
# merge ops whose owner could hold a protected repo look the repo up; default to a non-protected one
gf._resolve_repos = lambda ids: {"eventualbuddha/scratch"}

_fails = 0
def check(name, got, want):
    global _fails
    ok = got == want
    if not ok:
        _fails += 1
    print(f"[{'PASS' if ok else 'FAIL'}] {name}: {got!r}" + ("" if ok else f"  (want {want!r})"))

# ---- scanner: string/bracket-aware top-level mutation field extraction ----
S = gf._scan_mutation_fields
check("scan/read",            S("query($o:String!){repository(owner:$o){id}}"), (False, []))
check("scan/shorthand",       S("{viewer{login}}"), (False, []))
check("scan/create_pr",       S("mutation X($i:CreatePullRequestInput!){createPullRequest(input:$i){pullRequest{id}}}"), (True, ["createPullRequest"]))
check("scan/alias",           S("mutation{cp: createPullRequest(input:$i){pullRequest{id}}}"), (True, ["createPullRequest"]))
check("scan/two_fields",      S("mutation{createIssue(input:$a){issue{id}} deleteRepository(input:$b){clientMutationId}}"), (True, ["createIssue", "deleteRepository"]))
check("scan/brace_in_string", S('mutation{createIssue(input:{title:"a{b}c",body:"}}}"}){issue{id}}}'), (True, ["createIssue"]))
check("scan/word_in_string",  S('query{search(query:"mutation deleteRepository",type:ISSUE,first:1){issueCount}}'), (False, []))
# the exact document gh sends for `pr edit --add-reviewer` (named op + typed variable)
check("scan/request_reviews_by_login",
      S("mutation RequestReviewsByLogin($input:RequestReviewsByLoginInput!){requestReviewsByLogin(input: $input){clientMutationId}}"),
      (True, ["requestReviewsByLogin"]))

# ---- decision: op-allowlist AND org-resolution (resolver mocked) ----
def _decide_full(query, variables, owners):
    gf._resolve_owners = lambda ids: owners
    flow = types.SimpleNamespace(request=types.SimpleNamespace(
        get_text=lambda: json.dumps({"query": query, "variables": variables or {}}),
        path="/graphql", method="POST"))
    return gf.graphql_decision(flow)

def decide(query, variables, owners):
    return _decide_full(query, variables, owners)[0]

def why(query, variables, owners):
    """the 'why' the deny log will now carry — the diagnostic added in NOTES 23"""
    return _decide_full(query, variables, owners)[1].get("why")

check("decide/read",              decide('query{repository(owner:"x"){id}}', {}, None), "read")
check("decide/pr_allowed",        decide("mutation{createPullRequest(input:$i){pullRequest{id}}}", {"input": {"repositoryId": "R_1"}}, {"votingworks"}), "mutation-ok")
check("decide/pr_forbidden_org",  decide("mutation{createPullRequest(input:$i){pullRequest{id}}}", {"input": {"repositoryId": "R_9"}}, {"torvalds"}), "deny")
check("decide/merge_allowed",     decide("mutation{mergePullRequest(input:$i){pullRequest{merged}}}", {"input": {"pullRequestId": "PR_1"}}, {"votingworks"}), "mutation-ok")
check("decide/merge_forbidden",   decide("mutation{mergePullRequest(input:$i){pullRequest{merged}}}", {"input": {"pullRequestId": "PR_9"}}, {"torvalds"}), "deny")
check("decide/automerge_allowed", decide("mutation{enablePullRequestAutoMerge(input:$i){clientMutationId}}", {"input": {"pullRequestId": "PR_1"}}, {"eventualbuddha"}), "mutation-ok")
# merge variants added 2026-08-10 (NOTES 31) — same org gate as mergePullRequest
check("decide/merge_async_allowed",   decide("mutation{mergePullRequestAsync(input:$i){clientMutationId}}", {"input": {"pullRequestId": "PR_1"}}, {"votingworks"}), "mutation-ok")
check("decide/merge_async_forbidden", decide("mutation{mergePullRequestAsync(input:$i){clientMutationId}}", {"input": {"pullRequestId": "PR_9"}}, {"torvalds"}), "deny")
# InStack names several PRs: ALL of them must land in WRITE_ORGS, not just one
check("decide/merge_stack_allowed",   decide("mutation{mergePullRequestsInStack(input:$i){clientMutationId}}", {"input": {"pullRequestIds": ["PR_1", "PR_2"]}}, {"votingworks"}), "mutation-ok")
check("decide/merge_stack_mixed_org", decide("mutation{mergePullRequestsInStack(input:$i){clientMutationId}}", {"input": {"pullRequestIds": ["PR_1", "PR_9"]}}, {"votingworks", "torvalds"}), "deny")
# gh pr review
check("decide/add_review_allowed",   decide("mutation{addPullRequestReview(input:$i){clientMutationId}}", {"input": {"pullRequestId": "PR_1", "body": "lgtm"}}, {"votingworks"}), "mutation-ok")
check("decide/add_review_forbidden", decide("mutation{addPullRequestReview(input:$i){clientMutationId}}", {"input": {"pullRequestId": "PR_9", "body": "lgtm"}}, {"torvalds"}), "deny")
# resolve a review conversation (NOTES 38) — the exact document seen 11 times in the deny log.
# threadId is a PRRT_ node id, hence the new _RESOLVE_Q fragment; the org gate is unchanged.
check("decide/resolve_thread_allowed",   decide("mutation{resolveReviewThread(input:$i){thread{isResolved}}}", {"input": {"threadId": "PRRT_1"}}, {"votingworks"}), "mutation-ok")
check("decide/resolve_thread_forbidden", decide("mutation{resolveReviewThread(input:$i){thread{isResolved}}}", {"input": {"threadId": "PRRT_9"}}, {"torvalds"}), "deny")
# threadId must be COLLECTED as a node id, or the mutation resolves no target and fails closed
check("decide/resolve_thread_collects_id", sorted(gf._collect_node_ids([{"variables": {"input": {"threadId": "PRRT_1", "clientMutationId": "abc"}}}])), ["PRRT_1"])
check("decide/resolve_thread_no_target",  decide("mutation{resolveReviewThread(input:$i){thread{isResolved}}}", {"input": {"threadId": "PRRT_1"}}, set()), "deny")
# the inverse was deliberately left out, so it must still be denied by op
check("decide/unresolve_denied",         decide("mutation{unresolveReviewThread(input:$i){thread{isResolved}}}", {"input": {"threadId": "PRRT_1"}}, {"votingworks"}), "deny")
check("decide/unresolve_why",            why("mutation{unresolveReviewThread(input:$i){thread{isResolved}}}", {"input": {"threadId": "PRRT_1"}}, {"votingworks"}), "op not in allowlist")
# reply to a review thread (NOTES 41) — the other half of the address/reply/resolve loop
check("decide/thread_reply_allowed",   decide("mutation{addPullRequestReviewThreadReply(input:$i){comment{id}}}", {"input": {"pullRequestReviewThreadId": "PRRT_1", "body": "done in abc123"}}, {"votingworks"}), "mutation-ok")
check("decide/thread_reply_forbidden", decide("mutation{addPullRequestReviewThreadReply(input:$i){comment{id}}}", {"input": {"pullRequestReviewThreadId": "PRRT_9", "body": "x"}}, {"torvalds"}), "deny")
# its optional pullRequestReviewId is collected too, so BOTH ids must land in an allowed org
check("decide/thread_reply_two_ids",   gf._collect_node_ids([{"variables": {"input": {"pullRequestReviewThreadId": "PRRT_1", "pullRequestReviewId": "PRR_1", "body": "x"}}}]), {"PRRT_1", "PRR_1"})
# these three already-allowed mutations can carry a milestoneId; before NOTES 41 that failed closed
check("decide/milestone_collected",    sorted(gf._collect_node_ids([{"variables": {"input": {"pullRequestId": "PR_1", "milestoneId": "MI_1"}}}])), ["MI_1", "PR_1"])
check("decide/delete_repo_denied", decide("mutation{deleteRepository(input:$i){clientMutationId}}", {"input": {"repositoryId": "R_1"}}, {"votingworks"}), "deny")
check("decide/gist_denied",       decide("mutation{createGist(input:$i){gist{url}}}", {"input": {"files": []}}, set()), "deny")
check("decide/sneaky_2nd_field",  decide("mutation{createIssue(input:$a){issue{id}} deleteRepository(input:$b){clientMutationId}}", {"input": {"repositoryId": "R_1"}}, {"votingworks"}), "deny")
check("decide/mixed_org_batch",   decide("mutation{addLabelsToLabelable(input:$i){clientMutationId}}", {"labelableId": "I_1", "labelIds": ["L_1"]}, {"votingworks", "torvalds"}), "deny")
check("decide/unresolvable_id",   decide("mutation{createIssue(input:$i){issue{id}}}", {"input": {"repositoryId": "bad"}}, None), "deny")
# the real `gh pr edit --add-reviewer` request, verbatim from its debug output: reviewers are
# LOGIN strings, so pullRequestId is the only node id and the org gate keys off it as usual
_GH_REVIEW_Q = "mutation RequestReviewsByLogin($input:RequestReviewsByLoginInput!){requestReviewsByLogin(input: $input){clientMutationId}}"
_GH_REVIEW_V = {"input": {"pullRequestId": "PR_kwDOEaKHaM76r4Ba", "userLogins": ["kofi-q"],
                          "botLogins": [], "teamSlugs": [], "union": False}}
check("decide/gh_add_reviewer",      decide(_GH_REVIEW_Q, _GH_REVIEW_V, {"votingworks"}), "mutation-ok")
check("decide/gh_add_reviewer_org",  decide(_GH_REVIEW_Q, _GH_REVIEW_V, {"torvalds"}), "deny")
# only the PR id is collected — reviewer logins are not node ids and must not reach the resolver
check("ids/gh_add_reviewer", sorted(gf._collect_node_ids([{"variables": _GH_REVIEW_V}])), ["PR_kwDOEaKHaM76r4Ba"])
# requestReviews (node-id form): allowed too, and its reviewer ids must not break the org check
check("decide/reviewers_allowed", decide("mutation{requestReviews(input:$i){clientMutationId}}", {"input": {"pullRequestId": "PR_1", "userIds": ["U_1"], "union": True}}, {"votingworks"}), "mutation-ok")
check("decide/reviewers_forbidden_org", decide("mutation{requestReviews(input:$i){clientMutationId}}", {"input": {"pullRequestId": "PR_9", "userIds": ["U_1"]}}, {"torvalds"}), "deny")
# a mutation whose ids resolve to NO target org (only principals) must fail closed
check("decide/reviewers_no_target", decide("mutation{requestReviews(input:$i){clientMutationId}}", {"input": {"pullRequestId": "PR_1", "userIds": ["U_1"]}}, set()), "deny")
# the op allowlist still binds: an unlisted op with the same variable shape stays denied
check("decide/reviewers_op_not_allowed", decide("mutation{removeEnterpriseAdmin(input:$i){clientMutationId}}", {"input": {"pullRequestId": "PR_1", "userIds": ["U_1"]}}, {"votingworks"}), "deny")

# ---- _collect_node_ids: real node ids only; look-alike keys must not reach the resolver ----
# (a bogus id makes GitHub return null, which fails the whole mutation closed — see NOTES 23)
C = lambda v: sorted(gf._collect_node_ids([{"variables": v}]))
check("ids/basic",        C({"input": {"pullRequestId": "PR_1"}}), ["PR_1"])
check("ids/list",         C({"input": {"userIds": ["U_1", "U_2"]}}), ["U_1", "U_2"])
check("ids/plain_id",     C({"id": "R_1"}), ["R_1"])
check("ids/skips_sha",    C({"input": {"pullRequestId": "PR_1", "expectedHeadOid": "a1b2c3"}}), ["PR_1"])
check("ids/skips_echo",   C({"input": {"pullRequestId": "PR_1", "clientMutationId": "abc"}}), ["PR_1"])
check("ids/skips_bare_oid", C({"input": {"oid": "deadbeef"}}), [])
# `gh pr merge` sends the SHA guard: op allowed, org fine, must no longer fail closed
check("decide/merge_with_oid",
      decide("mutation{mergePullRequest(input:$i){pullRequest{merged}}}",
             {"input": {"pullRequestId": "PR_1", "expectedHeadOid": "a1b2c3d4"}}, {"votingworks"}), "mutation-ok")
check("decide/merge_with_oid_bad_org",
      decide("mutation{mergePullRequest(input:$i){pullRequest{merged}}}",
             {"input": {"pullRequestId": "PR_9", "expectedHeadOid": "a1b2c3d4"}}, {"torvalds"}), "deny")

# ---- deny detail: the log must name the failing op/org, not just "denied" ----
check("why/op_not_allowed",  why("mutation{deleteRepository(input:$i){clientMutationId}}", {"input": {"repositoryId": "R_1"}}, {"votingworks"}), "op not in allowlist")
check("why/bad_org",         why("mutation{createPullRequest(input:$i){pullRequest{id}}}", {"input": {"repositoryId": "R_9"}}, {"torvalds"}), "org not permitted")
check("why/no_target",       why("mutation{requestReviews(input:$i){clientMutationId}}", {"input": {"userIds": ["U_1"]}}, set()), "no resolvable target org")
check("why/unresolvable",    why("mutation{createIssue(input:$i){issue{id}}}", {"input": {"repositoryId": "bad"}}, None), "no resolvable target org")
check("why/unparseable",     why("mutation{createIssue(input:$i){issue{id}", {}, {"votingworks"}), "unparseable graphql")
check("why/allowed_is_clean",_decide_full("mutation{createPullRequest(input:$i){pullRequest{id}}}", {"input": {"repositoryId": "R_1"}}, {"votingworks"})[1],
      {"ops": ["createPullRequest"], "orgs": ["votingworks"]})
# the exact op name must reach the log, so a future widen needs no guessing
check("why/names_the_op",    _decide_full("mutation{deleteRepository(input:$i){clientMutationId}}", {"input": {"repositoryId": "R_1"}}, {"votingworks"})[1].get("bad_ops"),
      ["deleteRepository"])
check("why/names_the_org",   _decide_full("mutation{createPullRequest(input:$i){pullRequest{id}}}", {"input": {"repositoryId": "R_9"}}, {"torvalds"})[1].get("bad_orgs"),
      ["torvalds"])
# a read carries no detail at all
check("why/read_no_detail",  _decide_full('query{repository(owner:"x"){id}}', {}, None)[1], {})

# ---- _resolve_owners: principal nodes are skipped, unknown typenames still fail closed ----
# (decide() mocks the resolver out; here we drive the REAL one with a stubbed HTTP round-trip,
# so the node-classification logic itself is under test)
def resolve(nodes):
    class _R:
        def __enter__(s): return s
        def __exit__(s, *a): return False
        def read(s): return json.dumps({"data": {"nodes": nodes}}).encode()
    gf._DIRECT = types.SimpleNamespace(open=lambda req, timeout=None: _R())
    return _real_resolve({"X_1"})

check("resolve/pr_target",   resolve([{"__typename": "PullRequest", "repository": {"owner": {"login": "votingworks"}}}]), {"votingworks"})
check("resolve/skips_user",  resolve([{"__typename": "PullRequest", "repository": {"owner": {"login": "votingworks"}}},
                                      {"__typename": "User"}]), {"votingworks"})
check("resolve/skips_team_bot", resolve([{"__typename": "Repository", "owner": {"login": "eventualbuddha"}},
                                        {"__typename": "Team"}, {"__typename": "Bot"}]), {"eventualbuddha"})
check("resolve/only_principals", resolve([{"__typename": "User"}, {"__typename": "Bot"}]), set())
check("resolve/unknown_type",  resolve([{"__typename": "Enterprise"}]), None)

# ---- inline node ids (NOTES 39): args written into the document, not passed in `variables` ----
IN = gf._scan_inline_node_ids
check("inline/thread_id",     IN('mutation{resolveReviewThread(input:{threadId:"PRRT_1"}){thread{isResolved}}}'), ({"PRRT_1"}, True))
check("inline/nested_input",  IN('mutation{addComment(input:{subjectId:"PR_1",body:"hi"}){clientMutationId}}'), ({"PR_1"}, True))
check("inline/id_list",       IN('mutation{addLabelsToLabelable(input:{labelableId:"I_1",labelIds:["LA_1","LA_2"]}){clientMutationId}}'), ({"I_1", "LA_1", "LA_2"}, True))
# same key rule as the variables walk, so these two are skipped for the same reasons
check("inline/cmid_skipped",  IN('mutation{closeIssue(input:{issueId:"I_1",clientMutationId:"abc"}){clientMutationId}}'), ({"I_1"}, True))
check("inline/oid_skipped",   IN('mutation{mergePullRequest(input:{pullRequestId:"PR_1",expectedHeadOid:"deadbeef"}){clientMutationId}}'), ({"PR_1"}, True))
# a body that merely QUOTES a node id is not a target — otherwise the comment would be denied
check("inline/body_not_id",   IN('mutation{addComment(input:{body:"see PR_9 in torvalds/linux"}){clientMutationId}}'), (set(), True))
check("inline/cursor_not_id", IN('mutation{a(id:"R_1"){b(after:"CURSOR_X"){c}}}'), ({"R_1"}, True))
# string-aware: an id-looking key inside a string literal is not a key
check("inline/quote_in_str",  IN('mutation{addComment(input:{body:"a \\"subjectId:\\" b",subjectId:"PR_1"}){clientMutationId}}'), ({"PR_1"}, True))
# the parameterized form has nothing inline, which is why the variables walk still exists
check("inline/vars_form",     IN('mutation X($i:AddCommentInput!){addComment(input:$i){clientMutationId}}'), (set(), True))
# structural surprises fail closed
check("inline/unterminated",  IN('mutation{addComment(input:{subjectId:"PR_1}){x}}')[1], False)
# plural exclusion mirrors the singular one: a LIST of git SHAs names no target either
check("inline/oids_skipped",  IN('mutation{x(input:{commitOids:["deadbeef","cafe1234"],pullRequestId:"PR_1"}){y}}'), ({"PR_1"}, True))
# a batched body: inline ids are collected from every item, not just the first
check("inline/batch", sorted(gf._scan_inline_node_ids('mutation{closeIssue(input:{issueId:"I_1"}){x}}')[0]
                          | gf._scan_inline_node_ids('mutation{closeIssue(input:{issueId:"I_2"}){x}}')[0]), ["I_1", "I_2"])

# end-to-end, with a resolver that answers PER ID — so a decoy cannot stand in for a real target
def _decide_ids(query, variables, owner_of):
    gf._resolve_owners = lambda ids: ({owner_of[i] for i in ids}
                                      if ids and all(i in owner_of for i in ids) else None)
    flow = types.SimpleNamespace(request=types.SimpleNamespace(
        get_text=lambda: json.dumps({"query": query, "variables": variables or {}}),
        path="/graphql", method="POST"))
    return gf.graphql_decision(flow)[0]

_OWN = {"PR_ok": "votingworks", "PRRT_ok": "votingworks", "PR_evil": "torvalds"}
# THE BYPASS this scanner closes: benign id in `variables`, real target inline. Before NOTES 39
# only the decoy was resolved, so this returned "mutation-ok" and wrote to another org.
check("inline/decoy_denied",  _decide_ids('mutation{addComment(input:{subjectId:"PR_evil",body:"x"}){clientMutationId}}', {"id": "PR_ok"}, _OWN), "deny")
# an inline target inside WRITE_ORGS still works — the point is that it is now CHECKED, not shut
check("inline/inline_allowed", _decide_ids('mutation{addComment(input:{subjectId:"PR_ok",body:"x"}){clientMutationId}}', {}, _OWN), "mutation-ok")
# and the requested capability, in the exact shape the deny log showed (NOTES 38/39)
check("inline/thread_inline_ok", _decide_ids('mutation{resolveReviewThread(input:{threadId:"PRRT_ok"}){thread{isResolved}}}', {}, _OWN), "mutation-ok")
# n_ids on the deny separates "found no target at all" from "resolver rejected the ids"
check("inline/decoy_denied_2", _decide_ids('mutation{closeIssue(input:{issueId:"PR_evil"}){x}}', {"issueId": "PR_ok"}, _OWN), "deny")
check("inline/n_ids_zero",    _decide_full('mutation{resolveReviewThread(input:{threadId:$t}){thread{isResolved}}}', {}, set())[1].get("n_ids"), 0)
check("inline/n_ids_counts",  _decide_full('mutation{resolveReviewThread(input:{threadId:"PRRT_1"}){thread{isResolved}}}', {}, None)[1].get("n_ids"), 1)
# review threads are a TARGET type (NOTES 38), so they must resolve to an owner, not be skipped
check("resolve/review_thread", resolve([{"__typename": "PullRequestReviewThread",
                                         "repository": {"owner": {"login": "votingworks"}}}]), {"votingworks"})
# ...which only works because _RESOLVE_Q asks for the field. Guard the pairing: every typename
# an allowed mutation can target needs a fragment, or it fails closed at the org check.
for _t in ("Repository", "PullRequest", "Issue", "IssueComment", "PullRequestReviewThread",
           "PullRequestReview", "PullRequestReviewComment", "Milestone", "Discussion", "Label"):
    check(f"resolve/q_has_{_t}", f"... on {_t}{{" in gf._RESOLVE_Q, True)
# Projects are deliberately absent: no `repository` field, so they don't fit this resolver (NOTES 41)
for _t in ("Project", "ProjectV2"):
    check(f"resolve/q_lacks_{_t}", f"... on {_t}{{" in gf._RESOLVE_Q, False)
# the types added in NOTES 41 classify like any other target
check("resolve/pr_review",  resolve([{"__typename": "PullRequestReview",
                                      "repository": {"owner": {"login": "votingworks"}}}]), {"votingworks"})
check("resolve/milestone",  resolve([{"__typename": "Milestone",
                                      "repository": {"owner": {"login": "votingworks"}}}]), {"votingworks"})
# ...and a Project still fails closed, because the query asks it for nothing it can answer
check("resolve/project_closed", resolve([{"__typename": "ProjectV2"}]), None)
check("resolve/null_node",     resolve([{"__typename": "User"}, None]), None)
check("resolve/no_ids",        _real_resolve(set()), None)

# ---- request(): github.com access rule (any GET/HEAD read; writes stay org-gated) ----
# Returns "allow" if the request was permitted, else "deny" if a 403 response was set.
def gh(path, method="GET", host="github.com"):
    base, _, qs = path.partition("?")
    query = {}
    for kv in (qs.split("&") if qs else []):
        k, _, v = kv.partition("="); query[k] = v
    flow = types.SimpleNamespace(request=types.SimpleNamespace(
        pretty_host=host, host=host, method=method, path=path,
        path_components=[c for c in base.split("/") if c], query=query, headers={}))
    flow.response = None
    gf.EgressFilter().request(flow)
    return "deny" if flow.response is not None else "allow"

# reads: releases (both URL shapes), raw/archive redirects, plain web pages — all GET/HEAD
check("gh/release_versioned",  gh("/moonrepo/moon/releases/download/v1.31.0/moon-linux"), "allow")
check("gh/release_latest",     gh("/moonrepo/moon/releases/latest/download/moon_cli-installer.sh"), "allow")
check("gh/release_latest_head",gh("/moonrepo/moon/releases/latest/download/moon-linux", "HEAD"), "allow")
check("gh/release_latest_page",gh("/moonrepo/moon/releases/latest"), "allow")
check("gh/raw_redirect",       gh("/votingworks/vxsuite/raw/main/README.md"), "allow")
check("gh/web_page",           gh("/votingworks/vxsuite"), "allow")
# clone/fetch reads (git-upload-pack is a POST but classified read) — allowed any repo
check("gh/clone_inforefs",     gh("/torvalds/linux/info/refs?service=git-upload-pack"), "allow")
check("gh/clone_uploadpack",   gh("/torvalds/linux/git-upload-pack", "POST"), "allow")
# writes: push stays org-gated, even the info/refs advertisement; other non-reads denied
check("gh/push_advert_forbidden", gh("/LazyVim/LazyVim/info/refs?service=git-receive-pack"), "deny")
check("gh/push_advert_allowed",   gh("/votingworks/vxsuite/info/refs?service=git-receive-pack"), "allow")
check("gh/push_recvpack_forbidden", gh("/LazyVim/LazyVim/git-receive-pack", "POST"), "deny")
check("gh/push_recvpack_allowed",   gh("/votingworks/vxsuite/git-receive-pack", "POST"), "allow")
check("gh/release_post_denied",     gh("/moonrepo/moon/releases/latest/download/moon-linux", "POST"), "deny")
check("gh/web_post_denied",         gh("/votingworks/vxsuite/anything", "POST"), "deny")

# ---- stacked PRs (REST): POST create/add/unstack, org-gated off the URL path ----
API = "api.github.com"
# the two read shapes ride the existing GET/HEAD rule
check("stack/list_get",        gh("/repos/votingworks/vxsuite/stacks", "GET", host=API), "allow")
check("stack/get_by_number",   gh("/repos/votingworks/vxsuite/stacks/12", "GET", host=API), "allow")
# writes in an allowed org
check("stack/create",          gh("/repos/votingworks/vxsuite/stacks", "POST", host=API), "allow")
check("stack/create_other_org",gh("/repos/eventualbuddha/dotfiles/stacks", "POST", host=API), "allow")
check("stack/add",             gh("/repos/votingworks/vxsuite/stacks/12/add", "POST", host=API), "allow")
check("stack/unstack",         gh("/repos/votingworks/vxsuite/stacks/12/unstack", "POST", host=API), "allow")
check("stack/create_qs",       gh("/repos/votingworks/vxsuite/stacks?foo=1", "POST", host=API), "allow")
check("stack/org_case_insens", gh("/repos/VotingWorks/vxsuite/stacks", "POST", host=API), "allow")
# writes outside WRITE_ORGS stay denied
check("stack/forbidden_org",   gh("/repos/torvalds/linux/stacks", "POST", host=API), "deny")
check("stack/forbidden_add",   gh("/repos/torvalds/linux/stacks/1/add", "POST", host=API), "deny")
# the branch must not become a general REST write hole
check("stack/delete_denied",   gh("/repos/votingworks/vxsuite/stacks/12", "DELETE", host=API), "deny")
check("stack/patch_denied",    gh("/repos/votingworks/vxsuite/stacks/12", "PATCH", host=API), "deny")
check("stack/unknown_subpath", gh("/repos/votingworks/vxsuite/stacks/12/nuke", "POST", host=API), "deny")
check("stack/not_a_stack_path",gh("/repos/votingworks/vxsuite/issues", "POST", host=API), "deny")
# (was POST /pulls, which NOTES 68 opened deliberately as PR create; see prnew/ below)
check("stack/prefix_only",     gh("/repos/votingworks/vxsuite/stacksomething", "POST", host=API), "deny")
check("stack/nonnumeric_id",   gh("/repos/votingworks/vxsuite/stacks/abc/add", "POST", host=API), "deny")
# encoded-traversal bypass: raw path carries %2f, so the strict regex must reject it
# (decoding it would yield owner=votingworks with repo='vxsuite/../../torvalds/linux')
check("stack/encoded_traversal",
      gh("/repos/votingworks/vxsuite%2f..%2f..%2ftorvalds%2flinux/stacks", "POST", host=API), "deny")
check("stack/plain_traversal",
      gh("/repos/votingworks/vxsuite/../../torvalds/linux/stacks", "POST", host=API), "deny")

# ---- reviewer requests (REST): POST requested_reviewers, org-gated off the URL path ----
# the shape actually seen in the deny log
check("rev/create",            gh("/repos/votingworks/vxsuite/pulls/9045/requested_reviewers", "POST", host=API), "allow")
check("rev/other_org",         gh("/repos/eventualbuddha/dotfiles/pulls/7/requested_reviewers", "POST", host=API), "allow")
check("rev/org_case_insens",   gh("/repos/VotingWorks/vxsuite/pulls/9045/requested_reviewers", "POST", host=API), "allow")
check("rev/list_get",          gh("/repos/votingworks/vxsuite/pulls/9045/requested_reviewers", "GET", host=API), "allow")
# outside WRITE_ORGS
check("rev/forbidden_org",     gh("/repos/torvalds/linux/pulls/1/requested_reviewers", "POST", host=API), "deny")
# must not become a general PR-write hole
check("rev/delete_denied",     gh("/repos/votingworks/vxsuite/pulls/9045/requested_reviewers", "DELETE", host=API), "deny")
check("rev/patch_denied",      gh("/repos/votingworks/vxsuite/pulls/9045/requested_reviewers", "PATCH", host=API), "deny")
# (PATCH /pulls/{n} itself is allowed — see the PR-update section below. It used to be denied;
#  that changed deliberately in NOTES 29, so this case moved rather than disappearing.)
check("rev/reviews_denied",    gh("/repos/votingworks/vxsuite/pulls/9045/reviews", "POST", host=API), "deny")
check("rev/nonnumeric_pr",     gh("/repos/votingworks/vxsuite/pulls/abc/requested_reviewers", "POST", host=API), "deny")
check("rev/prefix_only",       gh("/repos/votingworks/vxsuite/pulls/9045/requested_reviewers_x", "POST", host=API), "deny")
check("rev/subpath_denied",    gh("/repos/votingworks/vxsuite/pulls/9045/requested_reviewers/1", "POST", host=API), "deny")
# encoded traversal: raw path carries %2f, so the strict charset must reject it outright
check("rev/encoded_traversal",
      gh("/repos/votingworks/vxsuite%2f..%2f..%2ftorvalds%2flinux/pulls/1/requested_reviewers", "POST", host=API), "deny")
check("rev/plain_traversal",
      gh("/repos/votingworks/vxsuite/../../torvalds/linux/pulls/1/requested_reviewers", "POST", host=API), "deny")

# ---- PR update (REST): PATCH /pulls/{n}, org-gated — restacking retargets the base branch ----
# the exact shapes seen in the deny log (PRs 9065 / 9070 / 9054)
check("prupd/patch",           gh("/repos/votingworks/vxsuite/pulls/9065", "PATCH", host=API), "allow")
check("prupd/other_org",       gh("/repos/eventualbuddha/dotfiles/pulls/7", "PATCH", host=API), "allow")
check("prupd/org_case_insens", gh("/repos/VotingWorks/vxsuite/pulls/9070", "PATCH", host=API), "allow")
check("prupd/query_string",    gh("/repos/votingworks/vxsuite/pulls/9054?foo=1", "PATCH", host=API), "allow")
check("prupd/get_still_read",  gh("/repos/votingworks/vxsuite/pulls/9054", "GET", host=API), "allow")
# outside WRITE_ORGS
check("prupd/forbidden_org",   gh("/repos/torvalds/linux/pulls/1", "PATCH", host=API), "deny")
# anchored at the PR number: no subpath rides along on PATCH
check("prupd/merge_subpath",   gh("/repos/votingworks/vxsuite/pulls/9054/merge", "PATCH", host=API), "deny")
check("prupd/reviews_subpath", gh("/repos/votingworks/vxsuite/pulls/9054/reviews", "PATCH", host=API), "deny")
check("prupd/nonnumeric",      gh("/repos/votingworks/vxsuite/pulls/abc", "PATCH", host=API), "deny")
check("prupd/pulls_root",      gh("/repos/votingworks/vxsuite/pulls", "PATCH", host=API), "deny")
# other methods on the same path stay shut — only PATCH was opened (PUT .../merge is a
# different path, opened separately below)
check("prupd/put_denied",      gh("/repos/votingworks/vxsuite/pulls/9054", "PUT", host=API), "deny")
check("prupd/post_denied",     gh("/repos/votingworks/vxsuite/pulls/9054", "POST", host=API), "deny")
check("prupd/delete_denied",   gh("/repos/votingworks/vxsuite/pulls/9054", "DELETE", host=API), "deny")
# PATCH must not become a general REST write hole
check("prupd/repo_patch_denied",   gh("/repos/votingworks/vxsuite", "PATCH", host=API), "deny")
check("prupd/issue_patch_denied",  gh("/repos/votingworks/vxsuite/issues/12", "PATCH", host=API), "deny")
check("prupd/branch_prot_denied",  gh("/repos/votingworks/vxsuite/branches/main/protection", "PATCH", host=API), "deny")
# traversal: raw path carries %2f, strict charset rejects it outright
check("prupd/encoded_traversal",
      gh("/repos/votingworks/vxsuite%2f..%2f..%2ftorvalds%2flinux/pulls/1", "PATCH", host=API), "deny")
check("prupd/plain_traversal",
      gh("/repos/votingworks/vxsuite/../../torvalds/linux/pulls/1", "PATCH", host=API), "deny")

# ---- PR create (REST): POST /pulls, org-gated, NOTES 68 ----
# the exact shape seen in the deny log (T3 createChangeRequest, 2026-12-01)
check("prnew/post",              gh("/repos/votingworks/vxsuite/pulls", "POST", host=API), "allow")
check("prnew/other_org",         gh("/repos/eventualbuddha/dotfiles/pulls", "POST", host=API), "allow")
check("prnew/org_case_insens",   gh("/repos/VotingWorks/vxsuite/pulls", "POST", host=API), "allow")
check("prnew/query_string",      gh("/repos/votingworks/vxsuite/pulls?x=1", "POST", host=API), "allow")
check("prnew/forbidden_org",     gh("/repos/torvalds/linux/pulls", "POST", host=API), "deny")
# anchored at /pulls: no subpath rides along on POST
check("prnew/reviews_subpath",   gh("/repos/votingworks/vxsuite/pulls/9054/reviews", "POST", host=API), "deny")
check("prnew/comments_subpath",  gh("/repos/votingworks/vxsuite/pulls/9054/comments", "POST", host=API), "deny")
check("prnew/trailing_slash",    gh("/repos/votingworks/vxsuite/pulls/", "POST", host=API), "deny")
check("prnew/pulls_prefix",      gh("/repos/votingworks/vxsuite/pullsx", "POST", host=API), "deny")
# other methods on the collection stay shut
check("prnew/put_denied",        gh("/repos/votingworks/vxsuite/pulls", "PUT", host=API), "deny")
check("prnew/delete_denied",     gh("/repos/votingworks/vxsuite/pulls", "DELETE", host=API), "deny")
# POST must not become a general REST write hole on the repo
check("prnew/issues_denied",     gh("/repos/votingworks/vxsuite/issues", "POST", host=API), "deny")
check("prnew/forks_denied",      gh("/repos/votingworks/vxsuite/forks", "POST", host=API), "deny")
check("prnew/encoded_traversal",
      gh("/repos/votingworks/vxsuite%2f..%2f..%2ftorvalds%2flinux/pulls", "POST", host=API), "deny")
check("prnew/plain_traversal",
      gh("/repos/votingworks/vxsuite/../../torvalds/linux/pulls", "POST", host=API), "deny")

# ---- PR merge (REST): PUT /pulls/{n}/merge and /merge-async, org-gated ----
# the exact shapes seen in the deny log (PR 9099, 2026-08-10)
check("merge/put",             gh("/repos/votingworks/vxsuite/pulls/9099/merge", "PUT", host=API), "allow")
check("merge/put_async",       gh("/repos/votingworks/vxsuite/pulls/9099/merge-async", "PUT", host=API), "allow")
check("merge/other_org",       gh("/repos/eventualbuddha/dotfiles/pulls/7/merge", "PUT", host=API), "allow")
check("merge/org_case_insens", gh("/repos/VotingWorks/vxsuite/pulls/9099/merge", "PUT", host=API), "allow")
check("merge/query_string",    gh("/repos/votingworks/vxsuite/pulls/9099/merge?foo=1", "PUT", host=API), "allow")
check("merge/get_still_read",  gh("/repos/votingworks/vxsuite/pulls/9099/merge", "GET", host=API), "allow")
# outside WRITE_ORGS
check("merge/forbidden_org",   gh("/repos/torvalds/linux/pulls/1/merge", "PUT", host=API), "deny")
check("merge/forbidden_async", gh("/repos/torvalds/linux/pulls/1/merge-async", "PUT", host=API), "deny")
# PUT must not become a general REST write hole — only these two paths were opened
check("merge/put_pr_root",     gh("/repos/votingworks/vxsuite/pulls/9099", "PUT", host=API), "deny")
check("merge/put_reviewers",   gh("/repos/votingworks/vxsuite/pulls/9099/requested_reviewers", "PUT", host=API), "deny")
check("merge/put_branch_prot", gh("/repos/votingworks/vxsuite/branches/main/protection", "PUT", host=API), "deny")
check("merge/put_collaborator",gh("/repos/votingworks/vxsuite/collaborators/mallory", "PUT", host=API), "deny")
# exact suffixes, not prefixes; and no subpath rides along
check("merge/prefix_only",     gh("/repos/votingworks/vxsuite/pulls/9099/merge-x", "PUT", host=API), "deny")
check("merge/subpath",         gh("/repos/votingworks/vxsuite/pulls/9099/merge/now", "PUT", host=API), "deny")
check("merge/nonnumeric",      gh("/repos/votingworks/vxsuite/pulls/abc/merge", "PUT", host=API), "deny")
# other methods on the merge path stay shut
check("merge/post_denied",     gh("/repos/votingworks/vxsuite/pulls/9099/merge", "POST", host=API), "deny")
check("merge/delete_denied",   gh("/repos/votingworks/vxsuite/pulls/9099/merge", "DELETE", host=API), "deny")
# traversal: raw path carries %2f, strict charset rejects it outright
check("merge/encoded_traversal",
      gh("/repos/votingworks/vxsuite%2f..%2f..%2ftorvalds%2flinux/pulls/1/merge", "PUT", host=API), "deny")
check("merge/plain_traversal",
      gh("/repos/votingworks/vxsuite/../../torvalds/linux/pulls/1/merge", "PUT", host=API), "deny")

# ---- branch cleanup: DELETE heads/ refs in WRITE_ORGS only ----
# the shape actually seen in the deny log (gh percent-encodes the slash in the branch name)
check("delref/encoded_slash",
      gh("/repos/votingworks/vxsuite/git/refs/heads/brian%2Fesm-migration-spec", "DELETE", host=API), "allow")
check("delref/plain",       gh("/repos/votingworks/vxsuite/git/refs/heads/main", "DELETE", host=API), "allow")
check("delref/literal_slash", gh("/repos/votingworks/vxsuite/git/refs/heads/brian/foo", "DELETE", host=API), "allow")
check("delref/dotted",      gh("/repos/votingworks/vxsuite/git/refs/heads/release-1.2.3", "DELETE", host=API), "allow")
check("delref/other_org_ok",gh("/repos/eventualbuddha/dotfiles/git/refs/heads/wip", "DELETE", host=API), "allow")
check("delref/org_case",    gh("/repos/VotingWorks/vxsuite/git/refs/heads/wip", "DELETE", host=API), "allow")
# outside WRITE_ORGS
check("delref/forbidden_org", gh("/repos/torvalds/linux/git/refs/heads/master", "DELETE", host=API), "deny")
# tags and other ref namespaces stay untouchable — heads/ only
check("delref/tag_denied",  gh("/repos/votingworks/vxsuite/git/refs/tags/v1.0.0", "DELETE", host=API), "deny")
check("delref/bare_refs_denied", gh("/repos/votingworks/vxsuite/git/refs", "DELETE", host=API), "deny")
check("delref/notes_denied",gh("/repos/votingworks/vxsuite/git/refs/notes/commits", "DELETE", host=API), "deny")
# must not become a general REST DELETE hole
check("delref/repo_denied", gh("/repos/votingworks/vxsuite", "DELETE", host=API), "deny")
check("delref/release_denied", gh("/repos/votingworks/vxsuite/releases/42", "DELETE", host=API), "deny")
# traversal in the ref tail: both encoded and literal must fail closed, since GitHub may
# normalize '..' before routing and retarget a repo outside WRITE_ORGS
check("delref/encoded_traversal",
      gh("/repos/votingworks/vxsuite/git/refs/heads/..%2F..%2F..%2F..%2Ftorvalds%2Flinux%2Fgit%2Frefs%2Fheads%2Fmaster",
         "DELETE", host=API), "deny")
check("delref/literal_traversal",
      gh("/repos/votingworks/vxsuite/git/refs/heads/../../../../torvalds/linux/git/refs/heads/master",
         "DELETE", host=API), "deny")
check("delref/dot_segment", gh("/repos/votingworks/vxsuite/git/refs/heads/a/./b", "DELETE", host=API), "deny")
check("delref/empty_segment", gh("/repos/votingworks/vxsuite/git/refs/heads/a//b", "DELETE", host=API), "deny")
# no escape other than %2F is admitted (e.g. %2e%2e, or an encoded owner/repo)
check("delref/other_escape", gh("/repos/votingworks/vxsuite/git/refs/heads/%2e%2e%2Fx", "DELETE", host=API), "deny")
check("delref/encoded_repo",
      gh("/repos/votingworks/vxsuite%2f..%2f..%2ftorvalds%2flinux/git/refs/heads/main", "DELETE", host=API), "deny")
# helper-level checks on the segment validator
check("refplain/simple",    gf._ref_is_plain("main"), True)
check("refplain/encoded",   gf._ref_is_plain("brian%2Fesm-migration-spec"), True)
check("refplain/dotdot",    gf._ref_is_plain("..%2Fx"), False)
check("refplain/lower_enc", gf._ref_is_plain("..%2fx"), False)
check("refplain/trailing",  gf._ref_is_plain("x%2F"), False)

# ---- read-only third-party hosts: GET/HEAD through, everything else denied ----
check("ro/google_go_tarball", gh("/go/go1.24.0.linux-amd64.tar.gz", "GET",  host="dl.google.com"), "allow")
check("ro/google_head",       gh("/go/go1.24.0.linux-amd64.tar.gz", "HEAD", host="dl.google.com"), "allow")
check("ro/google_post_denied",gh("/upload", "POST", host="dl.google.com"), "deny")
check("ro/google_put_denied", gh("/go/x", "PUT",   host="dl.google.com"), "deny")
# Go modules: the proxy serves zips, the sumdb serves signed checksums — both GET-only
check("ro/goproxy_mod",       gh("/github.com/spf13/cobra/@v/v1.8.0.zip", "GET", host="proxy.golang.org"), "allow")
check("ro/goproxy_list",      gh("/github.com/spf13/cobra/@v/list", "GET", host="proxy.golang.org"), "allow")
check("ro/gosumdb_lookup",    gh("/lookup/github.com/spf13/cobra@v1.8.0", "GET", host="sum.golang.org"), "allow")
check("ro/goproxy_post_denied", gh("/upload", "POST", host="proxy.golang.org"), "deny")
check("ro/gosumdb_post_denied", gh("/lookup/x", "POST", host="sum.golang.org"), "deny")
# meat.dev: requested for an install — reads through, writes shut
check("ro/meat_get",          gh("/install.sh", "GET",  host="meat.dev"), "allow")
check("ro/meat_head",         gh("/install.sh", "HEAD", host="meat.dev"), "allow")
check("ro/meat_post_denied",  gh("/telemetry", "POST", host="meat.dev"), "deny")
# the entries are exact hosts, not suffixes — no subdomain rides along
check("ro/meat_subdomain",    gh("/install.sh", "GET", host="cdn.meat.dev"), "deny")
check("ro/golang_org_bare",   gh("/dl/", "GET", host="golang.org"), "deny")

# ---- fully-open host: every method through, but still no credential and still logged ----
# OPEN_HOSTS is empty since moshi went (NOTES 72); the tier is exercised with a stand-in host.
OPEN = "open.example"
gf.OPEN_HOSTS.add(OPEN)
check("open/get",    gh("/",             "GET",    host=OPEN), "allow")
check("open/post",   gh("/collect",      "POST",   host=OPEN), "allow")
check("open/put",    gh("/x",            "PUT",    host=OPEN), "allow")
check("open/delete", gh("/x",            "DELETE", host=OPEN), "allow")
check("open/patch",  gh("/x",            "PATCH",  host=OPEN), "allow")
check("open/deep_path_qs", gh("/a/b/c?d=1", "POST", host=OPEN), "allow")
# the host entry is exact — a neighbour is NOT covered
check("open/neighbour_denied", gh("/", "POST", host="other.open.example"), "deny")
# 100.54.242.68 was fully open from 2026-08-04 until it was removed on request (NOTES 33)
check("open/retired_ip",       gh("/", "POST", host="100.54.242.68"), "deny")
check("open/retired_ip_get",   gh("/", "GET",  host="100.54.242.68"), "deny")

# THE credential guarantee: the GitHub PAT must never be sent to a non-GitHub destination.
def hdrs(path, method, host):
    flow = types.SimpleNamespace(request=types.SimpleNamespace(
        pretty_host=host, host=host, method=method, path=path,
        path_components=[c for c in path.split("?")[0].split("/") if c], query={}, headers={}))
    flow.response = None
    gf.EgressFilter().request(flow)
    return flow.request.headers
check("open/no_creds_get",  hdrs("/", "GET",  OPEN), {})
check("open/no_creds_post", hdrs("/exfil", "POST", OPEN), {})
# contrast: GitHub destinations DO get the PAT, so the check above is meaningful
check("open/github_does_get_creds", "authorization" in hdrs("/votingworks/vxsuite", "GET", "github.com"), True)

# ---- launchpad: only moon's version-check POST is allowed on launch.moonrepo.app ----
LP = "launch.moonrepo.app"
check("lp/version_check_post", gh("/moon/check_version", "POST", host=LP), "allow")
check("lp/install_tool_post",  gh("/proto/install_tool", "POST", host=LP), "allow")
check("lp/version_check_get",  gh("/moon/check_version", "GET",  host=LP), "deny")   # not the version POST
check("lp/install_tool_get",   gh("/proto/install_tool", "GET",  host=LP), "deny")
check("lp/other_path_post",    gh("/moon/telemetry", "POST", host=LP), "deny")       # any other endpoint stays shut
check("lp/proto_other_post",   gh("/proto/telemetry", "POST", host=LP), "deny")      # the /proto prefix is not open
check("lp/install_tool_prefix",gh("/proto/install_tool_x", "POST", host=LP), "deny") # exact paths, not prefixes

# ---- circleci: uncredentialed reads + the ONE credentialed write, the rerun (NOTES 43) ----
CIRCLE = "circleci.com"
WF     = "b1a2c3d4-1111-2222-3333-444455556666"        # a workflow uuid
JOB    = "d724c8e4-0f46-4fc4-8f92-551af6a64223"        # a job uuid (from a real artifact URL)
RERUN  = f"/api/v2/workflow/{WF}/rerun"

def _circle_flow(path, method, body, project, status, token):
    """One circleci.com request with the workflow->project resolver mocked out (the real one
    calls CircleCI over the network). Returns the flow after the addon has decided it."""
    gf._circle_workflow = lambda wf: (project, status)
    saved, gf.CIRCLE_TOKEN = gf.CIRCLE_TOKEN, token
    try:
        flow = types.SimpleNamespace(request=types.SimpleNamespace(
            pretty_host=CIRCLE, host=CIRCLE, method=method, path=path,
            path_components=[c for c in path.split("?")[0].split("/") if c],
            query={}, headers={}, get_text=lambda: body))
        flow.response = None
        gf.EgressFilter().request(flow)
        return flow
    finally:
        gf.CIRCLE_TOKEN = saved

def circle(path, method="GET", body=None, project="gh/votingworks/vxsuite", status="failed",
           token="dummy-circle-token"):
    f = _circle_flow(path, method, body, project, status, token)
    return "deny" if f.response is not None else "allow"

def circle_hdrs(path, method="POST", body=None, project="gh/votingworks/vxsuite"):
    return _circle_flow(path, method, body, project, "failed", "dummy-circle-token").request.headers

# reads: unchanged from when this host sat in READ_ONLY_HOSTS — through, and NO credential
check("ci/read_pipelines",  circle("/api/v2/project/gh/votingworks/vxsuite/pipeline?branch=brian/x"), "allow")
check("ci/read_workflow",   circle(f"/api/v2/workflow/{WF}"), "allow")
check("ci/read_jobs",       circle(f"/api/v2/workflow/{WF}/job"), "allow")
check("ci/read_head",       circle("/api/v2/me", "HEAD"), "allow")
check("ci/read_web_page",   circle("/docs/api/v2/"), "allow")
check("ci/read_no_creds",   circle_hdrs("/api/v2/workflow/" + WF, "GET"), {})

# the one write: the rerun, with the token injected host-side
check("ci/rerun_bare",       circle(RERUN, "POST"), "allow")
check("ci/rerun_empty_body", circle(RERUN, "POST", ""), "allow")
check("ci/rerun_from_failed",circle(RERUN, "POST", '{"from_failed": true}'), "allow")
check("ci/rerun_jobs",       circle(RERUN, "POST", json.dumps({"jobs": [JOB]})), "allow")
check("ci/rerun_jobs_sparse",circle(RERUN, "POST", json.dumps({"jobs": [JOB], "sparse_tree": True})), "allow")
check("ci/rerun_uuid_case",  circle(f"/api/v2/workflow/{WF.upper()}/rerun", "POST"), "allow")
check("ci/rerun_other_org",  circle(RERUN, "POST", project="gh/eventualbuddha/dotfiles"), "allow")
check("ci/rerun_org_case",   circle(RERUN, "POST", project="gh/VotingWorks/vxsuite"), "allow")
# a green workflow may be rerun too — the status is logged, not gated (NOTES 43)
check("ci/rerun_success",    circle(RERUN, "POST", '{"from_failed": true}', status="success"), "allow")
check("ci/rerun_gets_token", circle_hdrs(RERUN).get("circle-token"), "dummy-circle-token")

# org gate: the project comes from CircleCI (host-side), never from the guest
check("ci/rerun_forbidden_org", circle(RERUN, "POST", project="gh/torvalds/linux"), "deny")
check("ci/rerun_bb_forbidden",  circle(RERUN, "POST", project="bb/torvalds/linux"), "deny")
# an org we DO allow, reached through the other vcs prefix, is still the same org
check("ci/rerun_github_prefix", circle(RERUN, "POST", project="github/votingworks/vxsuite"), "allow")
# resolver failure / unknown workflow / junk slug -> fail closed
check("ci/rerun_unresolved",    circle(RERUN, "POST", project=None), "deny")
check("ci/rerun_short_slug",    circle(RERUN, "POST", project="votingworks/vxsuite"), "deny")
check("ci/rerun_long_slug",     circle(RERUN, "POST", project="gh/votingworks/vxsuite/extra"), "deny")
check("ci/rerun_empty_seg",     circle(RERUN, "POST", project="gh//vxsuite"), "deny")
# the uuid-slug project form parses but cannot be placed in an org by name -> denied
check("ci/rerun_uuid_slug",     circle(RERUN, "POST", project=f"circleci/{WF}/{JOB}"), "deny")
# no token configured host-side -> the rerun is denied, but reads keep working
check("ci/rerun_no_token",      circle(RERUN, "POST", token=None), "deny")
check("ci/read_no_token_ok",    circle(f"/api/v2/workflow/{WF}", token=None), "allow")

# body validation: only the documented rerun fields, correctly typed
check("ci/body_enable_ssh",  circle(RERUN, "POST", '{"jobs": ["%s"], "enable_ssh": true}' % JOB), "deny")
check("ci/body_ssh_alone",   circle(RERUN, "POST", '{"enable_ssh": true}'), "deny")
check("ci/body_unknown_key", circle(RERUN, "POST", '{"from_failed": true, "x": 1}'), "deny")
check("ci/body_not_json",    circle(RERUN, "POST", "from_failed=true"), "deny")
check("ci/body_array",       circle(RERUN, "POST", '[{"from_failed": true}]'), "deny")
check("ci/body_str_bool",    circle(RERUN, "POST", '{"from_failed": "true"}'), "deny")
check("ci/body_sparse_str",  circle(RERUN, "POST", '{"sparse_tree": "yes"}'), "deny")
check("ci/body_jobs_str",    circle(RERUN, "POST", '{"jobs": "%s"}' % JOB), "deny")
check("ci/body_jobs_junk",   circle(RERUN, "POST", '{"jobs": ["../../etc/passwd"]}'), "deny")
check("ci/body_jobs_empty",  circle(RERUN, "POST", '{"jobs": []}'), "deny")
# no free-form bytes ride out on this body: a smuggled blob is not a job uuid
check("ci/body_no_smuggling",circle(RERUN, "POST", json.dumps({"jobs": [JOB, "ssh-rsa AAAAB3Nz..."]})), "deny")

# path: the rerun endpoint and nothing else on the whole API
check("ci/cancel_denied",    circle(f"/api/v2/workflow/{WF}/cancel", "POST"), "deny")
check("ci/approve_denied",   circle(f"/api/v2/workflow/{WF}/approve/{JOB}", "POST"), "deny")
check("ci/trigger_denied",   circle("/api/v2/project/gh/votingworks/vxsuite/pipeline", "POST"), "deny")
check("ci/envvar_denied",    circle("/api/v2/project/gh/votingworks/vxsuite/envvar", "POST"), "deny")
check("ci/context_denied",   circle("/api/v2/context", "POST"), "deny")
check("ci/checkout_key_del", circle("/api/v2/project/gh/votingworks/vxsuite/checkout-key/abc", "DELETE"), "deny")
check("ci/v11_retry_denied", circle("/api/v1.1/project/gh/votingworks/vxsuite/1234/retry", "POST"), "deny")
check("ci/graphql_denied",   circle("/graphql-unstable", "POST"), "deny")
# exact shape: no prefix, no subpath, no non-uuid id
check("ci/rerun_prefix",     circle(RERUN + "-now", "POST"), "deny")
check("ci/rerun_subpath",    circle(RERUN + "/now", "POST"), "deny")
check("ci/rerun_nonuuid",    circle("/api/v2/workflow/latest/rerun", "POST"), "deny")
check("ci/rerun_shortuuid",  circle("/api/v2/workflow/b1a2c3d4-1111-2222-3333-4444/rerun", "POST"), "deny")
check("ci/rerun_v1",         circle(f"/api/v1/workflow/{WF}/rerun", "POST"), "deny")
# encoded traversal: the strict hex/dash charset admits no '%' at all
check("ci/rerun_encoded",    circle(f"/api/v2/workflow/{WF}%2f..%2fx/rerun", "POST"), "deny")
check("ci/rerun_traversal",  circle(f"/api/v2/workflow/{WF}/../../x/rerun", "POST"), "deny")
# other methods on the rerun path stay shut — only POST was opened
check("ci/rerun_put",        circle(RERUN, "PUT"), "deny")
check("ci/rerun_delete",     circle(RERUN, "DELETE"), "deny")
check("ci/rerun_patch",      circle(RERUN, "PATCH"), "deny")
# neighbours ride nothing off this handler: both artifact hosts and app. keep their own
# read-only entries, and none of them reaches the rerun write or the token (below, NOTES 52)
check("ci/app_rerun_post",   gh(f"/api/v2/workflow/{WF}/rerun", "POST", host="app.circleci.com"), "deny")

# the credential guarantee, both directions: the CircleCI token is a CircleCI-only secret, and
# the GitHub PAT must never appear on circleci.com either
check("ci/no_pat_on_circle", "authorization" in circle_hdrs(RERUN), False)
check("ci/token_not_on_github", "circle-token" in hdrs("/votingworks/vxsuite", "GET", "github.com"), False)
check("ci/token_not_on_api",    "circle-token" in hdrs("/repos/votingworks/vxsuite/pulls/1", "GET", "api.github.com"), False)
check("ci/token_not_on_open",   "circle-token" in hdrs("/x", "POST", OPEN), False)

# ---- the three read-only hosts added 2026-08-05 ----
check("ro/circle_artifact",    gh("/output/job/abc/artifacts/0/moon-task-logs/test/stderr.log", "GET", host="output.circle-artifacts.com"), "allow")
check("ro/circle_art_post",    gh("/output/job/abc", "POST", host="output.circle-artifacts.com"), "deny")
# ...and the presigned-S3 artifact bucket added 2026-09-10 (NOTES 51), read-only the same way
check("ro/circle_tasks_s3",    gh("/storage/artifacts/uuid/uuid/0/apps/mark-scan/test-results/server-output.log?X-Amz-Signature=abc", "GET", host="circleci-tasks-prod.s3.us-east-1.amazonaws.com"), "allow")
check("ro/circle_tasks_head",  gh("/storage/artifacts/uuid/uuid/0/x.png", "HEAD", host="circleci-tasks-prod.s3.us-east-1.amazonaws.com"), "allow")
check("ro/circle_tasks_put",   gh("/storage/artifacts/uuid/uuid/0/x.png", "PUT", host="circleci-tasks-prod.s3.us-east-1.amazonaws.com"), "deny")
check("ro/circle_tasks_post",  gh("/storage/artifacts/uuid/uuid/0/x.png", "POST", host="circleci-tasks-prod.s3.us-east-1.amazonaws.com"), "deny")
check("ro/circle_tasks_del",   gh("/storage/artifacts/uuid/uuid/0/x.png", "DELETE", host="circleci-tasks-prod.s3.us-east-1.amazonaws.com"), "deny")
# exact host: the sibling staging bucket and the region-bare form ride nothing
check("ro/circle_tasks_stg",   gh("/storage/artifacts/x", "GET", host="circleci-tasks-staging.s3.us-east-1.amazonaws.com"), "deny")
check("ro/circle_tasks_bare",  gh("/storage/artifacts/x", "GET", host="circleci-tasks-prod.s3.amazonaws.com"), "deny")
# no credential is added on the way out -- neither secret belongs on an S3 bucket
check("ro/circle_tasks_nocred", "authorization" in hdrs("/storage/artifacts/x", "GET", "circleci-tasks-prod.s3.us-east-1.amazonaws.com"), False)
check("ro/circle_tasks_notok",  "circle-token" in hdrs("/storage/artifacts/x", "GET", "circleci-tasks-prod.s3.us-east-1.amazonaws.com"), False)
# ...and the SPA/API front app.circleci.com added 2026-09-14 (NOTES 52), read-only the same way:
# the insights read that was asked for, plus the SPA pages that host also serves
check("ro/circle_app_flaky",   gh("/api/v2/insights/github/votingworks/vxsuite/flaky-tests", "GET", host="app.circleci.com"), "allow")
check("ro/circle_app_head",    gh("/api/v2/insights/github/votingworks/vxsuite/flaky-tests", "HEAD", host="app.circleci.com"), "allow")
check("ro/circle_app_spa",     gh("/pipelines/github/votingworks/vxsuite/1/workflows/x", "GET", host="app.circleci.com"), "allow")
check("ro/circle_app_post",    gh("/api/v2/insights/github/votingworks/vxsuite/flaky-tests", "POST", host="app.circleci.com"), "deny")
check("ro/circle_app_put",     gh("/api/v2/project/gh/votingworks/vxsuite/envvar", "PUT", host="app.circleci.com"), "deny")
check("ro/circle_app_del",     gh("/api/v2/project/gh/votingworks/vxsuite/envvar/X", "DELETE", host="app.circleci.com"), "deny")
# exact host, as always: the neighbouring fronts are not listed
check("ro/circle_app_ui",      gh("/api/v2/me", "GET", host="ui.circleci.com"), "deny")
check("ro/circle_app_sub",     gh("/api/v2/me", "GET", host="x.app.circleci.com"), "deny")
# no credential on the way out: the read tier injects nothing, and the CircleCI token in
# particular stays on circleci.com's own handler, where the org check lives
check("ro/circle_app_nocred",  hdrs("/api/v2/insights/github/votingworks/vxsuite/flaky-tests", "GET", "app.circleci.com"), {})
check("ro/rustup_manifest",    gh("/rustup/release-stable.toml", "GET", host="static.rust-lang.org"), "allow")
check("ro/rustup_post",        gh("/dist/x", "POST", host="static.rust-lang.org"), "deny")
UA_S3 = "github-production-user-asset-6210df.s3.amazonaws.com"
UA_PUI = "private-user-images.githubusercontent.com"
check("ro/user_asset_s3",       gh("/1938/1-uuid.png?X-Amz-Signature=abc", "GET", host=UA_S3), "allow")
check("ro/user_asset_s3_put",   gh("/1938/1-uuid.png", "PUT", host=UA_S3), "deny")
check("ro/user_asset_s3_nocred", "authorization" in hdrs("/1938/1-uuid.png", "GET", UA_S3), False)
check("ro/private_user_images", gh("/1938/1-uuid.png?jwt=abc", "GET", host=UA_PUI), "allow")
check("ro/private_user_images_post", gh("/1938/1-uuid.png", "POST", host=UA_PUI), "deny")
check("ro/private_user_images_nocred", "authorization" in hdrs("/1938/1-uuid.png", "GET", UA_PUI), False)
check("ro/user_asset_other_bucket", gh("/x.png", "GET", host="github-production-repository-file-5c1aeb.s3.amazonaws.com"), "deny")
check("ro/vxdesign_presigned", gh("/nh-qa/uuid/election-package.zip?X-Amz-Signature=abc", "GET", host="vxdesign-staging.s3.us-west-1.amazonaws.com"), "allow")
check("ro/vxdesign_put",       gh("/nh-qa/uuid/x.zip", "PUT", host="vxdesign-staging.s3.us-west-1.amazonaws.com"), "deny")
# exact hosts: the bare S3 endpoint and other buckets are NOT covered by the one bucket entry
check("ro/s3_bare_denied",     gh("/", "GET", host="s3.amazonaws.com"), "deny")
check("ro/other_bucket_denied",gh("/x", "GET", host="vxdesign-prod.s3.us-west-1.amazonaws.com"), "deny")

# ---- the read-only hosts added 2026-08-10 (NOTES 31) ----
# playwright browser bundles: cdn.playwright.dev 302s the payload to the prss host
check("ro/pw_cdn",          gh("/dbazure/download/playwright/builds/chromium/1193/chromium-linux.zip", "GET", host="cdn.playwright.dev"), "allow")
check("ro/pw_download",     gh("/dbazure/download/playwright/builds/chromium/1193/chromium-linux.zip", "GET", host="playwright.download.prss.microsoft.com"), "allow")
check("ro/pw_headless",     gh("/dbazure/download/playwright/builds/chromium/1193/chromium-headless-shell-linux.zip", "GET", host="playwright.download.prss.microsoft.com"), "allow")
check("ro/pw_post_denied",  gh("/upload", "POST", host="playwright.download.prss.microsoft.com"), "deny")
# exact host: the parent download domain is not covered
check("ro/pw_parent_denied",gh("/x", "GET", host="download.prss.microsoft.com"), "deny")
# the driver bundle comes from the azureedge trio instead (NOTES 34), tried in fallback order
check("ro/pw_driver",       gh("/builds/driver/playwright-1.57.0-linux.zip", "GET", host="playwright.azureedge.net"), "allow")
check("ro/pw_driver_akamai",gh("/builds/driver/playwright-1.57.0-linux.zip", "GET", host="playwright-akamai.azureedge.net"), "allow")
check("ro/pw_driver_vzn",   gh("/builds/driver/playwright-1.57.0-linux.zip", "GET", host="playwright-verizon.azureedge.net"), "allow")
check("ro/pw_driver_post",  gh("/builds/driver/x.zip", "POST", host="playwright.azureedge.net"), "deny")
# exact hosts again: the shared CDN domain is not a suffix match
check("ro/azureedge_bare",  gh("/x", "GET", host="azureedge.net"), "deny")
check("ro/azureedge_other", gh("/x", "GET", host="someoneelse.azureedge.net"), "deny")
# debian snapshot archive: date-pinned pool + the /mr metadata API
check("ro/snapshot_pool",   gh("/archive/debian/20260301T000000Z/pool/main/c/chromium/chromium_147.0.7727.137-1%7Edeb12u1_amd64.deb", "GET", host="snapshot.debian.org"), "allow")
check("ro/snapshot_mr",     gh("/mr/binary/chromium/147.0.7727.137-1~deb12u1/binfiles?fileinfo=1", "GET", host="snapshot.debian.org"), "allow")
check("ro/snapshot_post",   gh("/mr/binary/x", "POST", host="snapshot.debian.org"), "deny")
check("ro/jsr_head",        gh("/", "HEAD", host="npm.jsr.io"), "allow")
check("ro/jsr_post_denied", gh("/@scope/pkg", "POST", host="npm.jsr.io"), "deny")
# doc sites: reads only, like every other entry in the tier
check("ro/docs_github",     gh("/rest/pulls/pulls", "GET", host="docs.github.com"), "allow")
check("ro/debian_bug",      gh("/cgi-bin/bugreport.cgi?bug=1141488", "GET", host="bugs.debian.org"), "allow")
check("ro/tanstack",        gh("/query/latest/docs/framework/react/guides/polling", "GET", host="tanstack.com"), "allow")
check("ro/lefthook",        gh("/configuration/stage_fixed.html", "GET", host="lefthook.dev"), "allow")
check("ro/typicode",        gh("/husky/get-started.html", "GET", host="typicode.github.io"), "allow")
check("ro/rustlang_gh_io",  gh("/rustfmt/", "GET", host="rust-lang.github.io"), "allow")
check("ro/precommit",       gh("/", "GET", host="pre-commit.com"), "allow")
check("ro/docs_post_denied",gh("/rest", "POST", host="docs.github.com"), "deny")
# still exact hosts — a sibling github.io project site does not ride along on rust-lang.github.io
check("ro/other_gh_io",     gh("/", "GET", host="torvalds.github.io"), "deny")

# ---- exact-path POST exceptions on read-only hosts (dependency audits) ----
check("rop/npm_audit",       gh("/-/npm/v1/security/advisories/bulk", "POST", host="registry.npmjs.org"), "allow")
check("rop/osv_querybatch",  gh("/v1/querybatch", "POST", host="api.osv.dev"), "allow")
check("rop/npm_audit_qs",    gh("/-/npm/v1/security/advisories/bulk?x=1", "POST", host="registry.npmjs.org"), "allow")
# reads on those hosts are unaffected
check("rop/npm_get",         gh("/react", "GET", host="registry.npmjs.org"), "allow")
check("rop/osv_get",         gh("/v1/vulns/GHSA-x", "GET", host="api.osv.dev"), "allow")
# exact paths, not prefixes, and only POST
check("rop/npm_other_post",  gh("/-/npm/v1/user", "POST", host="registry.npmjs.org"), "deny")
check("rop/npm_publish_put", gh("/some-package", "PUT", host="registry.npmjs.org"), "deny")
check("rop/npm_prefix",      gh("/-/npm/v1/security/advisories/bulk/x", "POST", host="registry.npmjs.org"), "deny")
check("rop/osv_other_post",  gh("/v1/query", "POST", host="api.osv.dev"), "deny")
check("rop/osv_put",         gh("/v1/querybatch", "PUT", host="api.osv.dev"), "deny")
# the exception is per-host: one host's allowed path is not allowed on another
check("rop/cross_host",      gh("/v1/querybatch", "POST", host="registry.npmjs.org"), "deny")
check("rop/cross_host2",     gh("/-/npm/v1/security/advisories/bulk", "POST", host="api.osv.dev"), "deny")
# and it injects no credential, like every other read-only host
check("rop/npm_no_creds",    hdrs("/-/npm/v1/security/advisories/bulk", "POST", "registry.npmjs.org"), {})

# ---- Claude Code's release bucket, the one host left from the retired Antigravity block ----
# Antigravity was removed on 2026-08-29; its hosts (antigravity.google, the auto-updater,
# antigravity-unleash.goog, oauth2/www.googleapis.com, lh3.googleusercontent.com) and the two
# cloudcode-pa OPEN_HOSTS entries went with it, along with the tests that asserted them.
# storage.googleapis.com stayed, because `claude install` and the native build's self-update
# fetch their tarballs from it. Antigravity came back on 2026-12-08 with fewer hosts (NOTES 69).
check("cc/tarball",          gh("/claude-code-dist-86c565f3-f756-42ad-8dfa-d59b1c096819/claude-code-releases/stable", "GET", host="storage.googleapis.com"), "allow")
# read-only like the rest of the tier: no writes to the bucket
check("cc/storage_put",      gh("/claude-code-dist/x", "PUT", host="storage.googleapis.com"), "deny")
check("cc/storage_post",     gh("/claude-code-dist/x", "POST", host="storage.googleapis.com"), "deny")
# and it injects no credential
check("cc/storage_no_creds", hdrs("/claude-code-dist/x", "GET", "storage.googleapis.com"), {})
# listing storage.googleapis.com did not open googleapis.com or Google generally
check("cc/other_googleapis", gh("/x", "GET", host="clients2.google.com"), "deny")
check("cc/play_log_denied",  gh("/log", "POST", host="play.googleapis.com"), "deny")
# antigravity.google (its install.sh) stayed closed when Antigravity came back (NOTES 69)
check("cc/antigravity_gone", gh("/cli/install.sh", "GET", host="antigravity.google"), "deny")

# ---- GitButler CLI install (NOTES 35): the five GETs of the install chain, in order ----
check("gb/install_sh",       gh("/install.sh", "GET", host="gitbutler.com"), "allow")
check("gb/installer_info",   gh("/installers/info/linux/x86_64", "GET", host="app.gitbutler.com"), "allow")
check("gb/installer_bin",    gh("/installers/latest/linux/x86_64/but-installer", "GET", host="releases.gitbutler.com"), "allow")
check("gb/releases",         gh("/releases", "GET", host="app.gitbutler.com"), "allow")
check("gb/but_bin",          gh("/releases/release/0.22.0-3180/linux/x86_64/but", "GET", host="releases.gitbutler.com"), "allow")
# the update-check shapes the installed CLI uses later are the same tier, same methods
check("gb/releases_version", gh("/releases/version/0.22.0", "GET", host="app.gitbutler.com"), "allow")
check("gb/releases_nightly", gh("/releases/nightly", "GET", host="app.gitbutler.com"), "allow")
check("gb/head",             gh("/install.sh", "HEAD", host="gitbutler.com"), "allow")
# read-only tier: no POST anywhere on the three, and no creds injected on the reads
check("gb/post_denied",      gh("/install.sh", "POST", host="gitbutler.com"), "deny")
check("gb/app_post_denied",  gh("/releases", "POST", host="app.gitbutler.com"), "deny")
check("gb/rel_put_denied",   gh("/releases/release/0.22.0-3180/linux/x86_64/but", "PUT", host="releases.gitbutler.com"), "deny")
check("gb/no_creds",         hdrs("/install.sh", "GET", "gitbutler.com"), {})
# docs + blog joined the item 31 doc tier once the agent actually read them (NOTES 36)
check("gb/docs",             gh("/cli-overview", "GET", host="docs.gitbutler.com"), "allow")
check("gb/blog",             gh("/git-worktrees", "GET", host="blog.gitbutler.com"), "allow")
check("gb/docs_post",        gh("/cli-overview", "POST", host="docs.gitbutler.com"), "deny")
check("gb/blog_post",        gh("/git-worktrees", "POST", host="blog.gitbutler.com"), "deny")
# exact hosts: opening five subdomains did not open the org's others
check("gb/api_denied",       gh("/x", "GET", host="api.gitbutler.com"), "deny")
check("gb/bare_denied",      gh("/x", "GET", host="gitbutler.io"), "deny")

# REST review-thread replies were NOT open when NOTES 41 landed — the GraphQL mutation was the
# only route. A client needed the REST transport on 2026-08-27, so it is now open and org-gated
# (NOTES 49); the cases live in the review-reply block below.

# ---- turborepo.dev (NOTES 40): the older domain a turbo.json "$schema" still points at ----
check("ro/turborepo_schema", gh("/schema.json", "GET", host="turborepo.dev"), "allow")
check("ro/turborepo_post",   gh("/schema.json", "POST", host="turborepo.dev"), "deny")
# the current domain was already open; the telemetry endpoint is neither and stays denied
check("ro/turbo_build",      gh("/schema.json", "GET", host="turbo.build"), "allow")
check("ro/turbo_telemetry",  gh("/api/turborepo/v1/events", "POST", host="telemetry.vercel.com"), "deny")
# version-pinned schema mirrors (NOTES 53): a pattern, read-only, and only the vX-Y-Z shape
check("ro/turborepo_ver",      gh("/schema.json", "GET", host="v2-11-2.turborepo.dev"), "allow")
check("ro/turborepo_ver_head", gh("/schema.json", "HEAD", host="v2-10-5.turborepo.dev"), "allow")
check("ro/turborepo_ver_post", gh("/schema.json", "POST", host="v2-11-2.turborepo.dev"), "deny")
check("ro/turborepo_ver_creds", hdrs("/schema.json", "GET", "v2-11-2.turborepo.dev"), {})
check("ro/turborepo_other_sub", gh("/x", "GET", host="telemetry.turborepo.dev"), "deny")
check("ro/turborepo_ver_nest",  gh("/x", "GET", host="a.v2-11-2.turborepo.dev"), "deny")
check("ro/turborepo_ver_suffix", gh("/x", "GET", host="v2-11-2.turborepo.dev.evil.com"), "deny")

# ---- Codex (NOTES 54): releases.openai.com read-only; the OpenAI API hosts are tunnelled ----
check("oa/releases_channel", gh("/codex/channels/latest", "GET", host="releases.openai.com"), "allow")
check("oa/releases_asset",   gh("/codex/releases/0.156.0/codex-package-x86_64-unknown-linux-musl.tar.gz", "GET", host="releases.openai.com"), "allow")
check("oa/releases_post",    gh("/codex/channels/latest", "POST", host="releases.openai.com"), "deny")
check("oa/releases_creds",   hdrs("/codex/channels/latest", "GET", "releases.openai.com"), {})
# the tunnelled hosts are passed through by the unit's --ignore-hosts and never reach the addon;
# if one ever does (a non-443 port), the addon fails closed rather than treating it as open
check("oa/chatgpt_bumped",   gh("/backend-api/codex/responses", "POST", host="chatgpt.com"), "deny")
check("oa/api_bumped",       gh("/v1/responses", "POST", host="api.openai.com"), "deny")
check("oa/auth_bumped",      gh("/oauth/token", "POST", host="auth.openai.com"), "deny")
# exact hosts: neither the ChatGPT telemetry subdomain nor the bare domain rides along
check("oa/ab_denied",        gh("/v1/rgstr", "POST", host="ab.chatgpt.com"), "deny")
check("oa/bare_denied",      gh("/x", "GET", host="openai.com"), "deny")

# ---- Antigravity (NOTES 69): updater + userinfo read-only; model backend and OAuth tunnelled ----
AG_UPDATER = "antigravity-cli-auto-updater-974169037036.us-central1.run.app"
check("ag/manifest",         gh("/manifests/linux_amd64.json", "GET", host=AG_UPDATER), "allow")
check("ag/manifest_post",    gh("/manifests/linux_amd64.json", "POST", host=AG_UPDATER), "deny")
check("ag/manifest_creds",   hdrs("/manifests/linux_amd64.json", "GET", AG_UPDATER), {})
check("ag/tarball",          gh("/antigravity-public/antigravity-cli/1.5.26-5842117080252416/linux-x64/cli_linux_x64.tar.gz", "GET", host="storage.googleapis.com"), "allow")
check("ag/userinfo",         gh("/oauth2/v2/userinfo", "GET", host="www.googleapis.com"), "allow")
check("ag/userinfo_post",    gh("/oauth2/v2/userinfo", "POST", host="www.googleapis.com"), "deny")
check("ag/userinfo_creds",   hdrs("/oauth2/v2/userinfo", "GET", "www.googleapis.com"), {})
# tunnelled by the unit; if one ever reaches the addon it fails closed
check("ag/cloudcode_bumped", gh("/v1internal:generateContent", "POST", host="cloudcode-pa.googleapis.com"), "deny")
check("ag/daily_bumped",     gh("/v1internal:generateContent", "POST", host="daily-cloudcode-pa.googleapis.com"), "deny")
check("ag/oauth_bumped",     gh("/token", "POST", host="oauth2.googleapis.com"), "deny")
# exact hosts: telemetry, the API-key backend and other Google names stay denied
check("ag/play_log",         gh("/log", "POST", host="play.googleapis.com"), "deny")
check("ag/genlang",          gh("/v1beta/models", "GET", host="generativelanguage.googleapis.com"), "deny")
check("ag/other_runapp",     gh("/x", "GET", host="evil-974169037036.us-central1.run.app"), "deny")

# ---- PyPI + uv (NOTES 37): index host and payload host both needed ----
check("py/simple_index",     gh("/simple/python-barcode/", "GET", host="pypi.org"), "allow")
check("py/json_api",         gh("/pypi/pillow/json", "GET", host="pypi.org"), "allow")
# the wheel itself is served from a different host, which is why both are listed
check("py/wheel",            gh("/packages/a1/b2/pillow-11.0.0-cp312-cp312-manylinux_2_28_x86_64.whl", "GET", host="files.pythonhosted.org"), "allow")
check("py/sdist",            gh("/packages/c3/d4/python_barcode-0.15.1.tar.gz", "GET", host="files.pythonhosted.org"), "allow")
# read-only tier: no uploads (twine's POST / would be exactly that), no creds
check("py/upload_denied",    gh("/legacy/", "POST", host="upload.pypi.org"), "deny")
check("py/simple_post",      gh("/simple/x/", "POST", host="pypi.org"), "deny")
check("py/files_post",       gh("/packages/x.whl", "POST", host="files.pythonhosted.org"), "deny")
check("py/no_creds",         hdrs("/simple/pillow/", "GET", "pypi.org"), {})
# exact hosts: test.pypi.org and the bare pythonhosted domain are not covered
check("py/testpypi_denied",  gh("/simple/pillow/", "GET", host="test.pypi.org"), "deny")
check("py/pythonhosted_bare",gh("/packages/x.whl", "GET", host="pythonhosted.org"), "deny")
# uv: the vanity installer host 302s to releases.astral.sh, so both are open
check("uv/install_sh",       gh("/uv/install.sh", "GET", host="astral.sh"), "allow")
check("uv/redirect_target",  gh("/installers/uv/latest/uv-installer.sh", "GET", host="releases.astral.sh"), "allow")
check("uv/binary_mirror",    gh("/github/uv/releases/download/0.12.3/uv-x86_64-unknown-linux-gnu.tar.gz", "GET", host="releases.astral.sh"), "allow")
# the second mirror the installer walks is github.com, already covered by the read rule
check("uv/github_mirror",    gh("/astral-sh/uv/releases/download/0.12.3/uv-x86_64-unknown-linux-gnu.tar.gz"), "allow")
check("uv/post_denied",      gh("/uv/install.sh", "POST", host="astral.sh"), "deny")
check("uv/docs_denied",      gh("/x", "GET", host="docs.astral.sh"), "deny")
# the CLI's telemetry/AI backends are NOT part of this and stay denied
check("gb/posthog_denied",   gh("/batch", "POST", host="eu.i.posthog.com"), "deny")
check("gb/openrouter_denied",gh("/api/v1/chat/completions", "POST", host="openrouter.ai"), "deny")

# ---- moshi (NOTES 42) removed 2026-12-11 (NOTES 72): every one of its hosts is denied again ----
for _h in ("getmoshi.app", "cdn.getmoshi.app", "i.getmoshi.app", "api.getmoshi.app"):
    check(f"mo/{_h}_get_denied",  gh("/x", "GET",  host=_h), "deny")
    check(f"mo/{_h}_post_denied", gh("/x", "POST", host=_h), "deny")

# ---- two more Debian read-only mirrors (NOTES 44): ISO images + the US apt redirector ----
# cdimage: the image, and the signed checksum files a verified download also fetches
check("dm/cdimage_iso",      gh("/debian-cd/current/amd64/iso-dvd/debian-13.1.0-amd64-DVD-1.iso", "GET", host="cdimage.debian.org"), "allow")
check("dm/cdimage_live",     gh("/images/unofficial/non-free/images-including-firmware/current/amd64/iso-cd/firmware-13.1.0-amd64-netinst.iso", "GET", host="cdimage.debian.org"), "allow")
check("dm/cdimage_sums",     gh("/debian-cd/current/amd64/iso-dvd/SHA512SUMS", "GET", host="cdimage.debian.org"), "allow")
check("dm/cdimage_sig",      gh("/debian-cd/current/amd64/iso-dvd/SHA512SUMS.sign", "GET", host="cdimage.debian.org"), "allow")
check("dm/cdimage_head",     gh("/debian-cd/current/amd64/iso-dvd/debian-13.1.0-amd64-DVD-1.iso", "HEAD", host="cdimage.debian.org"), "allow")
# http.us: the apt shapes — dists metadata and a pool .deb. Plain HTTP rides the same host
# rule, since no rule in the addon matches on port or scheme.
check("dm/httpus_release",   gh("/debian/dists/stable/InRelease", "GET", host="http.us.debian.org"), "allow")
check("dm/httpus_packages",  gh("/debian/dists/stable/main/binary-amd64/Packages.xz", "GET", host="http.us.debian.org"), "allow")
check("dm/httpus_pool",      gh("/debian/pool/main/c/curl/curl_8.14.1-2_amd64.deb", "GET", host="http.us.debian.org"), "allow")
# read-only like every other entry in the tier
check("dm/cdimage_post",     gh("/debian-cd/x", "POST", host="cdimage.debian.org"), "deny")
check("dm/cdimage_put",      gh("/debian-cd/x.iso", "PUT", host="cdimage.debian.org"), "deny")
check("dm/httpus_post",      gh("/debian/x", "POST", host="http.us.debian.org"), "deny")
# and credential-free, like every non-GitHub host
check("dm/cdimage_no_creds", hdrs("/debian-cd/current/amd64/iso-dvd/SHA512SUMS", "GET", "cdimage.debian.org"), {})
check("dm/httpus_no_creds",  hdrs("/debian/dists/stable/InRelease", "GET", "http.us.debian.org"), {})
# exact hosts, as always: neither the parent domain nor a sibling mirror rides along
check("dm/bare_debian",      gh("/", "GET", host="debian.org"), "deny")
check("dm/ftp_us_denied",    gh("/debian/dists/stable/InRelease", "GET", host="ftp.us.debian.org"), "deny")
check("dm/http_de_denied",   gh("/debian/dists/stable/InRelease", "GET", host="http.de.debian.org"), "deny")
check("dm/cdimage_net",      gh("/debian-cd/x.iso", "GET", host="cdimage.debian.net"), "deny")

# ---- the cdimage ISO redirect chain (NOTES 45) ----
# Second front door: get.debian.org, the other CNAME for the same site, on an /images/ path.
check("cd/get_debian",       gh("/images/archive/12.2.0/amd64/iso-cd/debian-12.2.0-amd64-netinst.iso", "GET", host="get.debian.org"), "allow")
check("cd/get_debian_post",  gh("/images/x", "POST", host="get.debian.org"), "deny")
# The ACC Umea backends an ISO 302s onto. laotzu/gemmei/chuangtzu answer 200 directly...
check("cd/laotzu",           gh("/cdimage/archive/12.2.0/amd64/iso-cd/debian-12.2.0-amd64-netinst.iso", "GET", host="laotzu.ftp.acc.umu.se"), "allow")
check("cd/gemmei",           gh("/cdimage/archive/12.2.0/amd64/iso-dvd/debian-12.2.0-amd64-DVD-1.iso", "GET", host="gemmei.ftp.acc.umu.se"), "allow")
check("cd/chuangtzu",        gh("/debian-cd/current/amd64/iso-dvd/debian-13.6.0-amd64-DVD-1.iso", "GET", host="chuangtzu.ftp.acc.umu.se"), "allow")
# ...and these four 302 again into the pool, so a download can pass through them too.
check("cd/ftp_acc",          gh("/debian-cd/12.2.0/amd64/iso-cd/SHA256SUMS", "GET", host="ftp.acc.umu.se"), "allow")
check("cd/saimei",           gh("/cdimage/archive/12.2.0/amd64/iso-cd/debian-12.2.0-amd64-netinst.iso", "GET", host="saimei.ftp.acc.umu.se"), "allow")
check("cd/hammurabi",        gh("/cdimage/archive/12.2.0/amd64/iso-cd/debian-12.2.0-amd64-netinst.iso", "GET", host="hammurabi.ftp.acc.umu.se"), "allow")
check("cd/napoleon",         gh("/cdimage/archive/12.2.0/amd64/iso-cd/debian-12.2.0-amd64-netinst.iso", "GET", host="napoleon.ftp.acc.umu.se"), "allow")
check("cd/tutankhamon",      gh("/cdimage/archive/12.2.0/amd64/iso-cd/debian-12.2.0-amd64-netinst.iso", "GET", host="tutankhamon.ftp.acc.umu.se"), "allow")
# the /mirror/-prefixed path shape seen in the deny log rides the same host rule
check("cd/laotzu_mirror",    gh("/mirror/cdimage/archive/12.2.0/amd64/iso-cd/debian-12.2.0-amd64-netinst.iso", "GET", host="laotzu.ftp.acc.umu.se"), "allow")
check("cd/laotzu_head",      gh("/cdimage/archive/12.2.0/amd64/iso-cd/debian-12.2.0-amd64-netinst.iso", "HEAD", host="laotzu.ftp.acc.umu.se"), "allow")
# read-only and credential-free, like every other entry in the tier
check("cd/laotzu_post",      gh("/cdimage/x", "POST", host="laotzu.ftp.acc.umu.se"), "deny")
check("cd/gemmei_put",       gh("/cdimage/x.iso", "PUT", host="gemmei.ftp.acc.umu.se"), "deny")
check("cd/laotzu_no_creds",  hdrs("/cdimage/archive/12.2.0/amd64/iso-cd/debian-12.2.0-amd64-netinst.iso", "GET", "laotzu.ftp.acc.umu.se"), {})
# The mirror-LIST hosts stay denied: they were tried by hand after cdimage 403'd, and are not
# part of the redirect chain (NOTES 45). Opening them would open arbitrary third-party mirrors.
check("cd/kernel_org_denied",   gh("/debian-cd/12.2.0/amd64/iso-cd/SHA256SUMS", "GET", host="mirrors.kernel.org"), "deny")
check("cd/leaseweb_denied",     gh("/debian-cd/12.2.0/amd64/iso-cd/SHA256SUMS", "GET", host="mirror.us.leaseweb.net"), "deny")
# cloud.debian.org is on the SAME TLS cert as the hosts above and is also in the deny log, but
# it serves qcow2 cloud images — a different artifact and a separate ask. Pinned as denied so
# "it was on the cert" never becomes a reason it quietly rode along.
check("cd/cloud_debian_denied", gh("/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.qcow2", "GET", host="cloud.debian.org"), "deny")
# still exact hosts: the ACC parent domains and an unlisted sibling are not suffix-matched
check("cd/acc_parent",       gh("/x", "GET", host="acc.umu.se"), "deny")
check("cd/accum_se",         gh("/x", "GET", host="mirror.accum.se"), "deny")
check("cd/ac2_alias",        gh("/x", "GET", host="laotzu.ftp.ac2.se"), "deny")
check("cd/unlisted_backend", gh("/x", "GET", host="caesar.ftp.acc.umu.se"), "deny")

# ---- nix (NOTES 46) ----
# Install: nixos.org is the entry point and 302s to releases.nixos.org, which serves both the
# script the redirect lands on and the binary tarball that script fetches.
check("nix/install_entry",   gh("/nix/install", "GET", host="nixos.org"), "allow")
check("nix/install_script",  gh("/nix/nix-2.35.2/install", "GET", host="releases.nixos.org"), "allow")
check("nix/install_tarball", gh("/nix/nix-2.35.2/nix-2.35.2-x86_64-linux.tar.xz", "GET", host="releases.nixos.org"), "allow")
# Channels: the installer's last step, and what every later `nix-channel --update` walks.
check("nix/channel_redir",   gh("/nixpkgs-unstable", "GET", host="channels.nixos.org"), "allow")
check("nix/channel_expr",    gh("/nixpkgs/nixpkgs-26.11pre1062790.c27cdad491a9/nixexprs.tar.xz", "GET", host="releases.nixos.org"), "allow")
check("nix/flake_registry",  gh("/flake-registry.json", "GET", host="channels.nixos.org"), "allow")
# The binary cache — the three request shapes nix makes, and the HEAD it uses to probe existence.
check("nix/cache_info",      gh("/nix-cache-info", "GET", host="cache.nixos.org"), "allow")
check("nix/cache_narinfo",   gh("/31dr55fb8a67a91hvhhv259k5wwmvm1b.narinfo", "GET", host="cache.nixos.org"), "allow")
check("nix/cache_nar",       gh("/nar/0yd3lg4nyfnkcs84ij0kz0falh26lw908b0pakxfbzcy46rjns45.nar.zst", "GET", host="cache.nixos.org"), "allow")
check("nix/cache_head",      gh("/31dr55fb8a67a91hvhhv259k5wwmvm1b.narinfo", "HEAD", host="cache.nixos.org"), "allow")
# Read-only and credential-free, like every other entry in the tier. The PUT is the one that
# matters: that is the shape `nix copy --to` uses to push store paths OUT, so pin it denied.
check("nix/cache_put",       gh("/31dr55fb8a67a91hvhhv259k5wwmvm1b.narinfo", "PUT", host="cache.nixos.org"), "deny")
check("nix/cache_post",      gh("/nar/x.nar.zst", "POST", host="cache.nixos.org"), "deny")
check("nix/releases_post",   gh("/nix/x", "POST", host="releases.nixos.org"), "deny")
check("nix/channels_post",   gh("/nixpkgs-unstable", "POST", host="channels.nixos.org"), "deny")
check("nix/cache_no_creds",  hdrs("/nix-cache-info", "GET", "cache.nixos.org"), {})
check("nix/nixos_no_creds",  hdrs("/nix/install", "GET", "nixos.org"), {})
# Still exact hosts: the neighbouring nixos.org names are not suffix-matched, and the docs sites
# follow the item 31 rule (added on a real 403, not ahead of one).
check("nix/search_denied",   gh("/", "GET", host="search.nixos.org"), "deny")
check("nix/wiki_denied",     gh("/wiki/Main_Page", "GET", host="nixos.wiki"), "deny")
check("nix/nixdev_denied",   gh("/manual/nix/stable/", "GET", host="nix.dev"), "deny")
# A third-party cache and a different installer: each its own decision, neither part of the ask.
check("nix/cachix_denied",   gh("/x.narinfo", "GET", host="nix-community.cachix.org"), "deny")
check("nix/detsys_denied",   gh("/nix", "GET", host="install.determinate.systems"), "deny")

# ---- vite-plus node runtimes (NOTES 47) ----
# The three shapes a `vp env install` walks, plus HEAD.
check("vp/index",            gh("/download/release/index.json", "GET", host="unofficial-builds.nodejs.org"), "allow")
check("vp/shasums",          gh("/download/release/v26.7.0/SHASUMS256.txt", "GET", host="unofficial-builds.nodejs.org"), "allow")
check("vp/tarball_xz",       gh("/download/release/v26.7.0/node-v26.7.0-linux-x64-musl.tar.xz", "GET", host="unofficial-builds.nodejs.org"), "allow")
check("vp/tarball_gz",       gh("/download/release/v26.8.1/node-v26.8.1-linux-x64-musl.tar.gz", "GET", host="unofficial-builds.nodejs.org"), "allow")
check("vp/head",             gh("/download/release/index.json", "HEAD", host="unofficial-builds.nodejs.org"), "allow")
# The whole host is open to reads, so a path we have never seen is fine too...
check("vp/unseen_path",      gh("/download/nightly/v27.0.0-nightly/SHASUMS256.txt", "GET", host="unofficial-builds.nodejs.org"), "allow")
# ...but it is still read-only and credential-free, like every entry in the tier.
check("vp/post_denied",      gh("/download/release/index.json", "POST", host="unofficial-builds.nodejs.org"), "deny")
check("vp/put_denied",       gh("/download/release/x.tar.xz", "PUT", host="unofficial-builds.nodejs.org"), "deny")
check("vp/no_creds",         hdrs("/download/release/index.json", "GET", "unofficial-builds.nodejs.org"), {})
# Still an exact host: the parent domain and neighbouring names are not suffix-matched.
# nodejs.org itself is separately open (pnpm's manage-Node), but these two are not.
check("vp/bare_nodejs_org",  gh("/dist/index.json", "GET", host="nodejs.org"), "allow")
check("vp/unofficial_bare",  gh("/download/release/index.json", "GET", host="unofficial-builds.org"), "deny")
check("vp/nodejs_sub",       gh("/download/release/index.json", "GET", host="builds.nodejs.org"), "deny")

# ---- review-thread replies (REST), NOTES 49: transport parity with the GraphQL mutation ----
check("reply/allowed",         gh("/repos/votingworks/vxsuite/pulls/9222/comments/3865257849/replies", "POST", host=API), "allow")
check("reply/other_org",       gh("/repos/eventualbuddha/dotfiles/pulls/1/comments/2/replies", "POST", host=API), "allow")
check("reply/org_case_insens", gh("/repos/VotingWorks/vxsuite/pulls/1/comments/2/replies", "POST", host=API), "allow")
check("reply/forbidden_org",   gh("/repos/torvalds/linux/pulls/1/comments/2/replies", "POST", host=API), "deny")
# the org rides on the path, so no percent-encoded tail may retarget it (as in the rules above)
check("reply/pct_traversal",
      gh("/repos/votingworks/vxsuite%2f..%2f..%2ftorvalds%2flinux/pulls/1/comments/2/replies", "POST", host=API), "deny")
# anchored at /replies with numeric ids on both sides — nothing else under the PR rides along
check("reply/nonnumeric_comment", gh("/repos/votingworks/vxsuite/pulls/1/comments/abc/replies", "POST", host=API), "deny")
check("reply/nonnumeric_pr",   gh("/repos/votingworks/vxsuite/pulls/x/comments/2/replies", "POST", host=API), "deny")
check("reply/no_replies_seg",  gh("/repos/votingworks/vxsuite/pulls/1/comments/2", "POST", host=API), "deny")
check("reply/subpath",         gh("/repos/votingworks/vxsuite/pulls/1/comments/2/replies/3", "POST", host=API), "deny")
# only POST: editing or dropping a review comment is a different route and stays shut
check("reply/patch_denied",    gh("/repos/votingworks/vxsuite/pulls/1/comments/2/replies", "PATCH", host=API), "deny")
check("reply/delete_denied",   gh("/repos/votingworks/vxsuite/pulls/1/comments/2", "DELETE", host=API), "deny")

# ---- comment deletion (REST), NOTES 49: one comment, org-gated ----
check("delcomment/allowed",      gh("/repos/votingworks/vxsuite/issues/comments/5195760611", "DELETE", host=API), "allow")
check("delcomment/other_org",    gh("/repos/eventualbuddha/dotfiles/issues/comments/7", "DELETE", host=API), "allow")
check("delcomment/org_case",     gh("/repos/VotingWorks/vxsuite/issues/comments/7", "DELETE", host=API), "allow")
check("delcomment/forbidden_org",gh("/repos/torvalds/linux/issues/comments/7", "DELETE", host=API), "deny")
check("delcomment/pct_traversal",
      gh("/repos/votingworks/vxsuite%2f..%2f..%2ftorvalds%2flinux/issues/comments/7", "DELETE", host=API), "deny")
# numeric id only, anchored — no subpath, and the issue itself is NOT deletable through this
check("delcomment/nonnumeric",   gh("/repos/votingworks/vxsuite/issues/comments/abc", "DELETE", host=API), "deny")
check("delcomment/subpath",      gh("/repos/votingworks/vxsuite/issues/comments/7/reactions", "DELETE", host=API), "deny")
check("delcomment/issue_itself", gh("/repos/votingworks/vxsuite/issues/7", "DELETE", host=API), "deny")
# review comments and reviews are a different route and were not opened
check("delcomment/review_comment", gh("/repos/votingworks/vxsuite/pulls/comments/7", "DELETE", host=API), "deny")
# ...and the paired GraphQL op is allowed, which is what the REST 403 used to fall through to
check("delcomment/gql", decide("mutation{deleteIssueComment(input:$i){clientMutationId}}",
                              {"input": {"id": "IC_1"}}, {"votingworks"}), "mutation-ok")
check("delcomment/gql_forbidden_org",
      decide("mutation{deleteIssueComment(input:$i){clientMutationId}}",
             {"input": {"id": "IC_9"}}, {"torvalds"}), "deny")

# ---- comment edit (REST), NOTES 62: issue/PR conversation and review comments, org-gated ----
check("editcomment/review",        gh("/repos/votingworks/arlo/pulls/comments/4330541743", "PATCH", host=API), "allow")
check("editcomment/issue",         gh("/repos/votingworks/vxsuite/issues/comments/5195760611", "PATCH", host=API), "allow")
check("editcomment/other_org",     gh("/repos/eventualbuddha/dotfiles/pulls/comments/7", "PATCH", host=API), "allow")
check("editcomment/org_case",      gh("/repos/VotingWorks/vxsuite/issues/comments/7", "PATCH", host=API), "allow")
check("editcomment/forbidden_org", gh("/repos/torvalds/linux/pulls/comments/7", "PATCH", host=API), "deny")
check("editcomment/forbidden_org_issue", gh("/repos/torvalds/linux/issues/comments/7", "PATCH", host=API), "deny")
check("editcomment/pct_traversal",
      gh("/repos/votingworks/vxsuite%2f..%2f..%2ftorvalds%2flinux/pulls/comments/7", "PATCH", host=API), "deny")
check("editcomment/nonnumeric",    gh("/repos/votingworks/vxsuite/pulls/comments/abc", "PATCH", host=API), "deny")
check("editcomment/subpath",       gh("/repos/votingworks/vxsuite/pulls/comments/7/reactions", "PATCH", host=API), "deny")
check("editcomment/issue_itself",  gh("/repos/votingworks/vxsuite/issues/7", "PATCH", host=API), "deny")
check("editcomment/pr_comments",   gh("/repos/votingworks/vxsuite/pulls/7/comments", "PATCH", host=API), "deny")
# PATCH only: a review comment still can't be deleted, and PUT/POST on the same path stay shut
check("editcomment/review_delete", gh("/repos/votingworks/vxsuite/pulls/comments/7", "DELETE", host=API), "deny")
check("editcomment/put_denied",    gh("/repos/votingworks/vxsuite/pulls/comments/7", "PUT", host=API), "deny")
check("editcomment/post_denied",   gh("/repos/votingworks/vxsuite/issues/comments/7", "POST", host=API), "deny")
# ...and the paired GraphQL ops
check("editcomment/gql_review", decide("mutation{updatePullRequestReviewComment(input:$i){clientMutationId}}",
                                       {"input": {"pullRequestReviewCommentId": "PRRC_1", "body": "x"}}, {"votingworks"}), "mutation-ok")
check("editcomment/gql_review_forbidden",
      decide("mutation{updatePullRequestReviewComment(input:$i){clientMutationId}}",
             {"input": {"pullRequestReviewCommentId": "PRRC_9", "body": "x"}}, {"torvalds"}), "deny")
check("editcomment/gql_issue",  decide("mutation{updateIssueComment(input:$i){clientMutationId}}",
                                       {"input": {"id": "IC_1", "body": "x"}}, {"votingworks"}), "mutation-ok")
check("editcomment/resolve",    resolve([{"__typename": "PullRequestReviewComment",
                                          "repository": {"owner": {"login": "votingworks"}}}]), {"votingworks"})
# deleting a review comment over GraphQL is still not open either
check("editcomment/gql_review_delete",
      decide("mutation{deletePullRequestReviewComment(input:$i){clientMutationId}}",
             {"input": {"id": "PRRC_1"}}, {"votingworks"}), "deny")

# ---- branch rename (REST), NOTES 49: org-gated, same %2F handling as the delete rule ----
check("rename/plain",          gh("/repos/votingworks/vxsuite/branches/main/rename", "POST", host=API), "allow")
check("rename/pct_slash",      gh("/repos/votingworks/vxsuite/branches/brian%2Fesm-lib-batch-3/rename", "POST", host=API), "allow")
check("rename/literal_slash",  gh("/repos/votingworks/vxsuite/branches/brian/vitest-5/rename", "POST", host=API), "allow")
check("rename/dotted",         gh("/repos/votingworks/vxsuite/branches/release-1.2.3/rename", "POST", host=API), "allow")
check("rename/other_org",      gh("/repos/eventualbuddha/dotfiles/branches/wip/rename", "POST", host=API), "allow")
check("rename/org_case",       gh("/repos/VotingWorks/vxsuite/branches/wip/rename", "POST", host=API), "allow")
check("rename/forbidden_org",  gh("/repos/torvalds/linux/branches/master/rename", "POST", host=API), "deny")
# traversal through the branch segment, encoded and literal, must not retarget the repo
check("rename/pct_traversal_ref",
      gh("/repos/votingworks/vxsuite/branches/..%2F..%2F..%2F..%2Ftorvalds%2Flinux%2Fbranches%2Fmaster/rename",
         "POST", host=API), "deny")
check("rename/dot_segment",    gh("/repos/votingworks/vxsuite/branches/a/./b/rename", "POST", host=API), "deny")
check("rename/empty_segment",  gh("/repos/votingworks/vxsuite/branches/a//b/rename", "POST", host=API), "deny")
check("rename/other_escape",   gh("/repos/votingworks/vxsuite/branches/%2e%2e%2Fx/rename", "POST", host=API), "deny")
check("rename/pct_traversal_repo",
      gh("/repos/votingworks/vxsuite%2f..%2f..%2ftorvalds%2flinux/branches/main/rename", "POST", host=API), "deny")
# anchored at /rename: the branches API's other endpoints stay shut, and so do other methods
check("rename/no_rename_seg",  gh("/repos/votingworks/vxsuite/branches/main", "POST", host=API), "deny")
check("rename/protection",     gh("/repos/votingworks/vxsuite/branches/main/protection", "POST", host=API), "deny")
check("rename/delete_denied",  gh("/repos/votingworks/vxsuite/branches/main/rename", "DELETE", host=API), "deny")
# reads on the branches API were already open through the GET/HEAD rule
check("rename/list_get",       gh("/repos/votingworks/vxsuite/branches", "GET", host=API), "allow")

# ---- the read-only hosts added 2026-09-03 (NOTES 48) ----
check("ro48/acp_registry",   gh("/registry/v1/latest/registry.json", "GET", host="cdn.agentclientprotocol.com"), "allow")
check("ro48/acp_head",       gh("/registry/v1/latest/registry.json", "HEAD", host="cdn.agentclientprotocol.com"), "allow")
check("ro48/acp_post",       gh("/registry/v1/latest/registry.json", "POST", host="cdn.agentclientprotocol.com"), "deny")
check("ro48/acp_bare",       gh("/registry.json", "GET", host="agentclientprotocol.com"), "deny")
# claude.ai: the install one-liner, which used to 403 on purpose (see the NOTES 48 comment)
check("ro48/claude_install", gh("/install.sh", "GET", host="claude.ai"), "allow")
check("ro48/claude_post",    gh("/api/organizations", "POST", host="claude.ai"), "deny")
check("ro48/claude_no_creds", hdrs("/install.sh", "GET", "claude.ai"), {})
# ...and its payload host was already open, which is why this is an entry point, not new reach
check("ro48/claude_tarball", gh("/claude-code-dist/x.tar.gz", "GET", host="storage.googleapis.com"), "allow")
# doc sites, GET-only
check("ro48/vitest_docs",    gh("/guide/mocking/modules", "GET", host="vitest.dev"), "allow")
check("ro48/vitest_post",    gh("/guide/mocking/modules", "POST", host="vitest.dev"), "deny")
check("ro48/circle_support", gh("/hc/en-us/articles/5645222646939-Data-retention-policy", "GET", host="support.circleci.com"), "allow")
check("ro48/circle_support_post", gh("/hc/en-us", "POST", host="support.circleci.com"), "deny")
# exact hosts: support.circleci.com is not circleci.com, which has its own handler (section 3a)
check("ro48/circle_support_no_creds", hdrs("/hc/en-us", "GET", "support.circleci.com"), {})

# ---- viteplus.dev (NOTES 55): vite-plus docs, the same doc-site shape as vitest.dev ----
check("ro55/viteplus_docs",     gh("/guide/", "GET", host="viteplus.dev"), "allow")
check("ro55/viteplus_root",     gh("/", "GET", host="viteplus.dev"), "allow")
check("ro55/viteplus_post",     gh("/guide/", "POST", host="viteplus.dev"), "deny")
check("ro55/viteplus_no_creds", hdrs("/guide/", "GET", "viteplus.dev"), {})

# ---- oxc.rs (NOTES 56): oxc docs (oxlint/oxfmt), the same doc-site shape as viteplus.dev ----
check("ro56/oxc_docs",     gh("/docs/guide/usage/linter.html", "GET", host="oxc.rs"), "allow")
check("ro56/oxc_root",     gh("/", "GET", host="oxc.rs"), "allow")
check("ro56/oxc_post",     gh("/docs/guide/usage/linter.html", "POST", host="oxc.rs"), "deny")
check("ro56/oxc_no_creds", hdrs("/docs/guide/usage/linter.html", "GET", "oxc.rs"), {})

# ---- VS Code server download (NOTES 57): update host 302s to the prss host; both read-only ----
_VSC_SRV = "/commit:a5b500951314efd502d07465bd138dfbd714a960/server-linux-x64/stable"
_VSC_TGZ = "/dbazure/download/stable/a5b500951314efd502d07465bd138dfbd714a960/vscode-server-linux-x64.tar.gz"
check("ro57/vscode_update_get",  gh(_VSC_SRV, "GET", host="update.code.visualstudio.com"), "allow")
check("ro57/vscode_update_cli",  gh("/commit:a5b500951314efd502d07465bd138dfbd714a960/cli-alpine-x64/stable", "GET", host="update.code.visualstudio.com"), "allow")
check("ro57/vscode_update_post", gh(_VSC_SRV, "POST", host="update.code.visualstudio.com"), "deny")
check("ro57/vscode_update_no_creds", hdrs(_VSC_SRV, "GET", "update.code.visualstudio.com"), {})
check("ro57/vscode_prss_get",    gh(_VSC_TGZ, "GET", host="vscode.download.prss.microsoft.com"), "allow")
check("ro57/vscode_prss_post",   gh(_VSC_TGZ, "POST", host="vscode.download.prss.microsoft.com"), "deny")
check("ro57/vscode_prss_no_creds", hdrs(_VSC_TGZ, "GET", "vscode.download.prss.microsoft.com"), {})
# the server's own hosts, seen in the same deny-log burst, stay shut (not asked for; telemetry never)
check("ro57/vscode_marketplace_shut", gh("/_apis/public/gallery/extensionquery", "POST", host="marketplace.visualstudio.com"), "deny")
check("ro57/vscode_cdn_shut",         gh("/extensions/marketplace.json", "GET", host="main.vscode-cdn.net"), "deny")
check("ro57/vscode_exptas_shut",      gh("/vscode/ab", "GET", host="default.exp-tas.com"), "deny")
check("ro57/vscode_telemetry_shut",   gh("/OneCollector/1.0", "POST", host="mobile.events.data.microsoft.com"), "deny")

# ---- Electron (NOTES 58): docs + Node headers on www, headers 302 to artifacts; binary via GitHub ----
check("ro58/electron_docs",     gh("/docs/latest/api/browser-window", "GET", host="www.electronjs.org"), "allow")
check("ro58/electron_root",     gh("/", "GET", host="www.electronjs.org"), "allow")
check("ro58/electron_post",     gh("/docs/latest/api/browser-window", "POST", host="www.electronjs.org"), "deny")
check("ro58/electron_no_creds", hdrs("/docs/latest/api/browser-window", "GET", "www.electronjs.org"), {})
check("ro58/electron_apex_shut", gh("/docs/latest/", "GET", host="electronjs.org"), "deny")
# node-gyp headers: www front, 302 to artifacts
_EL_HDR = "/headers/v44.7.0/node-v44.7.0-headers.tar.gz"
_EL_HDR_CDN = "/headers/dist/v44.7.0/node-v44.7.0-headers.tar.gz"
check("ro58/electron_headers_front",    gh(_EL_HDR, "GET", host="www.electronjs.org"), "allow")
check("ro58/electron_headers_shasums",  gh("/headers/v44.7.0/SHASUMS256.txt", "GET", host="www.electronjs.org"), "allow")
check("ro58/electron_artifacts_get",    gh(_EL_HDR_CDN, "GET", host="artifacts.electronjs.org"), "allow")
check("ro58/electron_artifacts_post",   gh(_EL_HDR_CDN, "POST", host="artifacts.electronjs.org"), "deny")
check("ro58/electron_artifacts_no_creds", hdrs(_EL_HDR_CDN, "GET", "artifacts.electronjs.org"), {})
# the binary itself: @electron/get -> github.com release asset -> release-assets CDN (both already open)
_EL_ZIP = "/electron/electron/releases/download/v44.7.0/electron-v44.7.0-linux-x64.zip"
check("ro58/electron_zip_github",   gh(_EL_ZIP), "allow")
check("ro58/electron_sums_github",  gh("/electron/electron/releases/download/v44.7.0/SHASUMS256.txt"), "allow")
check("ro58/electron_zip_cdn",      gh("/github-production-release-asset/9384267/4c5959fd-561c-4cdc-9996-bea19575fd9a", "GET", host="release-assets.githubusercontent.com"), "allow")
check("ro58/electron_zip_cdn_no_creds", hdrs("/github-production-release-asset/9384267/4c5959fd-561c-4cdc-9996-bea19575fd9a", "GET", "release-assets.githubusercontent.com"), {})

# ---- Yarn (NOTES 59): registry.yarnpkg.com = npm mirror (+ audit POSTs); repo.yarnpkg.com = Berry bundles ----
check("ro59/yarn_reg_meta",     gh("/electron", "GET", host="registry.yarnpkg.com"), "allow")
check("ro59/yarn_reg_tgz",      gh("/electron/-/electron-44.7.0.tgz", "GET", host="registry.yarnpkg.com"), "allow")
check("ro59/yarn_reg_scoped",   gh("/@yarnpkg/cli-dist", "GET", host="registry.yarnpkg.com"), "allow")
check("ro59/yarn_reg_yarn1_tgz", gh("/yarn/-/yarn-1.22.22.tgz", "GET", host="registry.yarnpkg.com"), "allow")
check("ro59/yarn_reg_no_creds", hdrs("/electron", "GET", "registry.yarnpkg.com"), {})
# audit POSTs: Berry's bulk endpoint and Yarn 1's /audits, exact paths, nothing else
check("ro59/yarn_audit_bulk",   gh("/-/npm/v1/security/advisories/bulk", "POST", host="registry.yarnpkg.com"), "allow")
check("ro59/yarn_audit_v1",     gh("/-/npm/v1/security/audits", "POST", host="registry.yarnpkg.com"), "allow")
check("ro59/yarn_audit_no_creds", hdrs("/-/npm/v1/security/advisories/bulk", "POST", "registry.yarnpkg.com"), {})
check("ro59/yarn_other_post",   gh("/-/npm/v1/user", "POST", host="registry.yarnpkg.com"), "deny")
check("ro59/yarn_publish_put",  gh("/some-package", "PUT", host="registry.yarnpkg.com"), "deny")
check("ro59/yarn_audit_prefix", gh("/-/npm/v1/security/audits/x", "POST", host="registry.yarnpkg.com"), "deny")
check("ro59/yarn_audit_cross",  gh("/-/npm/v1/security/audits", "POST", host="registry.npmjs.org"), "deny")
# Berry bundle host
_YARN_JS = "/4.18.1/packages/yarnpkg-cli/bin/yarn.js"
check("ro59/yarn_repo_bundle",  gh(_YARN_JS, "GET", host="repo.yarnpkg.com"), "allow")
check("ro59/yarn_repo_tags",    gh("/tags", "GET", host="repo.yarnpkg.com"), "allow")
check("ro59/yarn_repo_post",    gh(_YARN_JS, "POST", host="repo.yarnpkg.com"), "deny")
check("ro59/yarn_repo_no_creds", hdrs(_YARN_JS, "GET", "repo.yarnpkg.com"), {})
# not opened: the docs site and the classic redirector (its target, GitHub releases, is open anyway)
check("ro59/yarn_docs_shut",    gh("/", "GET", host="yarnpkg.com"), "deny")
check("ro59/yarn_classic_shut", gh("/latest.tar.gz", "GET", host="classic.yarnpkg.com"), "deny")

# ---- ocrs models (NOTES 60): one exact accelerate-endpoint bucket host, no S3 wildcard ----
_OCRS = "ocrs-models.s3-accelerate.amazonaws.com"
check("ro60/ocrs_detect",       gh("/text-detection.rten", "GET", host=_OCRS), "allow")
check("ro60/ocrs_recog_head",   gh("/text-recognition.rten", "HEAD", host=_OCRS), "allow")
check("ro60/ocrs_put",          gh("/text-detection.rten", "PUT", host=_OCRS), "deny")
check("ro60/ocrs_post",         gh("/", "POST", host=_OCRS), "deny")
check("ro60/ocrs_no_creds",     hdrs("/text-detection.rten", "GET", _OCRS), {})
# the same bucket under other S3 names, other accelerate buckets, and the bare endpoint stay shut
check("ro60/ocrs_plain_s3",     gh("/text-detection.rten", "GET", host="ocrs-models.s3.amazonaws.com"), "deny")
check("ro60/ocrs_path_style",   gh("/ocrs-models/text-detection.rten", "GET", host="s3-accelerate.amazonaws.com"), "deny")
check("ro60/other_accel_bucket", gh("/x", "GET", host="evil.s3-accelerate.amazonaws.com"), "deny")

# ---- NodeSource apt repo (NOTES 61): setup script, signing key, and repo, one host, read-only ----
check("ro61/nodesource_setup",    gh("/setup_26.x", "GET", host="deb.nodesource.com"), "allow")
check("ro61/nodesource_key",      gh("/gpgkey/nodesource-repo.gpg.key", "GET", host="deb.nodesource.com"), "allow")
check("ro61/nodesource_release",  gh("/node_26.x/dists/nodistro/InRelease", "GET", host="deb.nodesource.com"), "allow")
check("ro61/nodesource_post",     gh("/setup_26.x", "POST", host="deb.nodesource.com"), "deny")
check("ro61/nodesource_no_creds", hdrs("/setup_26.x", "GET", "deb.nodesource.com"), {})
check("ro61/nodesource_rpm_shut", gh("/", "GET", host="rpm.nodesource.com"), "deny")

# ---- herdr-core releases (NOTES 63): tarballs + manifest on one exact host, read-only ----
check("ro63/herdr_core_tarball",  gh("/core/0.1.19/herdr-core-linux-x86_64.tar.gz", "GET", host="releases.herdr.dev"), "allow")
check("ro63/herdr_core_manifest", gh("/core/latest.json", "GET", host="releases.herdr.dev"), "allow")
check("ro63/herdr_head",          gh("/core/latest.json", "HEAD", host="releases.herdr.dev"), "allow")
check("ro63/herdr_post",          gh("/core/latest.json", "POST", host="releases.herdr.dev"), "deny")
check("ro63/herdr_no_creds",      hdrs("/core/latest.json", "GET", "releases.herdr.dev"), {})
check("ro63/herdr_other_sub",     gh("/", "GET", host="api.herdr.dev"), "deny")

# ---- VotingWorks apt snapshots (NOTES 64): one exact org-owned bucket host, read-only ----
_VXAPT = "votingworks-apt-snapshots.s3.us-west-2.amazonaws.com"
check("ro64/vxapt_deb",          gh("/kiosk-browser/kiosk-browser_1.4.0_amd64.deb", "GET", host=_VXAPT), "allow")
check("ro64/vxapt_head",         gh("/kiosk-browser/kiosk-browser_1.4.0_amd64.deb", "HEAD", host=_VXAPT), "allow")
check("ro64/vxapt_put",          gh("/kiosk-browser/x.deb", "PUT", host=_VXAPT), "deny")
check("ro64/vxapt_post",         gh("/", "POST", host=_VXAPT), "deny")
check("ro64/vxapt_no_creds",     hdrs("/kiosk-browser/x.deb", "GET", _VXAPT), {})
check("ro64/vxapt_plain_s3",     gh("/kiosk-browser/x.deb", "GET", host="votingworks-apt-snapshots.s3.amazonaws.com"), "deny")
check("ro64/vxapt_path_style",   gh("/votingworks-apt-snapshots/kiosk-browser/x.deb", "GET", host="s3.us-west-2.amazonaws.com"), "deny")
check("ro64/vxapt_other_bucket", gh("/x", "GET", host="evil.s3.us-west-2.amazonaws.com"), "deny")

# ---- Copilot (NOTES 65): a separate host-side token, swapped in for the guest's placeholder ----
CP_IND, CP_API = "api.individual.githubcopilot.com", "api.githubcopilot.com"
PH = gf.COPILOT_PLACEHOLDER

def cop(path, method="GET", host=CP_IND, auth=None, token="dummy-copilot-token"):
    """Returns (decision, headers-after) for one request, with COPILOT_TOKEN set to `token`."""
    saved, gf.COPILOT_TOKEN = gf.COPILOT_TOKEN, token
    try:
        headers = {} if auth is None else {"authorization": auth}
        flow = types.SimpleNamespace(request=types.SimpleNamespace(
            pretty_host=host, host=host, method=method, path=path,
            path_components=[c for c in path.split("?")[0].split("/") if c],
            query={}, headers=headers))
        flow.response = None
        gf.EgressFilter().request(flow)
        return ("deny" if flow.response is not None else "allow"), flow.request.headers
    finally:
        gf.COPILOT_TOKEN = saved

check("cp65/ind_models",          cop("/models")[0], "allow")
check("cp65/ind_chat_post",       cop("/chat/completions", "POST")[0], "allow")
check("cp65/api_agents_read",     cop("/agents/sessions?page_size=20", host=CP_API)[0], "allow")
check("cp65/api_swe_models",      cop("/agents/swe/models", host=CP_API)[0], "allow")
check("cp65/api_chat_post",       cop("/chat/completions", "POST", host=CP_API)[0], "allow")
# the coding agent's job API can open PRs, getting round WRITE_ORGS: no writes under /agents
check("cp65/api_agent_job_post",  cop("/agents/swe/v1/jobs/torvalds/linux", "POST", host=CP_API)[0], "deny")
check("cp65/api_agents_root_post", cop("/agents", "POST", host=CP_API)[0], "deny")
check("cp65/api_agents_put",      cop("/agents/sessions/1", "PUT", host=CP_API)[0], "deny")
check("cp65/api_agents_delete",   cop("/agents/sessions/1", "DELETE", host=CP_API)[0], "deny")
check("cp65/api_agentsx_post",    cop("/agentsx", "POST", host=CP_API)[0], "allow")   # prefix is path-segment exact
# placeholder swapped, both bare and with a scheme; anything else left alone
check("cp65/swap_bearer",         cop("/models", auth=f"Bearer {PH}")[1], {"authorization": "Bearer dummy-copilot-token"})
check("cp65/swap_token",          cop("/models", auth=f"token {PH}")[1], {"authorization": "token dummy-copilot-token"})
check("cp65/session_untouched",   cop("/models", auth="Bearer tid=abc;exp=1")[1], {"authorization": "Bearer tid=abc;exp=1"})
check("cp65/no_auth_none_added",  cop("/models")[1], {})
check("cp65/never_main_pat",      cop("/models", auth=f"Bearer {PH}")[1].get("authorization") == f"Bearer {gf.PAT}", False)
# unset token: deny rather than pass the placeholder upstream
check("cp65/ind_no_token",        cop("/models", token=None)[0], "deny")
check("cp65/api_no_token",        cop("/chat/completions", "POST", host=CP_API, token=None)[0], "deny")
# api.github.com /copilot_internal/: Copilot token, not GH_PAT; reads only
check("cp65/internal_token",      cop("/copilot_internal/v2/token", host="api.github.com")[0], "allow")
check("cp65/internal_hdr",        cop("/copilot_internal/v2/token", host="api.github.com")[1], {"authorization": "Bearer dummy-copilot-token"})
check("cp65/internal_post",       cop("/copilot_internal/v2/token", "POST", host="api.github.com")[0], "deny")
check("cp65/internal_no_token",   cop("/copilot_internal/user", host="api.github.com", token=None)[0], "deny")
check("cp65/other_api_main_pat",  cop("/user", host="api.github.com")[1], {"authorization": f"Bearer {gf.PAT}"})
# left denied
check("cp65/telemetry_shut",      cop("/telemetry", "POST", host="copilot-telemetry.githubusercontent.com")[0], "deny")
check("cp65/proxy_shut",          cop("/", host="copilot-proxy.githubusercontent.com")[0], "deny")
check("cp65/device_login_shut",   cop("/login/device/code", "POST", host="github.com")[0], "deny")
# api.business.githubcopilot.com for an org seat (NOTES 78): same as the other inference hosts
CP_BIZ = "api.business.githubcopilot.com"
check("cp78/biz_models",          cop("/models", host=CP_BIZ)[0], "allow")
check("cp78/biz_chat_post",       cop("/chat/completions", "POST", host=CP_BIZ)[0], "allow")
check("cp78/biz_mcp_post",        cop("/mcp/readonly", "POST", host=CP_BIZ)[0], "allow")
check("cp78/biz_swap",            cop("/models", host=CP_BIZ, auth=f"Bearer {PH}")[1], {"authorization": "Bearer dummy-copilot-token"})
check("cp78/biz_agents_read",     cop("/agents/swe/internal/memory/v0/enabled", host=CP_BIZ)[0], "allow")
check("cp78/biz_agent_job_post",  cop("/agents/swe/v1/jobs/torvalds/linux", "POST", host=CP_BIZ)[0], "deny")
check("cp78/ind_agent_job_post",  cop("/agents/swe/v1/jobs/torvalds/linux", "POST")[0], "deny")
check("cp78/biz_no_token",        cop("/models", host=CP_BIZ, token=None)[0], "deny")
check("cp78/biz_telemetry_shut",  cop("/telemetry", "POST", host="telemetry.business.githubcopilot.com")[0], "deny")
check("cp78/biz_exp_shut",        cop("/api/v1/assignments", "POST", host="exp.business.githubcopilot.com")[0], "deny")
# ---- doc.rust-lang.org, www.githubstatus.com, plugins.dprint.dev (NOTES 66): read-only ----
check("ro66/rustdoc_get",         gh("/stable/cargo/reference/resolver.html", "GET", host="doc.rust-lang.org"), "allow")
check("ro66/rustdoc_post",        gh("/", "POST", host="doc.rust-lang.org"), "deny")
check("ro66/rustdoc_no_creds",    hdrs("/stable/", "GET", "doc.rust-lang.org"), {})
check("ro66/rust_docs_alias",     gh("/", "GET", host="docs.rust-lang.org"), "deny")
check("ro66/ghstatus_get",        gh("/api/v2/status.json", "GET", host="www.githubstatus.com"), "allow")
check("ro66/ghstatus_post",       gh("/api/v2/subscribers.json", "POST", host="www.githubstatus.com"), "deny")
check("ro66/ghstatus_no_creds",   hdrs("/api/v2/summary.json", "GET", "www.githubstatus.com"), {})
check("ro66/dprint_wasm",         gh("/typescript-0.96.1.wasm", "GET", host="plugins.dprint.dev"), "allow")
check("ro66/dprint_scoped_wasm",  gh("/g-plane/pretty_yaml-v0.6.0.wasm", "GET", host="plugins.dprint.dev"), "allow")
check("ro66/dprint_exec_json",    gh("/exec-0.5.1.json", "GET", host="plugins.dprint.dev"), "allow")
check("ro66/dprint_exec_target",  gh("/dprint/dprint-plugin-exec/0.5.1/asset/plugin.json", "GET", host="plugins.dprint.dev"), "allow")
check("ro66/dprint_head",         gh("/json-0.25.2.wasm", "HEAD", host="plugins.dprint.dev"), "allow")
check("ro66/dprint_post",         gh("/", "POST", host="plugins.dprint.dev"), "deny")
check("ro66/dprint_no_creds",     hdrs("/json-0.25.2.wasm", "GET", "plugins.dprint.dev"), {})
check("ro66/dprint_other_sub",    gh("/", "GET", host="api.dprint.dev"), "deny")

# ---- PR file "Viewed" toggle, NOTES 67: directives are not fields; mark/unmark org-gated ----
# the exact document T3's SetFileViewed sends (packages/source-control-github, pullRequestMutations)
VIEWED_Q = ("mutation SetFileViewed($pullRequestId:ID!,$path:String!,$viewed:Boolean!){"
            "markFileAsViewed(input:{pullRequestId:$pullRequestId path:$path})@include(if:$viewed){clientMutationId} "
            "unmarkFileAsViewed(input:{pullRequestId:$pullRequestId path:$path})@skip(if:$viewed){clientMutationId}}")
VIEWED_V = {"pullRequestId": "PR_1", "path": "src/a.ts", "viewed": True}
check("viewed/scan_skips_directives", S(VIEWED_Q), (True, ["markFileAsViewed", "unmarkFileAsViewed"]))
check("viewed/scan_directive_spaced", S("mutation{a: createIssue(input:$i) @include(if: $x) {issue{id}}}"), (True, ["createIssue"]))
check("viewed/scan_bare_at",          S("mutation{createIssue(input:$i)@ {issue{id}}}"), (None, None))
check("viewed/allowed",               decide(VIEWED_Q, VIEWED_V, {"votingworks"}), "mutation-ok")
check("viewed/forbidden_org",         decide(VIEWED_Q, VIEWED_V, {"torvalds"}), "deny")
check("viewed/collects_pr_id",        gf._collect_node_ids([{"variables": VIEWED_V}]), {"PR_1"})
# a directive must not hide a disallowed op beside an allowed one
check("viewed/directive_no_cover",
      why("mutation{markFileAsViewed(input:$i)@include(if:true){clientMutationId} "
          "deleteRepository(input:$j)@skip(if:false){clientMutationId}}", VIEWED_V, {"votingworks"}),
      "op not in allowlist")

try:
    os.remove(os.environ["VMGUARD_DENYLOG"])
except OSError:
    pass

# ---- protected repos (NOTES 71): the guest never moves `main` of nixos or its eventualbuddha inputs ----
def pkt(line):
    return b"%04x" % (len(line) + 4) + line
Z, A = "0" * 40, "a" * 40
def push(repo, refs, raw=None):
    body = raw if raw is not None else b"".join(
        pkt(f"{Z} {A} {r}".encode() + (b"\0report-status side-band-64k\n" if i == 0 else b"\n"))
        for i, r in enumerate(refs)) + b"0000PACK..."
    flow = types.SimpleNamespace(request=types.SimpleNamespace(
        pretty_host="github.com", host="github.com", method="POST", path=f"/{repo}/git-receive-pack",
        path_components=repo.split("/") + ["git-receive-pack"], query={}, headers={},
        get_content=lambda: body))
    flow.response = None
    gf.EgressFilter().request(flow)
    return "deny" if flow.response is not None else "allow"
check("prot/push_branch",        push("eventualbuddha/nixos", ["refs/heads/agent/fix"]), "allow")
check("prot/push_main",          push("eventualbuddha/nixos", ["refs/heads/main"]), "deny")
check("prot/push_main_dotgit",   push("eventualbuddha/nixos.git", ["refs/heads/main"]), "deny")
check("prot/push_main_case",     push("EventualBuddha/NixOS", ["refs/heads/main"]), "deny")
check("prot/push_main_second",   push("eventualbuddha/nixos", ["refs/heads/x", "refs/heads/main"]), "deny")
check("prot/push_input_main",    push("eventualbuddha/proj", ["refs/heads/main"]), "deny")
check("prot/push_other_repo",    push("eventualbuddha/scratch", ["refs/heads/main"]), "allow")
check("prot/push_vxsuite_main",  push("votingworks/vxsuite", ["refs/heads/main"]), "allow")
check("prot/push_shallow",       push("eventualbuddha/nixos", None, pkt(b"shallow " + A.encode() + b"\n") + pkt(f"{Z} {A} refs/heads/main\0caps\n".encode()) + b"0000"), "deny")
check("prot/push_cert",          push("eventualbuddha/nixos", None, pkt(b"push-cert\0caps\n") + b"0000"), "deny")
check("prot/push_garbage",       push("eventualbuddha/nixos", None, b"zzzz"), "deny")
check("prot/push_truncated",     push("eventualbuddha/nixos", None, pkt(f"{Z} {A} refs/heads/x\n".encode())), "deny")
check("prot/parse",              gf._push_ref_updates(pkt(f"{Z} {A} refs/heads/a\0c\n".encode()) + pkt(f"{Z} {A} refs/tags/v1\n".encode()) + b"0000"), ["refs/heads/a", "refs/tags/v1"])
check("prot/advert_ok",          gh("/eventualbuddha/nixos/info/refs?service=git-receive-pack"), "allow")
check("prot/rest_merge",         gh("/repos/eventualbuddha/nixos/pulls/3/merge", "PUT", host=API), "deny")
check("prot/rest_merge_async",   gh("/repos/eventualbuddha/virsh-usb/pulls/3/merge-async", "PUT", host=API), "deny")
check("prot/rest_merge_other",   gh("/repos/eventualbuddha/scratch/pulls/3/merge", "PUT", host=API), "allow")
check("prot/delete_main",        gh("/repos/eventualbuddha/nixos/git/refs/heads/main", "DELETE", host=API), "deny")
check("prot/delete_branch",      gh("/repos/eventualbuddha/nixos/git/refs/heads/agent%2Ffix", "DELETE", host=API), "allow")
check("prot/rename_main",        gh("/repos/eventualbuddha/nixos/branches/main/rename", "POST", host=API), "deny")
check("prot/rename_branch",      gh("/repos/eventualbuddha/nixos/branches/agent/rename", "POST", host=API), "allow")
MERGE_Q = "mutation{mergePullRequest(input:$i){pullRequest{merged}}}"
gf._resolve_repos = lambda ids: {"eventualbuddha/nixos"}
check("prot/gql_merge",          decide(MERGE_Q, {"i": {"pullRequestId": "PR_n"}}, {"eventualbuddha"}), "deny")
check("prot/gql_automerge",      decide("mutation{enablePullRequestAutoMerge(input:$i){clientMutationId}}", {"i": {"pullRequestId": "PR_n"}}, {"eventualbuddha"}), "deny")
check("prot/gql_comment_ok",     decide("mutation{addComment(input:$i){clientMutationId}}", {"i": {"subjectId": "PR_n"}}, {"eventualbuddha"}), "mutation-ok")
gf._resolve_repos = lambda ids: None
check("prot/gql_lookup_fails",   decide(MERGE_Q, {"i": {"pullRequestId": "PR_n"}}, {"eventualbuddha"}), "deny")
check("prot/gql_vw_no_lookup",   decide(MERGE_Q, {"i": {"pullRequestId": "PR_1"}}, {"votingworks"}), "mutation-ok")
gf._resolve_repos = lambda ids: {"eventualbuddha/scratch"}
check("prot/gql_merge_other",    decide(MERGE_Q, {"i": {"pullRequestId": "PR_s"}}, {"eventualbuddha"}), "mutation-ok")

# ---- Host header must name the real destination (NOTES 77) ----
def spoof(dest, host_header, path="/user", method="GET"):
    flow = types.SimpleNamespace(request=types.SimpleNamespace(
        pretty_host=host_header, host=dest, method=method, path=path,
        path_components=[c for c in path.split("?")[0].split("/") if c], query={}, headers={}))
    flow.response = None
    gf.EgressFilter().request(flow)
    return ("deny" if flow.response is not None else "allow"), "authorization" in flow.request.headers
check("spoof/pat_to_evil",       spoof("evil.example", "api.github.com"), ("deny", False))
check("spoof/git_to_evil",       spoof("evil.example", "github.com", "/votingworks/vxsuite/info/refs?service=git-upload-pack"), ("deny", False))
check("spoof/readonly_to_evil",  spoof("evil.example", "registry.npmjs.org", "/react"), ("deny", False))
check("spoof/open_to_evil",      spoof("evil.example", next(iter(gf.OPEN_HOSTS)), "/x", "POST") if gf.OPEN_HOSTS else ("deny", False), ("deny", False))
check("spoof/case_only",         spoof("API.GitHub.com", "api.github.com"), ("allow", True))

# a hook that raises denies the flow instead of letting mitmproxy forward it (NOTES 80)
def _boom(flow):
    flow.request.headers["authorization"] = "Bearer injected-before-the-error"
    raise ValueError("boom")
_saved_handler = gf.HOST_HANDLERS["api.github.com"]
gf.HOST_HANDLERS["api.github.com"] = _boom
check("fc80/handler_raises",        gh("/user", host="api.github.com"), "deny")
gf.HOST_HANDLERS["api.github.com"] = _saved_handler
_saved_log = gf._log
def _log_fails(*a, **k):
    raise OSError("disk full")
gf._log = _log_fails
check("fc80/deny_log_fails",        gh("/x", host="evil.example"), "deny")
check("fc80/allow_log_fails",       gh("/votingworks/vxsuite"), "deny")
gf._log = _saved_log
check("fc80/after_restore",         gh("/votingworks/vxsuite"), "allow")


print(f"\n{'ALL PASS' if _fails == 0 else str(_fails) + ' FAILED'}")
sys.exit(1 if _fails else 0)
