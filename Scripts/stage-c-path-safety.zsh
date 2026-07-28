stage_c_canonical_path() {
    print -r -- "${1:A}"
}

stage_c_path_is_within() {
    local candidate_root
    local protected_root
    candidate_root="$(stage_c_canonical_path "$1")"
    protected_root="$(stage_c_canonical_path "$2")"
    [[ "${candidate_root}" == "${protected_root}" || "${candidate_root}" == "${protected_root}"/* ]]
}

stage_c_require_profile_outside_project() {
    local project_root="$1"
    local profile_output_dir="$2"
    if stage_c_path_is_within "${profile_output_dir}" "${project_root}"; then
        print -u2 "Stage C launch refused: LLVM profile output resolves inside the project root."
        return 1
    fi
}
