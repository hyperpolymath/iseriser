#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Copyright (c) 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
#
# validate-k9.sh — K9 configuration file validation script
#
# K9 files come in two dialects, validated differently (standards#434):
#
#   Plain dialect (.k9) — text/YAML-ish documents. The `K9!` magic line is
#   the format marker and MUST be the first non-empty line. Fields use
#   `key: value` form.
#
#   Nickel dialect (.k9.ncl) — Nickel source. A bare `K9!` line is a Nickel
#   syntax error, so the format marker is carried differently: a
#   `magic_number = "K9!"` field, a literal `K9!` preamble line (template
#   files that are preprocessed before evaluation), or by construction —
#   the file imports/merges a K9 pedigree schema (`K9Pedigree`,
#   `pedigree_schema`, or an `import ".…k9.ncl"` of a base template that
#   itself carries the magic). Library/contractile modules are that last
#   class and are first-class citizens, not violations.
#
# Checks:
#   1. Format marker (dialect-appropriate, see above)
#   2. Pedigree presence with required fields (name; version as warning)
#   3. Security level (`leash`, `security_level`, or schema-v1 `trust_level`)
#      is one of: kennel, yard, hunt (case-insensitive)
#   4. Hunt-level files must have a signature or signature_required field
#   5. SPDX-License-Identifier header presence
#
# This is a LEXICAL linter (grep-grade), not a Nickel evaluator. Field
# checks are file-scope presence checks on purpose: Nickel lets authors
# factor the pedigree through `let` bindings and `&` merges, which no
# line-oriented block tracker can follow. (A previous version tracked
# brace depth to scope checks to the pedigree block; it missed every
# `let component_pedigree = {…}` factoring and miscounted its own opening
# brace. Do not reintroduce block scoping here — deep validation belongs
# to the Nickel contracts themselves.)
#
# Environment variables:
#   INPUT_PATH   — Directory to scan (default: .)
#   INPUT_STRICT — Promote warnings to errors (default: false)
#   INPUT_PATHS_IGNORE — Newline-separated path fragments to skip. When the
#                        variable is unset, estate-safe defaults are used. Set
#                        it to an empty string to scan every matching file.
#
# Exit codes:
#   0 — All files valid (or only warnings in non-strict mode)
#   1 — Validation errors found

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

SCAN_PATH="${INPUT_PATH:-.}"
STRICT="${INPUT_STRICT:-false}"

# Some estate files share the .k9/.k9.ncl suffix without being pedigree
# contracts. Others are deliberately invalid fixtures or vendored copies that
# belong to a different repository's validation boundary. These defaults were
# introduced in 47cca67, then accidentally lost when fa30044 absorbed the
# standards implementation. Keep the policy here as well as in action.yml so
# direct/pre-push invocations behave the same as the GitHub Action.
DEFAULT_PATHS_IGNORE=$'vendor/\nvendored/\nverified-container-spec/\n.audittraining/\nintegration/fixtures/\ntest/fixtures/\ntests/fixtures/\nabsolute-zero/\ncoordination.k9\nsession/custom-checks.k9\nself-validating/methodology-guard.k9.ncl'
if [[ ${INPUT_PATHS_IGNORE+x} == x ]]; then
    PATHS_IGNORE_RAW="$INPUT_PATHS_IGNORE"
else
    PATHS_IGNORE_RAW="$DEFAULT_PATHS_IGNORE"
fi

PATHS_IGNORE=()
while IFS= read -r fragment; do
    fragment="${fragment#"${fragment%%[![:space:]]*}"}"
    fragment="${fragment%"${fragment##*[![:space:]]}"}"
    [[ -z "$fragment" || "$fragment" == \#* ]] && continue
    PATHS_IGNORE+=("$fragment")
done <<< "$PATHS_IGNORE_RAW"

# Check if a file path matches any configured ignore fragment.
# Returns 0 (true) if the path should be skipped, 1 (false) otherwise.
path_ignored() {
    local path="$1" fragment
    for fragment in "${PATHS_IGNORE[@]}"; do
        [[ "$path" == *"$fragment"* ]] && return 0
    done
    return 1
}

# True when the ' at offset $2 of $1 opens a YAML single-quoted scalar.
# Such a scalar can only start where a value starts: at the start of the
# line (after indentation), after `:`, after a `-` or `?` indicator, or
# after a flow indicator `[`, `{` or `,`. An apostrophe inside a plain
# scalar (`build-'label`, `build 'label`) is text.
plain_quote_opens() {
    local input="$1" i="$2" prev before last
    (( i == 0 )) && return 0
    prev="${input:i-1:1}"
    [[ "$prev" == [\[\{,] ]] && return 0
    [[ "$prev" == [[:space:]] ]] || return 1
    before="${input:0:i}"
    before="${before%"${before##*[![:space:]]}"}"
    [[ -z "$before" ]] && return 0
    last="${before: -1}"
    [[ "$last" == [:\[\{,] ]] && return 0
    if [[ "$last" == [-?] ]]; then
        (( ${#before} == 1 )) && return 0
        [[ "${before: -2:1}" == [[:space:]\[\{,] ]] && return 0
    fi
    return 1
}

# Remove K9/YAML/Nickel line comments while preserving hashes inside
# double-quoted strings and Nickel multiline strings (m%"..."%). A multiline
# string can span lines, so STRIP_MULTI_PCT carries it from one call to the
# next, as MASK_MULTI_PCT does for the masker. SPDX detection deliberately
# continues to use the raw file because its marker is itself a comment.
strip_k9_comment() {
    local input="$1" dialect="${2:-ncl}" output="" char
    local in_double=false in_single=false escaped=false i
    local multi="${STRIP_MULTI_PCT:-0}" closer="\""
    for (( i = 0; i < multi; i++ )); do closer+="%"; done
    for ((i = 0; i < ${#input}; i++)); do
        char="${input:i:1}"
        if (( multi > 0 )); then
            if [[ "${input:i:${#closer}}" == "$closer" ]]; then
                output+="$closer"
                i=$((i + ${#closer} - 1))
                multi=0
            else
                output+="$char"
            fi
            continue
        fi
        if [[ "$dialect" == "ncl" && "$in_double" == "false" && "$char" == "m" ]] \
           && [[ "${input:i+1}" =~ ^(%+)\" ]] \
           && [[ $i -eq 0 || "${input:i-1:1}" != [A-Za-z0-9_] ]]; then
            multi=${#BASH_REMATCH[1]}
            closer="\"${BASH_REMATCH[1]}"
            output+="m${BASH_REMATCH[0]}"
            i=$((i + ${#BASH_REMATCH[0]}))
            continue
        fi
        if [[ "$in_single" == "true" ]]; then
            # Plain dialect only: a YAML single-quoted scalar, where '' is
            # an escaped quote and # is text.
            output+="$char"
            if [[ "$char" == "'" && "${input:i+1:1}" == "'" ]]; then
                output+="'"
                i=$((i + 1))
            elif [[ "$char" == "'" ]]; then
                in_single=false
            fi
        elif [[ "$dialect" == "plain" && "$in_double" == "false" && "$char" == "'" ]] \
             && plain_quote_opens "$input" "$i"; then
            output+="$char"
            in_single=true
        elif [[ "$escaped" == "true" ]]; then
            output+="$char"
            escaped=false
        elif [[ "$in_double" == "true" && "$char" == "\\" ]]; then
            output+="$char"
            escaped=true
        elif [[ "$char" == '"' ]]; then
            output+="$char"
            if [[ "$in_double" == "true" ]]; then
                in_double=false
            else
                in_double=true
            fi
        elif [[ "$char" == '#' && "$in_double" == "false" ]]; then
            break
        else
            output+="$char"
        fi
    done
    STRIP_MULTI_PCT=$multi
    printf '%s\n' "$output"
}

comment_free_file() {
    local file="$1" line dialect=ncl
    [[ "$file" == *.k9.ncl ]] || dialect=plain
    STRIP_MULTI_PCT=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        strip_k9_comment "$line" "$dialect"
    done < "$file"
}

# Replace double-quoted string contents with spaces before classifying a file.
# Schema words in prose or metadata values are not reachable K9 syntax, while
# structural expressions such as `pedigree.K9Pedigree` remain visible.
#
# The masked line keeps every character in place (each masked character
# becomes one space), so an offset found in it is valid in the original.
# In the plain dialect a YAML single-quoted scalar is masked as well: it
# starts with a ' at the start of a value (see plain_quote_opens), and
# `''` inside it is an escaped quote. In the Nickel dialect a ' is an enum tag ('Hunt) and stays visible.
#
# The result is left in REPLY rather than printed, so callers that mask
# every line of a file do not pay for a subshell per line.
mask_k9_quoted_into_reply() {
    local input="$1" dialect="${2:-ncl}" output="" char
    local in_double=false in_single=false escaped=false i
    # A Nickel multiline string (m%"..."%, with any number of %) can span
    # lines. MASK_MULTI_PCT carries it from one line to the next: it is the
    # number of % in the opener while one is open, 0 otherwise.
    local multi="${MASK_MULTI_PCT:-0}" closer="\""
    for (( i = 0; i < multi; i++ )); do closer+="%"; done
    for ((i = 0; i < ${#input}; i++)); do
        char="${input:i:1}"
        if (( multi > 0 )); then
            if [[ "${input:i:${#closer}}" == "$closer" ]]; then
                output+="$closer"
                i=$((i + ${#closer} - 1))
                multi=0
            else
                output+=" "
            fi
            continue
        fi
        if [[ "$dialect" == "ncl" && "$in_double" == "false" && "$char" == "m" ]] \
           && [[ "${input:i+1}" =~ ^(%+)\" ]] \
           && [[ $i -eq 0 || "${input:i-1:1}" != [A-Za-z0-9_] ]]; then
            multi=${#BASH_REMATCH[1]}
            closer="\"${BASH_REMATCH[1]}"
            output+="m${BASH_REMATCH[0]}"
            i=$((i + ${#BASH_REMATCH[0]}))
            continue
        fi
        if [[ "$in_double" == "true" ]]; then
            if [[ "$escaped" == "true" ]]; then
                output+=" "
                escaped=false
            elif [[ "$char" == "\\" ]]; then
                output+=" "
                escaped=true
            elif [[ "$char" == '"' ]]; then
                output+="$char"
                in_double=false
            else
                output+=" "
            fi
        elif [[ "$in_single" == "true" ]]; then
            if [[ "$char" == "'" && "${input:i+1:1}" == "'" ]]; then
                output+="  "
                i=$((i + 1))
            elif [[ "$char" == "'" ]]; then
                output+="$char"
                in_single=false
            else
                output+=" "
            fi
        elif [[ "$char" == '"' ]]; then
            output+="$char"
            in_double=true
        elif [[ "$dialect" == "plain" && "$char" == "'" ]] \
             && plain_quote_opens "$input" "$i"; then
            # A YAML single-quoted scalar starts a value (see
            # plain_quote_opens); an apostrophe inside a plain scalar is text.
            output+="$char"
            in_single=true
        else
            output+="$char"
        fi
    done
    MASK_MULTI_PCT=$multi
    REPLY="$output"
}

mask_k9_quoted_text() {
    mask_k9_quoted_into_reply "$@"
    printf '%s\n' "$REPLY"
}

k9_dialect() {
    if [[ "$1" == *.k9.ncl ]]; then
        echo ncl
    else
        echo plain
    fi
}

structural_syntax_file() {
    local file="$1" line dialect
    dialect="$(k9_dialect "$file")"
    MASK_MULTI_PCT=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        mask_k9_quoted_into_reply "$line" "$dialect"
        printf '%s\n' "$REPLY"
    done < <(comment_free_file "$file")
}

# Check if a file is a K9 pedigree contract by searching for unambiguous
# pedigree signals (K9!, magic_number, pedigree metadata, or K9 schema reference).
# Returns 0 (true) if the file is a pedigree contract, 1 (false) otherwise.
is_pedigree_contract() {
    local file="$1" syntax_content
    syntax_content=$(structural_syntax_file "$file")
    grep -Eq \
        '^[[:space:]]*K9![[:space:]]*$|^[[:space:]]*magic_number[[:space:]]*[=:]|^[[:space:]]*(let[[:space:]]+)?[A-Za-z_]*pedigree[[:space:]]*=|^[[:space:]]*(metadata|pedigree):[[:space:]]*$|K9Pedigree|pedigree_schema' \
        <<< "$syntax_content"
}

# Outside GitHub Actions GITHUB_OUTPUT is unset; under `set -u` an unset
# expansion inside a redirection aborts the whole script (the `|| true`
# cannot catch an expansion error). Default to /dev/null for local runs.
GITHUB_OUTPUT="${GITHUB_OUTPUT:-/dev/null}"

# Counters
FILES_SCANNED=0
ERRORS=0
WARNINGS=0

# Valid security levels (the leash metaphor)
VALID_LEVELS="kennel yard hunt"

# ---------------------------------------------------------------------------
# Helper: emit GitHub annotation
# ---------------------------------------------------------------------------
annotate() {
    local level="$1" file="$2" line="$3" message="$4"
    echo "::${level} file=${file},line=${line}::${message}"
}

# ---------------------------------------------------------------------------
# Helper: report issue (respects strict mode)
# ---------------------------------------------------------------------------
report_issue() {
    local severity="$1" file="$2" line="$3" message="$4"

    if [[ "$severity" == "warning" && "$STRICT" == "true" ]]; then
        severity="error"
    fi

    annotate "$severity" "$file" "$line" "$message"

    if [[ "$severity" == "error" ]]; then
        ERRORS=$((ERRORS + 1))
    else
        WARNINGS=$((WARNINGS + 1))
    fi
}

# ---------------------------------------------------------------------------
# Helper: normalise a security level string
# ---------------------------------------------------------------------------
# Strips quotes, leading/trailing whitespace, Nickel enum tick prefix.
# Handles both separators: `leash = 'Hunt` (Nickel) and `leash: hunt` (plain).
# Remember every security level a file declares, with its line, so that a
# later field cannot overwrite an earlier one: a Hunt level followed by an
# unrelated Kennel leash must still need a signature. Appends to the
# caller's `seen_levels` and `seen_level_lines` arrays (bash dynamic scope).
record_security_level() {
    seen_levels+=("$1")
    seen_level_lines+=("$2")
}

# Walk a quote-masked text and report whether its end lies inside a policy
# block. $2 is the depth still open in a policy carried in from earlier
# lines (0 when none). Every `policy = {` opener counts, not only the first
# on a line, and a policy ends at its own closing brace, so neither a
# sibling record opened after it nor a nested record inside it decides
# the scope. Sets POLICY_OPEN (true/false) and POLICY_DEPTH, the depth
# still open inside the policy at the end of the text.
policy_scope() {
    # `close` is the depth the open policy returns to when it ends. It can
    # be negative (enclosing records may close earlier on the line), so
    # whether a policy is open is kept in its own flag.
    local s="$1" depth="$2" open=false close=0 i ch rest
    (( depth > 0 )) && open=true
    for (( i = 0; i < ${#s}; i++ )); do
        ch="${s:i:1}"
        if [[ "$open" == "false" && "$ch" == "p" ]] \
           && [[ $i -eq 0 || "${s:i-1:1}" == [[:space:]\{,] ]]; then
            rest="${s:i}"
            if [[ "$rest" =~ ^policy[[:space:]]*=[[:space:]]*\{ ]]; then
                open=true
                close=$depth
                i=$(( i + ${#BASH_REMATCH[0]} - 2 ))
                continue
            fi
        fi
        if [[ "$ch" == "{" ]]; then
            depth=$(( depth + 1 ))
        elif [[ "$ch" == "}" ]]; then
            depth=$(( depth - 1 ))
            if [[ "$open" == "true" ]] && (( depth <= close )); then
                open=false
            fi
        fi
    done
    if [[ "$open" == "true" ]]; then
        POLICY_OPEN=true
        POLICY_DEPTH=$(( depth - close ))
    else
        POLICY_OPEN=false
        POLICY_DEPTH=0
    fi
}

normalise_level() {
    # $1 is the value alone, as captured after its key: a `=` or `:` inside
    # it is part of the value, so `'invalid, =Yard'` stays invalid.
    local raw="$1"
    # Remove surrounding quotes, tick prefix ('Kennel -> Kennel), whitespace
    raw="${raw//\"/}"            # Remove double quotes
    raw="${raw//\'/}"            # Remove single quotes (Nickel tick)
    raw="${raw%%#*}"             # Remove inline comments
    # Trim ALL leading/trailing whitespace (a single-space `%% ` pattern
    # strips only one char and let `'Kennel  # comment` survive as
    # "kennel " — an invalid-level false positive)
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"
    echo "${raw,,}"             # Lowercase
}

# ---------------------------------------------------------------------------
# Validator: check a single K9 file
# ---------------------------------------------------------------------------
validate_k9() {
    local file="$1"
    local syntax_content structural_content
    syntax_content=$(comment_free_file "$file")
    # Quote-masked copy: a schema name inside a string value is prose, not a
    # schema application, so the application checks read this copy.
    structural_content=$(structural_syntax_file "$file")
    FILES_SCANNED=$((FILES_SCANNED + 1))

    # Dialect: .k9.ncl is Nickel source; bare .k9 is the plain dialect.
    local dialect="plain"
    if [[ "$file" == *.k9.ncl ]]; then
        dialect="ncl"
    fi

    # --- Check 1: format marker (dialect-appropriate) ---
    local first_content_line=""
    local first_content_line_num=0
    local line_num=0

    while IFS= read -r line || [[ -n "$line" ]]; do
        line_num=$((line_num + 1))
        # Skip empty lines
        if [[ -z "${line// /}" ]]; then
            continue
        fi
        first_content_line="$line"
        first_content_line_num=$line_num
        break
    done < "$file"

    if [[ "$dialect" == "plain" ]]; then
        if [[ "$first_content_line" != "K9!" ]]; then
            report_issue "error" "$file" "$first_content_line_num" \
                "Missing K9! magic number. First non-empty line must be exactly 'K9!'"
        fi
    else
        # Nickel dialect: a bare K9! line is a Nickel syntax error, so the
        # marker may instead be a magic_number field or arrive by construction
        # through a pedigree-schema import/merge (library modules, #434).
        local has_marker=false
        if [[ "$first_content_line" == "K9!" ]]; then
            has_marker=true
        elif grep -Eq '^[[:space:]]*magic_number[[:space:]]*=[[:space:]]*"K9!"' <<< "$syntax_content"; then
            has_marker=true
        elif grep -Eq '(K9Pedigree|pedigree_schema)([[:space:]]*&|[[:space:]]*\{)|[&|][[:space:]]*(.*\.)?(K9Pedigree|pedigree_schema)([^A-Za-z0-9_]|$)' <<< "$structural_content"; then
            has_marker=true
        elif grep -Eq 'import[[:space:]]*"[^"]*(pedigree|\.k9)\.ncl"' <<< "$syntax_content"; then
            has_marker=true
        fi

        if [[ "$has_marker" == "false" ]]; then
            report_issue "error" "$file" "$first_content_line_num" \
                "Missing K9 format marker. A .k9.ncl file needs a magic_number = \"K9!\" field, a K9! preamble line, or a K9 pedigree schema import/application/merge"
        fi
    fi

    # --- Check 2: SPDX header ---
    local has_spdx=false
    line_num=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line_num=$((line_num + 1))
        if [[ $line_num -gt 10 ]]; then
            break
        fi
        if [[ "$line" == *"SPDX-License-Identifier"* ]]; then
            has_spdx=true
            break
        fi
    done < "$file"

    if [[ "$has_spdx" == "false" ]]; then
        report_issue "warning" "$file" 1 \
            "Missing SPDX-License-Identifier in first 10 lines"
    fi

    # --- Check 3: Pedigree presence with required fields ---
    # File-scope scans by design (see header): Nickel factoring means the
    # pedigree may be `pedigree = {…}`, a let-bound `let component_pedigree
    # = {…}`, a schema merge `X.pedigree_schema & {…}` / `X.K9Pedigree &
    # {…}`, or — plain dialect — a `metadata:`/`pedigree:` YAML block.
    local has_pedigree=false
    local has_pedigree_name=false
    local has_pedigree_version=false
    local has_security_level=false
    local has_primary_security_level=false
    local security_level_value=""
    local security_level_line=0
    local has_signature_field=false
    local -a seen_levels=()
    local -a seen_level_lines=()
    local policy_depth=0

    # One quote-masked line per syntax line, built once (see
    # structural_syntax_file) and indexed by line number below.
    local -a masked_lines=()
    mapfile -t masked_lines <<< "$structural_content"

    line_num=0
    while IFS= read -r line; do
        line_num=$((line_num + 1))
        local masked="${masked_lines[line_num - 1]-}"

        # Policy scope at the start of this line: the depth still open in a
        # policy carried in from an earlier line, 0 when none.
        local policy_depth_at_start=$policy_depth

        # Pedigree construct, Nickel forms: direct, let-bound, schema
        # application (`K9Pedigree { ... }`), or schema merge. Matched on the
        # quote-masked line, so `description = "a | schemas.K9Pedigree"` is
        # not taken for an application.
        if [[ "$masked" =~ ^[[:space:]]*(let[[:space:]]+)?[A-Za-z_]*pedigree[[:space:]]*= ]] \
           || [[ "$masked" =~ (K9Pedigree|pedigree_schema)[[:space:]]*\{ ]] \
           || [[ "$masked" =~ (K9Pedigree|pedigree_schema)[[:space:]]*\& ]] \
           || [[ "$masked" =~ [\&\|][[:space:]]*([A-Za-z_][A-Za-z0-9_]*\.)*(K9Pedigree|pedigree_schema)([^A-Za-z0-9_]|$) ]]; then
            has_pedigree=true
        fi

        # Pedigree construct, plain dialect: top-level metadata:/pedigree: block
        if [[ "$dialect" == "plain" ]] \
           && [[ "$line" =~ ^(metadata|pedigree):[[:space:]]*$ ]]; then
            has_pedigree=true
        fi

        # Required fields, either separator (= Nickel, : plain)
        if [[ "$line" =~ (^|[[:space:]\{,])name[[:space:]]*[=:] ]]; then
            has_pedigree_name=true
        fi

        if [[ "$line" =~ (^|[[:space:]\{,])(version|schema_version)[[:space:]]*[=:] ]]; then
            has_pedigree_version=true
        fi

        # Security level (leash field). A `{{...}}` template placeholder,
        # quoted or not, is captured whole: the generic value class stops at
        # the first `}` and would cut it to `{{level`.
        # A Nickel binding such as `let leash = import "../leash.ncl" in`
        # names a module, not a level. Only the binding itself is dropped:
        # a body on the same line (`in { leash = 'Hunt, ... }`) is still
        # scanned. Every level field on the line is recorded, not only the
        # first.
        # Field names are found in the quote-masked line, so prose such as
        # `description = "leash = Hunt"` is not a field; each value is then
        # read from the same offset in the original line (masking keeps
        # every character in place), so a quoted placeholder still works.
        # A quoted value is read through its closing quote, so the comma in
        # `leash = "Yard, pending"` stays in the value and fails validation
        # instead of cutting it to a valid `Yard`. A ' quotes only in the
        # plain dialect: in Nickel it starts an enum tag ('Yard).
        local sq="'" value_re
        value_re="^[[:space:]]*([\"${sq}]?\{\{[^\}]*\}\}[\"${sq}]?|\"[^\"]*\"|[^,\}#]+)"
        if [[ "$dialect" == "plain" ]]; then
            value_re="^[[:space:]]*([\"${sq}]?\{\{[^\}]*\}\}[\"${sq}]?|\"[^\"]*\"|${sq}([^${sq}]|${sq}${sq})*${sq}|[^,\}#]+)"
        fi
        local scan_m="$masked" scan_o="$line" scan_done="" level_key key_prefix key_end
        while [[ "$scan_m" =~ (^|[[:space:]\{,])(leash|security_level)[[:space:]]*[=:] ]]; do
            level_key="${BASH_REMATCH[0]}"
            key_prefix="${scan_m%%"$level_key"*}"
            key_end=$(( ${#key_prefix} + ${#level_key} ))
            scan_done="${scan_done}${scan_m:0:key_end}"
            scan_m="${scan_m:key_end}"
            scan_o="${scan_o:key_end}"
            # `let leash = import "../leash.ncl" in` binds a module, not a
            # level, wherever the binding sits on the line.
            if [[ "$scan_done" =~ (^|[^A-Za-z0-9_])let[[:space:]]+(leash|security_level)[[:space:]]*=$ ]]; then
                continue
            fi
            if [[ "$scan_o" =~ $value_re ]]; then
                has_security_level=true
                has_primary_security_level=true
                security_level_value="$(normalise_level "${BASH_REMATCH[0]}")"
                security_level_line=$line_num
                record_security_level "$security_level_value" "$line_num"
            fi
        done
        # A policy trust_level is recorded wherever it appears, whether or
        # not a leash sits on the same line or came earlier: the order and
        # layout of declarations must not decide whether a Hunt level needs
        # a signature. Every trust_level on the line is checked, not only
        # the first. As for leash, keys are found in the quote-masked line
        # (so `description = "policy.trust_level = 'Hunt"` is prose) and
        # each value is read from the same offset in the original line.
        # Only schema-v1 policy.trust_level is a leash: one inside an open
        # `policy = {` (this line or an earlier one) or written
        # `policy.trust_level`. Legacy pedigree-level trust_level is
        # descriptive metadata.
        local tscan_m="$masked" tscan_o="$line" tscan_done="" tl_key tl_prefix tl_end tl_before
        while [[ "$tscan_m" =~ (^|[[:space:]\{,.])trust_level[[:space:]]*[=:] ]]; do
            tl_key="${BASH_REMATCH[0]}"
            tl_prefix="${tscan_m%%"$tl_key"*}"
            tl_end=$(( ${#tl_prefix} + ${#tl_key} ))
            tl_before="${tscan_done}${tl_prefix}${tl_key%%trust_level*}"
            tscan_done="${tscan_done}${tscan_m:0:tl_end}"
            tscan_m="${tscan_m:tl_end}"
            tscan_o="${tscan_o:tl_end}"
            # Policy scope is decided at this key's position, not for the
            # whole line: a pedigree-level trust_level written before a
            # same-line `policy = {` opener, or after the policy's closing
            # brace, is descriptive metadata.
            policy_scope "$tl_before" "$policy_depth_at_start"
            if [[ "$POLICY_OPEN" == "true" ]] \
               || [[ "$tl_before" =~ (^|[^A-Za-z0-9_])policy[[:space:]]*\.[[:space:]]*$ ]]; then
                if [[ "$tscan_o" =~ $value_re ]]; then
                    has_security_level=true
                    security_level_value="$(normalise_level "${BASH_REMATCH[0]}")"
                    security_level_line=$line_num
                    record_security_level "$security_level_value" "$line_num"
                fi
            fi
        done

        # Signature fields
        # Read from the quote-masked line, so `note: 'see signature: x'` is
        # text and not a signature field.
        if [[ "$masked" =~ (^|[[:space:]\{,])(signature|signature_required)[[:space:]]*[=:] ]]; then
            has_signature_field=true
        fi

        # Count braces outside quoted strings only: `description = "}"`
        # must not end a policy block early and hide a later trust_level.
        policy_scope "$masked" "$policy_depth_at_start"
        policy_depth=$POLICY_DEPTH
    done <<< "$syntax_content"

    if [[ "$has_pedigree" == "false" ]]; then
        report_issue "error" "$file" 1 \
            "Missing pedigree. K9 files need a pedigree section: 'pedigree = { ... }', a pedigree-schema merge, or (plain dialect) a 'metadata:' block"
    else
        if [[ "$has_pedigree_name" == "false" ]]; then
            report_issue "error" "$file" 1 \
                "Pedigree block missing 'name' field (in pedigree.metadata.name or pedigree.name)"
        fi

        if [[ "$has_pedigree_version" == "false" ]]; then
            report_issue "warning" "$file" 1 \
                "Pedigree block missing 'version' or 'schema_version' field"
        fi
    fi

    # --- Check 4: Security level validation ---
    # Every level the file declares is checked, not only the last one.
    local hunt_line=0
    if [[ "$has_security_level" == "true" ]]; then
        local i level level_line
        for i in "${!seen_levels[@]}"; do
            level="${seen_levels[$i]}"
            level_line="${seen_level_lines[$i]}"
            if [[ "$level" =~ ^\{\{.*\}\}$ ]]; then
                # Scaffold file: the level is a template placeholder to be
                # filled at instantiation time. Note it, but a template
                # cannot validate as concrete and flagging it every run just
                # trains people to ignore the gate.
                annotate "notice" "$file" "$level_line" \
                    "Security level is a template placeholder (${level}); skipping level validation"
                continue
            fi

            local level_valid=false
            for valid in $VALID_LEVELS; do
                if [[ "$level" == "$valid" ]]; then
                    level_valid=true
                    break
                fi
            done

            if [[ "$level_valid" == "false" ]]; then
                report_issue "error" "$file" "$level_line" \
                    "Invalid security level '${level}'. Must be one of: kennel, yard, hunt"
            elif [[ "$level" == "hunt" && "$hunt_line" -eq 0 ]]; then
                hunt_line="$level_line"
            fi
        done
    else
        if [[ "$has_pedigree" == "true" ]]; then
            report_issue "warning" "$file" 1 \
                "No security level (leash/security_level) found in pedigree block"
        fi
    fi

    # --- Check 5: Hunt-level signature requirement ---
    # Any Hunt level needs a signature, wherever it sits in the file.
    if [[ "$hunt_line" -ne 0 && "$has_signature_field" == "false" ]]; then
        report_issue "error" "$file" "$hunt_line" \
            "Hunt-level K9 file must include a 'signature' or 'signature_required' field"
    fi
}

# ---------------------------------------------------------------------------
# Main: discover and validate K9 files
# ---------------------------------------------------------------------------

echo "::group::K9 Configuration Validation"
echo "Scanning ${SCAN_PATH} for K9 files (.k9, .k9.ncl)..."
echo ""

# Find all K9 files, excluding .git and non-target paths.
mapfile -t k9_candidates < <(find "$SCAN_PATH" \( -name '*.k9' -o -name '*.k9.ncl' \) -not -path '*/.git/*' -type f | sort)

k9_files=()
FILES_SKIPPED=0
FILES_SKIPPED_PATH=0
FILES_SKIPPED_NON_CONTRACT=0
for file in "${k9_candidates[@]}"; do
    if path_ignored "$file"; then
        FILES_SKIPPED=$((FILES_SKIPPED + 1))
        FILES_SKIPPED_PATH=$((FILES_SKIPPED_PATH + 1))
        echo "::notice file=${file}::Skipped non-target K9 path"
        continue
    fi
    if ! is_pedigree_contract "$file"; then
        FILES_SKIPPED=$((FILES_SKIPPED + 1))
        FILES_SKIPPED_NON_CONTRACT=$((FILES_SKIPPED_NON_CONTRACT + 1))
        echo "::notice file=${file}::Skipped K9-suffixed file with no pedigree-contract signal"
        continue
    fi
    k9_files+=("$file")
done

if [[ $FILES_SKIPPED -gt 0 ]]; then
    echo "Skipped ${FILES_SKIPPED} non-target K9 file(s) (${FILES_SKIPPED_PATH} by path, ${FILES_SKIPPED_NON_CONTRACT} without a pedigree signal)"
    echo ""
fi

if [[ ${#k9_files[@]} -eq 0 ]]; then
    echo "::notice::No K9 files found in ${SCAN_PATH}"
    echo "files_scanned=0" >> "$GITHUB_OUTPUT" 2>/dev/null || true
    echo "files_skipped=${FILES_SKIPPED}" >> "$GITHUB_OUTPUT" 2>/dev/null || true
    echo "errors=0" >> "$GITHUB_OUTPUT" 2>/dev/null || true
    echo "warnings=0" >> "$GITHUB_OUTPUT" 2>/dev/null || true
    echo "::endgroup::"
    exit 0
fi

echo "Found ${#k9_files[@]} K9 file(s)"
echo ""

for file in "${k9_files[@]}"; do
    echo "  Validating: ${file}"
    validate_k9 "$file"
done

echo ""
echo "────────────────────────────────────────"
echo "Files scanned: ${FILES_SCANNED}"
echo "Files skipped: ${FILES_SKIPPED}"
echo "Errors:        ${ERRORS}"
echo "Warnings:      ${WARNINGS}"
echo "Strict mode:   ${STRICT}"
echo "────────────────────────────────────────"

# Write outputs for GitHub Actions
{
    echo "files_scanned=${FILES_SCANNED}"
    echo "files_skipped=${FILES_SKIPPED}"
    echo "errors=${ERRORS}"
    echo "warnings=${WARNINGS}"
} >> "$GITHUB_OUTPUT" 2>/dev/null || true

echo "::endgroup::"

# Exit with failure if errors were found
if [[ $ERRORS -gt 0 ]]; then
    echo "::error::K9 validation failed with ${ERRORS} error(s)"
    exit 1
fi

echo "K9 validation passed."
exit 0
