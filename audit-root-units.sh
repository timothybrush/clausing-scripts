#!/bin/bash
# audit-root-units: list paths used by root-run systemd services that a non-root
# account can write to (the path itself or a parent directory). Read-only.
#
# Output includes expected data dirs and sockets; review each hit.
# Not checked: files that scripts load themselves (source, imports), cron,
# ACLs, template (@) units.
#
# Usage: sudo audit-root-units
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
(( EUID == 0 )) || echo "warning: not root, results may be incomplete" >&2

systemctl list-unit-files --type=service --no-legend | awk '{print $1}' | grep -v '@\.' |
while read -r u; do
  user=$(systemctl show "$u" -p User --value)
  [[ -z $user || $user == root || $user == 0 ]] || continue
  [[ $(systemctl show "$u" -p DynamicUser --value) == yes ]] && continue
  systemctl show "$u" -p FragmentPath -p DropInPaths -p EnvironmentFiles -p Environment \
      -p WorkingDirectory -p ExecCondition -p ExecStartPre -p ExecStart -p ExecStartPost \
      -p ExecReload -p ExecStop -p ExecStopPost |
    grep -oE '/[^ ;:"=()]+' | sort -u |
  while read -r p; do
    [[ -e $p ]] || continue
    r=$(realpath "$p")
    [[ $r == /dev/* || $r == /proc/* || $r == /sys/* ]] && continue
    # check the path as written and its symlink target, plus every parent directory
    for q in "$p" "$r"; do
      while [[ $q != / && -n $q ]]; do
        read -r uid gid mode type < <(stat -c '%u %g %a %F' "$q")
        m=$((8#$mode))
        if [[ $type != "symbolic link" ]] && { (( uid != 0 )) ||
             { (( (m & 8#1000) == 0 )) && (( (m & 2) || ((m & 16) && gid != 0) )); }; }; then
          echo "$u  uses $p  -> writable: $q ($(stat -c '%U:%G %a' "$q"))"
        fi
        q=${q%/*}
      done
    done
  done
done | sort -u
