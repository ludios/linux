---
name: kernel-security-sweep
description: >-
  Find, triage, verify and take the fixes from Linus's tree (and networking fixes that are on
  their way there) that this fork's 6.18.y base still lacks: security fixes, and cifs
  data-loss fixes. Use when the user asks things like "any kernel fixes we need?" or "sweep
  the kernel", after `prime` has moved to a newer 6.18.y release, and when nixpkgs's
  prime-security-sweep skill sends you here for the kernel.
---

# Kernel security sweep for `prime`

`prime` is a 6.18.y release plus one commit for each fix or patch that the fork carries.
"This fork" in AGENTS.md says what the commits are, how a commit for an upstream fix must
look, how to compile it, and how to move `prime` to a newer release. The user's machines
run one commit of `prime`, the one that `linux_6_18` in the user's nixpkgs fork
(~/code/system/nixpkgs) pins. Follow AGENTS.md throughout (hostname check, git protocol,
commit template, reviews); this skill adds how to find the fixes and which ones to take.

This repository is public on GitHub, and nixpkgs's `prime` is not. So the facts about the
user's machines that decide who can reach a bug (sysctls, device modes, modules, mounts),
and the user's standing decisions, are not here: they are the kernel entries of "Standing
decisions and deployment facts" in nixpkgs's prime-security-sweep skill
(`~/code/system/nixpkgs/.claude/skills/prime-security-sweep/SKILL.md`), called "the
deployment facts" below. Read them before judging a candidate. Record a new fact or
decision there, never in this repository's `.claude/` or `ai-notes/`.

The script is `scripts/kernel-pending.py` next to this file
(`S=.claude/skills/kernel-security-sweep/scripts`). It works in the main checkout, not in a
`git clone --shared` copy, which lacks the remotes.

## 1. Orient

```sh
hostname                                      # must end in "clank"
git status -sb                                # on prime, and nothing staged or changed
git log --oneline v6.18.N..prime              # what the fork carries (N: "This fork" in AGENTS.md)
git ls-remote --tags stable 'v6.18.*' | rg -o 'v6\.18\.[0-9]+$' | sort -V | tail -1
pin=$(nix-instantiate --eval --raw ~/code/system/nixpkgs -A linux_6_18.src.rev) &&
  git diff --stat "$pin" prime -- . ':!AGENTS.md' ':!.claude' ':!ai-notes'
```

- If linux-stable has a newer 6.18.y release than the fork's base, tell the user, and move
  the fork first (AGENTS.md, "Moving `prime` to a newer 6.18.y release") unless they say
  otherwise: the release brings most of what a sweep would find, and the sweep then covers
  what is left. kernel.org's `releases.json` can name a release some minutes after
  linux-stable has its tag.
- The last command compares the kernel source that nixpkgs pins with `prime`'s. If it
  prints anything, the machines' kernel isn't built from `prime`'s source (a fix is
  committed but not pinned, or the pin wasn't moved after a rebase): say so in the report.

## 2. Find the candidates

```sh
python3 -I $S/kernel-pending.py --all-in fs/smb/client/ --all-in fs/smb/common/ --all-in fs/netfs/ \
  --all-in drivers/gpu/drm/amd/amdkfd/ > OUT 2> ERR
```

Disclosed kernel bugs (oss-security, linux-distros embargoes) are normally fixed in a
6.18.y release by the time they're posted; check each such fix with
`git show <sha> | git apply --check -R` (with a clean work tree on `prime`, it succeeds
if `prime` has the change).
The bigger gap is the merge window: Linus's tree takes hundreds of `Cc: stable` fixes
that Greg and Sasha only queue after -rc1, and netdev fixes rarely Cc stable at all
(AUTOSEL picks them by `Fixes:`, sometimes never). `kernel-pending.py` fetches Linus's
master and lists the fixes since the second-newest release that look like security bugs
(the regexes are a net, not a verdict), each with ALREADY, CLEAN or FAIL against
`prime`'s tree. The fixes that `prime` carries come first, as CARRIED lines, one for
each upstream sha that a commit names: a line whose subject is `(not in this repository)`
is usually the other copy of a drm fix, which the commit's `(cherry picked from commit
<sha>)` line names, or a fix from net.git or ipsec.git in a checkout that hasn't fetched
that tree.

It also marks each listed fix with what `~/cloned/stable-queue` (a bare clone of
stable-queue.git, which it fetches) did last with it after the release it compares with:
`[released in 6.18.N]`, `[reverted in 6.18.N]`, `[queued]` or `[revert queued]`. A marked
fix still counts as missing: the queue can still drop a patch, and a newer release helps
only once the fork has moved to it. A revert that names only its stable commit gets no
mark. The script marks only the fixes it lists, so also judge every patch that is new or
changed in the queue. nixpkgs's prime-security-sweep skill names the last stable-queue
commit whose queue was judged; `git -C ~/cloned/stable-queue diff --stat <that commit>
origin/master -- queue-6.18/` lists what changed since (the script's fetch makes
`origin/master`; right after a release there is no `queue-6.18/`, and the script warns
that `series` is missing: then read what is new in `releases/6.18.N/`). Afterwards, put
the new commit there. If the clone is
missing or its fetch fails, the script warns on stderr, and the marks are missing or
come from the last fetch that worked; create the clone with:

```sh
git clone --bare https://git.kernel.org/pub/scm/linux/kernel/git/stable/stable-queue.git ~/cloned/stable-queue
```

The script takes its candidates only from Linus's tree, which gets the networking fixes
from net.git about once a week, and a networking bug can be public before that. net.git in
turn gets most IPsec fixes from ipsec.git (MAINTAINERS lists its files under "NETWORKING
[IPSEC]"), often only after several weeks. So also read what these two have beyond Linus's
tree:

```sh
git fetch https://git.kernel.org/pub/scm/linux/kernel/git/netdev/net.git +main:refs/prime-sweep/net &&
  git fetch https://git.kernel.org/pub/scm/linux/kernel/git/klassert/ipsec.git +master:refs/prime-sweep/ipsec &&
  git rev-parse refs/prime-sweep/net refs/prime-sweep/ipsec &&
  git log --no-merges --abbrev=12 --format='%h %an %s' refs/prime-sweep/net refs/prime-sweep/ipsec --not linus/master
```

nixpkgs's prime-security-sweep skill names the last commit of each that was read;
afterwards, put the new ones there. The fixes that Linus has pulled since then are not in
this list: read those merges (`git log --merges --grep=netdev/net linus/master`), as the
script's patterns miss some of their fixes. Judge each fix by section 3, and make the
script's checks by hand: whether it applies (`git show <sha> | git apply --check`), whether
6.18 has the commit that its `Fixes:` line names, and whether one of the two trees has a
follow-up or a revert (`git log --grep=<its first 12 digits> refs/prime-sweep/net
refs/prime-sweep/ipsec --not linus/master`). Make this last check also for the fixes from
these trees that `prime` already carries.

When one of these fixes, or a disclosure, is about a kind of bug that can be in several
places, look for related patches on the netdev list, by words of the subject and by the
fix's author. `q=` searches only subjects:

```sh
curl -sSf -G -d project=netdevbpf -d order=-date -d per_page=100 \
  --data-urlencode 'q=WORDS' https://patchwork.kernel.org/api/1.3/patches/ |
  jq -r '.[] | [.date, .state, .submitter.name, .name, .web_url] | @tsv'
```

For an author, use `--data-urlencode 'submitter=EMAIL'` instead of the `q=` part. A full
page of 100 has a next one (`-d page=2`). Patchwork's API answers a browser's user agent
with an HTML page. The `Message-ID` at the end of a patch's `web_url` gives its thread:
`curl -A curl https://lore.kernel.org/netdev/<Message-ID>/T/` (lore refuses curl's default
user agent).

A patch that is only posted can be wrong, and can change before it is merged. So take one
only if the user agrees. Before asking, fetch net.git and ipsec.git again to see that it
still isn't merged, read its thread, and tell the user what the replies say. AGENTS.md
("This fork") says how to mark the two kinds of commits.

The script reads the carried fixes from the `commit <sha> upstream.` lines between the
fork's base tag and `prime`, so a fix shows as CARRIED once it is committed. The user's
own patches, and those that had only been posted, don't have such a line, so the script
doesn't know them: before taking a candidate, search the fork's commits for its subject
and its sha (`git log --grep`, from the base tag to `prime`). With `--release v6.18.N` (a
newer release, for moving the fork), it prints `CARRIED ... (in v6.18.N: drop <fork
commit>)` for each carried fix that the release contains, and checks the other fixes
against the release's tree. When the release's version of a carried fix changes other
lines than the fork's, it prints `(in v6.18.N as <sha>, which changes other lines than
<fork commit>: compare them before dropping it)`: the fork's version can hold more than
the release's, and then the fork keeps only what the release lacks (AGENTS.md's steps
for the move say how).

## 3. Decide which to take

Take only what is all of:
- memory corruption or a permission bypass that an ordinary user reaches, directly or in
  an unprivileged user namespace (the deployment facts say whether the machines allow
  them), or that comes from the network;
- in code our kernels build and use: `zcat /proc/config.gz` says what they build, and
  the deployment facts say what the machines run, load and mount, and who can reach
  perf, BPF, the GPU, KVM, Bluetooth and the modules; for the SMB client, see "SMB
  client fixes" below;
- small, merged by its maintainer (or only posted, if the user agreed: section 2), with
  no `Fixes: <it>` follow-up in Linus's tree (the script notes `[followed by ...]`), and
  CLEAN or failing only on context you can fix with one substitution; a fix that needs
  more only when it is important and small enough to backport by hand;
- a bug 6.18 really has. CLEAN doesn't show that: 86b6471e690c applied cleanly, but its
  bug needs 1e3b9e1c77fe, a reordering 6.18 never got. The script notes
  `[fixes X, not in the release]` when a `Fixes:` tag names a commit X that v6.18
  doesn't contain and that no 6.18.y commit names as its upstream; 6.18.y then has the
  bug only if it has X's change some other way, so look for the code that X added in
  `prime`'s tree. A fix without a `Fixes:` tag gets no note: find the commit X that
  brought its bug, then `git merge-base --is-ancestor X v6.18` (v6.18 contains X), or
  read each hit of `git log v6.18..prime --grep=<X's full sha>`: a backport of X names
  it in a `commit <sha> upstream.` line, but a `Fixes:` line or a revert names it too.

Read the FAIL entries too: one can fail only on context (mainline's `skb_valid_dst()`
where 6.18 says `skb_dst()`).
The message of a fix in Linus's tree describes that tree. When it says that the bug needs
some configuration, or that another commit already closes it, check that in 6.18's code,
which can do the same steps in another order. 4c08ec641272's message says that its use
after free needs `CONFIG_FUTEX=n`, because `futex_exec_done()` makes execve() wait before
it frees the old mm. 6.18.y frees the old mm before that call, so it has the bug with
`CONFIG_FUTEX=y` too (the fork fixes it in "exec: hold pi_lock while switching to the new
mm").
A missed or late TLB flush counts when something relies on the stale entries being gone
before the flush that does come: the page, or a page-table page, is freed or goes to
another owner; the page becomes shared with another owner (fork's copy-on-write, a KSM
merge); a TLB tag (PCID, ASID) is reused; or another party relies on the revocation (a
memfd seal, userfaultfd write protection). So find every flush that still happens, and
what can happen to the page before it. For unmaps with a deferred flush (`rg
TTU_BATCH_FLUSH mm/`), reclaim flushes its batch before it frees a folio, but
migrate_pages_batch() frees a folio whose other references are gone inside its unmap
loop, before its flush. Stale writable entries that only outlive a writeback are data
loss (lost mmap writes), not memory corruption.
Skip DoS-only bugs (memory leaks, livelocks, a NULL deref with no further effect), crafted
images of filesystems a user namespace can't mount (only root or the active desktop
session via udisks can), USB devices, behaviour changes (tun ownerless attach), and
32-bit-only bugs. An overlayfs mount in a user namespace can't use metacopy or
redirect_dir (`userxattr` turns both off, and without it the mount can't write trusted.*
xattrs), so a fix that needs them counts only for an overlay that root mounts with them,
if a user can do the writes it needs there; NixOS's /etc overlay has
`redirect_dir=on,metacopy=on`, but users can't write to /etc.

**SMB client fixes.** kernel-pending.py's regexes miss most fixes to the client, so
where the machines mount SMB shares (see the deployment facts), run it with `--all-in
fs/smb/client/ --all-in fs/smb/common/ --all-in fs/netfs/` (cifs uses netfslib for its
file I/O). For these fixes, the first criterion above also counts a disclosure: the
client copying kernel memory into what it sends to the server or returns to a user.
They are reachable by a malicious server; by an on-path attacker (on any mount until
signing starts, which is after negotiate and session setup; afterwards on a mount
without signing or encryption, and on a signed mount without encryption through a bug
in the client's signature checks, such as a failed check that is only logged); and by
any local user
who can access a mount (reading is enough: readdir, getxattr, ioctls on an open file,
DFS automounts, `multiuser` sessions). stable-queue's `queue-6.18/` often has a 6.18
version of a fix that doesn't apply cleanly, with its `Stable-dep-of:` prerequisites in
the queue too; take such a version as the fork's commit.

**cifs data-loss fixes.** The sweep also takes cifs fixes, and fixes to the netfs code
that cifs uses, for data loss: data that the client drops or corrupts on its way to the
server, or file data on the server that it destroys (see the deployment facts). For
these, data loss replaces the first criterion of "Take only what is all of"; the other
criteria still hold. Take one only as a 6.18 version that stable-queue has (in
`queue-6.18/`, or in `releases/6.18.N/` for a release that the fork isn't on yet):
commit it with its author, date and message, changing only context so that it applies,
and start its `[ prime: ... ]` note with "Data loss, not a security fix." Don't backport
one by hand. In the report, list the cifs data-loss fixes in Linus's tree that
stable-queue doesn't have for 6.18. At each sweep, check that every carried data-loss
fix is still in `queue-6.18/` or a release; drop its commit if stable-queue dropped or
reverted it.

## 4. Take a fix

- Put the change in the work tree: `git format-patch -1 --stdout <sha> | git apply` for
  a mainline commit that applies, or the patch file from stable-queue
  (`git -C ~/cloned/stable-queue show origin/master:queue-6.18/<name>.patch`, or
  `releases/6.18.N/<name>.patch` for a release that the fork isn't on yet), or the mail
  of a patch that was only posted (`mbox/` after its patchwork `web_url`).
  A version whose context differs from mainline's can still rely on a lock that 6.18
  lacks: stable-queue's 6.18 version of 8e324d767bdc (at stable-queue ac7ae9913631)
  changed mainline's lines, but took `timer->lock`, with interrupts on, outside 6.18's
  `slave_active_lock`, because mainline's callers held the `timeri_lock` of
  100407f548ca, which 6.18 lacked. Before taking any fix, compare the locks held on
  entry to the changed functions, and those they take, with mainline's at the fix's
  parent. One that fails this needs a prerequisite or a hand backport: see the user's
  preference about those in nixpkgs's `ai-notes/Security sweep lessons.md`.
- Compile the touched directories with prime's configuration (AGENTS.md, "Before
  committing"): a clean apply can still use a helper that 6.18 lacks.
- Commit it in the form that "This fork" gives (upstream's author, date and message, a
  `commit <sha> upstream.` line after the subject unless the patch was only posted, a
  `[ Backport to 6.18: ... ]` note for a backport, and a `[ prime: ... ]` note with the
  reachability that made you take it), through the index, as "Using git safely" says. One
  fix per commit.
- Get it reviewed (AGENTS.md).

## 5. Verify

Verify what you can in a NixOS VM test (`boot.kernelPackages = pkgs.linuxPackages_6_18`,
in a `git clone --shared` of nixpkgs whose `linux_6_18` pins your commit) with the
reproducer run as a normal user, on the unpatched kernel too, to show that it reaches
the bug. nixpkgs's `ai-notes/Kernel patch testing.md` has the two-kernel test layout and
the SMB tamper test; "Pinning a commit before it is pushed" in its `ai-notes/Ludios forks
pinned by prime.md` says how to pin. Clone a nixpkgs commit whose packages Hydra has
built, so that only the kernel builds. A race that upstream reproduced "with delays"
needs a test-only kernel with the same delay (an `msleep()` in the window), built with
`pkgs.linuxPackagesFor (pkgs.linux_6_18.override { kernelPatches =
pkgs.linux_6_18.kernelPatches ++ [ { name = "..."; patch = ./the.patch; } ]; })`; short
of that, smoke-test the patched paths as a normal user in a user namespace and check
that `dmesg` stays clean.

Then have one `codex exec --skip-git-repo-check -s read-only -c model="<the Astra model
that AGENTS.md names>" -c model_reasoning_effort="xhigh" -c project_doc_max_bytes=0
-C <scratch dir> -o <report> -` per taken patch, run in the background with the prompt in
a quoted heredoc as AGENTS.md shows (which also names the model to ask if OpenAI refuses
the prompt), compare the patch as applied (a read-only tree of the fork with the fix: `git archive <commit> | tar
-x -C <scratch dir>`) against mainline at the fix's parent: is the bug in 6.18, do the
helpers, locking and callers it relies on match, does it need commits 6.18 lacks (this
caught the 86b6471e690c no-op). Keep the reports in
`~/.ai-code-reviews/<model>/linux-<version>-backports/`. Keep the prompt to these
correctness questions: a run whose prompt also asked who can reach the bug ended with
"This content was flagged for possible cybersecurity risk" and an empty report.

## 6. Pin and report

The machines don't get a fix until nixpkgs's pin is its commit or a descendant of it:
give `linux_6_18`'s `argsOverride` in nixpkgs's pkgs/top-level/linux-kernels.nix the new
`rev` and `hash`, and the new `version` after a move to a newer release ("Pinning a commit
before it is pushed" shows how to get the hash and put the source in the store), in a
commit there that follows nixpkgs's AGENTS.md. Hydra can't fetch the
rev until the user pushes the fork, so the report gives the user the push command
(`git push ludios prime`; after a move to a newer release, the `--force-with-lease`
form in AGENTS.md).

Report: lead with what was taken (commit, what it fixes, who reaches it, how it was
verified), then what needs a decision, then skipped candidates with one-line reasons
(patches of the queue in groups, if need be),
then the cifs data-loss fixes that stable-queue lacks, and carried fixes to drop later.

## Standing decisions and deployment facts

They are in nixpkgs's prime-security-sweep skill (see the top of this file), under the
same heading: the kernel's settings, the GPU, KVM, the modules, Bluetooth, what the
machines run and mount, and the user's decisions that rest on them. The user's preference
about prerequisites and hand backports, and the cifs fixes to watch, are in nixpkgs's
`ai-notes/Security sweep lessons.md`.

When a sweep teaches something that a later sweep will reuse, put it where it belongs,
in a commit of its own: a fact about the machines or a decision of the user's in
nixpkgs's skill; a lesson about the method or the script here or in this repository's
ai-notes/. What one sweep took or skipped belongs in its commits and its report.
