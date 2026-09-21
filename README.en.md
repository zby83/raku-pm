# raku-pm — a teaching Raku package manager

[简体中文](README.md) | English

A minimum viable package manager in ~3700 lines of Raku (19 modules + 1 CLI,
excluding blank lines and comments), modelled on the layered, pluggable
architecture of [zef](https://github.com/ugexe/zef), Raku's official
package manager. Written to understand how package managers actually work.

> Repository: <https://gitee.com/skyter10086/raku-pm>

## Installing this project

`raku-pm` is itself a standard Raku distribution with a `META6.json` at its root,
so `zef` can install it:

```bash
git clone https://gitee.com/skyter10086/raku-pm.git
cd raku-pm
zef install .          # `zef install . --dry` for a dry run
```

This gives you a `raku-pm` command (on Windows, `zef` generates `raku-pm.exe`
under `site/bin`):

```bash
raku-pm                            # no args: print help, exit 0
raku-pm help                       # same thing (recommended)
raku-pm install Web::App           # install by module name (from the local repo)
RAKUPM_REPO=repo raku-pm install Web::App   # explicit repo root
raku-pm install https://github.com/raku-community-modules/File-Temp.git
                                   # install from a git repo (deps included)
zef uninstall RakuPM               # uninstall
```

> **Gotcha:** under PowerShell, `raku-pm --help` gets swallowed by the zef wrapper
> (its `*%` named-parameter signature eats `--help`), so you see Raku's default
> "Usage: ..." instead. Use `raku-pm help` or plain `raku-pm` for the full help.

### Recommended: run from source, skip zef entirely

```bash
raku bin/raku-pm.raku list
```

**This is actually more robust than `zef install .`** — prefer it when:

- you have several Raku installs on the box (rakubrew and friends), or
- `raku-pm` dies at runtime with `Missing or wrong version of dependency ...`

Why: running from source writes precompilation into the project's local
`lib/.precomp`, produced by **the very raku you're running** — self-consistent by
construction. `zef install` instead puts the package into `site/`, and its
precompilation is produced by whichever raku **zef** happens to use. If those two
are different builds (common with version managers), the source fingerprints
don't match and loading fails.

Want the `raku-pm` command anyway? A wrapper does it without involving zef:

```bash
cat > ~/.local/bin/raku-pm <<'EOF'
#!/usr/bin/env bash
exec raku "$HOME/raku-pm/bin/raku-pm.raku" "$@"
EOF
chmod +x ~/.local/bin/raku-pm
```

(Replace `$HOME/raku-pm` with wherever you cloned it.)

Two environment variables control the paths; both have defaults:

| Variable | Meaning | Default |
| --- | --- | --- |
| `RAKUPM_REPO` | local repo root (scans for `META6.json`) | cwd `.` |
| `RAKUPM_TARGET` | install root (store / site / lockfile / git-cache) | `~/.raku-pm` |

### Installing from a git URL

`raku-pm` can install a distribution straight from a git repository and **does
resolve its dependencies recursively**, using exactly the same pipeline as a
regular repository install.

```bash
raku-pm install https://github.com/raku-community-modules/File-Temp.git
```

Output:
```
==> 克隆到本地缓存：.../git-cache/github.com/raku-community-modules/File-Temp.git
将安装 2 个发行版（自底向上，依赖优先）：
  · File::Directory::Tree:ver<0.2>:auth<zef:raku-community-modules>
  · File::Temp:ver<0.0.0-ad3445e>:auth<git:github.com>   ← git: https://github.com/...
==> 下载源码包 [zef]：https://360.zef.pm/F/IL/FILE_DIRECTORY_TREE/8f155b8a....tar.gz
==> 存入存储：File::Directory::Tree 0.2 (24be1140)
==> 已激活 File::Directory::Tree 0.2
==> 存入存储：File::Temp 0.0.0-ad3445e (be25c423)
==> 已激活 File::Temp 0.0.0-ad3445e
```

The two install paths differ in exactly **one** respect: where the target
package's sources come from.

| | repository install | git install |
| --- | --- | --- |
| where the target comes from | the ecosystem indexes | the `git clone` directory |
| where deps come from | the ecosystem indexes | the ecosystem indexes (same Resolver) |
| dependency resolution | recursive + topological sort | **identical** |
| per-package steps | build → store → test → install | **identical** |
| lockfile | the whole chain | the whole chain |

The implementation is aligned accordingly: `Client` factors the per-package
landing into `!install-chain`, which accepts a `%source-override` (keyed
`"<name>\0<version>"`) meaning "this package's sources live outside any
repository — use the directory I'm handing you". Git mode simply puts the clone
directory in there.

Three details worth knowing:

- **Dependencies are a set of roots, not one root.** Hence `Resolver.resolve-all(@specs)`:
  the whole batch shares one selection table, so a module is chosen once and
  cross-dependency version conflicts are caught (A wants `Foo>=2`, B wants `Foo<2`
  → conflict). Calling `resolve` repeatedly and concatenating cannot do that.
- **Modules the target itself provides are not external dependencies.** Some
  META6 files list their own modules under `depends`; conversely, if another
  distribution in the tree provides the same module name, the git one wins —
  the user explicitly asked for that copy.
- **The target is always last.** It depends on everything before it, and it lives
  in no repository, so the Resolver cannot see it.

Also:

- Repos are `git clone --depth 1`'d into `$RAKUPM_TARGET/git-cache/<host>/<repo>.git/`;
  reinstalling the same repo does a `git pull --ff-only` instead of a fresh clone.
- The version is always `0.0.0-<git-sha7>` and the auth is `git:<host>` — we don't
  parse git tags into versions, we just take HEAD.
- `META6.json` (the Raku standard) is parsed. As of 0.37.0 we no longer fall
  back to our own `META.json` — third-party packages always ship `META6.json` only
  (the store still keeps its own `META.json` for reverse-restore).
- Dependencies obey `--dry` / `--no-test` / `--locked` / `--no-native-check`, and
  the lockfile records the whole chain.
- A repo without `META6.json` is rejected with an error.
- **Bare git URLs inside `depends` are honored** (a non-standard form zef also
  accepts). Draku's META6.json, for instance, depends on
  `git://github.com/jkramer/p6-Text-Wrap.git` — the URL *is* the dependency, so it
  must not be looked up in repositories as a module name. raku-pm collects such
  entries into `git-deps`, and before the declaring distribution is processed it
  clones the URL and installs it as an ordinary distribution through the full
  chain (`git://`, `git@…`, `https://…/xxx.git` are all recognized).
  ※ At clone time a `git://` URL is transparently upgraded to `https://`: GitHub
  shut down the git protocol (port 9418) in January 2022, so old `git://` specs
  like Draku's would otherwise always fail; the upgrade is semantically
  equivalent for public repositories.

### What's in META6.json

`META6.json` is a distribution's identity card in the Raku world — it's how zef
learns the name, the modules, and the dependencies. This project declares:

- `name/version/auth/api` → the Identity `RakuPM:ver<0.66.0>:auth<gitee:skyter10086>:api<1>`,
  a package manager's primary key
- `provides` → module name → file mapping; zef uses it to place `.rakumod` files
  on the module search path
- `depends.runtime` → `JSON::Fast`, `HTTP::Tinyish` (system curl), `HTTP::Tiny`
  (pure-Raku fallback), `URI` (the MD5 fingerprint comes from the bundled
  pure-Raku `RakuPM::MD5` — no ecosystem dependency); zef installs these first
- `bin` → `bin/raku-pm.raku`, which after install becomes a self-contained bash
  wrapper. It is placed into `<target>/bin/raku-pm` **and also copied into the
  rakudo `site/bin/` on your PATH** (zef-style: the command works immediately
  after install, no manual `PATH` edits). Cross-platform notes: Windows also
  gets a `.bat` wrapper for cmd/PowerShell (zef does the same); macOS's BSD
  `sort` has no `-V` so the wrapper falls back to lexicographic order. If
  `site/bin/` is read-only it falls back to `<target>/bin` with a hint from
  `raku-pm env`.
- `test-depends` → `Test`, so `zef install` runs `t/` first and refuses to
  install if they fail

## Architecture

```
bin/raku-pm.raku          CLI entry (argument parsing)
        │
        ▼
RakuPM::Client            orchestrator (à la Zef::Client — coordinates only)
        │
        ├── RakuPM::Repositories    repository *list*: persisted config + aliases + env
        │       │                   (repositories.json decides which indexes are mounted)
        │       ▼
        ├── RakuPM::Resolver       dependency resolver (recursion + conflicts + topo sort)
        │       │                  filters by "does this version really provide the module?", then ranks
        │       │
        │       ├── RakuPM::Repository (role)   repository abstraction (pluggable)
        │       │       │                    └ mixes in Repository::Matching:
        │       │       │                      the single implementation of
        │       │       │                      "keyword ↔ distribution" matching
        │       │       │                      (shared by search/store/installed/install)
        │       │       ├── Repository::Local        local directory repo
        │       │       └── Repository::Ecosystem    remote JSON ecosystem (zef/rea/cpan…)
        │       │
        │       ├── RakuPM::Version     semver + constraint matching
        │       │
        │       └── RakuPM::Spec        install-spec parsing (Foo:ver<1.2.3> / Foo@1.2.3)
        │                               zero-dependency: shared by install and the query commands
        │
        ├── RakuPM::Store           package store (multi-version + content digest)
        │
        ├── RakuPM::Installer       installer (store → CUR::Installation's site/)
        │                           + transaction/generations + bin wrappers
        │   ├── RakuPM::InstallOptions  carrier for the install-chain options
        │   │                           (collapses 7+ boolean flags into one object)
        │   ├── RakuPM::Ledger          the ONLY reader/writer of installed.json
        │   ├── RakuPM::Fs              recursive delete / copy / walk / size
        │   │                           (single implementation point)
        │   ├── RakuPM::Installer::Generations     format & lifecycle of generations/
        │   │                           (id allocation / before / meta / manifest / current / prune)
        │   └── RakuPM::Installer::ShellTemplates  the three platform shell templates
        │                               (bash / cmd .bat / PowerShell .ps1 — pure string functions)
        │
        ├── RakuPM::Prefix          the ONLY source of the *install prefix*
        │                           default prefix / prefix resolution /
        │                           "is this the default prefix?" / promote default.
        │                           Zero-dependency — the CLI must know the prefix
        │                           BEFORE requiring Client (cold-start path).
        │
        ├── RakuPM::Platform        the ONLY source of platform differences (H9)
        │                           OS detection / path-list separator / executable
        │                           suffixes / MSYS paths / process killing / library
        │                           search paths / md5 command & output format.
        │                           Every function reads $*DISTRO at call time, so tests
        │                           can shadow it (`my $*DISTRO = Distro.new(:name('linux'))`)
        │                           and really exercise all three platform branches anywhere.
        │
        ├── RakuPM::NativeLib       system library (:from<native>) probing
        │                           logical name → per-OS file names + search paths + install command
        │                           (all platform knowledge delegated to RakuPM::Platform)
        │
        ├── RakuPM::Cleaner         cache cleanup (`clean` / `gc`): decides which
        │                           versions are still in use; dry-run by default
        │
        └── RakuPM::Lock            lockfile (exact versions + digests + native-libs,
                                    guarantees reproducibility)

(this one is NOT in the Client tree — the CLI calls it directly, and it has
 nothing to do with the install target)
RakuPM::Author            producer side (authoring): works on a distribution directory
        └── refresh               rebuild META6.json's provides from disk
```

> `RakuPM::Client` itself is split by responsibility into four roles
> (`SelfManager` / `Tester` / `Git` / `Reporter`) mixed in via `does`,
> so the orchestrator doesn't grow into a thousand-line god class.
> External behavior is unchanged.

## HTTP layer: two backends (curl first, pure Raku as fallback)

All network traffic goes through the `RakuPM::HTTP` facade; a backend implements
the `RakuPM::HTTP::Backend` role:

| Backend | Under the hood | Position | Notes |
|---|---|---|---|
| `tinyish` | HTTP::Tinyish (system curl) | tried first | best TLS/proxy support (incl. HTTPS-over-proxy CONNECT); `timeout` becomes curl's `--max-time` |
| `httptiny` | HTTP::Tiny (pure Raku) | fallback | no external process; **the client has no working timeout** (its `timeout` option is never read), so the backend adds its own deadline on the calling side |

Override the order with `RAKUPM_HTTP_BACKEND` (comma-separated), or register your
own with `RakuPM::HTTP.register-backend('myclient', MyClient)`.
**If a backend fails to load, the facade falls through to the next one** — this is
what saves you when running from source on a machine without HTTP::Tinyish.

Two traps already hit in production; avoid them when writing a backend:

- **Pass request headers to `.get()`, not to `.new()`.** Both clients spell the
  constructor option `default-headers`; `.new(headers => …)` is silently dropped.
  This once meant `If-None-Match` was never actually sent, so the ETag/304
  conditional refresh did nothing and every TTL expiry re-downloaded 10–18 MB.
- **The timeout option is `timeout` for Tinyish (not `max-time`).** Getting it wrong
  means no timeout at all: a stalled connection hangs forever (identical on Windows
  and WSL — it is not a platform issue).
- **HTTP::Tiny has no timeout, so we add one.** `HTTPTiny` runs each request on a
  thread and polls; past `max-time` it raises so the facade can retry / fall back.
  The abandoned thread cannot be killed (it blocks on the socket read; Raku has no
  thread cancellation) and lingers until the process exits — that does *not* stop a
  normal process from exiting, but it does hang a **test process**, so the test uses a
  "very slow response" fake server rather than one that never replies.

## The install pipeline

```
resolve → fetch → build → store → test → install → lock
```

1. **resolve**: look up which distributions can provide the target module, pick the
   highest version matching the constraint, expand dependencies into a tree, then
   topologically sort into a dependency-first, bottom-up order.
2. **fetch**: local repos point straight at a directory; ecosystem repos build a URL
   from the index's `path`, HTTP-download the tarball and unpack it into
   `cache/dist/<dist>/<version>/`.
3. **build**: if the dist ships a `Build.pm` (convention: a `class Build` whose
   `build` method returns truthy) or its META6 declares a `"builder"` field
   (e.g. `Distribution::Builder::MakeFromJSON`), a raku subprocess runs the build
   from the dist root; a false result fails the install. `build-depends` (the
   builder class is usually a separate ecosystem package) are resolved and
   installed before the build; `--no-build` skips the stage entirely. Native
   packages typically compile their C sources into `resources/libraries/*.so`
   here.
4. **store**: the source directory is admitted (MD5 content digest); one download
   can be deployed repeatedly. Build-generated resources are copied into the store
   here, which is what makes `%?RESOURCES` work after install.
5. **test**: run `t/*.t` and `t/*.rakutest` against the source directory
   (`-I lib -I inst#<target>/site`, dependencies already installed). Any failing
   case aborts the install; `--no-test` skips it.
6. **install**: hand the distribution to `CompUnit::Repository::Installation`,
   which writes it into `target/site/`. It defaults to `:precompile`, so Rakudo
   manages precompilation — the early approach of shelling out to `raku -M<mod>`
   to precompile into a flat `lib/` is gone (slower *and* it carried no version
   metadata).
7. **lock**: write exact versions + digests.
8. **generation (atomic install)**: steps 3–7 above are wrapped in a single
   **transaction** — if any package fails, the target is restored to exactly what
   it was before the run; only if everything succeeds is a **generation** recorded,
   which you can return to with `raku-pm rollback`. See *Atomic install and
   generation rollback* below.

**A git install runs the same pipeline.** Only steps 1 and 2 differ for the target
package: `resolve` treats the `META6.json` `depends` as **a set of roots** (see
below), and `fetch` skips downloading in favour of the clone directory.

## Atomic install and generation rollback

An `install` either takes effect **completely** or **not at all** — never a
half-installed target:

```
raku-pm install A          # A depends on B → order [B, A]
  B installed into the CUR ✓
  A's tests fail ✗
  → rollback: B is removed too; the target is back to its previous state
```

```bash
raku-pm generations     # list all generations
raku-pm rollback        # go back one generation
raku-pm rollback 000003 # go back to a specific generation
```

**Why generations are cheap**: `CompUnit::Repository::Installation` supports
multiple coexisting versions, so installing a new version never erases an older
one. "Rolling back" therefore means removing the versions this run installed from
the CUR and restoring `installed.json` to its pre-transaction snapshot — the older
versions were never gone. A generation is thus a few KB of JSON, **not a copy of a
hundreds-of-MB `site/`**.

Layout:

```
target/
├── site/                    the live CUR::Installation
├── installed.json           current ledger (a generation's manifest is its snapshot)
└── generations/
    ├── current              current generation id
    ├── 000001/
    │   ├── before.json      ledger snapshot before the transaction (rollback truth)
    │   ├── manifest.json    ledger after commit (what this generation looks like)
    │   └── meta.json        timestamp, what was installed
    └── 000002/…
```

The 10 most recent generations are kept; the current one is never pruned.

**Limits (stated honestly)**:

- `build` / `test` run against the source directory and never touch the target, so
  they are already atomic. The transaction protects the "activate into the target
  CUR + write the ledger + place bins" part.
- Rolling back to a generation whose sources have since been removed from the store
  by `raku-pm clean` warns and skips (it cannot be reinstalled). Don't gc
  aggressively if you might need to roll back.
- When a same-version `--force` reinstall is rolled back, the copy in the CUR is
  removed; if the store still has that version it is reinstalled automatically, so
  you never end up with "the ledger says it's installed but it can't be loaded".

## Reverse dependencies and reclamation

Dependencies are declared as **module** names (`"depends": { "Foo::Bar" => "1.0" }`)
while the ledger keys on **distribution** names; `provides` bridges the two, giving a
dependency graph. A reverse dependency is just its reversed edge.

```bash
raku-pm rdepends Foo          # who depends on Foo (a module name works too)
raku-pm uninstall Foo         # refuses while something still depends on it
raku-pm uninstall Foo --recursive   # remove its dependents too
raku-pm uninstall Foo --force       # force (leaves broken dependencies; your call)
raku-pm autoremove            # reclaim packages nothing depends on any more
raku-pm autoremove --dry      # list only, change nothing
```

After `uninstall`, packages that nothing depends on any more are reported, e.g. after
removing `Top`:

```
以下 1 个包不再被任何已装包依赖（当初是作为依赖装进来的）：
  · Mid 1.0
  raku-pm autoremove        可以把它们一起清掉
```

**Why it never deletes blindly**: every ledger entry carries a `reason` —

| reason | meaning | reclaimed by `autoremove`? |
|---|---|---|
| `explicit` | the user asked for it (last entry of `@order`, i.e. the target) | **never** |
| `dependency` | pulled in as a dependency | yes, once nothing depends on it |

Entries from older ledgers without `reason` are treated as `explicit` — **better to
reclaim nothing than to silently delete something the user installed**. This is the
same idea as apt's auto/manual marker: without it, "auto reclamation" is just
"deleting things".

`autoremove` loops until it converges: removing `Mid` can turn `Leaf` (only depended on
by `Mid`) into a new orphan, which is then handled too.

## Verify: content integrity + install consistency

```bash
raku-pm verify              # both sections
raku-pm verify --content    # content integrity only (old behaviour)
raku-pm verify --fix        # also repair what can be repaired
```

**1. Content integrity** — has the source in the store been modified? Covers every
version in `versions[]`, not just the active one.

**2. Install consistency** — do the ledger / CUR / store / resources agree? This
section was added later because section 1 alone gives *false confidence*: in the GDBM
incident the CUR was already half-broken (`site/dist/<id>` gone) while the store copy
was perfectly intact, so section 1 still reported "all fine".

| Issue | Meaning | Auto-fixable |
|---|---|---|
| In ledger, not in CUR | broken/half-installed CUR entry | no, reinstall |
| In ledger, not in store | rollback/reinstall can't restore it | no, reinstall |
| In CUR, not in ledger | breaks `installed`, reclamation, rollback | yes, re-record |
| Declared resource file gone | build output was deleted | no, reinstall |
| **Resource still absent after the build** | the build didn't succeed (detectable since 0.44.0) | no, reinstall |
| **`builder` declared but no build trace** | installed by an older raku-pm; unverifiable | no, reinstall |
| **Installed with `--no-build`** | build deliberately skipped, yet a builder is declared | no, reinstall |
| **Build failed but was stored anyway** | should not happen | no, reinstall |

### Build traces: the `build.json` sidecar (since 0.44.0)

Every store entry now carries a `build.json` recording what the build phase actually
did: `mode` (`built` / `skipped-no-build` / `not-needed` / `not-recorded`), success
or failure, which raku was used (the compiler release, handy for diagnosing
precomp/ABI mismatch), and **the declared resources that were never produced**.

This closes the honest limit stated below. Declaring only resources that exist on
disk is a necessary trade-off in `Store` (declaring a phantom resource makes
`CUR::Installation` fail), so "the build never succeeded → the resource was never
produced" used to be **silently erased** from the store's `META6.json`; the
metadata looked perfectly clean and nothing could be checked. `build.json` keeps
the erased evidence verbatim, which is what finally makes `verify` able to report it.

It is deliberately **excluded from the content digest** (skipped alongside
`.digest` in `!fingerprint`): it is a record of *how the entry was produced*, not
distribution content, and it carries a timestamp — including it would make every
recomputation drift and raise false "content was modified" alarms.

What remains undetectable: a resource that **no META6 ever declared** (upstream
packaging never listed it). In that case there is no record of what should exist;
we don't pretend otherwise.

## Repositories: a configurable array

The Raku world has more than one ecosystem index, and their **coverage differs
a lot** (measured 2026-09):

| Alias | Index URL | Records | Unique dists | Note |
| --- | --- | --- | --- | --- |
| `zef` | `https://360.zef.pm` | ~8k | ~8k | current versions |
| `rea` | `…/Raku/REA/main/META.json` | ~15k | ~6k | ecosystem archive, incl. old versions |
| `cpan` | `…/ugexe/Perl6-ecosystems/master/cpan1.json` | ~2k | ~2k | Perl6 modules on CPAN |
| `p6c` | `…/ugexe/Perl6-ecosystems/master/p6c1.json` | — | — | legacy archive |

**922 distributions exist only in REA and not in the zef index**, so a single
index cannot install everything — repositories have to be an array.

Config precedence (high → low):

1. `$RAKUPM_TARGET/repositories.json` (maintained by `repos add/remove`, persisted)
2. `RAKUPM_ECOSYSTEM` env var — comma/semicolon separated, each entry an URL or alias
3. default: the `zef` index + the local `$RAKUPM_REPO` directory

**One easy trap:** `RAKUPM_REPO` is an *invocation-level* setting (it's "which
directory to look for local packages this time"), so it overrides the local path
stored in `repositories.json`. `RAKUPM_ECOSYSTEM` by contrast is a *fallback for
persistent config* and only applies when no config file exists. Otherwise
`RAKUPM_REPO=./vendor raku-pm install Foo` would silently reuse the path stored
last time, which looks like "I put the package there and it still can't find it".

```bash
raku -Ilib bin/raku-pm.raku repos                 # list configured repos
raku -Ilib bin/raku-pm.raku repos add rea          # add the ecosystem archive (alias)
raku -Ilib bin/raku-pm.raku repos add https://example.com/eco.json   # or a full URL
raku -Ilib bin/raku-pm.raku repos remove rea

# or point at several indexes without touching disk
RAKUPM_ECOSYSTEM='https://360.zef.pm,rea' raku -Ilib bin/raku-pm.raku install ADT
```

**When one index cannot be fetched** (since 0.49.5: degrade + warn, never abort the
whole command): the resolver asks *every* repository, so a single unreachable index
used to break the entire command — even when the answer was sitting in a reachable
repository (a local directory repo, or the `zef` index). Both cases now continue:

| Situation | Behaviour |
|-----------|-----------|
| Fetch failed, an old cache exists | reuse the cache, warn "may be stale, run `raku-pm repos update`" |
| Fetch failed, never cached | treat it as an **empty index**, warn "results may be incomplete" |

Either way one `⚠` line names the index and the URL. So if a "module not found"
appears **right below** a few index `⚠` lines, that means "it may exist, I just
cannot see it right now" — fix the network/proxy and retry, or `raku-pm repos remove`
the index you don't need. It never degrades *silently*: an extra warning line beats
letting you believe the package really does not exist. (A common case in mainland
China: `cpan` / `rea` on `raw.githubusercontent.com` are unreachable while the primary
index `360.zef.pm` works fine — you can still install anything that index has.)

### Local directory repos (no index file needed)

One directory holding one subdirectory per distribution, each with `META6.json` + `lib/`:

```
~/my-dists/
├── HTTP-Client/{META6.json, lib/...}
└── Web-App/{META6.json, lib/...}
```

```bash
# a directory is detected as a local repo (name defaults to the basename,
# override with --name=; the absolute path is stored)
raku -Ilib bin/raku-pm.raku repos add ~/my-dists
# fill it: fetch sources (download only, no install), or drop/symlink dirs yourself
raku -Ilib bin/raku-pm.raku fetch HTTP::Client --to=~/my-dists
raku -Ilib bin/raku-pm.raku repos remove ~/my-dists     # by path or by name
```

Afterwards `install` / `search` / dependency resolution all consult this repo.

Two things worth keeping apart:
- A local repo is a **source of sources**, not installed packages — installed ones live in
  `$RAKUPM_TARGET/site/`;
- A single package you are developing does **not** need a repo: just
  `raku-pm install ./my-pkg` (its dependencies are installed automatically).
  A repo pays off for **several** local packages you want to install by name and have
  resolved as dependencies.

### Install prefix

`--target=<path>` sets the **install prefix** (one prefix = one self-contained package
environment). It overrides the `RAKUPM_TARGET` env var and defaults to `~/.raku-pm`.
It works **before or after** the command — both positions are equivalent:

```bash
raku -Ilib bin/raku-pm.raku install Foo --target=./vendor
raku -Ilib bin/raku-pm.raku --target=./vendor install Foo    # same thing
```

A leading `~` is expanded: `--target=~/myenv` means `myenv` in your **home directory**,
not a literal directory named `~` under the current one. (Rakudo itself does *not*
expand `~` inside an `IO::Path`; raku-pm does that at the entry point.)

**The prefix is self-consistent**: the wrapper in `<prefix>/bin/` passes its own prefix
to the CLI explicitly — whichever prefix's wrapper you invoke, that's the prefix you
operate on. Same semantics as `<venv>/bin/python`.

**Whether to write the global `site/bin`**: after installing, raku-pm copies the wrapper
into `<rakudo>/share/perl6/site/bin` (the directory zef uses, already on your PATH) so
the command works immediately. That default applies **only to the default prefix**;
a custom prefix never writes there — the global `site/bin` is shared machine-wide, so a
local install writing into it pollutes the global environment, and multiple prefixes
would overwrite each other:

| Prefix | Default | Override with |
|--------|---------|---------------|
| default `~/.raku-pm` | writes global `site/bin` (zef-like: usable right away) | `--no-promote-bin` |
| custom `<path>` | writes nothing outside the prefix | `--promote-bin` |

With a custom prefix, the install prints exactly what you need to configure:

```bash
export RAKULIB="inst#<prefix>/site"     # module search path (the inst# prefix is required)
export PATH="<prefix>/bin:$PATH"        # command search path (put it first)
```

`raku-pm env` prints these two lines for the current prefix.

**Why `bin` must come first on PATH**: across directories it is **PATH order** that
decides, and only *within* a single directory does PATHEXT get to compare extensions.
So putting `<prefix>/bin` first beats a `<name>.exe` sitting in zef's directory —
no need to touch other tools' files.

#### Recommended: write nothing outside the prefix (PATH mode)

The default above copies the wrapper into the global `site/bin` (zef-style). If you'd
rather have raku-pm leave files **only inside its own directory**, switch the *default*
prefix to PATH mode too:

```bash
# 1) put the prefix's own bin first on PATH (add to your shell profile)
export RAKULIB="inst#$HOME/.raku-pm/site"
export PATH="$HOME/.raku-pm/bin:$PATH"      # order matters: before rakudo's site/bin

# 2) from now on, never write to the global site/bin (self-upgrade honours it too)
raku-pm self-upgrade --no-promote-bin

# 3) optional: remove the three copies previously written to the global site/bin
#    (<rakudo>/share/perl6/site/bin/raku-pm, raku-pm.bat, raku-pm.ps1).
#    Only do this after step 1 works (`raku-pm env` shows [0] = <prefix>/bin),
#    otherwise you end up with no entry point at all.
```

Three upsides: (1) nothing lives outside the prefix, so upgrading or reinstalling
rakudo cannot take it away; (2) you never modify files left behind by another package
manager (the 0.48.0 "entry check" rename was only a remedy); (3) undoing it is just a
PATH edit, with no leftovers. The cost: you configure those two lines once —
`raku-pm env` prints them for the current prefix.

**Multiple projects / versions side by side**: one prefix is one isolated environment:

```bash
raku-pm --target=./projA/.raku-env install Foo    # project A's own environment
raku-pm --target=./projB/.raku-env install Foo    # project B's — versions may differ
```

A custom prefix is in PATH mode by default (it writes no global site/bin), and the
wrapper in `<prefix>/bin/` passes its own prefix to the CLI — whichever prefix's
wrapper you invoke, that's the prefix you operate on.

#### ⚠ A global `RAKULIB` is a trap when developing raku-pm itself

Exporting `RAKULIB` from your shell profile (as suggested above) is right for
*consuming* packages — plain `raku` can then `use Foo` too. But note the side effect:
**plain `raku` will also load raku-pm's own copy of RakuPM from `<prefix>/site`.**
If that copy is old, running tests or scripts inside the repo makes you think you are
testing the working tree when you are actually testing the stale copy. The symptom is
that **old bugs get reported as failures of the current code**, sending you in the
wrong direction entirely (0.49.3 cost a long debugging session for exactly this; it
affects `t/` and `xt/` files that do not `use lib`).

Three habits that keep you safe:

- Run tests only via `raku tools/run-suite.raku`: it passes `-I<worktree>/lib` to every
  test and **self-checks** that the chain head really is the worktree, aborting if not
  (no false green);
- Run a single file as `raku -Ilib t/<x>.t` (`-I` always comes before `RAKULIB`);
- To see which copy plain `raku` would use: `raku-pm which RakuPM::Version`
  (it also lists the shadowed ones);
- raku-pm **now self-checks on startup too**: when multiple distinct RakuPM versions
  appear on the load chain it prints `⚠  multiple RakuPM versions detected on the load
  chain` to stderr, warning that the loaded copy may not be the one you expect
  (since 0.54.1; a pure warning, zero-cost, does not change loading behavior).

To clean up stale RakuPM copies in the prefix (use the command, **do not delete files
by hand**):

```bash
raku-pm installed RakuPM              # versions in the prefix; * = the one `use` picks
raku-pm self-upgrade                  # make the prefix current (highest version is preferred)
raku-pm uninstall RakuPM --version=0.36.14   # then shed the old ones you no longer want
```

Output:
```
已配置的仓库（共 2 个，按优先级从上到下）：
  [0] zef   远程索引  https://360.zef.pm
  [1] local 本地目录  .
```

Search tags each hit with the index it came from:

```
==> 拉取生态索引 [zef]：https://360.zef.pm
匹配到 1 个发行版：
  · [zef] NativeLibs 0.0.9  (zef:raku-community-modules)
    Native libraries utilities
```

### Field differences between indexes

Index records are largely isomorphic (`name` / `version` / `provides` / `depends`),
but two differences matter:

- **Tarball URL**: `360.zef.pm` gives a relative `path` (needs the host prepended);
  REA and cpan give an absolute `source-url`. `!tarball-url` prefers `source-url`.
- **`auth`**: some REA records have no top-level `auth`; the identity sits inside the
  `dist` string (`ADT:ver<0.5>:auth<github:timo>`). `!auth-of` falls back to parsing
  that.

Both the **index cache and the unpack directories are namespaced by repository
name**: `rea` and `cpan` both live on `raw.githubusercontent.com` (host-based cache
names would clobber each other), and the same distribution+version may exist in
several indexes (so unpack results are isolated per repository).

## Three traps when picking a version

The Resolver hit three real-world data traps. This is the least toy-like part of
the project.

### 1. `provides` drifts between versions — you must check per version

A distribution's `provides` is not constant. Real case:

> `DBIish` 0.5.5–0.6.1 bundled `NativeLibs` inside itself; from 0.6.2 on it was
> split out into a standalone `NativeLibs` distribution.

So the module `NativeLibs` appears in the `provides` history of two different
distributions. If you only know "some version of this distribution provided it"
and then pick the highest version, you land on **DBIish 0.6.8 — which does not
contain NativeLibs at all**, and you end up with `DB::SQLite` installed but
`use NativeLibs` broken.

The fix is a `versions-providing($module, $dist)` method on the repository role:
return only the versions that **actually provide the module**.
`Repository::Ecosystem` scans index rows (fast path); the role carries a generic
fallback that materialises each version and checks `provides`.

### 2. Version numbers are not comparable across distributions

Even when both candidates are legitimate, you cannot just compare versions. The
ranking is:

1. **A distribution whose name equals the module name wins** — `NativeLibs` the
   module belongs to `NativeLibs` the distribution;
2. then higher version (via real semver, **not string `cmp`** — `"0.9" > "0.10"`
   is the wrong answer);
3. then name, lexicographically, so results are stable and reproducible.

### 3. `:from<native>` is a system library, and it looks different on every OS

`DB::SQLite` depends on `sqlite3:from<native>`. That phaser is how zef marks a
**system native library** (libsqlite3 — not a Raku package). `raku-pm` does not
ship system libraries, so it:

- strips such entries out of the Raku dependency table, never querying a repository
  for them;
- probes the machine at install time and **aborts the install if any is missing** (lists which,
  with install commands); `--no-native-check` skips the check but the library will still fail to load at runtime.

**Libraries loaded at runtime via `NativeCall` are also checked** (not just `:from<native>`).
Many packages (e.g. **Duckie**'s `libduckdb`) load the library at runtime with
`is native('duckdb')` in source and **do not** declare `:from<native>` in META6, so a
static dependency check cannot see them — the failure would only surface when tests
load the library (with a stack trace). `raku-pm` scans `lib/`/`bin/` for `is native('...')`
**after fetching the source and before running tests**, and aborts the install if any is
missing. Libraries bundled in `resources/libraries/` are resolved by Rakudo via
`%?RESOURCES` and are not treated as system-missing (so packages like GDBM are not falsely rejected).

The crux is that **one logical name maps to different files per OS**:

| logical name | Windows | macOS | Linux |
| --- | --- | --- | --- |
| `sqlite3` | `sqlite3.dll` | `libsqlite3.dylib` | `libsqlite3.so` |
| `ssl` | `libssl-3-x64.dll` | `libssl.dylib` | `libssl.so` |
| `libffi` | `libffi-8.dll` | `libffi.dylib` | `libffi.so` |
| `zlib` | `zlib1.dll` | `libz.dylib` | `libz.so` |
| unknown `foo` | `foo.dll` | `libfoo.dylib` | `libfoo.so` |

Note Windows is the branch **without** the `lib` prefix — copying the Unix rule
gets you nothing.

**Search paths** are per-OS too:

- Windows: `PATH` → `System32`/`SysWOW64` → vcpkg's `installed/*/bin`
- macOS: `DYLD_LIBRARY_PATH` → `/opt/homebrew/lib` (Apple Silicon) →
  `/usr/local/lib` (Intel) → `/opt/local/lib` (MacPorts) → `/usr/lib`
- Linux: `LD_LIBRARY_PATH` → `/usr/local/lib`, `/usr/lib`, … → Debian-family
  multiarch dirs (`/usr/lib/x86_64-linux-gnu`; modern Debian moved everything
  there, so scanning only `/usr/lib` misses it) → versioned `.so.N` matched by prefix

**Install commands** are per-OS as well, and Linux is further split by distro
family (package names differ across apt / dnf / pacman / apk / zypper — the wrong
command is as good as none). When the distro can't be identified, all family
commands are listed rather than degrading to one (and never to the Windows one).

```
$ raku-pm install DB::SQLite
将安装 5 个发行版（自底向上，依赖优先）：
  · BitEnum:ver<0.5>
  · Concurrent::Stack:ver<1.3>
  · NativeLibs:ver<0.0.9>
  · DB:ver<0.5>
  · DB::SQLite:ver<0.7>

本地库依赖检查（Windows，raku-pm 不打包系统库）：
    ✓ sqlite3  已在 D:\raptor\sqlite3.dll
    → 全部就绪。
```

When something is missing (Linux example) the install **aborts immediately** instead of
only warning (otherwise it would blow up later at the test/load stage with a long internal backtrace):

```
本地库依赖检查（Linux/Unix，raku-pm 不打包系统库）：
    ✗ sqlite3  未找到 —— 本系统需要 libsqlite3.so / libsqlite3.so.0
                  安装：apt install libsqlite3-dev
⚠  Linux/Unix 上缺少 1 个本地库，放弃安装：sqlite3
   请先按上面的命令装好本地库，再重试安装。
   （`raku-pm native <名字>` 可单独查询；如确需跳过本检查可加 --no-native-check，但运行时加载这些库仍会失败）
```

Implemented in `RakuPM::NativeLib`, also queryable on its own:

```bash
raku-pm native sqlite3                        # is it on this machine?
raku-pm native ssl curl --paths               # several at once, --paths shows search paths
raku-pm native --installed                    # scan the lockfile for libs your dists declared
raku-pm native sqlite3 --os=linux --distro=ubuntu   # what another machine would need
```

That last one works because `os` / `distro` can be forced — which is also what
lets `t/native-lib.t` cover all three rule sets on a single machine.

### 4. Two more "not a Raku package" cases: external commands and per-platform deps

Beyond `:from<native>`, the ecosystem uses two more forms that must never be
looked up as Raku modules:

**`:from<bin>` / `:from<Perl5>` — external commands or another language**

`Doc::TypeGraph` depends on `dot:from<bin>` (graphviz), `Documentable` on
`node:from<bin>`, and `POSIX:from<Perl5>` is a Perl 5 module. raku-pm treats
them like native libs: stripped from the Raku dependency table at parse time,
looked up in `PATH` at install time, and merely reported when missing —
**installation is never blocked**:

```
外部命令依赖检查（raku-pm 不负责安装系统命令）：
    ✗ dot  未在 PATH 中找到
⚠  缺少 1 个外部命令：dot
   请先用系统包管理器装好（apt / brew / choco …）；Raku 代码照常会装好。
```

**Per-platform deps: `by-distro.name`**

zef lets a dependency be chosen by platform:

```json
"depends": [ { "name": { "by-distro.name": { "": "", "mswin32": "Win32::Registry" } } } ]
```

Meaning `Win32::Registry` is required only when `$*DISTRO.name` is `mswin32`;
other platforms take the fallback key `""`, i.e. nothing. The real-world sample
is `File::Which 1.0.4`. Without support for this syntax the whole Hash becomes a
"module name" (stringified as `by-distro.name\nmswin32 Win32::Registry`), so on
Linux/WSL every package depending on it dies with "module not found" —
`raku-pm install Digest::SHA1::Native` failed exactly this way
(LibraryMake → File::Which).

We now pick the key for the current platform (`$*DISTRO.name`, then `*`, then the
`""` fallback); a miss means **no dependency**. Do not invert this: a
platform-conditional dep means "other platforms don't need it", so installing
every branch would make Linux fetch `Win32::Registry` and fail just as hard.

**`{"any": [...]}`**: alternatives — external commands and native libs are
skipped, the first Raku module wins.

## Local directory layout

```
$RAKUPM_TARGET/                   default ~/.raku-pm
├── cache/                        ecosystem indexes + downloaded tarballs & unpack dirs
│   ├── index-360.zef.pm.json
│   └── dist/<dist>/<version>/
├── store/                        home of "downloaded" packages
│   └── <dist>/<version>/         multiple versions coexist
│       ├── META.json             raku-pm's own normalised metadata
│       ├── META6.json            Raku standard metadata (the only one CUR reads)
│       ├── lib/                  sources
│       ├── resources/            resources (native .so/.dll build output lives here)
│       ├── build.json            build-trace sidecar (since 0.44.0; not in the digest)
│       └── .digest               content digest (MD5, tamper detection)
├── site/                         ★ module search path: CompUnit::Repository::Installation
│   ├── precomp/                  precompilation, managed by Rakudo
│   └── dist/                     per-distribution metadata (multiple versions coexist)
├── installed.json                raku-pm's own installed ledger
└── raku-pm.lock                  lockfile
```

**Why two layers, store and site** (à la cargo's `registry/cache` + `src`):

- `store/` is the **cache** — one download, many deployments; reinstalling after an
  uninstall never touches the network again;
- `site/` is the **runtime**, handed to Raku's own
  `CompUnit::Repository::Installation` (the same thing zef installs into), which
  resolves multiple versions from metadata.

> Earlier versions used a flat `lib/*.rakumod` directory here. **That was wrong** —
> a flat directory carries no version metadata at all, so `use Foo:ver<1.1.0>`
> silently loads whatever is there. See the next section.

## Version management

- **Multiple versions coexist**: `store/` can hold both `JSON/1.0.0` and `JSON/2.0.0`;
  after installing into `site/`, **both are reachable via `use`** and you pick with `:ver<>`.
- **Pin a version**: `install JSON --version=1.0.0` (downgrades too).
- **Upgrade**: `upgrade JSON` moves to the highest version in the repositories.
  `upgrade` with no package name upgrades **all** installed packages
  (the `zef upgrade` / `apt upgrade` convention).
- **Move to a specific version**: `upgrade JSON --version=1.0.0`.
- **Downgrade caveat (important)**: Raku's `use JSON` *without* a version constraint
  **always loads the highest version** — that is Rakudo's CUR::Installation behaviour
  and raku-pm cannot change it. So installing an older version does **not** switch
  `use` over by default; it just adds another version alongside, and the command
  tells you so. To make the old version actually take effect, either run
  `upgrade JSON --version=1.0.0 --only` (removes the higher ones first), or write
  `use JSON:ver<1.0.0>` in your code.
- **Uninstall one version**: `uninstall JSON --version=1.0.0` drops just that version
  and keeps the rest; without `--version` it removes the whole package (all versions).
- **No implicit self-targeting**: `uninstall` never defaults to raku-pm itself —
  write `uninstall RakuPM` explicitly, so a missing argument can't delete your
  package manager.
- **Managing raku-pm itself**:
  - `self-upgrade [--from=<git-url>] [--dry]` — upgrade raku-pm itself.
    Unlike `upgrade RakuPM`, it does **not** depend on raku-pm being recorded in our
    own ledger (it's often zef-installed, outside our ledger), and it does **not**
    require RakuPM to be published to any ecosystem index (it isn't — looking it up
    in the repos would always fail). Source priority:
      1. `--from <url>`: pull source from the given git remote (overrides everything);
      2. if the running copy lives in a git checkout (dev/self-run) → `git pull` that
         repo + reinstall from local source;
      3. otherwise pull from the default upstream
         <https://gitee.com/skyter10086/raku-pm.git>.
    Requires Git on PATH. `--dry` resolves only, without actually replacing anything.
    Before upgrading it compares versions: if the local copy is already up to date
    (same version AND same git commit) it skips the download/install entirely; if the
    version matches but the git commit differs (upstream force-pushed / rewrote history,
    so content changed) it reinstalls anyway. `--force` skips all checks and reinstalls.
  - `self-remove [--dry]` — uninstall raku-pm itself, doing more than
    `uninstall RakuPM`: ① remove the distribution from CUR::Installation;
    ② delete `store/RakuPM/` (per-version source snapshots, usually the bulk of the
    size); ③ delete the `raku-pm` / `raku-pm.bat` wrappers under `target/bin/`;
    ④ drop the RakuPM entries from the ledger and lockfile. `--dry` only reports
    what would be deleted.
  - **Caveat**: if zef also installed raku-pm, that copy is outside our management —
    after `self-remove`, the `raku-pm` command may still exist (running zef's copy).
    Clean it up with `zef uninstall RakuPM`.
- **Coexistence ≠ conflict**: with no version given, `use` gets the highest one;
  with `:ver<>`, Rakudo matches exactly. "Highest" here means real `RakuPM::Version.cmp`
  — `0.13.0` > `0.9.2`. Sorting them as strings (the obvious `.sort`) puts
  `"0.13.0"` < `"0.9.2"` because `'1' < '9'`, and a freshly-installed `0.9.2` ends
  up as the active version over a later-installed `0.13.0`. `installed-versions`
  uses `RakuPM::Version.cmp` so the highest is always the highest.

## Multiple versions and `use Foo:ver<1.2.3>`

Raku supports `use Module:ver<1.2.3>`, but **having the files on disk is not
enough** — Raku has to know which version each copy is before it can match.

### Why a flat lib/ is wrong (and how quietly it's wrong)

If installing just means copying `*.rakumod` into a flat `target/lib/`, that
directory has **no version metadata whatsoever**. Raku's
`CompUnit::Repository::FileSystem` derives module names from file paths
(`lib/Foo/Bar.rakumod` → `Foo::Bar`) but cannot derive versions, so a `:ver<>`
constraint is satisfied unconditionally:

```
target/lib actually holds 2.0.0
> use MultiVer:ver<1.1.0>
我是 2.0.0          ← no error, just the wrong version
```

This is the worst kind of failure: **it doesn't error, it just gives you the
wrong thing.**

### The right way: CompUnit::Repository::Installation

It's what zef installs into (`site` / `home` / `vendor` are all such repositories).
It stores metadata per *distribution*, keeps multiple versions of the same module
side by side, and `use Foo:ver<1.1.0>` is resolved by Rakudo itself — which errors
out clearly when nothing matches. `raku-pm` now installs into `$RAKUPM_TARGET/site/`:

```raku
my $cur  = CompUnit::Repository::Installation.new(prefix => $target.add('site'));
my $dist = Distribution::Path.new($store-dir, :meta-file($store-dir.add('META6.json')));
$cur.install($dist, :force);       # :precompile defaults on; Rakudo handles precomp
```

And so:

```
$ raku-pm install Concurrent::Stack --version=1.1
$ raku-pm install Concurrent::Stack            # and 1.3

$ raku-pm installed
    Concurrent::Stack 1.1
  * Concurrent::Stack 1.3
（* = 不指定版本时 use 会拿到的那个）

$ raku -I"inst#$HOME/.raku-pm/site" -e 'use Concurrent::Stack:ver<1.1>; ...'
$ raku -I"inst#$HOME/.raku-pm/site" -e 'use Concurrent::Stack:ver<9.9>; ...'
===SORRY!=== Could not find Concurrent::Stack:ver<9.9> in: ...
```

### Two details that matter

**1. The `inst#` prefix is mandatory.** Without it, Rakudo treats `site/` as an
ordinary file-system repository and all the version metadata goes unread. Let
`raku-pm env` generate it for you:

```bash
$ raku-pm env
# bash / zsh / Git Bash：
export RAKULIB="inst#C:\Users\...\.raku-pm\site"
# PowerShell：
$env:RAKULIB = "inst#C:\Users\...\.raku-pm\site"
```

**2. The store needs an extra standard `META6.json`.** CUR::Installation reads
nothing else, and its `provides` is `module => relative path` — one thing more
than our own `META.json` carries. The wrinkle: `RakuPM::Distribution.provides`
only kept the *module names*; the paths were dropped while parsing the ecosystem
index. So at admission time we **scan `lib/` and reconstruct them**
(`Foo::Bar` → `lib/Foo/Bar.rakumod`, also `.pm6`; note `.rakudoc` is docs, not a
module, so it is excluded), using forward
slashes throughout (Windows backslashes make `Distribution::Path` build bogus
paths). Modules declared in `provides` with no file behind them are skipped —
including them would just make the install fail.

> Both directions now live in `RakuPM::Distribution`:
> `provides-with-paths` (module name → path) and `scan-provides`
> (scan `lib/` → module names). They used to be a private `Store` method
> (and only the first direction existed). After the move, the consumer side
> (admission writing `META6.json`) and the future producer side
> (`refresh` / `check` / `dist`) share one implementation.

### Coexisting with zef: two versions of the same module

zef and raku-pm install into separate places (zef into `~/.raku` and rakudo's
`site/`; raku-pm into `$RAKUPM_TARGET/site/`). Raku's multi-version design
means they **coexist naturally without overwriting each other** — two versions
of the same module can live side by side, picked precisely with `:ver<>`.

The repository chain order (measured):

```
entries in RAKULIB (inst#<target>/site ← raku-pm's packages live here)
  → ~/.raku                (zef home)
  → rakudo's site / vendor / core
```

So with `RAKULIB` exported (`raku-pm env` generates it), a script sees:

| how you write it | what loads |
| --- | --- |
| `use Foo;` | **the copy raku-pm installed** (RAKULIB comes first, first hit on the chain) |
| `use Foo:ver<0.1.0>;` | zef's 0.1.0 (not in raku-pm's site, so the chain falls through) |

Without `RAKULIB` raku-pm's packages are invisible and everything goes through
zef as before.

To diagnose, `raku-pm version Foo` lists the versions installed by *both*
managers and marks the "active" one — what `use Foo` actually loads when no
version is specified.

**The direct tool: `raku-pm which` (0.48.0).** "First hit on the chain wins"
sounds simple, but your machine usually has **more than two repositories** —
this one has three, measured:

| repo | path | distributions (measured) |
| --- | --- | --- |
| home | `~/.raku` | 69 |
| rakudo's site (zef's) | `<rakudo>/share/perl6/site` | 113 |
| raku-pm's site | `$RAKUPM_TARGET/site` | 12 |

**24 distributions exist in more than one repository** (and `HTTP::Tiny`,
`JSON::Fast`, `MIME::Base64` even differ in version). There's also a
home-beats-site effect: without `RAKULIB`, `use JSON::Fast` resolves to home's
0.20.1, not site's 0.19.

So don't estimate — ask:

```bash
raku-pm which JSON::Fast     # where this module actually loads from, and which version; lists shadowed copies
raku-pm which                # cross-repo conflict overview (which packages live in several repos, at what versions)
```

`which` takes a **module name** (e.g. `JSON::Fast`), not a distribution name.
Without an argument it lists all conflicts by repository-chain index — lower
index wins.

One thing that's easy to conflate: **package name collisions and command name
collisions are different problems**. The above is the former (one module in
several repositories). The latter is having multiple `raku-pm` executables on
`PATH`: Windows resolves via `PATHEXT`, where `.EXE` outranks `.BAT`, so a
leftover `<rakudo>/site/bin/raku-pm.exe` from the zef era **shadows** the
bash/`.bat` wrapper raku-pm writes — the symptom being "the upgrade succeeded
but `raku-pm version` still reports the old version". Since 0.48.0 install and
upgrade run an **entry check**: it computes which file would actually be
executed and, if it isn't one raku-pm wrote, renames it to `<name>.zef-old`
(reversible) and says so. `raku-pm env` also lists the candidates in **system
resolution order** and marks the one that really runs.

**Design note: why there is no separate "local package index".** Three layers,
each with a job:

1. `installed.json` (the ledger) — the local index of installed packages:
   name, all versions, provides, digest, and the **source directory**
   (self-installs and git clones record where they came from). Dependency
   resolution queries it (O(1)); `installed` / `version` display it;
2. `site/` is itself a CUR::Installation — Rakudo maintains an incremental
   index there (`short/` + `dist/`), and `use` resolution uses it directly;
   no scanning needed;
3. `store/` — the source cache; any installed package's full source can be
   retrieved from it (reinstalls never re-download).

"Walk the directories every time" is neither necessary nor sufficient:
scanning only tells you what's *in a directory*, while dependency resolution
needs to know *what is installed and whether versions satisfy* — that is the
ledger's job. There is additionally an explicit `local:` repository (a
`RAKUPM_REPO` directory laid out as `repo/<name>/META6.json`) for the
"a bunch of local packages as a repo" scenario, scanned on demand.

**Ledger self-heal.** `site/` and `installed.json` are kept in sync by two
triggers: `raku-pm installed` runs a reconcile pass over the chain on entry,
and the install-chain skip branch adopts any pre-existing own-site dist that
is missing from the ledger before saying "already installed". Both make
self-installed packages show up in `installed` even when the original record
write was missed (e.g. interrupted installs, ledger written by old code).

## Lockfile

`raku-pm.lock` records exact versions + content digests:

```json
{
  "version": 1,
  "entries": [
    { "name": "JSON", "version": "2.0.0", "auth": "demo:raku",
      "digest": "d47078e2...", "depends": [] }
  ]
}
```

- A normal `install` **updates** the lock automatically;
- `--locked` turns on **strict mode**: any mismatch aborts. Good for CI.

### Committable lockfile (0.54.0)

The lockfile is written to **`raku-pm.lock` in the current working directory** by
default (Cargo.lock-style), so it can be committed alongside the project for
reproducible installs ("same versions on a different machine or a later date"):

```bash
cd my-project
raku-pm install JSON            # pins exact versions into ./raku-pm.lock
git add -f raku-pm.lock         # commit it (-f: .gitignore ignores raku-pm.lock by default)
# teammate, after cloning:
raku-pm install --locked        # strictly reuses locked versions; missing/drifted lock aborts
```

- The lock describes the **project's dependency closure** and is independent of the
  install location (`--target`): even if packages go into a separate prefix like
  `.raku-env`, the lock stays in the project root — you commit the lock, not the prefix.
- `--lock-file=<path>` relocates the lock anywhere (CI often pins it to a fixed repo
  path). `install` / `reinstall` / `self-upgrade` / `lock` all accept it.
- `raku-pm lock` shows the current lock contents.
- Note: `.gitignore` ignores `raku-pm.lock` by default (to avoid dev leftovers); use
  `git add -f`, or add `!raku-pm.lock` to your project's `.gitignore` to commit it.

## Concurrency: a cross-process file lock

One install is a long chain of writes — read `raku-pm.lock`, resolve, write to the
store, admit into `site`, write the lockfile back. Two raku-pm processes running at
once step on each other:

- both writing the same version into the store → half a package, digest mismatch,
  `verify` fails forever after;
- both writing `raku-pm.lock` → the later write wipes the earlier one wholesale;
- both promoting bin wrappers → a wrapper pointing at a path that isn't finished yet.

So every **write command** (`install` / `uninstall` / `upgrade` / `fetch` /
`self-upgrade` / `repos add|remove|update`) takes a cross-process file lock first,
and any other raku-pm queues up:

```
$ raku-pm install Foo          # while another terminal installs something else
⏳ 另一个 raku-pm 正在写入 /home/zby/.raku-pm，等待它结束…
```

Details (all in `RakuPM::FileLock`):

- **flock, not "lock file exists"**: when a process is killed, Ctrl+C'd, or the
  machine restarts, the OS reclaims the lock — no stale lock to clean by hand. The
  lock file is `target/.raku-pm.run.lock`; it holds no state. Who/what/when lives
  in a sidecar `.owner` file instead, because Windows' LockFileEx is a **mandatory**
  lock — while it's held, even reading the locked file is refused.
- **Timeout, not an infinite wait**: 600s by default (`RAKUPM_LOCK_TIMEOUT`); on
  timeout it fails loudly and says who is holding the lock.
- **Re-entrant within one process**: `install` calls `install`/`upgrade` internally,
  so a reference count is kept — only the outermost release really unlocks,
  otherwise a nested release would hand the lock away too early.
- **A "token" is handed to child processes**: `Build.pm` calling `raku-pm install X`
  is common, and such children must not wait on the lock their own parent holds
  (self-deadlock). So on acquiring the lock we mint a random token (written to a
  `.token` sidecar next to the lockfile, plus the `RAKUPM_LOCK_TOKEN` env var); a
  child is let through only if **both** the on-disk token matches **and** the lock is
  *currently* held. The token dies with the lock — once the parent releases, a
  late-arriving child queues like everyone else, and a raku-pm started by hand in
  another terminal has no token at all.
  (Before 0.44.0 this was "broadcast `RAKUPM_NO_LOCK=1` while holding" — i.e. **open
  the door for everyone**: any process inheriting that variable got a free pass,
  including test suites run under the lock, whose assertions then held trivially.)
- **Escape hatch**: `--no-lock` or `RAKUPM_NO_LOCK=1` skips the lock entirely —
  concurrent writes corrupt the store and lockfile, so only use it when you're sure
  nothing else is running. This is an **explicit user** bypass, distinct from the
  child-process token above: it validates nothing, it just takes effect.

One more from the same family: the ecosystem index cache (~10MB) used to be written
with `$cache.spurt($text)`, so two refreshes at once could interleave into a half
JSON file — and the victim is the **next** command, long after the evidence is gone.
It now writes a temp file and `rename`s it into place (atomic within a filesystem),
so readers only ever see the old file or the new one.

## Concurrent tests (0.38.0)

When installing, the `t/` tests run **concurrently by default**: each test file in its
own `raku` subprocess (process-isolated, but not sandboxed), with a concurrency of
`auto = min(CPU cores, number of test files, 8)`. Concurrency only speeds things up —
it never changes an individual test's result.

```
$ raku-pm install Foo
  · Running tests: Foo 0.1.0 (3 files, 3 concurrent)
    ✓ 01-basic.rakutest
    ✗ 02-race.rakutest
    | Failed test 'concurrent push' at …/02-race.rakutest line 12
    ↻ Re-verifying 1 failed case serially once (timing-sensitive cases may fail intermittently)
    ✓ 02-race.rakutest (passed re-verify — this case is just flaky)
```

Key points (locked-in defaults as of 0.38.3):

- **① Concurrency defaults to `auto`**: `auto = min(CPU cores, number of test files, 8)`
  (the cap of 8 prevents saturating the machine); `--test-jobs=N` (`1` = fully serial)
  or `RAKUPM_TEST_JOBS` override it.
- **② Log location defaults to the install target**: full output goes to
  `<target>/log/<dist-name>/<version>/<test-file>.log` (`<target>` defaults to
  `~/.raku-pm`); **reinstall overwrites, no retention** (naturally isolated per
  dist/version/file). Set `RAKUPM_TEST_LOG_DIR=<dir>` to relocate the log root to a
  global spot (e.g. `~/.raku-pm`) for cross-target inspection.
- **③ Only the first failure line prints to the terminal**; full output stays in the
  log file above, keeping the terminal clean for later inspection.
- **④ Timeout defaults to 300s**: `--test-timeout=N` or `RAKUPM_TEST_TIMEOUT` caps each
  test file; on timeout the subprocess is `kill`ed and the file counts as failed (still
  goes through the serial re-verify below).
- **Concurrent failures are auto re-verified serially once**: timing-sensitive cases
  (e.g. `stress.rakutest`) fail intermittently; a re-verify pass means it's a flake
  and won't abort the install on a one-off probability.
- **Concurrency**: `--test-jobs=N` sets the parallelism (`1` = fully serial, same as
  old behaviour); env var `RAKUPM_TEST_JOBS` works the same. A handful of dists fail
  intermittently from "concurrent temp-file / port contention" — drop to
  `--test-jobs=1` to avoid it.
- The **known-platform-bug soft-pass** (`Log::Async`'s `t/12-context.rakutest` on
  Windows, etc.) and **missing-compiler-tool** hint are unchanged and still apply.

## Cache cleanup: `raku-pm clean`

The store only ever grows — every self-upgrade leaves a snapshot, upgrades leave
old versions behind, uninstalled packages leave their store entries, and
downloaded/unpacked tarballs pile up in `cache/dist/`. Measured on a machine
that had been in use for a while: **store 193M (a single package, RakuPM, held
30 versions), `cache/dist` 110M** — while only the newest copy was actually
installed.

```bash
raku-pm clean                 # dry run: list what could be reclaimed (deletes nothing)
raku-pm clean --yes           # actually delete
raku-pm clean --all --yes     # also reclaim index cache and git clone cache
raku-pm clean --older-than=30 # only entries untouched for 30 days
raku-pm clean --name=RakuPM   # only look at one distribution
```

Four categories are reclaimed by default:

| Category | What it is | Effect of deleting |
| --- | --- | --- |
| Old version snapshots | unreferenced historical versions in the store | reinstall would re-download / re-admit |
| Interrupted admissions | `store/<name>/<ver>/` without `META.json` | cleanup value only |
| Precompiled artifacts | `.precomp` inside store entries | Rakudo rebuilds on demand |
| Download cache | tarballs + unpacked trees under `cache/dist/` | re-downloaded next time |

`--all` adds two more (rebuilding them costs a download/clone, so they are kept
by default): the `cache/index-*.json` index caches and the `git-cache/` clones.

**The safety boundary is the only thing that matters here:** only versions that
are referenced nowhere are deleted. Three sources are protected —

1. versions recorded in the `installed.json` ledger (all entries of `versions`);
2. versions actually installed in our own `site/` (CUR::Installation) — the
   ledger may have gaps, disk wins;
3. versions pinned by `raku-pm.lock` — a `--locked` install would reuse them.

Nothing inside `site/` is touched (it is a separate copy from the store); the
worst outcome of deleting a store entry is a re-download on the next install.
One more guardrail: only paths inside `$RAKUPM_TARGET` are ever deleted.

Deleting files is irreversible, so **the default is a dry run**. Deletions run
item by item; one busy entry (common on Windows) does not abort the round —
failures are summarized at the end.

## Starting over: `raku-pm flush`

`clean` is **protective** reclamation (every rule says what must NOT be deleted). To
nuke and reinstall, use `flush`: it wipes everything raku-pm installed in the current
prefix — **including its own entry points**.

```bash
raku-pm flush          # dry run: lists what would go (deletes nothing by default)
raku-pm flush --yes    # actually delete
```

Removed: inside the prefix, `store/` `site/` `git-cache/` `cache/` `log/`
`generations/` `stage/` `bin/` `installed.json` `raku-pm.lock`; plus the **self-installed
entry points outside** the prefix (`raku-pm` / `.bat` / `.ps1` under
`<rakudo>/share/perl6/site/bin`).

**Two guardrails** (for a delete-everything command, the guardrails matter more than
the feature):

1. The directory must **look like a raku-pm prefix** (`store/`, `site/` or
   `installed.json` present) and must **not be the home directory itself** nor a
   filesystem root — otherwise it refuses to run. This is what catches a mistyped
   `--target` / `RAKUPM_TARGET`.
2. Only **recognised entry names** are deleted; everything else in the prefix is left
   alone (and listed for you). So a prefix sharing a directory with other files
   cannot cause collateral damage.

**It never touches other tools**: a zef-installed RakuPM does not live in this prefix
(clean it with `zef uninstall RakuPM`), and `<name>.exe.zef-old` (the only backup of
zef's entry point) is only reported, never deleted.

⚠ **The entry points go too, so after a `flush` there is no `raku-pm` command left.**
To bring it back:

```bash
zef install <path-to-raku-pm-repo>                 # zef installs it and writes the entry
raku <repo>/bin/raku-pm.raku install .             # or use the repo script; it writes the entry itself
```

How the three related commands divide up: `clean` = what can be safely reclaimed;
`self-remove` = remove raku-pm itself only; **`flush` = wipe everything, start over**.
They are deliberately kept separate rather than merged — so nobody fires off `flush`
thinking it is an upgraded `clean`.

## Mapping onto zef

| raku-pm component | zef equivalent | role |
|---|---|---|
| `RakuPM::Distribution` | `META6.json` + `Zef::Distribution` | distribution metadata |
| `RakuPM::Repository` (role) | `Zef::Repository` | package-source abstraction |
| `RakuPM::Repository::Local` | `Zef::Repository::LocalCache` | local repository |
| `RakuPM::Repository::Ecosystem` | `Zef::Repository::Ecosystems` | remote ecosystem |
| `RakuPM::Resolver` | `find-candidates` + `find-prereq-candidates` | dependency resolution |
| `RakuPM::Installer` | `Zef::Service::InstallRakuDistribution` | installation |
| `RakuPM::Client` | `Zef::Client` | orchestration |

## Core design ideas

### 1. A distribution *is* a metadata file

Every package is a directory with a `META6.json` at its root:

```json
{
  "name": "HTTP-Client",
  "version": "1.2.0",
  "auth": "demo:raku",
  "provides": ["HTTP::Client"],
  "depends": { "JSON": ">= 1.0.0" }
}
```

The key insight: `provides` (which modules it offers) and `name` (the
distribution's name) are **two different concepts**. One distribution
`HTTP-Client` may provide several modules, and module names use `::`, not `-`.

### 2. Repositories are a pluggable role

`RakuPM::Repository` is a role; implement these and you have a new package source:

```raku
method find-providers(Str $module --> List)     # who can provide this module
method all-distributions(--> List)              # every package
method available-versions(Str $name --> List)   # every version of a package
method fetch-distribution(Str $name, Str $version)  # materialise the metadata
method source-dir-for(Str $name, Str $version)  # source dir (local repos only)
```

That's a simplified take on zef's "plug in a new service backend by editing
config.json".

Note `source-dir-for`: **the client must not guess a repository's internal
layout**. Directory names and distribution names can differ (directory `JSON2/`
may hold distribution `JSON` 2.0.0), so locating sources has to stay inside the
repository.

### 3. Resolution is recursion + topological sort

- **Recursive resolution**: DFS from the target module over all dependencies.
- **Conflict detection**: when the same module is required with different
  constraints, check compatibility.
- **Cycle handling**: mutually dependent distributions really do exist in the
  ecosystem data, so a cycle is no longer fatal. We note it, warn, and append
  whatever the topological sort can't order at the end (never silently dropping
  packages).
- **Topological sort** (Kahn's algorithm): dependencies are installed before their
  dependents.
- **Constraint semantics**: `>=`/`>`/`<=`/`<` are ranges; `=` and `==` are
  **exact matches**; comma-joined constraints are AND; `*` or empty means any.
- **How to write them in a request string** (same for `install` / `search` /
  `installed` / `store`): `Foo:ver<>=1.0>` (≥), `Foo:ver<>1.0>` (>),
  `Foo:ver<<=1.0>` (≤), `Foo:ver<<1.0>` (<), `Foo:ver<>=1.0, <2.0>` (range).
  `>=` also has the equivalent suffix form `Foo:ver<1.0+>` (at-least).
  Note the trailing `>` is the phaser's **closing bracket**, not part of the
  constraint itself.

### 4. Installing a scripting language = handing sources to Raku's repo machinery

For Raku/Python/Perl, "installing" is fundamentally about putting sources on the
module search path. But the version-aware step can't be skipped: `raku-pm` takes a
version out of `store/`, hands it to `CompUnit::Repository::Installation`, which
writes it into `site/`; `installed.json` records which versions were installed
(see "Multiple versions and `use Foo:ver<1.2.3>`").

### 5. Content digests (borrowing nix's content addressing)

Every package admitted to the store gets an MD5 digest over `META.json` +
`META6.json` + every file under `lib/`:

- content changes → digest changes → tampering is detectable;
- `verify` checks in bulk, and `install` verifies first, refusing to proceed
  otherwise.

Same lineage as nix's `/nix/store/<hash>-name`, simplified to *verification*
rather than *addressing*.

## Quick start

```bash
export RAKUPM_REPO=repo          # repository directory
export RAKUPM_TARGET=~/.raku-pm  # install root (store/ + site/ + lockfile)
```

### Installing the distribution in the current directory (`install .`)

The counterpart of `zef install .`:

```bash
raku-pm install .                      # the current directory
raku-pm install ./some-dist            # a subdirectory
raku-pm install /abs/path/to/dist      # an absolute path
```

It reads `META6.json` out of the directory to identify the
distribution, then **resolves dependencies recursively → installs them
bottom-up → installs this package last**. No `META6.json` in the
directory is a hard error.

> **Don't substitute `RAKUPM_REPO=<dist root>` for this.** The Local repository
> is laid out as "one repo directory holding several distribution
> subdirectories" (`repo/DistA/META6.json`) and **only scans subdirectories** —
> a distribution's `META6.json` sits at its own root and is never seen.

It shares one code path with git installs (`!install-local-dist`): in both cases
the target lives outside any repository, so the Resolver cannot see it and we
append it to the end of the dependency chain ourselves. Only the origin of the
source directory differs (clone directory vs local directory).

### Pinning a version (zef-compatible syntax)

Install specs accept zef's phaser syntax. Parsing lives in a standalone
lightweight module, `RakuPM::Spec` (`Distribution.parse-spec` remains as a
delegate) — extracted because this syntax is no longer install-only:
search / installed / store / version / fetch understand it too, and the query
paths shouldn't have to drag in the whole Distribution module graph just to
parse a spec string. It is the exact inverse of `identity()`:

| Spelling | Meaning |
| --- | --- |
| `Foo:ver<1.2.3>` | **exactly** 1.2.3 |
| `Foo@1.2.3` | `@` shorthand, same as above |
| `Foo --version=1.2.3` | the traditional spelling |
| `Foo:ver<1.2+>` | at least 1.2 (zef's `+` suffix) — highest matching version |
| `Foo:ver<1.2.3>:auth<zef:someone>` | version + author |
| `Foo:ver<1.2.3>:auth<zef:x>:api<1>` | version + author + api |

Precedence: **`--version` > `:ver<>` in the spec > the positional constraint**.

Two things worth knowing:

- `:auth<>` **actually filters** — it isn't parsed and then ignored. A mismatched
  auth is a hard error, never a silent substitution. That matters more than it
  sounds: packages do change hands upstream. `Concurrent::Stack` 1.1 is
  `cpan:JNTHN` while 1.3 is `zef:raku-community-modules`.
- The `::` in a module name is never mistaken for a phaser (a phaser must carry
  `<...>`).

This syntax is not install-only — the query/source commands accept it too:

| Command | Effect |
| --- | --- |
| `search 'Foo:ver<1.2+>'` | filters both repo rows and locally installed dists; ties resolve to the highest version **among those satisfying the constraint** — a package whose newest release fails the constraint but whose older one passes is still found |
| `installed 'Foo:ver<1.0>'` | only versions satisfying the constraint; none match → an explicit "not installed (no version satisfies…)" message instead of silent empty output |
| `installed 'Foo:auth<zef:x>'` | additionally filter by author (applies to repo rows and ledger entries) |
| `store 'Foo@1.0'` | only cached versions matching the constraint, full paths included |
| `version 'Foo:ver<1.0>'` | filters installed versions (the active marker still follows the globally active version) |
| `fetch 'Foo:ver<1.2+>'` | picks the source version by constraint (`--version` stays exact-match, same precedence as install) |

> **`<>` is a shell redirection operator.** How to write it per platform:
> - **bash / zsh**: quote the whole string, e.g. `search 'Foo:ver<1.2+>'`.
> - **Windows cmd**: *quoting is not enough* — `raku-pm.bat` ends in `raku ... %*`,
>   and cmd re-parses `%*` while the quotes have already been stripped before the
>   batch file sees them, so `search "Foo:ver<1.2.0>"` still fails with
>   "The syntax of the command is incorrect." Use the bracket-free `@` form
>   instead — exactly equivalent to `:ver<>` and safe in every shell:
>   ```bat
>   raku-pm search Foo@1.2+
>   raku-pm installed Foo@1.0
>   ```

If the `ver` part is not a valid constraint (e.g. the `bar` in `search foo@bar`),
the whole input falls back to a plain keyword — identical to the old behavior.
A broken constraint must never silently filter out every version.

Installing an old version needs REA mounted — the zef index only carries current
versions:

```bash
raku -Ilib bin/raku-pm.raku repos add rea
raku -Ilib bin/raku-pm.raku install 'Concurrent::Stack:ver<1.1>'
将安装 1 个发行版（自底向上，依赖优先）：
  · Concurrent::Stack:ver<1.1>:auth<cpan:JNTHN>
```

### Installing

```bash
# install a real-world package and its deps from the default ecosystem (https://360.zef.pm)
raku -Ilib bin/raku-pm.raku install File::Temp

# install a module and its deps (highest version matching the constraint)
raku -Ilib bin/raku-pm.raku install Web::App

# pin an exact version (this is also how you downgrade) — three equivalent spellings
raku -Ilib bin/raku-pm.raku install 'Concurrent::Stack:ver<1.1>'
raku -Ilib bin/raku-pm.raku install 'Concurrent::Stack@1.1'
raku -Ilib bin/raku-pm.raku install Concurrent::Stack --version=1.1

# resolve only, don't touch disk
raku -Ilib bin/raku-pm.raku install Web::App --dry

# skip t/ tests (some packages don't pass on Windows)
raku -Ilib bin/raku-pm.raku install File::Temp --no-test

# strict mode: abort if the lockfile disagrees with the resolution (CI)
raku -Ilib bin/raku-pm.raku install Web::App --locked
```

Afterwards, put `inst#<target>/site` on the module search path (`raku-pm env`
prints exactly that string):

```bash
export RAKULIB="inst#$HOME/.raku-pm/site"
raku -e 'use File::Temp; say tempfile'

# pick an exact version (requires having installed that version with --version)
raku -e 'use File::Temp:ver<0.0.10>; say tempfile'
```

### Querying

```bash
raku -Ilib bin/raku-pm.raku list           # packages installable from the repos
raku -Ilib bin/raku-pm.raku search Temp    # searches repo indexes AND locally installed dists
                                           # ([brackets] = which repo; installed-only dists
                                           #  are tagged with the literal label "[已装]")
raku -Ilib bin/raku-pm.raku search 'JSON::Fast:ver<1.0+>'  # queries accept install specs: filter by version
raku -Ilib bin/raku-pm.raku repos          # list configured repos
raku -Ilib bin/raku-pm.raku installed      # installed packages and versions
raku -Ilib bin/raku-pm.raku installed Foo  # just Foo's versions (* = active)
raku -Ilib bin/raku-pm.raku installed Web::App  # module name accepted (exact): finds the Web-App dist
raku -Ilib bin/raku-pm.raku installed 'Foo:ver<1.0>'  # only versions matching the constraint; :auth<> too
raku -Ilib bin/raku-pm.raku store          # local store (* active; each version + full cache path)
raku -Ilib bin/raku-pm.raku store Foo      # just Foo's cached versions and their full paths
raku -Ilib bin/raku-pm.raku store Web::App # module name accepted (exact), same as installed
raku -Ilib bin/raku-pm.raku store 'Foo@1.0'   # @ shorthand likewise; filter cached versions
raku -Ilib bin/raku-pm.raku version 'Foo:ver<1.0>'  # filter installed versions by the constraint
raku -Ilib bin/raku-pm.raku which JSON::Fast # where this module actually loads from, and which version (lists shadowed copies)
raku -Ilib bin/raku-pm.raku which            # cross-repo conflict overview: distributions installed in several repos
raku -Ilib bin/raku-pm.raku lock           # lockfile contents
raku -Ilib bin/raku-pm.raku verify         # check installed packages for tampering
raku -Ilib bin/raku-pm.raku native sqlite3 # is a system library present?
raku -Ilib bin/raku-pm.raku env            # how to set RAKULIB
```

> **One matching rule, shared by search / store / installed / install**
> (`RakuPM::Repository::Matching`, a repository-layer role; both
> `RakuPM::Repository` and `RakuPM::Client::Reporter` `does` it, so one edit
> keeps all four in sync). A keyword matches only the **dist name + provided
> module names** — description is *not* scanned, because descriptions often say
> "provides method xxx", which would drag method names into the results
> (that is why `search method` used to return a pile of packages).
> - `search`: fuzzy match + relevance ranking (name exact < name prefix <
>   name substring < module exact < module prefix < module substring);
> - `store` / `installed`: **exact** match (exact dist name or exact module
>   name, so `installed Web::App` finds the dist `Web-App`, while
>   `installed Web` does not over-match);
> - `install`: indexed exact module-name lookup (`find-providers`, i.e. the
>   "module exact" tier above).
>
> The rule is a pure function (it only takes name / module names / keyword),
> so `t/match.t` tests it **with no repo and no HTTP stub**.

### Repository management

```bash
raku -Ilib bin/raku-pm.raku repos add rea      # add the ecosystem archive (alias)
raku -Ilib bin/raku-pm.raku repos add https://example.com/eco.json
raku -Ilib bin/raku-pm.raku repos remove rea
raku -Ilib bin/raku-pm.raku repos update       # force-refresh all index caches (like `zef update`)
raku -Ilib bin/raku-pm.raku repos update rea   # refresh only rea
```

### Maintenance

```bash
raku -Ilib bin/raku-pm.raku upgrade JSON    # upgrade to latest
raku -Ilib bin/raku-pm.raku uninstall JSON  # uninstall
```

Sample output for `install Web::App`:

```
将安装 3 个发行版：
  · JSON:ver<2.0.0>:auth<demo:raku>
  · HTTP-Client:ver<1.2.0>:auth<demo:raku>
  · Web-App:ver<2.0.0>:auth<demo:raku>
==> 存入存储：JSON 2.0.0 (d47078e2)
==> 存入存储：HTTP-Client 1.2.0 (5732165b)
==> 存入存储：Web-App 2.0.0 (167f481e)
==> 已激活 JSON 2.0.0
==> 已激活 HTTP-Client 1.2.0
==> 已激活 Web-App 2.0.0
✓ 完成。锁文件已更新：./_demo/raku-pm.lock
```

Installing a real package from the ecosystem (download + test stages):

```
将安装 2 个发行版（自底向上，依赖优先）：
  · File::Directory::Tree:ver<0.2>:auth<zef:raku-community-modules>
  · File::Temp:ver<0.0.12>:auth<zef:raku-community-modules>
==> 下载源码包 [zef]：https://360.zef.pm/F/IL/FILE_DIRECTORY_TREE/8f155b8a....tar.gz
==> 存入存储：File::Directory::Tree 0.2 (24be1140)
  · 运行测试：File::Directory::Tree 0.2
    ✓ 01-basic.rakutest
==> 已激活 File::Directory::Tree 0.2
==> 下载源码包 [zef]：https://360.zef.pm/F/IL/FILE_TEMP/9e97bc86....tar.gz
==> 存入存储：File::Temp 0.0.12 (3ad733c0)
  · 运行测试：File::Temp 0.0.12
    ✓ 01-basic.rakutest
    ✓ 02-gc.rakutest
    ✓ 03-tempfile.rakutest
==> 已激活 File::Temp 0.0.12
✓ 完成。
```

Installing a package that only exists in REA (`ADT`, algebraic data types):

```
$ raku -Ilib bin/raku-pm.raku install ADT
在所有已配置的仓库里都找不到模块 'ADT'。
  提示：· 用 `raku-pm repos add rea` 加上 Raku 生态存档（收录更全，含历史版本）；

$ raku -Ilib bin/raku-pm.raku repos add rea
已添加仓库 'rea' → https://raw.githubusercontent.com/Raku/REA/main/META.json（优先级 #1）

$ raku -Ilib bin/raku-pm.raku install ADT
==> 拉取生态索引 [rea]：https://raw.githubusercontent.com/Raku/REA/main/META.json
将安装 1 个发行版（自底向上，依赖优先）：
  · ADT:ver<0.5>:auth<github:timo>
==> 下载源码包 [rea]：https://raw.githubusercontent.com/raku/REA/main/archive/A/ADT/...
==> 存入存储：ADT 0.5 (0cd38e3d)
  · 运行测试：ADT 0.5
    ✓ 01-tree.t
    ✓ 02-EXPORT.t
    ✓ 03-positional.t
    ✓ 04-whitespace.t
==> 已激活 ADT 0.5
✓ 完成。
```

## Producer side (authoring)

Every section above is the **consumer side** — "install what, and where". The
other half of the lifecycle is the **producer side**: acting on **the
distribution directory you are working on**, maintaining its metadata. raku-pm
ships these producer commands itself:

- `raku-pm new <module>` — scaffold a brand-new distribution (see below)
- `raku-pm refresh` — rebuild META6.json's `provides` from disk
- `raku-pm check` — pre-flight check before publishing (the gate below)
- `raku-pm dist [path]` — package the sdist (required before publishing, below)
- `raku-pm bump [path]` — version orchestration (below; bump version + write `Changes`)
- `raku-pm publish [path]` — deploy to a local directory repo (see below; requires `dist` first)

Login / publishing: deploying to a **local directory repo** (`publish`) is
implemented. M2 ships producer-side credential management (`login`) plus
`publish --remote --dry` (build the request + preview); the real multipart PUT
upload lands in M3 (needs `RakuPM::Net` to grow an upload capability). Today the
actual upload can still be done with `fez`.

### Scaffold: raku-pm new

`new` is the producer-side starting point: it generates a **brand-new**
distribution directory at the current location. Output:

- `META6.json` — name/version/auth/api/provides/depends/test-depends/bin, all set
  (version defaults to `0.1.0`; auth defaults to `RAKUPM_AUTHOR_AUTH` or `gitee:skyter10086`)
- `lib/<module>.rakumod` — main module stub (`unit module` + an `our sub hello` smoke)
- `t/01-basic.rakutest` — `use-ok` smoke test
- `Changes` — initial version header
- `.gitignore` — ignores `.precomp`
- `README.md` — stub (only with `--with-readme`)
- `bin/<x>.raku` — executable (only with `--bin=<x>`); META6's `bin` lists it too

Directory name defaults to the module name with `::` → `-` (mi6 convention);
`--into=<path>` overrides it (`.` = current directory). If the target exists and
is non-empty and `--force` is not given, it errors out — never silently clobbers
your files.

```bash
raku-pm new Foo::Bar                                   # create Foo-Bar/
raku-pm new Foo::Bar --into=MyProj                     # custom dir name
raku-pm new Foo::Bar --with-readme --bin=foo --auth=github:me --version=0.2.0
raku-pm new Foo::Bar --dry                             # preview only
```

`refresh` solves a frequent and nasty problem: after you add a new module under
`lib/`, or rename one, the `provides` in `META6.json` no longer matches disk.
Keeping it by hand is easy to get wrong — and when `provides` is wrong, **other
people's installs cannot `use` the module** (while everything looks fine
locally).

```bash
raku-pm refresh              # rebuild provides for the current directory from disk
raku-pm refresh ./some-dist  # target a specific directory
raku-pm refresh --dry        # preview the changes only; write nothing
```

Example output:

```
==> 重建 META6.json 的 provides：/path/to/Web-App
    磁盘 lib/ 下扫到 3 个模块
  · 加入（磁盘上有、声明里没有）：
      + Web-App
      + Web::Legacy
      + Web::Router
  · 剔除（声明里有、磁盘上没有，写了也装不上）：
      - Web::Ghost
  ✓ 已更新 /path/to/Web-App/META6.json
```

Deliberately conservative scope — **only what disk can uniquely determine**:

| Field | What `refresh` does |
| --- | --- |
| `provides` | **Fully rebuilt**: scan `lib/` → module names → relative paths (`.rakumod`/`.pm6` both recognised; `.rakudoc` is not a module) |
| `resources` / `bin` | **Untouched.** Resources are managed by explicit declaration (mi6 likewise leaves them to `fez resource`); `bin` is a path array that disk cannot uniquely determine |
| Everything else | Preserved verbatim (`name` / `version` / `auth` / `depends` / `tags` / `source-url` …) |
| When nothing changed | **No file write** (no gratuitous mtime churn) |

It is not in the `RakuPM::Client` tree, and it **takes no write lock and never
touches the install target** — it only reads the directory you point it at.
That is why the CLI dispatches it *before* constructing `Client`: changing one
`META6.json` should not drag in the target / store / index cache.

### Pre-flight check before publishing: raku-pm check

`check` is the **gate before publishing**: before actually connecting to the
server to upload, it runs every hard error the client can determine — equivalent
to `fez review` / the meta validation `mi6 release` does, but more thorough. By
default it is **local-only, instant, and offline**; add `--remote` to also hit the
network and check "is this version already published".

Checks:

- **META6.json valid**: exists and is a valid JSON object
- **name**: present and a valid module name (`Foo` / `Foo::Bar`)
- **version**: present and **≠ `*`** (`*` is the "any version" placeholder; not publishable)
- **auth**: present and matches `RAKUPM_AUTHOR_AUTH` (auth must equal the uploader
  account or the server rejects it; the client can only pre-check, not replace the
  server. With `RAKUPM_AUTHOR_AUTH` unset it only warns; the server enforces it)
- **provides matches disk `lib/`**: declared-but-missing-on-disk → **error** (won't install);
  on-disk-but-undeclared → **warning** (run `raku-pm refresh` first)
- **bin**: every listed script file must exist
- **license / description (not TODO) / authors**: recommended; **warning**, not blocking
- **depends / test-depends / build-depends**: parseable (malformed → warning)

```bash
raku-pm check                 # check the current directory
raku-pm check ./some-dist     # target a specific directory
raku-pm check --remote        # also check online whether the version is already published
```

The report marks errors with `[✗]` and warnings with `[!]`; **any hard error exits
non-zero**, so it drops straight into a CI publish gate. `--remote` that cannot
resolve (offline / index fetch failed) only warns, never blocks — the definitive
"no re-upload of the same version" is enforced by the server.

### Package the sdist: raku-pm dist

`dist` rolls the validated distribution into an uploadable **source** archive
`<name>-<version>.tar.gz` (the input to `publish`). The order: **run the `check`
gate first** (any hard error is rejected outright — it never packages a dist that
fails pre-flight) → optionally run the **build phase** → write the tar.gz.

- **Build phase is inlined**: if the distribution directory has a `Build.pm`
  (the conventional `class Build` with a `build` method), `dist` runs it in place
  (native-extension dists use it to compile `resources/libraries/*.so`, and the
  product lands in the tarball). A pure-Raku dist has no `Build.pm` and is skipped
  automatically. `--no-build` forces the build to be skipped.
- **What gets packaged**: META6 + `lib/` + `bin/` + `t/` + `resources/` + `LICENSE`
  + `README`, etc.; `.git` / `.hg` / `.svn` / `blib` / `.precomp` / `.DS_Store` are
  excluded. **The tarball being generated is excluded automatically**, so re-running
  never rolls an old package into the new one.
- **The product is a source distribution**: ecosystems ship source only and consumers
  compile on their own machine, so precompiled bytecode is not included.
- The archive lands in the **current directory** by default; `--to=<dir>` points it
  elsewhere; `--dry` previews without writing.

```bash
raku-pm dist                 # package current dir → ./<name>-<version>.tar.gz
raku-pm dist ./some-dist     # target a specific directory
raku-pm dist --no-build      # skip the build phase
raku-pm dist --to=../out     # place it under ../out
```

### Deploy to a local repo: raku-pm publish

`publish` **deploys** the sdist built by `dist` into a local directory repo, so
that other machines / CI can `raku-pm install` from there. This is the local /
teaching equivalent of `fez publish`: a real ecosystem uploads the sdist to a
remote index server (`42.zef.pm`, needs server support + account login), where
**credential management (`login`) + request construction (`publish --remote --dry`
preview) already landed in M2** and the **real multipart PUT upload lands in M3**;
the local case drops the source into a directory repo (one already registered via
`raku-pm repos add`).

- **Target directory**: `--to=<repo-dir>` first; else the env var
  `RAKUPM_PUBLISH_REPO`; else it errors asking you to specify one. The target
  should be a local repo registered with `repos add`, so `install` can resolve
  the package from it.
- **Drop location**: `<repo>/<name>-<version>/` (`::` in the name becomes `-`).
  One subdirectory per distribution, matching the Local repo layout; multiple
  versions coexist as separate directories.
- **Reuse / rebuild**: by default it rebuilds a sdist via `dist` (which runs the
  `check` gate + optional build first); `--from=<tar.gz>` consumes an existing
  package and skips repackaging.
- **Collision check**: if the drop directory already exists it refuses (same
  version cannot be re-uploaded) — `raku-pm bump` first, or `--force` to
overwrite. `--remote` takes the real-ecosystem upload path (M2: build the
request + `--dry` preview; the real PUT lands in M3); without `--dry` it errors
explicitly and defers to M3 — never silently sends anything over the network.
- **Not dry-run by default** — `publish` deploys immediately (extracts into the
  directory); use `--dry` to preview the drop location only. Deleting is
  irreversible, but publishing only *adds a directory* to the repo, so on a
  mistake just `rm` it.
- The internally built temporary sdist is cleaned up after a successful deploy;
  a package given via `--from` is never deleted.

```bash
raku-pm publish                  # package cwd and extract into RAKUPM_PUBLISH_REPO (or error asking --to)
raku-pm publish --to=../my-dists # extract into the named local repo
raku-pm publish --from=../out/Foo-1.0.0.tar.gz --to=../my-dists  # reuse an existing package
raku-pm publish --dry            # preview the drop location only, write nothing
raku-pm login --api-key=<key>   # store the ecosystem api-key in ~/.raku-pm/credentials.json
raku-pm login --username=me --password=secret  # online login to 42.zef.pm/login, get key, store it
raku-pm publish --remote --dry  # preview the real-ecosystem upload request (no network)
raku-pm publish --remote        # actually upload to 42.zef.pm/upload (needs login or RAKUPM_API_KEY first)
```

After publishing, another machine does `raku-pm repos add <repo>` and can
`raku-pm install <name>` to get your copy — the producer flow
`new → refresh → check → dist → publish` closes here.

### Version orchestration: raku-pm bump

`bump` increments `META6.json`'s `version` by semver and prepends a
`## X.Y.Z - DATE` heading to `Changes` (creating it from a title if absent). The
convention matches the project rules: **patch = bug fix / minor = new feature /
major = layout or incompatible change**.

```bash
raku-pm bump                 # default --patch: 0.1.0 → 0.1.1
raku-pm bump --minor         # 0.1.0 → 0.2.0
raku-pm bump --major         # 0.1.0 → 1.0.0
raku-pm bump 2.5.0           # a positional that looks like a version → exact: → 2.5.0
raku-pm bump --to=2.5.0      # same, explicit spelling
raku-pm bump --date=2026-09-15   # set the heading date (defaults to today)
raku-pm bump --dry           # preview only, no META6 / Changes change
```

When the current version cannot be inferred (e.g. `version: '*'`), `bump` errors
and asks for an explicit `--to=`.

## Tests

```bash
raku -Ilib t/version.t           # version parsing & constraint matching (15)
raku -Ilib t/store-lock.t        # store, version switching, lockfile (11)
raku -Ilib t/meta6-local.t       # META6.json parsing & local repo (14)
raku -Ilib t/depends.t           # normalising the many shapes of depends, incl. :from<native> (18)
raku -Ilib t/by-distro-depends.t # by-distro.name platform-conditional deps (13)
raku -Ilib t/external-deps.t     # :from<bin>/:from<Perl5> external commands & {"any":...} alternatives (17)
raku -Ilib t/file-lock.t          # cross-process lock: mutual exclusion, re-entrancy, auto-release on kill, timeout (20)
raku -Ilib t/client-write-lock.t  # Client.with-write-lock: writes really serialise, nesting doesn't self-lock (9)
raku -Ilib t/clean.t              # cache cleanup: protected versions are never deleted / dry-run default / --all --name --older-than (31)
raku -Ilib t/repos.t             # multi-repo config CRUD & persistence + repos update (36)
raku -Ilib t/resolve-provides.t  # the three version-picking traps (18)
raku -Ilib t/native-lib.t        # native libs: per-OS file names, search paths, install commands (50)
raku -Ilib t/git-install.t       # git install dependency closure (17)
raku -Ilib t/git-url-dep.t       # bare git URLs inside depends: collected into git-deps, cloned & installed first, idempotent (13)
raku -Ilib t/git-version.t       # install-from-git version convention: preserve-version keeps the real version / else 0.0.0-* (3)
raku -Ilib t/multi-version.t     # multiple versions & use :ver<> (27)
raku -Ilib t/resources.t         # resources/ copy + %?RESOURCES after install (12)
raku -Ilib t/conflict-msg.t      # conflict errors with full requester chain (16)
raku -Ilib t/build.t             # build stage: Build.pm, builder field, build-depends (28)
raku -Ilib t/skip-installed.t    # skipping installed/stored dists + auto re-admit + install-chain ledger self-heal (39)
raku -Ilib t/bin-and-sort.t      # bin wrapper + semver sort + self-wrapper + PATH scan + which/cygpath-failure fallback + site-bin promote + bat + raku-fallback + cross-platform e2e (46)
raku -Ilib t/query-installed-store.t  # installed [mod] / store [mod]: versions & full paths (24)
raku -Ilib t/cli-version.t       # `version` / `version <module>` (9)
raku -Ilib t/spec.t              # spec-string parser RakuPM::Spec: parse forms + constraint validity + delegate equivalence (70)
raku -Ilib t/search-spec.t       # query/source commands take install specs: installed/store/version/fetch/search filter by version & auth (61)
```

816 assertions across 40 test files.

`t/resolve-provides.t` reproduces real ecosystem pathologies (DBIish bundling
NativeLibs, mutual dependencies, self-cycles, cross-distribution version
comparison) against an in-memory fake repository, and runs the same assertions
against both `versions-providing` implementations (the index-scan fast path and
the role's generic fallback) to keep them in sync.

`t/native-lib.t` covers file-name mapping, search paths and install commands for
win32 / darwin / linux. All three are testable on one machine because
`RakuPM::NativeLib`'s `os` / `distro` can be forced (which is also what
`raku-pm native --os=...` is built on).

`t/git-install.t` uses an in-memory fake repository shaped like a diamond
(`App → LibA/LibB → Deep/Helper`) to check the git install dependency closure:
two levels deep, shared deps installed once, order correct, cross-root version
conflicts detected, modules provided by the target not installed twice.
It exercises `Client.resolve-deps-of`, so no real `git clone` is needed.

`t/git-url-dep.t` is the regression test for Draku-style distributions whose
`depends` list a bare git URL: it creates two local git repos (the main one
depends on the other) and writes `https://…/GitDep.git` into the main repo's
`depends`. A copy of the dependency repo is pre-seeded into `git-cache` so the
nested clone takes the "reuse the cached copy" branch — fully offline. It proves
the URL is collected into `git-deps`, the dependency is cloned and installed
before the declaring distribution, both land in the ledger, and re-installing is
idempotent. Pure-parsing assertions also cover the `git://`, `git@…` and
`https://…/xxx.git` URL shapes and confirm ordinary modules are unaffected.

`t/spec.t` pins the spec-string parser itself: the `parse` forms (`:ver<>` /
`:auth<>` / `:api<>` / `@` shorthand / unknown phasers must not swallow the
module name), the valid/invalid boundaries of `constraint-valid` (a bare word
like "bar" must be rejected, otherwise queries would filter out every
version), and item-by-item equivalence between the `Distribution.parse-spec`
delegate and `Spec.parse`.

`t/search-spec.t` runs real CLI subprocesses to verify the query commands'
spec support: installed's version/auth filters, store's cache filter,
version's constraint filter, fetch picking a version by constraint (including
at-least `1.0+` and a non-zero exit when nothing matches), and search
filtering both the repo rows and the installed side. The subprocesses
pre-write a `repositories.json` containing only a local entry, so everything
runs offline.

`t/multi-version.t` **spawns real raku subprocesses** that `use MultiVer:ver<...>`,
asserting on the version the module reports about itself. That is the only way to
prove a specific version was actually loaded rather than silently replaced by the
newest — checking `installed.json` cannot show it.

`t/build.t` covers the build stage: the three outcomes of a legacy `Build.pm`
(success / returns False / dies), invoking the META6 `builder` class, installing
`build-depends` before building, and the most important end-to-end scenario —
a build generating `resources/libraries/libdemo.dll`, after which
`%?RESOURCES<libraries/libdemo>` reads back the built payload. (META6 declares the
name **without** an extension; Rakudo's CUR appends the platform suffix at install
time — its native-resource convention, identical under zef.)

`t/skip-installed.t` covers "don't redo work": dists already installed at the exact
version (via raku-pm's own ledger or the zef-side site/home/vendor repositories on
the repo chain) are skipped entirely; dists already in the store skip build and
test; legacy store entries (pre-0.2.x without META6.json, or pre-0.4.0 with an
empty resources declaration) are re-admitted automatically; `--force` re-runs
everything.

## Implemented vs. not

**Implemented**: multi-index repositories (persisted config + aliases + multi-valued
env var), remote ecosystem repositories (index caching + HTTP download + tarball
unpacking), META6.json parsing, dependency-tree resolution (recursion / conflicts /
cycle handling / topological sort, filtered by "does this version actually provide
the module"), git installs (clone + **recursive dependency resolution** + bottom-up,
same pipeline as repository installs), installation into
`CompUnit::Repository::Installation` (**multiple versions coexisting + exact
`use :ver<>` selection**), `:from<native>` detection with **cross-OS probing**
(three sets of file names + three sets of search paths + per-distro install
commands), multi-version store, content-digest verification, lockfile (incl. strict
mode), pinned installs, upgrade, clean uninstall, test stage, precompilation,
**build stage** (`Build.pm` with a `class Build` `build` method, and the META6
`"builder"` field such as `Distribution::Builder::MakeFromJSON`, both executed in a
subprocess from the dist root with zef's semantics; `build-depends` are installed
automatically before the build; `--no-build` skips it),
`resources/` copied alongside the package and declared in META6.json (so
`%?RESOURCES` works after install — native `.so`/`.dll` payloads are findable),
**installing only missing dependencies** (a dependency already satisfied by an
installed dist — including zef-installed ones — is no longer required to exist
in any repo, so locally-installed packages can serve as dependencies of other
local packages),
**skipping already-processed work** (installed dists at the exact version —
including zef-installed ones — skipped entirely; store hits skip build and test;
legacy store entries (missing META6.json or with stale empty resources) auto re-admitted; the ledger **self-heals** (on `installed`,
dists present in site/ but missing from the ledger are re-recorded, so a
self-installed package can no longer "disappear"); `--force` re-runs it all),
dependency-conflict errors showing the **full chain of requesters** (who asked for
which version, so you can see at a glance which side to pin),
**query/source commands accepting install specs** (search / installed / store /
version / fetch all understand `Foo:ver<1.2+>` / `Foo@1.2.3` / `:auth<>`; the
parser is the zero-dependency `RakuPM::Spec`, shared by install and the
queries; an invalid constraint falls back to treating the whole input as a
keyword),
**four distribution-metadata query commands** (aligned with zef): `info <pkg>` prints
version / description / dependencies / source URL and more; `browse <pkg>` opens the
project homepage or source URL in the default browser; `locate <module>` reports the
real on-disk file path of a module (resolved through the repo chain, flagging shadowed
copies when several exist); `smoke [pkgs…]` fetches source and runs tests (with no
spec it smokes every installed distribution, which can be slow).

**Not implemented** (real zef still does these):

1. ~~**Dependency reclamation on uninstall**~~ — implemented, see below.
2. ~~**Dependency-tree visualisation**: an `rdepends` reverse lookup.~~ — implemented, see below.
3. ~~**Incremental index updates**: the whole index is cached; no
   ETag / If-Modified-Since.~~ ✅ **Implemented** (since 0.36.x): the `HTTP`
   facade and both backends support conditional GET (`If-None-Match` → 304
   reuses the cache), with the ETag kept in a sibling `<cache>.etag` file.
   `RAKUPM_INDEX_TTL` controls the reuse window; once it expires we still ask
   the server once (we just very likely get a 304).
4. **Switching the active version after a downgrade**: see "the downgrade trap"
   above — Raku's `use` (unconstrained) always picks the highest version, so
   today the only way is to remove the higher ones with `--only`, or to
   introduce raku-pm's own pinning (which would have to affect Rakudo's module
   loading — expensive, deliberately not done).

**Producer side (authoring)** — the other half of the lifecycle, alongside the
consumer side above:

| Capability | Status | Who does it today |
| --- | --- | --- |
| Rebuild `provides` in META6.json | ✅ `raku-pm refresh` (0.37.7) | mi6's `mi6 build` |
| Scaffold a new distribution | ✅ `raku-pm new` (0.39.0) | `mi6 new` / `fez init` |
| Build & package (sdist) | ✅ `raku-pm dist` (0.41.0, Build.pm inlined) | `mi6 build` + `dist.ini` plugins |
| Version & changelog orchestration | ✅ `raku-pm bump` (0.41.0) | `mi6 release` |
| Pre-flight check before publishing | ✅ `raku-pm check` (0.40.0) | `fez review` |
| Upload credential management (`login`) | ✅ `raku-pm login` (0.56.0) | `fez login` |
| Upload to the ecosystem | ✅ `raku-pm publish --remote` (0.57.0, multipart PUT to 42.zef.pm) | `fez upload` |

> Design stance: publishing will talk to the ecosystem API **directly over the
> same protocol** (not wrap `fez`), so packages published by raku-pm remain
> visible to, and manageable by, `fez`/`zef`. `publish` will insist on dry-run
> first plus a second confirmation, because the ecosystem forbids re-uploading
> a version (`auth` must match the uploader, `version=*` is rejected).

## Versioning

The version in `META6.json` is bumped on every change, following
[semver](https://semver.org): patch for fixes, minor for new capability,
major for breaking changes to the on-disk layout (for example the move from a
flat `lib/` to `site/`, which requires reinstalling packages and repointing
`RAKULIB`).
