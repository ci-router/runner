#!/bin/sh
# ci-router runner wrapper. JIT_CONFIG arrives via the environment (boot
# secret) and is never logged.
#
# Telemetry contract (docs/auto-routing.md): every metric is a JSON number or
# null. Unknown is null, NEVER 0: without /proc, or with fewer than 2 samples, a
# fake 0 would read as "idle" and trigger a downsize. The CI_ROUTER_* overrides
# below exist for tests only; production leaves them unset.
set -u
DW=${CI_ROUTER_DOCKER_WANTED_FILE:-/var/tmp/ci-router-docker-wanted}
rm -f "$DW"
# Kept in this shell only, so a step printing its environment does not send them to GitHub's logs.
# This is log hygiene, not a barrier: the job is root here and can read the listener's command line.
JIT=$JIT_CONFIG
TELEMETRY_TOKEN=$CIROUTER_TELEMETRY_TOKEN
ADMISSION=${CIROUTER_ADMISSION:-}
MAX_JOB=${CIROUTER_MAX_JOB_SEC:-}
PROBE_HOST=${CIROUTER_PROBE_HOST:-}
HOST_PROBES=${CIROUTER_HOST_PROBES:-}
case ${CIROUTER_DPKG_WAIT_SEC:-x} in *[!0-9]*) DPKG_WAIT= ;; *) DPKG_WAIT=",\"dpkgLockWaitSec\":$CIROUTER_DPKG_WAIT_SEC" ;; esac
unset JIT_CONFIG CIROUTER_TELEMETRY_TOKEN CIROUTER_ADMISSION CIROUTER_MAX_JOB_SEC CIROUTER_PROBE_HOST
unset CIROUTER_DPKG_WAIT_SEC CIROUTER_HOST_PROBES
export LC_ALL=C
PROCFS=${CI_ROUTER_PROC:-/proc}
TMPD=${CI_ROUTER_TMP:-/tmp}
INTERVAL=${CI_ROUTER_SAMPLE_SEC:-5}
cd "${CI_ROUTER_DIR:-/opt/actions-runner}"
# The cache token (D19): read from its root-only file and unlinked before anything else runs. It is
# never exported, so no process environ holds it; it lives in this shell's memory only. Nothing uses it yet.
# unset first: an inherited, exported CACHE_BOOT would keep its export attribute through the assignment.
# The cache never stops a job (D19): if the file cannot be removed it is neutralised in steps (truncate,
# overwrite in place, chmod 000), CACHE_BOOT is cleared so no cache step runs, and the runner starts
# without the cache. Risk left: only if every step fails (a read-only file system and a file the job's
# own user owns) can the job read the token; it is scoped to this one run's cache, expires, and we say so
# in a token-free line. The job is still never stopped for it.
unset CACHE_BOOT
CACHE_BOOT=$(cat .ci-router-cache 2>/dev/null || true)
if ! rm -f .ci-router-cache 2>/dev/null || [ -e .ci-router-cache ]; then
  cb_n=${#CACHE_BOOT}
  CACHE_BOOT=
  # In a subshell: dash exits the whole script when a redirection on the special builtin `:` fails.
  ( : > .ci-router-cache ) 2>/dev/null || true
  if [ -s .ci-router-cache ]; then
    awk -v n="${cb_n:-1}" 'BEGIN { while (i++ < n) printf "x" }' 2>/dev/null | dd of=.ci-router-cache conv=notrunc 2>/dev/null || true
  fi
  chmod 000 .ci-router-cache 2>/dev/null || true
  unset cb_n
  echo "ci-router: cache token file not removed; running without the cache" >&2
  cb_left=$(cat .ci-router-cache 2>/dev/null || true)
  case "$cb_left" in
    *[!x]*) echo "ci-router: cache token file still readable; running without the cache" >&2 ;;
  esac
  unset cb_left
fi
# The volume boot blob (D25): read from its root-only file and unlinked before anything else runs. It is
# never exported. If the file cannot be removed it is neutralised in steps (truncate, overwrite in place,
# chmod 000), VOLUME_BOOT is cleared and the job runs without the volume.
unset VOLUME_BOOT
VOLUME_BOOT=$(cat .ci-router-volume 2>/dev/null || true)
if ! rm -f .ci-router-volume 2>/dev/null || [ -e .ci-router-volume ]; then
  vb_n=${#VOLUME_BOOT}
  VOLUME_BOOT=
  ( : > .ci-router-volume ) 2>/dev/null || true
  if [ -s .ci-router-volume ]; then
    awk -v n="${vb_n:-1}" 'BEGIN { while (i++ < n) printf "x" }' 2>/dev/null | dd of=.ci-router-volume conv=notrunc 2>/dev/null || true
  fi
  chmod 000 .ci-router-volume 2>/dev/null || true
  unset vb_n
  echo "ci-router: volume boot file not removed; running without the volume" >&2
fi
# A monotonic clock for every limit below: /proc/uptime does not jump when NTP or the hypervisor steps the
# wall clock (a forward step would cut a healthy job at the "cap", a backward one would extend it).
# Chosen once, so the readings are never mixed; without /proc/uptime it is the wall clock.
CLOCK=date
case "$(awk '{print int($1); exit}' "$PROCFS/uptime" 2>/dev/null)" in ''|*[!0-9]*) ;; *) CLOCK=uptime ;; esac
now_s() {
  if [ "$CLOCK" = uptime ]; then awk '{print int($1); exit}' "$PROCFS/uptime"; else date +%s; fi
}
uptime_now() { awk '{print $1; exit}' "$PROCFS/uptime" 2>/dev/null; }
now_ms() {
  if [ "$CLOCK" = uptime ]; then
    awk '{printf "%.0f", $1 * 1000; exit}' "$PROCFS/uptime"
  else
    printf '%s000' "$(date +%s)"
  fi
}
START=$(now_s)
START_MS=$(now_ms)
UP0=$(uptime_now)
MARKS="$TMPD/ci-router-marks"
: > "$MARKS"

CPU="$TMPD/ci-router-cpu"
MEM="$TMPD/ci-router-mem"
DISK="$TMPD/ci-router-disk"
: > "$CPU"; : > "$MEM"; : > "$DISK"

# CPU jiffies (user nice system idle iowait irq softirq steal) are sampled ONLY
# while a job is executing, so boot and the idle wait for a job assignment do not
# dilute cpuAvgPct / cpuSatPct (the oversized trigger would shrink a busy route).
# "Executing" = a process whose comm is exactly Runner.Worker: actions/runner
# starts it per job (Runner.Listener/JobDispatcher.cs: "Runner.Worker" +
# ExeExtension, empty on Linux). The sampling is passive on purpose; the job-started hook
# set below is the one deliberate exception: on a refusal it kills this worker (admission.ts). If the worker
# is ever renamed, CPU metrics become null (CPU triggers go quiet) instead of wrong, and the hook finds
# no worker to stop.
worker_running() {
  # cat, not awk: awk stops at the first file that vanished after the glob, which a busy VM does often.
  cat "$PROCFS"/[0-9]*/comm 2>/dev/null | grep -qxF 'Runner.Worker'
}
sample_cpu() {
  awk '/^cpu /{print $2, $3, $4, $5, $6, $7, $8, $9}' "$PROCFS/stat" >> "$CPU" 2>/dev/null
}
# MemAvailable (kB) and the root filesystem use (%): peaks, whole lifetime.
sample_peaks() {
  awk '/^MemAvailable:/{print $2}' "$PROCFS/meminfo" >> "$MEM" 2>/dev/null
  df -P / 2>/dev/null | awk 'NR==2{gsub("%","",$5); print $5}' >> "$DISK"
}

# Live resource profiles cover the whole wrapper lifetime, independently of the job-only CPU stream
# above. Each sample is its own atomically renamed file: the sampler can append while a heartbeat is
# in flight, and a successful post deletes exactly the files it acknowledged. Failed posts therefore
# leave every sample pending. The number of files is bounded by the wrapper's bounded lifetime.
PROFILE_DIR="$TMPD/ci-router-profile"
rm -rf "$PROFILE_DIR"
mkdir -p "$PROFILE_DIR"
: > "$PROFILE_DIR/previous-cpu"
: > "$PROFILE_DIR/sequence"
: > "$PROFILE_DIR/last-offset"
: > "$PROFILE_DIR/phase-prev"
# What the job is doing (D23): the awk classifier and its table, written once. Only a class id from a
# fixed list ever leaves the VM; the table says which executable and which argument words (read in
# memory, at most three, only while a name is ambiguous) map to which class.
cat > "$PROFILE_DIR/phase.awk" <<'CI_ROUTER_PHASE_AWK_EOF'
# Classifies what the job is doing right now (D23). Reads: the previous per-process tick state, a "@@"
# line, then every /proc/<pid>/stat. Prints one class id, or "-" when no job worker exists, and writes
# the new tick state to OUT. Processes are the descendants of Runner.Worker; the class is the one that
# holds at least half of the CPU ticks they used since the last sample, "idle" when they used almost
# none, "other" otherwise. The table (TABLE) is the one in packages/core; this file is its awk twin and
# the tests assert both give the same class.
#
# Privacy: an argument word is read only through tok_next(), only for an executable that has rules, one
# word at a time, at most three words (eight raw tokens with their flags; 32 for java, whose main class
# follows its JVM flags, and an @argfile is never opened), and only into memory. No
# word is printed, written or passed to anything but the table lookup. Only the class id leaves. A
# retitled argv[0] is read the same way, once, for an executable that has rules.
function parse(line,   a, n, i, bar, path, rest, f, fv, cls, ws, kv) {
  n = split(line, a, " ")
  if (n < 2) return
  if (a[1] == "E") {
    for (i = 3; i <= n; i++) { EXE[a[i]] = a[2]; KNOWN[a[i]] = 1 }
    return
  }
  if (a[1] == "X") { split(a[2], f, "|"); ALIAS[f[1]] = f[2]; return }
  rest = substr(line, 3)
  bar = index(rest, "|")
  if (bar == 0) return
  path = substr(rest, 1, bar - 1)
  rest = substr(rest, bar + 1)
  if (a[1] == "N") {
    split(rest, f, "|")
    DEF[path] = f[1]; SKIP[path] = f[2]
    n = split(f[3], fv, ",")
    for (i = 1; i <= n; i++) FV[path SUBSEP fv[i]] = 1
  } else if (a[1] == "L") {
    bar = index(rest, "|")
    cls = substr(rest, 1, bar - 1)
    n = split(substr(rest, bar + 1), ws, " ")
    for (i = 1; i <= n; i++) LEAF[path SUBSEP ws[i]] = cls
  } else if (a[1] == "A") {
    n = split(rest, ws, " ")
    for (i = 1; i <= n; i++) { split(ws[i], kv, "="); AL[path SUBSEP kv[1]] = kv[2] }
  }
}
function normalise(p,   n, root) {
  sub(/ \(deleted\)$/, "", p)
  sub(/^.*\//, "", p)
  n = p
  if (n == "nodejs") return "node"
  if (n ~ /^python([0-9]+(\.[0-9]+)*)?$/) return "python3"
  if (n ~ /^(ruby|php|perl)[0-9]+(\.[0-9]+)*$/) { sub(/[0-9.]+$/, "", n); return n }
  if (match(n, /-[0-9]+(\.[0-9]+)*$/)) {
    root = substr(n, 1, RSTART - 1)
    if (root != "" && (root in KNOWN)) return root
  }
  return n
}
# The next argument word after argv[0], or 0 at the end or at the raw-token cap. A process that retitled
# itself ("npm install x", "node (vitest 1)") has a space in argv[0]: its words come first, as if they
# were the arguments, minus a leading word that is the executable itself (TS twin: titleWords).
function tok_next(   t, n, i, w, k) {
  if (ARGDONE || ARGIDX >= ARGMAX) return 0
  if (!ARGOPEN) {
    ARGCMD = "tr '\\0' '\\n' 2>/dev/null < '" P "/" ARGPID "/cmdline'"
    ARGOPEN = 1
    if ((ARGCMD | getline t) <= 0) { ARGDONE = 1; return 0 }
    TWN = 0; TWI = 0
    sub(/^[ \t]+/, "", t); sub(/[ \t]+$/, "", t)
    if (t ~ /[ \t]/) {
      n = split(t, w, /[ \t]+/)
      i = (normalise(w[1]) == ARGNAME) ? 2 : 1
      for (; i <= n && TWN < ARGMAX; i++) TW[++TWN] = w[i]
    }
  }
  if (TWI < TWN) { TWI++; ARGIDX++; TOK = TW[TWI]; return 1 }
  if ((ARGCMD | getline t) <= 0) { ARGDONE = 1; return 0 }
  ARGIDX++
  TOK = t
  return 1
}
# The next word of the command line at this node. A token the node's table knows is the word, even
# with a leading dash (make --version, node yarn.js --immutable); only a dash token with no entry is a
# flag, skipped (with its value) where the node says so. Sets KEY (the lookup key) and returns 1, or 0
# at the end of the arguments.
function next_word(node, depth,   t, key) {
  for (;;) {
    if (!tok_next()) return 0
    t = TOK
    key = t
    if (depth == 0 && substr(t, 1, 1) != "-") sub(/^.*\//, "", key)
    if ((node SUBSEP key) in AL) key = AL[node SUBSEP key]
    if (SKIP[node] == 1 && ((node SUBSEP t) in FV)) { if (!tok_next()) return 0; continue }
    if (((node SUBSEP key) in LEAF) || ((node " " key) in DEF) || ((node SUBSEP t) in AL)) { KEY = key; return 1 }
    if (SKIP[node] == 1 && substr(t, 1, 1) == "-") continue
    KEY = key
    return 1
  }
}
function classify(exe, pid,   name, rn, node, depth, w, key, r, child, k) {
  name = normalise(exe)
  rn = (name in ALIAS) ? ALIAS[name] : name
  if (!(rn in DEF)) return (name in EXE) ? EXE[name] : "other"
  node = rn; depth = 0; r = ""
  ARGPID = pid; ARGIDX = 0; ARGOPEN = 0; ARGDONE = 0; ARGNAME = name; ARGMAX = (rn == "java") ? 32 : 8; TWN = 0; TWI = 0
  for (w = 0; w < 3 && r == ""; w++) {
    if (!next_word(node, depth)) { r = DEF[node]; break }
    key = KEY
    if ((node SUBSEP key) in LEAF) { r = LEAF[node SUBSEP key]; break }
    child = node " " key
    if (child in DEF) { node = child; depth++; continue }
    r = DEF[node]
  }
  if (r == "") r = DEF[node]
  if (ARGOPEN) close(ARGCMD)
  KEY = ""; TOK = ""
  for (k in TW) delete TW[k]
  TWN = 0; TWI = 0
  return r
}
# The default class of an executable that has rules (no argument is read): where the rest of the
# ambiguous processes land when there are more than the ones read one by one.
function default_class(exe,   name, rn) {
  name = normalise(exe)
  rn = (name in ALIAS) ? ALIAS[name] : name
  return (rn in DEF) ? DEF[rn] : ((name in EXE) ? EXE[name] : "other")
}
function ambiguous(exe,   name, rn) {
  name = normalise(exe)
  rn = (name in ALIAS) ? ALIAS[name] : name
  return rn in DEF
}
BEGIN {
  while ((getline line < TABLE) > 0) parse(line)
  close(TABLE)
  if (CLKTCK + 0 <= 0) CLKTCK = 100
  minbusy = INTERVAL * CLKTCK / 20
}
$0 == "@@" { mode = 1; next }
mode == 0 { PREV[$1] = $2; next }
{
  pid = $1
  if (pid !~ /^[0-9]+$/) next
  c = $0; sub(/^[0-9]+ \(/, "", c); sub(/\) [^)]*$/, "", c)
  rest = $0; sub(/^.*\) /, "", rest)
  if (split(rest, f, " ") < 20) next
  PPID[pid] = f[2]; COMM[pid] = c; TK[pid] = f[12] + f[13]; ST[pid] = f[20]
}
END {
  for (pid in COMM) if (COMM[pid] == "Runner.Worker") worker = 1
  if (!worker) { print "-"; exit }
  total = 0; nc = 0
  for (pid in COMM) {
    p = PPID[pid]; steps = 0; under = 0
    while ((p in COMM) && steps < 64) {
      if (COMM[p] == "Runner.Worker") { under = 1; break }
      p = PPID[p]; steps++
    }
    if (!under) continue
    key = pid "." ST[pid]
    d = TK[pid] - ((key in PREV) ? PREV[key] : 0)
    if (d < 0) d = 0
    print key, TK[pid] > OUT
    total += d
    if (d > 0) CD[pid] = d
  }
  close(OUT)
  # The executables of the busiest processes, read with ONE ls (a missing or unreadable link prints
  # nothing: that process is "other", never its writable comm). Bounded, so a fork storm costs one spawn.
  np = 0; lscmd = ""
  for (k = 0; k < 256; k++) {
    best = 0; bd = 0
    for (pid in CD) if (CD[pid] > bd) { bd = CD[pid]; best = pid }
    if (best == 0) break
    delete CD[best]
    BUSY[best] = bd; np++
    lscmd = lscmd " '" P "/" best "/exe'"
  }
  if (np > 0) {
    cmd = "ls -l" lscmd " 2>/dev/null"
    while ((cmd | getline line) > 0) {
      arrow = index(line, " -> ")
      if (arrow == 0) continue
      left = substr(line, 1, arrow - 1); sub(/^.* /, "", left)
      if (substr(left, 1, length(P) + 1) != P "/") continue
      id = substr(left, length(P) + 2); sub(/\/exe$/, "", id)
      if (id in BUSY) EXEOF[id] = substr(line, arrow + 4)
    }
    close(cmd)
  }
  # Every busy process counts, by the class of its executable. Only those whose executable has rules
  # need their arguments, and only the busiest 24 of them are read; the rest take the default class.
  nr = 0
  for (pid in BUSY) {
    if (!(pid in EXEOF)) { CT["other"] += BUSY[pid]; continue }
    if (!ambiguous(EXEOF[pid])) { CT[classify(EXEOF[pid], pid)] += BUSY[pid]; continue }
    AMB[pid] = BUSY[pid]; nr++
  }
  for (k = 0; k < 24 && nr > 0; k++) {
    best = 0; bd = 0
    for (pid in AMB) if (AMB[pid] > bd) { bd = AMB[pid]; best = pid }
    if (best == 0) break
    delete AMB[best]; nr--
    CT[classify(EXEOF[best], best)] += bd
  }
  for (pid in AMB) CT[default_class(EXEOF[pid])] += AMB[pid]
  if (total < minbusy) { print "idle"; exit }
  top = "other"; tv = 0
  for (cls in CT) if (CT[cls] > tv) { tv = CT[cls]; top = cls }
  if (tv * 2 < total) top = "other"
  print top
}
CI_ROUTER_PHASE_AWK_EOF
cat > "$PROFILE_DIR/phase-table" <<'CI_ROUTER_PHASE_TABLE_EOF'
E git git git-lfs git-annex git-upload-pack git-receive-pack git-remote-http git-remote-https svn
E install-system apt-get apt apk dpkg dpkg-query rpm pacman zypper tdnf choco winget pkg pkg_add pkgin pkgman nix nix-env snap flatpak systemctl launchctl useradd groupadd locale ldconfig fc-cache udevadm sysctl hdiutil diskutil installer tzutil
E install-toolchain rustup-init fnm mise volta proto aqua xcode-select
E install-deps mamba micromamba vcpkg
E compile-native gcc g++ cc c++ clang clang++ clang-cl cc1 cc1plus ld ld.bfd ld.gold ld.lld lld as ar ranlib collect2 llvm-ar llvm-objcopy objcopy cmake cmake3 ninja jom nmake m4 bison flex pkg-config ccache x86_64-linux-gnu-gcc aarch64-linux-gnu-gcc arm-none-eabi-gcc compile asm pack link cgo ghc stack swiftc swift-frontend swift-driver dart2js gen_snapshot frontend_server dartaotruntime impellerc
E compile-rust rustc rust-lld
E compile-js esbuild swc lightningcss sass
E compile-jvm javac jar jlink
E test-native ctest FileCheck valgrind qemu-system-x86_64 qemu-aarch64 abidiff
E test-other xctest xcbeautify xcresulttool launchd_sim miniruby phpdbg
E lint ruff pyrefly ty clippy-driver rustfmt rust-analyzer gofmt gofumpt goimports golangci-lint staticcheck govulncheck gosec revive errcheck ineffassign nilaway shellcheck trivy hadolint clang-format clang-tidy cppcheck actionlint typos vale astyle uncrustify indent iwyu include-what-you-use infer zizmor prek reviewdog misspell editorconfig-checker kube-linter conftest opa tfsec grype syft cov-build aspell hunspell biome oxlint dprint
E archive tar zip unzip 7z 7za 7zr gzip gunzip zstd zstdcat xz unxz bzip2 lz4 lzma lzop cpio pigz brotli rar unrar bsdtar zopfli
E transfer curl wget aws azcopy rclone rsync scp sftp ssh ssh-agent ssh-add ssh-keyscan skopeo crane oras aria2c nc ping dig nslookup xh docker-credential-ecr-login
E docker-build buildkitd buildctl buildah kaniko img
E container-ops runc crun ctr kind k3d k3s minikube kubelet docker-proxy containerd-shim containerd-shim-runc-v2 containerd dockerd docker-compose
E publish goreleaser rpmbuild rpmsign pkgbuild productbuild reprepro changie maturin nfpm dpkg-deb altool notarytool
E db psql mysql mysqldump sqlite3 redis-cli redis-server mongo pg_isready pg_dump pg_restore createdb dropdb
X sh|bash
X dash|bash
N node|other|1|--eval,--import,--loader,--print,--require,-e,-p,-r
N node npm|other|1|--prefix,--registry,--workspace,-w
N node npm run|other|0|
L node npm run|compile-js|build compile bundle dist
L node npm run|test-js|test tests
L node npm run|lint|lint typecheck format
L node npm run|publish|publish
N node npm exec|other|0|
L node npm exec|test-js|jest vitest playwright cypress
L node npm exec|lint|tsc eslint prettier
L node npm exec|compile-js|esbuild vite webpack rollup
L node npm|install-deps|ci install i add uninstall update dedupe prune
L node npm|test-js|test
L node npm|publish|publish pack
N node npx|other|1|--package,-p
L node npx|test-js|jest vitest playwright cypress
L node npx|lint|tsc eslint prettier
L node npx|compile-js|esbuild vite webpack rollup
N node pnpm|other|1|--dir,--filter,--workspace-root,-C,-F,-w
N node pnpm run|other|0|
L node pnpm run|compile-js|build compile bundle dist
L node pnpm run|test-js|test tests test-node test-browser-no-install smoketest-no-compile
L node pnpm run|lint|lint typecheck format
L node pnpm run|publish|publish
L node pnpm run|install-deps|preinstall install
N node pnpm exec|other|0|
L node pnpm exec|test-js|jest vitest playwright cypress
L node pnpm exec|lint|tsc eslint prettier
L node pnpm exec|compile-js|esbuild vite webpack rollup
N node pnpm dlx|other|0|
L node pnpm dlx|test-js|jest vitest
L node pnpm dlx|lint|tsc eslint prettier
L node pnpm dlx|compile-js|esbuild vite
L node pnpm|install-deps|install i add remove update up dedupe prune fetch import
L node pnpm|test-js|test
L node pnpm|publish|publish deploy
L node pnpm|compile-js|build compile
L node pnpm|lint|lint typecheck format
N node yarn|other|1|--cache-folder,--cwd
N node yarn run|other|0|
L node yarn run|compile-js|build compile
L node yarn run|test-js|test
L node yarn run|lint|lint typecheck format
L node yarn run|publish|publish
L node yarn|install-deps|install add remove up link --immutable --immutable-cache
L node yarn|publish|publish pack
L node yarn|test-js|test
L node yarn|compile-js|build build:js compile
L node yarn|lint|lint check:ts
N node corepack|other|1|
L node corepack|install-toolchain|enable prepare
N node vp|other|1|
N node vp run|other|0|
L node vp run|compile-js|build compile
L node vp run|test-js|test
L node vp run|lint|lint
N node vp exec|other|0|
L node vp exec|test-js|jest vitest
L node vp exec|lint|tsc eslint prettier
L node|test-js|jest vitest (vitest (vitest) processChild.js mocha playwright cypress karma ava tap
L node|lint|tsc tsgo eslint prettier biome oxlint stylelint dprint markdownlint snyk fossa pyright basedpyright commitlint
L node|compile-js|esbuild swc rspack rolldown vite webpack rollup next nuxt parcel turbo nx terser babel
L node|publish|semantic-release wrangler electron-builder app-builder
L node|db|mongosh
A node|npm-cli.js=npm npx-cli.js=npx pnpm.cjs=pnpm yarn.js=yarn corepack.cjs=corepack
N python3|other|0|
N python3 -m|other|0|
N python3 -m spin|other|0|
L python3 -m spin|compile-native|build
L python3 -m spin|test-python|test
L python3 -m spin|lint|lint
L python3 -m|install-deps|pip pip3 ensurepip
L python3 -m|install-toolchain|pipx
L python3 -m|test-python|pytest unittest tox nox coverage
L python3 -m|lint|mypy ruff flake8 pylint black isort pyright basedpyright yamllint pre_commit semgrep checkov scancode reuse lintrunner pyspelling doc8 linkchecker
L python3 -m|publish|build twine flit cloudsmith
L python3 -m|db|alembic
L python3 -m|compile-native|meson
L python3 -m|install-system|dnf yum yum-builddep add-apt-repository apt-add-repository
L python3 -m|transfer|az gcloud gsutil
N python3 spin|other|0|
L python3 spin|compile-native|build
L python3 spin|test-python|test
L python3 spin|lint|lint
N python3 meson|other|0|
L python3 meson|compile-native|compile setup install
L python3 meson|test-native|test
N python3 poetry|other|1|
N python3 poetry run|other|0|
L python3 poetry run|test-python|pytest
L python3 poetry run|lint|mypy ruff
L python3 poetry|install-deps|install add update lock
L python3 poetry|publish|publish build
L python3 poetry|lint|check
N python3 conda|other|1|
N python3 conda env|other|0|
L python3 conda env|install-deps|create update
L python3 conda|install-deps|install create update
L python3|other|-c -
L python3|install-deps|pip pip3
L python3|test-python|pytest tox nox unittest coverage
L python3|lint|mypy flake8 pylint black isort cpplint yamllint pre-commit semgrep checkov scancode reuse lintrunner pyspelling doc8 linkchecker
L python3|test-native|lit lnt
L python3|publish|twine flit cloudsmith
L python3|db|alembic
L python3|install-system|dnf yum yum-builddep add-apt-repository apt-add-repository
L python3|transfer|az gcloud gsutil
N ruby|other|0|
N ruby bundle|other|0|
N ruby bundle exec|other|0|
L ruby bundle exec|test-other|rspec rake
L ruby bundle exec|publish|fastlane
L ruby bundle exec|lint|rubocop
L ruby bundle|install-deps|install update config add
N ruby bundler|other|0|
L ruby bundler|install-deps|install
L ruby|test-other|rspec xcpretty
L ruby|install-deps|gem pod
L ruby|lint|rubocop licensee
L ruby|publish|fastlane fpm
L ruby|install-system|brew brew.rb
L ruby|other|-e -v -ne -r
N php|other|0|
N php composer|other|0|
L php composer|install-deps|install update require remove config
L php composer|lint|validate
N php composer.phar|other|0|
L php composer.phar|install-deps|install update require
L php|test-other|phpunit pest paratest simple-phpunit
L php|lint|phpstan psalm php-cs-fixer
L php|install-deps|pear pecl
L php|other|-r -d -f -i -v
N bash|other|1|
N bash gradlew|other|1|--build-file,--project-dir,-b,-p
L bash gradlew|test-jvm|test check
L bash gradlew|compile-jvm|build assemble compileJava compileKotlin jar
L bash gradlew|publish|publish
L bash gradlew|lint|lint detekt ktlint
N bash gradlew.bat|other|1|
L bash gradlew.bat|test-jvm|test
L bash gradlew.bat|compile-jvm|build assemble
L bash gradlew.bat|publish|publish
N bash gradle|other|1|--project-dir,-p
L bash gradle|test-jvm|test check
L bash gradle|compile-jvm|build assemble compileJava jar
L bash gradle|publish|publish
L bash gradle|lint|lint
N bash mvnw|other|1|--file,-D,-P,-f,-gs,-pl,-s
L bash mvnw|test-jvm|test verify
L bash mvnw|compile-jvm|compile package install
L bash mvnw|publish|deploy
N bash mvnw.cmd|other|1|--file,-D,-P,-f,-pl
L bash mvnw.cmd|test-jvm|test verify
L bash mvnw.cmd|compile-jvm|compile package install
L bash mvnw.cmd|publish|deploy
N bash mvn|other|1|--file,-D,-P,-f,-gs,-pl,-s
L bash mvn|test-jvm|test verify
L bash mvn|compile-jvm|compile package install
L bash mvn|publish|deploy
N bash sbt|other|1|-D,-J,-java-home
L bash sbt|test-jvm|test testOnly
L bash sbt|compile-jvm|compile package
L bash sbt|publish|publish
N bash ant|other|1|
L bash ant|test-jvm|test
L bash ant|compile-jvm|jar
N bash mix|other|1|
L bash mix|test-other|test
L bash mix|compile-native|compile
L bash mix|install-deps|deps.get deps.compile
L bash mix|publish|hex.publish
N bash flutter|other|1|
L bash flutter|test-other|test
L bash flutter|compile-native|build
L bash flutter|install-deps|pub
L bash flutter|lint|analyze
N bash pyenv|other|0|
L bash pyenv|install-toolchain|install local
N bash rbenv|other|0|
L bash rbenv|install-toolchain|install
N bash asdf|other|0|
L bash asdf|install-toolchain|install plugin
N bash nvm|other|0|
L bash nvm|install-toolchain|install use
L bash|compile-native|configure otp_build erlc elixirc libtool
L bash|compile-jvm|kotlinc scalac proguard
L bash|lint|codeql sonar-scanner scan-build
L bash|install-toolchain|sdkmanager cs coursier
L bash|install-system|apt-key locale-gen service rpmdev-setuptree tzsetup brew
N perl|other|0|
L perl|compile-native|Configure configdata.pm autoreconf autoconf automake hipcc
L perl|lint|scan-build
L perl|install-deps|cpanm
L perl|test-native|abi-compliance-checker
L perl|install-system|update-alternatives dpkg-reconfigure update-rc.d
N java|other|1|--class-path,-D,-Xms,-Xmx,-classpath,-cp,-jar
N java org.gradle.wrapper.GradleWrapperMain|other|0|
L java org.gradle.wrapper.GradleWrapperMain|test-jvm|test check
L java org.gradle.wrapper.GradleWrapperMain|compile-jvm|build assemble
L java org.gradle.wrapper.GradleWrapperMain|publish|publish
N java org.gradle.launcher.GradleMain|other|0|
L java org.gradle.launcher.GradleMain|test-jvm|test check
L java org.gradle.launcher.GradleMain|compile-jvm|build assemble
L java org.gradle.launcher.GradleMain|publish|publish
N java org.apache.maven.wrapper.MavenWrapperMain|other|0|
L java org.apache.maven.wrapper.MavenWrapperMain|test-jvm|test verify
L java org.apache.maven.wrapper.MavenWrapperMain|compile-jvm|compile package install
L java org.apache.maven.wrapper.MavenWrapperMain|publish|deploy
N java org.codehaus.plexus.classworlds.launcher.Launcher|other|0|
L java org.codehaus.plexus.classworlds.launcher.Launcher|test-jvm|test verify
L java org.codehaus.plexus.classworlds.launcher.Launcher|compile-jvm|compile package install
L java org.codehaus.plexus.classworlds.launcher.Launcher|publish|deploy
L java|other|-version --version -jar
L java|compile-jvm|org.gradle.launcher.daemon.bootstrap.GradleDaemon org.jetbrains.kotlin.cli.jvm.K2JVMCompiler
L java|test-jvm|org.scalatest.tools.Runner org.junit.platform.console.ConsoleLauncher com.google.testing.junit.runner.BazelTestRunner
N dotnet|other|1|--configuration,--framework,--output,--property,--runtime,-c,-f,-o,-p,-r
N dotnet tool|other|0|
L dotnet tool|install-toolchain|install restore update
N dotnet workload|other|0|
L dotnet workload|install-toolchain|install
N dotnet nuget|other|0|
L dotnet nuget|publish|push
L dotnet nuget|install-deps|restore install
N dotnet paket|other|0|
L dotnet paket|install-deps|restore install
L dotnet|install-deps|restore
L dotnet|test-other|test vstest vstest.console testhost nunit3-console xunit.console coverlet
L dotnet|lint|dotnet-format format
L dotnet|other|--info --version
N cargo|other|1|--features,--manifest-path,--package,--target,-F,-Z,-p
L cargo|compile-rust|build check rustc
L cargo|test-native|test nextest fuzz llvm-cov tarpaulin
L cargo|lint|clippy fmt audit deny
L cargo|publish|publish
L cargo|install-toolchain|install uninstall
L cargo|install-deps|update add remove generate-lockfile vendor
N go|other|1|-C
L go|compile-native|build install
L go|test-native|test
L go|lint|vet fmt
L go|install-deps|mod work
N docker|other|1|--config,--context,--host,--log-level,-H,-c
L docker|docker-build|build buildx
L docker|container-ops|run exec compose ps images image tag save load rm stop start create cp inspect commit import export login logout
L docker|transfer|pull push
N podman|other|1|--config,--context,--host,-H,-c
L podman|docker-build|build
L podman|container-ops|run exec compose image images
L podman|transfer|pull push
N make|compile-native|1|-C,-I,-W,-f,-o
L make|test-native|test tests check
L make|lint|lint fmt format
L make|other|docs doc clean --version --help
N gmake|compile-native|1|-C,-I,-f
L gmake|test-native|test check
L gmake|lint|lint
L gmake|other|clean --version
N gh|other|1|
L gh|publish|release
N uv|other|1|--directory,--project,--python,-p
N uv pip|other|0|
L uv pip|install-deps|install sync uninstall
N uv run|other|0|
L uv run|test-python|pytest
L uv run|lint|mypy ruff
N uv tool|other|0|
L uv tool|install-toolchain|install
L uv|install-deps|sync add remove lock export
L uv|publish|build publish
N rustup|other|1|
L rustup|install-toolchain|default update component target toolchain profile override
N conda|other|1|
N conda env|other|0|
L conda env|install-deps|create update
L conda|install-deps|install create update
N poetry|other|1|
N poetry run|other|0|
L poetry run|test-python|pytest
L poetry run|lint|mypy ruff
L poetry|install-deps|install add update lock
L poetry|publish|publish build
L poetry|lint|check
N pixi|other|1|
N pixi run|other|0|
L pixi run|test-python|pytest test
L pixi|install-deps|install add update
L pixi|publish|publish
N swift|other|1|
L swift|compile-native|build
L swift|test-native|test
N xcodebuild|other|1|-arch,-configuration,-derivedDataPath,-destination,-destination-timeout,-only-testing,-project,-resultBundlePath,-scheme,-sdk,-skip-testing,-testPlan,-toolchain,-workspace,-xcconfig
L xcodebuild|test-other|test
L xcodebuild|compile-native|build archive
N xcrun|other|1|--sdk,--toolchain
L xcrun|test-other|simctl
L xcrun|compile-native|clang swiftc
L xcrun|publish|notarytool altool
L xcrun|other|--sdk --show-sdk-path
N dart|other|1|
L dart|install-deps|pub
L dart|test-other|test
L dart|lint|analyze format
L dart|compile-native|compile
N cabal|other|1|
L cabal|compile-native|build
L cabal|test-native|test
L cabal|publish|sdist
L cabal|install-toolchain|install
L cabal|install-deps|v2-update update
L cabal|other|--version --numeric-version
N spin|other|1|
L spin|compile-native|build
L spin|test-python|test
L spin|lint|lint
N vp|other|1|
N vp run|other|0|
L vp run|compile-js|build compile
L vp run|test-js|test
L vp run|lint|lint
N vp exec|other|0|
L vp exec|test-js|jest vitest
L vp exec|lint|tsc eslint prettier
N corepack|other|1|
L corepack|install-toolchain|enable prepare
N pnpm|other|1|--dir,--filter,--workspace-root,-C,-F,-w
N pnpm run|other|0|
L pnpm run|compile-js|build compile bundle dist
L pnpm run|test-js|test tests test-node test-browser-no-install smoketest-no-compile
L pnpm run|lint|lint typecheck format
L pnpm run|publish|publish
L pnpm run|install-deps|preinstall install
N pnpm exec|other|0|
L pnpm exec|test-js|jest vitest playwright cypress
L pnpm exec|lint|tsc eslint prettier
L pnpm exec|compile-js|esbuild vite webpack rollup
N pnpm dlx|other|0|
L pnpm dlx|test-js|jest vitest
L pnpm dlx|lint|tsc eslint prettier
L pnpm dlx|compile-js|esbuild vite
L pnpm|install-deps|install i add remove update up dedupe prune fetch import
L pnpm|test-js|test
L pnpm|publish|publish deploy
L pnpm|compile-js|build compile
L pnpm|lint|lint typecheck format
CI_ROUTER_PHASE_TABLE_EOF
CLKTCK=$(getconf CLK_TCK 2>/dev/null)
case "$CLKTCK" in ''|*[!0-9]*|0) CLKTCK=100 ;; esac
PROFILE_REPORT=${CI_ROUTER_PROFILE_REPORT_SEC:-15}
case "$PROFILE_REPORT" in ''|*[!0-9]*|0) PROFILE_REPORT=15 ;; esac

profile_cpu_pct() {
  current=$(awk '/^cpu / {
    if (NF >= 9) {
      bad = 0; line = ""
      for (i = 2; i <= 9; i++) { if ($i !~ /^[0-9]+$/) bad = 1; line = line (i > 2 ? " " : "") $i }
      if (!bad) print line
    }
    exit
  }' "$PROCFS/stat" 2>/dev/null)
  [ -n "$current" ] || { echo "null null null"; return; }
  previous=$(cat "$PROFILE_DIR/previous-cpu" 2>/dev/null)
  # "BUSY IOWAIT STEAL" in percent of the interval's CPU time (#508; steal is the 8th jiffy column). All null when the interval cannot be measured, never 0.
  awk -v c="$current" -v p="$previous" 'BEGIN {
    nc = split(c, cv, " "); np = split(p, pv, " ")
    if (nc != 8 || np != 8) { print "null null null"; exit }
    total = 0
    for (i = 1; i <= 8; i++) {
      if (cv[i] !~ /^[0-9]+$/ || pv[i] !~ /^[0-9]+$/ || cv[i] + 0 < pv[i] + 0) { print "null null null"; exit }
      d[i] = cv[i] - pv[i]; total += d[i]
    }
    if (total <= 0) { print "null null null"; exit }
    v = 100 * (total - d[4] - d[5]) / total
    if (v < 0) v = 0; if (v > 100) v = 100
    w = 100 * d[5] / total
    if (w < 0) w = 0; if (w > 100) w = 100
    st = 100 * d[8] / total
    if (st < 0) st = 0; if (st > 100) st = 100
    printf "%.1f %.1f %.1f", v, w, st
  }'
  # Even a counter reset advances the baseline: the next point is a delta from this whole-lifetime
  # observation, never from the job-only file used for the final telemetry.
  printf '%s
' "$current" > "$PROFILE_DIR/previous-cpu.tmp.$$"
  mv "$PROFILE_DIR/previous-cpu.tmp.$$" "$PROFILE_DIR/previous-cpu"
}
profile_mem_pct() {
  value=$(awk '
    /^MemTotal:/ { t = $2 }
    /^MemAvailable:/ { a = $2 }
    END {
      if (t !~ /^[0-9]+$/ || a !~ /^[0-9]+$/ || t + 0 <= 0) { print "null"; exit }
      v = 100 * (t - a) / t
      if (v < 0) v = 0; if (v > 100) v = 100
      printf "%.1f", v
    }' "$PROCFS/meminfo" 2>/dev/null)
  # Some awk implementations skip END when opening the input fails.
  [ -n "$value" ] || value=null
  printf '%s' "$value"
}
profile_offset_ms() {
  awk -v start="$START_MS" -v now="$(now_ms)" -v last="$(cat "$PROFILE_DIR/last-offset" 2>/dev/null)" 'BEGIN {
    if (start !~ /^[0-9]+$/ || now !~ /^[0-9]+$/) {
      # A mid-run clock read failure must not reuse an idempotency key and drop later observations.
      if (last ~ /^[0-9]+$/) printf "%d", last + 1; else print 0
      exit
    }
    offset = now - start
    if (offset < 0) offset = 0
    # Strictly increasing offsets double as server-side idempotency keys, even on a coarse clock.
    if (last ~ /^[0-9]+$/ && offset <= last) offset = last + 1
    printf "%d", offset
  }'
}
# Mean "cpu MHz" of /proc/cpuinfo, in whole MHz; "null" when there is none (arm64, many VMs), never 0.
profile_cpu_mhz() {
  value=$(awk -F: '
    $1 ~ /^cpu MHz[[:space:]]*$/ && $2 ~ /^[[:space:]]*[0-9]+([.][0-9]+)?[[:space:]]*$/ {
      v = $2 + 0
      if (v > 0 && v <= 100000) { sum += v; n++ }
    }
    END { if (n > 0) printf "%.0f", sum / n }' "$PROCFS/cpuinfo" 2>/dev/null)
  [ -n "$value" ] || value=null
  printf '%s' "$value"
}
# Network (#345): cumulative bytes received and transmitted since boot, "RX TX", over the interfaces
# that can leave the host (fields 2 and 10 of /proc/net/dev; loopback and container-internal bridges
# are left out, they would count the same bytes twice). Cumulative on purpose: a lost or replayed
# sample cannot skew a counter. "null null" where /proc/net/dev is unreadable or has no interface.
net_bytes() {
  value=$(awk '
    NR > 2 {
      sub(":", " ")
      if ($1 == "lo" || $1 ~ /^(docker|br-|veth|virbr|cni|flannel)/) next
      if ($2 ~ /^[0-9]+$/ && $10 ~ /^[0-9]+$/) { rx += $2; tx += $10; seen = 1 }
    }
    END { if (seen) printf "%.0f %.0f", rx, tx }' "$PROCFS/net/dev" 2>/dev/null)
  [ -n "$value" ] || value="null null"
  printf '%s' "$value"
}
# Disk (#508): cumulative reads/writes completed, sectors read/written and milliseconds spent doing
# I/O, "RO WO RS WS MS", summed over whole-disk block devices only: sd*, vd*, xvd*, hd*, nvme*n* and
# mmcblk* (a partition would count its bytes twice; loop, ram, zram, dm, md and optical devices are not
# the VM's disk). Fields 4, 6, 8, 10 and 13 of /proc/diskstats. A row that is short or not numeric is
# skipped, so a partial file still yields what it can; "null" x5 where nothing is readable.
# Cumulative, like the network counters, so a lost or replayed sample cannot skew a delta.
disk_counters() {
  value=$(awk '
    $3 ~ /^(sd[a-z]+|vd[a-z]+|xvd[a-z]+|hd[a-z]+|nvme[0-9]+n[0-9]+|mmcblk[0-9]+)$/ {
      if ($4 ~ /^[0-9]+$/ && $6 ~ /^[0-9]+$/ && $8 ~ /^[0-9]+$/ && $10 ~ /^[0-9]+$/ && $13 ~ /^[0-9]+$/) {
        ro += $4; rs += $6; wo += $8; ws += $10; ms += $13; seen = 1
      }
    }
    END { if (seen) printf "%.0f %.0f %.0f %.0f %.0f", ro, wo, rs, ws, ms }' "$PROCFS/diskstats" 2>/dev/null)
  [ -n "$value" ] || value="null null null null null"
  printf '%s' "$value"
}
# The class of what the job's processes are doing since the last sample, or "-" (none known). Always a
# word of lowercase letters and hyphens; the server keeps it only for a team that has run phases on.
profile_phase() {
  [ "$1" = true ] && [ -s "$PROFILE_DIR/phase-table" ] || { printf -- '-'; return; }
  value=$({ cat "$PROFILE_DIR/phase-prev" 2>/dev/null; echo '@@'; cat "$PROCFS"/[0-9]*/stat 2>/dev/null; } |
    awk -v TABLE="$PROFILE_DIR/phase-table" -v OUT="$PROFILE_DIR/phase-prev.new" -v P="$PROCFS" -v INTERVAL="$INTERVAL" -v CLKTCK="$CLKTCK" -f "$PROFILE_DIR/phase.awk" 2>/dev/null)
  if [ -f "$PROFILE_DIR/phase-prev.new" ]; then mv "$PROFILE_DIR/phase-prev.new" "$PROFILE_DIR/phase-prev"; fi
  case "$value" in ''|*[!a-z-]*) value=- ;; esac
  case "$value" in ??????????????????????????????????*) value=- ;; esac
  printf '%s' "$value"
}
sample_profile() {
  sequence=$(cat "$PROFILE_DIR/sequence" 2>/dev/null)
  case "$sequence" in ''|*[!0-9]*) sequence=0 ;; esac
  sequence=$((sequence + 1))
  offset=$(profile_offset_ms)
  printf '%s
' "$offset" > "$PROFILE_DIR/last-offset"
  name=$(printf 'sample.%010d' "$sequence")
  cpuio=$(profile_cpu_pct)
  iowait=${cpuio#* }; steal=${iowait#* }; iowait=${iowait%% *}
  # One line per sample: OFFSET CPU MEM ACTIVE RX TX IOWAIT RO WO RS WS MS STEAL MHZ PHASE
  printf '%s %s %s %s %s %s %s %s %s %s
' "$offset" "${cpuio%% *}" "$(profile_mem_pct)" "$1" "$(net_bytes)" "$iowait" "$(disk_counters)" "$steal" "$(profile_cpu_mhz)" "$(profile_phase "$1")" > "$PROFILE_DIR/$name.tmp.$$"
  mv "$PROFILE_DIR/$name.tmp.$$" "$PROFILE_DIR/$name"
  # Counted only once the sample exists: a sampler killed mid-sample leaves the counter where it was, so
  # "taken" never exceeds what was written (the final sample then reuses that number).
  printf '%s
' "$sequence" > "$PROFILE_DIR/sequence"
}
sample() {
  if worker_running; then active=true; sample_cpu; else active=false; fi
  sample_profile "$active"
  sample_peaks
}

# The JSON member for a sample's class, or nothing: only lowercase letters and hyphens ever pass.
phase_field() {
  case "$1" in
    ''|-|*[!a-z-]*) ;;
    *) printf ',"phase":"%s"' "$1" ;;
  esac
}
guest_startup_field() {
  [ -f "$MARKS" ] || return 0
  marks=$(
    {
      { timeout -k 1 1 dd "if=$MARKS" iflag=nonblock,nofollow bs=257 count=1 status=none 2>/dev/null || printf '?' >&3; } |
        LC_ALL=C tr -c 'a-z0-9. \n\t' '?'
    } 3>&1 && printf .
  ) || return 0
  case "$marks" in *'?'*) return 0 ;; esac
  [ "${#marks}" -le 257 ] || return 0
  snapshot=$(printf '%s' "${marks%.}" | awk -v up0="$UP0" '
    function decimal(n) { return n ~ /^[0-9]+([.][0-9]+)?$/ }
    function milliseconds(n) { return sprintf("%.0f", n * 1000) }
    function offset(n, ms) {
      ms = milliseconds(n - up0)
      return (n + 0 < up0 + 0 || ms + 0 > 86400000) ? "null" : ms
    }
    BEGIN { listener = worker = "null" }
    NF {
      if (NF != 2 || !decimal($2) || ($1 != "up" && $1 != "start" && $1 != "end") || seen[$1]++) bad = 1
      else if ($1 == "up") listener = offset($2)
      else if ($1 == "start") worker = offset($2)
    }
    END {
      if (bad || !decimal(up0) || up0 + 0 > 10000000) exit
      if (listener != "null" && worker != "null" && listener + 0 > worker + 0) exit
      printf "%s %s %s", milliseconds(up0), listener, worker
    }') || return 0
  set -- $snapshot
  [ "$#" -eq 3 ] || return 0
  printf ',"guestStartup":{"v":1,"uptimeAtWrapperStartMs":%s,"listenerFirstSeenOffsetMs":%s,"workerFirstSeenOffsetMs":%s%s}' "$1" "$2" "$3" "$DPKG_WAIT"
}
# A single writer avoids overlapping heartbeat requests. At job end the wrapper sends it USR1: a tick's
# sleep is a background child it waits for, so the signal ends a sleeping heartbeat at once, while one
# in the middle of a post finishes that post first (a trap waits for the foreground command), so no curl
# child is left running beside the final flush.
post_profiles() (
  manifest="$PROFILE_DIR/batch"
  : > "$manifest" || exit 1
  count=0
  for file in "$PROFILE_DIR"/sample.*; do
    [ -f "$file" ] || continue
    # sample.*.tmp.$$ is still being written/renamed by the sampler, never a completed observation.
    case "$file" in *.tmp.*) continue ;; esac
    printf '%s
' "$file" >> "$manifest"
    count=$((count + 1))
    [ "$count" -lt 120 ] || break
  done
  if [ "$count" -eq 0 ]; then rm -f "$manifest"; exit 0; fi
  BODY=$(
    printf '{"kind":"samples","samples":['
    separator=
    while IFS= read -r file; do
      IFS=' ' read -r offset cpu memory active netrx nettx iowait dro dwo drs dws dms steal mhz phase < "$file"
      printf '%s{"offsetMs":%s,"cpuPct":%s,"memPct":%s,"jobActive":%s,"netRxBytes":%s,"netTxBytes":%s,"ioWaitPct":%s,"diskReadOps":%s,"diskWriteOps":%s,"diskReadSectors":%s,"diskWriteSectors":%s,"diskBusyMs":%s,"stealPct":%s,"cpuMhz":%s%s}' "$separator" "$offset" "$cpu" "$memory" "$active" "${netrx:-null}" "${nettx:-null}" "${iowait:-null}" "${dro:-null}" "${dwo:-null}" "${drs:-null}" "${dws:-null}" "${dms:-null}" "${steal:-null}" "${mhz:-null}" "$(phase_field "$phase")"
      separator=,
    done < "$manifest"
    printf ']'
    if [ "${1:-}" = startup ]; then guest_startup_field; fi
    printf '}'
  )
  if curl -fsS -m 10 -X POST "$CIROUTER_TELEMETRY_URL" \
    -H "Authorization: Bearer $TELEMETRY_TOKEN" \
    -H 'Content-Type: application/json' \
    -d "$BODY"
  then
    while IFS= read -r file; do rm -f "$file"; done < "$manifest"
    result=0
  else
    result=1
  fi
  rm -f "$manifest"
  exit "$result"
)
(
  trap 'exit 0' USR1
  ticks=0
  while [ ! -f "$PROFILE_DIR/stop" ]; do
    sleep 1 &
    wait $!
    [ ! -f "$PROFILE_DIR/stop" ] || break
    ticks=$((ticks + 1))
    if [ "$ticks" -ge "$PROFILE_REPORT" ]; then ticks=0; post_profiles startup || true; fi
  done
) >/dev/null 2>&1 &
HEARTBEAT=$!

# A JSON number or null: anything that is not a plain non-negative decimal.
num() {
  case "$1" in
    ''|*[!0-9.]*|*.*.*|.*|*.|0[0-9]*[0-9]) echo null ;;
    *) echo "$1" ;;
  esac
}

OOM0=$(awk '/^oom_kill /{print $2}' "$PROCFS/vmstat" 2>/dev/null)
# OOM kills since this wrapper started, as a JSON number or null (never 0 for "unknown").
oom_delta() {
  oom_now=$(awk '/^oom_kill /{print $2}' "$PROCFS/vmstat" 2>/dev/null)
  case "$OOM0$oom_now" in ''|*[!0-9]*) echo null; return ;; esac
  if [ -n "$OOM0" ] && [ -n "$oom_now" ] && [ "$oom_now" -ge "$OOM0" ]; then
    echo $((oom_now - OOM0))
  else
    echo null
  fi
}
# Memory high-water % = 1 - min(MemAvailable)/MemTotal over the samples so far; empty when unknown.
mem_peak_pct() {
  awk '
  FNR == NR { if ($1 == "MemTotal:") t = $2; next }
  $1 ~ /^[0-9]+$/ && (m == "" || $1 + 0 < m + 0) { m = $1 }
  END { if (t + 0 > 0 && m != "") { v = 100 * (t - m) / t; if (v < 0) v = 0; if (v > 100) v = 100; printf "%.1f", v } }
  ' "$PROCFS/meminfo" "$MEM" 2>/dev/null
}
mem_total_mb() { awk '/^MemTotal:/{printf "%d", $2 / 1024}' "$PROCFS/meminfo" 2>/dev/null; }

( while :; do sample; sleep "$INTERVAL"; done ) >/dev/null 2>&1 &
SAMPLER=$!

# Phase marks (#215), for the router's overhead report: seconds since this wrapper started, from the
# VM's own monotonic /proc/uptime (no clock agreement with the router needed). UP0 is the uptime now,
# so it is also how long the kernel has been up (null where /proc/uptime is unreadable or not the
# VM's). A watcher notes when the runner listener appears (the JIT config is applied as it starts),
# when the job's Runner.Worker appears, and when it is gone again. It only reads.
mark() { printf '%s %s\n' "$1" "$(uptime_now)" >> "$MARKS"; }
(
  up=0; started=0; ended=0
  while :; do
    seen_listener=0; seen_worker=0
    for comm_file in "$PROCFS"/[0-9]*/comm; do
      read -r comm 2>/dev/null < "$comm_file" || continue
      case "$comm" in Runner.Listener) seen_listener=1 ;; Runner.Worker) seen_worker=1 ;; esac
    done
    if [ "$up" = 0 ] && [ "$seen_listener" = 1 ]; then mark up; up=1; fi
    if [ "$seen_worker" = 1 ]; then
      if [ "$started" = 0 ]; then mark start; started=1; fi
    elif [ "$started" = 1 ] && [ "$ended" = 0 ]; then mark end; ended=1; fi
    if [ "$started" = 0 ]; then sleep "${CI_ROUTER_MARK_FAST_SEC:-0.1}"; else sleep "${CI_ROUTER_MARK_SEC:-1}"; fi
  done
) >/dev/null 2>&1 &
MARKER=$!

# Job admission: the runner runs this hook before any step of the job it is actually handed (a JIT
# runner only carries the job's shared labels, so it can receive another queued job). The policy
# snapshot is not a secret; no snapshot means the hook refuses public-repository jobs. A refusal kills the
# job's Runner.Worker (failing the hook step alone would still let "if: always()" steps run), so the listener
# reports the job failed and exits; this wrapper never restarts it (no loop below), posts telemetry and powers off.
cat > ci-router-job-started.cjs <<'CI_ROUTER_HOOK_EOF'
'use strict';
var fs = require('fs');

function readText(file) {
  try {
    return fs.readFileSync(file, 'utf8');
  } catch (e) {
    return null;
  }
}

function parsePolicy(text) {
  if (!text) return null;
  try {
    var wire = JSON.parse(Buffer.from(text.trim(), 'base64').toString('utf8'));
    if (!wire || wire.v !== 1 || typeof wire.m !== 'string' || !Array.isArray(wire.u)) return null;
    var users = [];
    for (var i = 0; i < wire.u.length; i++) {
      var u = wire.u[i];
      if (!Array.isArray(u) || typeof u[0] !== 'string' || typeof u[1] !== 'string') return null;
      users.push({ id: u[0], login: u[1].toLowerCase() });
    }
    return { mode: wire.m, users: users };
  } catch (e) {
    return null;
  }
}

function isPrivate(eventText) {
  try {
    var event = JSON.parse(eventText);
    return !!event && !!event.repository && event.repository.private === true;
  } catch (e) {
    return false;
  }
}

function decide(env, eventText, policy) {
  if (eventText && isPrivate(eventText)) return { ok: true };
  if (!policy) return { ok: false, why: 'this runner was given no public repository policy' };
  if (policy.mode === 'anyone') return { ok: true };
  if (policy.mode !== 'allowlist') {
    return { ok: false, why: 'public repository policy: ' + (policy.mode === 'off' ? 'off' : 'unknown') };
  }
  var actorId = env.GITHUB_ACTOR_ID || '';
  var triggering = (env.GITHUB_TRIGGERING_ACTOR || '').toLowerCase();
  var idOk = !!actorId && policy.users.some(function (u) { return u.id === actorId; });
  var loginOk = !!triggering && policy.users.some(function (u) { return u.login === triggering; });
  if (!idOk) return { ok: false, why: 'public repository policy: the run author is not on the allowed users list' };
  if (!loginOk) return { ok: false, why: 'public repository policy: the user who started the run is not on the allowed users list' };
  return { ok: true };
}

// Tested-commit capture (run identity). JOB-REPORTED evidence for duplicate-run analysis, never
// authoritative: a job step can overwrite the file. It has its own try/catch and runs before the
// verdict, so an admitted and a refused job are both recorded, and nothing here can change the
// verdict, the output or the exit code (a missing or unwritable path is ignored). Two lines: the
// commit GITHUB_SHA and the ref GITHUB_REF; the wrapper validates both before it reports them.
// A value with a line break is dropped whole: it must not split into the file's other line.
function oneLine(value) {
  var v = String(value || '');
  if (v.indexOf(String.fromCharCode(10)) >= 0 || v.indexOf(String.fromCharCode(13)) >= 0) return '';
  return v;
}

function captureTested(env, file) {
  if (!file) return;
  var sha = oneLine(env.GITHUB_SHA).slice(0, 100);
  var ref = oneLine(env.GITHUB_REF).slice(0, 300);
  fs.writeFileSync(file, [sha, ref].join(String.fromCharCode(10)) + String.fromCharCode(10));
}

try {
  captureTested(process.env, process.argv[3]);
} catch (e) {
  // ignored on purpose
}

try {
  var env = process.env;
  var eventText = env.GITHUB_EVENT_PATH ? readText(env.GITHUB_EVENT_PATH) : null;
  var verdict = decide(env, eventText, parsePolicy(readText(process.argv[2])));
  if (!verdict.ok) {
    console.error('ci-router: this job was not approved to run on ci-router runners (' + verdict.why + '). If this is unexpected, change the public repositories setting in the ci-router dashboard.');
    process.exit(1);
  }
  console.log('ci-router: job admitted (' + (env.GITHUB_REPOSITORY || 'unknown repository') + ')');
} catch (e) {
  console.error('ci-router: could not check this job, so it was not approved to run on ci-router runners.');
  process.exit(1);
}
CI_ROUTER_HOOK_EOF
cat > ci-router-job-started.sh <<'CI_ROUTER_HOOK_SHIM_EOF'
#!/bin/sh
# ci-router job-started hook (runs before any workflow step; see packages/runner/src/admission.ts).
FLUSH=3
D=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
if [ -r "$D/ci-router-docker-note" ]; then cat "$D/ci-router-docker-note" 2>/dev/null; fi

pid_comm() {
  if [ -r "/proc/$1/comm" ]; then cat "/proc/$1/comm" 2>/dev/null; else ps -o comm= -p "$1" 2>/dev/null; fi
}
pid_ppid() {
  if [ -r "/proc/$1/stat" ]; then
    sed -e 's/^.*) //' "/proc/$1/stat" 2>/dev/null | cut -d' ' -f2
  else
    ps -o ppid= -p "$1" 2>/dev/null | tr -d ' '
  fi
}
# SIGKILL the Runner.Worker this hook runs under. Returns 1 when none is found among the ancestors.
# CIROUTER_HOOK_WALK_STOP_PID (tests only, see admission.ts): never look at that pid or above it.
stop_worker() {
  p=$PPID
  i=0
  while [ "$i" -lt 12 ] && [ "$p" -gt 1 ] 2>/dev/null; do
    if [ -n "$CIROUTER_HOOK_WALK_STOP_PID" ] && [ "$p" = "$CIROUTER_HOOK_WALK_STOP_PID" ]; then
      return 1
    fi
    c=$(pid_comm "$p")
    c=${c##*/}
    if [ "$c" = "Runner.Worker" ]; then
      kill -KILL "$p" 2>/dev/null
      return 0
    fi
    p=$(pid_ppid "$p")
    i=$((i + 1))
  done
  return 1
}
refuse() {
  echo "ci-router: stopping this job, no step will run." >&2
  sleep "$FLUSH"
  if ! stop_worker; then
    echo "ci-router: could not find the runner's job process to stop; failing the job." >&2
  fi
  exit 1
}

# Runner 2.338.2 bundles native node24 and node24_alpine; Ubuntu needs the native binary.
NODE="$D/externals/node24/bin/node"
if [ -z "$NODE" ] || [ ! -x "$NODE" ]; then
  echo "ci-router: could not check this job (no Node in the runner), so it was not approved to run on ci-router runners." >&2
  refuse
fi
if "$NODE" "$D/ci-router-job-started.cjs" "$D/ci-router-admission" "$D/ci-router-tested"; then
  exit 0
fi
refuse
CI_ROUTER_HOOK_SHIM_EOF
chmod 0755 ci-router-job-started.sh
rm -f ci-router-admission ci-router-tested
TESTED="$PWD/ci-router-tested"
if [ -n "$ADMISSION" ]; then printf '%s' "$ADMISSION" > ci-router-admission; fi
export ACTIONS_RUNNER_HOOK_JOB_STARTED="$PWD/ci-router-job-started.sh"

# D19 cache pipeline (packages/runner/src/cache-steps.ts). Fail open: a failing step leaves the admission
# shim registered and the runner untouched. The slow steps run later, in the chain (CACHE_START_SCRIPT).
CD=$PWD
CACHE_ON=false; C_HOOK=false; CACHE_GO=false
C_STAGE=none
CHAIN=
CPG=
CB_OPTS=
rm -f ci-router-cache-ready ci-router-cache-upgraded ci-router-cache-claims ci-router-cache-default.env ci-router-cache-hook.sh ci-router-cache-off ci-router-cache-chain.sh
# Run a command with a deadline (seconds): its status, or 124/137 on a timeout, 127 without timeout.
# CI_ROUTER_CACHE_TIMEOUT_BIN names the binary (tests use it to hide timeout); unset in production.
# CB_OPTS (always initialised by the caller; empty unless the chain sets it) holds extra timeout options: the
# worker start runs with --foreground so the worker stays in the chain's process group, not in a group of timeout's own.
cache_bound() {
  cb_s=$1; shift
  cb_o=$(printenv CI_ROUTER_CACHE_STEP_SEC 2>/dev/null)
  case "$cb_o" in ''|*[!0-9]*|0) ;; *) cb_s=$cb_o ;; esac
  cb_t=$(printenv CI_ROUTER_CACHE_TIMEOUT_BIN 2>/dev/null)
  [ -n "$cb_t" ] || cb_t=timeout
  command -v "$cb_t" >/dev/null 2>&1 || return 127
  "$cb_t" $CB_OPTS -k 2 "$cb_s" "$@"
}
# Is any live (non-zombie) process in process group $1?
cache_group_alive() {
  ps -ax -o pgid= -o stat= 2>/dev/null | awk -v g="$1" '$1 == g && $2 !~ /^Z/ { f = 1 } END { exit !f }'
}
# CPG: the worker's group id, validated: a plain number above 1, and not this shell's own group.
cache_valid_group() {
  case "$CPG" in ''|*[!0-9]*|0|1) CPG=; return 1 ;; esac
  cv_own=$(ps -o pgid= -p $$ 2>/dev/null | tr -d ' ')
  [ "$CPG" != "$cv_own" ] || { CPG=; return 1; }
  return 0
}
# Guarantee the worker's group is empty: TERM, then KILL after a short grace.
cache_kill_group() {
  cache_valid_group || return 0
  cache_group_alive "$CPG" || return 0
  ck_k=$(printenv CI_ROUTER_CACHE_KILL_SEC 2>/dev/null)
  case "$ck_k" in ''|*[!0-9]*) ck_k=2 ;; esac
  ck_max=$((ck_k * 10))
  for ck_sig in TERM KILL; do
    kill -s "$ck_sig" -- "-$CPG" 2>/dev/null || true
    ck_w=0
    while cache_group_alive "$CPG" && [ "$ck_w" -lt "$ck_max" ]; do sleep 0.1; ck_w=$((ck_w + 1)); done
    cache_group_alive "$CPG" || return 0
  done
  return 0
}
# Stop the worker for good: a bounded stop, then make sure nothing is left whatever the stop said.
cache_stop_worker_now() {
  if [ -x "$CD/ci-router-cache-worker" ]; then
    cache_bound 10 "$CD/ci-router-cache-worker" stop >/dev/null 2>&1 </dev/null || true
  fi
  cache_kill_group
  return 0
}

cache_prepare() {
  C_STAGE=claims
  claims=$(printf '%s' "$CACHE_BOOT" | base64 -d 2>/dev/null | sed -n 's/.*"repositoryId":\([0-9][0-9]*\),"runId":\([0-9][0-9]*\),"runAttempt":\([0-9][0-9]*\).*/\1 \2 \3/p')
  [ -n "$claims" ] || return 1
  printf '%s\n' "$claims" > ci-router-cache-claims || return 1

  C_STAGE=hook
  # The absolute install dir is baked into the hook (single-quoted); see CACHE_HOOK_BODY.
  ch_dir=$(printf '%s' "$CD" | sed "s/'/'\\\\''/g") || return 1
  [ -n "$ch_dir" ] || return 1
  {
    printf "#!/bin/sh\nD='%s'\n" "$ch_dir"
    cat <<'CI_ROUTER_CACHE_HOOK_EOF'
# ci-router cache job-started hook (D19, packages/runner/src/cache-steps.ts).
set +e
CD=$D
CB_OPTS=
CPG=$(printenv CI_ROUTER_CACHE_PGID 2>/dev/null)
# Run a command with a deadline (seconds): its status, or 124/137 on a timeout, 127 without timeout.
# CI_ROUTER_CACHE_TIMEOUT_BIN names the binary (tests use it to hide timeout); unset in production.
# CB_OPTS (always initialised by the caller; empty unless the chain sets it) holds extra timeout options: the
# worker start runs with --foreground so the worker stays in the chain's process group, not in a group of timeout's own.
cache_bound() {
  cb_s=$1; shift
  cb_o=$(printenv CI_ROUTER_CACHE_STEP_SEC 2>/dev/null)
  case "$cb_o" in ''|*[!0-9]*|0) ;; *) cb_s=$cb_o ;; esac
  cb_t=$(printenv CI_ROUTER_CACHE_TIMEOUT_BIN 2>/dev/null)
  [ -n "$cb_t" ] || cb_t=timeout
  command -v "$cb_t" >/dev/null 2>&1 || return 127
  "$cb_t" $CB_OPTS -k 2 "$cb_s" "$@"
}
# Is any live (non-zombie) process in process group $1?
cache_group_alive() {
  ps -ax -o pgid= -o stat= 2>/dev/null | awk -v g="$1" '$1 == g && $2 !~ /^Z/ { f = 1 } END { exit !f }'
}
# CPG: the worker's group id, validated: a plain number above 1, and not this shell's own group.
cache_valid_group() {
  case "$CPG" in ''|*[!0-9]*|0|1) CPG=; return 1 ;; esac
  cv_own=$(ps -o pgid= -p $$ 2>/dev/null | tr -d ' ')
  [ "$CPG" != "$cv_own" ] || { CPG=; return 1; }
  return 0
}
# Guarantee the worker's group is empty: TERM, then KILL after a short grace.
cache_kill_group() {
  cache_valid_group || return 0
  cache_group_alive "$CPG" || return 0
  ck_k=$(printenv CI_ROUTER_CACHE_KILL_SEC 2>/dev/null)
  case "$ck_k" in ''|*[!0-9]*) ck_k=2 ;; esac
  ck_max=$((ck_k * 10))
  for ck_sig in TERM KILL; do
    kill -s "$ck_sig" -- "-$CPG" 2>/dev/null || true
    ck_w=0
    while cache_group_alive "$CPG" && [ "$ck_w" -lt "$ck_max" ]; do sleep 0.1; ck_w=$((ck_w + 1)); done
    cache_group_alive "$CPG" || return 0
  done
  return 0
}
# Stop the worker for good: a bounded stop, then make sure nothing is left whatever the stop said.
cache_stop_worker_now() {
  if [ -x "$CD/ci-router-cache-worker" ]; then
    cache_bound 10 "$CD/ci-router-cache-worker" stop >/dev/null 2>&1 </dev/null || true
  fi
  cache_kill_group
  return 0
}

# One diagnostic line for the job log. It is written by a child under a deadline with its failure ignored, and only
# after the fallback or the upgrade is complete: a closed or full log pipe can then neither kill nor hold this hook
# (a builtin printf would take SIGPIPE or block in the hook itself). Without the timeout binary there is simply no line.
hook_say() {
  cache_bound 2 printf 'ci-router: cache %s\n' "$1" 2>/dev/null </dev/null || true
}
# The non-secret claims the wrapper copied out of the cache token: repository id, run id, attempt.
claims_ok() {
  a=; b=; c=
  read -r a b c < "$D/ci-router-cache-claims" 2>/dev/null || return 1
  case "$a$b$c" in ''|*[!0-9]*) return 1 ;; esac
  [ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ]
}
# No upgrade: stop the worker and drop the marker, so nothing can reach it later. A patched runner no
# longer marks node steps as cache service v2, so the flag is set here and GitHub's cache keeps working.
# When $GITHUB_ENV is not a writable file the flag cannot be set (a patched runner then has neither a cache
# URL nor the flag); that case also breaks the rest of the job's environment, and the trial measures it.
# $1 is one closed literal from the list below, printed (best effort, last) so the job log says why the job
# runs on GitHub's cache. It is never built from a value: no environment, id, URL, key or stderr reaches it.
no_upgrade() {
  nu_r=$1
  case "$nu_r" in
    no_github_env|default_write_failed|marker_missing|claims_missing|assembly_not_loaded|claim_repository_absent|claim_run_absent|claim_attempt_absent|claim_repository_mismatch|claim_run_mismatch|claim_attempt_mismatch|worker_env_no_key|worker_env_no_ping|worker_env_no_bridge|worker_env_no_candidate_socket_present|worker_env_refresh_unavailable|worker_env_timeout|worker_env_other|worker_env_empty|worker_env_format|key_extract_failed|env_append_failed) ;;
    *) nu_r=other ;;
  esac
  cache_stop_worker_now
  rm -f "$D/ci-router-cache-ready" || true
  if [ -f "$GITHUB_ENV" ]; then
    cache_bound 5 sh -c 'printf "ACTIONS_CACHE_SERVICE_V2=true\n" >> "$1"' sh "$GITHUB_ENV" >/dev/null 2>&1 </dev/null || true
  fi
  hook_say "default ($nu_r)"
  exit 0
}

# Does the job's worker process have the assembly now in place mapped? The chain swaps the patched copy in with
# one atomic rename and the runner maps Runner.Worker.dll when it starts the worker, so a worker started before the
# swap maps an inode that is no longer the file's (the kernel lists it "(deleted)"), and one started after maps the
# patched file: only then does the inode in /proc/<pid>/maps equal the inode of the file in place. The worker is the
# nearest ancestor whose comm is exactly Runner.Worker (the hook runs as its child). CI_ROUTER_CACHE_MAPS names a file in
# maps format instead (tests only; the hook's environment is the runner worker's, which workflow content cannot set).
loaded_patched() {
  lp_i=$(ls -i "$D/bin/Runner.Worker.dll" 2>/dev/null | awk '{ print $1; exit }')
  case "$lp_i" in ''|*[!0-9]*) return 1 ;; esac
  lp_m=$(printenv CI_ROUTER_CACHE_MAPS 2>/dev/null)
  if [ -z "$lp_m" ]; then
    lp_p=$PPID
    lp_n=0
    lp_c=
    while [ "$lp_n" -lt 12 ] && [ "$lp_p" -gt 1 ] 2>/dev/null; do
      lp_c=$(cat "/proc/$lp_p/comm" 2>/dev/null)
      [ "$lp_c" = "Runner.Worker" ] && break
      lp_p=$(sed -e 's/^.*) //' "/proc/$lp_p/stat" 2>/dev/null | cut -d' ' -f2)
      lp_n=$((lp_n + 1))
    done
    [ "$lp_c" = "Runner.Worker" ] || return 1
    lp_m="/proc/$lp_p/maps"
  fi
  awk -v i="$lp_i" '$5 == i && $6 ~ /\/Runner\.Worker\.dll$/ { f = 1 } END { exit !f }' "$lp_m" 2>/dev/null
}

if [ "$1" = "--dry-run" ]; then
  claims_ok && [ -x "$D/ci-router-job-started.sh" ] && exit 0
  exit 1
fi

# Admission first. A refusal kills the job's worker process itself; the cache worker goes with it,
# and the refusal status is returned whatever the cleanup does.
rc=0
"$D/ci-router-job-started.sh" || rc=$?
if [ "$rc" -ne 0 ]; then
  cache_stop_worker_now
  exit "$rc"
fi

# The chain already ended without a cache (a step failed and the original assembly is back). A job worker that
# started in the short window between the swap and the restore runs on the patched assembly, which no longer sets
# the v2 flag, so the fallback flag is written as on every other no-upgrade branch (the stock runner sets the same
# value itself, so on the original assembly it changes nothing).
if [ -e "$D/ci-router-cache-off" ]; then
  if [ -f "$GITHUB_ENV" ]; then
    cache_bound 5 sh -c 'printf "ACTIONS_CACHE_SERVICE_V2=true\n" >> "$1"' sh "$GITHUB_ENV" >/dev/null 2>&1 </dev/null || true
  fi
  # The chain left its failed step in the off file: one of four closed literals (never a value), so the job log says
  # why the job runs on GitHub's cache.
  off_stage=$(cache_bound 2 cat "$D/ci-router-cache-off" 2>/dev/null </dev/null)
  case "$off_stage" in
    firewall|worker|patch|swap) hook_say "default (chain_$off_stage)" ;;
  esac
  exit 0
fi

# The default goes in first, whatever happens next.
[ -n "$GITHUB_ENV" ] || no_upgrade no_github_env
# Both $GITHUB_ENV writes run under a deadline: opening a FIFO or a stalled mount can block forever, and
# a hook that never returns would hold the job back. The shell does the open inside the bounded child.
cache_bound 5 sh -c 'cat "$1" >> "$2"' sh "$D/ci-router-cache-default.env" "$GITHUB_ENV" >/dev/null 2>&1 </dev/null || no_upgrade default_write_failed

# Upgrade only if the marker exists, this job's worker loaded the patched assembly, the claims match this job, and the
# worker answers. The chain runs beside the listener: a marker that is not there yet, or an assembly the job's worker
# loaded before the swap, is the same outcome as a failed step, the job runs on GitHub's cache.
[ -f "$D/ci-router-cache-ready" ] || no_upgrade marker_missing
loaded_patched || no_upgrade assembly_not_loaded
claims_ok || no_upgrade claims_missing
# One comparison per field, so the reason names the field and never a value; a field the runner did not pass at all
# is told apart from one that differs, because the two have different fixes.
[ -n "$GITHUB_REPOSITORY_ID" ] || no_upgrade claim_repository_absent
[ "$a" = "$GITHUB_REPOSITORY_ID" ] || no_upgrade claim_repository_mismatch
[ -n "$GITHUB_RUN_ID" ] || no_upgrade claim_run_absent
[ "$b" = "$GITHUB_RUN_ID" ] || no_upgrade claim_run_mismatch
[ -n "$GITHUB_RUN_ATTEMPT" ] || no_upgrade claim_attempt_absent
[ "$c" = "$GITHUB_RUN_ATTEMPT" ] || no_upgrade claim_attempt_mismatch
# The worker's own status says why it gave no URL. Status 5 is an unclassified bridge rejection;
# only a recognized control revision can distinguish the private status 41 and 42 branches.
lines=$(cache_bound 5 "$D/ci-router-cache-worker" env 2>/dev/null </dev/null)
rc=$?
if [ "$rc" -ne 0 ]; then
  case "$rc" in
    3) no_upgrade worker_env_no_key ;;
    4) no_upgrade worker_env_no_ping ;;
    5) no_upgrade worker_env_no_bridge ;;
    41) no_upgrade worker_env_no_candidate_socket_present ;;
    42) no_upgrade worker_env_refresh_unavailable ;;
    124|137) no_upgrade worker_env_timeout ;;
    *) no_upgrade worker_env_other ;;
  esac
fi
[ -n "$lines" ] || no_upgrade worker_env_empty
# Only plain NAME=value lines: nothing multi-line, nothing that could smuggle a delimiter.
if printf '%s\n' "$lines" | LC_ALL=C grep -Evq '^[A-Z][A-Z0-9_]*=[A-Za-z0-9_./:@-]*$'; then no_upgrade worker_env_format; fi
# The per-job key is a credential for the worker: the runner must mask it before any step header can print it
# (the env: block lists $GITHUB_ENV values). The runner reads stdout commands as they arrive and $GITHUB_ENV only after
# the hook exits, so the mask is always registered first; the key is taken from the very line written below.
CIR_K=$(printf '%s\n' "$lines" | sed -n 's|^ACTIONS_CACHE_URL=.*/k/\([0-9a-f]\{64\}\)/$|\1|p')
[ "$(printf '%s' "$CIR_K" | wc -c | tr -d ' ')" = 64 ] && printf '%s' "$CIR_K" | grep -Eq '^[0-9a-f]{64}$' || no_upgrade key_extract_failed
printf '::add-mask::%s\n' "$CIR_K"
printf '%s\n' "$lines" | cache_bound 5 sh -c 'cat >> "$1"' sh "$GITHUB_ENV" >/dev/null 2>&1 || no_upgrade env_append_failed
# Telemetry evidence only: failing to write it must not fail the hook.
{ printf '1' > "$D/ci-router-cache-upgraded"; } 2>/dev/null || true
hook_say upgrade_written
exit 0
CI_ROUTER_CACHE_HOOK_EOF
  } > ci-router-cache-hook.sh || return 1
  chmod 0755 ci-router-cache-hook.sh || return 1
  cache_bound 10 sh ./ci-router-cache-hook.sh --dry-run >/dev/null 2>&1 </dev/null || return 1
  C_HOOK=true

  C_STAGE=default
  printf 'CI_ROUTER_CACHE=default\n' > ci-router-cache-default.env || return 1

  C_STAGE=worker
  command -v setsid >/dev/null 2>&1 || return 1
  # The per-job key in the cache URL path: only the job's own steps learn it (the hook writes the URL to
  # $GITHUB_ENV), so a container that merely reaches the worker port is refused. No key, no cache.
  CIR_KEY=$(od -An -N32 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
  printf '%s' "$CIR_KEY" | grep -Eq '^[0-9a-f]{64}$' || return 1
  export CI_ROUTER_CACHE_KEY="$CIR_KEY"
  cat > ci-router-cache-chain.sh <<'CI_ROUTER_CACHE_CHAIN_EOF' || return 1
#!/bin/sh
# ci-router cache chain (D19, packages/runner/src/cache-steps.ts). Fail open: a failing step stops the worker,
# restores the original assembly and writes the off file; nothing here can fail the job.
CD=$PWD
CACHE_BOOT=$(cat)
C_STAGE=none; C_FW=0; C_FWD=0; C_PATCH=0; C_STARTED=0
C_SWAPPED=false
CPG=
CB_OPTS=
C_TARGET=bin/Runner.Worker.dll
# Run a command with a deadline (seconds): its status, or 124/137 on a timeout, 127 without timeout.
# CI_ROUTER_CACHE_TIMEOUT_BIN names the binary (tests use it to hide timeout); unset in production.
# CB_OPTS (always initialised by the caller; empty unless the chain sets it) holds extra timeout options: the
# worker start runs with --foreground so the worker stays in the chain's process group, not in a group of timeout's own.
cache_bound() {
  cb_s=$1; shift
  cb_o=$(printenv CI_ROUTER_CACHE_STEP_SEC 2>/dev/null)
  case "$cb_o" in ''|*[!0-9]*|0) ;; *) cb_s=$cb_o ;; esac
  cb_t=$(printenv CI_ROUTER_CACHE_TIMEOUT_BIN 2>/dev/null)
  [ -n "$cb_t" ] || cb_t=timeout
  command -v "$cb_t" >/dev/null 2>&1 || return 127
  "$cb_t" $CB_OPTS -k 2 "$cb_s" "$@"
}
# Is any live (non-zombie) process in process group $1?
cache_group_alive() {
  ps -ax -o pgid= -o stat= 2>/dev/null | awk -v g="$1" '$1 == g && $2 !~ /^Z/ { f = 1 } END { exit !f }'
}
# CPG: the worker's group id, validated: a plain number above 1, and not this shell's own group.
cache_valid_group() {
  case "$CPG" in ''|*[!0-9]*|0|1) CPG=; return 1 ;; esac
  cv_own=$(ps -o pgid= -p $$ 2>/dev/null | tr -d ' ')
  [ "$CPG" != "$cv_own" ] || { CPG=; return 1; }
  return 0
}
# Guarantee the worker's group is empty: TERM, then KILL after a short grace.
cache_kill_group() {
  cache_valid_group || return 0
  cache_group_alive "$CPG" || return 0
  ck_k=$(printenv CI_ROUTER_CACHE_KILL_SEC 2>/dev/null)
  case "$ck_k" in ''|*[!0-9]*) ck_k=2 ;; esac
  ck_max=$((ck_k * 10))
  for ck_sig in TERM KILL; do
    kill -s "$ck_sig" -- "-$CPG" 2>/dev/null || true
    ck_w=0
    while cache_group_alive "$CPG" && [ "$ck_w" -lt "$ck_max" ]; do sleep 0.1; ck_w=$((ck_w + 1)); done
    cache_group_alive "$CPG" || return 0
  done
  return 0
}
# Stop the worker for good: a bounded stop, then make sure nothing is left whatever the stop said.
cache_stop_worker_now() {
  if [ -x "$CD/ci-router-cache-worker" ]; then
    cache_bound 10 "$CD/ci-router-cache-worker" stop >/dev/null 2>&1 </dev/null || true
  fi
  cache_kill_group
  return 0
}

# Put the original assembly back. The target is only ever replaced by ONE atomic rename (a copy made
# beforehand is the backup), so it exists at every moment; restoring is another single rename over it,
# with a copy-then-rename fallback. Verified afterwards: a missing target is logged (token-free).
cache_restore() {
  if [ "$C_SWAPPED" = true ] && [ -e "$C_TARGET.ci-router-orig" ]; then
    mv -f "$C_TARGET.ci-router-orig" "$C_TARGET" 2>/dev/null || {
      cp -p "$C_TARGET.ci-router-orig" "$C_TARGET.ci-router-restore" 2>/dev/null \
        && mv -f "$C_TARGET.ci-router-restore" "$C_TARGET" 2>/dev/null \
        && rm -f "$C_TARGET.ci-router-orig"
    } || true
    [ -f "$C_TARGET" ] || echo "ci-router: cache restore left no runner assembly in place" >&2
  else
    rm -f "$C_TARGET.ci-router-orig"
  fi
  C_SWAPPED=false
  rm -f "$C_TARGET.ci-router-copy" "$C_TARGET.ci-router-restore"
}
cache_step() { [ -x "./ci-router-cache-$1" ]; }
chain_run() {
  C_STAGE=firewall
  cache_step firewall || return 1
  cache_bound 20 ./ci-router-cache-firewall apply >/dev/null 2>&1 </dev/null || return 1
  cache_bound 20 ./ci-router-cache-firewall verify >/dev/null 2>&1 </dev/null || return 1
  C_FW=1

  C_STAGE=worker
  cache_step worker || return 1
  # The key was minted by the wrapper and is in the environment (the hook reads it too).
  C_STARTED=1
  CB_OPTS=--foreground
  printf '%s' "$CACHE_BOOT" | cache_bound 20 ./ci-router-cache-worker start >/dev/null 2>&1
  cw_rc=$?
  CB_OPTS=
  [ "$cw_rc" -eq 0 ] || return 1
  C_FWD=1

  C_STAGE=patch
  cache_step patch || return 1
  [ -f "$C_TARGET" ] || return 1
  cp -p "$C_TARGET" "$C_TARGET.ci-router-copy" || return 1
  cache_bound 60 ./ci-router-cache-patch apply "$C_TARGET.ci-router-copy" >/dev/null 2>&1 </dev/null || return 1
  if cmp -s "$C_TARGET" "$C_TARGET.ci-router-copy"; then return 1; fi

  C_STAGE=swap
  # A backup copy first, then ONE atomic rename of the patched copy over the target: the runner
  # directory never lacks the assembly. If anything after the rename fails, cache_restore puts the
  # backup back.
  cp -p "$C_TARGET" "$C_TARGET.ci-router-orig" || return 1
  mv -f "$C_TARGET.ci-router-copy" "$C_TARGET" || return 1
  C_SWAPPED=true
  C_PATCH=1
  printf 'ready\n' > ci-router-cache-ready || return 1
  [ -f "$C_TARGET" ] || return 1
  return 0
}
if ! chain_run; then
  cache_restore
  if [ "$C_STARTED" = 1 ]; then cache_bound 10 ./ci-router-cache-worker stop >/dev/null 2>&1 </dev/null || true; fi
  rm -f ci-router-cache-ready
  C_PATCH=0
  printf '%s' "$C_STAGE" > ci-router-cache-off
  echo "ci-router: cache not enabled for this job (step: $C_STAGE); running without it" >&2
fi
exit $((C_FW + 2 * C_FWD + 4 * C_PATCH))
CI_ROUTER_CACHE_CHAIN_EOF
  return 0
}
if [ -n "$CACHE_BOOT" ]; then
  CACHE_ON=true
  if cache_prepare; then
    CACHE_GO=true
    export ACTIONS_RUNNER_HOOK_JOB_STARTED="$PWD/ci-router-cache-hook.sh"
  else
    unset CI_ROUTER_CACHE_KEY
    rm -f ci-router-cache-chain.sh
    echo "ci-router: cache not enabled for this job (step: $C_STAGE); running without it" >&2
  fi
fi

# D25 sticky volume (packages/runner/src/volume-steps.ts). Fail open: a failing step leaves the hook
# registered above untouched. The blob goes into a 0600 file in a 0700 directory, through the builtin printf.
VOL_DIR="$PWD/ci-router-volume"
volume_prepare() {
  [ -n "$VOLUME_BOOT" ] || return 1
  rm -rf "$VOL_DIR" ci-router-volume-start.cjs ci-router-volume-completed.cjs ci-router-volume-end.cjs ci-router-volume-start.sh ci-router-volume-completed.sh || return 1
  mkdir -m 0700 "$VOL_DIR" || return 1
  ( umask 077 && printf '%s' "$VOLUME_BOOT" > "$VOL_DIR/boot" ) || return 1
  chmod 0600 "$VOL_DIR/boot" || return 1
  cat > ci-router-volume-start.cjs <<'CI_ROUTER_VOLUME_START_EOF' || return 1
'use strict';
const fs = require('fs');
const path = require('path');
const childProcess = require('child_process');

const E = process.env;
const ROOT = E.CI_ROUTER_VOLUME_ROOT || '';
let MOUNT = ROOT + "/mnt/ci-router-volume";
let DIRS = {"cache":"/root/.cache","npm":"/root/.npm","cargo-registry":"/root/.cargo/registry","cargo-git":"/root/.cargo/git","go-mod":"/root/go/pkg/mod","gradle-caches":"/root/.gradle/caches","m2-repository":"/root/.m2/repository"};
let DOCKER_DIR = ROOT + "/var/lib/docker";
const GIT_DIR = ROOT + "/opt/actions-runner/_work/_ci-router-git";
const FS_OUTER = ROOT + "/run/ci-router-outer";
// briq named volumes (D28): the cache is an fscrypt directory on the briq's /ci volume, bound over the briq layout's
// directories, and Docker is a plain background dockerd (no systemd in the image).
let PLAIN_DOCKER = false;
// The store is also pinned to overlay2 (a briq's /ci volume only): a Docker the guest already runs keeps its own driver.
let PIN_OVERLAY2 = false;
function useFscrypt() {
  MOUNT = ROOT + "/run/ci-router-outer/.ci-router/cache";
  DIRS = {"npm":"/ci/cache/npm","pnpm":"/ci/cache/pnpm","yarn":"/ci/cache/yarn","pip":"/ci/cache/pip","xdg":"/ci/cache/xdg","go-build":"/ci/cache/go-build","go-mod":"/ci/cache/go-mod","cargo-registry":"/ci/cache/cargo-registry","cargo-git":"/ci/cache/cargo-git","toolcache":"/ci/toolcache"};
  DOCKER_DIR = ROOT + "/ci/docker";
  PLAIN_DOCKER = true;
  PIN_OVERLAY2 = true;
}
const MAPPER = 'ci-router-volume';
const MAPPER_DEV = '/dev/mapper/' + MAPPER;
const STATE_DIR = process.argv[2];
const T0 = Date.now();
const num = (name, dflt) => {
  const n = Number(E[name]);
  return Number.isFinite(n) && n > 0 ? n : dflt;
};
const RETRY_MS = num('CI_ROUTER_VOLUME_RETRY_MS', 1000);
process.env.PATH = (E.PATH || '') + (E.CI_ROUTER_VOLUME_SBIN !== undefined ? E.CI_ROUTER_VOLUME_SBIN : ':/usr/local/sbin:/usr/sbin:/sbin');

// A guest that was not booted by systemd (PID 1 is a plain init, as on Orble) has no unit to stop: Docker is a background dockerd.
if (!fs.existsSync(ROOT + '/run/systemd/system')) PLAIN_DOCKER = true;

let deadline = T0;
let timedOut = false;
const left = () => deadline - Date.now();
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const mkdir = (p) => fs.mkdirSync(p, { recursive: true });
const gitEnv = Object.assign({}, process.env, { GIT_TERMINAL_PROMPT: '0', GIT_OPTIONAL_LOCKS: '0' });

function run(cmd, args, opts) {
  const o = opts || {};
  const budget = o.force ? o.timeout : Math.min(o.timeout, left());
  if (!(budget > 0)) {
    timedOut = true;
    return { ok: false, out: '' };
  }
  const r = childProcess.spawnSync(cmd, args, {
    input: o.input,
    encoding: 'utf8',
    timeout: budget,
    killSignal: 'SIGKILL',
    stdio: [o.input ? 'pipe' : 'ignore', 'pipe', 'ignore'],
    env: o.env || process.env,
  });
  if (r.error && r.error.code === 'ETIMEDOUT') timedOut = true;
  return { ok: !r.error && r.status === 0, out: r.stdout || '' };
}
const git = (args, opts) => run('git', args, Object.assign({ timeout: 15000, env: gitEnv }, opts || {}));

function lookPath(name) {
  const dirs = (process.env.PATH || '').split(':');
  for (let i = 0; i < dirs.length; i++) {
    if (!dirs[i]) continue;
    try {
      fs.accessSync(path.join(dirs[i], name), fs.constants.X_OK);
      return true;
    } catch (e) {
      continue;
    }
  }
  return false;
}

function saveState(st) {
  const f = path.join(STATE_DIR, 'state.json');
  fs.writeFileSync(f + '.tmp', JSON.stringify(st), { mode: 0o600 });
  fs.renameSync(f + '.tmp', f);
}
function loadState() {
  try {
    return JSON.parse(fs.readFileSync(path.join(STATE_DIR, 'state.json'), 'utf8'));
  } catch (e) {
    return null;
  }
}
function readBoot() {
  const b = JSON.parse(Buffer.from(fs.readFileSync(path.join(STATE_DIR, 'boot'), 'utf8').trim(), 'base64').toString('utf8'));
  if (!b || typeof b.api !== 'string' || typeof b.runId !== 'string' || typeof b.token !== 'string') throw new Error('boot');
  return b;
}

async function report(boot, body) {
  try {
    const res = await fetch(boot.api + '/v1/runs/' + encodeURIComponent(boot.runId) + '/volume/report', {
      method: 'POST',
      headers: { authorization: 'Bearer ' + boot.token, 'content-type': 'application/json' },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(num('CI_ROUTER_VOLUME_REPORT_MS', 5000)),
    });
    await res.arrayBuffer();
    return res.ok;
  } catch (e) {
    return false;
  }
}

function seedUrl() {
  const server = (E.GITHUB_SERVER_URL || 'https://github.com').replace(/[/]+$/, '');
  return E.GITHUB_REPOSITORY ? server + '/' + E.GITHUB_REPOSITORY : '';
}

// Docker 29 keeps image layers under /var/lib/containerd with its containerd image store, which is not on
// the volume: pin the classic overlay2 store (everything under the Docker data root). Best effort.
// Returns what to put back on a rollback ({ prev: the old text, or null when there was no file}), or
// null when nothing was changed.
const DAEMON_JSON = ROOT + '/etc/docker/daemon.json';

function writeAtomic(file, text) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = file + '.ci-router-tmp';
  fs.writeFileSync(tmp, text);
  fs.renameSync(tmp, file);
}

// On a briq the driver is pinned too: overlayfs on an fscrypt directory must fail loudly (and roll back), never fall
// back to the vfs driver unnoticed.
function pinDockerStore() {
  try {
    let prev = null;
    let cfg = {};
    if (fs.existsSync(DAEMON_JSON)) {
      prev = fs.readFileSync(DAEMON_JSON, 'utf8');
      cfg = JSON.parse(prev);
    }
    if (typeof cfg !== 'object' || cfg === null || Array.isArray(cfg)) return null;
    if (cfg.features !== undefined && (typeof cfg.features !== 'object' || cfg.features === null || Array.isArray(cfg.features))) return null;
    const features = cfg.features || {};
    const driver = PIN_OVERLAY2 && cfg['storage-driver'] !== 'overlay2';
    if (features['containerd-snapshotter'] === false && !driver) return null;
    cfg.features = Object.assign({}, features, { 'containerd-snapshotter': false });
    if (driver) cfg['storage-driver'] = 'overlay2';
    writeAtomic(DAEMON_JSON, JSON.stringify(cfg) + '\n');
    return { prev };
  } catch (e) {
    return null;
  }
}

function restoreDockerStore(pinned) {
  try {
    if (pinned.prev === null) fs.unlinkSync(DAEMON_JSON);
    else writeAtomic(DAEMON_JSON, pinned.prev);
  } catch (e) {
    return;
  }
}

const pause = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
// A dockerd that exited but was not reaped still has a /proc entry: a non-root runner is exec'd under runuser, which waits
// only for its own child, so the dockerd the bootstrap started in the background stays a zombie after the stop. A zombie
// is not running, and neither is a pid that is gone; a pid whose state cannot be read counts as running.
function zombie(pid) {
  try {
    const stat = fs.readFileSync(ROOT + '/proc/' + pid + '/stat', 'utf8');
    return stat.slice(stat.lastIndexOf(')') + 2, stat.lastIndexOf(')') + 3) === 'Z';
  } catch (e) {
    return Boolean(e) && e.code === 'ENOENT';
  }
}
// The state of the daemon, read from /proc (no procps needed): 'running' when a process whose comm is dockerd is not a
// zombie, 'absent' when none is, 'unknown' when /proc or a comm cannot be read. Nothing treats unknown as absent or as
// something to signal or restart: the docker step fails first.
function dockerdState() {
  try {
    let running = false;
    for (const n of fs.readdirSync(ROOT + '/proc')) {
      if (!/^[0-9]+$/.test(n)) continue;
      let comm;
      try {
        comm = fs.readFileSync(ROOT + '/proc/' + n + '/comm', 'utf8').trim();
      } catch (e) {
        if (e && e.code === 'ENOENT') continue;
        return 'unknown';
      }
      if (comm === 'dockerd' && !zombie(n)) running = true;
    }
    return running ? 'running' : 'absent';
  } catch (e) {
    return 'unknown';
  }
}
const dockerdRunning = () => dockerdState() !== 'absent';
function dockerdPid() {
  try {
    for (const n of fs.readdirSync(ROOT + '/proc'))
      if (/^[0-9]+$/.test(n) && fs.readFileSync(ROOT + '/proc/' + n + '/comm', 'utf8').trim() === 'dockerd') return n;
  } catch (e) {
    return '';
  }
  return '';
}
// A plain dockerd is stopped by signal, started again in its own session without the runner's RUNNER_TRACKING_ID (the
// runner's orphan cleanup would kill it), and up only once the socket answers. It is started as it was found: its argv
// and a few daemon variables are read before the stop (Orble's orble-dockerd runs it with flags against a containerd of
// its own and DOCKER_INSECURE_NO_IPTABLES_RAW, and a bare dockerd there waits on that containerd and never comes up).
const DOCKERD_BIN = /^(dockerd|\/usr(\/local)?\/s?bin\/dockerd|\/s?bin\/dockerd)$/;
const DOCKERD_ENV = /^DOCKER_(INSECURE_NO_IPTABLES_RAW|RAMDISK|TMPDIR|MIN_API_VERSION|DEBUG)$/;
let dockerdAsFound = null;
const dockerdFoundFile = () => path.join(STATE_DIR, 'dockerd-found.json');
function captureDockerd() {
  dockerdAsFound = null;
  try {
    fs.unlinkSync(dockerdFoundFile());
  } catch (e) {
    dockerdAsFound = null;
  }
  try {
    const pid = dockerdPid();
    if (!/^[0-9]+$/.test(pid)) return;
    const argv = fs.readFileSync(ROOT + '/proc/' + pid + '/cmdline', 'utf8').split('\0').filter(Boolean);
    if (argv.length === 0 || !DOCKERD_BIN.test(argv[0])) return;
    const env = {};
    for (const kv of fs.readFileSync(ROOT + '/proc/' + pid + '/environ', 'utf8').split('\0')) {
      const i = kv.indexOf('=');
      if (i > 0 && DOCKERD_ENV.test(kv.slice(0, i))) env[kv.slice(0, i)] = kv.slice(i + 1);
    }
    dockerdAsFound = { argv: argv, env: env };
    fs.writeFileSync(dockerdFoundFile(), JSON.stringify(dockerdAsFound) + '\n', { mode: 0o600 });
  } catch (e) {
    return;
  }
}
function foundDockerd() {
  if (dockerdAsFound) return dockerdAsFound;
  try {
    const f = JSON.parse(fs.readFileSync(dockerdFoundFile(), 'utf8'));
    if (!Array.isArray(f.argv) || f.argv.length === 0 || !f.argv.every((a) => typeof a === 'string') || !DOCKERD_BIN.test(f.argv[0])) return null;
    const env = {};
    for (const k of Object.keys(f.env || {})) if (DOCKERD_ENV.test(k) && typeof f.env[k] === 'string') env[k] = f.env[k];
    dockerdAsFound = { argv: f.argv, env: env };
    return dockerdAsFound;
  } catch (e) {
    return null;
  }
}
function plainDockerStop() {
  const found = dockerdState();
  if (found === 'absent') return true;
  if (found === 'unknown') return false;
  captureDockerd();
  run('pkill', ['-TERM', '-x', 'dockerd'], { timeout: 5000, force: true });
  const until = Date.now() + 20000;
  while (Date.now() < until) {
    const now = dockerdState();
    if (now === 'absent') return true;
    if (now === 'unknown') return false;
    pause(200);
  }
  return false;
}
function plainDockerStart() {
  const found = foundDockerd();
  const env = Object.assign({}, process.env, found ? found.env : {});
  delete env.RUNNER_TRACKING_ID;
  let out = 'ignore';
  try {
    out = fs.openSync(ROOT + '/var/log/dockerd.log', 'a');
  } catch (e) {
    out = 'ignore';
  }
  try {
    childProcess.spawn('setsid', found ? found.argv : ['dockerd'], { detached: true, stdio: ['ignore', out, out], env: env }).unref();
  } catch (e) {
    return false;
  }
  const until = Date.now() + 20000;
  while (Date.now() < until) {
    if (run('docker', ['info'], { timeout: 5000, force: true }).ok) return true;
    pause(300);
  }
  return false;
}
// A guest may run Docker without both systemd units (no docker.socket, or no unit at all): systemctl stop of a unit that
// is not loaded exits non-zero though nothing needs stopping. Stop what is loaded, then require that no dockerd runs.
function systemdDockerStop() {
  // Lizard (the provider's boot installs it): the unit that runs the wrapper's dockerd. It is named apart from docker.service
  // so a Docker package installed later keeps its own unit.
  const units = ['docker.socket', 'docker.service'];
  if (fs.existsSync(ROOT + '/etc/systemd/system/lizard-dockerd.service')) units.push('lizard-dockerd.service');
  if (run('systemctl', ['stop'].concat(units), { timeout: 20000, force: true }).ok) return true;
  const loaded = units.filter(
    (unit) => run('systemctl', ['show', '-p', 'LoadState', '--value', unit], { timeout: 10000, force: true }).out.trim() === 'loaded',
  );
  if (loaded.length > 0 && !run('systemctl', ['stop'].concat(loaded), { timeout: 20000, force: true }).ok) return false;
  return !dockerdRunning();
}
const dockerStop = () => (PLAIN_DOCKER ? plainDockerStop() : systemdDockerStop());
// The units that were active when the mount began are the ones started again (Lizard's lizard-dockerd.service when that ran).
const dockerStart = (units) => (PLAIN_DOCKER ? plainDockerStart() : (units && units.length ? units : ['docker.service']).every((u) => run('systemctl', ['start', u], { timeout: 20000, force: true }).ok));

async function unmount(p) {
  for (let i = 0; i < 3; i++) {
    if (run('umount', [p], { timeout: 10000, force: true }).ok) return true;
    if (i < 2) await sleep(RETRY_MS);
  }
  return false;
}

async function teardown(st, restartDocker) {
  let fail = null;
  const note = (reason) => {
    if (!fail) fail = reason;
  };
  if (st.docker.bound && !st.docker.stopped) {
    st.docker.stopped = true;
    if (!dockerStop()) note('docker_failed');
  }
  for (let i = st.binds.length - 1; i >= 0; i--) {
    if (await unmount(st.binds[i])) {
      if (st.binds[i] === DOCKER_DIR) st.docker.bound = false;
      st.binds.splice(i, 1);
    } else {
      note('unmount_failed');
    }
  }
  if (restartDocker && st.docker.pinned) {
    restoreDockerStore(st.docker.pinned);
    st.docker.pinned = null;
  }
  if (st.docker.stopped && restartDocker && st.docker.wasActive) {
    if (dockerStart(st.docker.units)) st.docker.stopped = false;
    else note('docker_failed');
  }
  if (st.mounted) {
    if (await unmount(MOUNT)) st.mounted = false;
    else note('unmount_failed');
  }
  if (st.mapped && !st.mounted) {
    if (run('cryptsetup', ['close', MAPPER], { timeout: 15000, force: true }).ok) st.mapped = false;
    else note('close_failed');
  }
  // Nothing reaches the disk in plaintext either way: a key the kernel cannot drop yet (files still open) is no failure.
  if (st.fscrypt && st.binds.length === 0) {
    run('fscryptctl', ['remove_key', st.fscrypt.keyId, FS_OUTER], { timeout: 15000, force: true });
    st.fscrypt = null;
  }
  saveState(st);
  return fail;
}

// Archive boots keep the unpacked cache as a plain directory: delete it, but only once nothing is bound from
// it (removing a source while its bind mounts are live would empty the job's directories).
function removePlaintext(st, ms) {
  if (!st.archive || !st.extracted || st.binds.length > 0) return;
  if (run('rm', ['-rf', MOUNT], { timeout: ms, force: true }).ok) {
    st.extracted = false;
    saveState(st);
  }
}

function watchdog(ms) {
  setTimeout(() => process.exit(0), ms);
}
process.on('unhandledRejection', () => process.exit(0));

const UNLOCK_MS = num('CI_ROUTER_VOLUME_UNLOCK_MS', 20000);
const HTTP_MS = num('CI_ROUTER_VOLUME_HTTP_MS', 10000);
const ARCHIVE_MAX_BYTES = 20 * 1024 * 1024 * 1024;

async function unlock(boot, claims) {
  const url = boot.api + '/v1/runs/' + encodeURIComponent(boot.runId) + '/volume/unlock';
  const until = Math.min(Date.now() + UNLOCK_MS, deadline);
  for (;;) {
    const remaining = until - Date.now();
    if (remaining <= 0) return { reason: 'unlock_timeout' };
    let res;
    try {
      res = await fetch(url, {
        method: 'POST',
        headers: { authorization: 'Bearer ' + boot.token, 'content-type': 'application/json' },
        body: JSON.stringify(claims),
        signal: AbortSignal.timeout(Math.min(remaining, HTTP_MS)),
      });
    } catch (e) {
      return { reason: e && e.name === 'TimeoutError' ? 'unlock_timeout' : 'unlock_error' };
    }
    if (res.status === 409) {
      try {
        await res.arrayBuffer();
      } catch (e) {
        return { reason: 'unlock_error' };
      }
      await sleep(Math.min(RETRY_MS, Math.max(0, until - Date.now())));
      continue;
    }
    if (res.status >= 400 && res.status < 500) return { reason: 'unlock_refused' };
    if (res.status !== 200) return { reason: 'unlock_error' };
    try {
      const body = await res.json();
      const key = Buffer.from(String(body.key), 'base64');
      const ok =
        key.length === (boot.kind === 'fscrypt' ? 64 : 32) &&
        typeof body.fresh === 'boolean' &&
        typeof body.writable === 'boolean' &&
        typeof body.mirror === 'string' &&
        /^[0-9A-Za-z_-]+[.]git$/.test(body.mirror);
      if (!ok) return { reason: 'unlock_error' };
      const answer = { key: key, fresh: body.fresh, writable: body.writable, mirror: body.mirror };
      if (Number.isSafeInteger(body.maxBytes) && body.maxBytes > 0) answer.maxBytes = body.maxBytes;
      if (body.profile === PROFILE_CARGO_SPLIT && !boot.kind) answer.profile = body.profile;
      if (boot.kind !== 'archive') return answer;
      const a = body.archive;
      const sized = body.fresh || (a && Number.isSafeInteger(a.bytes) && a.bytes > 0 && typeof a.sha256 === 'string' && /^[0-9a-f]{64}$/.test(a.sha256));
      if (!a || typeof a.aad !== 'string' || a.aad.length === 0 || !sized) return { reason: 'unlock_error' };
      const max = Number.isSafeInteger(a.maxBytes) && a.maxBytes > 0 ? a.maxBytes : ARCHIVE_MAX_BYTES;
      answer.archive = { aad: a.aad, bytes: a.bytes, sha256: a.sha256, maxBytes: max };
      return answer;
    } catch (e) {
      return { reason: 'unlock_error' };
    }
  }
}
const forkCrypto = require('crypto');
const FORK_MAGIC = Buffer.from([0x43, 0x49, 0x52, 0x46, 0x31, 0x0a]);
const FORK_SALT_BYTES = 16;
const FORK_TAG_BYTES = 16;
const FORK_CHUNK = 1048576;
const FORK_HEAD_BYTES = FORK_MAGIC.length + FORK_SALT_BYTES;
const FORK_INFO = 'ci-router-fork-cipher/v1';

class ForkAcc {
  constructor() {
    this.parts = [];
    this.len = 0;
  }
  push(b) {
    if (b.length === 0) return;
    this.parts.push(b);
    this.len += b.length;
  }
  take(n) {
    if (n === 0) return Buffer.alloc(0);
    const first = this.parts[0];
    this.len -= n;
    if (first.length === n) {
      this.parts.shift();
      return first;
    }
    if (first.length > n) {
      this.parts[0] = first.subarray(n);
      return first.subarray(0, n);
    }
    const out = Buffer.allocUnsafe(n);
    let off = 0;
    while (off < n) {
      const p = this.parts[0];
      const m = Math.min(p.length, n - off);
      p.copy(out, off, 0, m);
      off += m;
      if (m === p.length) this.parts.shift();
      else this.parts[0] = p.subarray(m);
    }
    return out;
  }
}

function forkSubkey(key, salt) {
  if (!Buffer.isBuffer(key) || key.length !== 32) throw new Error('key');
  return Buffer.from(forkCrypto.hkdfSync('sha256', key, salt, FORK_INFO, 32));
}
function forkNonce(n) {
  const b = Buffer.alloc(12);
  b.writeUInt32BE(Math.floor(n / 4294967296), 4);
  b.writeUInt32BE(n % 4294967296, 8);
  return b;
}
function forkAad(aad, last) {
  return Buffer.concat([Buffer.from(aad, 'utf8'), Buffer.from([0, last ? 1 : 0])]);
}

async function* forkDecrypt(key, aad, input) {
  const full = FORK_CHUNK + FORK_TAG_BYTES;
  const acc = new ForkAcc();
  let sub = null;
  let n = 0;
  const open = (ct, last) => {
    if (ct.length < FORK_TAG_BYTES) throw new Error('short');
    const d = forkCrypto.createDecipheriv('aes-256-gcm', sub, forkNonce(n++), { authTagLength: FORK_TAG_BYTES });
    d.setAAD(forkAad(aad, last));
    d.setAuthTag(ct.subarray(ct.length - FORK_TAG_BYTES));
    const out = d.update(ct.subarray(0, ct.length - FORK_TAG_BYTES));
    d.final();
    return out;
  };
  for await (const piece of input) {
    acc.push(piece);
    if (!sub) {
      if (acc.len < FORK_HEAD_BYTES) continue;
      const head = acc.take(FORK_HEAD_BYTES);
      if (!head.subarray(0, FORK_MAGIC.length).equals(FORK_MAGIC)) throw new Error('magic');
      sub = forkSubkey(key, head.subarray(FORK_MAGIC.length));
    }
    while (acc.len > full) yield open(acc.take(full), false);
  }
  if (!sub || acc.len < FORK_TAG_BYTES) throw new Error('short');
  const plain = open(acc.take(acc.len), true);
  if (plain.length === 0 && n > 1) throw new Error('empty last chunk');
  yield plain;
}

function forkClosed(child) {
  return new Promise((resolve) => {
    let settled = false;
    const done = (code) => {
      if (settled) return;
      settled = true;
      resolve(code);
    };
    child.on('error', () => done(-1));
    child.on('close', (code) => done(code === null ? -1 : code));
    if (child.stdin) child.stdin.on('error', () => {});
    if (child.stdout) child.stdout.on('error', () => {});
  });
}
function forkWrite(stream, buf) {
  return new Promise((resolve, reject) => {
    if (!stream || stream.destroyed || stream.writableEnded) {
      reject(new Error('closed'));
      return;
    }
    const fail = () => reject(new Error('closed'));
    stream.once('error', fail);
    stream.once('close', fail);
    stream.write(buf, (err) => {
      stream.off('error', fail);
      stream.off('close', fail);
      if (err) reject(err);
      else resolve();
    });
  });
}
function forkLines(buf) {
  let n = 0;
  for (let i = buf.indexOf(10); i !== -1; i = buf.indexOf(10, i + 1)) n++;
  return n;
}
function forkKill(a, b) {
  for (const c of [a, b]) {
    try {
      c.kill('SIGKILL');
      if (c.stdin) c.stdin.destroy();
    } catch (e) {
      continue;
    }
  }
}
const FORK_BASE = ROOT + "/var/lib/ci-router-fork";
const FORK_CIPHER = ROOT + "/var/lib/ci-router-fork/cache.enc";
const FORK_OUT = ROOT + "/var/lib/ci-router-fork/out";
const FORK_PART = 67108864;
const FORK_MAX_ENTRIES = num('CI_ROUTER_FORK_MAX_ENTRIES', 4000000);

let forkUnpackDetail = '';
const FORK_STDERR_PHRASES = ['No space left on device', 'Permission denied', 'Cannot open', 'Cannot mkdir', 'Cannot utime', 'Cannot change ownership', 'Cannot set', 'Cannot symlink', 'Cannot hard link', 'Cannot create symlink', 'Cannot write', 'Cannot allocate memory', 'Read-only file system', 'Operation not supported', 'Too many open files', 'Unexpected EOF', 'Truncated', 'does not look like a tar archive', 'unsupported format', 'Frame requires too much memory', 'Corrupted block', 'Data corruption'];
async function forkUnpack(key, archive) {
  const { pipeline } = require('stream/promises');
  let size;
  try {
    size = fs.statSync(FORK_CIPHER).size;
  } catch (e) {
    return 'verify_failed';
  }
  if (size !== archive.bytes) return 'verify_failed';
  try {
    const hash = forkCrypto.createHash('sha256');
    for await (const c of fs.createReadStream(FORK_CIPHER)) hash.update(c);
    if (hash.digest('hex') !== archive.sha256) return 'verify_failed';
  } catch (e) {
    return 'verify_failed';
  }
  const tar = childProcess.spawn('tar', ['-x', '-v', '-p', '--numeric-owner', '--xattrs', '--xattrs-include=*', '-C', MOUNT, '-f', '-'], { stdio: ['pipe', 'pipe', 'pipe'] });
  const zstd = childProcess.spawn('zstd', ['-d', '-q', '-c'], { stdio: ['pipe', 'pipe', 'pipe'] });
  const closed = [forkClosed(tar), forkClosed(zstd)];
  const errTail = { tar: '', zstd: '' };
  for (const [name, child] of [['tar', tar], ['zstd', zstd]]) {
    child.stderr.on('error', () => {});
    child.stderr.on('data', (c) => {
      errTail[name] = (errTail[name] + c.toString('utf8')).slice(-400);
    });
  }
  let over = false;
  let entries = 0;
  tar.stdout.on('data', (c) => {
    entries += forkLines(c);
    if (entries > FORK_MAX_ENTRIES) {
      over = true;
      forkKill(tar, zstd);
    }
  });
  const extracted = pipeline(zstd.stdout, async (source) => {
    let plainBytes = 0;
    let tarFinished = false;
    for await (const chunk of source) {
      plainBytes += chunk.length;
      if (plainBytes > archive.maxBytes) throw new Error('cap');
      if (tarFinished) continue;
      try {
        await forkWrite(tar.stdin, chunk);
      } catch (e) {
        if (await closed[0] !== 0) throw e;
        tarFinished = true;
      }
    }
    if (!tarFinished && !tar.stdin.destroyed) tar.stdin.end();
  }).then(() => true, () => {
    forkKill(tar, zstd);
    return false;
  });
  // A tar that dies mid-stream stops reading: zstd would block on a full pipe and we on zstd.
  closed[0].then((code) => {
    if (code !== 0) forkKill(tar, zstd);
  });
  const killer = setTimeout(() => {
    timedOut = true;
    forkKill(tar, zstd);
  }, Math.max(0, left()));
  let ok = true;
  try {
    for await (const plain of forkDecrypt(key, archive.aad, fs.createReadStream(FORK_CIPHER))) await forkWrite(zstd.stdin, plain);
    zstd.stdin.end();
  } catch (e) {
    ok = false;
    forkKill(tar, zstd);
  }
  const [codes, complete] = await Promise.all([Promise.all(closed), extracted]);
  clearTimeout(killer);
  if (ok && complete && !over && codes[0] === 0 && codes[1] === 0) return null;
  // What the job's own log shows next to the reason: which stage failed, as exit codes and fixed phrases found in the
  // children's stderr (never the stderr itself, which names paths of the cache). The router never stores it.
  const known = (text) => FORK_STDERR_PHRASES.filter((p) => text.includes(p)).join(',');
  forkUnpackDetail = 'decrypt=' + ok + ' stream=' + complete + ' over=' + over + ' tar=' + codes[0] + ' zstd=' + codes[1] +
    ' tarSaid=[' + known(errTail.tar) + '] zstdSaid=[' + known(errTail.zstd) + ']';
  return 'extract_failed';
}

const PROFILE_CARGO_SPLIT = "cargo-split-v1";
const CARGO_MIN_FREE = num('CI_ROUTER_VOLUME_CARGO_MIN_FREE', 4294967296);
const CARGO_VARS = ['CARGO_BUILD_BUILD_DIR', 'CARGO_BUILD_DIR', 'CARGO_TARGET_DIR', 'CARGO_BUILD_TARGET_DIR', 'RUSTC_WRAPPER', 'RUSTC_WORKSPACE_WRAPPER', 'CARGO_BUILD_RUSTC_WRAPPER', 'CARGO_BUILD_RUSTC_WORKSPACE_WRAPPER'];
// Any backslash is refused too: a TOML key can be spelled with escapes ("target\\u002ddir"), which no substring match sees.
const CARGO_SETTING = /target-dir|build-dir|rustc-wrapper|rustc-workspace-wrapper|include|[\\]/;
const cleanAbs = (p) => typeof p === 'string' && path.isAbsolute(p) && path.normalize(p) === p && p !== '/';
const trustedOwner = (st) => st.uid === 0 || (typeof process.getuid === 'function' && st.uid === process.getuid());

// A small regular file's text, undefined when it does not exist, null when it is anything else (a FIFO or device, too large,
// unreadable). Opened without blocking and checked before it is read: a FIFO planted in the volume must not stall the hook.
function readSmall(file) {
  let fd = -1;
  try {
    fd = fs.openSync(file, fs.constants.O_RDONLY | fs.constants.O_NONBLOCK);
    const st = fs.fstatSync(fd);
    if (!st.isFile() || st.size > 1048576) return null;
    return fs.readFileSync(fd, 'utf8');
  } catch (e) {
    return e && (e.code === 'ENOENT' || e.code === 'ENOTDIR') ? undefined : null;
  } finally {
    if (fd >= 0) {
      try {
        fs.closeSync(fd);
      } catch (e) {
        fd = -1;
      }
    }
  }
}

// Every cargo config file Cargo would read for this job's workspace: CARGO_HOME, the home, and each ancestor of the workspace.
// One that names a target or build directory, a wrapper or an include, or that cannot be read, means the layout is not ours.
function cargoConfigClean(home) {
  if (E.CARGO_HOME && !cleanAbs(E.CARGO_HOME)) return false;
  if (!cleanAbs(E.GITHUB_WORKSPACE)) return false;
  const dirs = [ROOT + home + '/.cargo'];
  if (E.CARGO_HOME) dirs.push(ROOT + E.CARGO_HOME);
  for (let d = E.GITHUB_WORKSPACE; ; d = path.dirname(d)) {
    dirs.push(path.join(d, '.cargo'));
    if (d === '/') break;
  }
  for (const dir of dirs) {
    for (const name of ['config.toml', 'config']) {
      const text = readSmall(dir + '/' + name);
      if (text === undefined) continue;
      if (text === null || CARGO_SETTING.test(text)) return false;
    }
  }
  return true;
}

// The cargo the job's PATH would find first (the runner's own PATH, which is all the hook can see; an empty or relative entry
// before it makes the answer ambiguous, so it means none), trusted only when it and its
// directory belong to root (the hook's user) and nobody else can write them: the hook runs it before the job does. A cargo in
// CARGO_HOME or the home that is another file than that one is ambiguous (a later step may put it first), so it means none.
function trustedCargo(file) {
  try {
    fs.accessSync(file, fs.constants.X_OK);
    const real = fs.realpathSync.native(file);
    const st = fs.statSync(real);
    const parent = fs.statSync(path.dirname(real));
    if (!st.isFile() || !trustedOwner(st) || (st.mode & 0o022) !== 0 || !trustedOwner(parent) || (parent.mode & 0o022) !== 0) return null;
    // Never a file the restored disk holds: an earlier job wrote it, and the hook runs it as root.
    for (const volume of [MOUNT, fs.realpathSync.native(ROOT + DIRS.cache)]) if (real === volume || real.startsWith(volume + '/')) return null;
    return real;
  } catch (e) {
    return null;
  }
}
// The PATH the job's steps will start from. As root it is the hook's own, less the sbin directories the shared preamble
// appended for the hook's tools; for a non-root runner the shim hands over its PATH, because sudo may have replaced the
// hook's. Neither known: no cargo is chosen.
const SBIN_SUFFIX = E.CI_ROUTER_VOLUME_SBIN !== undefined ? E.CI_ROUTER_VOLUME_SBIN : ':/usr/local/sbin:/usr/sbin:/sbin';
function runnerPath() {
  if (OWNER) return E.CI_ROUTER_VOLUME_PATH || '';
  const p = E.PATH || '';
  return SBIN_SUFFIX && p.endsWith(SBIN_SUFFIX) ? p.slice(0, p.length - SBIN_SUFFIX.length) : p;
}
// A non-root runner user must be able to use the file without us knowing its groups: world-executable, and every directory
// on the way (as spelled, and once links are resolved by the kernel) world-searchable.
function worldExec(file) {
  try {
    const real = fs.realpathSync.native(file);
    if ((fs.statSync(real).mode & 0o001) === 0) return false;
    for (const start of [path.dirname(file), path.dirname(real)]) {
      for (let d = start; ; d = path.dirname(d)) {
        if ((fs.statSync(d).mode & 0o001) === 0) return false;
        if (d === '/') break;
      }
    }
    return true;
  } catch (e) {
    return false;
  }
}
function cargoBinary(home) {
  let found = null;
  for (const d of runnerPath().split(':')) {
    if (!path.isAbsolute(d)) return null;
    const file = d + '/cargo';
    if (!isExecutable(file)) continue;
    if (OWNER && !worldExec(file)) return null;
    found = file;
    break;
  }
  if (!found) return null;
  const real = trustedCargo(found);
  if (!real) return null;
  const implicit = [];
  if (cleanAbs(E.CARGO_HOME)) implicit.push(ROOT + E.CARGO_HOME + '/bin/cargo');
  implicit.push(ROOT + home + '/.cargo/bin/cargo');
  for (const other of implicit) {
    if (!isExecutable(other)) continue;
    let otherReal = null;
    try {
      otherReal = fs.realpathSync.native(other);
    } catch (e) {
      return null;
    }
    if (otherReal !== real) return null;
  }
  return found;
}
function isExecutable(file) {
  try {
    fs.accessSync(file, fs.constants.X_OK);
    return true;
  } catch (e) {
    return false;
  }
}

function cargoVersionOk(bin, home) {
  const env = { PATH: path.dirname(bin) + ':' + runnerPath(), HOME: home, RUSTUP_AUTO_INSTALL: '0' };
  for (const name of ['CARGO_HOME', 'RUSTUP_HOME', 'RUSTUP_TOOLCHAIN']) if (E[name]) env[name] = E[name];
  const r = childProcess.spawnSync(bin, ['--version'], { encoding: 'utf8', timeout: 10000, killSignal: 'SIGKILL', stdio: ['ignore', 'pipe', 'ignore'], env: env, cwd: '/' });
  const m = !r.error && r.status === 0 ? /^cargo ([0-9]+)[.]([0-9]+)[.][0-9]+ [(]/.exec(r.stdout || '') : null;
  if (!m) return false;
  const major = Number(m[1]);
  const minor = Number(m[2]);
  return major > 1 || (major === 1 && minor >= 98);
}

// 'cir' and 'cargo-v1' below the cache directory: each must be a real directory owned by the job's user that nobody else
// can write, or is made now (and given to the runner user). A link, another owner or a loose mode is never repaired or followed.
function cargoDirectory(cache, want) {
  let parent = fs.realpathSync.native(ROOT + cache);
  for (const name of "cir/cargo-v1".split('/')) {
    const p = parent + '/' + name;
    let st = null;
    try {
      st = fs.lstatSync(p);
    } catch (e) {
      if (!e || e.code !== 'ENOENT') return null;
    }
    if (!st) {
      fs.mkdirSync(p, { mode: 0o755 });
      if (OWNER) fs.lchownSync(p, want.uid, want.gid);
      st = fs.lstatSync(p);
    }
    if (!sound(st, want)) return null;
    parent = p;
  }
  return parent;
}

// A real directory of the job's user, usable by that user and not writable by anyone else.
function sound(st, want) {
  return st.isDirectory() && !st.isSymbolicLink() && st.uid === want.uid && (st.mode & 0o700) === 0o700 && (st.mode & 0o022) === 0;
}

// What the Cargo hash directories of an earlier job left: two levels (Cargo's 'ab/cdef...' form below 'cargo-v1') of real,
// sound directories and nothing else but the layout record. A link or file there would be followed or fail the job's Cargo.
const PROFILE_DIRS = ['.fingerprint', 'build', 'deps', 'examples', 'incremental'];
function cargoTreeSound(dir, want) {
  const level = (d, depth) => {
    const names = fs.readdirSync(d);
    if (names.length > 64) return false;
    for (const name of names) {
      if (depth === 0 && name === 'layout') continue;
      const st = fs.lstatSync(d + '/' + name);
      if (depth < 2 && !sound(st, want)) return false;
      // The hash directory holds Cargo's tag and info files and its profile directories; a profile directory's own entries
      // (.fingerprint, build, deps, incremental, ...) are checked for links only, never listed below that.
      if (depth >= 2 && (st.isSymbolicLink() || st.uid !== want.uid || (!st.isFile() && !st.isDirectory()))) return false;
      if (depth === 2 && (st.isDirectory() ? !sound(st, want) : name !== 'CACHEDIR.TAG' && name !== '.rustc_info.json')) return false;
      if (depth === 3 && (name === '.cargo-lock' ? !st.isFile() : PROFILE_DIRS.indexOf(name) >= 0 && !sound(st, want))) return false;
      if (depth < 3 && st.isDirectory() && !level(d + '/' + name, depth + 1)) return false;
    }
    return true;
  };
  return level(dir, 0);
}

// Cargo reuses an artifact only when the absolute paths it was built under are the same: the workspace, CARGO_HOME (the
// registry sources) and the user's home. The first job to use the directory records them in 'layout' beside it; a later job
// with any other path or user does not use the directory, and a record that is not a plain file of the job's user is never replaced.
function cargoLayout(dir, home, want) {
  const text = ['v1', 'home=' + home, 'cargo_home=' + (E.CARGO_HOME || home + '/.cargo'), 'workspace=' + E.GITHUB_WORKSPACE, 'uid=' + want.uid].join(String.fromCharCode(10)) + String.fromCharCode(10);
  const file = dir + '/layout';
  let fd = -1;
  try {
    try {
      fd = fs.openSync(file, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
    } catch (e) {
      if (!e || e.code !== 'ENOENT') return 'layout';
    }
    if (fd >= 0) {
      const st = fs.fstatSync(fd);
      if (!st.isFile() || st.uid !== want.uid || (st.mode & 0o022) !== 0 || st.size > 4096) return 'layout';
      return fs.readFileSync(fd, 'utf8') === text ? null : 'layout';
    }
    fd = fs.openSync(file, fs.constants.O_WRONLY | fs.constants.O_CREAT | fs.constants.O_EXCL | fs.constants.O_NOFOLLOW, 0o644);
    if (OWNER) fs.fchownSync(fd, want.uid, want.gid);
    fs.writeSync(fd, text);
    return null;
  } catch (e) {
    return 'layout';
  } finally {
    if (fd >= 0) {
      try {
        fs.closeSync(fd);
      } catch (e) {
        fd = -1;
      }
    }
  }
}

function cargoSplitReason(st) {
  const cache = DIRS.cache;
  const home = path.dirname(cache);
  if (!/^[/][A-Za-z0-9._/-]+$/.test(cache) || typeof process.getuid !== 'function') return 'other';
  if (st.binds.indexOf(ROOT + cache) < 0) return 'no_mount';
  // The bind followed whatever the restored disk held at data/cache: only a real directory on the volume's own filesystem is ours.
  for (const p of [MOUNT + '/data', MOUNT + '/data/cache']) {
    const l = fs.lstatSync(p);
    if (!l.isDirectory() || l.isSymbolicLink()) return 'no_mount';
  }
  if (fs.statSync(ROOT + cache).dev !== fs.statSync(MOUNT).dev) return 'no_mount';
  for (const name of CARGO_VARS) if (E[name] !== undefined) return 'settings';
  const want = OWNER ? { uid: Number(OWNER.ids.split(':')[0]), gid: Number(OWNER.ids.split(':')[1]) } : { uid: process.getuid(), gid: process.getgid() };
  if (!cleanAbs(E.GITHUB_ENV)) return 'github_env';
  let fd = -1;
  try {
    fd = fs.openSync(E.GITHUB_ENV, fs.constants.O_RDWR | fs.constants.O_APPEND | fs.constants.O_NOFOLLOW);
    if (!fs.fstatSync(fd).isFile()) return 'github_env';
    const text = fs.readFileSync(fd, 'utf8');
    if (new RegExp('^(' + CARGO_VARS.join('|') + ')(=|<<)', 'm').test(text)) return 'settings';
    if (!cargoConfigClean(home)) return 'config';
    const bin = cargoBinary(home);
    if (!bin) return 'no_cargo';
    if (!cargoVersionOk(bin, home)) return 'old_cargo';
    const base = fs.statSync(ROOT + cache);
    if (base.uid !== want.uid || (base.mode & 0o700) !== 0o700) return 'cache_dir';
    const room = fs.statfsSync(fs.realpathSync.native(ROOT + cache));
    if (Number(room.bavail) * Number(room.bsize) < CARGO_MIN_FREE) return 'low_space';
    const dir = cargoDirectory(cache, want);
    if (!dir || !cargoTreeSound(dir, want)) return 'cache_dir';
    const layout = cargoLayout(dir, home, want);
    if (layout) return layout;
    const line = 'CARGO_BUILD_BUILD_DIR=' + cache + '/' + "cir/cargo-v1" + '/' + "{workspace-path-hash}" + String.fromCharCode(10);
    const lead = text.length > 0 && !text.endsWith(String.fromCharCode(10)) ? String.fromCharCode(10) : '';
    fs.writeSync(fd, lead + line);
    return null;
  } catch (e) {
    return 'other';
  } finally {
    if (fd >= 0) {
      try {
        fs.closeSync(fd);
      } catch (e) {
        fd = -1;
      }
    }
  }
}

function cargoSplit(st) {
  let reason = 'other';
  try {
    reason = cargoSplitReason(st);
  } catch (e) {
    reason = 'other';
  }
  console.log(reason ? 'ci-router: cargo build dir not set (' + reason + ')' : 'ci-router: cargo build dir set (' + PROFILE_CARGO_SPLIT + ')');
}

const NX_INDEX_MS = num('CI_ROUTER_VOLUME_NX_INDEX_MS', 3000);
const NX_INDEX_ENTRIES = num('CI_ROUTER_VOLUME_NX_INDEX_ENTRIES', 150000);
const NX_CHILD = "'use strict';\nconst fs = require('fs');\nconst path = require('path');\nconst ROOT = process.env.CI_ROUTER_VOLUME_ROOT || '';\nconst MOUNT = process.argv[1];\nconst WRITABLE = process.argv[2] === 'w';\nconst MAX_ENTRIES = Number(process.argv[3]);\nconst STOP = Date.now() + Number(process.argv[4]);\nconst MAX_ROWS = 200000;\nconst MAX_DB_BYTES = 512 * 1024 * 1024;\nconst MAX_WORKSPACES = 8;\nconst MAX_WRITERS = 8;\nconst DB_FILE = /^[0-9a-f]{32}[.]db$/;\nconst HASH = /^[0-9A-Za-z]{1,128}$/;\nconst SKIP = { node_modules: true, '.git': true };\nconst COLUMNS = ['hash', 'code', 'created_at', 'accessed_at'];\nconst say = (line) => console.log('ci-router: nx index ' + line);\nconst lstat = (p) => fs.lstatSync(p, { throwIfNoEntry: false });\nconst timeUp = () => Date.now() > STOP;\n\n// What Nx's native machine_uid reads on Linux: the first readable of the dbus file and /etc/machine-id, trimmed (an\n// empty file included; an unreadable one is skipped). null = none readable.\nconst ID_FILES = ['/var/lib/dbus/machine-id', '/etc/machine-id'];\nfunction rawMachineId() {\n  for (const file of ID_FILES) {\n    try {\n      return fs.readFileSync(ROOT + file, 'utf8').trim();\n    } catch (e) {\n      continue;\n    }\n  }\n  return null;\n}\n// Only a lower-case 32 hex id is a name this step writes.\nconst machineId = () => {\n  const id = rawMachineId();\n  return id !== null && DB_FILE.test(id + '.db') ? id : '';\n};\n\n// A sandbox without systemd (Munito's fresh one) can boot with no machine id at all, or an empty file: Nx then keeps\n// its index under a fixed fallback name and the writer records no id. Only that case is fixed: a missing or empty file\n// gets a random id (the valid /etc id for an empty dbus file), written atomically; any id already there, a link and a\n// provider's or the fork identity script's id are left exactly as they are.\nfunction writeId(file, id) {\n  const tmp = file + '.ci-router-tmp';\n  try {\n    fs.rmSync(tmp, { force: true });\n    fs.writeFileSync(tmp, id + '\\n', { flag: 'wx', mode: 0o444 });\n    fs.renameSync(tmp, file);\n  } catch (e) {\n    fs.rmSync(tmp, { force: true });\n    throw e;\n  }\n}\nfunction ensureMachineId() {\n  const raw = rawMachineId();\n  if (raw !== null && raw !== '') return false;\n  const etc = ROOT + '/etc/machine-id';\n  const dbus = ROOT + '/var/lib/dbus/machine-id';\n  const etcStat = lstat(etc);\n  const dbusStat = lstat(dbus);\n  if ((etcStat && !etcStat.isFile()) || (dbusStat && !dbusStat.isFile())) return false;\n  let id = '';\n  if (etcStat) {\n    try {\n      id = fs.readFileSync(etc, 'utf8').trim();\n    } catch (e) {\n      return false;\n    }\n  }\n  if (id !== '' && !DB_FILE.test(id + '.db')) return false;\n  if (id === '') {\n    id = require('crypto').randomBytes(16).toString('hex');\n    writeId(etc, id);\n  }\n  if (dbusStat && fs.readFileSync(dbus, 'utf8').trim() === '') writeId(dbus, id);\n  return true;\n}\n\nfunction readWriters(file) {\n  const st = lstat(file);\n  if (!st || !st.isFile() || st.size > 1024) return [];\n  return fs.readFileSync(file, 'utf8').split('\\n').filter((l) => /^[0-9a-f]{32}$/.test(l)).slice(-MAX_WRITERS);\n}\n\nfunction writeWriters(file, ids) {\n  const tmp = file + '.tmp';\n  fs.rmSync(tmp, { force: true });\n  fs.writeFileSync(tmp, ids.join('\\n') + '\\n', { flag: 'wx', mode: 0o644 });\n  fs.renameSync(tmp, file);\n}\n\n// Breadth first over real directories only (a link is never followed), bounded by entries, count and time.\nfunction dataDirs(root) {\n  const found = [];\n  const queue = [root];\n  let seen = 0;\n  while (queue.length > 0) {\n    const cur = queue.shift();\n    const entries = fs.readdirSync(cur, { withFileTypes: true });\n    for (const entry of entries) {\n      if (++seen > MAX_ENTRIES || timeUp()) return { found, complete: false };\n      if (!entry.isDirectory() || SKIP[entry.name] === true) continue;\n      const full = path.join(cur, entry.name);\n      if (entry.name === 'workspace-data') {\n        if (found.length >= MAX_WORKSPACES) return { found, complete: false };\n        found.push(full);\n      } else queue.push(full);\n    }\n  }\n  return { found, complete: true };\n}\n\n// The row count of a clean Nx index (a hot journal or WAL, a foreign or damaged file, another schema and a row without\n// its task directory are null), read without writing to it.\nfunction rowCount(Database, file, cache) {\n  const st = lstat(file);\n  if (!st || !st.isFile() || st.size > MAX_DB_BYTES) return null;\n  const wal = lstat(file + '-wal');\n  if ((wal && wal.size > 0) || lstat(file + '-journal')) return null;\n  const uri = 'file:' + file.replace(/%/g, '%25').replace(/[?#]/g, (c) => (c === '?' ? '%3f' : '%23')) + '?mode=ro&immutable=1';\n  const db = new Database(uri, { readOnly: true });\n  try {\n    const meta = db.prepare(\"SELECT value FROM metadata WHERE key = 'NX_VERSION'\").get();\n    if (!meta || typeof meta.value !== 'string') return null;\n    const columns = db.prepare('PRAGMA table_info(cache_outputs)').all().map((c) => c.name);\n    if (columns.length === 0) return 0;\n    if (!COLUMNS.every((c) => columns.indexOf(c) >= 0)) return null;\n    let n = 0;\n    for (const row of db.prepare('SELECT hash FROM cache_outputs').iterate()) {\n      if (++n > MAX_ROWS || n % 1000 === 0 && timeUp()) return null;\n      if (typeof row.hash !== 'string' || !HASH.test(row.hash)) return null;\n      const dir = lstat(path.join(cache, row.hash));\n      if (!dir || !dir.isDirectory()) return null;\n    }\n    return n;\n  } finally {\n    db.close();\n  }\n}\n\nfunction sidecars(base) {\n  return ['', '-wal', '-shm', '-journal'].some((s) => lstat(base + s));\n}\n\nfunction moveIndex(dir, id, writers, Database) {\n  const names = fs.readdirSync(dir).filter((n) => DB_FILE.test(n));\n  if (names.length === 0) return 'no_index';\n  if (names.indexOf(id + '.db') >= 0) return 'present';\n  const mine = writers.slice().reverse().map((w) => w + '.db').filter((n) => names.indexOf(n) >= 0).slice(0, 4);\n  if (mine.length === 0) return 'unrecorded';\n  const cache = path.join(path.dirname(dir), 'cache');\n  const cacheStat = lstat(cache);\n  if (!cacheStat || !cacheStat.isDirectory()) return 'no_cache';\n  if (!Database) return 'no_sqlite';\n  let best = null;\n  let bestRows = 0;\n  for (const name of mine) {\n    const file = path.join(dir, name);\n    let rows = null;\n    try {\n      rows = rowCount(Database, file, cache);\n    } catch (e) {\n      rows = null;\n    }\n    if (rows !== null && rows > bestRows) {\n      best = file;\n      bestRows = rows;\n    }\n  }\n  if (!best) return 'unusable';\n  const dest = path.join(dir, id + '.db');\n  if (sidecars(dest)) return 'unusable';\n  fs.renameSync(best, dest);\n  return '';\n}\n\nfunction main() {\n  const mount = lstat(MOUNT);\n  if (!mount || !mount.isDirectory()) return;\n  const data = lstat(path.join(MOUNT, 'data'));\n  const root = path.join(MOUNT, 'data', 'cache');\n  const cacheRoot = lstat(root);\n  if (!data || !data.isDirectory() || data.dev !== mount.dev || !cacheRoot || !cacheRoot.isDirectory() || cacheRoot.dev !== mount.dev) return;\n  let id = machineId();\n  if (!id && ensureMachineId()) {\n    id = machineId();\n    say('machine id created');\n  }\n  if (!id) {\n    say('not moved (no_machine_id)');\n    return;\n  }\n  const marker = path.join(MOUNT, \".ci-router-nx-writers\");\n  const writers = readWriters(marker);\n  let Database = null;\n  try {\n    Database = require('node:sqlite').DatabaseSync;\n  } catch (e) {\n    Database = null;\n  }\n  if (WRITABLE && writers.indexOf(id) < 0) {\n    try {\n      writeWriters(marker, writers.concat([id]).slice(-MAX_WRITERS));\n    } catch (e) {\n      say('not moved (other)');\n      return;\n    }\n    say('writer recorded');\n  }\n  const scan = dataDirs(root);\n  for (const dir of scan.found) {\n    let reason = 'other';\n    try {\n      reason = moveIndex(dir, id, writers, Database);\n    } catch (e) {\n      reason = 'other';\n    }\n    say(reason ? 'not moved (' + reason + ')' : 'moved to this machine id');\n  }\n  if (scan.found.length === 0) say('not moved (no_workspace)');\n  if (!scan.complete) say('scan stopped (limit)');\n}\n\ntry {\n  main();\n} catch (e) {\n  say('not moved (other)');\n}\n";

function nxIndex(st) {
  const ms = Math.min(NX_INDEX_MS, left());
  if (!(ms > 500)) return;
  const r = childProcess.spawnSync(process.execPath, ['--no-warnings', '--max-old-space-size=192', '-e', NX_CHILD, MOUNT, st.writable ? 'w' : 'r', String(NX_INDEX_ENTRIES), String(ms)], {
    encoding: 'utf8',
    timeout: ms + 500,
    killSignal: 'SIGKILL',
    stdio: ['ignore', 'pipe', 'ignore'],
    maxBuffer: 65536,
  });
  if (r.error) {
    console.log('ci-router: nx index not moved (timeout)');
    return;
  }
  for (const line of String(r.stdout || '').split(String.fromCharCode(10))) {
    if (/^ci-router: nx index (moved to this machine id|machine id created|writer recorded|not moved [(][a-z_]+[)]|scan stopped [(]limit[)])$/.test(line)) console.log(line);
  }
}

const START_MS = num('CI_ROUTER_VOLUME_START_MS', 45000);
const ARCHIVE_START_MS = num('CI_ROUTER_VOLUME_START_MS', 105000);

// A non-root runner (CI_ROUTER_VOLUME_USER, set by the wrapper's sudo): the cache goes into that user's home and what
// the hook makes or unpacks there is that user's. Null = the job runs as root, as before.
let OWNER = null;
function lookupOwner(name) {
  if (!/^[a-z_][a-z0-9_-]{0,31}$/.test(name)) return null;
  let text;
  try {
    text = fs.readFileSync(ROOT + '/etc/passwd', 'utf8');
  } catch (e) {
    return null;
  }
  const lines = text.split(String.fromCharCode(10));
  for (let i = 0; i < lines.length; i++) {
    const f = lines[i].split(':');
    if (f.length < 7 || f[0] !== name) continue;
    const uid = Number(f[2]);
    const gid = Number(f[3]);
    const home = f[5];
    if (!Number.isInteger(uid) || uid <= 0 || !Number.isInteger(gid) || gid < 0) return null;
    if (!/^[/][A-Za-z0-9._/-]+$/.test(home) || home.split('/').indexOf('..') >= 0) return null;
    try {
      if (!fs.statSync(ROOT + home).isDirectory()) return null;
    } catch (e) {
      return null;
    }
    return { ids: uid + ':' + gid, home: home.replace(/[/]+$/, '') };
  }
  return null;
}
function homeDirs(home) {
  const out = {};
  for (const name of Object.keys(DIRS)) {
    out[name] = DIRS[name].indexOf('/root/') === 0 ? home + DIRS[name].slice('/root'.length) : DIRS[name];
  }
  return out;
}
// Cargo keeps its registry and git caches under CARGO_HOME, which defaults to the home. A prebaked image whose runner
// starts in a login shell (Munito runs its commands under bash -lc) gets CARGO_HOME=/opt/cargo from the bake's
// profile.d file. The hook inherits the runner's environment (sudo -E for a non-root runner), so it binds the same data
// directories where this runner's cargo writes.
function cargoHomeDirs(dirs) {
  const home = E.CARGO_HOME;
  if (!home || !path.isAbsolute(home) || path.normalize(home) !== home || home === '/') return dirs;
  return Object.assign({}, dirs, { 'cargo-registry': home + '/registry', 'cargo-git': home + '/git' });
}
// The git mirror stays root's, but the runner user's git reads it through the seeded workspace's alternates: every
// entry readable, every directory traversable, nothing writable but by root, whatever umask made it. Links are left.
function shareTree(p) {
  const st = fs.lstatSync(p);
  if (st.isSymbolicLink()) return;
  const mode = st.mode & 0o7777;
  let next = (mode | 0o444) & ~0o022;
  if (st.isDirectory()) next |= 0o111;
  if (next !== mode) fs.chmodSync(p, next);
  if (st.isDirectory()) {
    const names = fs.readdirSync(p);
    for (let i = 0; i < names.length; i++) shareTree(path.join(p, names[i]));
  }
}
// chown -h: a link in the cache is never followed out of it.
function own(p) {
  return !OWNER || run('chown', ['-hR', OWNER.ids, p], { timeout: 120000 }).ok;
}

function rootDisk() {
  if (E.CI_ROUTER_VOLUME_ROOT_DISK) return E.CI_ROUTER_VOLUME_ROOT_DISK;
  try {
    const dev = fs.statSync('/', { bigint: true }).dev;
    const major = ((dev >> 8n) & 0xfffn) | ((dev >> 32n) & ~0xfffn);
    const minor = (dev & 0xffn) | ((dev >> 12n) & ~0xffn);
    const real = fs.realpathSync('/sys/dev/block/' + major + ':' + minor);
    return path.basename(fs.existsSync(path.join(real, 'partition')) ? path.dirname(real) : real);
  } catch (e) {
    return null;
  }
}

function findDevice() {
  if (E.CI_ROUTER_VOLUME_DEVICE) return { dev: E.CI_ROUTER_VOLUME_DEVICE };
  const root = rootDisk();
  if (!root) return { reason: 'no_device' };
  const dir = E.CI_ROUTER_VOLUME_BYID || '/dev/disk/by-id';
  let names;
  try {
    names = fs.readdirSync(dir);
  } catch (e) {
    return { reason: 'no_device' };
  }
  const found = [];
  for (const name of names) {
    if (name.indexOf('nvme-Amazon_Elastic_Block_Store_') !== 0 || name.indexOf('-part') >= 0) continue;
    let real;
    try {
      real = fs.realpathSync(path.join(dir, name));
    } catch (e) {
      continue;
    }
    if (path.basename(real) === root || found.indexOf(real) >= 0) continue;
    found.push(real);
  }
  if (found.length === 0) return { reason: 'no_device' };
  if (found.length > 1) return { reason: 'many_devices' };
  return { dev: found[0] };
}

// user: 'tree' = the runner user's cache directory (it owns the source and every directory made for the target);
// 'path' = only the directories made for the target are the user's (the git mirror stays root's, read-only to jobs).
function bindDir(st, src, dst, fresh, user) {
  mkdir(src);
  const made = mkdir(dst);
  if (user && made && !own(made)) return false;
  if (fresh && !run('cp', ['-a', dst + '/.', src + '/'], { timeout: 30000 }).ok) return false;
  if (user === 'tree' && !own(src)) return false;
  if (!run('mount', ['--bind', src, dst], { timeout: 10000 }).ok) return false;
  st.binds.push(dst);
  saveState(st);
  return true;
}

function seed(mirror) {
  const ws = E.GITHUB_WORKSPACE;
  const url = seedUrl();
  if (!ws || !url) return false;
  const mirrorDir = path.join(MOUNT, 'git', mirror);
  if (!fs.existsSync(path.join(mirrorDir, 'HEAD'))) return false;
  let entries = [];
  try {
    entries = fs.readdirSync(ws);
  } catch (e) {
    entries = [];
  }
  if (entries.length > 0) return false;
  const tip = git(['--git-dir', mirrorDir, 'rev-parse', '--verify', '--quiet', 'HEAD^{commit}']);
  const sha = tip.out.trim();
  if (!tip.ok || !/^[0-9a-f]{40,64}$/.test(sha)) return false;
  const made = mkdir(ws);
  if (made && !own(made)) return false;
  try {
    if (!git(['-C', ws, 'init', '-q']).ok) throw new Error('init');
    const objects = path.join(ws, '.git', 'objects');
    mkdir(path.join(objects, 'info'));
    const rel = path.relative(objects, path.join(GIT_DIR, mirror, 'objects'));
    fs.writeFileSync(path.join(objects, 'info', 'alternates'), rel + String.fromCharCode(10));
    if (!git(['-C', ws, 'remote', 'add', 'origin', url]).ok) throw new Error('remote');
    if (!git(['-C', ws, 'update-ref', '--no-deref', 'HEAD', sha]).ok) throw new Error('ref');
    if (!own(path.join(ws, '.git'))) throw new Error('own');
  } catch (e) {
    fs.rmSync(path.join(ws, '.git'), { recursive: true, force: true });
    throw e;
  }
  return true;
}

function openDisk(st, un) {
  if (!lookPath('cryptsetup')) return 'no_cryptsetup';
  const found = findDevice();
  if (found.reason) return found.reason;
  const dev = found.dev;
  const crypt = (args) => run('cryptsetup', args, { timeout: 20000, input: un.key });
  if (un.fresh) {
    const format = ['luksFormat', '--type', 'luks2', '--cipher', 'aes-xts-plain64', '--key-size', '512', '--pbkdf', 'pbkdf2', '--pbkdf-force-iterations', '1000', '--batch-mode', '--key-file', '-', dev];
    if (!crypt(format).ok) return 'format_failed';
  }
  st.mapped = true;
  saveState(st);
  if (!crypt(['open', '--type', 'luks2', '--key-file', '-', dev, MAPPER]).ok) {
    st.mapped = false;
    saveState(st);
    return 'open_failed';
  }
  if (un.fresh && !run('mkfs.ext4', ['-q', MAPPER_DEV], { timeout: 60000 }).ok) return 'mkfs_failed';
  mkdir(MOUNT);
  if (!run('mount', ['-o', 'noatime', MAPPER_DEV, MOUNT], { timeout: 15000 }).ok) return 'mount_failed';
  st.mounted = true;
  saveState(st);
  return null;
}

// briq named volumes (D28): no device. The key goes to the kernel (fscryptctl add_key, on stdin), and the cache is the
// fscrypt directory MOUNT on the volume: created with a v2 policy under that key on a fresh run, and on a restored run
// accepted only with a v2 policy that names the key and none of the flags that weaken it.
function fscryptctl(args, input) {
  return run('fscryptctl', args, { timeout: 20000, input: input });
}
// A kernel can take an Adiantum policy without the cipher, then refuse every write under it (ENOPKG): each policy
// is kept only once a file can be written under it, and AES-256-XTS gets a fresh directory.
function writable(dir) {
  try {
    fs.writeFileSync(dir + '/.cir-probe', '');
    fs.rmSync(dir + '/.cir-probe');
    return true;
  } catch {
    return false;
  }
}
function setPolicy(id, dir) {
  if (fscryptctl(['set_policy', '--contents=Adiantum', '--filenames=Adiantum', '--padding=32', id, dir]).ok && writable(dir)) return true;
  fs.rmSync(dir, { recursive: true, force: true });
  mkdir(dir);
  fs.chmodSync(dir, 0o700);
  return fscryptctl(['set_policy', '--padding=32', id, dir]).ok && writable(dir);
}
function policyNames(id, dir) {
  const r = fscryptctl(['get_policy', dir]);
  if (!r.ok) return false;
  const m = /Master key identifier:\s*([0-9a-f]{32})/.exec(r.out);
  return /Policy version:\s*2\b/.test(r.out) && m !== null && m[1] === id && !/IV_INO_LBLK|DIRECT_KEY/i.test(r.out);
}
function openFscrypt(st, un) {
  if (!lookPath('fscryptctl')) return 'no_fscrypt';
  if (!run('mountpoint', ['-q', FS_OUTER], { timeout: 5000 }).ok) return 'mount_failed';
  const added = fscryptctl(['add_key', FS_OUTER], un.key);
  const id = added.out.trim();
  if (!added.ok || !/^[0-9a-f]{32}$/.test(id)) return 'open_failed';
  st.fscrypt = { keyId: id };
  saveState(st);
  if (un.fresh) {
    fs.rmSync(MOUNT, { recursive: true, force: true });
    mkdir(MOUNT);
    fs.chmodSync(MOUNT, 0o700);
    if (!setPolicy(id, MOUNT)) return 'format_failed';
  } else if (!fs.existsSync(MOUNT) || !policyNames(id, MOUNT) || !writable(MOUNT)) {
    return 'open_failed';
  }
  return null;
}

// The fork warm start: no device. The cache is unpacked from the sealed archive into a plain root-only directory.
async function unpackArchive(st, un) {
  st.archive = true;
  mkdir(MOUNT);
  fs.chmodSync(MOUNT, 0o700);
  st.extracted = true;
  saveState(st);
  if (un.fresh) return null;
  const bad = await forkUnpack(un.key, un.archive);
  un.key.fill(0);
  fs.chmodSync(MOUNT, 0o700);
  return bad;
}

async function mountAll(boot, st, claims) {
  const un = await unlock(boot, claims);
  if (un.reason) return un.reason;
  st.writable = un.writable;
  st.mirror = un.mirror;
  st.maxBytes = un.maxBytes || 0;
  st.profile = un.profile || '';
  saveState(st);

  const opened =
    boot.kind === 'archive' ? await unpackArchive(st, un) : boot.kind === 'fscrypt' ? openFscrypt(st, un) : openDisk(st, un);
  un.key.fill(0);
  if (opened) return opened;

  for (const name of Object.keys(DIRS)) {
    if (!bindDir(st, path.join(MOUNT, 'data', name), ROOT + DIRS[name], un.fresh, 'tree')) return 'bind_failed';
  }

  if (boot.kind !== 'fscrypt') {
    try {
      nxIndex(st);
    } catch (e) {
      console.log('ci-router: nx index not moved (other)');
    }
  }

  if (lookPath('docker')) {
    // An unreadable daemon state stops the step before anything is stopped, signalled, bound or restarted.
    if (dockerdState() === 'unknown') return 'docker_failed';
    const active = (unit) => run('systemctl', ['is-active', '--quiet', unit], { timeout: 10000 }).ok;
    st.docker.units = PLAIN_DOCKER ? [] : ['docker.service', 'lizard-dockerd.service'].filter((u) => (u === 'docker.service' || fs.existsSync(ROOT + '/etc/systemd/system/' + u)) && active(u));
    st.docker.wasActive = PLAIN_DOCKER ? dockerdRunning() : st.docker.units.length > 0;
    st.docker.stopped = true;
    saveState(st);
    if (!dockerStop()) return 'docker_failed';
    if (!bindDir(st, path.join(MOUNT, 'data', 'docker'), DOCKER_DIR, un.fresh)) return 'docker_failed';
    st.docker.bound = true;
    saveState(st);
    st.docker.pinned = pinDockerStore();
    saveState(st);
    if (st.docker.wasActive && !dockerStart(st.docker.units)) return 'docker_failed';
    st.docker.stopped = false;
    saveState(st);
  }

  if (OWNER) {
    try {
      mkdir(path.join(MOUNT, 'git'));
      shareTree(path.join(MOUNT, 'git'));
    } catch (e) {
      return 'bind_failed';
    }
  }
  if (!bindDir(st, path.join(MOUNT, 'git'), GIT_DIR, un.fresh, 'path')) return 'bind_failed';

  try {
    st.seeded = seed(un.mirror);
  } catch (e) {
    return 'seed_failed';
  }
  return null;
}

async function main() {
  const st = { ok: false, kind: '', writable: false, mapped: false, mounted: false, archive: false, extracted: false, fscrypt: null, maxBytes: 0, profile: '', mirror: '', seeded: false, binds: [], docker: { wasActive: false, stopped: false, bound: false } };
  let boot;
  try {
    mkdir(STATE_DIR);
    boot = readBoot();
    if (boot.kind === 'fscrypt') useFscrypt();
    st.kind = boot.kind || '';
    deadline = T0 + (boot.kind === 'archive' ? ARCHIVE_START_MS : START_MS);
    watchdog(deadline - T0 + 15000);
    saveState(st);
  } catch (e) {
    return;
  }
  const claims = { repositoryId: Number(E.GITHUB_REPOSITORY_ID), runId: Number(E.GITHUB_RUN_ID), runAttempt: Number(E.GITHUB_RUN_ATTEMPT) };
  let reason = null;
  try {
    if (typeof process.getuid === 'function' && process.getuid() !== 0 && !ROOT) reason = 'other';
    else if (E.CI_ROUTER_VOLUME_USER && boot.kind !== 'fscrypt' && !(OWNER = lookupOwner(E.CI_ROUTER_VOLUME_USER))) reason = 'other';
    else if (![claims.repositoryId, claims.runId, claims.runAttempt].every((n) => Number.isInteger(n) && n > 0)) reason = 'unlock_error';
    else {
      if (OWNER) DIRS = homeDirs(OWNER.home);
      if (boot.kind !== 'fscrypt') DIRS = cargoHomeDirs(DIRS);
      reason = await mountAll(boot, st, claims);
    }
  } catch (e) {
    reason = 'other';
  }
  if (reason) {
    const why = timedOut ? 'timeout' : reason;
    try {
      await teardown(st, true);
      removePlaintext(st, 30000);
    } catch (e) {
      st.ok = false;
    }
    st.ok = false;
    saveState(st);
    console.log('ci-router: volume not used (' + why + '); the job runs cold');
    if (forkUnpackDetail && (why === 'extract_failed' || reason === 'extract_failed')) console.log('ci-router: extract detail: ' + forkUnpackDetail);
    await report(boot, { phase: 'mount_failed', reason: why, ms: Date.now() - T0 });
    return;
  }
  st.ok = true;
  saveState(st);
  console.log('ci-router: volume mounted' + (st.seeded ? ' (workspace seeded)' : ''));
  await report(boot, { phase: 'mounted', seeded: st.seeded, ms: Date.now() - T0 });
  if (st.profile === PROFILE_CARGO_SPLIT) cargoSplit(st);
}

if (process.argv[3] === 'restart-dockerd') {
  // The job-started shim, when this script was killed with Docker stopped: Docker is started again as it was found.
  plainDockerStart();
  process.exit(0);
} else {
  main().then(() => process.exit(0), () => process.exit(0));
}
CI_ROUTER_VOLUME_START_EOF
  cat > ci-router-volume-completed.cjs <<'CI_ROUTER_VOLUME_COMPLETED_EOF' || return 1
'use strict';
const fs = require('fs');
const path = require('path');
const childProcess = require('child_process');

const E = process.env;
const ROOT = E.CI_ROUTER_VOLUME_ROOT || '';
let MOUNT = ROOT + "/mnt/ci-router-volume";
let DIRS = {"cache":"/root/.cache","npm":"/root/.npm","cargo-registry":"/root/.cargo/registry","cargo-git":"/root/.cargo/git","go-mod":"/root/go/pkg/mod","gradle-caches":"/root/.gradle/caches","m2-repository":"/root/.m2/repository"};
let DOCKER_DIR = ROOT + "/var/lib/docker";
const GIT_DIR = ROOT + "/opt/actions-runner/_work/_ci-router-git";
const FS_OUTER = ROOT + "/run/ci-router-outer";
// briq named volumes (D28): the cache is an fscrypt directory on the briq's /ci volume, bound over the briq layout's
// directories, and Docker is a plain background dockerd (no systemd in the image).
let PLAIN_DOCKER = false;
// The store is also pinned to overlay2 (a briq's /ci volume only): a Docker the guest already runs keeps its own driver.
let PIN_OVERLAY2 = false;
function useFscrypt() {
  MOUNT = ROOT + "/run/ci-router-outer/.ci-router/cache";
  DIRS = {"npm":"/ci/cache/npm","pnpm":"/ci/cache/pnpm","yarn":"/ci/cache/yarn","pip":"/ci/cache/pip","xdg":"/ci/cache/xdg","go-build":"/ci/cache/go-build","go-mod":"/ci/cache/go-mod","cargo-registry":"/ci/cache/cargo-registry","cargo-git":"/ci/cache/cargo-git","toolcache":"/ci/toolcache"};
  DOCKER_DIR = ROOT + "/ci/docker";
  PLAIN_DOCKER = true;
  PIN_OVERLAY2 = true;
}
const MAPPER = 'ci-router-volume';
const MAPPER_DEV = '/dev/mapper/' + MAPPER;
const STATE_DIR = process.argv[2];
const T0 = Date.now();
const num = (name, dflt) => {
  const n = Number(E[name]);
  return Number.isFinite(n) && n > 0 ? n : dflt;
};
const RETRY_MS = num('CI_ROUTER_VOLUME_RETRY_MS', 1000);
process.env.PATH = (E.PATH || '') + (E.CI_ROUTER_VOLUME_SBIN !== undefined ? E.CI_ROUTER_VOLUME_SBIN : ':/usr/local/sbin:/usr/sbin:/sbin');

// A guest that was not booted by systemd (PID 1 is a plain init, as on Orble) has no unit to stop: Docker is a background dockerd.
if (!fs.existsSync(ROOT + '/run/systemd/system')) PLAIN_DOCKER = true;

let deadline = T0;
let timedOut = false;
const left = () => deadline - Date.now();
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const mkdir = (p) => fs.mkdirSync(p, { recursive: true });
const gitEnv = Object.assign({}, process.env, { GIT_TERMINAL_PROMPT: '0', GIT_OPTIONAL_LOCKS: '0' });

function run(cmd, args, opts) {
  const o = opts || {};
  const budget = o.force ? o.timeout : Math.min(o.timeout, left());
  if (!(budget > 0)) {
    timedOut = true;
    return { ok: false, out: '' };
  }
  const r = childProcess.spawnSync(cmd, args, {
    input: o.input,
    encoding: 'utf8',
    timeout: budget,
    killSignal: 'SIGKILL',
    stdio: [o.input ? 'pipe' : 'ignore', 'pipe', 'ignore'],
    env: o.env || process.env,
  });
  if (r.error && r.error.code === 'ETIMEDOUT') timedOut = true;
  return { ok: !r.error && r.status === 0, out: r.stdout || '' };
}
const git = (args, opts) => run('git', args, Object.assign({ timeout: 15000, env: gitEnv }, opts || {}));

function lookPath(name) {
  const dirs = (process.env.PATH || '').split(':');
  for (let i = 0; i < dirs.length; i++) {
    if (!dirs[i]) continue;
    try {
      fs.accessSync(path.join(dirs[i], name), fs.constants.X_OK);
      return true;
    } catch (e) {
      continue;
    }
  }
  return false;
}

function saveState(st) {
  const f = path.join(STATE_DIR, 'state.json');
  fs.writeFileSync(f + '.tmp', JSON.stringify(st), { mode: 0o600 });
  fs.renameSync(f + '.tmp', f);
}
function loadState() {
  try {
    return JSON.parse(fs.readFileSync(path.join(STATE_DIR, 'state.json'), 'utf8'));
  } catch (e) {
    return null;
  }
}
function readBoot() {
  const b = JSON.parse(Buffer.from(fs.readFileSync(path.join(STATE_DIR, 'boot'), 'utf8').trim(), 'base64').toString('utf8'));
  if (!b || typeof b.api !== 'string' || typeof b.runId !== 'string' || typeof b.token !== 'string') throw new Error('boot');
  return b;
}

async function report(boot, body) {
  try {
    const res = await fetch(boot.api + '/v1/runs/' + encodeURIComponent(boot.runId) + '/volume/report', {
      method: 'POST',
      headers: { authorization: 'Bearer ' + boot.token, 'content-type': 'application/json' },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(num('CI_ROUTER_VOLUME_REPORT_MS', 5000)),
    });
    await res.arrayBuffer();
    return res.ok;
  } catch (e) {
    return false;
  }
}

function seedUrl() {
  const server = (E.GITHUB_SERVER_URL || 'https://github.com').replace(/[/]+$/, '');
  return E.GITHUB_REPOSITORY ? server + '/' + E.GITHUB_REPOSITORY : '';
}

// Docker 29 keeps image layers under /var/lib/containerd with its containerd image store, which is not on
// the volume: pin the classic overlay2 store (everything under the Docker data root). Best effort.
// Returns what to put back on a rollback ({ prev: the old text, or null when there was no file}), or
// null when nothing was changed.
const DAEMON_JSON = ROOT + '/etc/docker/daemon.json';

function writeAtomic(file, text) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = file + '.ci-router-tmp';
  fs.writeFileSync(tmp, text);
  fs.renameSync(tmp, file);
}

// On a briq the driver is pinned too: overlayfs on an fscrypt directory must fail loudly (and roll back), never fall
// back to the vfs driver unnoticed.
function pinDockerStore() {
  try {
    let prev = null;
    let cfg = {};
    if (fs.existsSync(DAEMON_JSON)) {
      prev = fs.readFileSync(DAEMON_JSON, 'utf8');
      cfg = JSON.parse(prev);
    }
    if (typeof cfg !== 'object' || cfg === null || Array.isArray(cfg)) return null;
    if (cfg.features !== undefined && (typeof cfg.features !== 'object' || cfg.features === null || Array.isArray(cfg.features))) return null;
    const features = cfg.features || {};
    const driver = PIN_OVERLAY2 && cfg['storage-driver'] !== 'overlay2';
    if (features['containerd-snapshotter'] === false && !driver) return null;
    cfg.features = Object.assign({}, features, { 'containerd-snapshotter': false });
    if (driver) cfg['storage-driver'] = 'overlay2';
    writeAtomic(DAEMON_JSON, JSON.stringify(cfg) + '\n');
    return { prev };
  } catch (e) {
    return null;
  }
}

function restoreDockerStore(pinned) {
  try {
    if (pinned.prev === null) fs.unlinkSync(DAEMON_JSON);
    else writeAtomic(DAEMON_JSON, pinned.prev);
  } catch (e) {
    return;
  }
}

const pause = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
// A dockerd that exited but was not reaped still has a /proc entry: a non-root runner is exec'd under runuser, which waits
// only for its own child, so the dockerd the bootstrap started in the background stays a zombie after the stop. A zombie
// is not running, and neither is a pid that is gone; a pid whose state cannot be read counts as running.
function zombie(pid) {
  try {
    const stat = fs.readFileSync(ROOT + '/proc/' + pid + '/stat', 'utf8');
    return stat.slice(stat.lastIndexOf(')') + 2, stat.lastIndexOf(')') + 3) === 'Z';
  } catch (e) {
    return Boolean(e) && e.code === 'ENOENT';
  }
}
// The state of the daemon, read from /proc (no procps needed): 'running' when a process whose comm is dockerd is not a
// zombie, 'absent' when none is, 'unknown' when /proc or a comm cannot be read. Nothing treats unknown as absent or as
// something to signal or restart: the docker step fails first.
function dockerdState() {
  try {
    let running = false;
    for (const n of fs.readdirSync(ROOT + '/proc')) {
      if (!/^[0-9]+$/.test(n)) continue;
      let comm;
      try {
        comm = fs.readFileSync(ROOT + '/proc/' + n + '/comm', 'utf8').trim();
      } catch (e) {
        if (e && e.code === 'ENOENT') continue;
        return 'unknown';
      }
      if (comm === 'dockerd' && !zombie(n)) running = true;
    }
    return running ? 'running' : 'absent';
  } catch (e) {
    return 'unknown';
  }
}
const dockerdRunning = () => dockerdState() !== 'absent';
function dockerdPid() {
  try {
    for (const n of fs.readdirSync(ROOT + '/proc'))
      if (/^[0-9]+$/.test(n) && fs.readFileSync(ROOT + '/proc/' + n + '/comm', 'utf8').trim() === 'dockerd') return n;
  } catch (e) {
    return '';
  }
  return '';
}
// A plain dockerd is stopped by signal, started again in its own session without the runner's RUNNER_TRACKING_ID (the
// runner's orphan cleanup would kill it), and up only once the socket answers. It is started as it was found: its argv
// and a few daemon variables are read before the stop (Orble's orble-dockerd runs it with flags against a containerd of
// its own and DOCKER_INSECURE_NO_IPTABLES_RAW, and a bare dockerd there waits on that containerd and never comes up).
const DOCKERD_BIN = /^(dockerd|\/usr(\/local)?\/s?bin\/dockerd|\/s?bin\/dockerd)$/;
const DOCKERD_ENV = /^DOCKER_(INSECURE_NO_IPTABLES_RAW|RAMDISK|TMPDIR|MIN_API_VERSION|DEBUG)$/;
let dockerdAsFound = null;
const dockerdFoundFile = () => path.join(STATE_DIR, 'dockerd-found.json');
function captureDockerd() {
  dockerdAsFound = null;
  try {
    fs.unlinkSync(dockerdFoundFile());
  } catch (e) {
    dockerdAsFound = null;
  }
  try {
    const pid = dockerdPid();
    if (!/^[0-9]+$/.test(pid)) return;
    const argv = fs.readFileSync(ROOT + '/proc/' + pid + '/cmdline', 'utf8').split('\0').filter(Boolean);
    if (argv.length === 0 || !DOCKERD_BIN.test(argv[0])) return;
    const env = {};
    for (const kv of fs.readFileSync(ROOT + '/proc/' + pid + '/environ', 'utf8').split('\0')) {
      const i = kv.indexOf('=');
      if (i > 0 && DOCKERD_ENV.test(kv.slice(0, i))) env[kv.slice(0, i)] = kv.slice(i + 1);
    }
    dockerdAsFound = { argv: argv, env: env };
    fs.writeFileSync(dockerdFoundFile(), JSON.stringify(dockerdAsFound) + '\n', { mode: 0o600 });
  } catch (e) {
    return;
  }
}
function foundDockerd() {
  if (dockerdAsFound) return dockerdAsFound;
  try {
    const f = JSON.parse(fs.readFileSync(dockerdFoundFile(), 'utf8'));
    if (!Array.isArray(f.argv) || f.argv.length === 0 || !f.argv.every((a) => typeof a === 'string') || !DOCKERD_BIN.test(f.argv[0])) return null;
    const env = {};
    for (const k of Object.keys(f.env || {})) if (DOCKERD_ENV.test(k) && typeof f.env[k] === 'string') env[k] = f.env[k];
    dockerdAsFound = { argv: f.argv, env: env };
    return dockerdAsFound;
  } catch (e) {
    return null;
  }
}
function plainDockerStop() {
  const found = dockerdState();
  if (found === 'absent') return true;
  if (found === 'unknown') return false;
  captureDockerd();
  run('pkill', ['-TERM', '-x', 'dockerd'], { timeout: 5000, force: true });
  const until = Date.now() + 20000;
  while (Date.now() < until) {
    const now = dockerdState();
    if (now === 'absent') return true;
    if (now === 'unknown') return false;
    pause(200);
  }
  return false;
}
function plainDockerStart() {
  const found = foundDockerd();
  const env = Object.assign({}, process.env, found ? found.env : {});
  delete env.RUNNER_TRACKING_ID;
  let out = 'ignore';
  try {
    out = fs.openSync(ROOT + '/var/log/dockerd.log', 'a');
  } catch (e) {
    out = 'ignore';
  }
  try {
    childProcess.spawn('setsid', found ? found.argv : ['dockerd'], { detached: true, stdio: ['ignore', out, out], env: env }).unref();
  } catch (e) {
    return false;
  }
  const until = Date.now() + 20000;
  while (Date.now() < until) {
    if (run('docker', ['info'], { timeout: 5000, force: true }).ok) return true;
    pause(300);
  }
  return false;
}
// A guest may run Docker without both systemd units (no docker.socket, or no unit at all): systemctl stop of a unit that
// is not loaded exits non-zero though nothing needs stopping. Stop what is loaded, then require that no dockerd runs.
function systemdDockerStop() {
  // Lizard (the provider's boot installs it): the unit that runs the wrapper's dockerd. It is named apart from docker.service
  // so a Docker package installed later keeps its own unit.
  const units = ['docker.socket', 'docker.service'];
  if (fs.existsSync(ROOT + '/etc/systemd/system/lizard-dockerd.service')) units.push('lizard-dockerd.service');
  if (run('systemctl', ['stop'].concat(units), { timeout: 20000, force: true }).ok) return true;
  const loaded = units.filter(
    (unit) => run('systemctl', ['show', '-p', 'LoadState', '--value', unit], { timeout: 10000, force: true }).out.trim() === 'loaded',
  );
  if (loaded.length > 0 && !run('systemctl', ['stop'].concat(loaded), { timeout: 20000, force: true }).ok) return false;
  return !dockerdRunning();
}
const dockerStop = () => (PLAIN_DOCKER ? plainDockerStop() : systemdDockerStop());
// The units that were active when the mount began are the ones started again (Lizard's lizard-dockerd.service when that ran).
const dockerStart = (units) => (PLAIN_DOCKER ? plainDockerStart() : (units && units.length ? units : ['docker.service']).every((u) => run('systemctl', ['start', u], { timeout: 20000, force: true }).ok));

async function unmount(p) {
  for (let i = 0; i < 3; i++) {
    if (run('umount', [p], { timeout: 10000, force: true }).ok) return true;
    if (i < 2) await sleep(RETRY_MS);
  }
  return false;
}

async function teardown(st, restartDocker) {
  let fail = null;
  const note = (reason) => {
    if (!fail) fail = reason;
  };
  if (st.docker.bound && !st.docker.stopped) {
    st.docker.stopped = true;
    if (!dockerStop()) note('docker_failed');
  }
  for (let i = st.binds.length - 1; i >= 0; i--) {
    if (await unmount(st.binds[i])) {
      if (st.binds[i] === DOCKER_DIR) st.docker.bound = false;
      st.binds.splice(i, 1);
    } else {
      note('unmount_failed');
    }
  }
  if (restartDocker && st.docker.pinned) {
    restoreDockerStore(st.docker.pinned);
    st.docker.pinned = null;
  }
  if (st.docker.stopped && restartDocker && st.docker.wasActive) {
    if (dockerStart(st.docker.units)) st.docker.stopped = false;
    else note('docker_failed');
  }
  if (st.mounted) {
    if (await unmount(MOUNT)) st.mounted = false;
    else note('unmount_failed');
  }
  if (st.mapped && !st.mounted) {
    if (run('cryptsetup', ['close', MAPPER], { timeout: 15000, force: true }).ok) st.mapped = false;
    else note('close_failed');
  }
  // Nothing reaches the disk in plaintext either way: a key the kernel cannot drop yet (files still open) is no failure.
  if (st.fscrypt && st.binds.length === 0) {
    run('fscryptctl', ['remove_key', st.fscrypt.keyId, FS_OUTER], { timeout: 15000, force: true });
    st.fscrypt = null;
  }
  saveState(st);
  return fail;
}

// Archive boots keep the unpacked cache as a plain directory: delete it, but only once nothing is bound from
// it (removing a source while its bind mounts are live would empty the job's directories).
function removePlaintext(st, ms) {
  if (!st.archive || !st.extracted || st.binds.length > 0) return;
  if (run('rm', ['-rf', MOUNT], { timeout: ms, force: true }).ok) {
    st.extracted = false;
    saveState(st);
  }
}

function watchdog(ms) {
  setTimeout(() => process.exit(0), ms);
}
process.on('unhandledRejection', () => process.exit(0));

const COMPLETED_MS = num('CI_ROUTER_VOLUME_COMPLETED_MS', 75000);

function updateMirror(st) {
  const ws = E.GITHUB_WORKSPACE;
  const url = seedUrl();
  if (!ws || !url || !st.mirror) return false;
  if (!fs.existsSync(path.join(ws, '.git'))) return false;
  const safe = ['-c', 'safe.directory=*', '-C', ws];
  const shallow = git(safe.concat(['rev-parse', '--is-shallow-repository']));
  if (!shallow.ok || shallow.out.trim() !== 'false') return false;
  const origin = git(safe.concat(['config', '--local', '--get', 'remote.origin.url']));
  if (!origin.ok || origin.out.trim() !== url) return false;

  const mirror = path.join(MOUNT, 'git', st.mirror);
  mkdir(path.join(MOUNT, 'git'));
  if (!fs.existsSync(path.join(mirror, 'HEAD')) && !git(['init', '--bare', '-q', mirror]).ok) return false;
  const gd = ['--git-dir', mirror];
  const fetched = git(gd.concat(['-c', 'safe.directory=*', 'fetch', '--prune', '--force', '--no-write-fetch-head', ws, '+refs/remotes/origin/*:refs/heads/*', '^refs/remotes/origin/HEAD', '+refs/tags/*:refs/tags/*']), { timeout: 30000 });
  if (!fetched.ok) return false;

  let branch = '';
  if (E.GITHUB_REF && E.GITHUB_REF.indexOf('refs/heads/') === 0) {
    branch = E.GITHUB_REF.slice('refs/heads/'.length);
  } else {
    const head = git(safe.concat(['symbolic-ref', '--short', 'refs/remotes/origin/HEAD']));
    if (head.ok) branch = head.out.trim().replace(/^origin[/]/, '');
  }
  if (branch && /^[0-9A-Za-z._/-]+$/.test(branch) && branch.indexOf('..') < 0) {
    if (git(gd.concat(['show-ref', '--verify', '--quiet', 'refs/heads/' + branch])).ok) {
      git(gd.concat(['symbolic-ref', 'HEAD', 'refs/heads/' + branch]));
    }
  }
  git(gd.concat(['gc', '--auto', '--quiet']), { timeout: 20000 });
  return git(gd.concat(['rev-parse', '--verify', '--quiet', 'HEAD^{commit}'])).ok;
}

// Archive boots (docs/fork-warm-start.md): a writable run is sealed after the runner exited, by the job-end script,
// which unlocks again. Record what that needs (the claims exist only in this hook's environment) and leave the
// mounts and Docker alone.
async function sealLater(st) {
  try {
    readBoot();
  } catch (e) {
    await teardown(st, false);
    return;
  }
  let mirrorUpdated = false;
  try {
    mirrorUpdated = updateMirror(st);
  } catch (e) {
    mirrorUpdated = false;
  }
  const claims = { repositoryId: Number(E.GITHUB_REPOSITORY_ID), runId: Number(E.GITHUB_RUN_ID), runAttempt: Number(E.GITHUB_RUN_ATTEMPT) };
  if (![claims.repositoryId, claims.runId, claims.runAttempt].every((n) => Number.isInteger(n) && n > 0)) {
    await teardown(st, false);
    return;
  }
  st.seal = { claims: claims, mirrorUpdated: mirrorUpdated };
  saveState(st);
  fs.writeFileSync(path.join(STATE_DIR, 'seal'), '', { mode: 0o600 });
  console.log('ci-router: volume will be sealed after the job');
}

async function main() {
  deadline = T0 + COMPLETED_MS;
  const st = loadState();
  if (!st || !st.binds) return;
  if (st.kind === 'fscrypt') useFscrypt();
  const residual = st.mounted || st.mapped || st.binds.length > 0;
  if (!st.ok || !st.writable) {
    if (residual) await teardown(st, false);
    if (st.archive) fs.rmSync(path.join(STATE_DIR, 'boot'), { force: true });
    return;
  }
  if (st.archive) {
    await sealLater(st);
    return;
  }
  let boot;
  try {
    boot = readBoot();
  } catch (e) {
    await teardown(st, false);
    return;
  }
  let reason = null;
  let mirrorUpdated = false;
  let bytesUsed = 0;
  try {
    mirrorUpdated = updateMirror(st);
  } catch (e) {
    mirrorUpdated = false;
  }
  if (st.docker.bound && !st.docker.stopped) {
    st.docker.stopped = true;
    if (!dockerStop()) reason = 'docker_failed';
  }
  if (!run('sync', [], { timeout: 30000 }).ok && !reason) reason = 'sync_failed';
  if (st.kind === 'fscrypt') {
    // The cache is a directory on a shared volume: its own size, held to the run's cap (a larger one is not published).
    const du = run('du', ['-sb', MOUNT], { timeout: 30000 });
    bytesUsed = du.ok ? Number(du.out.split(String.fromCharCode(9))[0]) : NaN;
    if (!Number.isSafeInteger(bytesUsed) || bytesUsed < 0) {
      bytesUsed = 0;
      if (!reason) reason = 'other';
    } else if (st.maxBytes > 0 && bytesUsed > st.maxBytes && !reason) {
      reason = 'too_large';
    }
  } else {
    try {
      const s = fs.statfsSync(MOUNT);
      bytesUsed = Math.max(0, Math.round((Number(s.blocks) - Number(s.bfree)) * Number(s.bsize)));
    } catch (e) {
      bytesUsed = 0;
    }
  }
  const failed = await teardown(st, false);
  if (!reason) reason = failed;
  if (reason) {
    const why = timedOut ? 'timeout' : reason;
    console.log('ci-router: volume not sealed (' + why + ')');
    await report(boot, { phase: 'seal_failed', reason: why, ms: Date.now() - T0 });
    return;
  }
  st.ok = false;
  saveState(st);
  console.log('ci-router: volume sealed');
  await report(boot, { phase: 'sealed', bytesUsed: bytesUsed, mirrorUpdated: mirrorUpdated, ms: Date.now() - T0 });
  fs.rmSync(path.join(STATE_DIR, 'boot'), { force: true });
}

watchdog(COMPLETED_MS + 15000);
main().then(() => process.exit(0), () => process.exit(0));
CI_ROUTER_VOLUME_COMPLETED_EOF
  cat > ci-router-volume-end.cjs <<'CI_ROUTER_VOLUME_END_EOF' || return 1
'use strict';
const fs = require('fs');
const path = require('path');
const childProcess = require('child_process');

const E = process.env;
const ROOT = E.CI_ROUTER_VOLUME_ROOT || '';
let MOUNT = ROOT + "/mnt/ci-router-volume";
let DIRS = {"cache":"/root/.cache","npm":"/root/.npm","cargo-registry":"/root/.cargo/registry","cargo-git":"/root/.cargo/git","go-mod":"/root/go/pkg/mod","gradle-caches":"/root/.gradle/caches","m2-repository":"/root/.m2/repository"};
let DOCKER_DIR = ROOT + "/var/lib/docker";
const GIT_DIR = ROOT + "/opt/actions-runner/_work/_ci-router-git";
const FS_OUTER = ROOT + "/run/ci-router-outer";
// briq named volumes (D28): the cache is an fscrypt directory on the briq's /ci volume, bound over the briq layout's
// directories, and Docker is a plain background dockerd (no systemd in the image).
let PLAIN_DOCKER = false;
// The store is also pinned to overlay2 (a briq's /ci volume only): a Docker the guest already runs keeps its own driver.
let PIN_OVERLAY2 = false;
function useFscrypt() {
  MOUNT = ROOT + "/run/ci-router-outer/.ci-router/cache";
  DIRS = {"npm":"/ci/cache/npm","pnpm":"/ci/cache/pnpm","yarn":"/ci/cache/yarn","pip":"/ci/cache/pip","xdg":"/ci/cache/xdg","go-build":"/ci/cache/go-build","go-mod":"/ci/cache/go-mod","cargo-registry":"/ci/cache/cargo-registry","cargo-git":"/ci/cache/cargo-git","toolcache":"/ci/toolcache"};
  DOCKER_DIR = ROOT + "/ci/docker";
  PLAIN_DOCKER = true;
  PIN_OVERLAY2 = true;
}
const MAPPER = 'ci-router-volume';
const MAPPER_DEV = '/dev/mapper/' + MAPPER;
const STATE_DIR = process.argv[2];
const T0 = Date.now();
const num = (name, dflt) => {
  const n = Number(E[name]);
  return Number.isFinite(n) && n > 0 ? n : dflt;
};
const RETRY_MS = num('CI_ROUTER_VOLUME_RETRY_MS', 1000);
process.env.PATH = (E.PATH || '') + (E.CI_ROUTER_VOLUME_SBIN !== undefined ? E.CI_ROUTER_VOLUME_SBIN : ':/usr/local/sbin:/usr/sbin:/sbin');

// A guest that was not booted by systemd (PID 1 is a plain init, as on Orble) has no unit to stop: Docker is a background dockerd.
if (!fs.existsSync(ROOT + '/run/systemd/system')) PLAIN_DOCKER = true;

let deadline = T0;
let timedOut = false;
const left = () => deadline - Date.now();
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const mkdir = (p) => fs.mkdirSync(p, { recursive: true });
const gitEnv = Object.assign({}, process.env, { GIT_TERMINAL_PROMPT: '0', GIT_OPTIONAL_LOCKS: '0' });

function run(cmd, args, opts) {
  const o = opts || {};
  const budget = o.force ? o.timeout : Math.min(o.timeout, left());
  if (!(budget > 0)) {
    timedOut = true;
    return { ok: false, out: '' };
  }
  const r = childProcess.spawnSync(cmd, args, {
    input: o.input,
    encoding: 'utf8',
    timeout: budget,
    killSignal: 'SIGKILL',
    stdio: [o.input ? 'pipe' : 'ignore', 'pipe', 'ignore'],
    env: o.env || process.env,
  });
  if (r.error && r.error.code === 'ETIMEDOUT') timedOut = true;
  return { ok: !r.error && r.status === 0, out: r.stdout || '' };
}
const git = (args, opts) => run('git', args, Object.assign({ timeout: 15000, env: gitEnv }, opts || {}));

function lookPath(name) {
  const dirs = (process.env.PATH || '').split(':');
  for (let i = 0; i < dirs.length; i++) {
    if (!dirs[i]) continue;
    try {
      fs.accessSync(path.join(dirs[i], name), fs.constants.X_OK);
      return true;
    } catch (e) {
      continue;
    }
  }
  return false;
}

function saveState(st) {
  const f = path.join(STATE_DIR, 'state.json');
  fs.writeFileSync(f + '.tmp', JSON.stringify(st), { mode: 0o600 });
  fs.renameSync(f + '.tmp', f);
}
function loadState() {
  try {
    return JSON.parse(fs.readFileSync(path.join(STATE_DIR, 'state.json'), 'utf8'));
  } catch (e) {
    return null;
  }
}
function readBoot() {
  const b = JSON.parse(Buffer.from(fs.readFileSync(path.join(STATE_DIR, 'boot'), 'utf8').trim(), 'base64').toString('utf8'));
  if (!b || typeof b.api !== 'string' || typeof b.runId !== 'string' || typeof b.token !== 'string') throw new Error('boot');
  return b;
}

async function report(boot, body) {
  try {
    const res = await fetch(boot.api + '/v1/runs/' + encodeURIComponent(boot.runId) + '/volume/report', {
      method: 'POST',
      headers: { authorization: 'Bearer ' + boot.token, 'content-type': 'application/json' },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(num('CI_ROUTER_VOLUME_REPORT_MS', 5000)),
    });
    await res.arrayBuffer();
    return res.ok;
  } catch (e) {
    return false;
  }
}

function seedUrl() {
  const server = (E.GITHUB_SERVER_URL || 'https://github.com').replace(/[/]+$/, '');
  return E.GITHUB_REPOSITORY ? server + '/' + E.GITHUB_REPOSITORY : '';
}

// Docker 29 keeps image layers under /var/lib/containerd with its containerd image store, which is not on
// the volume: pin the classic overlay2 store (everything under the Docker data root). Best effort.
// Returns what to put back on a rollback ({ prev: the old text, or null when there was no file}), or
// null when nothing was changed.
const DAEMON_JSON = ROOT + '/etc/docker/daemon.json';

function writeAtomic(file, text) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = file + '.ci-router-tmp';
  fs.writeFileSync(tmp, text);
  fs.renameSync(tmp, file);
}

// On a briq the driver is pinned too: overlayfs on an fscrypt directory must fail loudly (and roll back), never fall
// back to the vfs driver unnoticed.
function pinDockerStore() {
  try {
    let prev = null;
    let cfg = {};
    if (fs.existsSync(DAEMON_JSON)) {
      prev = fs.readFileSync(DAEMON_JSON, 'utf8');
      cfg = JSON.parse(prev);
    }
    if (typeof cfg !== 'object' || cfg === null || Array.isArray(cfg)) return null;
    if (cfg.features !== undefined && (typeof cfg.features !== 'object' || cfg.features === null || Array.isArray(cfg.features))) return null;
    const features = cfg.features || {};
    const driver = PIN_OVERLAY2 && cfg['storage-driver'] !== 'overlay2';
    if (features['containerd-snapshotter'] === false && !driver) return null;
    cfg.features = Object.assign({}, features, { 'containerd-snapshotter': false });
    if (driver) cfg['storage-driver'] = 'overlay2';
    writeAtomic(DAEMON_JSON, JSON.stringify(cfg) + '\n');
    return { prev };
  } catch (e) {
    return null;
  }
}

function restoreDockerStore(pinned) {
  try {
    if (pinned.prev === null) fs.unlinkSync(DAEMON_JSON);
    else writeAtomic(DAEMON_JSON, pinned.prev);
  } catch (e) {
    return;
  }
}

const pause = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
// A dockerd that exited but was not reaped still has a /proc entry: a non-root runner is exec'd under runuser, which waits
// only for its own child, so the dockerd the bootstrap started in the background stays a zombie after the stop. A zombie
// is not running, and neither is a pid that is gone; a pid whose state cannot be read counts as running.
function zombie(pid) {
  try {
    const stat = fs.readFileSync(ROOT + '/proc/' + pid + '/stat', 'utf8');
    return stat.slice(stat.lastIndexOf(')') + 2, stat.lastIndexOf(')') + 3) === 'Z';
  } catch (e) {
    return Boolean(e) && e.code === 'ENOENT';
  }
}
// The state of the daemon, read from /proc (no procps needed): 'running' when a process whose comm is dockerd is not a
// zombie, 'absent' when none is, 'unknown' when /proc or a comm cannot be read. Nothing treats unknown as absent or as
// something to signal or restart: the docker step fails first.
function dockerdState() {
  try {
    let running = false;
    for (const n of fs.readdirSync(ROOT + '/proc')) {
      if (!/^[0-9]+$/.test(n)) continue;
      let comm;
      try {
        comm = fs.readFileSync(ROOT + '/proc/' + n + '/comm', 'utf8').trim();
      } catch (e) {
        if (e && e.code === 'ENOENT') continue;
        return 'unknown';
      }
      if (comm === 'dockerd' && !zombie(n)) running = true;
    }
    return running ? 'running' : 'absent';
  } catch (e) {
    return 'unknown';
  }
}
const dockerdRunning = () => dockerdState() !== 'absent';
function dockerdPid() {
  try {
    for (const n of fs.readdirSync(ROOT + '/proc'))
      if (/^[0-9]+$/.test(n) && fs.readFileSync(ROOT + '/proc/' + n + '/comm', 'utf8').trim() === 'dockerd') return n;
  } catch (e) {
    return '';
  }
  return '';
}
// A plain dockerd is stopped by signal, started again in its own session without the runner's RUNNER_TRACKING_ID (the
// runner's orphan cleanup would kill it), and up only once the socket answers. It is started as it was found: its argv
// and a few daemon variables are read before the stop (Orble's orble-dockerd runs it with flags against a containerd of
// its own and DOCKER_INSECURE_NO_IPTABLES_RAW, and a bare dockerd there waits on that containerd and never comes up).
const DOCKERD_BIN = /^(dockerd|\/usr(\/local)?\/s?bin\/dockerd|\/s?bin\/dockerd)$/;
const DOCKERD_ENV = /^DOCKER_(INSECURE_NO_IPTABLES_RAW|RAMDISK|TMPDIR|MIN_API_VERSION|DEBUG)$/;
let dockerdAsFound = null;
const dockerdFoundFile = () => path.join(STATE_DIR, 'dockerd-found.json');
function captureDockerd() {
  dockerdAsFound = null;
  try {
    fs.unlinkSync(dockerdFoundFile());
  } catch (e) {
    dockerdAsFound = null;
  }
  try {
    const pid = dockerdPid();
    if (!/^[0-9]+$/.test(pid)) return;
    const argv = fs.readFileSync(ROOT + '/proc/' + pid + '/cmdline', 'utf8').split('\0').filter(Boolean);
    if (argv.length === 0 || !DOCKERD_BIN.test(argv[0])) return;
    const env = {};
    for (const kv of fs.readFileSync(ROOT + '/proc/' + pid + '/environ', 'utf8').split('\0')) {
      const i = kv.indexOf('=');
      if (i > 0 && DOCKERD_ENV.test(kv.slice(0, i))) env[kv.slice(0, i)] = kv.slice(i + 1);
    }
    dockerdAsFound = { argv: argv, env: env };
    fs.writeFileSync(dockerdFoundFile(), JSON.stringify(dockerdAsFound) + '\n', { mode: 0o600 });
  } catch (e) {
    return;
  }
}
function foundDockerd() {
  if (dockerdAsFound) return dockerdAsFound;
  try {
    const f = JSON.parse(fs.readFileSync(dockerdFoundFile(), 'utf8'));
    if (!Array.isArray(f.argv) || f.argv.length === 0 || !f.argv.every((a) => typeof a === 'string') || !DOCKERD_BIN.test(f.argv[0])) return null;
    const env = {};
    for (const k of Object.keys(f.env || {})) if (DOCKERD_ENV.test(k) && typeof f.env[k] === 'string') env[k] = f.env[k];
    dockerdAsFound = { argv: f.argv, env: env };
    return dockerdAsFound;
  } catch (e) {
    return null;
  }
}
function plainDockerStop() {
  const found = dockerdState();
  if (found === 'absent') return true;
  if (found === 'unknown') return false;
  captureDockerd();
  run('pkill', ['-TERM', '-x', 'dockerd'], { timeout: 5000, force: true });
  const until = Date.now() + 20000;
  while (Date.now() < until) {
    const now = dockerdState();
    if (now === 'absent') return true;
    if (now === 'unknown') return false;
    pause(200);
  }
  return false;
}
function plainDockerStart() {
  const found = foundDockerd();
  const env = Object.assign({}, process.env, found ? found.env : {});
  delete env.RUNNER_TRACKING_ID;
  let out = 'ignore';
  try {
    out = fs.openSync(ROOT + '/var/log/dockerd.log', 'a');
  } catch (e) {
    out = 'ignore';
  }
  try {
    childProcess.spawn('setsid', found ? found.argv : ['dockerd'], { detached: true, stdio: ['ignore', out, out], env: env }).unref();
  } catch (e) {
    return false;
  }
  const until = Date.now() + 20000;
  while (Date.now() < until) {
    if (run('docker', ['info'], { timeout: 5000, force: true }).ok) return true;
    pause(300);
  }
  return false;
}
// A guest may run Docker without both systemd units (no docker.socket, or no unit at all): systemctl stop of a unit that
// is not loaded exits non-zero though nothing needs stopping. Stop what is loaded, then require that no dockerd runs.
function systemdDockerStop() {
  // Lizard (the provider's boot installs it): the unit that runs the wrapper's dockerd. It is named apart from docker.service
  // so a Docker package installed later keeps its own unit.
  const units = ['docker.socket', 'docker.service'];
  if (fs.existsSync(ROOT + '/etc/systemd/system/lizard-dockerd.service')) units.push('lizard-dockerd.service');
  if (run('systemctl', ['stop'].concat(units), { timeout: 20000, force: true }).ok) return true;
  const loaded = units.filter(
    (unit) => run('systemctl', ['show', '-p', 'LoadState', '--value', unit], { timeout: 10000, force: true }).out.trim() === 'loaded',
  );
  if (loaded.length > 0 && !run('systemctl', ['stop'].concat(loaded), { timeout: 20000, force: true }).ok) return false;
  return !dockerdRunning();
}
const dockerStop = () => (PLAIN_DOCKER ? plainDockerStop() : systemdDockerStop());
// The units that were active when the mount began are the ones started again (Lizard's lizard-dockerd.service when that ran).
const dockerStart = (units) => (PLAIN_DOCKER ? plainDockerStart() : (units && units.length ? units : ['docker.service']).every((u) => run('systemctl', ['start', u], { timeout: 20000, force: true }).ok));

async function unmount(p) {
  for (let i = 0; i < 3; i++) {
    if (run('umount', [p], { timeout: 10000, force: true }).ok) return true;
    if (i < 2) await sleep(RETRY_MS);
  }
  return false;
}

async function teardown(st, restartDocker) {
  let fail = null;
  const note = (reason) => {
    if (!fail) fail = reason;
  };
  if (st.docker.bound && !st.docker.stopped) {
    st.docker.stopped = true;
    if (!dockerStop()) note('docker_failed');
  }
  for (let i = st.binds.length - 1; i >= 0; i--) {
    if (await unmount(st.binds[i])) {
      if (st.binds[i] === DOCKER_DIR) st.docker.bound = false;
      st.binds.splice(i, 1);
    } else {
      note('unmount_failed');
    }
  }
  if (restartDocker && st.docker.pinned) {
    restoreDockerStore(st.docker.pinned);
    st.docker.pinned = null;
  }
  if (st.docker.stopped && restartDocker && st.docker.wasActive) {
    if (dockerStart(st.docker.units)) st.docker.stopped = false;
    else note('docker_failed');
  }
  if (st.mounted) {
    if (await unmount(MOUNT)) st.mounted = false;
    else note('unmount_failed');
  }
  if (st.mapped && !st.mounted) {
    if (run('cryptsetup', ['close', MAPPER], { timeout: 15000, force: true }).ok) st.mapped = false;
    else note('close_failed');
  }
  // Nothing reaches the disk in plaintext either way: a key the kernel cannot drop yet (files still open) is no failure.
  if (st.fscrypt && st.binds.length === 0) {
    run('fscryptctl', ['remove_key', st.fscrypt.keyId, FS_OUTER], { timeout: 15000, force: true });
    st.fscrypt = null;
  }
  saveState(st);
  return fail;
}

// Archive boots keep the unpacked cache as a plain directory: delete it, but only once nothing is bound from
// it (removing a source while its bind mounts are live would empty the job's directories).
function removePlaintext(st, ms) {
  if (!st.archive || !st.extracted || st.binds.length > 0) return;
  if (run('rm', ['-rf', MOUNT], { timeout: ms, force: true }).ok) {
    st.extracted = false;
    saveState(st);
  }
}

function watchdog(ms) {
  setTimeout(() => process.exit(0), ms);
}
process.on('unhandledRejection', () => process.exit(0));

const UNLOCK_MS = num('CI_ROUTER_VOLUME_UNLOCK_MS', 20000);
const HTTP_MS = num('CI_ROUTER_VOLUME_HTTP_MS', 10000);
const ARCHIVE_MAX_BYTES = 20 * 1024 * 1024 * 1024;

async function unlock(boot, claims) {
  const url = boot.api + '/v1/runs/' + encodeURIComponent(boot.runId) + '/volume/unlock';
  const until = Math.min(Date.now() + UNLOCK_MS, deadline);
  for (;;) {
    const remaining = until - Date.now();
    if (remaining <= 0) return { reason: 'unlock_timeout' };
    let res;
    try {
      res = await fetch(url, {
        method: 'POST',
        headers: { authorization: 'Bearer ' + boot.token, 'content-type': 'application/json' },
        body: JSON.stringify(claims),
        signal: AbortSignal.timeout(Math.min(remaining, HTTP_MS)),
      });
    } catch (e) {
      return { reason: e && e.name === 'TimeoutError' ? 'unlock_timeout' : 'unlock_error' };
    }
    if (res.status === 409) {
      try {
        await res.arrayBuffer();
      } catch (e) {
        return { reason: 'unlock_error' };
      }
      await sleep(Math.min(RETRY_MS, Math.max(0, until - Date.now())));
      continue;
    }
    if (res.status >= 400 && res.status < 500) return { reason: 'unlock_refused' };
    if (res.status !== 200) return { reason: 'unlock_error' };
    try {
      const body = await res.json();
      const key = Buffer.from(String(body.key), 'base64');
      const ok =
        key.length === (boot.kind === 'fscrypt' ? 64 : 32) &&
        typeof body.fresh === 'boolean' &&
        typeof body.writable === 'boolean' &&
        typeof body.mirror === 'string' &&
        /^[0-9A-Za-z_-]+[.]git$/.test(body.mirror);
      if (!ok) return { reason: 'unlock_error' };
      const answer = { key: key, fresh: body.fresh, writable: body.writable, mirror: body.mirror };
      if (Number.isSafeInteger(body.maxBytes) && body.maxBytes > 0) answer.maxBytes = body.maxBytes;
      if (boot.kind !== 'archive') return answer;
      const a = body.archive;
      const sized = body.fresh || (a && Number.isSafeInteger(a.bytes) && a.bytes > 0 && typeof a.sha256 === 'string' && /^[0-9a-f]{64}$/.test(a.sha256));
      if (!a || typeof a.aad !== 'string' || a.aad.length === 0 || !sized) return { reason: 'unlock_error' };
      const max = Number.isSafeInteger(a.maxBytes) && a.maxBytes > 0 ? a.maxBytes : ARCHIVE_MAX_BYTES;
      answer.archive = { aad: a.aad, bytes: a.bytes, sha256: a.sha256, maxBytes: max };
      return answer;
    } catch (e) {
      return { reason: 'unlock_error' };
    }
  }
}
const forkCrypto = require('crypto');
const FORK_MAGIC = Buffer.from([0x43, 0x49, 0x52, 0x46, 0x31, 0x0a]);
const FORK_SALT_BYTES = 16;
const FORK_TAG_BYTES = 16;
const FORK_CHUNK = 1048576;
const FORK_HEAD_BYTES = FORK_MAGIC.length + FORK_SALT_BYTES;
const FORK_INFO = 'ci-router-fork-cipher/v1';

class ForkAcc {
  constructor() {
    this.parts = [];
    this.len = 0;
  }
  push(b) {
    if (b.length === 0) return;
    this.parts.push(b);
    this.len += b.length;
  }
  take(n) {
    if (n === 0) return Buffer.alloc(0);
    const first = this.parts[0];
    this.len -= n;
    if (first.length === n) {
      this.parts.shift();
      return first;
    }
    if (first.length > n) {
      this.parts[0] = first.subarray(n);
      return first.subarray(0, n);
    }
    const out = Buffer.allocUnsafe(n);
    let off = 0;
    while (off < n) {
      const p = this.parts[0];
      const m = Math.min(p.length, n - off);
      p.copy(out, off, 0, m);
      off += m;
      if (m === p.length) this.parts.shift();
      else this.parts[0] = p.subarray(m);
    }
    return out;
  }
}

function forkSubkey(key, salt) {
  if (!Buffer.isBuffer(key) || key.length !== 32) throw new Error('key');
  return Buffer.from(forkCrypto.hkdfSync('sha256', key, salt, FORK_INFO, 32));
}
function forkNonce(n) {
  const b = Buffer.alloc(12);
  b.writeUInt32BE(Math.floor(n / 4294967296), 4);
  b.writeUInt32BE(n % 4294967296, 8);
  return b;
}
function forkAad(aad, last) {
  return Buffer.concat([Buffer.from(aad, 'utf8'), Buffer.from([0, last ? 1 : 0])]);
}

async function* forkEncrypt(key, aad, input, salt) {
  const s = salt || forkCrypto.randomBytes(FORK_SALT_BYTES);
  const sub = forkSubkey(key, s);
  yield Buffer.concat([FORK_MAGIC, s]);
  const acc = new ForkAcc();
  let n = 0;
  const seal = (plain, last) => {
    const c = forkCrypto.createCipheriv('aes-256-gcm', sub, forkNonce(n++), { authTagLength: FORK_TAG_BYTES });
    c.setAAD(forkAad(aad, last));
    return Buffer.concat([c.update(plain), c.final(), c.getAuthTag()]);
  };
  for await (const piece of input) {
    acc.push(piece);
    while (acc.len > FORK_CHUNK) yield seal(acc.take(FORK_CHUNK), false);
  }
  yield seal(acc.take(acc.len), true);
}

function forkClosed(child) {
  return new Promise((resolve) => {
    let settled = false;
    const done = (code) => {
      if (settled) return;
      settled = true;
      resolve(code);
    };
    child.on('error', () => done(-1));
    child.on('close', (code) => done(code === null ? -1 : code));
    if (child.stdin) child.stdin.on('error', () => {});
    if (child.stdout) child.stdout.on('error', () => {});
  });
}
function forkWrite(stream, buf) {
  return new Promise((resolve, reject) => {
    if (!stream || stream.destroyed || stream.writableEnded) {
      reject(new Error('closed'));
      return;
    }
    const fail = () => reject(new Error('closed'));
    stream.once('error', fail);
    stream.once('close', fail);
    stream.write(buf, (err) => {
      stream.off('error', fail);
      stream.off('close', fail);
      if (err) reject(err);
      else resolve();
    });
  });
}
function forkLines(buf) {
  let n = 0;
  for (let i = buf.indexOf(10); i !== -1; i = buf.indexOf(10, i + 1)) n++;
  return n;
}
function forkKill(a, b) {
  for (const c of [a, b]) {
    try {
      c.kill('SIGKILL');
      if (c.stdin) c.stdin.destroy();
    } catch (e) {
      continue;
    }
  }
}
const FORK_BASE = ROOT + "/var/lib/ci-router-fork";
const FORK_CIPHER = ROOT + "/var/lib/ci-router-fork/cache.enc";
const FORK_OUT = ROOT + "/var/lib/ci-router-fork/out";
const FORK_PART = 67108864;
const FORK_MAX_ENTRIES = num('CI_ROUTER_FORK_MAX_ENTRIES', 4000000);

async function forkSeal(key, aad, cap) {
  const sink = { fd: -1, bytes: 0, hash: null, parts: [], all: forkCrypto.createHash('sha256'), total: 0 };
  const sinkClose = () => {
    if (sink.fd < 0) return;
    fs.closeSync(sink.fd);
    sink.fd = -1;
    sink.parts.push({ bytes: sink.bytes, sha256: sink.hash.digest('hex') });
  };
  const sinkWrite = (buf) => {
    let off = 0;
    while (off < buf.length) {
      if (sink.fd < 0) {
        sink.fd = fs.openSync(path.join(FORK_OUT, 'part.' + String(sink.parts.length).padStart(3, '0')), 'wx', 0o600);
        sink.bytes = 0;
        sink.hash = forkCrypto.createHash('sha256');
      }
      const end = off + Math.min(buf.length - off, FORK_PART - sink.bytes);
      const piece = buf.subarray(off, end);
      for (let w = 0; w < piece.length; ) w += fs.writeSync(sink.fd, piece, w);
      sink.hash.update(piece);
      sink.all.update(piece);
      sink.bytes += piece.length;
      sink.total += piece.length;
      off = end;
      if (sink.bytes === FORK_PART) sinkClose();
    }
  };
  let tarBytes = 0;
  let capped = false;
  let failed = false;
  let tar;
  let zstd;
  try {
    fs.rmSync(FORK_OUT, { recursive: true, force: true });
    fs.mkdirSync(FORK_OUT, { recursive: true, mode: 0o700 });
    fs.chmodSync(FORK_BASE, 0o700);
    fs.chmodSync(FORK_OUT, 0o700);
    tar = childProcess.spawn('tar', ['-c', '-v', '--numeric-owner', '--format=posix', '--xattrs', '-C', MOUNT, '-f', '-', '.'], { stdio: ['ignore', 'pipe', 'pipe'] });
    zstd = childProcess.spawn('zstd', ['-1', '-T0', '-q', '-c'], { stdio: ['pipe', 'pipe', 'ignore'] });
  } catch (e) {
    return { reason: 'encrypt_failed' };
  }
  const closed = [forkClosed(tar), forkClosed(zstd)];
  let entries = 0;
  tar.stderr.on('error', () => {});
  tar.stderr.on('data', (c) => {
    entries += forkLines(c);
    if (entries <= FORK_MAX_ENTRIES) return;
    capped = true;
    forkKill(tar, zstd);
  });
  const killer = setTimeout(() => {
    timedOut = true;
    forkKill(tar, zstd);
  }, Math.max(0, left()));
  const feed = (async () => {
    try {
      for await (const c of tar.stdout) {
        tarBytes += c.length;
        if (tarBytes > cap) {
          capped = true;
          throw new Error('cap');
        }
        await forkWrite(zstd.stdin, c);
      }
      zstd.stdin.end();
    } catch (e) {
      forkKill(tar, zstd);
    }
  })();
  try {
    for await (const enc of forkEncrypt(key, aad, zstd.stdout)) sinkWrite(enc);
    sinkClose();
  } catch (e) {
    failed = true;
    forkKill(tar, zstd);
  }
  await feed;
  const codes = await Promise.all(closed);
  clearTimeout(killer);
  try {
    if (sink.fd >= 0) fs.closeSync(sink.fd);
  } catch (e) {
    failed = true;
  }
  if (capped) return { reason: 'other' };
  if (failed || codes[0] !== 0 || codes[1] !== 0) return { reason: 'encrypt_failed' };
  return { parts: sink.parts, cipherBytes: sink.total, cipherSha256: sink.all.digest('hex'), bytesUsed: tarBytes };
}

const SEAL_MS = num('CI_ROUTER_VOLUME_SEAL_MS', 600000);
const WAIT_MS = num('CI_ROUTER_VOLUME_TRANSFER_WAIT_MS', 1800000);
const POLL_MS = num('CI_ROUTER_VOLUME_POLL_MS', 2000);

async function awaitTransfer(boot) {
  const url = boot.api + '/v1/runs/' + encodeURIComponent(boot.runId) + '/volume/transfer';
  const until = Date.now() + WAIT_MS;
  for (;;) {
    const remaining = until - Date.now();
    if (remaining <= 0) return 'timeout';
    try {
      const res = await fetch(url, {
        headers: { authorization: 'Bearer ' + boot.token },
        signal: AbortSignal.timeout(Math.min(remaining, HTTP_MS)),
      });
      const body = res.status === 200 ? await res.json() : (await res.arrayBuffer(), null);
      if (body && (body.state === 'done' || body.state === 'failed')) return body.state;
    } catch (e) {
      // keep polling until the wait ends
    }
    await sleep(Math.min(POLL_MS, Math.max(0, until - Date.now())));
  }
}

async function main() {
  deadline = T0 + SEAL_MS;
  const st = loadState();
  if (!st || !st.archive || !st.ok || !st.writable || !st.seal) return;
  let boot;
  try {
    boot = readBoot();
  } catch (e) {
    return;
  }
  let reason = null;
  let sealed = null;
  try {
    const un = await unlock(boot, st.seal.claims);
    if (un.reason) {
      reason = un.reason;
    } else if (!un.writable || !un.archive) {
      reason = 'other';
    } else {
      reason = await teardown(st, false);
      if (!reason && !run('sync', [], { timeout: 30000 }).ok) reason = 'sync_failed';
      if (!reason) {
        const result = await forkSeal(un.key, un.archive.aad, un.archive.maxBytes);
        if (result.reason) reason = result.reason;
        else sealed = result;
      }
      un.key.fill(0);
    }
  } catch (e) {
    reason = 'other';
  }
  removePlaintext(st, 60000);
  st.ok = false;
  saveState(st);
  if (reason || !sealed) {
    const why = timedOut ? 'timeout' : reason || 'other';
    console.log('ci-router: volume not sealed (' + why + ')');
    await report(boot, { phase: 'seal_failed', reason: why, ms: Date.now() - T0 });
  } else {
    console.log('ci-router: volume sealed');
    const reported = await report(boot, {
      phase: 'sealed',
      bytesUsed: sealed.bytesUsed,
      mirrorUpdated: st.seal.mirrorUpdated === true,
      ms: Date.now() - T0,
      parts: sealed.parts,
      cipherBytes: sealed.cipherBytes,
      cipherSha256: sealed.cipherSha256,
    });
    if (reported) console.log('ci-router: volume transfer ' + (await awaitTransfer(boot)));
  }
  fs.rmSync(path.join(STATE_DIR, 'boot'), { force: true });
}

watchdog(SEAL_MS + WAIT_MS + 30000);
main().then(() => process.exit(0), () => process.exit(0));
CI_ROUTER_VOLUME_END_EOF
  vol_dir=$(printf '%s' "$PWD" | sed "s/'/'\\\\''/g") || return 1
  vol_prev=$(printenv ACTIONS_RUNNER_HOOK_JOB_STARTED | sed "s/'/'\\\\''/g")
  [ -n "$vol_dir" ] && [ -n "$vol_prev" ] || return 1
  {
    printf "#!/bin/sh\nD='%s'\nPREV='%s'\n" "$vol_dir" "$vol_prev"
    cat <<'CI_ROUTER_VOLUME_START_SHIM_EOF'
# ci-router volume job-started hook (D25, packages/runner/src/volume-steps.ts).
set +e
if [ -n "$PREV" ]; then
  "$PREV"
  rc=$?
  if [ "$rc" -ne 0 ]; then exit "$rc"; fi
fi
N="$D/externals/node24/bin/node"
if [ -x "$N" ]; then
  DOCKER_WAS=0
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet docker.service 2>/dev/null; then DOCKER_WAS=1; fi
  LIZ_WAS=0
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet lizard-dockerd.service 2>/dev/null; then LIZ_WAS=1; fi
  if [ "$DOCKER_WAS" = 0 ] && { ! command -v systemctl >/dev/null 2>&1 || [ ! -e /run/systemd/system ]; } && pgrep -x dockerd >/dev/null 2>&1; then DOCKER_WAS=2; fi
  if command -v timeout >/dev/null 2>&1; then
    timeout -k 2 150 "$N" "$D/ci-router-volume-start.cjs" "$D/ci-router-volume" </dev/null
  else
    "$N" "$D/ci-router-volume-start.cjs" "$D/ci-router-volume" </dev/null
  fi
  if [ "$DOCKER_WAS" = 1 ] && ! systemctl is-active --quiet docker.service 2>/dev/null; then
    systemctl start docker.service >/dev/null 2>&1 || true
  fi
  if [ "$LIZ_WAS" = 1 ] && ! systemctl is-active --quiet lizard-dockerd.service 2>/dev/null; then
    systemctl start lizard-dockerd.service >/dev/null 2>&1 || true
  fi
  if [ "$DOCKER_WAS" = 2 ] && ! pgrep -x dockerd >/dev/null 2>&1; then
    ( unset RUNNER_TRACKING_ID; "$N" "$D/ci-router-volume-start.cjs" "$D/ci-router-volume" restart-dockerd </dev/null >/dev/null 2>&1 & ) || true
  fi
fi
exit 0
CI_ROUTER_VOLUME_START_SHIM_EOF
  } > ci-router-volume-start.sh || return 1
  {
    printf "#!/bin/sh\nD='%s'\n" "$vol_dir"
    cat <<'CI_ROUTER_VOLUME_COMPLETED_SHIM_EOF'
# ci-router volume job-completed hook (D25, packages/runner/src/volume-steps.ts).
set +e
N="$D/externals/node24/bin/node"
if [ -x "$N" ]; then
  if command -v timeout >/dev/null 2>&1; then
    timeout -k 2 100 "$N" "$D/ci-router-volume-completed.cjs" "$D/ci-router-volume" </dev/null
  else
    "$N" "$D/ci-router-volume-completed.cjs" "$D/ci-router-volume" </dev/null
  fi
fi
exit 0
CI_ROUTER_VOLUME_COMPLETED_SHIM_EOF
  } > ci-router-volume-completed.sh || return 1
  chmod 0755 ci-router-volume-start.sh ci-router-volume-completed.sh || return 1
  return 0
}
if [ -n "$VOLUME_BOOT" ]; then
  if volume_prepare; then
    export ACTIONS_RUNNER_HOOK_JOB_STARTED="$PWD/ci-router-volume-start.sh"
    export ACTIONS_RUNNER_HOOK_JOB_COMPLETED="$PWD/ci-router-volume-completed.sh"
  else
    rm -rf "$VOL_DIR" ci-router-volume-start.cjs ci-router-volume-completed.cjs ci-router-volume-end.cjs ci-router-volume-start.sh ci-router-volume-completed.sh
    echo "ci-router: volume not enabled for this job; running without it" >&2
  fi
fi

# Host profiling (#508, #506, #637): the small-file filesystem probe and fixed CPU loop, then the boot probe
# (fsync latency, a CPU burst with steal). They profile the provider, not the job, so they run ONLY in the
# router's dedicated probe jobs (CIROUTER_HOST_PROBES=1, docs/probe-jobs.md), never in a customer or benchmark
# job: no job pays start time or shares its CPUs with them. In a probe job they run before the runner starts,
# on a quiet VM, one after the other. Each is capped (5 s) and never fails or delays the boot beyond that, and
# both always remove their directories. A probe that fails, times out or cannot be timed reports null for its
# fields, never 0. The numbers are JOB-REPORTED and feed no billing or authorization.
HOSTPROBES=null
HP_OUT=
if [ "$HOST_PROBES" = 1 ]; then
  HP_DIR="$PWD/.ci-router-fsprobe"
  HP_SEC=${CI_ROUTER_HOSTPROBE_SEC:-5}
  case "$HP_SEC" in [1-5]) ;; *) HP_SEC=5 ;; esac
  HP_SCRIPT='FILES=${HP_FILES:-2000}
case "$FILES" in '\'''\''|*[!0-9]*|0) FILES=2000 ;; esac
[ "$FILES" -le 5000 ] || FILES=5000
B=${HP_DIR:-$PWD/.ci-router-fsprobe}
CHUNK=${HP_CHUNK:-3000000}
case "$CHUNK" in '\'''\''|*[!0-9]*|0) CHUNK=3000000 ;; esac
ns() {
  t=$(date +%s%N 2>/dev/null) || return 1
  case "$t" in '\'''\''|*[!0-9]*) return 1 ;; esac
  [ "${#t}" -ge 16 ] || return 1
  printf '\''%s'\'' "$t"
}
rate() { awk -v k="$1" -v n="$2" -v d="$3" '\''BEGIN { if (d > 0 && n > 0) print k " " sprintf("%.0f", n * 1e9 / d) }'\''; }
T0=$(ns) || exit 0
c=0; S=$T0
while [ "$c" -lt 10 ]; do
  awk -v n="$CHUNK" '\''BEGIN { x = 1; for (i = 0; i < n; i++) x = (x * 69069 + 1) % 4294967296; if (x < 0) exit 1 }'\'' || break
  c=$((c + 1))
  E=$(ns) || break
  [ $((E - S)) -lt 2000000000 ] || break
done
E=$(ns) || exit 0
if [ "$c" -gt 0 ] && [ "$E" -gt "$S" ]; then
  rate cpuScore $((c * CHUNK)) $((E - S))
  echo "cpuProbeMs $(( (E - S) / 1000000 ))"
fi
rm -rf "$B" 2>/dev/null
mkdir "$B" 2>/dev/null && mkdir "$B/a" "$B/b" 2>/dev/null || { rm -rf "$B" 2>/dev/null; exit 0; }
F0=$(ns) || { rm -rf "$B" 2>/dev/null; exit 0; }
i=0
while [ "$i" -lt "$FILES" ]; do
  true > "$B/a/f$i" || break
  i=$((i + 1))
  if [ $((i % 500)) -eq 0 ]; then N=$(ns) || break; [ $((N - F0)) -lt 3000000000 ] || break; fi
done
Z=$(ns) || Z=
if [ "$i" -eq "$FILES" ] && [ -n "$Z" ]; then
  echo "fsFiles $FILES"
  rate fsCreateOpsPerSec "$FILES" $((Z - F0))
  set -- "$B"/a/f*
  A=$(ns); miss=0; p=0
  while [ "$p" -lt 5 ]; do for f; do [ -e "$f" ] || miss=1; done; p=$((p + 1)); done
  Z=$(ns) || Z=
  if [ "$miss" -eq 0 ] && [ -n "$Z" ] && [ -n "$A" ]; then rate fsStatOpsPerSec $((FILES * 5)) $((Z - A)); fi
  A=$(ns)
  set -- "$@" "$B/b"
  if ln -- "$@" 2>/dev/null; then
    Z=$(ns) || Z=
    if [ -n "$Z" ] && [ -n "$A" ]; then rate fsLinkOpsPerSec "$FILES" $((Z - A)); fi
  fi
fi
rm -rf "$B" 2>/dev/null
Z=$(ns) && echo "fsProbeMs $(( (Z - F0) / 1000000 ))"
exit 0
'
  if command -v timeout >/dev/null 2>&1; then
    HP_OUT=$(HP_DIR=$HP_DIR HP_FILES=${CI_ROUTER_HOSTPROBE_FILES:-} HP_CHUNK=${CI_ROUTER_HOSTPROBE_CHUNK:-} timeout "$HP_SEC" sh -c "$HP_SCRIPT" </dev/null 2>/dev/null) || true
  else
    HP_OUT=$( (HP_DIR=$HP_DIR; HP_FILES=${CI_ROUTER_HOSTPROBE_FILES:-}; HP_CHUNK=${CI_ROUTER_HOSTPROBE_CHUNK:-}; eval "$HP_SCRIPT") </dev/null 2>/dev/null ) || true
  fi
  rm -rf "$HP_DIR" 2>/dev/null || true
fi
# The boot probe runs DETACHED, writing to a file under $TMPD, and finishes by creating a done marker. The wrapper
# polls for that marker, at most 5 s from the probe's start, with plain shell (no `timeout`, which may be missing,
# and no signal the probe could ignore) and then goes on. A probe still running at the cap (a `sync` stuck in
# uninterruptible I/O included) is abandoned: never waited on, never reaped, its result dropped even if it arrives
# later; it gets a best-effort KILL and its directory is removed in the background. It runs on the real /proc only:
# a test that points CI_ROUTER_PROC at a fixture gets no boot probe unless it sets CI_ROUTER_BOOTPROBE=1 (and 0
# turns it off). Its lines keep to the boot-prefixed, fsync and steal fields: they never fill the host-speed fields.
BP_ON=0
if [ "$HOST_PROBES" = 1 ]; then
  BP_ON=${CI_ROUTER_BOOTPROBE:-}
  if [ -z "$BP_ON" ]; then if [ -z "${CI_ROUTER_PROC:-}" ]; then BP_ON=1; else BP_ON=0; fi; fi
fi
BP_OUT=
if [ "$BP_ON" = 1 ]; then
  BP_DIR="$PWD/.ci-router-bootprobe"
  # A private mode-0700 directory for the result and done marker: never a fixed name in a shared /tmp.
  BP_TMP=$(umask 077; mktemp -d "$TMPD/ci-router-bootprobe.XXXXXX" 2>/dev/null) || BP_TMP=
  [ -n "$BP_TMP" ] && [ -d "$BP_TMP" ] || BP_ON=0
fi
if [ "$BP_ON" = 1 ]; then
  BP_RES="$BP_TMP/out"
  BP_DONE="$BP_TMP/done"
  BP_SEC=${CI_ROUTER_BOOTPROBE_SEC:-5}
  case "$BP_SEC" in [1-5]) ;; *) BP_SEC=5 ;; esac
  BP_SCRIPT='FSYNCS=${BP_FSYNCS:-50}
case "$FSYNCS" in '\'''\''|*[!0-9]*|0) FSYNCS=50 ;; esac
[ "$FSYNCS" -le 100 ] || FSYNCS=100
BURST=${BP_BURST_MS:-1500}
case "$BURST" in '\'''\''|*[!0-9]*|0) BURST=1500 ;; esac
[ "$BURST" -le 3000 ] || BURST=3000
CHUNK=${BP_CHUNK:-3000000}
case "$CHUNK" in '\'''\''|*[!0-9]*|0) CHUNK=3000000 ;; esac
PROC=${BP_PROC:-/proc}
B=${BP_DIR:-$PWD/.ci-router-bootprobe}
ns() {
  t=$(date +%s%N 2>/dev/null) || return 1
  case "$t" in '\'''\''|*[!0-9]*) return 1 ;; esac
  [ "${#t}" -ge 16 ] || return 1
  printf '\''%s'\'' "$t"
}
rm -rf "$B" 2>/dev/null
mkdir "$B" 2>/dev/null || exit 0
trap '\''rm -rf "$B" 2>/dev/null'\'' EXIT
# --- fsync latency ---
F0=$(ns) || F0=
if [ -n "$F0" ] && : > "$B/clean" 2>/dev/null && sync "$B/clean" 2>/dev/null; then
  BLK=$(awk '\''BEGIN { s = "x"; for (i = 0; i < 10; i++) s = s s; printf "%s", s }'\'')
  # The timing overhead: the same two clock reads and a sync of a file with nothing dirty.
  : > "$B/base"
  i=0
  while [ "$i" -lt 7 ]; do
    a=$(ns) || break
    sync "$B/clean" 2>/dev/null
    z=$(ns) || break
    echo $((z - a)) >> "$B/base"
    i=$((i + 1))
  done
  OVER=$(sort -n "$B/base" 2>/dev/null | awk '\''{ v[NR] = $1 } END { if (NR > 0) print v[int((NR + 1) / 2)]; else print 0 }'\'')
  case "$OVER" in '\'''\''|*[!0-9]*) OVER=0 ;; esac
  : > "$B/f"
  : > "$B/lat"
  n=0
  while [ "$n" -lt "$FSYNCS" ]; do
    a=$(ns) || break
    printf '\''%s'\'' "$BLK" >> "$B/f" 2>/dev/null || break
    sync "$B/f" 2>/dev/null || break
    z=$(ns) || break
    d=$(( (z - a - OVER) / 1000 ))
    [ "$d" -ge 0 ] || d=0
    echo "$d" >> "$B/lat"
    n=$((n + 1))
    [ $(( (z - F0) / 1000000 )) -lt 1500 ] || break
  done
  Z=$(ns) || Z=
  if [ "$n" -gt 0 ] && [ -n "$Z" ]; then
    sort -n "$B/lat" | awk '\''{ v[NR] = $1; s += $1 }
      END { if (NR == 0) exit
        k = int(NR * 0.95); if (k < NR * 0.95) k++; if (k < 1) k = 1
        printf "fsyncMeanUs %.0f\nfsyncP95Us %d\nfsyncSamples %d\n", s / NR, v[k], NR }'\''
    echo "bootFsProbeMs $(( (Z - F0) / 1000000 ))"
  fi
fi
# --- CPU burst and steal ---
cpu_line() { awk '\''NR == 1 && $1 == "cpu" { print $2, $3, $4, $5, $6, $7, $8, $9; exit }'\'' "$PROC/stat" 2>/dev/null; }
W=$(grep -c '\''^processor'\'' "$PROC/cpuinfo" 2>/dev/null) || W=
case "$W" in '\'''\''|*[!0-9]*|0) W=$(getconf _NPROCESSORS_ONLN 2>/dev/null) || W=1 ;; esac
case "$W" in '\'''\''|*[!0-9]*|0) W=1 ;; esac
[ "$W" -le 16 ] || W=16
S0=$(cpu_line)
T0=$(ns) || T0=
if [ -n "$S0" ] && [ -n "$T0" ]; then
  LIMIT=$((BURST * 1000000))
  w=0
  while [ "$w" -lt "$W" ]; do
    (
      c=0; S=$(ns) || exit 0
      while :; do
        awk -v n="$CHUNK" '\''BEGIN { x = 1; for (i = 0; i < n; i++) x = (x * 69069 + 1) % 4294967296; if (x < 0) exit 1 }'\'' || exit 0
        c=$((c + 1))
        E=$(ns) || exit 0
        [ $((E - S)) -lt "$LIMIT" ] || break
      done
      echo "$c $((E - S))" > "$B/w$w"
    ) >/dev/null 2>&1 &
    w=$((w + 1))
  done
  wait
  T1=$(ns) || T1=
  S1=$(cpu_line)
  if [ -n "$T1" ] && [ -n "$S1" ]; then
    echo "$S0 $S1" | awk '\''{ t0 = 0; t1 = 0; for (i = 1; i <= 8; i++) { t0 += $i; t1 += $(i + 8) }
      dt = t1 - t0; if (dt > 0) printf "cpuStealPct %.2f\n", ($16 - $8) * 100 / dt }'\''
    cat "$B"/w[0-9]* 2>/dev/null | awk -v chunk="$CHUNK" -v want="$W" '\''
      NF == 2 && $1 > 0 && $2 > 0 { r += $1 * chunk * 1e9 / $2; n++ }
      END { if (n == want && n > 0) printf "bootCpuScore %.0f\n", r / n }'\''
    echo "bootCpuProbeMs $(( (T1 - T0) / 1000000 ))"
  fi
fi
exit 0
'
  BP_PROC=$PROCFS; BP_FSYNCS=${CI_ROUTER_BOOTPROBE_FSYNCS:-}
  BP_BURST_MS=${CI_ROUTER_BOOTPROBE_BURST_MS:-}; BP_CHUNK=${CI_ROUTER_BOOTPROBE_CHUNK:-}
  export BP_DIR BP_PROC BP_FSYNCS BP_BURST_MS BP_CHUNK BP_SCRIPT BP_DONE
  # Its own session and process group (setsid, where present), so an abandoned probe is killed with all
  # of its descendants (sync, the CPU workers), not only its top shell.
  BP_RUN='sh -c "$BP_SCRIPT" || true; : > "$BP_DONE"'
  BP_GRP=
  if command -v setsid >/dev/null 2>&1; then
    setsid sh -c "$BP_RUN" </dev/null >"$BP_RES" 2>/dev/null &
    BP_GRP=1
  else
    sh -c "$BP_RUN" </dev/null >"$BP_RES" 2>/dev/null &
  fi
  BP_PID=$!
  unset BP_SCRIPT BP_RUN
  BP_T0=$(date +%s 2>/dev/null) || BP_T0=
  case "$BP_T0" in ''|*[!0-9]*) BP_T0= ;; esac
fi
# Collect the boot probe before the runner starts (it waits at most the cap from the probe start).
if [ "$BP_ON" = 1 ]; then
  BP_N=0
  BP_MAX=$((BP_SEC * 10))
  while [ ! -e "$BP_DONE" ]; do
    BP_N=$((BP_N + 1))
    [ "$BP_N" -le "$BP_MAX" ] || break
    if [ -n "$BP_T0" ]; then
      BP_T1=$(date +%s 2>/dev/null) || BP_T1=
      case "$BP_T1" in ''|*[!0-9]*) ;; *) [ $((BP_T1 - BP_T0)) -lt "$BP_SEC" ] || break ;; esac
    fi
    sleep 0.1 2>/dev/null || true
  done
  if [ -e "$BP_DONE" ]; then
    BP_OUT=$(head -c 4096 "$BP_RES" 2>/dev/null) || BP_OUT=
    rm -rf "$BP_DIR" "$BP_TMP" 2>/dev/null || true
  else
    # Abandoned: best-effort KILL of its whole process group (a process in D state ignores it), then remove
    # its files without waiting. The done marker is checked again first: a probe that just finished may have
    # been reaped, and its pid reused by something else.
    (
      if [ ! -e "$BP_DONE" ]; then
        if [ -n "$BP_GRP" ]; then kill -KILL "-$BP_PID" 2>/dev/null; fi
        pkill -KILL -P "$BP_PID" 2>/dev/null; kill -KILL "$BP_PID" 2>/dev/null
      fi
      rm -rf "$BP_DIR" "$BP_TMP" 2>/dev/null
    ) </dev/null >/dev/null 2>&1 &
  fi
fi
if [ -n "$BP_OUT$HP_OUT" ]; then
  # Only the known names with plain non-negative numbers are kept; anything else is dropped.
  HOSTPROBES=$(printf '%s\n%s\n' "$BP_OUT" "$HP_OUT" | awk '
    NF == 2 && $2 ~ /^[0-9]+(\.[0-9]+)?$/ && length($2) <= 15 { m[$1] = $2 }
    function v(k) { return (k in m) ? m[k] : "null" }
    END {
      if (!(("cpuScore" in m) || ("fsCreateOpsPerSec" in m) || ("fsStatOpsPerSec" in m) || ("fsLinkOpsPerSec" in m) || ("bootCpuScore" in m) || ("fsyncMeanUs" in m) || ("cpuStealPct" in m))) { print "null"; exit }
      printf "{\"cpuScore\": %s, \"cpuProbeMs\": %s, \"fsFiles\": %s, \"fsCreateOpsPerSec\": %s, \"fsStatOpsPerSec\": %s, \"fsLinkOpsPerSec\": %s, \"fsProbeMs\": %s, \"fsyncMeanUs\": %s, \"fsyncP95Us\": %s, \"fsyncSamples\": %s, \"cpuStealPct\": %s, \"bootCpuScore\": %s, \"bootCpuProbeMs\": %s, \"bootFsProbeMs\": %s}\n", v("cpuScore"), v("cpuProbeMs"), v("fsFiles"), v("fsCreateOpsPerSec"), v("fsStatOpsPerSec"), v("fsLinkOpsPerSec"), v("fsProbeMs"), v("fsyncMeanUs"), v("fsyncP95Us"), v("fsyncSamples"), v("cpuStealPct"), v("bootCpuScore"), v("bootCpuProbeMs"), v("bootFsProbeMs")
    }' 2>/dev/null)
  case "$HOSTPROBES" in "{"*"}") ;; *) HOSTPROBES=null ;; esac
fi


# The cache chain (firewall, worker, patch) starts beside the listener, not before it (cache-steps.ts).
if [ "$CACHE_GO" = true ]; then
  printf '%s' "$CACHE_BOOT" | setsid sh ./ci-router-cache-chain.sh &
  CHAIN=$!
  CPG=$CHAIN
  export CI_ROUTER_CACHE_PGID="$CPG"
fi
# Root-mode boot needs this flag; nonroot Luxor handoff does not depend on it.
export RUNNER_ALLOW_RUNASROOT=1
# Its own session and process group (setsid), so a stop reaches the listener, the worker and the job's
# steps together, not just the shell run.sh started. The runner and the job's steps get GitHub's umask 022
# (the boot runs under 077 to keep its secrets private): a step's files get the modes it asked for, as on a
# GitHub-hosted runner. Only that subshell, which exec's the runner so $! stays its pid: the wrapper's own
# later files keep 077.
# The job's steps also get the default handling of HUP, INT and QUIT, as on a GitHub-hosted runner. A
# background job of this non-interactive shell starts with INT and QUIT ignored, a provider's boot may
# start this wrapper with HUP ignored, and a signal ignored at exec stays ignored in every step, where
# bash cannot even trap it (a step's own cleanup on SIGINT or SIGHUP never ran). env --default-signal
# (coreutils 8.31+) resets them right before run.sh; without it the runner starts as before. Only with
# setsid: without its own session the runner would share the boot's, whose disconnect HUP would then end it.
DEFSIG=
if env --default-signal=HUP,INT,QUIT true 2>/dev/null; then DEFSIG='env --default-signal=HUP,INT,QUIT'; fi
# runner_diag reads only the runner logs written after this file (none from a bake).
DIAG_FROM="$TMPD/ci-router-diag-from"
: > "$DIAG_FROM" 2>/dev/null || true
if command -v setsid >/dev/null 2>&1; then (umask 022; exec setsid $DEFSIG ./run.sh --jitconfig "$JIT") & else (umask 022; exec ./run.sh --jitconfig "$JIT") & fi
RUNNER=$!

# Runtime limits, independent of the router (it may be down). One watcher, three rules:
#  - idle: no Runner.Worker within IDLE seconds of the start = a registered runner nobody sent a job to
#    (re-checked once after RECHECK seconds, so a job assigned right at the deadline is not killed);
#  - cap: the job (first Runner.Worker seen) has run MAX_JOB seconds;
#  - hard: IDLE + MAX_JOB + 2 x GRACE since the start, whatever else is happening.
# idle and cap stop the runner (its whole process group: TERM, then KILL after TERM_WAIT), so this wrapper
# falls through to the telemetry post and the poweroff below (GitHub then fails the job as lost); if it
# does not get there within GRACE, the watcher powers off itself. The runner is stopped, never the VM
# first, so the telemetry still goes out. The reason is written to a file the wrapper reads after the
# runner exits: a cap stop is reported as exit 124, which the router scores as the job's own
# timeout, not as a runner crash.
case "$MAX_JOB" in ''|*[!0-9]*|0) MAX_JOB=21600 ;; esac
IDLE=${CI_ROUTER_IDLE_SEC:-180}
GRACE=${CI_ROUTER_KILL_GRACE_SEC:-120}
WATCH=${CI_ROUTER_WATCH_SEC:-2}
RECHECK=${CI_ROUTER_IDLE_RECHECK_SEC:-5}
TERM_WAIT=${CI_ROUTER_TERM_WAIT_SEC:-10}
LIMIT_FILE="$TMPD/ci-router-limit"
SEEN_FILE="$TMPD/ci-router-seen"
rm -f "$LIMIT_FILE" "$SEEN_FILE"
poweroff_now() { poweroff -f; }
stop_runner() {
  echo "$1" > "$LIMIT_FILE"
  kill -TERM "-$RUNNER" 2>/dev/null
  kill -TERM "$RUNNER" 2>/dev/null
  sleep "$TERM_WAIT"
  kill -KILL "-$RUNNER" 2>/dev/null
  kill -KILL "$RUNNER" 2>/dev/null
}
(
  seen=0; seen_at=0
  while :; do
    sleep "$WATCH"
    now=$(now_s)
    if [ "$seen" -eq 0 ]; then
      if worker_running; then seen=1; seen_at=$now; echo "$seen_at" > "$SEEN_FILE"
      elif [ $((now - START)) -ge "$IDLE" ]; then
        sleep "$RECHECK"
        if worker_running; then seen=1; seen_at=$(now_s); echo "$seen_at" > "$SEEN_FILE"
        else
          stop_runner idle
          sleep "$GRACE"; poweroff_now
        fi
      fi
    elif [ $((now - seen_at)) -ge "$MAX_JOB" ]; then
      stop_runner cap
      sleep "$GRACE"; poweroff_now
    fi
    if [ $((now - START)) -ge $((IDLE + MAX_JOB + 2 * GRACE)) ]; then poweroff_now; fi
  done
) >/dev/null 2>&1 &
LIMITS=$!

# Shutdown report (#448). When the guest stops under a running job (SIGTERM/SIGINT/SIGHUP to this
# wrapper, or a system shutdown that signals it), send ONE final best-effort message so a provider-side
# VM loss leaves evidence, then die the way the signal would have killed us anyway. It is bounded (at most
# about 4 s: a 1 s systemctl probe and a 3 s curl), every failure is swallowed, and it never starts the normal
# exit path: the cap watcher above stays the poweroff backstop, exactly as without the trap.
# The body is enums and numbers read from /proc only: no env, no command line, no JIT config and no id (the
# run is in the URL). The router treats it as observation, never as completion or a charge.
shutdown_report() {
  sig=$1
  trap '' TERM INT HUP
  src=unknown
  case "$sig" in TERM) src=SIGTERM ;; INT) src=SIGINT ;; HUP) src=SIGHUP ;; esac
  if command -v systemctl >/dev/null 2>&1; then
    if command -v timeout >/dev/null 2>&1; then
      sd_jobs=$(timeout 1 systemctl list-jobs --no-legend </dev/null 2>/dev/null) || sd_jobs=
    else
      sd_jobs=$(systemctl list-jobs --no-legend </dev/null 2>/dev/null) || sd_jobs=
    fi
    case "$sd_jobs" in
      *shutdown.target*|*poweroff.target*|*halt.target*|*reboot.target*|*kexec.target*) src=systemd_shutdown ;;
    esac
  fi
  sd_up=$(awk -v a="$UP0" -v b="$(uptime_now)" 'BEGIN { if (a ~ /^[0-9.]+$/ && b ~ /^[0-9.]+$/ && b + 0 >= a + 0) printf "%.2f", b - a }' 2>/dev/null)
  sd_body=$(printf '{"kind":"shutdown","reason":"shutdown","source":"%s","uptimeSec":%s,"memPct":%s,"memPeakPct":%s,"memTotalMb":%s,"oomKills":%s}' \
    "$src" "$(num "$sd_up")" "$(profile_mem_pct)" "$(num "$(mem_peak_pct)")" "$(num "$(mem_total_mb)")" "$(oom_delta)")
  curl -fsS -m 3 --connect-timeout 2 -X POST "$CIROUTER_TELEMETRY_URL" \
    -H "Authorization: Bearer $TELEMETRY_TOKEN" \
    -H 'Content-Type: application/json' \
    -d "$sd_body" >/dev/null 2>&1 || true
  trap - TERM INT HUP
  kill -s "$sig" "$$"
}
trap 'shutdown_report TERM' TERM
trap 'shutdown_report INT' INT
trap 'shutdown_report HUP' HUP
wait "$RUNNER"
RC=$?
# From here the runner is gone and the normal exit path posts the final telemetry itself.
trap - TERM INT HUP
# A runner the watcher stopped at the cap reports the cap, not the signal that ended it. The marker
# file lives where the job can write (it runs as this user), so it is not trusted alone: a real cap
# stop only happens once the job has run MAX_JOB seconds, measured from the moment the watcher first
# saw the job's worker (the file it wrote), not from the wrapper's start: a job that starts late
# must not be reported as having hit the cap early. A job that writes "cap" into it earlier, to turn its runner crash into
# its own "timeout" and hide the failure from scoring, is reported as the crash it was.
if [ "$(cat "$LIMIT_FILE" 2>/dev/null)" = cap ]; then
  SEEN_AT=$(cat "$SEEN_FILE" 2>/dev/null)
  case "$SEEN_AT" in ''|*[!0-9]*) SEEN_AT= ;; esac
  if [ -n "$SEEN_AT" ] && [ $(($(now_s) - SEEN_AT)) -ge "$MAX_JOB" ]; then RC=124; fi
fi
# Why the runner was stopped early, for the profile's coverage note (#509): only the two reasons the
# watcher writes are reported, and "cap" only when the check above confirmed it (RC rewritten).
PROFSTOP=null
case "$(cat "$LIMIT_FILE" 2>/dev/null)" in
  idle) PROFSTOP='"idle"' ;;
  cap) [ "$RC" -eq 124 ] && PROFSTOP='"cap"' ;;
esac

C_FW=false; C_FWD=false; C_PATCH=false
if [ -n "$CHAIN" ]; then
  if kill -0 "$CHAIN" 2>/dev/null; then cache_kill_group; fi
  wait "$CHAIN" 2>/dev/null
  CHAIN_RC=$?
  case "$CHAIN_RC" in ''|*[!0-9]*) CHAIN_RC=0 ;; esac
  [ "$CHAIN_RC" -lt 8 ] || CHAIN_RC=0
  if [ $((CHAIN_RC & 1)) -ne 0 ]; then C_FW=true; fi
  if [ $((CHAIN_RC & 2)) -ne 0 ]; then C_FWD=true; fi
  if [ $((CHAIN_RC & 4)) -ne 0 ]; then C_PATCH=true; fi
  if [ "$C_FWD" = true ]; then cache_stop_worker_now; else cache_kill_group; fi
fi
C_TARGET=bin/Runner.Worker.dll
if [ "$C_PATCH" = true ]; then
  cache_bound 20 "$CD/ci-router-cache-patch" verify "$C_TARGET" >/dev/null 2>&1 </dev/null || C_PATCH=false
fi
C_UP=false
if [ "$(cat "$CD/ci-router-cache-upgraded" 2>/dev/null)" = 1 ]; then C_UP=true; fi
CACHE_JSON=$(printf '{"enabled": %s, "hook": %s, "firewall": %s, "forwarder": %s, "patched": %s, "upgraded": %s}' "$CACHE_ON" "$C_HOOK" "$C_FW" "$C_FWD" "$C_PATCH" "$C_UP")

# D27 fork warm start seal (packages/runner/src/volume-steps.ts): tar | zstd | encrypt, then wait for the relay.
VOL_N="$PWD/externals/node24/bin/node"
if [ -e "$VOL_DIR/seal" ] && [ -x "$VOL_N" ]; then
  if command -v timeout >/dev/null 2>&1; then
    timeout -k 5 2460 "$VOL_N" "$PWD/ci-router-volume-end.cjs" "$VOL_DIR" </dev/null || true
  else
    "$VOL_N" "$PWD/ci-router-volume-end.cjs" "$VOL_DIR" </dev/null || true
  fi
fi
unset VOL_N
: > "$PROFILE_DIR/stop"
kill "$LIMITS" 2>/dev/null || true
kill "$SAMPLER" "$MARKER" 2>/dev/null || true
wait "$SAMPLER" "$MARKER" 2>/dev/null || true
# Let an in-flight heartbeat finish before the final drain, so no two sample posts can overlap; a
# sleeping one exits at once.
kill -USR1 "$HEARTBEAT" 2>/dev/null || true
wait "$HEARTBEAT" 2>/dev/null || true
# A worker still listed when the runner exited ends with it.
if grep -q '^start ' "$MARKS" 2>/dev/null && ! grep -q '^end ' "$MARKS" 2>/dev/null; then mark end; fi
# A final profile point covers teardown, but do not add a CPU sample to the legacy job-only file:
# that would count the runner's teardown as job time. Peaks remain whole-lifetime.
sample_peaks
if worker_running; then active=true; else active=false; fi
sample_profile "$active"
# Drain pending batches, oldest first, before the one final telemetry post. A failed batch stays
# on disk. The TOTAL deadline bounds even a long backlog of slow successful posts: telemetry must
# never postpone the mandatory poweroff indefinitely (one in-flight curl still has its own 10 s cap).
FLUSH_SEC=${CI_ROUTER_PROFILE_FLUSH_SEC:-60}
case "$FLUSH_SEC" in ''|*[!0-9]*) FLUSH_SEC=60 ;; esac
FLUSH_DEADLINE=$(( $(now_s) + FLUSH_SEC ))
while [ "$(now_s)" -lt "$FLUSH_DEADLINE" ]; do
  set -- "$PROFILE_DIR"/sample.*
  [ -f "$1" ] || break
  # A transient failure leaves every file pending: retry within the same total deadline instead of
  # abandoning the rest of the profile. The short sleep also bounds a tight failure loop.
  post_profiles >/dev/null 2>&1 || sleep 1
done

OOMKILLS=$(oom_delta)

# CPU, first to last job sample (none or one = unknown, never a lifetime fallback),
# over all 8 jiffy columns. busy = everything but idle and iowait (steal counts as
# busy). Saturation = share of consecutive sample pairs with busy >= 90%. Output: avg sat iowait steal samples.
CPUSTATS=$(awk '
  NF == 8 && $0 !~ /[^0-9 ]/ { n++; for (i = 1; i <= 8; i++) c[n, i] = $i }
  function pct(v) { return v < 0 ? 0 : (v > 100 ? 100 : v) }
  END {
    if (n < 1) { print "null null null null null"; exit }
    if (n < 2) { print "null null null null " n; exit }
    dt = 0; neg = 0
    for (i = 1; i <= 8; i++) { d[i] = c[n, i] - c[1, i]; if (d[i] < 0) neg = 1; dt += d[i] }
    if (neg || dt <= 0) { print "null null null null " n; exit }
    avg = pct(100 * (dt - d[4] - d[5]) / dt)
    iow = pct(100 * d[5] / dt)
    stl = pct(100 * d[8] / dt)
    valid = 0; sat = 0
    for (k = 2; k <= n; k++) {
      t = 0; bad = 0
      for (i = 1; i <= 8; i++) { x[i] = c[k, i] - c[k - 1, i]; if (x[i] < 0) bad = 1; t += x[i] }
      if (bad || t <= 0) continue
      valid++
      if (100 * (t - x[4] - x[5]) / t >= 90) sat++
    }
    if (valid > 0) satp = sprintf("%.1f", pct(100 * sat / valid)); else satp = "null"
    printf "%.1f %s %.1f %.1f %d", avg, satp, iow, stl, n
  }' "$CPU" 2>/dev/null)
set -- $CPUSTATS
CPUAVG=$(num "${1:-}"); CPUSAT=$(num "${2:-}"); CPUIOW=$(num "${3:-}"); STEAL=$(num "${4:-}"); SAMPLES=$(num "${5:-}")

# Memory high-water % and total; null when unknown.
MEMP=$(num "$(mem_peak_pct)")
MEMTOTAL=$(num "$(mem_total_mb)")
# Peak root filesystem use % over the run.
DISKP=$(num "$(awk '$1 ~ /^[0-9]+$/ && $1 + 0 <= 100 && (m == "" || $1 + 0 > m + 0) { m = $1 } END { if (m != "") print m }' "$DISK" 2>/dev/null)")
VCPUS=$(num "$(awk '/^cpu[0-9]+ /{n++} END { if (n > 0) print n }' "$PROCFS/stat" 2>/dev/null)")

# Guest-visible CPU (#506) and normalized machine architecture (#544). These are observations reported
# by the guest, not physical-host identity or workflow intent, and never feed routing or billing. CPU
# details stay null when unreadable; architecture can be reported independently. Only the two uname
# values this bootstrap supports are mapped; unknown or failed commands stay null.
# CPU model, family, model id, stepping and hypervisor flag are job-reported. The missing/unknown model
# can use a CPUID brand or literal vendor/family/model descriptor, never an inferred physical SKU. The
# name is reduced to a safe character set, keeping the printf'd JSON below valid.
HOSTCPU=null
HOST_ARCH=$(uname -m 2>/dev/null) || HOST_ARCH=
case "$HOST_ARCH" in
  x86_64) HOST_ARCH='"x64"' ;;
  aarch64) HOST_ARCH='"arm64"' ;;
  *) HOST_ARCH=null ;;
esac
CPUINFO=; CPU_NAME=; CPU_DESCRIPTOR=
CPU_FAM=null; CPU_MOD=null; CPU_STEP=null; CPU_HV=null
if [ -r "$PROCFS/cpuinfo" ]; then
  CPUINFO=$(awk '
    function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
    function small(v) { return (v ~ /^[0-9]+$/ && length(v) <= 6 && v + 0 <= 100000) ? v + 0 : "null" }
    /^[[:space:]]*$/ { if (seen) exit; next }
    {
      i = index($0, ":"); if (i == 0) next
      k = trim(substr($0, 1, i - 1)); v = trim(substr($0, i + 1)); seen = 1
      if (k == "model name") name = v
      else if (k == "vendor_id") vendor = v
      else if (k == "cpu family") fam = v
      else if (k == "model") mod = v
      else if (k == "stepping") step = v
      else if (k == "flags") hv = ((" " v " ") ~ / hypervisor /) ? "true" : "false"
    }
    END {
      fam = small(fam); mod = small(mod); step = small(step)
      if (tolower(name) == "unknown") name = ""
      if (name == "" && vendor ~ /^[A-Za-z0-9_-]+$/ && length(vendor) <= 12 && tolower(vendor) != "unknown" && fam != "null" && mod != "null")
        descriptor = "x86 " vendor " family " fam " model " mod
      if (seen) printf "%s %s %s %s\n%s\n%s\n", fam, mod, step, (hv == "" ? "null" : hv), name, descriptor
    }' "$PROCFS/cpuinfo" 2>/dev/null)
  if [ -n "$CPUINFO" ]; then
    set -- $(printf '%s
' "$CPUINFO" | sed -n 1p)
    CPU_FAM=${1:-null}; CPU_MOD=${2:-null}; CPU_STEP=${3:-null}; CPU_HV=${4:-null}
    CPU_NAME=$(printf '%s
' "$CPUINFO" | sed -n 2p | LC_ALL=C tr -cd 'A-Za-z0-9 ().@_/+,:-' | cut -c1-128)
    CPU_DESCRIPTOR=$(printf '%s
' "$CPUINFO" | sed -n 3p | LC_ALL=C tr -cd 'A-Za-z0-9 ().@_/+,:-' | cut -c1-128)
  fi
fi
# Samples this wrapper took (the sequence counter), so the server can tell how many it never received.
PROFTAKEN=$(num "$(cat "$PROFILE_DIR/sequence" 2>/dev/null)")

# Seconds since wrapper start of a mark (or now, for poweroff), as a JSON number or null.
since_start() {
  num "$(awk -v a="$UP0" -v b="$1" 'BEGIN { if (a ~ /^[0-9.]+$/ && b ~ /^[0-9.]+$/ && b + 0 >= a + 0) printf "%.2f", b - a }')"
}
mark_since() { since_start "$(awk -v n="$1" '$1 == n { print $2; exit }' "$MARKS" 2>/dev/null)"; }
RUNNERUP=$(mark_since up); JOBSTART=$(mark_since start); JOBEND=$(mark_since end)
POWEROFFSEC=$(since_start "$(uptime_now)")
UPSTART=$(num "$UP0")
# Bytes received over the VM's whole life so far (#345), same filter and same counters as the samples.
NETRX=$(num "$(net_bytes | awk '{print $1}')")

# Egress (#232): bytes this VM transmitted since boot over every interface that can leave the host
# (field 10 of /proc/net/dev; loopback and container-internal bridges are left out, they would count
# the same bytes twice). Whole VM lifetime, as providers bill it. Null where /proc/net/dev is unreadable.
NETTX=$(num "$(awk '
  NR > 2 {
    sub(":", " ")
    if ($1 == "lo" || $1 ~ /^(docker|br-|veth|virbr|cni|flannel)/) next
    if ($10 ~ /^[0-9]+$/) { s += $10; seen = 1 }
  }
  END { if (seen) printf "%.0f", s }' "$PROCFS/net/dev" 2>/dev/null)")

DOCKER_WANTED=false
[ -e "$DW" ] && DOCKER_WANTED=true
# The commit and ref the job saw (GITHUB_SHA / GITHUB_REF), as the job-started hook wrote them. JOB-REPORTED,
# never authoritative: a job step can overwrite the file. Only values of the exact expected shape are sent
# (that is also what keeps the printf'd JSON below safe); anything else is null.
TESTED_SHA=null
TESTED_REF=null
if [ -r "$TESTED" ]; then
  t_sha=$(sed -n 1p "$TESTED" 2>/dev/null | cut -c1-100)
  t_ref=$(sed -n 2p "$TESTED" 2>/dev/null | cut -c1-300)
  if printf '%s
' "$t_sha" | LC_ALL=C grep -Eq '^([0-9a-f]{40}|[0-9a-f]{64})$'; then TESTED_SHA=$(printf '"%s"' "$t_sha"); fi
  if printf '%s
' "$t_ref" | LC_ALL=C grep -Eq '^refs/[A-Za-z0-9._/-]{1,255}$'; then TESTED_REF=$(printf '"%s"' "$t_ref"); fi
fi

DURATION=$(( $(now_s) - START ))
STATUS=failed; [ "$RC" -eq 0 ] && STATUS=done

# Guest-visible CPUID brand when /proc hides it, in probe jobs only (docs/probe-jobs.md): compiling it costs
# teardown time that a customer job would pay for, so a customer job keeps the literal descriptor. One
# watchdog budget covers compilation and execution; a missing tool, timeout or invalid result leaves the
# descriptor. This runs after duration capture and never changes the job's exit status.
if [ "$HOST_PROBES" = 1 ] && [ -z "$CPU_NAME" ] && command -v cc >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
  CPU_DIR=$(umask 077; mktemp -d "$TMPD/ci-router-cpu.XXXXXX" 2>/dev/null) || CPU_DIR=
  if [ -n "$CPU_DIR" ]; then
    cat > "$CPU_DIR/brand.c" <<'CI_ROUTER_CPU_BRAND_EOF'
#include <stdio.h>
#include <string.h>
#if defined(__x86_64__) || defined(__i386__)
#include <cpuid.h>
#endif

int main(void) {
  char brand[49] = {0};
#if defined(__x86_64__) || defined(__i386__)
  if (__get_cpuid_max(0x80000000, NULL) >= 0x80000004) {
    for (unsigned int leaf = 0; leaf < 3; leaf++) {
      unsigned int a, b, c, d;
      __cpuid(0x80000002 + leaf, a, b, c, d);
      memcpy(brand + leaf * 16, &a, 4);
      memcpy(brand + leaf * 16 + 4, &b, 4);
      memcpy(brand + leaf * 16 + 8, &c, 4);
      memcpy(brand + leaf * 16 + 12, &d, 4);
    }
  }
#endif
  fputs(brand, stdout);
  return ferror(stdout) ? 1 : 0;
}
CI_ROUTER_CPU_BRAND_EOF
    CPU_BRAND=$(timeout -s KILL 1 sh -c '[ "$(uname -m 2>/dev/null)" = x86_64 ] && cc -std=c11 -O0 "$1/brand.c" -o "$1/brand" >/dev/null 2>&1 && "$1/brand"' sh "$CPU_DIR" 2>/dev/null) || CPU_BRAND=
    rm -rf "$CPU_DIR" 2>/dev/null || true
    CPU_NAME=$(printf '%s' "$CPU_BRAND" | LC_ALL=C tr -cd 'A-Za-z0-9 ().@_/+,:-' | cut -c1-128 | sed 's/^ *//;s/ *$//')
    if [ "$(printf '%s' "$CPU_NAME" | LC_ALL=C tr 'A-Z' 'a-z')" = unknown ]; then CPU_NAME=; fi
  fi
fi
if [ -z "$CPU_NAME" ]; then CPU_NAME=$CPU_DESCRIPTOR; fi
if [ -n "$CPUINFO" ] || [ -n "$CPU_NAME" ] || [ "$HOST_ARCH" != null ]; then
  if [ -n "$CPU_NAME" ]; then CPU_NAME_JSON=$(printf '"%s"' "$CPU_NAME"); else CPU_NAME_JSON=null; fi
  HOSTCPU=$(printf '{"model": %s, "family": %s, "modelId": %s, "stepping": %s, "hypervisor": %s, "arch": %s}' "$CPU_NAME_JSON" "$CPU_FAM" "$CPU_MOD" "$CPU_STEP" "$CPU_HV" "$HOST_ARCH")
fi

# RTT probe (#489), in probe jobs only (docs/probe-jobs.md): it measures the route, not the job, and in a
# customer job it held the teardown (and the billed VM time) for up to 5 s. TLS connect, TLS handshake and
# first byte to GitHub's results receiver and to the route's object-store host. No auth, no cookies, no body.
# The probe script runs in its own process under timeout 5 when the VM has it (a hard 5 s cap whatever a curl
# does), else in a subshell where each curl is capped at 2 s by its own flags (at most two run). Any error
# leaves PROBE_JSON null; nothing here can change the exit path, skip the telemetry POST or the poweroff.
# Timings are curl's, in ms; a failed or timed-out curl reports nothing for its host.
PROBE_JSON=null
if [ "$HOST_PROBES" = 1 ]; then
  PROBE_SCRIPT='  probe_one() {
    # $1 = JSON key, $2 = host. Prints "key": {...} or nothing.
    t=$(curl -sS -o /dev/null -m 2 --connect-timeout 2 -w '\''%{time_connect} %{time_appconnect} %{time_starttransfer}'\'' "https://$2/" 2>/dev/null) || return 0
    printf '\''%s
'\'' "$t" | awk -v k="$1" '\''NF == 3 && $1 ~ /^[0-9.]+$/ && $2 ~ /^[0-9.]+$/ && $3 ~ /^[0-9.]+$/ && $2 > 0 && $3 > 0 {
      printf "\"%s\": {\"connectMs\": %.0f, \"tlsMs\": %.0f, \"firstByteMs\": %.0f}", k, $1 * 1000, ($2 - $1) * 1000, ($3 - $2) * 1000 }'\''
  }
  a=$(probe_one github results-receiver.actions.githubusercontent.com)
  b=
  if [ -n "$PROBE_HOST" ]; then b=$(probe_one r2 "$PROBE_HOST"); fi
  j=
  for r in "$a" "$b"; do
    [ -n "$r" ] || continue
    if [ -n "$j" ]; then j="$j, $r"; else j=$r; fi
  done
  [ -n "$j" ] && printf '\''{%s}'\'' "$j"
'
  PROBE_OUT=
  if command -v timeout >/dev/null 2>&1; then
    PROBE_OUT=$(PROBE_HOST=$PROBE_HOST timeout 5 sh -c "$PROBE_SCRIPT" </dev/null 2>/dev/null) || PROBE_OUT=
  else
    PROBE_OUT=$( (PROBE_HOST=$PROBE_HOST; eval "$PROBE_SCRIPT") </dev/null 2>/dev/null ) || PROBE_OUT=
  fi
  case "$PROBE_OUT" in "{"*"}") PROBE_JSON=$PROBE_OUT ;; esac
fi
runner_diag() {
  command -v timeout >/dev/null 2>&1 || { echo null; return 0; }
  rd=$(for p in Runner Worker; do f=$(ls -1t _diag/"$p"_*.log 2>/dev/null | head -n 1)
    [ -f "$f" ] && [ ! -L "$f" ] && [ "$f" -nt "$DIAG_FROM" ] && timeout -s KILL 2 tail -c 262144 -- "$f"
  done 2>/dev/null | timeout -s KILL 2 awk 'BEGIN{k[++n]="time used runner received job message";v[n]="jobReceived";k[++n]="Acknowledge returned job-not-found";v[n]="ackJobNotFound";k[++n]="Skipping message Job.";v[n]="acquireSkipped";k[++n]="exception from acquiring job message";v[n]="acquireFailed";k[++n]="Unable to renew job request";v[n]="firstRenewFailed";k[++n]="NotFoundException received when renew job";v[n]="renewJobNotFound";k[++n]="Job cancellation request ";v[n]="cancelReceived";k[++n]="Worker Dispatch failed";v[n]="dispatchFailed";k[++n]="worker encounter an unhandled exception";v[n]="workerCrashed";k[++n]="Worker finished for job ";v[n]="workerFinished";k[++n]="Job has finished at backend";v[n]="jobFinishedAtBackend";k[++n]="Cancellation/Shutdown message received.";v[n]="workerCancelled";k[++n]="Job initialize failed.";v[n]="jobInitFailed";k[++n]="Run all job steps.";v[n]="stepsStarted";k[++n]="attempting to complete job";v[n]="completeJobFailed"}
substr($0,1,1)=="["&&substr($0,21,2)=="Z "{t=substr($0,13,8)
if(t~/^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]$/){s=substr(t,1,2)*3600+substr(t,4,2)*60+substr(t,7,2);if(b=="")b=s;o=s-b;if(o<0)o+=86400}
for(i=1;i<=n;i++)if(!(v[i] in a)&&index($0,k[i]))a[v[i]]=o+0
if(index($0,"Worker finished for job ")&&match($0,/Code: -?[0-9]+$/)&&RLENGTH<11)c=substr($0,RSTART+6)+0
if(substr($0,23,4)=="ERR "){x=$0;while(m<8&&match(x,/[A-Z][A-Za-z0-9]*(\.[A-Z][A-Za-z0-9]*)+Exception/)){e=substr(x,RSTART,RLENGTH);x=substr(x,RSTART+RLENGTH);if(length(e)<121&&!(e in d)){d[e]=1;r=r q "\"" e "\"";q=",";m++}}}}
END{for(i=1;i<=n;i++)if(v[i] in a){j=j p "\"" v[i] "\":" a[v[i]];p=","}
if(j!=""||m)printf "{\"markers\":{%s},\"workerExitCode\":%s,\"errors\":[%s]}",j,(c==""?"null":c),r}' 2>/dev/null) || rd=
  case "$rd" in '{'*'}') printf '%s' "$rd" ;; *) echo null ;; esac
}
RUNNER_DIAG=$(runner_diag)
case "$RUNNER_DIAG" in "{"*"}") ;; *) RUNNER_DIAG=null ;; esac

BODY=$(printf '{"durationSec": %s, "cpuStealPct": %s, "memPeakPct": %s, "cpuAvgPct": %s, "cpuSatPct": %s, "cpuIowaitPct": %s, "diskPeakPct": %s, "oomKills": %s, "samples": %s, "exitCode": %s, "vcpus": %s, "memTotalMb": %s, "status": "%s", "vmUptimeAtStartSec": %s, "runnerUpSec": %s, "jobStartSec": %s, "jobEndSec": %s, "poweroffSec": %s, "netTxBytes": %s, "netRxBytes": %s, "testedSha": %s, "testedRef": %s, "probe": %s, "hostCpu": %s, "hostProbes": %s, "profileSamplesTaken": %s, "profileStop": %s, "dockerWanted": %s, "runnerDiag": %s, "cache": %s}' \
  "$DURATION" "$STEAL" "$MEMP" "$CPUAVG" "$CPUSAT" "$CPUIOW" "$DISKP" "$OOMKILLS" "$SAMPLES" "$RC" "$VCPUS" "$MEMTOTAL" "$STATUS" "$UPSTART" "$RUNNERUP" "$JOBSTART" "$JOBEND" "$POWEROFFSEC" "$NETTX" "$NETRX" "$TESTED_SHA" "$TESTED_REF" "$PROBE_JSON" "$HOSTCPU" "$HOSTPROBES" "$PROFTAKEN" "$PROFSTOP" "$DOCKER_WANTED" "$RUNNER_DIAG" "$CACHE_JSON")

curl -fsS -m 10 -X POST "$CIROUTER_TELEMETRY_URL" \
  -H "Authorization: Bearer $TELEMETRY_TOKEN" \
  -H 'Content-Type: application/json' \
  -d "$BODY" \
  || true

poweroff -f
