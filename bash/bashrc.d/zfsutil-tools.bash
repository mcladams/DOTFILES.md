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
# Environmental variables default values                                       #
################################################################################

# Remember "0" = true
REMOVE_EMPTY_DIRS="0" #true: check mountpoint for empty directories & remove
FORCE_MOUNT="1" #false
OVERLAY_MOUNT="0" #true

# Not implemented yet
#CHECK_MOUNT_USED="1" #false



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
# Environmental variables default values                                       #
################################################################################

# Remember "0" = true
REMOVE_EMPTY_DIRS="0" #true: check mountpoint for empty directories & remove
FORCE_MOUNT="1" #false
OVERLAY_MOUNT="0" #true

# Not implemented yet
#CHECK_MOUNT_USED="1" #false


################################################################################
# Mount zfs datasets for offline access                                        #
################################################################################

_zfsutil_mount ()
# normally when using zfsutil we want to respect canmount=off, overlay=off mountpoint=none, mountpoint=legacy.
# Additionally we clean emtpy directories/mountpoints
# no special action requireed to mount canmount=off dataset with zfsutil
# zfsutil will error if overlay=on and mountpoint directory not empty
# if we call this utility function as part of a recursive function we don't want it to fail?
{
    local ds="$1" mp="$2"
    ! _zfs_filesystem $ds && usage "Not mounting $ds: Not a zfs filesystem" && return 1
    [ $MOUNT_OVERLAY ] && _overlay_off $ds && sudo zfs set overlay=on $ds && local overlay_changed="yes"
    [ $REMOVE_EMPTY_DIRS ] && clean_mp "$mp" &>/dev/null
    # clean_mp returns 1 - not a dir; 2 - device mounted at dir; 3 - dir contains not dir items (not empty)
    [[ $? -eq 2 || $? -eq 3 ]] && _overlay_off $ds && echo "Not mounting $ds: $mp is not empty and overlay off, override with MOUNT_OVERLAY"
    mp_zfsset= $(zfs list -Ho mountpoint $ds)
    [[ $mp_zfsset == legacy ]] && local legacy_mount="yes" && MOUNTZFS="sudo mount -t zfs -o legacy" || MOUNTZFS="sudo mount -t zfs -o zfsutil"
    [[ $mp_zfsset == none ]] && [[ -z $FORCE_MOUNT_NONE ]] && "Not mounting $ds: mountpoint=none, override with FORCE_MOUNT" && return 1
    _canmount_off $ds && [[ -z $FORCE_CANMOUNT_OFF ]] && "Not mounting $ds: overlay off and $mp not empty. Override with FORCE_MOUNT" && return 1

    # do the mount finally                                                                                                                                 nnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnn,            ,n                                                                                                                          
    sudo mkdir -p "$mp"
    eval $MOUNTZFS && ( [[ -n $legacy_mount ]] && echo "Legacy mounted $ds at $mp" || "Zfsutil mounted $ds at $mp" ) || echo "A mount error occured"

    # reset overlay property if it was changed
    [[  -z $overlay_changed ]] && sudo set overlay=off $ds
}

alias zum='_zfsutil_mount'

zunmount() {
    local arg mountpoint
    local failed=()

    for arg in "$@"; do
        # Extract all current mounts for the target dataset or path in reverse order
        while read -r mountpoint; do
            if sudo umount "$mountpoint" 2>/dev/null; then
                sudo rmdir -p --ignore-fail-on-non-empty "$mountpoint" 2>/dev/null || true
            else
                failed+=("$mountpoint")
            fi
        done < <(awk -v target="$arg" '$1 == target || $2 == target { print $2 }' /proc/mounts | tac)
    done

    if [[ ${#failed[@]} -gt 0 ]]; then
        echo -e "\nThe following mount targets failed to unmount cleanly:"
        printf '  %s\n' "${failed[@]}"
        read -r -n 1 -p "Execute lazy unmount (umount -l) on remaining targets? [y/N] " answer
        echo
        if [[ "$answer" =~ ^[Yy]$ ]]; then
            for mountpoint in "${failed[@]}"; do
                sudo umount -l "$mountpoint" && \
                sudo rmdir -p --ignore-fail-on-non-empty "$mountpoint" 2>/dev/null || true
            done
        fi
    fi
}


zmount_recurse ()
# Mount dataset and children recursively to given utility mountpoint
{
    local dataset="$1" util_mp="$2"
    local mount_source set_mp child_ds child_setmp

    mount_source=$(zfs get -rH -o source -t filesystem mountpoint -r "$dataset" | tail -n +2 | awk '{ print $1 }' | uniq)
    if [[ "$mount_source" != "inherited" && -n "$mount_source" ]]; then
        echo "Error: child datasets must have mountpoint inheritance"
        return 1
    fi

    set_mp=$(zfs list -Ho mountpoint "$dataset")
    for child_ds in $(zfs list -Ho name -r "$dataset"); do
        child_setmp=$(zfs list -Ho mountpoint "$child_ds")
        _zfsutil_mount "$child_ds" "${util_mp}${child_setmp#$set_mp}"
    done
}

zfs_BE_automount ()
# Automount full ZFS boot environments ets recursively to determined automatic mountpoints
{
    local bootenvs auto_mp
    bootenvs= $(get_getbootsets "$@")
    for be in $bootenvs; do
        auto_mp=$(systemd-escape "$be")
        echo -e "Mounting zfs filesystem tree for $be at $auto_mp... "
        zmount_recurse "$be" "$auto_mp" && echo "Done" || echo "An error occured"
    done
}



################################################################################
# Check mounted zfs datasets for inconsistencies                               #
################################################################################

zcheck_canmountoff() {
    local tmp_file
    tmp_file=$(mktemp /tmp/canmountoff.XXXXXX) || return 1
    trap 'rm -f "$tmp_file"' RETURN

    # Batch read active mounts with canmount property in a single pass
    while IFS=$'\t' read -r ds mp canmount overlay; do
        if [[ "$canmount" == "off" ]]; then
            printf "%s\t%s\t%s\t%s\n" "$ds" "$mp" "$overlay" "$canmount" >> "$tmp_file"
        fi
    done < <(
        join -t $'\t' -1 1 -2 1 \
            <(zfs mount | sort -k1,1) \
            <(zfs list -Ho name,canmount,overlay -t filesystem | sort -k1,1)
    )

    if [[ ! -s "$tmp_file" ]]; then
        echo "No mounted ZFS datasets with canmount=off."
        return 0
    fi

    column -t -N "NAME,ACTUAL_MOUNT,OVERLAY,CANMOUNT" "$tmp_file"
    read -r -p "Attempt to unmount these datasets? [y/N] " reply
    if [[ "$reply" =~ ^[Yy]$ ]]; then
        while IFS=$'\t' read -r ds mp _; do
            echo "Unmounting: $ds from $mp"
            sudo zfs unmount "$ds" 2>/dev/null || sudo umount -l "$mp"
        done < "$tmp_file"
    fi
}


check_dupedmounts() {
    local numdupes dupedmount sets=0
    local target_list

    target_list=$(awk '{ print $2 }' /proc/mounts | sort | uniq -c -d)
    [[ -z "$target_list" ]] && { echo "No duplicate mountpoints found."; return 0; }

    while read -r numdupes dupedmount; do
        (( sets++ ))
        echo -e "\nDuplicate mountpoint: $dupedmount ($numdupes instances)"
        grep " $dupedmount " /proc/mounts

        read -r -n 1 -p "Remove all but the first mounted instance above? [y/N] " answer </dev/tty
        echo
        if [[ "$answer" =~ ^[Yy]$ ]]; then
            # Unmount from topmost down, leaving the baseline mount intact
            for (( count=1; count<numdupes; count++ )); do
                sudo umount "$dupedmount" || break
            done
        fi
    done <<< "$target_list"
}

