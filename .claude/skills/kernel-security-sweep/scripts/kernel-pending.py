"""List mainline fixes that look like security bugs and a stable release lacks.

Works in the checkout of the ludios/linux fork that holds this script: a full
clone with the remote `linus`, where REV (default: prime-7.3) is a stable release
plus the fixes that the fork carries.  Fetches Linus's master, takes its
commits since BASE (default: the second-newest vX.Y tag, so a release doesn't
hide the previous cycle's fixes) that are Cc stable or carry a Fixes: tag,
drops those whose change the stable release holds (a backport names them, and
no later stable commit reverts it), and keeps the ones whose message says who
can reach the bug (REACH) or that describe memory corruption in code an
unprivileged user can get at (MEMORY in a CORE path: netdev maintainers rarely
say "via a user namespace"), and, with --all-in, every one that touches a
given path, whatever else its message says.
Each is checked against REV's tree:
  ALREADY  reverse-applies (the fix is in the tree)
  CLEAN    applies as is
  FAIL     doesn't apply (missing code, other context, or a partial backport)
After the subject come the later commits in the range that name a fix in
Fixes: or revert it, and the commits its own Fixes: tags name that the stable
release lacks and REV doesn't carry: then the bug may not exist there (86b6471e690c applied
cleanly to 6.18.60 but fixes a reordering 6.18 never got).  The fixes that
REV carries come first, with the same notes: those that the fork's commits
name as stable commits do (`commit <sha> upstream.`, `[ Upstream commit <sha>
]`), from the release tag that REV's Makefile names to REV, unless a later
commit reverts them.

With --release, the stable release is the one that the fork is about to move
to, not the one that REV is based on: each carried fix says whether that
release has it (if so, it names the fork's commits to drop in the
rebase), and the other fixes are checked against the release's tree, not
REV's.  A carried fix whose stable commit (or, in the release's series tag,
mainline commit) changes other lines than the fork's says so instead: the
fork's may hold more than the release's (prime's backport of a1a0ef3ba8e8
also took a part of 83bfbd0bb902, which v6.18.68's version lacks), or
differ only where another of the fork's commits changed the same lines.

With a clone of stable-queue.git (QUEUE, fetched first), a listed fix also
gets what stable-queue.git last did with it after the stable release:
"[released in X.Y.N]" or "[reverted in X.Y.N]" for a newer release, "[queued]"
or "[revert queued]" for queue-X.Y/.  A fix stays missing either way: the
queue can still drop a patch, and a newer release counts once the fork is on
it.  A revert that names only its stable commit can't be matched.  Fixes that
the script doesn't list get no mark, so skim queue-X.Y/series too.  If the
queue can't be read, the script warns on stderr and goes on without the marks.

Usage: python3 -I kernel-pending.py [--rev REV] [--release vX.Y.N] [--base vX.Y] [--queue QUEUE]
                                    [--no-fetch] [--all-in PATH]...
  --no-fetch  read Linus's master and QUEUE as last fetched (two runs then read the same history)
  REV       commit of the fork whose carried fixes to read (default prime-7.3)
  vX.Y.N    release tag that the fork is about to move to; fetch it first:
            git fetch stable tag vX.Y.N
  QUEUE     clone of https://git.kernel.org/pub/scm/linux/kernel/git/stable/stable-queue.git
            (default ~/cloned/stable-queue)
  PATH      path prefix, relative to the top of the tree (such as fs/smb/client/), of a
            subsystem in use whose fixes the regexes mostly miss: list every fix (Cc stable
            or Fixes:) that touches it, whatever else its message says
"""


import argparse
import collections
import functools
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = str(Path(__file__).resolve().parents[4])  # the checkout whose .claude/skills/ holds this script
MAINLINE = "refs/remotes/linus/master"  # where fetch() puts Linus's master

REACH = re.compile(
    r"privilege escalation|local root|root shell|\bZDI\b|exploit|unprivileged|user namespace|userns"
    r"|container escape|guest-to-host|vm escape|arbitrary (kernel )?(read|write|code)"
    r"|remote(ly)? (trigger|attack|reach|exploit|crash|code|peer|attacker|client|host)"
    r"|pre-auth|unauthenticated|CVE-20|\bany (local )?(user|process)\b|local (user|attacker)\b"
    r"|\b(an|the) attacker|non-root|without (any )?(privilege|capabilit)|needs no capabilit"
    r"|world-(readable|writable)|0666|from a guest|crafted (packet|image|filesystem)"
    r"|malicious (peer|server|client|guest|host|device|usb|image|user|userspace|process|application)",
    re.IGNORECASE,
)
# A form of the verb "write", for MEMORY's wordings about writes
WRITE = r"\b(?:writ(?:e|es|ing|ten)|wrote)\b"
# What follows "past" or "beyond" in fs/'s wording for ordinary file I/O, not a memory write
FILE_OFFSET = r"(?:EOF|end\s+of\s+(?:the\s+)?file|i_(?:disk)?size|isize)\b"
MEMORY = re.compile(
    r"use[- ]after[- ]free|\buaf\b|out[- ]of[- ]bounds|\boob\b|slab-out|double[- ]free|overflow|overwrit"
    r"|underflow|overrun|memory corruption|type confusion"
    # Wordings that fixes use instead; MEMORY_EXAMPLES has one of each
    rf"|{WRITE}[^.]{{0,60}}?\b(?:past|beyond)\b(?!\s+(?:the\s+)?{FILE_OFFSET})"
    rf"|{WRITE}[^.]{{0,60}}?\boutside\b(?!\s+(?:of\s+)?(?:the\s+)?\w*lock\b)"
    rf"|{WRITE}[^.]{{0,60}}?\bafter\s+the\s+(?:end|data)\b(?!\s+of\s+(?:the\s+)?file\b)"
    rf"|{WRITE}\s+(?:in)?to\s+(?:the\s+)?skb_shared_info|\bcorrupt(?:s|ed|ing)?\s+(?:the\s+)?skb_shared_info"
    r"|\bno\s+longer\s+(?:holds?|holding|has)\s+a\s+reference|\bno\s+longer\s+owns?\b"
    r"|\b(?:can|could|may|might|would|will)\s+(?:then\s+|still\s+)?outlive\b"
    r"|\boutliv(?:e|es|ed|ing)\b[^.]{0,40}?\b(?:grace\s+period|lifetime|reference)"
    r"|\b(?:already|has\s+been|had\s+been|have\s+been)\s+freed\b|\bafter\s+(?:it|they)\s+(?:is|are|was|were)\s+freed\b"
    r"|\b(?:dangling|stale)\s+pointer"
    r"|\bstale\s+(?:[\w-]+\s+){0,2}[di]?TLBs?\b|\bstale\s+(?:entr(?:y|ies)|translations?)\s+in\s+the\s+TLB\b"
    r"|\bmiss(?:ing|ed)\s+(?:a\s+)?TLB\s+(?:flush|invalidation|shootdown)|\bTLB\s+flush\s+is\s+missing\b"
    r"|(?<![\w-])(?:unlink(?:s|ed|ing)?|free(?:s|d|ing)?|delet(?:e|es|ed|ing)|remov(?:e|es|ed|ing))\b[^.]{0,80}?"
    r"\bwithout\s+(?:(?:holding|taking|acquiring|grabbing)\s+)?(?:its|the|their)\s+(?:\w+\s+)?(?:spin)?lock\b",
    re.IGNORECASE,
)
# Wordings that MEMORY must match; the commented ones come from fixes it once missed
MEMORY_EXAMPLES = (
    "access memory the skb no longer holds a reference on",  # 98d949a15ff9
    "the loop then uses segments it no longer owns",  # a5b9826329a6
    "can then write into skb_shared_info",  # 511582022bfd
    "which can then outlive its RCU grace period",  # 5636e6732056
    "can write IPv6 addresses beyond its linear part",  # 22b7cb932c6a
    "write past the linear data, and corrupt",  # a45dbf182137
    "mip6_addr_swap() can write after the data",  # 30c71476d842
    "and writes far outside the skb",  # ee36c9aa44ef
    "A reconfigure request can outlive close().",  # f50b32aa233d
    "unlinking and freeing tb2 from the original bhash2 bucket without holding its spinlock",  # 7c13d5d5afb4
    "rfcomm_session_del() frees the session under rfcomm_mutex without taking the socket lock",  # 77bc0f253ff9
    "which corrupts skb_shared_info",
    "writes past the end of the filesystem's buffer",
    "the socket is used after it was freed",
    "leaving a dangling pointer",
    "skip the flush and leave stale writable TLB entries behind",  # 40e0fcedf9c3
    "leaving stale read-only TLB entries on other CPUs",
    "can see stale TLBs",
    "stale entries in the TLB",
    "a TLB flush is missing",
    "because of a missing TLB flush",
)
# Wordings that MEMORY must not match: file I/O, lock scope, and words that only look like frees
NOT_MEMORY_EXAMPLES = (
    "so the write past EOF extends the file",
    "written extents beyond i_disksize",
    "writes after the end of the file",
    "mmap_lock is held for write outside of mmu_lock",
    "fair-specific state must not outlive fair-class membership",
    "freezes the queue without holding the lock",
    "a lock-free list can be walked without holding the lock",
)
assert all(MEMORY.search(example) for example in MEMORY_EXAMPLES), "MEMORY misses an example"
assert not any(MEMORY.search(example) for example in NOT_MEMORY_EXAMPLES), "MEMORY matches a non-example"
CORE = re.compile(
    r"^(net/[^/]+\.c$|net/(core|ipv4|ipv6|netfilter|sched|unix|packet|netlink|xfrm|bridge|8021q|tls|sctp"
    r"|mptcp|vmw_vsock|openvswitch|ethtool|key|can|l2tp|tipc|rxrpc|smc|bluetooth)/|include/(net|linux)/"
    r"|fs/[^/]+\.c$|fs/(btrfs|overlayfs|fuse|proc|notify|kernfs|ext4|xfs|nfs|smb/client|ntfs3)/"
    r"|mm/|kernel/|io_uring/|ipc/|security/|lib/|block/|crypto/|virt/kvm/|arch/x86/kvm/"
    r"|arch/x86/mm/|arch/x86/include/asm/tlb|include/asm-generic/tlb\.h$"
    r"|drivers/net/(tun|veth|macvlan|ipvlan|macsec|vxlan|geneve|wireguard|bonding|team|vrf|netkit)"
    r"|drivers/(vhost|block/loop)|drivers/gpu/drm/(amd/amdgpu|ttm|scheduler)/|drivers/dma-buf/)"
)
# A stable commit names the upstream commit it backports ("commit <sha> upstream", "[ Upstream
# commit <sha> ]"); a fix that reached Linus's tree twice (through drm-fixes and drm-next) can name
# one copy there and the other in a "(cherry picked from commit <sha>)" line of its own (one quoted
# inside prose doesn't count)
UPSTREAM_REF = re.compile(
    r"(?:commit ([0-9a-f]{40}) upstream|upstream commit ([0-9a-f]{40})|^\(cherry picked from commit ([0-9a-f]{40})\))",
    re.IGNORECASE | re.MULTILINE)
# ...and a stable revert says "This reverts commit <stable sha> which is commit <upstream sha>
# upstream" (often wrapped), a backported mainline revert "This reverts commit <upstream sha>"
# (sometimes abbreviated) next to its own "commit <sha> upstream" line; both also come as
# "Revert commit <sha>" (9d275d40b6ec and 5c4b190040bd in 6.18.y) or "Effectively revert commit
# <sha>" (5dac2bb6b171 in 7.3.y) at the start of a line, unlike "we can't simply revert commit <sha>"
STABLE_REVERT = re.compile(
    r"(?:\bThis\s+reverts|^Revert|^Effectively\s+revert)\s+commit\s+([0-9a-f]{12,40})"
    r"(?:\s*,?\s*which\s+is\s+commit\s+([0-9a-f]{40})\s+upstream)?",
    re.MULTILINE)
# A stable-queue patch header names the upstream commits it backports on lines of their own
QUEUE_BACKPORT = re.compile(
    r"^(?:commit ([0-9a-f]{40}) upstream\.?|\[ *Upstream commit ([0-9a-f]{40}) *\]"
    r"|\(cherry picked from commit ([0-9a-f]{40})\))[ \t]*$", re.MULTILINE | re.IGNORECASE)
# ...and the commit a revert undoes: "which is commit <sha> upstream" (often wrapped) in a stable
# revert, "This reverts commit <sha>" or "Revert commit <sha>" (sometimes abbreviated) in a
# backported mainline revert
QUEUE_REVERT = re.compile(
    r"which\s+is\s+commit\s+([0-9a-f]{40})\s+upstream|(?:This\s+reverts|Revert)\s+commit\s+([0-9a-f]{12,40})",
    re.IGNORECASE)
FOLLOWS = re.compile(r"^(?:Fixes: *|This reverts commit |Revert commit )([0-9a-f]{12,40})", re.MULTILINE)


def git(repo, *args, text=True, input=None, env=None):
    """Run git in REPO, with INPUT (bytes) on its stdin, and return its stdout (str, or bytes when TEXT is false)."""
    out = subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True, input=input, env=env).stdout
    return out.decode("utf-8", errors="replace") if text else out


def git_ok(repo, *args, input=None, env=None):
    """Return whether git, run in REPO with INPUT (bytes) on its stdin, exits with status 0."""
    return subprocess.run(["git", "-C", repo, *args], capture_output=True, input=input, env=env).returncode == 0


def makefile_version(makefile, where):
    """Return the "X.Y.Z" version that the text MAKEFILE of a kernel's top Makefile names.

    where: what to name in the error when MAKEFILE isn't a kernel's.
    """
    fields = {k: re.search(rf"^{k} = (\d+)$", makefile, re.M) for k in ("VERSION", "PATCHLEVEL", "SUBLEVEL")}
    assert all(fields.values()), f"{where} doesn't look like a kernel source tree"
    return ".".join(m.group(1) for m in fields.values())


def fetch(repo):
    """Fetch Linus's master from REPO's remote `linus` into MAINLINE, with the tags on it."""
    # git follows tags only for a refspec with a destination: `git fetch linus master` brings none
    if subprocess.run(["git", "-C", repo, "fetch", "-q", "linus", f"+refs/heads/master:{MAINLINE}"]).returncode:
        sys.exit(f"could not fetch Linus's master through the remote `linus` of {repo} (a `git clone --shared` copy "
                 "lacks the remote: run the main checkout's script); --no-fetch reads it as last fetched")


def second_newest_release_tag(repo):
    """Return the second-newest vX.Y tag (no -rc) on Linus's master, e.g. "v7.2" when v7.3 is out."""
    tags = git(repo, "tag", "--list", "v[0-9]*", "--merged", MAINLINE).split()
    versions = sorted(tuple(map(int, m.groups())) for tag in tags if (m := re.fullmatch(r"v(\d+)\.(\d+)", tag)))
    assert len(versions) >= 2, f"no release tags on {MAINLINE}"
    return "v%d.%d" % versions[-2]


@functools.cache
def is_ancestor(repo, commit, of):
    """Return whether COMMIT is OF or an ancestor of it."""
    return git_ok(repo, "merge-base", "--is-ancestor", commit, of)


@functools.cache
def mainline_commit(repo, abbrev):
    """Return the full sha of the commit on Linus's master that ABBREV names, or None if it names none."""
    found = subprocess.run(["git", "-C", repo, "rev-parse", "-q", "--verify", f"{abbrev}^{{commit}}"],
                           capture_output=True, text=True)
    sha = found.stdout.strip()
    return sha if found.returncode == 0 and is_ancestor(repo, sha, MAINLINE) else None


def backported_upstream(repo, revs):
    """Return {full sha of an upstream commit whose change the history REVS holds: the commits that hold it}.

    revs: what `git log` reads in REPO: vX.Y..vX.Y.N for a stable release, or vX.Y.N..REV for the
    fork's own commits.
    A commit counts with every upstream sha that UPSTREAM_REF finds in its message, unless a
    later commit reverts it (STABLE_REVERT, by its own sha or by an upstream sha).  The
    commits are full shas, oldest first.
    """
    backports = {}  # sha -> the upstream shas it names; filled oldest commit first
    log = git(repo, "log", "--reverse", "--format=%H%x00%B%x1e", revs)
    for record in log.split("\x1e"):
        sha, _, body = record.strip("\n").partition("\x00")
        if not sha:
            continue
        for target, upstream in STABLE_REVERT.findall(body):
            for stable in [s for s in backports if s.startswith(target)]:
                del backports[stable]
            for stable, shas in backports.items():
                backports[stable] = {s for s in shas if not s.startswith(target) and s != upstream}
        # the revert's "which is commit <sha> upstream" names what it undoes, not a backport
        backports[sha] = {s for refs in UPSTREAM_REF.findall(STABLE_REVERT.sub("", body)) for s in refs if s}
    holders = {}
    for stable, shas in backports.items():
        for upstream in shas:
            holders.setdefault(upstream, []).append(stable)
    return holders


def reverted_mainline(repo, revs):
    """Return the full shas of the commits on Linus's master that the history REVS of REPO reverts.

    A commit doesn't count if a later commit in REVS reverts the revert.
    """
    reverted = {}  # full sha -> the commit that reverts it
    log = git(repo, "log", "--reverse", "--format=%H%x00%B%x1e", revs)
    for record in log.split("\x1e"):
        sha, _, body = record.strip("\n").partition("\x00")
        for target, upstream in STABLE_REVERT.findall(body):
            reverted = {commit: by for commit, by in reverted.items() if not by.startswith(target)}
            if commit := mainline_commit(repo, upstream or target):
                reverted[commit] = sha
    return set(reverted)


def changed_lines(repo, commits):
    """Return what COMMITS change, without context or line numbers.

    That is the set of each file's diff header lines but its `index` line (whose blob ids
    depend on the context), and a count of each line that the hunks add and remove, keyed by
    its file and by the function heading of its hunk in a diff without context.  So two
    versions of a fix that differ only in context or line numbers give the same, and so do a
    fix in one commit and the same fix split across two (unless the second changes what the
    first added).  A line changed once more, or in another file or function, makes a
    difference, and so does the same fix taken twice.  Two different changes to one binary
    file give the same.
    """
    headers = set()
    changes = collections.Counter()
    for commit in commits:
        diff = heading = None
        show = git(repo, "show", "--format=", "-U0", "--no-color", "--no-ext-diff", "--no-textconv", commit, text=False)
        for line in show.split(b"\n"):  # bytes: line endings and undecodable bytes count too
            if line.startswith(b"diff "):
                diff, heading = line, None
            elif line.startswith(b"@@"):
                heading = line.split(b"@@", 2)[-1]
            elif heading is None:
                if not line.startswith(b"index "):
                    headers.add(line)
            elif line.startswith((b"+", b"-", b"\\")):
                changes[diff, heading, line] += 1
    return headers, changes


def fetch_queue(queue, ref):
    """Fetch the master branch of the stable-queue.git clone QUEUE into REF; warn if that fails or takes too long."""
    proc = subprocess.Popen(["git", "-C", queue, "fetch", "-q", "origin", f"+refs/heads/master:{ref}"])
    try:
        failed = proc.wait(timeout=300) != 0
    except subprocess.TimeoutExpired:
        proc.terminate()  # SIGTERM lets git remove its lock files
        proc.wait()
        failed = True
    if failed:
        print(f"warning: could not fetch {queue}; reading what it has", file=sys.stderr)


def queue_patch_headers(queue, commit, directory):
    """Return the headers (the text before the diff) of the patches DIRECTORY/series lists at COMMIT, in order.

    queue: a stable-queue.git clone.  None if DIRECTORY has no series file.  A series line
    is a patch name and options; "#" starts a comment (quilt's syntax).
    """
    if not git(queue, "ls-tree", "--name-only", commit, f"{directory}/series").strip():
        return None
    lines = (line.split("#", 1)[0].split() for line in git(queue, "show", f"{commit}:{directory}/series").splitlines())
    paths = [f"{directory}/{fields[0]}" for fields in lines if fields]
    assert all("\n" not in path for path in paths)
    out = git(queue, "cat-file", "--batch", text=False, input="".join(f"{commit}:{p}\n" for p in paths).encode())
    headers, pos = [], 0
    for path in paths:
        end = out.index(b"\n", pos)
        fields = out[pos:end].split()
        pos = end + 1
        if fields[-1] == b"missing":
            print(f"warning: {directory}/series names {path}, which {queue} lacks", file=sys.stderr)
            continue
        assert len(fields) == 3 and fields[1] == b"blob", f"cat-file said {fields} for {path}"
        size = int(fields[2])
        assert out[pos + size : pos + size + 1] == b"\n", f"cat-file framing after {path}"
        text = out[pos : pos + size].decode("utf-8", errors="replace")
        pos += size + 1
        headers.append(re.split(r"^(?:---$|diff --git )", text, maxsplit=1, flags=re.M)[0])
    assert pos == len(out), "cat-file printed more than it was asked for"
    return headers


def stable_queue_states(queue, version, fetch):
    """Return what stable-queue.git did last, after VERSION, with each upstream commit it names.

    queue: a clone of stable-queue.git; its master is fetched (if FETCH) into
    refs/remotes/origin/master and read from there, not from the work tree.  version: the stable release's "X.Y.Z".  Walks every
    releases/X.Y.N/ with N > Z, oldest first, then queue-X.Y/, each in its series order.
    Returns {sha: (event number, state)}, where sha is a full upstream sha, or an abbreviated
    one that a revert names, and state is "released in X.Y.N", "reverted in X.Y.N",
    "queued" or "revert queued".
    """
    git_dir = os.path.realpath(git(queue, "rev-parse", "--absolute-git-dir").strip())
    top = os.path.realpath(queue)
    assert git_dir in (top, os.path.join(top, ".git")), f"{queue} is not the top of a git repository"
    ref = "refs/remotes/origin/master"
    if fetch:
        fetch_queue(queue, ref)
    commit = git(queue, "rev-parse", "--verify", f"{ref}^{{commit}}").strip()
    if not git(queue, "ls-tree", "-d", "--name-only", commit, f"releases/{version}").strip():
        print(f"warning: {queue} has no releases/{version}, so it predates the release; not checking the queue", file=sys.stderr)
        return {}
    series, sublevel = version.rsplit(".", 1)
    newer = sorted(int(m.group(1)) for d in git(queue, "ls-tree", "-d", "--name-only", commit, "releases/").split()
                   if (m := re.fullmatch(rf"releases/{re.escape(series)}\.(\d+)", d)) and int(m.group(1)) > int(sublevel))
    dirs = [(f"releases/{series}.{n}", f"released in {series}.{n}", f"reverted in {series}.{n}") for n in newer]
    dirs.append((f"queue-{series}", "queued", "revert queued"))
    states, event = {}, 0
    for directory, added_state, reverted_state in dirs:
        headers = queue_patch_headers(queue, commit, directory)
        if headers is None:
            print(f"warning: {queue} has no {directory}/series", file=sys.stderr)
            continue
        for header in headers:
            reverted = {a or b for a, b in QUEUE_REVERT.findall(header)}
            # A stable revert's "which is commit <sha> upstream." can sit on a line of its own
            added = {s for refs in QUEUE_BACKPORT.findall(header) for s in refs if s} - reverted
            for sha, state in [(s, reverted_state) for s in reverted] + [(s, added_state) for s in added]:
                event += 1
                states[sha] = (event, state)
    return states


def queue_state(states, sha):
    """Return the last state that STATES (from stable_queue_states) records for the full SHA, or None."""
    hits = [value for key, value in states.items() if sha.startswith(key)]
    return max(hits)[1] if hits else None


def absent_fixes(repo, body, present):
    """Return the short shas that BODY's Fixes: tags name and neither the stable release nor the fork has.

    present(sha): whether the release, or the fork on top of it, holds the mainline commit
    with that full sha.  A target that names no commit on Linus's master (a typo, another
    tree's sha) is left out.
    """
    targets = re.findall(r"^Fixes: *([0-9a-f]{12,40})", body, re.MULTILINE)
    return [t[:12] for t in targets if (sha := mainline_commit(repo, t)) and not present(sha)]


def notes(follow_ups, absent, stable_queue_state):
    """Return the text shown after a commit's subject for its FOLLOW_UPS and ABSENT fixes.

    stable_queue_state: what stable-queue.git last did with the commit after the release (see
    stable_queue_states), or None.
    """
    text = f"  [followed by {', '.join(follow_ups)}]" if follow_ups else ""
    text += f"  [fixes {', '.join(absent)}, not in the release]" if absent else ""
    return text + (f"  [{stable_queue_state}]" if stable_queue_state else "")


def history(repo, base, series_tag):
    """Return the mainline commits since BASE as [sha, subject, body, changed file names] records.

    series_tag: the stable release's vX.Y, whose commits the release has (they count only when
    the fork moves to a series newer than BASE).
    """
    log = git(repo, "log", "--no-merges", "--name-only", "--format=%x1e%H%x00%s%x00%b%x00",
              MAINLINE, f"^{base}", f"^{series_tag}")
    return [r.split("\x00", 3) for r in log.split("\x1e")[1:]]


def follow_ups(records):
    """Return {short sha: short shas of the RECORDS that name it in Fixes: or revert it}."""
    followed_by = {}
    for sha, _, body, _ in records:
        for target in FOLLOWS.findall(body):
            followed_by.setdefault(target[:12], []).append(sha[:12])
    return followed_by


def candidates(records, skip, all_in):
    """Yield (sha, subject, body) for the RECORDS that look like security fixes, or touch ALL_IN.

    skip: full shas to leave out (in the stable release, or carried by REV).
    all_in: tuple of path prefixes whose fixes count whatever else their message says.
    """
    for sha, subject, body, names in records:
        if sha in skip or not re.search(r"^(Cc:.*stable@(vger\.)?kernel\.org|Fixes:)", body, re.M | re.I):
            continue
        message = subject + "\n" + body
        files = names.split()
        if (any(f.startswith(all_in) for f in files) or REACH.search(message)
                or (MEMORY.search(message) and any(CORE.match(f) for f in files))):
            yield sha, subject, body


def need(repo, ref, hint):
    """Exit with HINT unless REPO has the commit that REF names."""
    if not git_ok(repo, "rev-parse", "-q", "--verify", f"{ref}^{{commit}}"):
        sys.exit(f"{repo} lacks {ref}: {hint}")


def apply_status(repo, index, sha):
    """Return ALREADY, CLEAN or FAIL for the mainline commit SHA against the tree that the index file INDEX holds."""
    patch = git(repo, "format-patch", "-1", "--stdout", sha, text=False)
    env = dict(os.environ, GIT_INDEX_FILE=index)

    def check(*flags):
        # --cached: against INDEX alone, whatever the work tree holds
        return git_ok(repo, "apply", "--cached", "--check", *flags, input=patch, env=env)

    if check("-R"):
        return "ALREADY"
    return "CLEAN" if check() else "FAIL"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--rev", default="prime-7.3", help="commit of the fork whose carried fixes to read (default prime-7.3)")
    ap.add_argument("--release", metavar="vX.Y.N", help="release that the fork is about to move to")
    ap.add_argument("--base", help="mainline tag to start from (default: the second-newest release)")
    ap.add_argument("--queue", default="~/cloned/stable-queue", help="clone of stable-queue.git")
    ap.add_argument("--no-fetch", action="store_true", help="read Linus's master and QUEUE as last fetched")
    ap.add_argument("--all-in", action="append", default=[], metavar="PATH",
                    help="also list every fix that touches PATH (a prefix such as fs/smb/client/)")
    args = ap.parse_args()
    for prefix in args.all_in:
        if not prefix or prefix.startswith(("/", "./")):
            ap.error(f"--all-in {prefix!r}: give a non-empty path relative to the top of the tree")
    if args.release and not re.fullmatch(r"v\d+\.\d+\.\d+", args.release):
        ap.error(f"--release {args.release!r}: give a release tag such as v6.18.1")

    repo = REPO
    if not args.no_fetch:
        fetch(repo)
    need(repo, MAINLINE, "git fetch linus +master:refs/remotes/linus/master")
    need(repo, args.rev, "pass --rev")
    rev = git(repo, "rev-parse", "--verify", f"{args.rev}^{{commit}}").strip()
    fork_base = "v" + makefile_version(git(repo, "show", f"{rev}:Makefile"), f"{repo} at {args.rev}")
    stable_tag = args.release or fork_base
    series_tag = stable_tag.rsplit(".", 1)[0]
    if series_tag == fork_base.rsplit(".", 1)[0] and int(stable_tag.rsplit(".", 1)[1]) < int(fork_base.rsplit(".", 1)[1]):
        ap.error(f"--release {stable_tag} is older than {fork_base}, which {args.rev} is based on")
    for tag in dict.fromkeys((fork_base, stable_tag, series_tag)):
        need(repo, f"refs/tags/{tag}", f"git fetch stable tag {tag}")
    base = args.base or second_newest_release_tag(repo)
    need(repo, f"refs/tags/{base}", "pass --base with a release tag of Linus's tree")

    carried = backported_upstream(repo, f"{fork_base}..{rev}")
    if not carried:
        print(f"warning: {fork_base}..{args.rev} doesn't name any upstream commit", file=sys.stderr)
    in_stable = backported_upstream(repo, f"{series_tag}..{stable_tag}")
    assert in_stable, f"no upstream references in {series_tag}..{stable_tag}"

    reverted = reverted_mainline(repo, f"{series_tag}..{stable_tag}")

    def in_release(sha):
        return sha in in_stable or (is_ancestor(repo, sha, series_tag) and sha not in reverted)

    def present(sha):  # in the release, or in the fork on top of it (a carried fix stays through a move)
        return in_release(sha) or sha in carried

    try:
        states = stable_queue_states(os.path.expanduser(args.queue), stable_tag[1:], not args.no_fetch)
    except Exception as e:  # the queue only adds marks: never lose the scan over it
        print(f"warning: not checking the stable queue: {e!r}", file=sys.stderr)
        states = {}

    records = history(repo, base, series_tag)
    followed_by = follow_ups(records)
    for sha in sorted(carried):
        try:
            subject, body = git(repo, "log", "-1", "--format=%s%x00%b", sha).split("\x00", 1)
        except subprocess.CalledProcessError:
            subject, body = "(not in this repository)", ""
        forks = ", ".join(c[:12] for c in carried[sha])
        verdict = f"not in {stable_tag}"
        if in_release(sha):
            # a backport in the stable release, or else the mainline commit, in its series tag
            holders = in_stable.get(sha, [sha])
            verdict = f"in {stable_tag}: drop {forks}"
            if changed_lines(repo, carried[sha]) != changed_lines(repo, holders):
                verdict = (f"in {stable_tag} as {', '.join(c[:12] for c in holders)}, which changes other lines"
                           f" than {forks}: compare them before dropping it")
        note = notes(followed_by.get(sha[:12], []), absent_fixes(repo, body, present), queue_state(states, sha))
        print(f"CARRIED  {sha[:12]}  {subject}  ({verdict}){note}")

    rows = []
    with tempfile.TemporaryDirectory() as tmp:
        index = os.path.join(tmp, "index")
        git(repo, "read-tree", stable_tag if args.release else rev, env=dict(os.environ, GIT_INDEX_FILE=index))
        for sha, subject, body in candidates(records, in_stable.keys() | carried.keys(), tuple(args.all_in)):
            stat = git(repo, "show", "--format=", "--shortstat", sha).strip()
            note = notes(followed_by.get(sha[:12], []), absent_fixes(repo, body, present), queue_state(states, sha))
            rows.append((apply_status(repo, index, sha), sha[:12], f"{subject}  ({stat}){note}"))
    also = f" or touch {', '.join(args.all_in)}" if args.all_in else ""
    print(f"{len(rows)} fixes since {base} that look like security bugs{also} and {stable_tag} lacks", file=sys.stderr)
    for status, sha, rest in sorted(rows):
        print(f"{status:7}  {sha}  {rest}")


if __name__ == "__main__":
    main()
