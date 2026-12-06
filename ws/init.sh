#!/usr/bin/env bash
# init.sh -- plan 01 G.2: turn a bare WSL distro into a workspace box.  Runs as ROOT inside WSL.
#   bash init.sh            dry-run (DEFAULT): prints KEY=ok|WOULD <action>|FAIL <why>, changes nothing
#   bash init.sh --apply    (or INIT_APPLY=1) does the work; acted steps print KEY=did <action>
# Steps: ROOT, OS (ubuntu 26.04), WS (refuse a foreign /workspace -- checked first, before anything changes), APT (git git-lfs
#   docker.io ca-certificates curl jq), DOCKERD (systemd -> enable --now; WSL without systemd -> [boot]
#   systemd=true in /etc/wsl.conf + RESTART NEEDED, never restarts itself), GCM (git credential.helper ->
#   the Windows Git Credential Manager under /mnt/c, so ADO auth pops on Windows), ACCESS (git ls-remote of every repo
#   the clone needs: no access -> FAIL "no access to <org/project>: ask <owner>" before any clone), LFS (git lfs install),
#   CLONE (cd / && git clone $WS_URL workspace + submodule ssg_agent + git lfs pull; INIT_SUBMODULES=1 = every
#   submodule, shallow single-branch -- build boxes only), CHATHOOK (plan 28 F.1: the chathook submodule at origin/master,
#   same GCM auth -- the Teams/pool stages 11/12 run from it), INSTALL (./install.sh).
# Last line RESULT=OK|PLAN|RESTART_NEEDED|REFUSED|FAIL.  rc: 0 OK/PLAN/RESTART_NEEDED, 1 FAIL, 2 REFUSED, 64 usage.
# Env: WS_URL, INIT_ANY_OS=1, WS_DIR (/workspace), INIT_APPLY=1, INIT_SKIP_INSTALL=1, INIT_SKIP_SUBMODULES=1,
#      INIT_SUBMODULES=1 (all submodules), INIT_SKIP_LFS=1,
#      INIT_GCM (explicit helper exe), INIT_MNT (/mnt/c), WS_OWNER (who grants access; default "your workspace admin").
# Idempotent: a 2nd --apply on a done box prints no `did` line.
set -u
export LC_ALL=C DEBIAN_FRONTEND=noninteractive

WS_URL="${WS_URL:-https://dev.azure.com/MSRADKI/Excel/_git/workspace}"
WS_DIR="${WS_DIR:-/workspace}"
APPLY="${INIT_APPLY:-0}"
MNT="${INIT_MNT:-/mnt/c}"
PKGS="git git-lfs docker.io ca-certificates curl jq"
{ [ -n "${INIT_PROXY:-}" ] || [ -f /etc/profile.d/ws-proxy.sh ]; } && PKGS="$PKGS socat"   # PROXYBR: containers -> Windows proxy
for a in "$@"; do
  case "$a" in
    --apply) APPLY=1 ;;
    --dry-run) APPLY=0 ;;
    -h|--help) echo "usage: init.sh [--apply|--dry-run]  (as root in WSL; dry-run is the default)"; exit 0 ;;
    *) echo "usage: init.sh [--apply|--dry-run]" >&2; exit 64 ;;
  esac
done

fail=0; restart=0
say() { echo "$1=$2"; }
bad() { echo "$1=FAIL $2"; fail=1; }
# act KEY "description" cmd... : dry-run -> WOULD, apply -> run it (did | FAIL)
planned=0
act() {
  local k="$1" d="$2"; shift 2
  if [ "$APPLY" != 1 ]; then say "$k" "WOULD $d"; planned=1; return 0; fi
  if "$@"; then say "$k" "did $d"; return 0; fi
  bad "$k" "$d"; return 1
}
finish() {
  if [ "${1:-}" = REFUSED ]; then echo "RESULT=REFUSED"; exit 2; fi
  if [ "$fail" != 0 ]; then echo "RESULT=FAIL"; exit 1; fi
  if [ "$restart" != 0 ]; then echo "RESULT=RESTART_NEEDED"; exit 0; fi
  if [ "$planned" != 0 ]; then echo "RESULT=PLAN"; exit 0; fi
  echo "RESULT=OK"; exit 0
}
is_wsl() { [ -n "${WSL_DISTRO_NAME:-}" ] || grep -qi microsoft /proc/version 2>/dev/null; }
norm()   { local u="${1%/}"; echo "${u%.git}"; }

say MODE "$([ "$APPLY" = 1 ] && echo apply || echo dry-run)"

# ROOT
if [ "$(id -u)" = 0 ]; then say ROOT ok; else bad ROOT "not root (run: wsl -u root ...)"; finish; fi

# OS -- the fleet is Ubuntu 26.04 only: emacs 30.1 + bin2md need GLIBC 2.43 (24.04 = 2.39).  INIT_ANY_OS=1 waives.
os_id="$( . /etc/os-release 2>/dev/null; echo "${ID:-?} ${VERSION_ID:-?}")"
if [ "$os_id" = "ubuntu 26.04" ]; then say OS "ok $os_id"
elif [ "${INIT_ANY_OS:-0}" = 1 ]; then say OS "ok $os_id (INIT_ANY_OS=1, not the fleet release)"
else bad OS "$os_id -- the fleet needs ubuntu 26.04 (wsl --install -d Ubuntu-26.04; INIT_ANY_OS=1 waives)"; finish; fi

# WS -- refuse before anything changes
ws_state=absent
if [ -e "$WS_DIR" ]; then
  if [ -e "$WS_DIR/.git" ]; then
    o="$(git -C "$WS_DIR" config --get remote.origin.url 2>/dev/null || true)"
    if [ "$(norm "$o")" = "$(norm "$WS_URL")" ]; then ws_state=clone; say WS "ok $WS_DIR is a clone of $WS_URL"
    else echo "WS=REFUSE $WS_DIR exists, origin '${o:-none}' != $WS_URL -- move it away by hand"; finish REFUSED; fi
  elif [ -d "$WS_DIR" ] && [ -z "$(ls -A "$WS_DIR" 2>/dev/null)" ]; then
    ws_state=empty; say WS "ok $WS_DIR empty"
  else
    echo "WS=REFUSE $WS_DIR exists and is not a workspace clone -- move it away by hand"; finish REFUSED
  fi
else
  say WS "ok $WS_DIR absent"
fi

# USER -- the WSL login user (`wsl --install --no-launch` skips Ubuntu's first-run, so none exists and wsl logs
# in as root).  INIT_USER (the bootstrap passes the Windows user name): create it (uid 1000 on a fresh distro,
# groups sudo + docker after APT), make it the [user] default in /etc/wsl.conf, and on a tty ask its password.
U="${INIT_USER:-}"
wslconf_set() {   # wslconf_set SECTION KEY VALUE -- every other line kept
  local f=/etc/wsl.conf t; t="$(mktemp)"
  if grep -qiE "^[[:space:]]*\[$1\]" "$f" 2>/dev/null; then
    awk -v s="[$1]" -v k="$2" -v v="$3" 'tolower($1)==s{print; print k"="v; ins=1; next}
         /^[[:space:]]*\[/{ins=0} ins && $0 ~ "^[[:space:]]*"k"[[:space:]]*="{next} {print}' "$f" > "$t"
  else { [ -s "$f" ] && cat "$f" && echo; printf '[%s]\n%s=%s\n' "$1" "$2" "$3"; } > "$t"; fi
  cat "$t" > "$f"; rm -f "$t"
}
user_do() {
  id "$U" >/dev/null 2>&1 || useradd -m -s /bin/bash -G sudo "$U" || return 1
  wslconf_set user default "$U"
  if [ -t 0 ] && [ -t 1 ]; then
    echo "== set the password for WSL user '$U' (used by sudo) =="
    until passwd "$U"; do echo "try again"; done
  fi
}
user_ok() { id "$U" >/dev/null 2>&1 && grep -qE "^[[:space:]]*default[[:space:]]*=[[:space:]]*$U[[:space:]]*$" /etc/wsl.conf 2>/dev/null; }
if [ -z "$U" ]; then say USER "skip (no INIT_USER)"
elif ! printf '%s' "$U" | grep -qE '^[a-z][a-z0-9_-]{0,31}$'; then bad USER "bad name '$U'"
elif user_ok; then
  if [ "$APPLY" = 1 ] && [ -t 0 ] && [ -t 1 ] && passwd -S "$U" 2>/dev/null | grep -qE "^$U (L|NP) "; then act USER "passwd $U" user_do
  else say USER "ok $U"; fi
else act USER "useradd $U (sudo), /etc/wsl.conf [user] default=$U, passwd" user_do; fi

# DNS -- "Temporary failure resolving" on apt = the distro's resolver is dead (VPN / dnsTunneling / stale
# generated resolv.conf).  Probe; on failure try the Windows host's DNS servers (INIT_DNS_WIN from the
# bootstrap), then public ones; keep the first that resolves.  Nothing changes when DNS already works.
dns_ok() { timeout 5 getent ahosts "${1:-archive.ubuntu.com}" >/dev/null 2>&1; }
dns_do() {
  local bak=/etc/resolv.conf.ws-bak c
  [ -e "$bak" ] || cp -aL /etc/resolv.conf "$bak" 2>/dev/null || true
  for c in ${INIT_DNS_WIN:-} 1.1.1.1 8.8.8.8; do
    rm -f /etc/resolv.conf 2>/dev/null; printf 'nameserver %s\n' "$c" > /etc/resolv.conf
    dns_ok && { echo "dns: using nameserver $c" >&2
      # NOT persisted (no generateResolvConf=false): a WSL restart returns to WSL's own DNS, so nothing sticks
      return 0; }
  done
  [ -e "$bak" ] && cp -a "$bak" /etc/resolv.conf
  echo "dns: no nameserver resolves archive.ubuntu.com (tried: ${INIT_DNS_WIN:-} 1.1.1.1 8.8.8.8) -- check the VPN / proxy" >&2
  return 1
}
if dns_ok; then say DNS ok; else act DNS "fix /etc/resolv.conf (current resolver cannot resolve archive.ubuntu.com)" dns_do || finish; fi

# NET -- DNS ok but "Network is unreachable": apt picked an IPv6 address the distro has no route for
# (NAT WSL / Global Secure Access give IPv4 only).  Probe both families; pin apt to IPv4 when v6 fails.
net_probe() {   # $1 = -4|-6 ; 0 = an HTTP answer came back
  # plan 28 F.4 (c22 ws-f4 12-06T02:06Z): ONE 10 s timeout through Global Secure Access failed the whole bootstrap
  # (NET=FAIL) while the next 5 probes answered in < 1 s -> up to NET_TRIES (3) tries, 2 s apart, before giving up.
  local i
  for i in $(seq 1 "${NET_TRIES:-3}"); do
    if command -v curl >/dev/null 2>&1; then timeout 12 curl "$1" -sS -m 10 -o /dev/null http://archive.ubuntu.com/ubuntu/ 2>>/tmp/ws-net.err && return 0
    else timeout 12 bash -c "exec 3<>/dev/tcp/archive.ubuntu.com/80" 2>>/tmp/ws-net.err && return 0; fi
    [ "$i" -lt "${NET_TRIES:-3}" ] && sleep "${NET_GAP_S:-2}"
  done
  return 1
}
net_do() {
  printf 'Acquire::ForceIPv4 "true";\n' > /etc/apt/apt.conf.d/99ws-ipv4
  net_probe -4
}
proxy_do() {   # INIT_PROXY = node relay on Windows loopback (bootstrap WsProxyUp; mirrored WSL shares 127.0.0.1)
  local P="$INIT_PROXY" N="localhost,127.0.0.1,::1,.local,.internal"
  printf 'Acquire::http::Proxy "%s";\nAcquire::https::Proxy "%s";\n' "$P" "$P" > /etc/apt/apt.conf.d/99ws-proxy
  # NODE_USE_ENV_PROXY=1: node 24 fetch() ignores HTTPS_PROXY without it (lserver/wserver LLM calls died behind GSA)
  printf 'export http_proxy=%s https_proxy=%s HTTP_PROXY=%s HTTPS_PROXY=%s no_proxy=%s NO_PROXY=%s NODE_USE_ENV_PROXY=1\n' "$P" "$P" "$P" "$P" "$N" "$N" > /etc/profile.d/ws-proxy.sh
  printf 'Defaults env_keep += "http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY"\n' > /etc/sudoers.d/ws-proxy; chmod 440 /etc/sudoers.d/ws-proxy
  mkdir -p /etc/systemd/system/docker.service.d
  printf '[Service]\nEnvironment="HTTP_PROXY=%s" "HTTPS_PROXY=%s" "NO_PROXY=%s"\n' "$P" "$P" "$N" > /etc/systemd/system/docker.service.d/ws-proxy.conf
  command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload 2>/dev/null || true
  export http_proxy="$P" https_proxy="$P" HTTP_PROXY="$P" HTTPS_PROXY="$P" no_proxy="$N" NO_PROXY="$N" NODE_USE_ENV_PROXY=1
  curl -sS -m 10 -o /dev/null http://archive.ubuntu.com/ubuntu/ 2>>/tmp/ws-net.err
}
[ -f /etc/profile.d/ws-proxy.sh ] && [ -z "${INIT_PROXY:-}" ] && . /etc/profile.d/ws-proxy.sh   # a re-run keeps the route
: > /tmp/ws-net.err
if ! dns_ok; then say NET "skip (DNS not fixed yet)"
elif command -v curl >/dev/null 2>&1 && net_probe -6; then say NET "ok (IPv6)"
elif net_probe -4; then
  if [ -f /etc/apt/apt.conf.d/99ws-ipv4 ]; then say NET "ok (IPv4, apt pinned)"; else act NET "pin apt to IPv4 (IPv6 unreachable)" net_do || finish; fi
elif [ -n "${INIT_PROXY:-}" ] && timeout 12 curl -x "$INIT_PROXY" -sS -m 10 -o /dev/null http://archive.ubuntu.com/ubuntu/ 2>>/tmp/ws-net.err; then
  act NET "route apt / git / curl / dockerd via the Windows proxy $INIT_PROXY (WSL direct net blocked, e.g. Global Secure Access)" proxy_do || finish
else
  bad NET "archive.ubuntu.com:80 unreachable ($(tail -1 /tmp/ws-net.err 2>/dev/null)) -- run the Windows bootstrap again: it retries WSL in NAT and in mirrored mode; if Windows cannot reach it either, connect the corp VPN"; finish
fi

# APT
missing=""
have_pkg() {   # a tool already on PATH counts (docker-ce instead of docker.io, a source-built git)
  case "$1" in
    git) command -v git >/dev/null 2>&1 && return 0 ;;
    git-lfs) command -v git-lfs >/dev/null 2>&1 && return 0 ;;
    # the ENGINE counts, not a CLI: a cloud PC image can carry a bare docker CLI / Docker Desktop's WSL shim
    # (/usr/bin/docker -> /mnt/wsl/docker-desktop/...) with no dockerd and no docker.service (measured
    # 2026-10-20: "systemctl enable docker" fails, docker.service inactive, journal empty) -> install docker.io
    docker.io) command -v dockerd >/dev/null 2>&1 && { [ ! -d /run/systemd/system ] || systemctl cat docker.service >/dev/null 2>&1; } && return 0 ;;
    curl) command -v curl >/dev/null 2>&1 && return 0 ;;
  esac
  dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'ok installed'
}
for p in $PKGS; do have_pkg "$p" || missing="$missing $p"; done
# docker.io conflicts with Docker's own docker-ce-cli (seen on cloud PC images): its apt repo is then configured,
# so take the engine from there instead
case " $missing " in *" docker.io "*) dpkg-query -W -f='${Status}' docker-ce-cli 2>/dev/null | grep -q 'ok installed' \
  && missing="$(echo "$missing" | sed 's/ docker\.io/ docker-ce containerd.io/')";; esac
apt_do() {   # tty: apt's own progress; else quiet.  Survives a fresh distro's usual failures, shows the real error.
  local o=(-o DPkg::Lock::Timeout=300 -o Acquire::Retries=3) log=/tmp/ws-apt.log i
  export DEBIAN_FRONTEND=noninteractive
  : > "$log"
  # an interrupted earlier run leaves dpkg half-configured -> every install fails until this runs
  dpkg --configure -a >>"$log" 2>&1 || true
  for i in 1 2 3; do
    if [ -t 1 ]; then apt-get "${o[@]}" update 2>&1 | tee -a "$log"; else apt-get "${o[@]}" update -qq >>"$log" 2>&1; fi
    grep -qE '^(E|Err):' "$log" || break
    echo "apt-get update: errors (try $i) -- $(grep -E '^(E|Err):' "$log" | tail -1)" >&2
    [ $i = 2 ] && rm -rf /var/lib/apt/lists/* && echo "apt: cleared /var/lib/apt/lists, retrying" >&2
    : > "$log"; sleep 3
  done
  # shellcheck disable=SC2086
  if [ -t 1 ]; then apt-get "${o[@]}" install -y --no-install-recommends $missing 2>&1 | tee -a "$log"; rc=${PIPESTATUS[0]}
  else apt-get "${o[@]}" install -y -qq --no-install-recommends $missing >>"$log" 2>&1; rc=$?; fi
  if [ "$rc" != 0 ]; then
    # one more go after fixing broken deps
    apt-get "${o[@]}" -f install -y >>"$log" 2>&1
    # shellcheck disable=SC2086
    apt-get "${o[@]}" install -y -qq --no-install-recommends $missing >>"$log" 2>&1; rc=$?
  fi
  [ "$rc" = 0 ] || { echo "apt failed (rc=$rc), last errors from $log:" >&2; grep -E '^(E|Err|W):' "$log" | tail -5 >&2; tail -3 "$log" >&2; }
  return "$rc"
}
if [ -z "$missing" ]; then say APT ok; else act APT "apt-get install$missing" apt_do || finish; fi

# the login user may run docker
if [ "$APPLY" = 1 ] && [ -n "$U" ] && id "$U" >/dev/null 2>&1 && getent group docker >/dev/null && ! id -nG "$U" | grep -qw docker; then
  usermod -aG docker "$U" && say DOCKERGRP "did usermod -aG docker $U"
fi

# DOCKERD
docker_up()      { command -v docker >/dev/null 2>&1 && docker info --format '{{.ServerVersion}}' >/dev/null 2>&1; }
has_systemd()    { [ -d /run/systemd/system ]; }
docker_why()     {   # one line: which piece is missing (CLI, engine, unit) and what systemd/journal say
  local c; c="$(command -v docker 2>/dev/null)"
  echo "cli=${c:-none}$([ -n "$c" ] && [ "$(readlink -f "$c")" != "$c" ] && echo "->$(readlink -f "$c")") dockerd=$(command -v dockerd || echo none) unit=$(systemctl cat docker.service >/dev/null 2>&1 && echo yes || echo none) active=$(systemctl is-active docker.service 2>&1) enable=$(systemctl enable docker.service 2>&1 | tail -1 | cut -c1-120) journal=$(journalctl -u docker.service -n 1 --no-pager 2>/dev/null | tail -1 | cut -c1-120)"
}
docker_wait()    { [ "$APPLY" = 1 ] || return 0; local i; for i in $(seq 1 "${INIT_DOCKER_WAIT:-60}"); do docker_up && return 0; sleep 1; done; return 1; }
wslconf_systemd(){ grep -qiE '^[[:space:]]*systemd[[:space:]]*=[[:space:]]*true' /etc/wsl.conf 2>/dev/null; }
write_wslconf() {   # systemd=true under [boot]; every other line kept
  local f=/etc/wsl.conf t; t="$(mktemp)"
  if grep -qiE '^[[:space:]]*\[boot\]' "$f" 2>/dev/null; then
    awk '/^[[:space:]]*\[boot\]/{print; print "systemd=true"; next}
         /^[[:space:]]*systemd[[:space:]]*=/{next} {print}' "$f" > "$t"
  else
    { [ -s "$f" ] && cat "$f" && echo; printf '[boot]\nsystemd=true\n'; } > "$t"
  fi
  cat "$t" > "$f"; rm -f "$t"
}
# DOCKERCFG: dockerd pulls 3 layers at a time by default; the OA base is 36 layers (one 1.1 GB) -> 16 like LFS.
# bip/default-address-pools: WSL NAT picks a random /20 in 172.16/12 at every network recreate, docker0 takes
# 172.17|18/16 -- when they overlap the distro nameserver sits inside docker0 and container DNS dies (11-03 field).
DOCKER_JOBS="${INIT_DOCKER_JOBS:-16}"
DOCKER_BIP="${INIT_DOCKER_BIP:-10.231.0.1/24}" DOCKER_POOL="${INIT_DOCKER_POOL:-10.232.0.0/16}"
DOCKERCFG_JQ='.["max-concurrent-downloads"] //= ($j|tonumber) | .bip //= $b | .["default-address-pools"] //= [{base:$p,size:24}]'
dockercfg_ok() { local f=/etc/docker/daemon.json; [ -s "$f" ] && jq -e --arg j "$DOCKER_JOBS" --arg b "$DOCKER_BIP" --arg p "$DOCKER_POOL" \
                   "($DOCKERCFG_JQ) == ." "$f" >/dev/null 2>&1; }
dockercfg_do() {   # merges missing keys (keeps the rest, backup .bak-init); restarts dockerd only when it runs no container
  local f=/etc/docker/daemon.json t; mkdir -p /etc/docker; [ -s "$f" ] || echo '{}' > "$f"
  t="$(mktemp)"; cp -a "$f" "$f.bak-init"
  jq --arg j "$DOCKER_JOBS" --arg b "$DOCKER_BIP" --arg p "$DOCKER_POOL" "$DOCKERCFG_JQ" "$f.bak-init" > "$t" || { rm -f "$t"; return 1; }
  cat "$t" > "$f"; rm -f "$t"
  if docker_up && has_systemd; then
    if [ -z "$(docker ps -q 2>/dev/null)" ]; then systemctl restart docker.service >/dev/null 2>&1; docker_wait
    else echo "DOCKERCFG: containers running -- applies at the next dockerd restart (systemctl restart docker; containers come back)"; fi
  fi
}
if dockercfg_ok; then say DOCKERCFG ok
elif ! command -v jq >/dev/null 2>&1; then say DOCKERCFG "WARN jq missing -- /etc/docker/daemon.json left alone"
else act DOCKERCFG "/etc/docker/daemon.json max-concurrent-downloads=$DOCKER_JOBS bip=$DOCKER_BIP pools=$DOCKER_POOL (merge missing keys)" dockercfg_do; fi
if docker_up; then say DOCKERD ok
elif has_systemd; then
  act DOCKERD "systemctl enable --now docker" sh -c 'systemctl enable --now docker.service >/dev/null 2>&1'
  docker_wait
  if [ "$APPLY" = 1 ] && ! docker_up; then bad DOCKERD "docker info fails: $(docker_why)"; fi
elif is_wsl; then
  # no systemd yet: write wsl.conf for the next boot, but start dockerd by hand NOW so this run goes on
  # (no wsl --terminate mid-bootstrap); only when that fails is a restart needed
  wslconf_systemd || act DOCKERD "[boot] systemd=true -> /etc/wsl.conf (dockerd via systemd from the next distro start)" write_wslconf
  act DOCKERD "start dockerd now (no systemd in this boot; log /var/log/dockerd.log)" sh -c 'nohup dockerd >/var/log/dockerd.log 2>&1 &'
  docker_wait
  if [ "$APPLY" = 1 ] && ! docker_up; then restart=1
    say DOCKERD "RESTART NEEDED -- dockerd did not start ($(tail -1 /var/log/dockerd.log 2>/dev/null | cut -c1-160)); from Windows: wsl --terminate ${WSL_DISTRO_NAME:-<distro>}, then re-run"; fi
else
  say DOCKERD "WARN no docker server, no systemd, not WSL -- start dockerd yourself"
fi

# PROXYBR -- behind the Windows proxy (GSA off CorpNet: NAT and mirrored both blocked) a CONTAINER has no route out:
# 127.0.0.1:3128 is the WSL/Windows loopback, not the container's.  socat on the docker bridge gateway
# (host.docker.internal = host-gateway) :3129 -> 127.0.0.1:3128; install.sh hands containers http_proxy to it.
# (laptop 11-01: tdnf in officeagent-dev hung 45 min at stage 2.)
PROXYBR_UNIT=/etc/systemd/system/ws-proxy-bridge.service
proxybr_ok() { systemctl is-active -q ws-proxy-bridge.service 2>/dev/null; }
proxybr_do() {
  printf '%s\n' '[Unit]' 'Description=docker bridge :3129 -> Windows proxy 127.0.0.1:3128 (workspace init.sh PROXYBR)' \
    'After=docker.service' 'Requires=docker.service' '[Service]' \
    "ExecStart=/bin/sh -c 'exec socat TCP-LISTEN:3129,bind=\$(docker network inspect bridge -f \"{{(index .IPAM.Config 0).Gateway}}\"),reuseaddr,fork TCP:127.0.0.1:3128'" \
    'Restart=always' 'RestartSec=5' '[Install]' 'WantedBy=multi-user.target' > "$PROXYBR_UNIT"
  systemctl daemon-reload && systemctl enable -q --now ws-proxy-bridge.service && sleep 1 && proxybr_ok
}
if [ -f /etc/profile.d/ws-proxy.sh ] || [ -n "${INIT_PROXY:-}" ]; then
  if proxybr_ok; then say PROXYBR ok
  elif ! has_systemd; then say PROXYBR "WARN no systemd -- containers get no proxy (re-run after the distro restarts)"
  else act PROXYBR "socat docker-bridge:3129 -> Windows proxy 127.0.0.1:3128 (ws-proxy-bridge.service), so containers reach the network" proxybr_do; fi
fi

# GCM
gcm="${INIT_GCM:-}"; gcm_why=""
if [ -z "$gcm" ] && [ -n "${INIT_GCM_WIN:-}" ]; then   # the bootstrap found it on Windows: C:\...\x.exe -> /mnt/c/... (honours wsl.conf automount root)
  gcm="$(wslpath -u "$INIT_GCM_WIN" 2>/dev/null)"
  [ -n "$gcm" ] || { d="$(printf '%s' "$INIT_GCM_WIN" | cut -c1 | tr A-Z a-z)"; gcm="$MNT/../$d/$(printf '%s' "$INIT_GCM_WIN" | cut -c4- | tr '\\' /)"; }
fi
if [ -n "$gcm" ] && [ ! -f "$gcm" ]; then gcm_why=" (given '${INIT_GCM_WIN:-$gcm}' -> '$gcm': not a file; is $MNT mounted? $(ls -d "$MNT" 2>&1 | head -1))"; gcm=""; fi
[ -z "${INIT_GCM_WIN:-}${INIT_GCM:-}" ] && gcm_why=" (the bootstrap passed no path)"
if [ -z "$gcm" ]; then
  for g in "$MNT/Program Files/Git Credential Manager/git-credential-manager.exe" \
           "$MNT/Program Files/Git/mingw64/bin/git-credential-manager.exe" \
           "$MNT/Program Files/Git/mingw64/libexec/git-core/git-credential-manager.exe" \
           "$MNT"/Program\ Files*/Git\ Credential\ Manager*/git-credential-manager*.exe \
           "$MNT"/Users/*/AppData/Local/Programs/Git/mingw64/bin/git-credential-manager.exe; do
    [ -f "$g" ] && { gcm="$g"; gcm_why=""; break; }
  done
fi
gcm_args=""
if [ -z "$gcm" ] && [ -n "${INIT_GIT_WIN:-}" ]; then   # fallback: the Windows git.exe runs GCM itself (`git.exe credential-manager get`)
  gw="$(wslpath -u "$INIT_GIT_WIN" 2>/dev/null)"
  if [ -n "$gw" ] && [ -f "$gw" ]; then gcm="$gw"; gcm_args=" credential-manager"; gcm_why=""
  else gcm_why="$gcm_why (git.exe '$INIT_GIT_WIN' -> '$gw': not a file)"; fi
fi
if [ -z "$gcm" ]; then
  # ADO refuses a typed password, so a clone without GCM can only fail: stop here, before git prompts for one
  if [ "$ws_state" != clone ] && [ "$APPLY" = 1 ] && case "$WS_URL" in https://*) true;; *) false;; esac; then bad GCM "no Windows git-credential-manager.exe under $MNT$gcm_why -- the bootstrap installs Git for Windows (it brings GCM); re-run it"; finish; fi
  say GCM "WARN no Windows git-credential-manager.exe under $MNT$gcm_why"
elif ! command -v git >/dev/null 2>&1; then say GCM "WOULD credential.helper -> $gcm (after APT)"
else
  helper="$(printf '%s' "$gcm" | sed 's/ /\\ /g')$gcm_args"
  if [ "$(git config --system --get credential.helper 2>/dev/null)" = "$helper" ]; then say GCM "ok $helper"
  else
    gcm_do() { git config --system credential.helper "$helper" && git config --system credential.https://dev.azure.com.useHttpPath true; }
    act GCM "git config --system credential.helper $helper" gcm_do
  fi
fi

# ACCESS (cluster 178 F.50, owner 11-25): an attendee with no project in MSRADKI ran the bootstrap and it died with a
# git 401 deep in CLONE.  Before the clone, one `git ls-remote` per repo the clone needs (the workspace + ssg_agent;
# build boxes with INIT_SUBMODULES=1 have access by definition): a refusal stops here with WHO to ask.  The same GCM
# helper as the clone; no timeout (an answered 401/404 is < 1 s; the first GCM sign-in window may take longer).
WS_OWNER="${WS_OWNER:-your workspace admin}"   # plan 28 A.2 R-NOOWNER: set WS_OWNER=<email> to name a person
SSG_URL="${SSG_URL:-https://dev.azure.com/MSRADKI/Excel/_git/SymbolicSkillGenerator}"
CHHK_URL="${CHHK_URL:-https://dev.azure.com/ardincubation/Succinct/_git/chathook}"   # = .gitmodules submodule.chathook.url
access_urls() { echo "$WS_URL"; [ "${INIT_SUBMODULES:-0}" = 1 ] || [ "${INIT_SKIP_SUBMODULES:-0}" = 1 ] || printf '%s\n' "$SSG_URL" "$CHHK_URL"; }
orgproj() { printf '%s\n' "$1" | sed -n 's|^https://dev\.azure\.com/\([^/]*\)/\([^/]*\)/_git/.*|\1/\2|p'; }
if [ "$ws_state" = clone ] || ! case "$WS_URL" in https://*) true;; *) false;; esac; then :
elif ! command -v git >/dev/null 2>&1 || [ -z "$(git config --system --get credential.helper 2>/dev/null)" ]; then say ACCESS "WOULD git ls-remote $(access_urls | tr '\n' ' ')(after GCM)"
else
  t0=$(date +%s.%N); deny=""
  for u in $(access_urls); do
    e="$(GIT_TERMINAL_PROMPT=0 git ls-remote --heads "$u" 2>&1 >/dev/null)" && continue   # the GCM step's system helper
    if grep -qiE 'Authentication failed|TF400813|TF401019|TF401444|403|401|not authorized|does not exist|not found|could not read Username' <<<"$e"; then deny="$deny $u"
    else say ACCESS "WARN $u: $(head -1 <<<"$e") (not an access refusal -- the clone will tell)"; fi
  done
  dt=$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.1f", b-a}')
  if [ -n "$deny" ]; then
    op="$(for u in $deny; do orgproj "$u"; done | sort -u | tr '\n' ' ' | sed 's/ $//')"
    bad ACCESS "no access to ${op:-$deny}: ask $WS_OWNER to add you to its Readers (owner: cluster bin/ado-grant-reader.sh <your email>), then run this again (${dt} s; refused:$deny)"
    finish
  fi
  say ACCESS "ok $(access_urls | wc -l) repo(s) readable (${dt} s)"
fi

# NODE: Windows node.exe -- install.sh stage 6 (tserver) mints the ADO token by running the WAM broker under
# WINDOWS node at "$MNT/Program Files/nodejs/node.exe" (ado-token.mjs).  The bootstrap installs it (v24 LTS;
# v18 is EOL and corp IT's MDEE-NodeJSEOL cleanup uninstalls it later) and passes INIT_NODE_WIN; here we prove
# WSL interop can run it and that it is >= v24.  Absent / old = WARN (stage 6 fails, now or after the cleanup).
node_win=""
[ -n "${INIT_NODE_WIN:-}" ] && node_win="$(wslpath -u "$INIT_NODE_WIN" 2>/dev/null)"
[ -n "$node_win" ] && [ -f "$node_win" ] || node_win="$MNT/Program Files/nodejs/node.exe"
if [ -f "$node_win" ]; then
  nv="$(timeout 20 "$node_win" --version 2>/dev/null | tr -d '\r')"
  if [ -n "$nv" ] && [ "$(echo "$nv" | sed -n 's/^v\([0-9]*\)\..*/\1/p')" -lt 24 ] 2>/dev/null; then
    say NODE "WARN $node_win is $nv (EOL; corp IT cleanup uninstalls Node < 24 -> stage 6 'no Windows node' later) -- re-run the bootstrap (upgrades to v24 LTS)"
  elif [ -n "$nv" ]; then say NODE "ok $node_win ($nv)"
  else say NODE "WARN $node_win present but did not run over WSL interop (tserver stage 6 will give no token)"; fi
else say NODE "WARN no Windows node.exe at $node_win -- re-run the bootstrap (it installs Node.js v24 LTS); tserver stage 6 needs it"; fi

# LFS
if ! command -v git >/dev/null 2>&1 || ! git lfs version >/dev/null 2>&1; then say LFS "WOULD git lfs install --system (after APT)"
elif git config --system --get filter.lfs.process >/dev/null 2>&1; then say LFS ok
else act LFS "git lfs install --system" sh -c 'git lfs install --system >/dev/null'; fi

# CLONE (plan 01 Q.3): a user box = the workspace clone + `git lfs pull` (the bundles: AL tree, OA image
# layers, services, datasets) + ONE submodule, ssg_agent (skills).  OfficeAgent / augloop-workflows /
# lserver / tserver / wwwrootsdx are never checked out -- install.sh runs them from archive/.
# INIT_SUBMODULES=1 = the build-box form (every submodule, shallow single-branch).
# The clone skips the LFS smudge (one stream, ~4 MB/s) and `git lfs pull` fetches with
# lfs.concurrenttransfers=8 instead.
SUB_ARGS="--init --progress --depth 1 --single-branch --jobs 6"
sub_paths() { [ "${INIT_SUBMODULES:-0}" = 1 ] || echo ssg_agent; }
sub_do() {   # ssg_agent carries ~250 MB of LFS (archive/*.tar.gz): the checkout smudge fetches those ONE at a time
  # (~5 min), so skip it and `lfs pull` them in parallel afterwards
  GIT_TERMINAL_PROMPT=0 GIT_LFS_SKIP_SMUDGE=1 git -C "$WS_DIR" submodule update $SUB_ARGS $(sub_paths) || return 1
  [ "${INIT_SKIP_LFS:-0}" = 1 ] && return 0
  git -C "$WS_DIR" submodule foreach --quiet 'git config lfs.concurrenttransfers '"$LFS_JOBS"' && git lfs pull && echo "LFS $sm_path: $(git lfs ls-files | wc -l) objects"'
}
LFS_JOBS="${INIT_LFS_JOBS:-$( [ -n "${https_proxy:-}" ] && echo 4 || echo 16)}"   # 4 behind the Windows proxy: 16 streams via GSA sat at 0 B (laptop 11-01); 126 MB parts, one stream ~4 MB/s
lfs_do() {   # foreground, so its meter owns the tty: "Downloading LFS objects: 45% (35/78), 2.7 GB | 40 MB/s"
  [ "${INIT_SKIP_LFS:-0}" = 1 ] && return 0
  git -C "$WS_DIR" config lfs.concurrenttransfers "$LFS_JOBS" || return 1
  # a local commit + plain `git pull` = "divergent branches" abort (DESKTOP-7BM977C 10-30)
  git -C "$WS_DIR" config pull.rebase true
  # details: the object store is the truth (GIT_LFS_PROGRESS reports size -1 for ADO): a finished object lands in
  # .git/lfs/objects/<oid>, the one in flight grows in .git/lfs/incomplete.  lfs_watch prints one line per
  # finished file + a status line every 10s; git's own \r meter would scramble with those, so it goes to a log.
  local map=/tmp/ws-lfs.map
  git -C "$WS_DIR" lfs ls-files -l -s 2>/dev/null | sed -n 's/^\([0-9a-f]*\) [-*] \(.*\) (\(.*\))$/\1\t\2\t\3/p' >"$map"
  local n tot; n="$(grep -c . "$map")"
  tot="$(awk -F'\t' '{split($3,a," "); m=(a[2]=="GB")?1024:(a[2]=="KB")?1/1024:(a[2]=="B")?1/1048576:1; t+=a[1]*m} END {printf "%.1f GB", t/1024}' "$map")"
  echo "LFS: $n objects, $tot, $LFS_JOBS downloads in parallel (git's meter: /tmp/ws-lfs.err)"
  export LFS_T0 LFS_G0; LFS_T0="$(date +%s)"; LFS_G0="$(du -sb "$WS_DIR/.git/lfs" 2>/dev/null | cut -f1)"
  : >/tmp/ws-lfs.err
  lfs_watch "$WS_DIR" "$map" "$n" & local w=$!
  # STALL guard (measured 2026-10-19: a devbox sat at 91/115 for 30+ min while c17 pulls all 115 in 119s):
  # when the object store + in-flight bytes do not grow for LFS_STALL s, kill the pull and start it again --
  # finished objects are kept, so a retry fetches only the rest.  Up to LFS_TRIES pulls.
  local rc=1 try=1 tries="${LFS_TRIES:-4}" stall="${LFS_STALL:-120}"
  while :; do
    git -C "$WS_DIR" lfs pull 2>>/tmp/ws-lfs.err & local p=$!
    local last=-1 still=0 now
    while kill -0 "$p" 2>/dev/null; do
      sleep 5
      now="$(du -sb "$WS_DIR/.git/lfs" 2>/dev/null | cut -f1)"   # whole lfs dir: in-flight bytes may sit in tmp/, not incomplete/
      if [ "$now" = "$last" ]; then still=$((still+5)); else still=0; last="$now"; fi
      if [ "$still" -ge "$stall" ]; then
        if [ "$try" -lt "$tries" ]; then echo "LFS: STALLED -- no bytes for ${stall}s; restarting git lfs pull (try $((try+1))/$tries, done files are kept)"
        else echo "LFS: STALLED -- no bytes for ${stall}s; giving up after $tries tries (re-run to resume)"; fi
        pkill -P "$p" 2>/dev/null; kill "$p" 2>/dev/null; break
      fi
    done
    wait "$p"; rc=$?
    [ "$still" -ge "$stall" ] && rc=124
    [ $rc = 0 ] && break
    try=$((try+1)); [ $try -gt "$tries" ] && break
    [ $rc != 124 ] && echo "LFS: git lfs pull rc=$rc; retry $try/$tries"
    sleep 3
  done
  kill "$w" 2>/dev/null; wait "$w" 2>/dev/null
  lfs_status "$WS_DIR" "$map" "$n" "$LFS_T0" final
  oa_pull_status
  if [ $rc = 0 ]; then local m; m="$(lfs_missing | wc -l)"
    [ "$m" = 0 ] || { echo "LFS: git lfs pull rc=0 but $m files are still pointers: $(lfs_missing | head -3 | tr '\n' ' ')"; rc=1; }; fi
  [ $rc = 0 ] || { echo "LFS: git lfs pull FAILED (rc=$rc):"; tr '\r' '\n' </tmp/ws-lfs.err | tail -20; }
  # DESKTOP-MTU7IN0 11-02: archive/wv2-*.00 left ' M' after a good pull (sha == oid, diff 0/0: stale index stat)
  # -> playbook 02 `git pull --rebase` refused.  Refresh the index stat once the content is in place.
  # (field 11-02: the real cause was no filter.lfs in the repo config -- refresh alone did not clear it)
  [ $rc = 0 ] && { git -C "$WS_DIR" lfs install --local >/dev/null 2>&1; grep -q wwwrootsdx-guard "$WS_DIR/.git/hooks/pre-push" 2>/dev/null || sed -i 's/^git lfs pre-push "\$@"$/& || exit $?/' "$WS_DIR/.git/hooks/pre-push" \
    && printf '%s\n' 'GIT_HOOK=pre-push bin/wwwrootsdx-guard.sh "$@" || exit 1   # plan 14 E.2' >> "$WS_DIR/.git/hooks/pre-push"; git -C "$WS_DIR" update-index -q --refresh >/dev/null 2>&1; }
  return $rc
}
lfs_have() { find "$1/.git/lfs/objects" -type f -size +0 2>/dev/null | sed 's|.*/||'; }   # oids already local
lfs_status() {   # dir map n t0 [tag]: files done, GB, MB/s since t0, bytes in flight
  local d g f el
  d="$(lfs_have "$1" | grep -cFf - <(cut -f1 "$2"))"
  g="$(du -sb "$1/.git/lfs" 2>/dev/null | cut -f1)"; f=0   # whole lfs dir (objects + incomplete + tmp)
  el=$(( $(date +%s) - $4 )); [ $el -lt 1 ] && el=1
  awk -v d="$d" -v n="$3" -v g="${g:-0}" -v f="${f:-0}" -v el="$el" -v tag="${5:-progress}" -v g0="${LFS_G0:-0}" \
    'BEGIN { printf "LFS %s: %d/%d files, %.2f GB, %.1f MB/s, %dm%02ds\n", tag, d, n, (g+f)/1073741824, (g+f-g0)/1048576/el, el/60, el%60 }'
}
oa_pull_status() {   # one line: background docker pull of the OA base (install.sh --pull-base)
  local L=/tmp/ws-oa-pull.log t0 n c mb gb
  [ -s "$L" ] || return 0
  if grep -q '^rc=' "$L"; then echo "OA base pull: $(grep '^rc=' "$L" | tail -1)"; return 0; fi
  t0="$(sed -n 's/^t0=\([0-9]*\).*/\1/p' "$L" | head -1)"
  n="$(grep -c . "$L.map" 2>/dev/null)"; c="$(oa_layers_done | grep -c .)"
  gb="$(awk -F'\t' '{s+=$2} END {printf "%.2f", s/1073741824}' "$L.map" 2>/dev/null)"
  mb="$(du -sm /var/lib/containerd/io.containerd.content.v1.content/ingest 2>/dev/null | cut -f1)"
  echo "OA base pull: ${c}/${n:-?} layers of ${gb:-?} GB, ${mb:-?} MB in flight, $(( ($(date +%s) - ${t0:-$(date +%s)}) / 60 ))m (background, shares bandwidth)"
}
oa_layers_done() {   # finished LAYER ids only (docker also reports config/index blobs -- not in the map)
  sed -n 's/^\([0-9a-f]\{12\}\): \(Download complete\|Pull complete\|Already exists\)$/\1/p' /tmp/ws-oa-pull.log 2>/dev/null | sort -u \
    | grep -xFf <(cut -f1 /tmp/ws-oa-pull.log.map 2>/dev/null) 2>/dev/null
}
oa_watch_step() {   # print "OA done c/n id (size)" for each layer newly finished; state in OA_SEEN
  local M=/tmp/ws-oa-pull.log.map id sz n
  [ -s "$M" ] || return 0; n="$(grep -c . "$M")"
  for id in $(oa_layers_done); do
    case " $OA_SEEN " in *" $id "*) continue;; esac
    OA_SEEN="$OA_SEEN $id"; OA_C=$((OA_C+1)); sz="$(awk -F'\t' -v i="$id" '$1==i {printf "%.0f MB", $2/1048576}' "$M")"
    echo "OA done $OA_C/$n $id (${sz:-? MB})"
  done
}
lfs_watch() {    # dir map n: "LFS done 12/78 archive/x.tar.gz.03 (126 MB)" per finished file, status every 10s
  local t0="${LFS_T0:-$(date +%s)}" i=0 done c=0 oid name size; OA_SEEN=; OA_C=0
  done="$(lfs_have "$1")"; c="$(lfs_have "$1" | grep -cFf - <(cut -f1 "$2"))"
  while sleep 2; do
    while IFS=$'\t' read -r oid name size; do
      case "$done" in *"$oid"*) continue;; esac
      [ -s "$1/.git/lfs/objects/${oid:0:2}/${oid:2:2}/$oid" ] || continue
      done="$done $oid"; c=$((c+1)); echo "LFS done $c/$3 $name ($size)"
    done <"$2"
    oa_watch_step
    i=$((i+1)); [ $((i % 5)) = 0 ] && lfs_status "$1" "$2" "$3" "$t0"
    [ $((i % 15)) = 0 ] && oa_pull_status
  done
}
sub_lfs_do() {   # ssg_agent (no LFS) clones in the BACKGROUND while the LFS bundles download; its log -> /tmp/ws-sub.log
  local pid=""
  if [ "${INIT_SKIP_SUBMODULES:-0}" != 1 ]; then
    echo "SUBMODULE: $SUB_WHAT in background (log /tmp/ws-sub.log)"
    sub_do >/tmp/ws-sub.log 2>&1 & pid=$!
  fi
  lfs_do; local lrc=$?
  if [ -n "$pid" ]; then
    kill -0 "$pid" 2>/dev/null && echo "SUBMODULE: waiting for ssg_agent ..."
    wait "$pid" || { echo "SUBMODULE: FAILED:"; tail -20 /tmp/ws-sub.log; return 1; }
    echo "SUBMODULE: ssg_agent done ($(grep -c . /tmp/ws-sub.log) log lines; $(grep '^LFS ' /tmp/ws-sub.log | tr '\n' ' '))"
  fi
  return $lrc
}
clone_do() {
  if [ "$ws_state" = empty ]; then rmdir "$WS_DIR" || return 1; fi
  (cd "$(dirname "$WS_DIR")" && GIT_TERMINAL_PROMPT=0 GIT_LFS_SKIP_SMUDGE=1 git clone --progress "$WS_URL" "$(basename "$WS_DIR")") || return 1
  # Q.5: the public OA base (4.2 GB from mcr) is pulled in the background; install.sh stage 9 awaits it.
  # Default: AFTER the LFS fetch, so the two do not split one link (devbox: link-bound, overlap buys nothing and
  # makes the LFS meter read half speed).  OA_PULL_EARLY=1 = start it before LFS (fleet: mcr-bound, overlap wins).
  # install.sh checks first: a base already present with the pinned layers is NOT pulled again
  oa_early && oa_pull_bg
  sub_lfs_do; local r=$?
  oa_early || [ $r != 0 ] || oa_pull_bg
  return $r
}
# OA_PULL_EARLY: 1 = during LFS, 0 = after, auto (default) = during on a cloud PC (hostname CPC-*, ~100 MB/s:
# measured 2026-10-20 the LFS fetch alone does not fill the link), after it elsewhere (laptop: link-bound)
oa_early() {
  case "${OA_PULL_EARLY:-auto}" in 1) return 0;; 0) return 1;; esac
  case "$(hostname 2>/dev/null)" in [Cc][Pp][Cc]-*) return 0;; esac; return 1
}
oa_wrap() { oa_early && oa_pull_bg; "$@"; local r=$?; oa_early || [ $r != 0 ] || oa_pull_bg; return $r; }   # resume paths too
oa_pull_bg() { [ "${INIT_SKIP_LFS:-0}" = 1 ] || (cd "$WS_DIR" && ./install.sh --pull-base) 2>/dev/null | grep '^OA base pull:'; }
# sub_missing = a submodule to (re)check out: "-" never initialized, or "+" checked out at a commit other than the
# superproject's gitlink AND its tree is clean (laptop 2026-10-26: update_do fast-forwarded the superproject to
# ssg_agent c32dc63, the old checkout stayed at c98ae2b -> bench-ready L3 FAIL).  A dirty "+" is left alone (WARN).
sub_missing() {
  [ "${INIT_SKIP_SUBMODULES:-0}" != 1 ] || return 1
  local st p; st="$(git -C "$WS_DIR" submodule status $(sub_paths) 2>/dev/null)"
  for p in $(awk '/^-/ {print $2}' <<<"$st"); do   # update=none (chathook, plan 20) is a pin, never checked out
    [ "$(git -C "$WS_DIR" config -f .gitmodules "submodule.$p.update" 2>/dev/null)" = none ] || return 0
  done
  for p in $(awk '/^\+/ {print $2}' <<<"$st"); do
    [ -z "$(git -C "$WS_DIR/$p" status --porcelain --untracked-files=no 2>/dev/null)" ] && return 0
    echo "SUBMODULE: WARN $p has local edits and differs from its gitlink -- left alone" >&2
  done
  return 1
}
SUB_WHAT="$([ "${INIT_SUBMODULES:-0}" = 1 ] && echo "git submodule update $SUB_ARGS" || echo "git submodule update $SUB_ARGS ssg_agent")"
# UPDATE: an existing clone is fast-forwarded to origin first -- otherwise a re-run resumes the LFS objects of an
# OLD commit (measured 2026-10-19: a devbox clone from before 48b3021 downloaded the retired alserver.tar.gz.XX
# parts instead of the alserver.NN shards).  Local edits ride along (autostash); local commits -> WARN, left alone.
update_do() {
  GIT_TERMINAL_PROMPT=0 git -C "$WS_DIR" fetch --quiet origin || { echo "UPDATE: git fetch failed"; return 1; }
  local up; up="$(git -C "$WS_DIR" rev-parse --abbrev-ref '@{u}' 2>/dev/null)" || { echo "UPDATE: no upstream branch -- left alone"; return 0; }
  local h u; h="$(git -C "$WS_DIR" rev-parse HEAD)"; u="$(git -C "$WS_DIR" rev-parse "$up")"
  [ "$h" = "$u" ] && { echo "UPDATE: at $up ${h:0:7}"; return 0; }
  # local edits (field laptop 2026-11-01: a dirty tree kept an install.sh from before the container-proxy fix, and the
  # hand `git pull` refused too) -> stash, move, re-apply.  If an edit conflicts with origin, ORIGIN WINS (the
  # installer must be the published one) and the edits stay in the stash -- never conflict markers in install.sh.
  # Dirty submodule CONTENT is not an edit of this repo (--ignore-submodules=dirty).
  local g="git -C $WS_DIR" dirty st=0
  dirty="$($g status --porcelain --untracked-files=no --ignore-submodules=dirty | head -5 | tr '\n' ' ')"
  if [ -n "$dirty" ]; then $g stash push -q -m "ws-init UPDATE $(date -u +%FT%TZ)" || { echo "UPDATE: WARN stash failed -- left alone"; return 0; }; st=1; fi
  if ! GIT_LFS_SKIP_SMUDGE=1 $g merge --ff-only --quiet "$up" 2>/dev/null; then
    # diverged (local commits, e.g. a field CLI's integration merge, DESKTOP-7BM977C 11-02): ORIGIN WINS, as for
    # edits, but the local commits are SAVED FIRST -- branch ws-local/<host>-<ts> at HEAD, pushed to origin (user:
    # "field first commit, push not lost work").  No push -> no reset: left alone, as before.
    local b; b="ws-local/$(hostname -s)-$(date -u +%m%d%H%M)"
    if $g branch -q "$b" HEAD && GIT_TERMINAL_PROMPT=0 $g push -q origin "$b" 2>/dev/null \
       && GIT_LFS_SKIP_SMUDGE=1 $g reset -q --hard "$up"; then
      echo "UPDATE: ${h:0:7} had local commits -> saved as origin/$b; now at $up ${u:0:7}"
    else
      [ $st = 1 ] && $g stash pop -q
      echo "UPDATE: WARN ${h:0:7} cannot fast-forward to $up ${u:0:7} and saving local commits as $b failed -- left alone: git -C $WS_DIR status"; return 0
    fi
  fi
  if [ $st = 1 ]; then
    if $g stash apply -q >/dev/null 2>&1; then $g stash drop -q; echo "UPDATE: local edits re-applied: $dirty"
    else $g reset -q --hard HEAD; echo "UPDATE: WARN local edits conflict with $up -- origin kept, edits saved: git -C $WS_DIR stash show -p stash@{0} ($dirty)"; fi
  fi
  echo "UPDATE: ${h:0:7} -> ${u:0:7} ($up)"
}
lfs_missing() {   # LFS files whose content is not in the working tree yet ("-" = pointer only)
  [ "${INIT_SKIP_LFS:-0}" = 1 ] && return 0
  git -C "$WS_DIR" lfs ls-files 2>/dev/null | awk '$2 == "-" {print $3}'
}
behind() {   # the clone is clean and origin has commits it lacks (fetch first; dry-run only reads)
  [ "$APPLY" = 1 ] && GIT_TERMINAL_PROMPT=0 git -C "$WS_DIR" fetch --quiet origin 2>/dev/null
  local up; up="$(git -C "$WS_DIR" rev-parse --abbrev-ref '@{u}' 2>/dev/null)" || return 1
  [ "$(git -C "$WS_DIR" rev-parse HEAD)" != "$(git -C "$WS_DIR" rev-parse "$up")" ]
}
if [ "$ws_state" = clone ]; then
  if behind; then
    resume_do() { update_do || return 1; if sub_missing; then oa_wrap sub_lfs_do; else oa_wrap lfs_do; fi; }
    act CLONE "git fast-forward to origin + $(sub_missing && echo "$SUB_WHAT (resume) + ")git lfs pull" resume_do || finish
  elif sub_missing; then resume_do() { oa_wrap sub_lfs_do; }
    act CLONE "$SUB_WHAT (resume) + git lfs pull" resume_do || finish
  elif [ -n "$(lfs_missing)" ]; then   # measured 2026-10-19: an interrupted pull (91/115) re-ran as CLONE=ok
    act CLONE "git lfs pull (resume: $(lfs_missing | wc -l) LFS files not downloaded yet)" oa_wrap lfs_do || finish
  else say CLONE ok; fi
else act CLONE "cd $(dirname "$WS_DIR") && git clone $WS_URL + $SUB_WHAT + git lfs pull (lfs.concurrenttransfers=$LFS_JOBS, ssg_agent in parallel)" clone_do || finish; fi

# CHATHOOK (plan 28 F.1, owner 2026-12-05 "finish the one-click install"): D.2 on c22 pulled the chathook submodule by
# hand.  .gitmodules keeps it update=none (plan 20: its gitlink is a pin the fleet never checks out), so a plain
# `submodule update` skips it; here it is fetched ONCE with the same GCM helper as the clone, at origin/master (the
# pool workers `git pull` it: the room gate refuses a checkout that is ahead/dirty, so it must track origin/master on a
# branch, not a detached gitlink).  submodule.chathook.ignore=all (.git/config only): the moving checkout never makes
# the superproject "dirty" for UPDATE's stash.  Populated = left alone (the workers keep it current).
chhk_ok() { [ -f "$WS_DIR/chathook/package.json" ] && git -C "$WS_DIR/chathook" rev-parse --abbrev-ref '@{u}' >/dev/null 2>&1; }
chhk_do() {
  GIT_TERMINAL_PROMPT=0 git -C "$WS_DIR" -c submodule.chathook.update=checkout submodule update --init --remote --depth 1 chathook \
    || { echo "CHATHOOK: git submodule update chathook failed ($CHHK_URL)"; return 1; }
  git -C "$WS_DIR/chathook" checkout -q -B master --track origin/master || return 1
  git -C "$WS_DIR" config submodule.chathook.ignore all
  echo "CHATHOOK: $(git -C "$WS_DIR/chathook" log --oneline -1 | cut -c1-60)"
}
if [ "${INIT_SKIP_SUBMODULES:-0}" = 1 ]; then say CHATHOOK "skip (INIT_SKIP_SUBMODULES=1)"
elif chhk_ok; then say CHATHOOK "ok $(git -C "$WS_DIR/chathook" rev-parse --short HEAD) on $(git -C "$WS_DIR/chathook" rev-parse --abbrev-ref '@{u}')"
else act CHATHOOK "git submodule update --init --remote --depth 1 chathook (origin/master, branch master)" chhk_do || finish; fi

# INSTALL
if [ "${INIT_SKIP_INSTALL:-0}" = 1 ]; then say INSTALL "skip (INIT_SKIP_INSTALL=1)"
elif [ "$restart" = 1 ]; then say INSTALL "WOULD $WS_DIR/install.sh after the distro restart (re-run init.sh --apply)"
elif [ "$APPLY" != 1 ]; then say INSTALL "WOULD cd $WS_DIR && ./install.sh"
else
  # SKIP_WIN=1: stage 10's win-* rows (WV2/WEF/SHIM) need install.ps1, which bootstrap.ps1 runs (WIN) only AFTER
  # init.sh is ok -- a fresh box failed INIT on them (DESKTOP-7BM977C 10-30) and never reached WIN.  bootstrap.ps1
  # BENCH re-runs install.sh 10 after WIN with the win-* rows.  INIT_WIN_CHECK=1 keeps them here.
  (cd "$WS_DIR" && WS_CLI=0 SKIP_WIN="$([ "${INIT_WIN_CHECK:-0}" = 1 ] && echo 0 || echo 1)" ./install.sh); rc=$?   # bootstrap.ps1 opens GHCP CLI in its own window afterwards
  if [ $rc = 0 ]; then say INSTALL ok; else bad INSTALL "install.sh rc=$rc (re-run: cd $WS_DIR && ./install.sh)"; fi
fi
finish
