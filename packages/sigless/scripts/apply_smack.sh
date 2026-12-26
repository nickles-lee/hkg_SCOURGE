#!/bin/sh
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
# apply_smack.sh - POSIX-sh DeSMACK applier for the schema-1 smack TSV table
# (WIP/offline-only; not car-validated).
#
# The vendor head-unit rootfs has no python3 and busybox awk fails on 260128,
# so this on-unit applier uses only POSIX sh plus busybox/coreutils tools
# (sha256sum, cmp, wc, head, tail, tr, printf, mv, stat, chown, chmod,
# getfattr, setfattr, mktemp, rm, sync).  It mirrors the manager built-in
# gates contract without calling scourge-pkg apply-builtin (which enforces
# the Park gate and has no vehicle provider on a fresh foreign root).
#
#   apply_smack.sh --table FILE --fs-root DIR [--apply|--dry-run]
#
# Dispatch is by the script's sha256 + exact old/new line blocks from the
# table: stock script -> replace each old block with new + create the flag,
# patched script + flag -> already-permissive, patched script without flag
# -> create the flag. Unknown states/hashes/flags fail closed with no writes.

set -f
LC_ALL=C
umask 077
TAB=$(printf '\t')
CR=$(printf '\r')
ACTION="dry-run"
TMP_FILES=""
SLICE_FILE=""
DECODED_TMP=""
CREATED_TMP=""
STAGED_SCRIPT=""
STAGED_FLAG=""
SCRIPT_PATH=""
FLAG_PATH=""
SCRIPT_SHA=""

cleanup_tmp_files() {
    if [ -n "${TMP_FILES:-}" ]; then
        printf '%s' "$TMP_FILES" | while IFS= read -r _ct; do
            if [ -n "$_ct" ]; then
                if [ -e "$_ct" ] || [ -L "$_ct" ]; then
                    rm -f "$_ct" 2>/dev/null || true
                fi
            fi
        done
    fi
}
trap 'cleanup_tmp_files' 0
trap 'cleanup_tmp_files; exit 130' 1 2 15

usage() {
    echo "usage: apply_smack.sh --table FILE --fs-root DIR [--apply|--dry-run]" >&2
    exit 2
}

fail_with() {
    # $1=error, $2=detail; key=value output with known context.
    echo "status=FAIL"
    echo "error=$1"
    if [ -n "${2:-}" ]; then
        echo "detail=$2"
    fi
    echo "action=$ACTION"
    if [ -n "${SCRIPT_PATH:-}" ]; then
        echo "script=$SCRIPT_PATH"
    fi
    if [ -n "${FLAG_PATH:-}" ]; then
        echo "flag=$FLAG_PATH"
    fi
    if [ -n "${SCRIPT_SHA:-}" ]; then
        echo "sha256=$SCRIPT_SHA"
    fi
    exit 1
}

fail_unknown_smack() {
    echo "status=FAIL"
    echo "error=unknown-smack"
    if [ -n "${1:-}" ]; then
        echo "detail=$1"
    fi
    echo "action=$ACTION"
    echo "script=$SCRIPT_PATH"
    echo "flag=$FLAG_PATH"
    echo "sha256=$SCRIPT_SHA"
    echo "hint=derive a smack table entry for this exact smack_setup.sh per docs/10 (Ghidra runbook + REA read-only reverse engineering, maintainer-only); unknown smack states are refused by the hash gate (docs/09)"
    exit 1
}

emit_success() {
    echo "status=$1"
    echo "action=$ACTION"
    echo "script=$SCRIPT_PATH"
    echo "flag=$FLAG_PATH"
    echo "sha256=$SCRIPT_SHA"
}

# ---- validation helpers ----------------------------------------------------
valid_path() {
    case "$1" in
        /*) ;;
        *) return 1 ;;
    esac
    [ "$1" != "/" ] || return 1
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
split_line() {
    SPLIT_LINE=$1
    SPLIT_NF=0
    SPLIT_F1=""
    SPLIT_F2=""
    SPLIT_F3=""
    SPLIT_F4=""
    SPLIT_F5=""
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
        esac
        if [ "$_sl_done" = 1 ]; then
            break
        fi
    done
    return 0
}

# Safely create a new temp file from a template ending in XXXXXX; prints the
# path. Uses mktemp when available, else umask-077 + noclobber (never follows
# an existing symlink). Fails closed if no safe file is created.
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

# Create a tracked temp file; sets CREATED_TMP and appends to cleanup list.
make_temp() {
    _mt_tpl=$1
    CREATED_TMP=$(safe_mktemp "$_mt_tpl") || {
        CREATED_TMP=""
        return 1
    }
    if [ -z "$CREATED_TMP" ] || [ ! -f "$CREATED_TMP" ] ||
       [ -L "$CREATED_TMP" ]; then
        if [ -n "$CREATED_TMP" ]; then
            rm -f "$CREATED_TMP" 2>/dev/null || true
        fi
        CREATED_TMP=""
        return 1
    fi
    TMP_FILES="${TMP_FILES}${CREATED_TMP}
"
    return 0
}

decode_to_temp() {
    _dtt_oct=$1
    if ! make_temp "$TMP_TEMPLATE"; then
        fail_with write-error "cannot create temp file for decoded table bytes"
    fi
    DECODED_TMP=$CREATED_TMP
    if ! printf "$_dtt_oct" > "$DECODED_TMP" 2>/dev/null; then
        fail_with write-error "cannot decode octal table bytes"
    fi
}

# Count line-aligned occurrences of block file B in target file T using
# wc -l + head/tail + cmp. Sets BLK_COUNT and BLK_FIRST (1-based line).
count_block() {
    BLK_COUNT=0
    BLK_FIRST=0
    _cb_target=$1
    _cb_block=$2
    _cb_total=$(wc -l < "$_cb_target" 2>/dev/null | tr -d ' \t') || return 1
    _cb_blines=$(wc -l < "$_cb_block" 2>/dev/null | tr -d ' \t') || return 1
    case "$_cb_total" in
        ''|*[!0-9]*) return 1 ;;
    esac
    case "$_cb_blines" in
        ''|*[!0-9]*) return 1 ;;
    esac
    if [ "$_cb_blines" -le 0 ]; then
        return 0
    fi
    if [ "$_cb_total" -lt "$_cb_blines" ]; then
        return 0
    fi
    _cb_last=$((_cb_total - _cb_blines + 1))
    _cb_i=1
    while [ "$_cb_i" -le "$_cb_last" ]; do
        _cb_end=$((_cb_i + _cb_blines - 1))
        if ! head -n "$_cb_end" "$_cb_target" 2>/dev/null |
             tail -n "$_cb_blines" > "$SLICE_FILE"; then
            return 1
        fi
        if cmp -s "$SLICE_FILE" "$_cb_block"; then
            BLK_COUNT=$((BLK_COUNT + 1))
            if [ "$BLK_FIRST" -eq 0 ]; then
                BLK_FIRST=$_cb_i
            fi
        fi
        _cb_i=$((_cb_i + 1))
    done
    return 0
}

# ---- CLI -------------------------------------------------------------------
TABLE=""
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
        --fs-root)
            [ $# -ge 2 ] || usage
            FS_ROOT=$2
            shift 2
            ;;
        --fs-root=*) FS_ROOT=${1#*=}; shift ;;
        --apply) APPLY=1; shift ;;
        --dry-run) DRY=1; shift ;;
        -h|--help) usage ;;
        *) echo "apply_smack.sh: unknown option: $1" >&2; usage ;;
    esac
done
[ -n "$TABLE" ] || usage
[ -n "$FS_ROOT" ] || usage
if [ "$APPLY" = 1 ] && [ "$DRY" = 1 ]; then
    usage
fi
if [ "$APPLY" = 1 ]; then
    ACTION="apply"
fi

if [ ! -f "$TABLE" ] || [ ! -r "$TABLE" ]; then
    fail_with malformed-table "cannot read table $TABLE"
fi

# ---- parse and validate the whole TSV fail-closed --------------------------
SCRIPT_REL=""
FLAG_REL=""
PROVISIONED=""
STOCK_SHA256=""
FLAG_OCTAL=""
SEEN_SCRIPT=0
SEEN_FLAG=0
SEEN_PROV=0
SEEN_STOCK=0
SEEN_FLAGOCT=0
SEEN_LABELS="|"
REPL_COUNT=0
LINE=0
while IFS= read -r line || [ -n "$line" ]; do
    LINE=$((LINE + 1))
    if ! split_line "$line"; then
        fail_with malformed-table "line $LINE: malformed field layout"
    fi
    case "$SPLIT_F1" in
        SCRIPT)
            [ "$SPLIT_NF" -eq 2 ] ||
                fail_with malformed-table "line $LINE: SCRIPT needs 2 fields"
            [ "$SEEN_SCRIPT" -eq 0 ] ||
                fail_with malformed-table "line $LINE: duplicate SCRIPT"
            valid_path "$SPLIT_F2" ||
                fail_with malformed-table "line $LINE: invalid SCRIPT path"
            SCRIPT_REL=$SPLIT_F2
            SEEN_SCRIPT=1
            ;;
        FLAG)
            [ "$SPLIT_NF" -eq 2 ] ||
                fail_with malformed-table "line $LINE: FLAG needs 2 fields"
            [ "$SEEN_FLAG" -eq 0 ] ||
                fail_with malformed-table "line $LINE: duplicate FLAG"
            valid_path "$SPLIT_F2" ||
                fail_with malformed-table "line $LINE: invalid FLAG path"
            FLAG_REL=$SPLIT_F2
            SEEN_FLAG=1
            ;;
        PROVISIONED)
            [ "$SPLIT_NF" -eq 2 ] ||
                fail_with malformed-table "line $LINE: PROVISIONED needs 2 fields"
            [ "$SEEN_PROV" -eq 0 ] ||
                fail_with malformed-table "line $LINE: duplicate PROVISIONED"
            case "$SPLIT_F2" in
                0|1) ;;
                *) fail_with malformed-table "line $LINE: PROVISIONED must be 0 or 1" ;;
            esac
            PROVISIONED=$SPLIT_F2
            SEEN_PROV=1
            ;;
        STOCK_SHA256)
            [ "$SPLIT_NF" -eq 2 ] ||
                fail_with malformed-table "line $LINE: STOCK_SHA256 needs 2 fields"
            [ "$SEEN_STOCK" -eq 0 ] ||
                fail_with malformed-table "line $LINE: duplicate STOCK_SHA256"
            if [ -n "$SPLIT_F2" ]; then
                is_hex64 "$SPLIT_F2" ||
                    fail_with malformed-table "line $LINE: invalid STOCK_SHA256"
            fi
            STOCK_SHA256=$SPLIT_F2
            SEEN_STOCK=1
            ;;
        FLAG_OCTAL)
            [ "$SPLIT_NF" -eq 2 ] ||
                fail_with malformed-table "line $LINE: FLAG_OCTAL needs 2 fields"
            [ "$SEEN_FLAGOCT" -eq 0 ] ||
                fail_with malformed-table "line $LINE: duplicate FLAG_OCTAL"
            valid_octal "$SPLIT_F2" ||
                fail_with malformed-table "line $LINE: invalid FLAG_OCTAL"
            FLAG_OCTAL=$SPLIT_F2
            SEEN_FLAGOCT=1
            ;;
        REPL)
            [ "$SPLIT_NF" -eq 4 ] ||
                fail_with malformed-table "line $LINE: REPL needs 4 fields"
            [ -n "$SPLIT_F2" ] ||
                fail_with malformed-table "line $LINE: empty REPL label"
            case "$SPLIT_F2" in
                *"|"*)
                    fail_with malformed-table "line $LINE: invalid '|' in REPL label"
                    ;;
            esac
            case "$SEEN_LABELS" in
                *"|$SPLIT_F2|"*)
                    fail_with malformed-table "line $LINE: duplicate REPL label"
                    ;;
            esac
            SEEN_LABELS="${SEEN_LABELS}${SPLIT_F2}|"
            valid_octal "$SPLIT_F3" ||
                fail_with malformed-table "line $LINE: invalid REPL old octal"
            valid_octal "$SPLIT_F4" ||
                fail_with malformed-table "line $LINE: invalid REPL new octal"
            REPL_COUNT=$((REPL_COUNT + 1))
            ;;
        *)
            fail_with malformed-table "line $LINE: unknown record type"
            ;;
    esac
done < "$TABLE"

[ "$SEEN_SCRIPT" -eq 1 ] || fail_with malformed-table "missing SCRIPT record"
[ "$SEEN_FLAG" -eq 1 ] || fail_with malformed-table "missing FLAG record"
[ "$SEEN_PROV" -eq 1 ] || fail_with malformed-table "missing PROVISIONED record"
[ "$SEEN_STOCK" -eq 1 ] || fail_with malformed-table "missing STOCK_SHA256 record"
[ "$SEEN_FLAGOCT" -eq 1 ] || fail_with malformed-table "missing FLAG_OCTAL record"
[ "$REPL_COUNT" -ge 1 ] || fail_with malformed-table "no REPL records"
if [ "$PROVISIONED" = "1" ]; then
    [ -n "$STOCK_SHA256" ] ||
        fail_with malformed-table "provisioned table requires STOCK_SHA256"
fi

SCRIPT_PATH=$SCRIPT_REL
FLAG_PATH=$FLAG_REL

# Require xattr tools in both modes before any writes/preflight pass.
if ! command -v getfattr >/dev/null 2>&1; then
    fail_with metadata-error "getfattr unavailable; refusing to patch without reading SMACK xattrs"
fi
if ! command -v setfattr >/dev/null 2>&1; then
    fail_with metadata-error "setfattr unavailable; refusing to patch without preserving SMACK xattrs"
fi

if [ "$PROVISIONED" != "1" ]; then
    fail_with unprovisioned "smack_permissive not provisioned (record-at-build)"
fi

# Resolve fs-root paths.
ROOT=$FS_ROOT
while [ "${ROOT%/}" != "$ROOT" ]; do
    ROOT=${ROOT%/}
done
SCRIPT_PATH="${ROOT}${SCRIPT_REL}"
FLAG_PATH="${ROOT}${FLAG_REL}"

if [ ! -e "$SCRIPT_PATH" ]; then
    fail_with read-error "target script missing: $SCRIPT_PATH"
fi
if [ -L "$SCRIPT_PATH" ] || [ ! -f "$SCRIPT_PATH" ]; then
    fail_with not-regular-file "$SCRIPT_PATH is not a regular file"
fi
if [ ! -r "$SCRIPT_PATH" ]; then
    fail_with read-error "cannot read target script $SCRIPT_PATH"
fi

RAW_SHA=$(sha256sum < "$SCRIPT_PATH") || fail_with read-error "cannot hash $SCRIPT_PATH"
SCRIPT_SHA=${RAW_SHA%% *}
is_hex64 "$SCRIPT_SHA" || fail_with read-error "unexpected sha256 digest for $SCRIPT_PATH"

TMPROOT=${TMPDIR:-/tmp}
while [ "${TMPROOT%/}" != "$TMPROOT" ]; do
    TMPROOT=${TMPROOT%/}
done
[ -n "$TMPROOT" ] || TMPROOT="/"
case "$TMPROOT" in
    /) TMP_TEMPLATE="/sigless-smack.XXXXXX" ;;
    *) TMP_TEMPLATE="${TMPROOT}/sigless-smack.XXXXXX" ;;
esac

make_temp "$TMP_TEMPLATE" || fail_with write-error "cannot create temp file for block scan"
SLICE_FILE=$CREATED_TMP
decode_to_temp "$FLAG_OCTAL"
FLAG_REF_TMP=$DECODED_TMP

# ---- flag content state ----------------------------------------------------
if [ ! -e "$FLAG_PATH" ] && [ ! -L "$FLAG_PATH" ]; then
    FLAG_STATE=missing
elif [ -L "$FLAG_PATH" ] || [ ! -f "$FLAG_PATH" ]; then
    fail_with unknown-flag "flag exists but is not a regular file: $FLAG_PATH"
elif cmp -s "$FLAG_PATH" "$FLAG_REF_TMP"; then
    FLAG_STATE=ok
else
    fail_with unknown-flag "flag content differs from pinned flag_text: $FLAG_PATH"
fi

# ---- script block/hash state ----------------------------------------------
detect_state() {
    _ds_all_old=1
    _ds_all_new=1
    while IFS= read -r _ds_line || [ -n "$_ds_line" ]; do
        split_line "$_ds_line" || fail_with malformed-table "table changed during state check"
        [ "$SPLIT_F1" = "REPL" ] || continue
        _ds_label=$SPLIT_F2
        decode_to_temp "$SPLIT_F3"
        _ds_old=$DECODED_TMP
        decode_to_temp "$SPLIT_F4"
        _ds_new=$DECODED_TMP
        count_block "$SCRIPT_PATH" "$_ds_old" ||
            fail_with read-error "cannot scan script for old blocks"
        _ds_old_n=$BLK_COUNT
        count_block "$SCRIPT_PATH" "$_ds_new" ||
            fail_with read-error "cannot scan script for new blocks"
        _ds_new_n=$BLK_COUNT
        if [ "$_ds_old_n" -gt 1 ] || [ "$_ds_new_n" -gt 1 ]; then
            fail_unknown_smack "replacement $_ds_label occurs more than once (old=$_ds_old_n new=$_ds_new_n)"
        fi
        if [ "$_ds_old_n" -eq 0 ] && [ "$_ds_new_n" -eq 0 ]; then
            fail_unknown_smack "replacement $_ds_label matches neither old nor new block"
        fi
        if [ "$_ds_old_n" -eq 1 ] && [ "$_ds_new_n" -eq 1 ]; then
            fail_unknown_smack "replacement $_ds_label has both old and new blocks"
        fi
        if [ "$_ds_old_n" -ne 1 ] || [ "$_ds_new_n" -ne 0 ]; then
            _ds_all_old=0
        fi
        if [ "$_ds_new_n" -ne 1 ] || [ "$_ds_old_n" -ne 0 ]; then
            _ds_all_new=0
        fi
    done < "$TABLE"
    if [ "$_ds_all_old" = 1 ] && [ "$SCRIPT_SHA" = "$STOCK_SHA256" ]; then
        DESMACK_STATE=stock
    elif [ "$_ds_all_new" = 1 ]; then
        DESMACK_STATE=patched
    else
        fail_unknown_smack "script $SCRIPT_PATH (sha256 $SCRIPT_SHA) matches neither the pinned stock hash with old blocks nor the patched new blocks"
    fi
}
detect_state

# ---- statuses --------------------------------------------------------------
if [ "$DESMACK_STATE" = "patched" ] && [ "$FLAG_STATE" = "ok" ]; then
    emit_success already-permissive
    exit 0
fi

if [ "$APPLY" != 1 ]; then
    emit_success would-apply
    exit 0
fi

# Create the flag atomically in its directory (mode 0644, exact flag_text).
create_flag_temp() {
    _cft_dir=${FLAG_PATH%/*}
    [ -n "$_cft_dir" ] || _cft_dir="/"
    _cft_base=${FLAG_PATH##*/}
    case "$_cft_dir" in
        /) _cft_tpl="/.${_cft_base}.sigless.XXXXXX" ;;
        *) _cft_tpl="${_cft_dir}/.${_cft_base}.sigless.XXXXXX" ;;
    esac
    make_temp "$_cft_tpl" ||
        fail_with write-error "cannot create temp file in $_cft_dir for flag"
    STAGED_FLAG=$CREATED_TMP
    if ! printf "$FLAG_OCTAL" > "$STAGED_FLAG" 2>/dev/null; then
        fail_with write-error "cannot write flag content to $STAGED_FLAG"
    fi
    if ! cmp -s "$STAGED_FLAG" "$FLAG_REF_TMP"; then
        fail_with write-error "flag temp content verification failed"
    fi
    if ! chmod 0644 "$STAGED_FLAG" 2>/dev/null; then
        fail_with metadata-error "cannot set flag mode 0644"
    fi
    _cft_mode=$(stat -c%a "$STAGED_FLAG" 2>/dev/null) ||
        fail_with metadata-error "cannot stat flag temp mode"
    if [ "$_cft_mode" != "644" ]; then
        fail_with metadata-error "flag temp mode is $_cft_mode (want 644)"
    fi
}

if [ "$DESMACK_STATE" = "patched" ]; then
    # Flag missing + script already patched: only create the flag.
    create_flag_temp
    if ! mv -f "$STAGED_FLAG" "$FLAG_PATH" 2>/dev/null; then
        fail_with write-error "cannot create flag $FLAG_PATH"
    fi
    STAGED_FLAG=""
    sync 2>/dev/null || true
    emit_success applied
    exit 0
fi

# ---- stock apply: stage patched script + optional flag, then commit --------
MODE=$(stat -c%a "$SCRIPT_PATH" 2>/dev/null) ||
    fail_with metadata-error "cannot read mode of $SCRIPT_PATH"
OWNER=$(stat -c%u:%g "$SCRIPT_PATH" 2>/dev/null) ||
    fail_with metadata-error "cannot read owner of $SCRIPT_PATH"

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
if SMACK64=$(getfattr -n security.SMACK64 --only-values "$SCRIPT_PATH" 2>/dev/null); then
    SMACK64_PRESENT=1
    SMACK_ANY=1
fi
if SMACK64EXEC=$(getfattr -n security.SMACK64EXEC --only-values "$SCRIPT_PATH" 2>/dev/null); then
    SMACK64EXEC_PRESENT=1
    SMACK_ANY=1
fi
if SMACK64MMAP=$(getfattr -n security.SMACK64MMAP --only-values "$SCRIPT_PATH" 2>/dev/null); then
    SMACK64MMAP_PRESENT=1
    SMACK_ANY=1
fi
if SMACK64TRANSMUTE=$(getfattr -n security.SMACK64TRANSMUTE --only-values "$SCRIPT_PATH" 2>/dev/null); then
    SMACK64TRANSMUTE_PRESENT=1
    SMACK_ANY=1
fi
if SMACK64IPIN=$(getfattr -n security.SMACK64IPIN --only-values "$SCRIPT_PATH" 2>/dev/null); then
    SMACK64IPIN_PRESENT=1
    SMACK_ANY=1
fi
if SMACK64IPOUT=$(getfattr -n security.SMACK64IPOUT --only-values "$SCRIPT_PATH" 2>/dev/null); then
    SMACK64IPOUT_PRESENT=1
    SMACK_ANY=1
fi

SCRIPT_DIR=${SCRIPT_PATH%/*}
[ -n "$SCRIPT_DIR" ] || SCRIPT_DIR="/"
SCRIPT_BASE=${SCRIPT_PATH##*/}
case "$SCRIPT_DIR" in
    /) SCRIPT_TEMPLATE="/.${SCRIPT_BASE}.sigless.XXXXXX" ;;
    *) SCRIPT_TEMPLATE="${SCRIPT_DIR}/.${SCRIPT_BASE}.sigless.XXXXXX" ;;
esac

build_patched_script_temp() {
    _bps_cur=$SCRIPT_PATH
    while IFS= read -r _bps_line || [ -n "$_bps_line" ]; do
        split_line "$_bps_line" || fail_with malformed-table "table changed during apply"
        [ "$SPLIT_F1" = "REPL" ] || continue
        _bps_label=$SPLIT_F2
        decode_to_temp "$SPLIT_F3"
        _bps_old=$DECODED_TMP
        decode_to_temp "$SPLIT_F4"
        _bps_new=$DECODED_TMP
        count_block "$_bps_cur" "$_bps_old" ||
            fail_with read-error "cannot scan current script for old blocks"
        if [ "$BLK_COUNT" -ne 1 ]; then
            fail_unknown_smack "replacement $_bps_label: expected one old block while applying, found $BLK_COUNT"
        fi
        _bps_start=$BLK_FIRST
        _bps_total=$(wc -l < "$_bps_cur" 2>/dev/null | tr -d ' \t') ||
            fail_with read-error "cannot count lines in $_bps_cur"
        _bps_blines=$(wc -l < "$_bps_old" 2>/dev/null | tr -d ' \t') ||
            fail_with read-error "cannot count lines in replacement block"
        _bps_prefix=$((_bps_start - 1))
        _bps_tail_from=$((_bps_start + _bps_blines))
        make_temp "$SCRIPT_TEMPLATE" ||
            fail_with write-error "cannot create temp file in $SCRIPT_DIR"
        _bps_next=$CREATED_TMP
        if [ "$_bps_prefix" -gt 0 ]; then
            if ! head -n "$_bps_prefix" "$_bps_cur" > "$_bps_next" 2>/dev/null; then
                fail_with write-error "cannot write prefix for $_bps_label replacement"
            fi
        else
            if ! : > "$_bps_next" 2>/dev/null; then
                fail_with write-error "cannot initialize temp for $_bps_label replacement"
            fi
        fi
        _bps_new_bytes=$(wc -c < "$_bps_new" 2>/dev/null | tr -d ' \t') ||
            fail_with read-error "cannot count bytes in replacement block"
        if [ "$_bps_new_bytes" -gt 0 ]; then
            if ! head -c "$_bps_new_bytes" "$_bps_new" >> "$_bps_next" 2>/dev/null; then
                fail_with write-error "cannot write new block for $_bps_label replacement"
            fi
        fi
        if [ "$_bps_tail_from" -le "$_bps_total" ]; then
            if ! tail -n "+$_bps_tail_from" "$_bps_cur" >> "$_bps_next" 2>/dev/null; then
                fail_with write-error "cannot write suffix for $_bps_label replacement"
            fi
        fi
        _bps_cur=$_bps_next
    done < "$TABLE"
    STAGED_SCRIPT=$_bps_cur
}
build_patched_script_temp

verify_patched_script() {
    while IFS= read -r _vps_line || [ -n "$_vps_line" ]; do
        split_line "$_vps_line" || fail_with malformed-table "table changed during verification"
        [ "$SPLIT_F1" = "REPL" ] || continue
        _vps_label=$SPLIT_F2
        decode_to_temp "$SPLIT_F3"
        _vps_old=$DECODED_TMP
        decode_to_temp "$SPLIT_F4"
        _vps_new=$DECODED_TMP
        count_block "$STAGED_SCRIPT" "$_vps_old" ||
            fail_with read-error "cannot scan staged script for old blocks"
        if [ "$BLK_COUNT" -ne 0 ]; then
            fail_with verify-failed "staged script still contains old block for $_vps_label"
        fi
        count_block "$STAGED_SCRIPT" "$_vps_new" ||
            fail_with read-error "cannot scan staged script for new blocks"
        if [ "$BLK_COUNT" -ne 1 ]; then
            fail_with verify-failed "staged script has $BLK_COUNT new blocks for $_vps_label (want 1)"
        fi
    done < "$TABLE"
}
verify_patched_script

preserve_script_metadata() {
    _psm_owner=$(stat -c%u:%g "$STAGED_SCRIPT" 2>/dev/null) ||
        fail_with metadata-error "cannot read owner of staged script"
    if [ "$_psm_owner" != "$OWNER" ]; then
        if ! chown "$OWNER" "$STAGED_SCRIPT" 2>/dev/null; then
            fail_with metadata-error "cannot preserve owner $OWNER on staged script"
        fi
    fi
    _psm_mode=$(stat -c%a "$STAGED_SCRIPT" 2>/dev/null) ||
        fail_with metadata-error "cannot read mode of staged script"
    if [ "$_psm_mode" != "$MODE" ]; then
        if ! chmod "$MODE" "$STAGED_SCRIPT" 2>/dev/null; then
            fail_with metadata-error "cannot preserve mode $MODE on staged script"
        fi
    fi
    if [ "$SMACK_ANY" = 1 ]; then
        if [ "$SMACK64_PRESENT" = 1 ]; then
            setfattr -n security.SMACK64 -v "$SMACK64" "$STAGED_SCRIPT" 2>/dev/null ||
                fail_with metadata-error "cannot preserve xattr security.SMACK64"
        fi
        if [ "$SMACK64EXEC_PRESENT" = 1 ]; then
            setfattr -n security.SMACK64EXEC -v "$SMACK64EXEC" "$STAGED_SCRIPT" 2>/dev/null ||
                fail_with metadata-error "cannot preserve xattr security.SMACK64EXEC"
        fi
        if [ "$SMACK64MMAP_PRESENT" = 1 ]; then
            setfattr -n security.SMACK64MMAP -v "$SMACK64MMAP" "$STAGED_SCRIPT" 2>/dev/null ||
                fail_with metadata-error "cannot preserve xattr security.SMACK64MMAP"
        fi
        if [ "$SMACK64TRANSMUTE_PRESENT" = 1 ]; then
            setfattr -n security.SMACK64TRANSMUTE -v "$SMACK64TRANSMUTE" "$STAGED_SCRIPT" 2>/dev/null ||
                fail_with metadata-error "cannot preserve xattr security.SMACK64TRANSMUTE"
        fi
        if [ "$SMACK64IPIN_PRESENT" = 1 ]; then
            setfattr -n security.SMACK64IPIN -v "$SMACK64IPIN" "$STAGED_SCRIPT" 2>/dev/null ||
                fail_with metadata-error "cannot preserve xattr security.SMACK64IPIN"
        fi
        if [ "$SMACK64IPOUT_PRESENT" = 1 ]; then
            setfattr -n security.SMACK64IPOUT -v "$SMACK64IPOUT" "$STAGED_SCRIPT" 2>/dev/null ||
                fail_with metadata-error "cannot preserve xattr security.SMACK64IPOUT"
        fi
    fi
}
preserve_script_metadata

if [ "$FLAG_STATE" = "missing" ]; then
    create_flag_temp
fi

if ! mv -f "$STAGED_SCRIPT" "$SCRIPT_PATH" 2>/dev/null; then
    fail_with write-error "cannot rename $STAGED_SCRIPT over $SCRIPT_PATH"
fi
STAGED_SCRIPT=""

if [ -n "$STAGED_FLAG" ]; then
    if ! mv -f "$STAGED_FLAG" "$FLAG_PATH" 2>/dev/null; then
        fail_with write-error "cannot create flag $FLAG_PATH"
    fi
    STAGED_FLAG=""
fi
sync 2>/dev/null || true

emit_success applied
exit 0
