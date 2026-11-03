#!/usr/bin/env bash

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
{
0    local target="${1:?Error: missing directory path}"
    [[ -d "$target" && -r "$target" ]] || return 1
    # Returns 0 if empty, 1 if populated (no command substitution subshell needed)
    find "$target" -mindepth 1 -maxdepth 1 -exec false {} + -quit 2>/dev/null
}

_empty_dirtree ()
{
    local target="${1:?Error: missing directory path}"
    [[ -d "$target" && -r "$target" ]] || return 1
    # Returns 0 if tree contains only directories, 1 if any non-directory exists
    find "$target" -mindepth 1 ! -type d -exec false {} + -quit 2>/dev/null
}

_dev_mounted ()
{
    local target="${1:?Error: missing mountpoint path}"
    # Declare global output variable explicitly; -f restricts to top mount
    declare -g device_mounted
    device_mounted=$(findmnt -n -f -M "$target" -o SOURCE 2>/dev/null)
    [[ -n "$device_mounted" ]]
}

_zfs_filesystem ()
{
    local dataset="${1:?Error: missing ZFS dataset name}"
    # Restricted strictly to ZFS filesystems (excludes zvols and snapshots)
    zfs list -H -t filesystem -o name "$dataset" &>/dev/null
}

_mount_legacy ()
{
    local dataset="${1:?Error: missing ZFS dataset name}"
    [[ "$(zfs get -H -o value mountpoint "$dataset" 2>/dev/null)" == "legacy" ]]
}

_canmount_off ()
{
    local dataset="${1:?Error: missing ZFS dataset name}"
    [[ "$(zfs get -H -o value canmount "$dataset" 2>/dev/null)" == "off" ]]
}

_overlay_off ()
{
    local dataset="${1:?Error: missing ZFS dataset name}"
    [[ "$(zfs get -H -o value overlay "$dataset" 2>/dev/null)" == "off" ]]
}



################################################################################
# Generally useful functiions                                                  #
################################################################################

get_first_children ()
{
    zfs list -Ho name -d 1  $1 | awk -v parent=$1 '$1 != parent'
}

# Audit - first children of Boot Environment should have mountpoint=/
#   for inheritence and canmount=off. Chechk that properties are inheriting

get_second_children ()
{
    for first_child in $(get_first_children $1)
    do
        get_first_children $first_child
    done
}

get_bootsets ()
# these have mountpoint / and canmount=noautok, returns a linebreak separated list
# in future willl all be {$BOOTPOOL}/BE/{$DISTRO}/{$INSTANCE}
{
    zfs list -Ho name,canmount,mountpoint "$@" | awk '$2=="noauto" && $3=="/" { print $1 }'
}

_bootsets ()
{
    mapfile -t bootsets < <(get_bootsets "$@")
}

_uniq_zfsuserprops () 
# warning slow function. enumerates all zfs properties of all datasets if scope not restricted
{
    if [ "$1" = "-t" ]; then
        local ztype="$1 $2"
        shift 2
    else
        ztype="-t filesystem"
    fi
    zfs get -H "$ztype" all "$@" | grep --color=auto -Po '^\S+\t\K[\w.-]+:[\w.-]+' | sort | uniq
}

zls_userprops ()
# warning slow function. enumerates all zfs properties of all datasets if scope not restricted
{
    local _uniq_userprops=$(_uniq_zfsuserprops "$@")
    zfs list -o name,used,referenced,usedsnap,overlay,canmount,mounted,mountpoint,$(paste -sd, "$_uniq_userprops")  "$@"
}

clean_mps ()
{
    local mp
    for mp in "$@"; do
        # 1. Verify directory exists
        # 2. Verify nothing is mounted there (!_dev_mounted)
        # 3. Verify tree contains only directories (_empty_dirtree)
        # 4. Delete bottom-up strictly as empty directories
        if [[ -d "$mp" ]] && ! _dev_mounted "$mp" && _empty_dirtree "$mp"; then
            sudo find "$mp" -depth -type d -empty -delete
        fi
    done
}


################################################################################
# Mount zfs datasets for offline access                                        #
################################################################################

## These have been written for my boot-enviironemnet setup where I have universally
# overlay=off; openZFS changed the default to overlay=on like other linux mount fns
# in v 2.1.0. I need to consider changign my datasets behaviour.

_zfs_mount_simple ()
{
    local ds="$1" mp="$2"
    [ $REMOVE_EMPTY_DIRS ] && clean_mps "$mp"
    sudo mkdir -p "$mp"
    _mount_legacy "$ds" && sudo mount -t zfs "$ds" "$mp" || \
      sudo mount -t zfs -o zfsutil "$ds" "$mp"
}

_zfs_mount_force ()
# mount one dataset to one directory respecting canmount off
{
    local ds="$1" mp="$2"
    if _canmount_off "$ds" && [ ! "$FORCE_MOUNT" ]; then
        echo "Skipping $ds: canmount=off" >&2
        return 0
    _zfs_mount_simple "$ds" "$mp"
}

_zfs_mount_overlay ()
{
    local ds="$1" mp="$2"
    if _overlay_off $ds; then
        if [ $MOUNT_OVERLAY ]; then
            # unlike zfs mount command, mount -o zfsutil doesnot have overlay mount option
            sudo zfs set overlay=on "$ds"
            _zfs_mount_force "$ds" "$mp"
            sudo zfs set overlay=off "$ds"
        else
            # test for and prevent error with non-empty dir tree
            if $_empty_dirtree "$mp" && [ $REMOVE_EMTPY_DIRS ] || $_empty_dir "$mp"; then
                _zfs_mount_force "$ds" "$mp"
            else
                echo "Not mounting $ds on non-empty directory tree $mp" >&2
                return 0
            fi
        fi
    else # overlay is on and we don't need to test for empty dirs
        _zfs_mount_force "$ds" "$mp"
    fi
}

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
        _zfs_mount_overlay "$child_ds" "${util_mp}${child_setmp#$set_mp}"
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

