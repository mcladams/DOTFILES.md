# ~/.bashrc.d/zfsutil-tools.bash: ZFS helpers, sourced into interactive shells (bash 5.x).
# Never add 'set -e/-u/-o pipefail' here: it would apply to the interactive shell itself.

# ANSI color codes (not readonly, so re-sourcing ~/.bashrc does not fail)
CLR_RESET=$'\e[0m'
CLR_BOLD=$'\e[1m'
CLR_CYAN=$'\e[36m'
CLR_GREEN=$'\e[32m'
CLR_YELLOW=$'\e[33m'
CLR_RED=$'\e[31m'


log_info()    { printf "${CLR_CYAN}[INFO]${CLR_RESET} %s\n" "$*"; }
log_success() { printf "${CLR_GREEN}[OK]${CLR_RESET} %s\n" "$*"; }
log_warn()    { printf "${CLR_YELLOW}[WARN]${CLR_RESET} %s\n" "$*"; }
log_error()   { printf "${CLR_RED}[ERROR]${CLR_RESET} %s\n" "$*" >&2; }

# ==============================================================================
# GLOBAL UTILITY: Function-Aware Usage and Error Handler
# ==============================================================================

usage() {
    local error_msg="$1"

    # ${FUNCNAME[1]} retrieves the name of the function that CALLED usage()
    # If called from the main script outside a function, it falls back to 'main'
    local caller_name="${FUNCNAME[1]:-main}"

    # Inject the dynamic caller name if the help text is missing
    local help_text="${SCRIPT_USAGE_TEXT:-Usage: $caller_name [options]}"

    if [[ -n "$error_msg" ]]; then
        # Displays the exact function where the validation failed
        echo -e "\033[0;31mError in [$caller_name]: $error_msg\033[0m" >&2
        echo "" >&2
    fi

    echo "$help_text" >&2

    if [[ -n "$error_msg" ]]; then
        return 1
    else
        return 0
    fi
}



################################################################################
# Predicate functions (0 = true, 1 = false)                                    #
################################################################################

_empty_dir ()
# usage: _empty_dir <dir>  (true if dir exists, is readable and has no entries)
{
    [[ -n "${1:-}" ]] || { echo "${FUNCNAME[0]}: missing directory path" >&2; return 2; }
    [[ -d "$1" && -r "$1" ]] || return 1
    # find exits non-zero if 'false' ran on any entry
    find "$1" -mindepth 1 -maxdepth 1 -exec false {} + -quit 2>/dev/null
}

_empty_dirtree ()
# usage: _empty_dirtree <dir>  (true if the tree holds only directories, on dir's own filesystem)
{
    [[ -n "${1:-}" ]] || { echo "${FUNCNAME[0]}: missing directory path" >&2; return 2; }
    [[ -d "$1" && -r "$1" ]] || return 1
    find "$1" -xdev -mindepth 1 ! -type d -exec false {} + -quit 2>/dev/null
}

_mounted_under ()
# usage: _mounted_under <dir>  (true if anything is mounted at or below dir)
{
    [[ -n "${1:-}" ]] || { echo "${FUNCNAME[0]}: missing directory path" >&2; return 2; }
    local dir target
    dir=$(realpath -m -- "$1") || return 2
    while IFS= read -r target; do
        printf -v target '%b' "$target"     # findmnt -r escapes blanks as \x20
        [[ "$target" == "$dir" || "$target" == "$dir"/* ]] && return 0
    done < <(findmnt -rn -o TARGET)
    return 1
}

_dev_mounted ()
# usage: _dev_mounted <dir>  (true if dir is a mountpoint; sets global device_mounted to its source)
{
    [[ -n "${1:-}" ]] || { echo "${FUNCNAME[0]}: missing mountpoint path" >&2; return 2; }
    declare -g device_mounted
    # -f restricts to the top mount
    device_mounted=$(findmnt -n -f -M "$1" -o SOURCE 2>/dev/null)
    [[ -n "$device_mounted" ]]
}

_zfs_prop ()
# usage: _zfs_prop <property> <dataset>  (prints the raw value)
{
    zfs get -H -p -o value "$1" "$2"
}

_zfs_filesystem ()
# usage: _zfs_filesystem <dataset>  (true for filesystems; false for volumes, snapshots, missing)
{
    [[ -n "${1:-}" ]] || { echo "${FUNCNAME[0]}: missing ZFS dataset name" >&2; return 2; }
    zfs list -H -t filesystem -o name "$1" &>/dev/null
}

_mount_legacy ()
{
    [[ -n "${1:-}" ]] || { echo "${FUNCNAME[0]}: missing ZFS dataset name" >&2; return 2; }
    [[ "$(_zfs_prop mountpoint "$1" 2>/dev/null)" == "legacy" ]]
}

_canmount_off ()
{
    [[ -n "${1:-}" ]] || { echo "${FUNCNAME[0]}: missing ZFS dataset name" >&2; return 2; }
    [[ "$(_zfs_prop canmount "$1" 2>/dev/null)" == "off" ]]
}

_overlay_off ()
{
    [[ -n "${1:-}" ]] || { echo "${FUNCNAME[0]}: missing ZFS dataset name" >&2; return 2; }
    [[ "$(_zfs_prop overlay "$1" 2>/dev/null)" == "off" ]]
}



################################################################################
# Generally useful functiions                                                  #
################################################################################

get_first_children ()
# usage: get_first_children <dataset>...  (direct child filesystems and volumes of each dataset)
{
    (( $# )) || { echo "usage: get_first_children <dataset>..." >&2; return 2; }
    local ds out rc=0
    for ds in "$@"; do
        out=$(zfs list -H -o name -d 1 -t filesystem,volume -- "$ds") || { rc=1; continue; }
        grep -vxF -e "$ds" <<<"$out"
    done
    return "$rc"
}

# Audit - boot environments are families of clones from a common parent distro,
# children of a common boot environment should have mountpoint=/ for inheritance
# and canmount=off. Check that properties are inheriting.

get_second_children ()
# usage: get_second_children <dataset>...  (grandchildren of each dataset)
{
    (( $# )) || { echo "usage: get_second_children <dataset>..." >&2; return 2; }
    local -a firsts
    mapfile -t firsts < <(get_first_children "$@") || return
    (( ${#firsts[@]} )) || return 0
    get_first_children "${firsts[@]}"
}

get_bootsets ()
# usage: get_bootsets [-d depth] [pool|dataset...]  (boot environments: canmount=noauto and mountpoint=/, altroot-aware)
# in future will all be {$BOOTPOOL}/BE/{$DISTRO}/{$INSTANCE}
{
    local out name canmount mp pool altroot
    local -A altroots=()
    # Boot environments are always filesystems, so -t filesystem is deliberate here.
    out=$(zfs list -H -r -t filesystem -o name,canmount,mountpoint "$@") || return
    [[ -n "$out" ]] || return 0
    while IFS=$'\t' read -r name canmount mp; do
        [[ "$canmount" == "noauto" ]] || continue
        pool="${name%%/*}"
        if [[ -z "${altroots[$pool]+set}" ]]; then
            altroots[$pool]=$(zpool get -H -o value altroot "$pool") || return
        fi
        altroot="${altroots[$pool]}"
        [[ "$altroot" == "-" ]] && altroot=""
        # With an altroot, zfs reports mountpoint=/ as the altroot itself.
        [[ "$mp" == "${altroot:-/}" ]] && printf '%s\n' "$name"
    done <<<"$out"
    return 0
}

_bootsets ()
# usage: _bootsets [get_bootsets args]  (sets global array 'bootsets')
{
    declare -ga bootsets
    # shellcheck disable=SC2034  # output variable for the caller
    mapfile -t bootsets < <(get_bootsets "$@")
}

_zfs_scope_args ()
# usage: _zfs_scope_args <type_array_name> <rest_array_name> [-t type[,type]] [-r] [-d depth] [--] [dataset...]
{
    local -n __zsa_type="$1" __zsa_rest="$2"
    shift 2
    __zsa_type=(-t all)
    __zsa_rest=()
    while (( $# )); do
        case "$1" in
            -t|-d)
                [[ -n "${2:-}" ]] || { echo "${FUNCNAME[1]}: $1 needs an argument" >&2; return 2; }
                if [[ "$1" == "-t" ]]; then __zsa_type=(-t "$2"); else __zsa_rest+=(-d "$2"); fi
                shift 2 ;;
            -r) __zsa_rest+=(-r); shift ;;
            --) shift; __zsa_rest+=("$@"); break ;;
            -*) echo "${FUNCNAME[1]}: unsupported option '$1' (use -t, -r, -d)" >&2; return 2 ;;
            *)  __zsa_rest+=("$1"); shift ;;
        esac
    done
}

_uniq_zfsuserprops ()
# usage: _uniq_zfsuserprops [-t type[,type]] [-r] [-d depth] [dataset...]  (default -t all; slow if unscoped)
{
    local -a ztype=() zrest=()
    local out
    _zfs_scope_args ztype zrest "$@" || return
    # Only locally set, received or inherited values: user properties never have a default source.
    out=$(zfs get -H -p -o property -s local,received,inherited "${ztype[@]}" all "${zrest[@]}") || return
    [[ -n "$out" ]] || return 0
    grep -F ':' <<<"$out" | sort -u
    return 0
}

zls_userprops ()
# usage: zls_userprops [-t type[,type]] [-r] [-d depth] [dataset...]  (zfs list plus a column per user property)
{
    local -a ztype=() zrest=()
    local props cols="name,used,referenced,usedsnap,overlay,canmount,mounted,mountpoint"
    _zfs_scope_args ztype zrest "$@" || return
    props=$(_uniq_zfsuserprops "${ztype[@]}" "${zrest[@]}") || return
    [[ -n "$props" ]] && cols+=",$(paste -sd, <<<"$props")"
    zfs list "${ztype[@]}" -o "$cols" "${zrest[@]}"
}

clean_mp ()
# usage: clean_mp [-q|--quiet] <directory>  (delete a tree of empty directories, the directory included)
# returns 1 not a directory, 2 something mounted at or below it, 3 contains non-directories
{
    local quiet=0 mp msg="" rc=0
    if [[ "${1:-}" == "-q" || "${1:-}" == "--quiet" ]]; then quiet=1; shift; fi
    mp="${1:-}"
    if [[ -z "$mp" ]]; then
        msg="usage: clean_mp [-q|--quiet] <directory>"; rc=1
    elif [[ ! -d "$mp" ]]; then
        msg="clean_mp: $mp: not a directory"; rc=1
    elif _mounted_under "$mp"; then
        msg="clean_mp: $mp: has a filesystem mounted at or below it"; rc=2
    elif ! _empty_dirtree "$mp"; then
        msg="clean_mp: $mp: contains non-directory items"; rc=3
    fi
    if (( rc )); then
        (( quiet )) || echo "$msg" >&2
        return "$rc"
    fi
    sudo find "$mp" -xdev -depth -type d -empty -delete
}


################################################################################
# Mount zfs datasets for offline access                                        #
################################################################################

_pool_altroot ()
# usage: _pool_altroot <pool>  (prints the pool's altroot, empty if none)
{
    local ar
    ar=$(zpool get -H -o value altroot "$1") || return
    [[ "$ar" == "-" ]] && ar=""
    printf '%s\n' "$ar"
}

_zfsutil_mount ()
# usage: _zfsutil_mount [-n] [-C] [-f] [-O] <dataset> <target>
#   -n dry run, -C create target, -f also mount canmount=off and mountpoint=none,
#   -O if overlay=off and target is not empty, set overlay=on for the mount, then restore it.
# Uses 'mount -o zfsutil', or plain 'mount' for mountpoint=legacy. Returns 3 when skipped by policy.
{
    local OPTIND opt dry=0 create=0 force=0 overlay=0
    while getopts ":nCfO" opt; do
        case "$opt" in
            n) dry=1 ;;
            C) create=1 ;;
            f) force=1 ;;
            O) overlay=1 ;;
            *) echo "usage: ${FUNCNAME[0]} [-n] [-C] [-f] [-O] <dataset> <target>" >&2; return 2 ;;
        esac
    done
    shift $((OPTIND - 1))
    if (( $# != 2 )) || [[ -z "$1" || -z "$2" ]]; then
        echo "usage: ${FUNCNAME[0]} [-n] [-C] [-f] [-O] <dataset> <target>" >&2
        return 2
    fi

    local ds="$1" target="$2" out prop value source canmount="" mp="" ov="" ov_src=""
    _zfs_filesystem "$ds" || { echo "$ds: not a ZFS filesystem" >&2; return 1; }
    out=$(zfs get -H -p -o property,value,source canmount,mountpoint,overlay "$ds") || return 1
    while IFS=$'\t' read -r prop value source; do
        case "$prop" in
            canmount)   canmount="$value" ;;
            mountpoint) mp="$value" ;;
            overlay)    ov="$value"; ov_src="$source" ;;
        esac
    done <<<"$out"

    if (( ! force )); then
        if [[ "$canmount" == "off" ]]; then
            echo "Skipping $ds: canmount=off (use -f)" >&2; return 3
        elif [[ "$mp" == "none" ]]; then
            echo "Skipping $ds: mountpoint=none (use -f)" >&2; return 3
        fi
    fi

    if _dev_mounted "$target" && [[ "$device_mounted" == "$ds" ]]; then
        echo "$ds already mounted at $target"
        return 0
    fi

    local -a cmd=(sudo mount -t zfs)
    [[ "$mp" == "legacy" ]] || cmd+=(-o zfsutil)
    cmd+=(-- "$ds" "$target")

    local set_overlay=0
    if [[ -d "$target" ]] && ! _empty_dir "$target" && [[ "$ov" == "off" ]]; then
        if (( ! overlay )); then
            echo "Not mounting $ds: overlay=off and $target is not empty (use -O, or clean_mp if it holds only empty directories)" >&2
            return 1
        fi
        set_overlay=1
    fi

    if (( dry )); then
        [[ -d "$target" ]] || { (( create )) && printf 'sudo mkdir -p -- %q\n' "$target"; }
        (( set_overlay )) && printf 'sudo zfs set overlay=on %q\n' "$ds"
        printf '%q ' "${cmd[@]}"; echo
        return 0
    fi

    if [[ ! -d "$target" ]]; then
        if (( create )); then
            sudo mkdir -p -- "$target" || return 1
        else
            echo "Not mounting $ds: $target does not exist (use -C)" >&2
            return 1
        fi
    fi

    if (( set_overlay )); then
        sudo zfs set overlay=on "$ds" || return 1
    fi
    local rc=0
    "${cmd[@]}" || rc=1
    if (( set_overlay )); then
        case "$ov_src" in
            local)      sudo zfs set overlay=off "$ds" ;;
            received)   sudo zfs inherit -S overlay "$ds" ;;
            *)          sudo zfs inherit overlay "$ds" ;;
        esac || echo "Warning: could not restore overlay=off on $ds" >&2
    fi
    (( rc == 0 )) && echo "Mounted $ds at $target"
    return "$rc"
}

zm ()
# usage: zm <dataset> <mountpoint>  (mount one filesystem anywhere, creating the directory)
{
    if (( $# != 2 )); then
        echo "usage: zm <dataset> <mountpoint>" >&2
        return 2
    fi
    _zfsutil_mount -C -- "$1" "$2"
}

zfs_mount_tree ()
# usage: zfs_mount_tree [-n] [-r] [-C] [-f] [-O] [-R altroot] <dataset>...
#   Mount filesystems at their own mountpoints, or under altroot like 'zpool import -R'.
#   -r include descendants. Parents mount before children; legacy and none are skipped.
#   -n -C -f -O are passed to _zfsutil_mount.
{
    local OPTIND opt recurse=0 altroot=""
    local -a pass=()
    while getopts ":nrCfOR:" opt; do
        case "$opt" in
            r) recurse=1 ;;
            R) altroot="${OPTARG%/}" ;;
            n|C|f|O) pass+=("-$opt") ;;
            *) echo "usage: zfs_mount_tree [-n] [-r] [-C] [-f] [-O] [-R altroot] <dataset>..." >&2; return 2 ;;
        esac
    done
    shift $((OPTIND - 1))
    (( $# )) || { echo "usage: zfs_mount_tree [-n] [-r] [-C] [-f] [-O] [-R altroot] <dataset>..." >&2; return 2; }
    if [[ -n "$altroot" && "$altroot" != /* ]]; then
        echo "zfs_mount_tree: altroot must be an absolute path" >&2
        return 2
    fi

    local -a list_args=(-H -t filesystem -o name,mountpoint)
    (( recurse )) && list_args+=(-r)
    local out ds mp pool pool_ar target
    local -A altroots=()
    out=$(zfs list "${list_args[@]}" "$@") || return 1

    # Build "target<TAB>dataset" lines, then sort so parents precede children.
    local -a plan=()
    while IFS=$'\t' read -r ds mp; do
        if [[ "$mp" == "legacy" || "$mp" == "none" ]]; then
            echo "Skipping $ds: mountpoint=$mp" >&2
            continue
        fi
        target="$mp"
        if [[ -n "$altroot" ]]; then
            pool="${ds%%/*}"
            [[ -n "${altroots[$pool]+set}" ]] || altroots[$pool]=$(_pool_altroot "$pool") || return 1
            pool_ar="${altroots[$pool]}"
            # zfs reports mountpoints with the pool's own altroot prefixed; strip it first.
            if [[ -n "$pool_ar" ]]; then
                if [[ "$mp" == "$pool_ar" ]]; then mp="/"
                elif [[ "$mp" == "$pool_ar"/* ]]; then mp="${mp#"$pool_ar"}"
                fi
            fi
            target="${altroot}${mp}"
            [[ "$mp" == "/" ]] && target="${altroot:-/}"
        fi
        plan+=("$target"$'\t'"$ds")
    done <<<"$out"
    (( ${#plan[@]} )) || return 0

    local rc=0 r t
    local -a failed=()
    local -A used=()
    while IFS=$'\t' read -r target ds; do
        for t in "${failed[@]}"; do
            if [[ "$target" == "$t" || "$target" == "$t"/* ]]; then
                echo "Skipping $ds: parent mount at $t failed" >&2
                continue 2
            fi
        done
        if [[ -n "${used[$target]+set}" ]]; then
            echo "Skipping $ds: $target already used by ${used[$target]} in this run" >&2
            continue
        fi
        _zfsutil_mount "${pass[@]}" -- "$ds" "$target"
        r=$?
        if (( r == 0 )); then
            used[$target]="$ds"
        elif (( r != 3 )); then
            rc=1
            failed+=("$target")
        fi
    done < <(printf '%s\n' "${plan[@]}" | LC_ALL=C sort -t $'\t' -k1,1)
    return "$rc"
}

zunmount ()
# usage: zunmount [-c] <dataset|mountpoint>...  (unmounts every mount of each, submounts first; -c rmdir emptied mountpoints)
# Anything mounted below the target (including non-ZFS mounts) is unmounted too. Refuses '/'.
{
    local OPTIND opt clean=0
    while getopts ":c" opt; do
        case "$opt" in
            c) clean=1 ;;
            *) echo "usage: zunmount [-c] <dataset|mountpoint>..." >&2; return 2 ;;
        esac
    done
    shift $((OPTIND - 1))
    (( $# )) || { echo "usage: zunmount [-c] <dataset|mountpoint>..." >&2; return 2; }

    local arg t top found rc=0 answer
    local -a tops=() all=() order=() failed=()
    local -A seen=()
    for arg in "$@"; do
        found=0
        while IFS= read -r t; do
            [[ -n "$t" ]] || continue
            printf -v t '%b' "$t"           # findmnt -r escapes blanks as \x20
            found=1
            if [[ "$t" == "/" ]]; then
                echo "zunmount: refusing to unmount '/' (from $arg)" >&2
                rc=1; continue
            fi
            [[ -n "${seen[$t]+set}" ]] || { seen[$t]=1; tops+=("$t"); }
        done < <(findmnt -rn -o TARGET -S "$arg" 2>/dev/null; [[ -d "$arg" ]] && findmnt -rn -o TARGET -M "$arg" 2>/dev/null)
        (( found )) || { echo "zunmount: $arg: not mounted" >&2; rc=1; }
    done
    (( ${#tops[@]} )) || return "$rc"

    # Every mount at or below a top, stacked mounts included, deepest path first.
    while IFS= read -r t; do
        printf -v t '%b' "$t"
        for top in "${tops[@]}"; do
            if [[ "$t" == "$top" || "$t" == "$top"/* ]]; then all+=("$t"); break; fi
        done
    done < <(findmnt -rn -o TARGET)
    mapfile -t order < <(printf '%s\n' "${all[@]}" | LC_ALL=C sort -r)

    for t in "${order[@]}"; do
        if sudo umount -- "$t"; then
            if (( clean )) && ! _dev_mounted "$t" && _empty_dir "$t"; then
                sudo rmdir -- "$t"
            fi
        else
            failed+=("$t")
        fi
    done
    (( ${#failed[@]} )) || return "$rc"

    printf 'zunmount: failed to unmount:\n' >&2
    printf '  %s\n' "${failed[@]}" >&2
    if [[ -t 0 ]]; then
        read -r -n 1 -p "Lazy unmount (umount -l) the remaining targets? [y/N] " answer
        echo
        if [[ "$answer" == [Yy] ]]; then
            failed=()
            for t in "${order[@]}"; do
                _dev_mounted "$t" || continue
                sudo umount -l -- "$t" || failed+=("$t")
            done
            (( ${#failed[@]} )) || return "$rc"
        fi
    fi
    return 1
}


zfs_BE_automount ()
# usage: zfs_BE_automount [-n] [-f] [-O] [-B basedir] [pool|dataset...]
#   Mount each boot environment tree at <basedir>/<dataset name> (default /mnt/be).
{
    local OPTIND opt base="/mnt/be"
    local -a pass=()
    while getopts ":nfOB:" opt; do
        case "$opt" in
            B) base="${OPTARG%/}" ;;
            n|f|O) pass+=("-$opt") ;;
            *) echo "usage: zfs_BE_automount [-n] [-f] [-O] [-B basedir] [pool|dataset...]" >&2; return 2 ;;
        esac
    done
    shift $((OPTIND - 1))
    [[ "$base" == /* ]] || { echo "zfs_BE_automount: basedir must be an absolute path" >&2; return 2; }

    local out be rc=0
    out=$(get_bootsets "$@") || return 1
    [[ -n "$out" ]] || { echo "No boot environments found" >&2; return 1; }
    while IFS= read -r be; do
        echo "Mounting boot environment $be at $base/$be"
        zfs_mount_tree "${pass[@]}" -r -C -R "$base/$be" "$be" || rc=1
    done <<<"$out"
    return "$rc"
}



################################################################################
# Check mounted zfs datasets for inconsistencies                               #
################################################################################

zcheck_canmountoff ()
# usage: zcheck_canmountoff [-r] [-d depth] [dataset...]  (list mounted canmount=off filesystems, offer to unmount)
{
    local out ds canmount mounted overlay t answer
    local -a rows=() hits=()
    # canmount only exists on filesystems, so -t filesystem is deliberate here.
    out=$(zfs list -H -t filesystem -o name,canmount,mounted,overlay "$@") || return 1
    while IFS=$'\t' read -r ds canmount mounted overlay; do
        [[ "$canmount" == "off" && "$mounted" == "yes" ]] || continue
        hits+=("$ds")
        while IFS= read -r t; do
            printf -v t '%b' "$t"
            rows+=("$ds"$'\t'"$t"$'\t'"$overlay")
        done < <(findmnt -rn -o TARGET -S "$ds")
    done <<<"$out"

    if (( ! ${#hits[@]} )); then
        echo "No mounted ZFS datasets with canmount=off."
        return 0
    fi
    { printf 'NAME\tMOUNTED_AT\tOVERLAY\n'; printf '%s\n' "${rows[@]}"; } | column -t -s $'\t'
    [[ -t 0 ]] || return 0
    read -r -p "Unmount these datasets? [y/N] " answer
    [[ "$answer" == [Yy] ]] || return 0
    zunmount "${hits[@]}"
}


check_dupedmounts ()
# usage: check_dupedmounts [mountpoint...]  (find stacked mounts, offer to remove all but the first; default: all)
# An autofs mount with one mount on top (e.g. binfmt_misc) is normal and is not reported.
{
    local t fstype n answer count found=0 rc=0
    local -A num=() first_fs=() want=()
    local -a order=()
    for t in "$@"; do want[$(realpath -m -- "$t")]=1; done
    while IFS=" " read -r t _ fstype; do
        printf -v t '%b' "$t"
        (( $# )) && [[ -z "${want[$t]+set}" ]] && continue
        if [[ -z "${num[$t]+set}" ]]; then
            order+=("$t"); num[$t]=0; first_fs[$t]="$fstype"
        fi
        num[$t]=$(( num[$t] + 1 ))
    done < <(findmnt -rn -o TARGET,SOURCE,FSTYPE)

    for t in "${order[@]}"; do
        n="${num[$t]}"
        (( n > 1 )) || continue
        [[ "${first_fs[$t]}" == "autofs" && n -eq 2 ]] && continue
        found=1
        printf '\nDuplicate mountpoint: %s (%d instances)\n' "$t" "$n"
        findmnt -M "$t" -o SOURCE,FSTYPE,OPTIONS
        [[ -t 0 ]] || continue
        read -r -n 1 -p "Remove all but the first mounted instance above? [y/N] " answer
        echo
        [[ "$answer" == [Yy] ]] || continue
        # Each umount removes the topmost instance, leaving the first one.
        for (( count = 1; count < n; count++ )); do
            sudo umount -- "$t" || { rc=1; break; }
        done
    done
    (( found )) || echo "No duplicate mountpoints found."
    return "$rc"
}
