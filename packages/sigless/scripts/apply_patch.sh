#!/bin/sh
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
# apply_patch.sh - POSIX-sh hash-dispatched applier for the schema-2
# sigless TSV patch table (WIP/offline-only; not car-validated).
#
# The vendor head-unit rootfs has no python3, so the on-unit path uses this
# script with packages/sigless/patch_table.tsv.  It mirrors apply_patch.py:
# read-only by default (--dry-run is equivalent), writes only with --apply.
#
#   apply_patch.sh --table FILE --kind KIND [--binary PATH] [--fs-root DIR]
#                  [--apply|--dry-run]
#
# Dispatch is by (kind, sha256(binary)): already-patched -> exit 0, stock
# -> verify every expect_hex / already patch_hex site and the resulting
# patched_sha256 before writing; unknown hash or malformed table -> FAIL,
# exit 1, target untouched.

set -f
LC_ALL=C
umask 077
TAB=$(printf '\t')
CR=$(printf '\r')
TMP=""
ACTION="dry-run"

cleanup_tmp() {
    if [ -n "${TMP:-}" ]; then
        if [ -e "$TMP" ] || [ -L "$TMP" ]; then
            rm -f "$TMP" 2>/dev/null || true
        fi
    fi
}
trap 'cleanup_tmp' 0
trap 'cleanup_tmp; exit 130' 1 2 15

usage() {
    echo "usage: apply_patch.sh --table FILE --kind KIND [--binary PATH] [--fs-root DIR] [--apply|--dry-run]" >&2
    exit 2
}

fail_with() {
    # $1=error, $2=detail; emits key=value failure lines with known context.
    echo "status=FAIL"
    echo "error=$1"
    if [ -n "${2:-}" ]; then
        echo "detail=$2"
    fi
    echo "action=$ACTION"
    echo "kind=${KIND:-}"
    if [ -n "${TARGET:-}" ]; then
        echo "path=$TARGET"
    fi
    if [ -n "${HASH:-}" ]; then
        echo "sha256=$HASH"
    fi
    if [ -n "${SIZE:-}" ]; then
        echo "size=$SIZE"
    fi
    exit 1
}

# ---- CLI -------------------------------------------------------------------
TABLE=""
KIND=""
BINARY=""
FS_ROOT=""
APPLY=0
DRY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --table)
            [ $# -ge 2 ] || usage
            TABLE=$2
            shift 2
            ;;
        --table=*) TABLE=${1#*=}; shift ;;
        --kind)
            [ $# -ge 2 ] || usage
            KIND=$2
            shift 2
            ;;
        --kind=*) KIND=${1#*=}; shift ;;
        --binary)
            [ $# -ge 2 ] || usage
            BINARY=$2
            shift 2
            ;;
        --binary=*) BINARY=${1#*=}; shift ;;
        --fs-root)
            [ $# -ge 2 ] || usage
            FS_ROOT=$2
            shift 2
            ;;
        --fs-root=*) FS_ROOT=${1#*=}; shift ;;
        --apply) APPLY=1; shift ;;
        --dry-run) DRY=1; shift ;;
        -h|--help) usage ;;
        *) echo "apply_patch.sh: unknown option: $1" >&2; usage ;;
    esac
done
[ -n "$TABLE" ] || usage
[ -n "$KIND" ] || usage
if [ "$APPLY" = 1 ] && [ "$DRY" = 1 ]; then
    usage
fi
if [ "$APPLY" = 1 ]; then
    ACTION="apply"
fi

if [ ! -f "$TABLE" ] || [ ! -r "$TABLE" ]; then
    fail_with malformed-table "cannot read table $TABLE"
fi

# ---- validation helpers ----------------------------------------------------
valid_kind() {
    case "$1" in
        ''|*[!A-Za-z0-9_.-]*) return 1 ;;
    esac
    return 0
}

valid_path() {
    case "$1" in
        /*) ;;
        *) return 1 ;;
    esac
    case "/$1/" in
        *"/../"*) return 1 ;;
    esac
    return 0
}

is_hex64() {
    case "$1" in
        ''|*[!0-9a-f]*) return 1 ;;
    esac
    [ ${#1} -eq 64 ]
}

is_hex_even() {
    case "$1" in
        ''|*[!0-9a-f]*) return 1 ;;
    esac
    [ ${#1} -ge 2 ] || return 1
    [ $(( ${#1} % 2 )) -eq 0 ]
}

is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ ${#1} -le 12 ] || return 1
    case "$1" in
        0) return 0 ;;
        0*) return 1 ;;
        [1-9]*) return 0 ;;
        *) return 1 ;;
    esac
}

is_uint_pos() {
    is_uint "$1" || return 1
    [ "$1" != 0 ]
}

valid_octal() {
    _vo_s=$1
    [ -n "$_vo_s" ] || return 1
    while [ -n "$_vo_s" ]; do
        case "$_vo_s" in
            \\[0-7][0-7][0-7]*) _vo_s=${_vo_s#????} ;;
            *) return 1 ;;
        esac
    done
    return 0
}

# Split one TSV line on literal tabs, preserving empty fields and spaces.
# Sets SPLIT_NF and SPLIT_F1..SPLIT_F8.
split_line() {
    SPLIT_LINE=$1
    SPLIT_NF=0
    SPLIT_F1=""
    SPLIT_F2=""
    SPLIT_F3=""
    SPLIT_F4=""
    SPLIT_F5=""
    SPLIT_F6=""
    SPLIT_F7=""
    SPLIT_F8=""
    case "$SPLIT_LINE" in
        *"$CR"*) return 1 ;;
    esac
    _sl_rest=$SPLIT_LINE
    _sl_done=0
    while :; do
        SPLIT_NF=$((SPLIT_NF + 1))
        case "$_sl_rest" in
            *"$TAB"*)
                _sl_head=${_sl_rest%%"$TAB"*}
                _sl_rest=${_sl_rest#*"$TAB"}
                ;;
            *)
                _sl_head=$_sl_rest
                _sl_done=1
                ;;
        esac
        case "$SPLIT_NF" in
            1) SPLIT_F1=$_sl_head ;;
            2) SPLIT_F2=$_sl_head ;;
            3) SPLIT_F3=$_sl_head ;;
            4) SPLIT_F4=$_sl_head ;;
            5) SPLIT_F5=$_sl_head ;;
            6) SPLIT_F6=$_sl_head ;;
            7) SPLIT_F7=$_sl_head ;;
            8) SPLIT_F8=$_sl_head ;;
        esac
        if [ "$_sl_done" = 1 ]; then
            break
        fi
    done
    return 0
}

# Build the expected already-patched hex window: patch bytes + stock suffix.
make_already() {
    _ma_exp=$1
    _ma_pat=$2
    _ma_out=""
    while [ -n "$_ma_pat" ]; do
        _ma_out="${_ma_out}${_ma_pat%"${_ma_pat#??}"}"
        _ma_pat=${_ma_pat#??}
        _ma_exp=${_ma_exp#??}
    done
    printf '%s' "${_ma_out}${_ma_exp}"
}

# Safely create a new temp file from a template ending in XXXXXX; prints the
# path. Uses mktemp when available, else a umask-077 + noclobber fallback that
# never follows an existing symlink. Fails closed if no safe file is created.
safe_mktemp() {
    _sm_tpl=$1
    if command -v mktemp >/dev/null 2>&1; then
        _sm_out=$(mktemp "$_sm_tpl" 2>/dev/null) || _sm_out=""
        if [ -n "$_sm_out" ] && [ -f "$_sm_out" ] && [ ! -L "$_sm_out" ]; then
            printf '%s\n' "$_sm_out"
            return 0
        fi
        if [ -n "$_sm_out" ]; then
            rm -f "$_sm_out" 2>/dev/null || true
        fi
    fi
    case "$_sm_tpl" in
        *XXXXXX) _sm_base=${_sm_tpl%XXXXXX} ;;
        *) return 1 ;;
    esac
    _sm_i=0
    while [ "$_sm_i" -lt 100 ]; do
        _sm_cand="${_sm_base}$$.${_sm_i}"
        _sm_i=$((_sm_i + 1))
        if [ -e "$_sm_cand" ] || [ -L "$_sm_cand" ]; then
            continue
        fi
        if ( set -C; : > "$_sm_cand" ) 2>/dev/null; then
            if [ -f "$_sm_cand" ] && [ ! -L "$_sm_cand" ]; then
                printf '%s\n' "$_sm_cand"
                return 0
            fi
            rm -f "$_sm_cand" 2>/dev/null || true
        fi
    done
    return 1
}

entry_size_for() {
    _esf_k=$1
    _esf_s=$2
    while IFS= read -r _esf_line || [ -n "$_esf_line" ]; do
        split_line "$_esf_line" || return 1
        if [ "$SPLIT_F1" = "ENTRY" ] && [ "$SPLIT_F2" = "$_esf_k" ] &&
           [ "$SPLIT_F3" = "$_esf_s" ]; then
            printf '%s\n' "$SPLIT_F5"
            return 0
        fi
    done < "$TABLE"
    return 1
}

entry_has_patch() {
    _ehp_k=$1
    _ehp_s=$2
    while IFS= read -r _ehp_line || [ -n "$_ehp_line" ]; do
        split_line "$_ehp_line" || return 1
        if [ "$SPLIT_F1" = "PATCH" ] && [ "$SPLIT_F2" = "$_ehp_k" ] &&
           [ "$SPLIT_F3" = "$_ehp_s" ]; then
            return 0
        fi
    done < "$TABLE"
    return 1
}

count_patches() {
    _cp_k=$1
    _cp_s=$2
    _cp_n=0
    while IFS= read -r _cp_line || [ -n "$_cp_line" ]; do
        split_line "$_cp_line" || return 1
        if [ "$SPLIT_F1" = "PATCH" ] && [ "$SPLIT_F2" = "$_cp_k" ] &&
           [ "$SPLIT_F3" = "$_cp_s" ]; then
            _cp_n=$((_cp_n + 1))
        fi
    done < "$TABLE"
    printf '%s\n' "$_cp_n"
}

lookup_patched() {
    _lp_k=$1
    _lp_h=$2
    while IFS= read -r _lp_line || [ -n "$_lp_line" ]; do
        split_line "$_lp_line" || return 1
        if [ "$SPLIT_F1" = "ENTRY" ] && [ "$SPLIT_F2" = "$_lp_k" ] &&
           [ "$SPLIT_F4" = "$_lp_h" ]; then
            E_STOCK=$SPLIT_F3
            E_PATCHED=$SPLIT_F4
            E_SIZE=$SPLIT_F5
            E_FW=$SPLIT_F6
            E_VAL=$SPLIT_F7
            return 0
        fi
    done < "$TABLE"
    return 1
}

lookup_stock() {
    _ls_k=$1
    _ls_h=$2
    while IFS= read -r _ls_line || [ -n "$_ls_line" ]; do
        split_line "$_ls_line" || return 1
        if [ "$SPLIT_F1" = "ENTRY" ] && [ "$SPLIT_F2" = "$_ls_k" ] &&
           [ "$SPLIT_F3" = "$_ls_h" ]; then
            E_STOCK=$SPLIT_F3
            E_PATCHED=$SPLIT_F4
            E_SIZE=$SPLIT_F5
            E_FW=$SPLIT_F6
            E_VAL=$SPLIT_F7
            return 0
        fi
    done < "$TABLE"
    return 1
}

# ---- pass A: record layout, KIND definitions, duplicate kinds --------------
SEEN_KINDS=" "
KIND_COUNT=0
LINE=0
while IFS= read -r line || [ -n "$line" ]; do
    LINE=$((LINE + 1))
    if ! split_line "$line"; then
        fail_with malformed-table "line $LINE: malformed field layout"
    fi
    case "$SPLIT_F1" in
        KIND)
            [ "$SPLIT_NF" -eq 4 ] ||
                fail_with malformed-table "line $LINE: KIND needs 4 fields"
            valid_kind "$SPLIT_F2" ||
                fail_with malformed-table "line $LINE: invalid kind"
            [ -n "$SPLIT_F3" ] ||
                fail_with malformed-table "line $LINE: empty label"
            valid_path "$SPLIT_F4" ||
                fail_with malformed-table "line $LINE: invalid kind path"
            case "$SEEN_KINDS" in
                *" ${SPLIT_F2} "*)
                    fail_with malformed-table "line $LINE: duplicate kind ${SPLIT_F2}"
                    ;;
            esac
            SEEN_KINDS="$SEEN_KINDS${SPLIT_F2} "
            KIND_COUNT=$((KIND_COUNT + 1))
            ;;
        ENTRY)
            [ "$SPLIT_NF" -eq 7 ] ||
                fail_with malformed-table "line $LINE: ENTRY needs 7 fields"
            ;;
        PATCH)
            [ "$SPLIT_NF" -eq 8 ] ||
                fail_with malformed-table "line $LINE: PATCH needs 8 fields"
            ;;
        *)
            fail_with malformed-table "line $LINE: unknown record type"
            ;;
    esac
done < "$TABLE"
[ "$KIND_COUNT" -gt 0 ] || fail_with malformed-table "no KIND records in table"

# ---- pass B: validate all entries/patches, references, duplicates ----------
SEEN_ENTRIES=" "
LINE=0
while IFS= read -r line || [ -n "$line" ]; do
    LINE=$((LINE + 1))
    if ! split_line "$line"; then
        fail_with malformed-table "line $LINE: malformed field layout"
    fi
    case "$SPLIT_F1" in
        KIND)
            continue
            ;;
        ENTRY)
            vk=$SPLIT_F2
            vstock=$SPLIT_F3
            vpatched=$SPLIT_F4
            vsize=$SPLIT_F5
            vfw=$SPLIT_F6
            vval=$SPLIT_F7
            valid_kind "$vk" ||
                fail_with malformed-table "line $LINE: ENTRY invalid kind"
            case "$SEEN_KINDS" in
                *" $vk "*) ;;
                *) fail_with malformed-table "line $LINE: ENTRY references unknown kind $vk" ;;
            esac
            is_hex64 "$vstock" ||
                fail_with malformed-entry "line $LINE: invalid stock_sha256"
            is_hex64 "$vpatched" ||
                fail_with malformed-entry "line $LINE: invalid patched_sha256"
            is_uint_pos "$vsize" ||
                fail_with malformed-entry "line $LINE: invalid size"
            vkey="$vk|$vstock"
            case "$SEEN_ENTRIES" in
                *" $vkey "*)
                    fail_with malformed-entry "line $LINE: duplicate entry $vk/$vstock"
                    ;;
            esac
            SEEN_ENTRIES="$SEEN_ENTRIES$vkey "
            if ! entry_has_patch "$vk" "$vstock"; then
                fail_with malformed-entry "line $LINE: entry has no PATCH records"
            fi
            ;;
        PATCH)
            pk=$SPLIT_F2
            pstock=$SPLIT_F3
            pname=$SPLIT_F4
            poff=$SPLIT_F5
            pexp=$SPLIT_F6
            phex=$SPLIT_F7
            poct=$SPLIT_F8
            valid_kind "$pk" ||
                fail_with malformed-table "line $LINE: PATCH invalid kind"
            case "$SEEN_KINDS" in
                *" $pk "*) ;;
                *) fail_with malformed-table "line $LINE: PATCH references unknown kind $pk" ;;
            esac
            is_hex64 "$pstock" ||
                fail_with malformed-entry "line $LINE: PATCH invalid stock_sha256"
            [ -n "$pname" ] ||
                fail_with malformed-entry "line $LINE: PATCH empty name"
            is_uint "$poff" ||
                fail_with malformed-offset "line $LINE: invalid offset $poff"
            is_hex_even "$pexp" ||
                fail_with malformed-entry "line $LINE: PATCH invalid expect_hex"
            is_hex_even "$phex" ||
                fail_with malformed-entry "line $LINE: PATCH invalid patch_hex"
            valid_octal "$poct" ||
                fail_with malformed-entry "line $LINE: PATCH invalid patch_octal"
            [ ${#poct} -eq $(( ${#phex} * 2 )) ] ||
                fail_with malformed-entry "line $LINE: PATCH patch_octal length mismatch"
            dec=$(printf "$poct" | od -An -tx1 | tr -d ' \n') || dec=""
            [ "$dec" = "$phex" ] ||
                fail_with malformed-entry "line $LINE: PATCH patch_octal/patch_hex mismatch"
            psize=$(entry_size_for "$pk" "$pstock") ||
                fail_with malformed-entry "line $LINE: PATCH references unknown entry"
            exp_len=$(( ${#pexp} / 2 ))
            pat_len=$(( ${#phex} / 2 ))
            [ "$pat_len" -le "$exp_len" ] ||
                fail_with malformed-offset "line $LINE: patch longer than expect window"
            [ $(( poff + exp_len )) -le "$psize" ] ||
                fail_with malformed-offset "line $LINE: expect window exceeds binary size"
            [ $(( poff + pat_len )) -le "$psize" ] ||
                fail_with malformed-offset "line $LINE: patch exceeds binary size"
            ;;
    esac
done < "$TABLE"

# ---- resolve kind path and target -----------------------------------------
KIND_LABEL=""
KIND_PATH=""
while IFS= read -r line || [ -n "$line" ]; do
    split_line "$line" || fail_with malformed-table "table changed during read"
    if [ "$SPLIT_F1" = "KIND" ] && [ "$SPLIT_F2" = "$KIND" ]; then
        KIND_LABEL=$SPLIT_F3
        KIND_PATH=$SPLIT_F4
        break
    fi
done < "$TABLE"
if [ -z "$KIND_PATH" ]; then
    echo "status=FAIL"
    echo "error=unknown-kind"
    echo "detail=kind $KIND is not in the table"
    echo "action=$ACTION"
    echo "kind=$KIND"
    exit 1
fi

if [ -n "$BINARY" ]; then
    TARGET=$BINARY
else
    ROOT=${FS_ROOT:-/}
    while [ "${ROOT%/}" != "$ROOT" ]; do
        ROOT=${ROOT%/}
    done
    REL=${KIND_PATH#/}
    TARGET="${ROOT}/${REL}"
fi

if [ ! -e "$TARGET" ]; then
    fail_with read-error "cannot read target $TARGET"
fi
if [ -L "$TARGET" ] || [ ! -f "$TARGET" ]; then
    fail_with not-regular-file "$TARGET is not a regular file"
fi
if [ ! -r "$TARGET" ]; then
    fail_with read-error "cannot read target $TARGET"
fi

# Fail closed if we cannot inspect SMACK labels: a missing getfattr must not
# silently skip xattr preservation (both preflight/dry-run and --apply).
if ! command -v getfattr >/dev/null 2>&1; then
    fail_with metadata-error "getfattr unavailable; refusing to patch without reading SMACK xattrs"
fi

RAW_HASH=$(sha256sum < "$TARGET") || fail_with read-error "cannot hash $TARGET"
HASH=${RAW_HASH%% *}
is_hex64 "$HASH" || fail_with read-error "unexpected sha256 digest for $TARGET"
SIZE=$(stat -c%s "$TARGET") || fail_with read-error "cannot stat $TARGET"
is_uint_pos "$SIZE" || fail_with read-error "invalid size for $TARGET"

if lookup_patched "$KIND" "$HASH"; then
    if [ "$SIZE" != "$E_SIZE" ]; then
        fail_with malformed-entry "size $SIZE disagrees with table size $E_SIZE for patched hash"
    fi
    PATCHES=$(count_patches "$KIND" "$E_STOCK") || PATCHES=0
    echo "status=already-patched"
    echo "action=$ACTION"
    echo "kind=$KIND"
    echo "path=$TARGET"
    echo "sha256=$HASH"
    echo "size=$SIZE"
    echo "stock_sha256=$E_STOCK"
    echo "patched_sha256=$E_PATCHED"
    echo "firmware=$E_FW"
    echo "validation=$E_VAL"
    echo "patches=$PATCHES"
    exit 0
fi

if ! lookup_stock "$KIND" "$HASH"; then
    echo "status=FAIL"
    echo "error=unknown-binary"
    echo "action=$ACTION"
    echo "detail=no patch-table entry matches kind $KIND sha256 $HASH"
    echo "kind=$KIND"
    echo "path=$TARGET"
    echo "sha256=$HASH"
    echo "size=$SIZE"
    echo "hint=derive a patch-table entry for this exact binary per docs/10 (Ghidra runbook + REA read-only reverse engineering, maintainer-only) and re-run; unknown binaries are refused by the hash gate (docs/09)"
    exit 1
fi

if [ "$SIZE" != "$E_SIZE" ]; then
    fail_with malformed-entry "size $SIZE disagrees with table size $E_SIZE for stock hash"
fi

# ---- stage a work copy, verify windows, compute patched sha ----------------
MODE=""
OWNER=""
SMACK64_PRESENT=0
SMACK64=""
SMACK64EXEC_PRESENT=0
SMACK64EXEC=""
SMACK64MMAP_PRESENT=0
SMACK64MMAP=""
SMACK64TRANSMUTE_PRESENT=0
SMACK64TRANSMUTE=""
SMACK64IPIN_PRESENT=0
SMACK64IPIN=""
SMACK64IPOUT_PRESENT=0
SMACK64IPOUT=""
SMACK_ANY=0

if [ "$APPLY" = 1 ]; then
    MODE=$(stat -c%a "$TARGET" 2>/dev/null) ||
        fail_with metadata-error "cannot read mode of $TARGET"
    OWNER=$(stat -c%u:%g "$TARGET" 2>/dev/null) ||
        fail_with metadata-error "cannot read owner of $TARGET"
    if SMACK64=$(getfattr -n security.SMACK64 --only-values "$TARGET" 2>/dev/null); then
        SMACK64_PRESENT=1
        SMACK_ANY=1
    fi
    if SMACK64EXEC=$(getfattr -n security.SMACK64EXEC --only-values "$TARGET" 2>/dev/null); then
        SMACK64EXEC_PRESENT=1
        SMACK_ANY=1
    fi
    if SMACK64MMAP=$(getfattr -n security.SMACK64MMAP --only-values "$TARGET" 2>/dev/null); then
        SMACK64MMAP_PRESENT=1
        SMACK_ANY=1
    fi
    if SMACK64TRANSMUTE=$(getfattr -n security.SMACK64TRANSMUTE --only-values "$TARGET" 2>/dev/null); then
        SMACK64TRANSMUTE_PRESENT=1
        SMACK_ANY=1
    fi
    if SMACK64IPIN=$(getfattr -n security.SMACK64IPIN --only-values "$TARGET" 2>/dev/null); then
        SMACK64IPIN_PRESENT=1
        SMACK_ANY=1
    fi
    if SMACK64IPOUT=$(getfattr -n security.SMACK64IPOUT --only-values "$TARGET" 2>/dev/null); then
        SMACK64IPOUT_PRESENT=1
        SMACK_ANY=1
    fi
fi

case "$TARGET" in
    */*)
        TDIR=${TARGET%/*}
        [ -n "$TDIR" ] || TDIR="/"
        ;;
    *)
        TDIR="."
        ;;
esac
TBASE=${TARGET##*/}
if [ "$APPLY" = 1 ]; then
    case "$TDIR" in
        /) TMPTPL="/.${TBASE}.sigless.XXXXXX" ;;
        *) TMPTPL="${TDIR}/.${TBASE}.sigless.XXXXXX" ;;
    esac
else
    TMPROOT=${TMPDIR:-/tmp}
    while [ "${TMPROOT%/}" != "$TMPROOT" ]; do
        TMPROOT=${TMPROOT%/}
    done
    [ -n "$TMPROOT" ] || TMPROOT="/"
    case "$TMPROOT" in
        /) TMPTPL="/sigless.XXXXXX" ;;
        *) TMPTPL="${TMPROOT}/sigless.XXXXXX" ;;
    esac
fi
TMP=$(safe_mktemp "$TMPTPL") || {
    TMP=""
    fail_with write-error "cannot create safe temporary file for $TARGET"
}
if [ -z "$TMP" ]; then
    TMP=""
    fail_with write-error "cannot create safe temporary file for $TARGET"
fi

if [ "$APPLY" = 1 ]; then
    if ! cp -p "$TARGET" "$TMP" 2>/dev/null; then
        cleanup_tmp
        fail_with write-error "cannot create work copy $TMP"
    fi
else
    if ! cp "$TARGET" "$TMP" 2>/dev/null; then
        cleanup_tmp
        fail_with write-error "cannot create work copy $TMP"
    fi
fi

PATCHED_SITES=0
ALREADY_SITES=0
while IFS= read -r line || [ -n "$line" ]; do
    split_line "$line" || {
        cleanup_tmp
        fail_with malformed-table "table changed during apply"
    }
    [ "$SPLIT_F1" = "PATCH" ] || continue
    [ "$SPLIT_F2" = "$KIND" ] || continue
    [ "$SPLIT_F3" = "$E_STOCK" ] || continue
    pname=$SPLIT_F4
    poff=$SPLIT_F5
    pexp=$SPLIT_F6
    phex=$SPLIT_F7
    poct=$SPLIT_F8
    exp_len=$(( ${#pexp} / 2 ))
    cur=$(dd if="$TMP" bs=1 skip="$poff" count="$exp_len" 2>/dev/null |
          od -An -tx1 | tr -d ' \n')
    already=$(make_already "$pexp" "$phex")
    if [ "$cur" = "$already" ]; then
        ALREADY_SITES=$((ALREADY_SITES + 1))
        continue
    fi
    if [ "$cur" != "$pexp" ]; then
        cleanup_tmp
        fail_with unexpected-bytes "$pname at offset $poff: got $cur, want $pexp (or already $already)"
    fi
    if ! printf "$poct" | dd of="$TMP" bs=1 seek="$poff" conv=notrunc 2>/dev/null; then
        cleanup_tmp
        fail_with write-error "cannot write patch $pname at offset $poff"
    fi
    PATCHED_SITES=$((PATCHED_SITES + 1))
done < "$TABLE"

PATCHES=$(count_patches "$KIND" "$E_STOCK") || PATCHES=0
if [ "$PATCHES" -eq 0 ]; then
    cleanup_tmp
    fail_with malformed-entry "entry has no patch records"
fi

RAW_NEW=$(sha256sum < "$TMP") || {
    cleanup_tmp
    fail_with read-error "cannot hash work copy $TMP"
}
NEW_HASH=${RAW_NEW%% *}
if [ "$NEW_HASH" != "$E_PATCHED" ]; then
    cleanup_tmp
    fail_with patched-sha256-mismatch "patched sha256 $NEW_HASH != expected $E_PATCHED"
fi

if [ "$APPLY" = 1 ]; then
    TMP_OWNER=$(stat -c%u:%g "$TMP" 2>/dev/null) || {
        cleanup_tmp
        fail_with metadata-error "cannot read owner of work copy $TMP"
    }
    if [ "$TMP_OWNER" != "$OWNER" ]; then
        if ! chown "$OWNER" "$TMP" 2>/dev/null; then
            cleanup_tmp
            fail_with metadata-error "cannot preserve owner $OWNER on work copy"
        fi
    fi
    TMP_MODE=$(stat -c%a "$TMP" 2>/dev/null) || {
        cleanup_tmp
        fail_with metadata-error "cannot read mode of work copy $TMP"
    }
    if [ "$TMP_MODE" != "$MODE" ]; then
        if ! chmod "$MODE" "$TMP" 2>/dev/null; then
            cleanup_tmp
            fail_with metadata-error "cannot preserve mode $MODE on work copy"
        fi
    fi
    if [ "$SMACK_ANY" = 1 ]; then
        if ! command -v setfattr >/dev/null 2>&1; then
            cleanup_tmp
            fail_with metadata-error "setfattr unavailable while SMACK xattrs are present on $TARGET"
        fi
        if [ "$SMACK64_PRESENT" = 1 ]; then
            if ! setfattr -n security.SMACK64 -v "$SMACK64" "$TMP" 2>/dev/null; then
                cleanup_tmp
                fail_with metadata-error "cannot preserve xattr security.SMACK64"
            fi
        fi
        if [ "$SMACK64EXEC_PRESENT" = 1 ]; then
            if ! setfattr -n security.SMACK64EXEC -v "$SMACK64EXEC" "$TMP" 2>/dev/null; then
                cleanup_tmp
                fail_with metadata-error "cannot preserve xattr security.SMACK64EXEC"
            fi
        fi
        if [ "$SMACK64MMAP_PRESENT" = 1 ]; then
            if ! setfattr -n security.SMACK64MMAP -v "$SMACK64MMAP" "$TMP" 2>/dev/null; then
                cleanup_tmp
                fail_with metadata-error "cannot preserve xattr security.SMACK64MMAP"
            fi
        fi
        if [ "$SMACK64TRANSMUTE_PRESENT" = 1 ]; then
            if ! setfattr -n security.SMACK64TRANSMUTE -v "$SMACK64TRANSMUTE" "$TMP" 2>/dev/null; then
                cleanup_tmp
                fail_with metadata-error "cannot preserve xattr security.SMACK64TRANSMUTE"
            fi
        fi
        if [ "$SMACK64IPIN_PRESENT" = 1 ]; then
            if ! setfattr -n security.SMACK64IPIN -v "$SMACK64IPIN" "$TMP" 2>/dev/null; then
                cleanup_tmp
                fail_with metadata-error "cannot preserve xattr security.SMACK64IPIN"
            fi
        fi
        if [ "$SMACK64IPOUT_PRESENT" = 1 ]; then
            if ! setfattr -n security.SMACK64IPOUT -v "$SMACK64IPOUT" "$TMP" 2>/dev/null; then
                cleanup_tmp
                fail_with metadata-error "cannot preserve xattr security.SMACK64IPOUT"
            fi
        fi
    fi
    if ! mv -f "$TMP" "$TARGET" 2>/dev/null; then
        cleanup_tmp
        fail_with write-error "cannot rename $TMP over $TARGET"
    fi
    TMP=""
    sync 2>/dev/null || true
    STATUS=patched
else
    if ! rm -f "$TMP" 2>/dev/null; then
        cleanup_tmp
        fail_with write-error "cannot remove work copy $TMP"
    fi
    TMP=""
    STATUS=would-patch
fi

echo "status=$STATUS"
echo "action=$ACTION"
echo "kind=$KIND"
echo "path=$TARGET"
echo "sha256=$HASH"
echo "size=$SIZE"
echo "stock_sha256=$E_STOCK"
echo "patched_sha256=$NEW_HASH"
echo "firmware=$E_FW"
echo "validation=$E_VAL"
echo "patches=$PATCHES"
echo "patched_sites=$PATCHED_SITES"
echo "already_patched_sites=$ALREADY_SITES"
exit 0
