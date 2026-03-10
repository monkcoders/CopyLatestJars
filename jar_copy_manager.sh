#!/usr/bin/env bash
#
# jar_copy_manager.sh - Copies JAR files from multiple source folders to a
# destination, handling duplicates and version conflicts.
#
# Features:
#   - Parses artifact name and version from JAR filenames
#   - Supports Maven, OSGi, underscore-separated naming conventions
#   - Handles SNAPSHOT, RC, Alpha, Beta, Final, GA qualifiers
#   - Browser download duplicate detection
#   - Numeric segment-by-segment version comparison
#   - Interactive version conflict resolution (Latest / Oldest / Ask each)
#   - No CSV generation (use Java or Python version for CSV)
#
# Usage:
#   bash jar_copy_manager.sh [--sources dir1,dir2,...] [--dest dir]
#   bash jar_copy_manager.sh                           (uses hardcoded defaults)
#
# Works in: Bash 4+ (Linux, macOS, Git Bash on Windows, WSL)
#

set -euo pipefail

# ==============================================================================
#  Configuration - Change these defaults as needed
# ==============================================================================

DEFAULT_SOURCES="inputJars/input1,inputJars/input2,inputJars/input3"
DEFAULT_DEST="outputJars/output1"

# ==============================================================================
#  Globals - populated during processing
# ==============================================================================

# Indexed arrays storing parsed JAR information (parallel arrays)
declare -a JAR_ARTIFACT=()      # artifact name
declare -a JAR_VERSION=()       # version string
declare -a JAR_FILENAME=()      # original filename
declare -a JAR_CLEANNAME=()     # cleaned filename (browser dup removed)
declare -a JAR_SRCPATH=()       # full source path
declare -a JAR_SRCDIR=()        # source directory
declare -a JAR_FOLDERIDX=()     # folder priority index
declare -a JAR_BROWSERDUP=()    # 1 if browser duplicate, 0 otherwise

# Results tracking
TOTAL_SCANNED=0
TOTAL_COPIED=0
TOTAL_SKIP_DUP=0
TOTAL_SKIP_VER=0
TOTAL_ERRORS=0

# ==============================================================================
#  Utility functions
# ==============================================================================

println() {
    echo "$1"
}

pad_right() {
    local s="$1"
    local width="$2"
    printf "%-${width}s" "$s"
}

# ==============================================================================
#  Version comparison
# ==============================================================================

# Returns qualifier rank (lower = older/less stable)
# Outputs integer or "unknown"
get_qualifier_rank() {
    local seg="${1,,}"  # lowercase

    case "$seg" in
        alpha|a)     echo -50 ;;
        beta|b)      echo -40 ;;
        milestone|m) echo -30 ;;
        cr|rc)       echo -20 ;;
        snapshot)    echo -10 ;;
        ""|final|ga|release) echo 0 ;;
        sp)          echo 10 ;;
        *)
            # Strip trailing digits: rc1->rc, alpha2->alpha
            local prefix
            prefix=$(echo "$seg" | sed 's/[0-9]*$//')
            case "$prefix" in
                alpha|a)      echo -50 ;;
                beta|b)       echo -40 ;;
                milestone|m)  echo -30 ;;
                cr|rc)        echo -20 ;;
                sp)           echo 10 ;;
                *)
                    # OSGi build qualifier: v followed by digits
                    if [[ "$seg" =~ ^v[0-9] ]]; then
                        echo 0
                    else
                        echo "unknown"
                    fi
                    ;;
            esac
            ;;
    esac
}

# Extract trailing number from a string (e.g., "rc1" -> 1, "alpha" -> 0)
extract_trailing_number() {
    local s="$1"
    local num
    num=$(echo "$s" | grep -oE '[0-9]+$' || echo "0")
    echo "${num:-0}"
}

# Compare two version strings
# Returns: -1 (v1 < v2), 0 (v1 == v2), 1 (v1 > v2)
compare_versions() {
    local v1="$1"
    local v2="$2"

    if [[ "$v1" == "$v2" ]]; then
        echo 0
        return
    fi

    # Split on . - +
    IFS='.-+' read -ra seg1 <<< "$v1"
    IFS='.-+' read -ra seg2 <<< "$v2"

    local max_len=${#seg1[@]}
    if (( ${#seg2[@]} > max_len )); then
        max_len=${#seg2[@]}
    fi

    for (( i=0; i<max_len; i++ )); do
        local s1="${seg1[$i]:-}"
        local s2="${seg2[$i]:-}"

        local s1_num=0
        local s2_num=0
        [[ "$s1" =~ ^[0-9]+$ ]] && s1_num=1
        [[ "$s2" =~ ^[0-9]+$ ]] && s2_num=1

        # Handle missing segments
        if [[ -z "$s1" ]]; then
            if [[ $s2_num -eq 1 ]]; then
                echo -1; return
            fi
            local rank2
            rank2=$(get_qualifier_rank "$s2")
            if [[ "$rank2" != "unknown" ]] && (( rank2 < 0 )); then
                echo 1; return
            fi
            echo -1; return
        fi
        if [[ -z "$s2" ]]; then
            if [[ $s1_num -eq 1 ]]; then
                echo 1; return
            fi
            local rank1
            rank1=$(get_qualifier_rank "$s1")
            if [[ "$rank1" != "unknown" ]] && (( rank1 < 0 )); then
                echo -1; return
            fi
            echo 1; return
        fi

        # Both numeric
        if [[ $s1_num -eq 1 ]] && [[ $s2_num -eq 1 ]]; then
            if (( 10#$s1 < 10#$s2 )); then echo -1; return; fi
            if (( 10#$s1 > 10#$s2 )); then echo 1; return; fi
            continue
        fi

        # Both non-numeric
        if [[ $s1_num -eq 0 ]] && [[ $s2_num -eq 0 ]]; then
            local r1 r2
            r1=$(get_qualifier_rank "$s1")
            r2=$(get_qualifier_rank "$s2")

            if [[ "$r1" != "unknown" ]] && [[ "$r2" != "unknown" ]]; then
                if (( r1 < r2 )); then echo -1; return; fi
                if (( r1 > r2 )); then echo 1; return; fi
                # Same rank -> compare trailing number
                local n1 n2
                n1=$(extract_trailing_number "$s1")
                n2=$(extract_trailing_number "$s2")
                if (( n1 < n2 )); then echo -1; return; fi
                if (( n1 > n2 )); then echo 1; return; fi
                continue
            fi
            # Lexicographic
            if [[ "${s1,,}" < "${s2,,}" ]]; then echo -1; return; fi
            if [[ "${s1,,}" > "${s2,,}" ]]; then echo 1; return; fi
            continue
        fi

        # One numeric, one not -> numeric is higher
        if [[ $s1_num -eq 1 ]]; then echo 1; return; fi
        echo -1; return
    done

    echo 0
}

# ==============================================================================
#  JAR filename parser
# ==============================================================================

# Checks if a token looks like a version start
is_version_start() {
    local token="$1"
    # Multi-segment: 3.12.0, 4.1.86.Final
    if [[ "$token" =~ ^[0-9]+(\.[a-zA-Z0-9_]+)+ ]]; then
        return 0
    fi
    # Date-based: 20260311
    if [[ "$token" =~ ^[0-9]{4,}(\.[0-9]+)*$ ]]; then
        return 0
    fi
    return 1
}

# Checks if a token is a version qualifier (not a classifier)
is_version_qualifier() {
    local token="$1"
    local lower="${token,,}"

    # Known qualifiers
    if [[ "$lower" =~ ^(snapshot|rc[0-9]*|cr[0-9]*|m[0-9]+|alpha[0-9]*|beta[0-9]*|final|release|ga|sp[0-9]+|incubating|build[0-9]*|r[0-9]+)$ ]]; then
        return 0
    fi
    # OSGi qualifier: v followed by digits
    if [[ "$lower" =~ ^v[0-9] ]]; then
        return 0
    fi
    # Pure numeric (build numbers)
    if [[ "$token" =~ ^[0-9]+$ ]]; then
        return 0
    fi
    # Date-like token
    if [[ "$token" =~ ^[0-9]{8,}(\.[0-9]+)?$ ]]; then
        return 0
    fi
    return 1
}

# Parse a JAR filename into artifact name and version
# Sets: _PARSED_NAME, _PARSED_VERSION
# Returns 0 on success, 1 if versionless
parse_jar_filename() {
    local filename="$1"
    _PARSED_NAME=""
    _PARSED_VERSION=""

    # Strip .jar
    local base="${filename%.jar}"

    # Strip browser duplicate suffix " (N)"
    local is_browser_dup=0
    if [[ "$base" =~ \ \([0-9]+\)$ ]]; then
        is_browser_dup=1
        base=$(echo "$base" | sed 's/ ([0-9]*)$//')
    fi
    _PARSED_BROWSERDUP=$is_browser_dup
    _PARSED_CLEANNAME="${base}.jar"

    # Try hyphen-separated first
    if _try_parse_separator "$base" "-"; then
        return 0
    fi

    # Try underscore-separated
    if _try_parse_separator "$base" "_"; then
        return 0
    fi

    # Versionless
    _PARSED_NAME="$base"
    _PARSED_VERSION=""
    return 1
}

_try_parse_separator() {
    local base_name="$1"
    local separator="$2"

    IFS="$separator" read -ra tokens <<< "$base_name"

    if (( ${#tokens[@]} < 2 )); then
        return 1
    fi

    # Find first token (index >= 1) that looks like a version start
    local version_index=-1
    for (( i=1; i<${#tokens[@]}; i++ )); do
        if is_version_start "${tokens[$i]}"; then
            version_index=$i
            break
        fi
    done

    if (( version_index < 0 )); then
        return 1
    fi

    # Build artifact name
    local name=""
    for (( i=0; i<version_index; i++ )); do
        if [[ -n "$name" ]]; then
            name="${name}${separator}"
        fi
        name="${name}${tokens[$i]}"
    done

    # Extract versionAndRest from original string
    local split_pos=0
    for (( i=0; i<version_index; i++ )); do
        split_pos=$(( split_pos + ${#tokens[$i]} + ${#separator} ))
    done
    local version_and_rest="${base_name:$split_pos}"

    # Split by "-" to separate version from classifier
    IFS='-' read -ra v_tokens <<< "$version_and_rest"
    local version="${v_tokens[0]}"

    for (( i=1; i<${#v_tokens[@]}; i++ )); do
        if is_version_qualifier "${v_tokens[$i]}"; then
            version="${version}-${v_tokens[$i]}"
        else
            break
        fi
    done

    _PARSED_NAME="$name"
    _PARSED_VERSION="$version"
    return 0
}

# ==============================================================================
#  Core logic
# ==============================================================================

# Adds a JAR to the parallel arrays
add_jar() {
    local artifact="$1" version="$2" filename="$3" cleanname="$4"
    local srcpath="$5" srcdir="$6" folderidx="$7" browserdup="$8"

    local idx=${#JAR_ARTIFACT[@]}
    JAR_ARTIFACT[$idx]="$artifact"
    JAR_VERSION[$idx]="$version"
    JAR_FILENAME[$idx]="$filename"
    JAR_CLEANNAME[$idx]="$cleanname"
    JAR_SRCPATH[$idx]="$srcpath"
    JAR_SRCDIR[$idx]="$srcdir"
    JAR_FOLDERIDX[$idx]="$folderidx"
    JAR_BROWSERDUP[$idx]="$browserdup"
}

main() {
    local source_dirs_csv="$DEFAULT_SOURCES"
    local dest_dir="$DEFAULT_DEST"

    # -- 1. Parse CLI arguments ------------------------------------------------
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --sources) source_dirs_csv="$2"; shift 2 ;;
            --dest)    dest_dir="$2"; shift 2 ;;
            --help|-h)
                echo "Usage: bash jar_copy_manager.sh [--sources dir1,dir2,...] [--dest dir]"
                echo ""
                echo "Options:"
                echo "  --sources   Comma-separated source dirs (priority order; first = highest)"
                echo "  --dest      Destination directory"
                echo "  --help,-h   Show this help"
                echo ""
                echo "Defaults: sources=$DEFAULT_SOURCES  dest=$DEFAULT_DEST"
                return 0
                ;;
            *) echo "Unknown option: $1"; return 1 ;;
        esac
    done

    IFS=',' read -ra source_dirs <<< "$source_dirs_csv"

    # -- 2. Print configuration ------------------------------------------------
    println "==============================================================="
    println "  JAR Copy Manager (Bash)"
    println "==============================================================="
    println "  Sources (in priority order):"
    for i in "${!source_dirs[@]}"; do
        println "    [$((i+1))] ${source_dirs[$i]}"
    done
    println "  Destination: $dest_dir"
    println "---------------------------------------------------------------"

    # -- 3. Validate / create destination --------------------------------------
    if [[ ! -d "$dest_dir" ]]; then
        mkdir -p "$dest_dir" || { echo "ERROR: Cannot create $dest_dir" >&2; return 1; }
        println "  Created destination directory: $dest_dir"
    fi

    local existing_count
    existing_count=$(find "$dest_dir" -maxdepth 1 -name "*.jar" -type f 2>/dev/null | wc -l)
    if (( existing_count > 0 )); then
        read -rp "  Destination contains $existing_count existing JAR(s). Clear before copying? [Y/n]: " clear_input
        if [[ -z "$clear_input" || "${clear_input^^}" == "Y" ]]; then
            find "$dest_dir" -maxdepth 1 -name "*.jar" -type f -delete 2>/dev/null
            println "  Cleared $existing_count existing JAR(s)."
        fi
    fi

    # -- 4. Scan and parse all JARs --------------------------------------------
    println ""
    println "[Phase 0] Scanning source folders..."
    println ""

    for folder_idx in "${!source_dirs[@]}"; do
        local sd="${source_dirs[$folder_idx]}"
        if [[ ! -d "$sd" ]]; then
            println "  WARNING: Source folder not found, skipping: $sd"
            continue
        fi

        local jar_count=0
        while IFS= read -r -d '' jar_path; do
            local filename
            filename=$(basename "$jar_path")

            parse_jar_filename "$filename"

            add_jar "$_PARSED_NAME" "$_PARSED_VERSION" "$filename" \
                    "$_PARSED_CLEANNAME" "$jar_path" "$sd" "$folder_idx" \
                    "$_PARSED_BROWSERDUP"

            TOTAL_SCANNED=$((TOTAL_SCANNED + 1))
            jar_count=$((jar_count + 1))
        done < <(find "$sd" -maxdepth 1 -name "*.jar" -type f -print0 | sort -z)

        if (( jar_count == 0 )); then
            println "  WARNING: No JAR files in: $sd"
        else
            println "  Scanned $jar_count JAR(s) from: $sd"
        fi
    done

    if (( TOTAL_SCANNED == 0 )); then
        println ""
        println "  No JAR files found in any source folder. Exiting."
        return 0
    fi

    println ""
    println "  Total JARs scanned: $TOTAL_SCANNED"

    # Print parsed details
    println ""
    println "  Parsed JAR details:"
    printf "  %-40s %-32s %s\n" "Artifact Name" "Version" "Source"
    printf "  %s\n" "$(printf '%0.s-' {1..100})"
    for (( i=0; i<${#JAR_ARTIFACT[@]}; i++ )); do
        local ver="${JAR_VERSION[$i]}"
        [[ -z "$ver" ]] && ver="(none)"
        printf "  %-40s %-32s %s\n" "${JAR_ARTIFACT[$i]}" "$ver" \
            "${JAR_SRCDIR[$i]}/${JAR_FILENAME[$i]}"
    done

    # -- 5. Group by artifact and resolve --------------------------------------
    println ""
    println "[Phase 1] Resolving exact duplicates..."
    println ""

    # Collect unique artifact names
    declare -A seen_artifacts
    declare -a unique_artifacts=()
    for (( i=0; i<${#JAR_ARTIFACT[@]}; i++ )); do
        local art="${JAR_ARTIFACT[$i]}"
        if [[ -z "${seen_artifacts[$art]+x}" ]]; then
            seen_artifacts["$art"]=1
            unique_artifacts+=("$art")
        fi
    done

    # For each artifact: find all indices, group by version, resolve duplicates
    declare -a selected_indices=()           # indices to copy
    declare -A conflict_groups=()            # artifact -> space-separated indices (one per version)
    declare -a conflict_artifact_order=()    # order of conflict artifacts

    for art in "${unique_artifacts[@]}"; do
        # Collect indices for this artifact
        declare -a art_indices=()
        for (( i=0; i<${#JAR_ARTIFACT[@]}; i++ )); do
            if [[ "${JAR_ARTIFACT[$i]}" == "$art" ]]; then
                art_indices+=("$i")
            fi
        done

        # Group by version
        declare -A ver_to_indices=()
        declare -a unique_versions=()
        for idx in "${art_indices[@]}"; do
            local ver="${JAR_VERSION[$idx]}"
            if [[ -z "${ver_to_indices[$ver]+x}" ]]; then
                ver_to_indices["$ver"]="$idx"
                unique_versions+=("$ver")
            else
                ver_to_indices["$ver"]="${ver_to_indices[$ver]} $idx"
            fi
        done

        # Within each version group, keep best (lowest folder index, non-browser-dup)
        declare -A version_reps=()
        for ver in "${unique_versions[@]}"; do
            IFS=' ' read -ra indices <<< "${ver_to_indices[$ver]}"

            # Find best: lowest folder index, prefer non-browser-dup
            local best_idx=${indices[0]}
            for idx in "${indices[@]:1}"; do
                local best_fi=${JAR_FOLDERIDX[$best_idx]}
                local cur_fi=${JAR_FOLDERIDX[$idx]}
                local best_bd=${JAR_BROWSERDUP[$best_idx]}
                local cur_bd=${JAR_BROWSERDUP[$idx]}

                if (( cur_fi < best_fi )) || { (( cur_fi == best_fi )) && (( cur_bd < best_bd )); }; then
                    best_idx=$idx
                fi
            done

            version_reps["$ver"]=$best_idx

            # Mark others as skipped
            for idx in "${indices[@]}"; do
                if (( idx != best_idx )); then
                    println "  SKIP (duplicate): ${JAR_FILENAME[$idx]}  from ${JAR_SRCDIR[$idx]}  (keeping ${JAR_SRCDIR[$best_idx]}/${JAR_FILENAME[$best_idx]})"
                    TOTAL_SKIP_DUP=$((TOTAL_SKIP_DUP + 1))
                fi
            done
        done

        if (( ${#unique_versions[@]} == 1 )); then
            # Only one version -> directly selected
            local only_ver="${unique_versions[0]}"
            selected_indices+=("${version_reps[$only_ver]}")
        else
            # Multiple versions -> save for Phase 2
            local rep_indices=""
            for ver in "${unique_versions[@]}"; do
                if [[ -n "$rep_indices" ]]; then
                    rep_indices="$rep_indices ${version_reps[$ver]}"
                else
                    rep_indices="${version_reps[$ver]}"
                fi
            done
            conflict_groups["$art"]="$rep_indices"
            conflict_artifact_order+=("$art")
        fi

        unset ver_to_indices
        unset unique_versions
        unset version_reps
        unset art_indices
    done

    if (( TOTAL_SKIP_DUP == 0 )); then
        println "  No exact duplicates found."
    fi

    # -- 7. Phase 2 - Version conflict resolution -----------------------------
    if (( ${#conflict_artifact_order[@]} > 0 )); then
        println ""
        println "[Phase 2] Version conflicts detected..."
        println ""
        println "  +-----------------------------------------------------------+"
        println "  |           VERSION CONFLICTS SUMMARY                       |"
        println "  +-----------------------------------------------------------+"
        println ""

        # Sort each conflict group's indices by version
        declare -A sorted_conflict_groups=()
        for art in "${conflict_artifact_order[@]}"; do
            IFS=' ' read -ra indices <<< "${conflict_groups[$art]}"

            # Bubble sort by version (small arrays, simple)
            local n=${#indices[@]}
            for (( x=0; x<n; x++ )); do
                for (( y=0; y<n-x-1; y++ )); do
                    local cmp
                    cmp=$(compare_versions "${JAR_VERSION[${indices[$y]}]}" "${JAR_VERSION[${indices[$((y+1))]}]}")
                    if (( cmp > 0 )); then
                        local tmp=${indices[$y]}
                        indices[$y]=${indices[$((y+1))]}
                        indices[$((y+1))]=$tmp
                    fi
                done
            done

            sorted_conflict_groups["$art"]="${indices[*]}"
        done

        # Display
        local group_num=1
        for art in "${conflict_artifact_order[@]}"; do
            IFS=' ' read -ra indices <<< "${sorted_conflict_groups[$art]}"
            println "  [$group_num] $art"
            for i in "${!indices[@]}"; do
                local idx=${indices[$i]}
                local ver="${JAR_VERSION[$idx]}"
                [[ -z "$ver" ]] && ver="(none)"
                printf "      %d: %-30s  <- %s/%s\n" "$i" "v$ver" \
                    "${JAR_SRCDIR[$idx]}" "${JAR_FILENAME[$idx]}"
            done
            println ""
            group_num=$((group_num + 1))
        done

        # Ask for strategy
        println "  Select version resolution strategy:"
        println "    [L] Latest version  (default - press Enter)"
        println "    [O] Oldest version"
        println "    [A] Ask for each artifact"

        read -rp $'\n  Strategy [L/O/A]: ' strat_input
        strat_input="${strat_input^^}"

        local strategy="LATEST"
        case "$strat_input" in
            O) strategy="OLDEST" ;;
            A) strategy="ASK_EACH" ;;
            *) strategy="LATEST" ;;
        esac

        println ""
        println "  Using strategy: $strategy"
        println ""

        # Resolve each conflict group
        for art in "${conflict_artifact_order[@]}"; do
            IFS=' ' read -ra indices <<< "${sorted_conflict_groups[$art]}"
            local selected_idx

            case "$strategy" in
                OLDEST)
                    selected_idx=${indices[0]}
                    println "  -> $art: keeping OLDEST v${JAR_VERSION[$selected_idx]}"
                    ;;
                ASK_EACH)
                    println "  Select for: $art"
                    for i in "${!indices[@]}"; do
                        local idx=${indices[$i]}
                        printf "    %d: v%-28s  <- %s/%s\n" "$i" \
                            "${JAR_VERSION[$idx]}" "${JAR_SRCDIR[$idx]}" \
                            "${JAR_FILENAME[$idx]}"
                    done
                    local max_choice=$(( ${#indices[@]} - 1 ))
                    local choice=-1
                    while (( choice < 0 || choice > max_choice )); do
                        read -rp "  Enter choice [0-$max_choice]: " choice_input
                        choice=${choice_input:-"-1"}
                        if ! [[ "$choice" =~ ^[0-9]+$ ]] || \
                           (( choice < 0 || choice > max_choice )); then
                            println "  Invalid choice. Try again."
                            choice=-1
                        fi
                    done
                    selected_idx=${indices[$choice]}
                    println "  -> Selected: ${JAR_CLEANNAME[$selected_idx]}"
                    println ""
                    ;;
                *)  # LATEST
                    selected_idx=${indices[${#indices[@]}-1]}
                    println "  -> $art: keeping LATEST v${JAR_VERSION[$selected_idx]}"
                    ;;
            esac

            selected_indices+=("$selected_idx")

            # Mark non-selected as skipped
            for idx in "${indices[@]}"; do
                if (( idx != selected_idx )); then
                    TOTAL_SKIP_VER=$((TOTAL_SKIP_VER + 1))
                fi
            done
        done

        unset sorted_conflict_groups
    else
        println ""
        println "  No version conflicts found."
        println ""
    fi

    # -- 8. Copy selected JARs ------------------------------------------------
    println ""
    println "[Phase 3] Copying selected JARs to: $dest_dir"
    println ""

    for idx in "${selected_indices[@]}"; do
        local clean_name="${JAR_CLEANNAME[$idx]}"
        local src="${JAR_SRCPATH[$idx]}"
        local dest_file="$dest_dir/$clean_name"

        if cp "$src" "$dest_file" 2>/dev/null; then
            printf "  COPIED: %-55s <- %s\n" "$clean_name" "${JAR_SRCDIR[$idx]}"
            TOTAL_COPIED=$((TOTAL_COPIED + 1))
        else
            echo "  ERROR copying $clean_name" >&2
            TOTAL_ERRORS=$((TOTAL_ERRORS + 1))
        fi
    done

    # -- 9. Print summary ------------------------------------------------------
    println ""
    println "==============================================================="
    println "  Summary"
    println "==============================================================="
    println "  Total JARs scanned:       $TOTAL_SCANNED"
    println "  Copied:                   $TOTAL_COPIED"
    println "  Skipped (duplicate):      $TOTAL_SKIP_DUP"
    println "  Skipped (version):        $TOTAL_SKIP_VER"
    println "  Errors:                   $TOTAL_ERRORS"
    println "==============================================================="
}

main "$@"
