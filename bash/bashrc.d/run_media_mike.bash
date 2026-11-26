# ~/.bashrc.d/run_media_mike.bash: 'm/...' as shorthand for /run/media/$USER/... in common commands
# Only 'm/' and 'm/<path>' are rewritten; a bare 'm' is left alone so 'mkdir m' or 'cp x m' behave normally.
# Unalias commands before defining wrapper functions so aliases don't override them
unalias cd ls cp mv mkdir rmdir 2>/dev/null || true

_expand_media_args ()
# usage: _expand_media_args <arg>...  (sets global array _rewritten_args)
{
    local target_prefix="/run/media/${USER:-mike}" arg
    declare -ga _rewritten_args=()
    for arg in "$@"; do
        case "$arg" in
            m/)  _rewritten_args+=("$target_prefix/") ;;
            m/*) _rewritten_args+=("${target_prefix}/${arg#m/}") ;;
            *)   _rewritten_args+=("$arg") ;;
        esac
    done
}

cd()    { _expand_media_args "$@"; builtin cd "${_rewritten_args[@]}"; }
ls()    { _expand_media_args "$@"; command ls --color=auto "${_rewritten_args[@]}"; }
cp()    { _expand_media_args "$@"; command cp "${_rewritten_args[@]}"; }
mv()    { _expand_media_args "$@"; command mv "${_rewritten_args[@]}"; }
mkdir() { _expand_media_args "$@"; command mkdir "${_rewritten_args[@]}"; }
rmdir() { _expand_media_args "$@"; command rmdir "${_rewritten_args[@]}"; }

_complete_media_prefix ()
# completion for the wrappers above (also used by try_unmount)
{
    local cur="${COMP_WORDS[COMP_CWORD]}"
    local cmd="${COMP_WORDS[0]}"
    local media_root="/run/media/${USER:-mike}"
    local comp_flag="-f" # default to files + dirs
    local match subpath
    local -a matches=()

    # Restrict to directories only for cd, mkdir, rmdir
    [[ "$cmd" =~ ^(cd|mkdir|rmdir)$ ]] && comp_flag="-d"

    if [[ "$cur" == m/* ]]; then
        subpath="${cur#m/}"
        while IFS= read -r match; do
            if [[ -d "$match" ]]; then
                matches+=("m/${match#"$media_root"/}/")
            else
                matches+=("m/${match#"$media_root"/}")
            fi
        done < <(compgen "$comp_flag" -- "$media_root/$subpath")
        COMPREPLY=("${matches[@]}")
        return 0
    fi

    # Standard file/directory completion; offer 'm/' alongside local names starting with 'm'
    mapfile -t COMPREPLY < <(compgen "$comp_flag" -- "$cur")
    [[ "$cur" == "m" && -d "$media_root" ]] && COMPREPLY+=("m/")
    return 0
}

complete -o filenames -o nospace -F _complete_media_prefix cd ls cp mv mkdir rmdir
