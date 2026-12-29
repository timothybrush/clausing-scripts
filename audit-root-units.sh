#!/bin/bash
# audit-root-units: list paths used by root-run systemd services that a non-root
# account can write to (the path itself or a parent directory). Read-only.
#
# Version: 1.1.0
# Date:    2026-12-29
#
# Output includes expected data dirs and sockets; review each hit.
# Not checked: files that scripts load themselves (source, imports), cron,
# ACLs, template (@) units.
#
# Usage: sudo audit-root-units [mount-point]
#
# With a mount-point, audit the mounted disk image there instead of the running
# system. Mount the image's other filesystems (/usr, /var, /home, ...) beneath
# it first: paths that are missing are skipped. Nothing from the image is run,
# and its symlinks are followed within the image. /run and any tmpfs in the
# image's fstab existed only in memory on the source system, so paths there are
# reported as not checked, and units generated there are not seen.
#
VERSION=1.1.0
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

usage() { echo "usage: ${0##*/} [-h] [-V] [mount-point]"; }
case $1 in
  -h|--help)    usage; exit 0 ;;
  -V|--version) echo "${0##*/} $VERSION"; exit 0 ;;
  -*)           usage >&2; exit 2 ;;
esac
(( $# <= 1 )) || { usage >&2; exit 2; }

ROOT=               # empty: audit the running system
VOLATILE=(/run)     # image mode only: not present in a disk image
UNIT_DIRS=(/etc/systemd/system.control /etc/systemd/system /etc/systemd/system.attached
           /usr/local/lib/systemd/system /usr/lib/systemd/system /lib/systemd/system)
if (( $# )); then
  [[ -n $1 && -d $1 ]] || { echo "error: not a directory: $1" >&2; exit 1; }
  ROOT=$(realpath "$1")
  ROOT=${ROOT%/}    # "/" means the running system
fi

(( EUID == 0 )) || echo "warning: not root, results may be incomplete" >&2

# follow every symlink in an image path without leaving $ROOT
resolve() {
  local rest=${1#/} res='' c t n=0
  while [[ -n $rest ]]; do
    c=${rest%%/*}
    if [[ $rest == */* ]]; then rest=${rest#*/}; else rest=; fi
    case $c in
      ''|.) continue ;;
      ..)   res=${res%/*}; continue ;;
    esac
    if [[ -L $ROOT$res/$c ]]; then
      (( ++n > 40 )) && return 1    # symlink loop
      t=$(readlink "$ROOT$res/$c")
      [[ $t == /* ]] && res=
      rest=$t${rest:+/$rest}
    else
      res+=/$c
    fi
  done
  printf '%s\n' "${res:-/}"
}

volatile() {
  local v
  [[ -n $ROOT ]] || return 1
  for v in "${VOLATILE[@]}"; do
    [[ $1 == "$v" || $1 == "$v"/* ]] && return 0
  done
  return 1
}

# print User=, then DynamicUser= (yes/no), then text containing the unit's paths
unit_info() {
  if [[ -z $ROOT ]]; then
    systemctl show "$1" -p User --value
    systemctl show "$1" -p DynamicUser --value
    systemctl show "$1" -p FragmentPath -p DropInPaths -p EnvironmentFiles -p Environment \
        -p WorkingDirectory -p ExecCondition -p ExecStartPre -p ExecStart -p ExecStartPost \
        -p ExecReload -p ExecStop -p ExecStopPost
    return
  fi
  # "systemctl show" needs a running manager, so read the image's unit files
  local name=$1 d f r base dir files=() real=()
  local -A dropin=()
  for d in "${UNIT_DIRS[@]}"; do
    f=$(resolve "$d")/$name
    [[ -e $ROOT$f || -L $ROOT$f ]] || continue
    r=$(resolve "$f") || return 1
    [[ $r == /dev/null ]] && return 2          # masked
    [[ -f $ROOT$r ]] || return 1
    files+=("$d/$name"); real+=("$ROOT$r")
    [[ $r == *.service ]] && name=${r##*/}     # an alias takes its target's drop-ins
    break
  done
  (( ${#files[@]} )) || return 1

  # drop-ins: for each file name the most specific, then highest priority, wins
  local dirs=("$name.d") stem=${name%.service}
  while [[ $stem == *-* ]]; do
    stem=${stem%-*}
    dirs+=("$stem-.service.d")
  done
  dirs+=(service.d)
  for dir in "${dirs[@]}"; do
    for d in "${UNIT_DIRS[@]}"; do
      r=$(resolve "$d/$dir") || continue
      for f in "$ROOT$r"/*.conf; do
        base=${f##*/}
        [[ -e $f || -L $f ]] && [[ -z ${dropin[$base]} ]] && dropin[$base]=$d/$dir/$base
      done
    done
  done
  while read -r base; do
    [[ -n $base ]] || continue
    r=$(resolve "${dropin[$base]}") && [[ -f $ROOT$r ]] || continue
    files+=("${dropin[$base]}"); real+=("$ROOT$r")
  done < <(printf '%s\n' "${!dropin[@]}" | LC_ALL=C sort)

  awk '
    function trim(s) { gsub(/^[ \t]+|[ \t\r]+$/, "", s); return s }
    FNR == 1 { section = buf = "" }
    /^[ \t]*[#;]/ { next }
    { line = buf trim($0); buf = "" }
    line ~ /\\$/ { sub(/\\$/, " ", line); buf = line; next }
    line ~ /^\[/ { section = line; next }
    section == "[Service]" && (i = index(line, "=")) {
      k = trim(substr(line, 1, i - 1)); v = trim(substr(line, i + 1))
      if (k ~ /^(User|DynamicUser|WorkingDirectory)$/) val[k] = v
      else if (k ~ /^(Environment|EnvironmentFile|Exec(Condition|StartPre|Start|StartPost|Reload|Stop|StopPost))$/)
        val[k] = (v == "") ? "" : val[k] " " v    # empty assignment resets
    }
    END {
      print val["User"]
      print (tolower(val["DynamicUser"]) ~ /^(1|yes|true|on)$/) ? "yes" : "no"
      delete val["User"]; delete val["DynamicUser"]
      for (k in val) print k "=" val[k]
    }' "${real[@]}"
  printf '%s\n' "${files[@]}"
}

# user:group of an image file, named from the image's own passwd and group
owner() {
  local db id name out=()
  for db in passwd:"$1" group:"$2"; do
    id=${db#*:}
    db=$(resolve "/etc/${db%:*}")
    name=
    [[ -f $ROOT$db ]] && name=$(awk -F: -v id="$id" '$3 == id { print $1; exit }' "$ROOT$db")
    out+=("${name:-$id}")
  done
  echo "${out[0]}:${out[1]}"
}

if [[ -n $ROOT ]]; then
  units=$(systemctl --root="$ROOT" list-unit-files --type=service --no-legend) || exit 1
  [[ -n $units ]] || { echo "error: no systemd service units found under $ROOT" >&2; exit 1; }
  fstab=$(resolve /etc/fstab)
  [[ -f $ROOT$fstab ]] &&
    mapfile -t -O 1 VOLATILE < <(awk '$1 !~ /^#/ && ($3 == "tmpfs" || $3 == "ramfs") { print $2 }' "$ROOT$fstab")
else
  units=$(systemctl list-unit-files --type=service --no-legend)
fi

awk '{print $1}' <<<"$units" | grep -v '@\.' |
while read -r u; do
  info=$(unit_info "$u") || {
    (( $? == 2 )) || echo "warning: could not read $u, not checked" >&2
    continue
  }
  { read -r user; read -r dynamic; paths=$(cat); } <<<"$info"
  [[ -z $user || $user == root || $user == 0 ]] || continue
  [[ $dynamic == yes ]] && continue
  grep -oE '/[^ ;:"=()]+' <<<"$paths" | sort -u |
  while read -r p; do
    if [[ -n $ROOT ]]; then
      r=$(resolve "$p") || continue
    else
      [[ -e $p ]] || continue
      r=$(realpath "$p")
    fi
    [[ $r == /dev/* || $r == /proc/* || $r == /sys/* ]] && continue
    if volatile "$r"; then
      echo "$u  uses $p  -> not checked: $r was in memory on the source system"
    elif [[ ! -e $ROOT$r ]]; then
      continue
    fi
    # check the path as written and its symlink target, plus every parent directory
    for q in "$p" "$r"; do
      while [[ $q != / && -n $q ]]; do
        loc=$q
        if [[ -n $ROOT ]]; then
          # the kernel would follow absolute symlinks into this system
          d=$(resolve "${q%/*}") && loc=${d%/}/${q##*/} || loc=
        fi
        if [[ -n $loc ]] && ! volatile "$loc" &&
           read -r uid gid mode type < <(stat -c '%u %g %a %F' "$ROOT$loc" 2>/dev/null); then
          m=$((8#$mode))
          if [[ $type != "symbolic link" ]] && { (( uid != 0 )) ||
               { (( (m & 8#1000) == 0 )) && (( (m & 2) || ((m & 16) && gid != 0) )); }; }; then
            if [[ -n $ROOT ]]; then who=$(owner "$uid" "$gid"); else who=$(stat -c '%U:%G' "$loc"); fi
            echo "$u  uses $p  -> writable: $q ($who $mode)"
          fi
        fi
        q=${q%/*}
      done
    done
  done
done |
if [[ -n $ROOT ]]; then tr -c '[:print:]\n' '?' | sort -u; else sort -u; fi  # image text is untrusted
