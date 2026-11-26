# ~/.bashrc.d/run_media.sh
# Unalias commands before defining wrapper functions so aliases don't override them
unalias cd ls cp mv mkdir rmdir 2>/dev/null || true

_expand_media_args() {
    local target_prefix="/run/media/${USER:-mike}"
    _rewritten_args=()
    for arg in "$@"; do
        case "$arg" in
            m)   _rewritten_args+=("$target_prefix") ;;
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

_complete_media_prefix() {
    local cur="${COMP_WORDS[COMP_CWORD]}"
    local cmd="${COMP_WORDS[0]}"
    local media_root="/run/media/${USER:-mike}"
    local comp_flag="-f" # default to files + dirs

    # Restrict to directories only for cd, mkdir, rmdir
    [[ "$cmd" =~ ^(cd|mkdir|rmdir)$ ]] && comp_flag="-d"

    if [[ "$cur" == "m" ]]; then
        COMPREPLY=("m/")
        return 0
    elif [[ "$cur" == m/* ]]; then
        local subpath="${cur#m/}"
        local matches=()
        while IFS= read -r match; do
            [[ -d "$match" ]] && matches+=("m/${match#"$media_root"/}/") || matches+=("m/${match#"$media_root"/}")
        done < <(compgen "$comp_flag" -- "$media_root/$subpath")
        COMPREPLY=("${matches[@]}")
        return 0
    fi

    # Fallback to standard file/directory completion
    mapfile -t COMPREPLY < <(compgen "$comp_flag" -- "$cur")
}

complete -o filenames -o nospace -F _complete_media_prefix cd ls cp mv mkdir rmdir
