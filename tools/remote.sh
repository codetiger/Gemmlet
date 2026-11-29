#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
#
# Run long jobs (ORFS flows, Yosys, power runs) on a second machine over SSH.
# The remote checkout sits at the same path relative to $HOME, and so does ORFS
# (~/Development/OpenROAD-flow-scripts), so flow/ppa.py runs there unchanged.
#
#   tools/remote.sh push                  copy the working tree (uncommitted changes too, no build/)
#   tools/remote.sh run NAME CMD...       start CMD in the remote checkout, detached; log in build/remote/NAME.log
#   tools/remote.sh wait NAME             block until NAME exits, then print the end of its log
#   tools/remote.sh status                running and finished jobs, last log line of each
#   tools/remote.sh log NAME [LINES]      tail of a job's log
#   tools/remote.sh pull PATH...          copy repo-relative paths back (e.g. build/orfs_native/sky130hd/t8_cpa)
#   tools/remote.sh sh CMD...             run CMD in the remote checkout, in the foreground
#
# Host: $GML_REMOTE, else `git config gml.remote` (set once: git config --local gml.remote <ssh-host>).
# Needs key login without a prompt (BatchMode), since jobs are started from scripts.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOST="${GML_REMOTE:-$(GIT_CONFIG_GLOBAL=/dev/null git -C "$ROOT" config --get gml.remote || true)}"
[ -n "$HOST" ] || { echo "[remote] no host: set GML_REMOTE or git config --local gml.remote <host>" >&2; exit 2; }
case "$ROOT" in "$HOME"/*) REL="${ROOT#"$HOME"/}" ;; *) echo "[remote] checkout must be under \$HOME" >&2; exit 2 ;; esac
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15 "$HOST")
# Remote shells are non-login: put the checkout's .venv (if any) and Homebrew (gmake, verilator)
# first on PATH, and the YosysHQ OSS CAD Suite (yosys, sby, yices; ~/tools/oss-cad-suite) last, so
# it only adds the tools Homebrew does not provide.
PRE="cd ~/$(printf %q "$REL") || exit 1; export PATH=\$PWD/.venv/bin:/opt/homebrew/bin:/opt/homebrew/sbin:\$PATH:\$HOME/tools/oss-cad-suite/bin"

name_ok() { [[ "${1:-}" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "[remote] job name must match [A-Za-z0-9._-]+" >&2; exit 2; }; }

cmd="${1:-}"; shift || true
case "$cmd" in
  push)
    "${SSH[@]}" "mkdir -p ~/$(printf %q "$REL")"
    # Mirror tracked and untracked sources, skipping what .gitignore ignores (build outputs,
    # caches), except private/ (the author's notes and studies). macOS's openrsync does not
    # protect files matched by a merged .gitignore from --delete, so the remote's own state
    # (results, the Python environment, study work directories) is protected explicitly. The 3D
    # layout bundles are untracked but still copied, and a remote copy is never deleted.
    rsync -a --delete \
      --filter='P /build/' --filter='P /.venv/' --filter='P /private/studies/*/work/' \
      --exclude='.DS_Store' --exclude='/private/studies/*/work/' \
      --include='/private/' --include='/private/**' \
      --filter='P /ui/data/chip_*.js' --filter='P /ui/data/detail_*.js' \
      --include='/ui/data/chip_*.js' --include='/ui/data/detail_*.js' \
      --filter=':- .gitignore' \
      "$ROOT/" "$HOST:$REL/"
    echo "[remote] pushed $ROOT to $HOST:~/$REL"
    ;;
  run)
    name="${1:-}"; name_ok "$name"; shift
    [ $# -gt 0 ] || { echo "usage: remote.sh run NAME CMD..." >&2; exit 2; }
    job="$*; echo \"[remote] exit \$? at \$(date '+%F %T')\""
    "${SSH[@]}" "$PRE; mkdir -p build/remote
      if [ -f build/remote/$name.pid ] && kill -0 \$(cat build/remote/$name.pid) 2>/dev/null; then
        echo '[remote] $name is already running' >&2; exit 1; fi
      nohup caffeinate -is /bin/zsh -c $(printf %q "$job") > build/remote/$name.log 2>&1 < /dev/null &
      echo \$! > build/remote/$name.pid; echo \"[remote] $name started on $HOST (pid \$!)\""
    ;;
  wait)
    name="${1:-}"; name_ok "$name"
    "${SSH[@]}" "$PRE; while kill -0 \$(cat build/remote/$name.pid) 2>/dev/null; do sleep 30; done; tail -n 5 build/remote/$name.log"
    ;;
  status)
    "${SSH[@]}" "$PRE; for p in build/remote/*.pid; do [ -e \"\$p\" ] || { echo '[remote] no jobs'; break; }
      n=\$(basename \"\$p\" .pid); if kill -0 \$(cat \"\$p\") 2>/dev/null; then s=running; else s=done; fi
      printf '%-24s %-8s %s\n' \"\$n\" \"\$s\" \"\$(tail -n 1 build/remote/\$n.log 2>/dev/null | cut -c1-120)\"; done"
    ;;
  log)
    name="${1:-}"; name_ok "$name"
    "${SSH[@]}" "$PRE; tail -n ${2:-40} build/remote/$name.log"
    ;;
  pull)
    [ $# -gt 0 ] || { echo "usage: remote.sh pull PATH..." >&2; exit 2; }
    for p in "$@"; do
      p="${p%/}"
      case "$p" in /*|*..*) echo "[remote] $p: use a repo-relative path" >&2; exit 2 ;; esac
      mkdir -p "$ROOT/$(dirname "$p")"
      rsync -a "$HOST:$REL/$p" "$ROOT/$(dirname "$p")/"
      echo "[remote] pulled $p"
    done
    ;;
  sh)
    "${SSH[@]}" "$PRE; $*"
    ;;
  *)
    sed -n '5,17p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    [ -z "$cmd" ] || exit 2
    ;;
esac
