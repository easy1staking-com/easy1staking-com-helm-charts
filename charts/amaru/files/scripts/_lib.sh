# Shared helpers for the Amaru operator scripts. Sourced, never run.
#
# Every script is read-only. Exit status: 0 OK, 1 problem found, 2 could not
# check. Only exit 0 means "fine": treat 1 and 2 alike when deciding to act.
#
# KEY MATERIAL: nothing here may print the contents of a file under KEYS_DIR.
# Allowed: file names, sizes, sha256 digests, and the public values amaru
# itself prints (opcert fields, pool id). Error output from an amaru command
# that read a key goes through redact() before it is shown.

set -uo pipefail

SCRIPTS_DIR=${SCRIPTS_DIR:-/scripts}
# shellcheck disable=SC1091
[ -r "$SCRIPTS_DIR/scripts.env" ] && . "$SCRIPTS_DIR/scripts.env"

NETWORK=${NETWORK:-mainnet}
DATA_DIR=${DATA_DIR:-/data/db}
LEDGER_DIR=${LEDGER_DIR:-/data/db/ledger.db}
CHAIN_DIR=${CHAIN_DIR:-/data/db/chain.db}
KEYS_DIR=${KEYS_DIR:-/keys}
REFERENCE_PEERS=${REFERENCE_PEERS:-}

# Per node, set on the amaru container by the chart (OPS_, never AMARU_, so
# Amaru itself never reads them).
NODE_NAME=${OPS_NODE_NAME:-unknown}
NODE_TYPE=${OPS_NODE_TYPE:-relay}
NODE_PORT=${OPS_NODE_PORT:-3001}
NODE_PEERS=${OPS_NODE_PEERS:-}

# Amaru logs to stdout at INFO by default; keep command output parseable.
export AMARU_LOG=${OPS_AMARU_LOG:-error}

JSON=0
SCRIPT=${0##*/}

die2() { # could not check
  if [ "$JSON" = 1 ]; then
    printf '{"script":%s,"node":%s,"status":"error","error":%s}\n' "$(jstr "$SCRIPT")" "$(jstr "$NODE_NAME")" "$(jstr "$*")"
  else
    printf '%s: could not check: %s\n' "$SCRIPT" "$*" >&2
  fi
  exit 2
}

# Common flags. Returns 0 when the flag was consumed.
common_flag() {
  case "$1" in
    --json) JSON=1; return 0 ;;
    -h|--help) usage; exit 0 ;;
  esac
  return 1
}

need_value() { [ $# -ge 2 ] && [ -n "$2" ] || die2 "$1 needs a value"; }
# No leading zeros: bash arithmetic reads 08 as bad octal and 010 as 8, and an
# aborted comparison must never fall through to "OK".
is_uint() { [[ "$1" =~ ^(0|[1-9][0-9]*)$ ]]; }

# JSON string literal.
jstr() {
  local s
  s=$(printf '%s' "${1-}" | tr -d '\000-\010\013\014\016-\037\177')
  s=${s//\\/\\\\}; s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}; s=${s//$'\r'/\\r}; s=${s//$'\t'/\\t}
  printf '"%s"' "$s"
}
jnum() { if [ -n "${1-}" ] && [[ "$1" =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; then printf '%s' "$1"; else printf 'null'; fi; }
jbool() { if [ "${1-}" = 1 ] || [ "${1-}" = true ]; then printf true; else printf false; fi; }

# Replace long hex/base64 runs: an amaru error about a key file must never echo
# its bytes. Paths and short words pass.
# Anything that could be key bytes: any run of 32+ hex, base64 or bech32
# characters (a 32-byte key is 64 hex or 44 base64), and lists of 16+ numbers
# (a byte array). Errors lose long ids too; that is the price.
redact() {
  sed -E 's/[A-Za-z0-9+\/_-]{32,}={0,2}/<redacted>/g; s/([0-9]{1,3}[[:space:]]*,[[:space:]]*){15,}[0-9]{1,3}/<redacted>/g' | cut -c1-300
}

# ---- time and slots -------------------------------------------------------
# Shelley start of each built-in network (slot, POSIX time, epoch), checked on
# 2026-12-20 against live tips of public relays on all three networks. Slots
# are 1 s from there on. 4k/f is the randomness stabilisation window: the last
# slots of an epoch in which the candidate nonce no longer changes.
NET_KNOWN=0
case "$NETWORK" in
  mainnet) SH_SLOT=4492800; SH_TIME=1596059091; SH_EPOCH=208; EPOCH_LEN=432000; SEC_K=2160; NET_KNOWN=1 ;;
  preprod) SH_SLOT=86400;   SH_TIME=1655769600; SH_EPOCH=4;   EPOCH_LEN=432000; SEC_K=2160; NET_KNOWN=1 ;;
  preview) SH_SLOT=0;       SH_TIME=1666656000; SH_EPOCH=0;   EPOCH_LEN=86400;  SEC_K=432;  NET_KNOWN=1 ;;
esac
if [ "$NET_KNOWN" = 1 ]; then
  STAB_WINDOW=$((4 * SEC_K * 20))
fi
SLOTS_PER_KES=129600
MAX_KES_EVOLUTIONS=62

# Temp files go to $TMPDIR (/tmp, an emptyDir in the chart's pod). Checked once
# here so a read-only /tmp is a clear "could not check", not a parse failure.
_t=$(mktemp 2>/dev/null) || die2 "no writable temp directory (${TMPDIR:-/tmp})"
rm -f "$_t"; unset _t

now() { date -u +%s; }
wall_slot() { echo $(( $(now) - SH_TIME + SH_SLOT )); }
slot_epoch() { echo $(( SH_EPOCH + ($1 - SH_SLOT) / EPOCH_LEN )); }
epoch_start() { echo $(( SH_SLOT + ($1 - SH_EPOCH) * EPOCH_LEN )); }
slot_time() { echo $(( SH_TIME + $1 - SH_SLOT )); }
utc() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
# Next epoch's schedule is fixed once the candidate nonce is: 4k/f slots
# before the epoch ends. Amaru still labels it SPECULATIVE until the epoch
# starts, so that warning cannot say whether it is final.
freeze_slot() { echo $(( $(epoch_start $(( $1 + 1 ))) - STAB_WINDOW )); }

dur() { # seconds -> "2d 3h 4m" / "3h 4m" / "4m" / "35s"
  local s=$1 neg=""
  [ "$s" -lt 0 ] && { neg="-"; s=$(( -s )); }
  local d=$((s / 86400)) h=$((s % 86400 / 3600)) m=$((s % 3600 / 60))
  if [ $d -gt 0 ]; then printf '%s%dd %dh %dm' "$neg" $d $h $m
  elif [ $h -gt 0 ]; then printf '%s%dh %dm' "$neg" $h $m
  elif [ $m -gt 0 ]; then printf '%s%dm' "$neg" $m
  else printf '%s%ds' "$neg" "$s"; fi
}

# ---- parsing amaru's pretty-printed JSON ----------------------------------
# Amaru prints serde pretty JSON: one "key": value per line. No jq in the
# image, so these read the first occurrence of a key at any depth.
json_num() { sed -nE "s/^[[:space:]]*\"$1\":[[:space:]]*(-?[0-9]+)[,]?[[:space:]]*$/\1/p" "$2" | head -1; }
json_str() { sed -nE "s/^[[:space:]]*\"$1\":[[:space:]]*\"([^\"]*)\"[,]?[[:space:]]*$/\1/p" "$2" | head -1; }

# ---- amaru calls ------------------------------------------------------------
# peer probe --tip against addr; sets PROBE_SLOT, PROBE_RESOLVED, PROBE_ERR.
# --tip only: the full probe can hang. Bounded twice (amaru's own --timeout,
# then coreutils timeout).
probe_tip() {
  local out
  PROBE_SLOT=""; PROBE_RESOLVED=""; PROBE_ERR=""
  case "$1" in -*) PROBE_ERR="refused: target starts with '-'"; return 0 ;; esac
  out=$(mktemp)
  timeout 30 amaru peer probe "$1" --tip --network "$NETWORK" --json --timeout 10s >"$out" 2>/dev/null
  PROBE_SLOT=$(awk '/"tip"[[:space:]]*:/{t=1} t && /"slot"/{gsub(/[^0-9]/,""); print; exit}' "$out")
  PROBE_RESOLVED=$(json_str resolved "$out")
  if [ -z "$PROBE_SLOT" ]; then
    PROBE_ERR=$(sed -nE '/"errors"/,/\]/{s/^[[:space:]]*"(.*)",?$/\1/p}' "$out" | grep -v errors | head -1)
    [ -n "$PROBE_ERR" ] || PROBE_ERR="no answer"
  fi
  rm -f "$out"
}

own_tip() { probe_tip "127.0.0.1:$NODE_PORT"; }

# A key script on a node without keys: exit 0, nothing to check.
require_keys_or_relay_exit() {
  if [ ! -d "$KEYS_DIR" ]; then
    if [ "$JSON" = 1 ]; then
      printf '{"script":%s,"node":%s,"status":"ok","block_producer":false,"message":"no keys mounted (relay)"}\n' "$(jstr "$SCRIPT")" "$(jstr "$NODE_NAME")"
    else
      echo "$SCRIPT: no keys mounted (relay); nothing to check"
    fi
    exit 0
  fi
}

# `pool schedule inspect` reads the ledger stake snapshot. Its memory is charged
# to this container, so on a block producer near its limit the kernel's OOM
# killer could pick the node itself. Refuse below a headroom (cgroup v2).
MIN_FREE_MEM_MIB=${MIN_FREE_MEM_MIB:-2048}
IGNORE_MEMORY=0
memory_guard() {
  [ "$IGNORE_MEMORY" = 1 ] && return 0
  local max cur
  max=$(cat /sys/fs/cgroup/memory.max 2>/dev/null) || return 0
  cur=$(cat /sys/fs/cgroup/memory.current 2>/dev/null) || return 0
  [ "$max" = max ] && return 0
  is_uint "$max" && is_uint "$cur" || return 0
  local free=$(( (max - cur) / 1048576 ))
  if [ "$free" -lt "$MIN_FREE_MEM_MIB" ]; then
    die2 "only ${free} MiB below this container's memory limit (need ${MIN_FREE_MEM_MIB}); schedule inspect could get the node OOM-killed. Raise the limit, or pass --min-free-mem-mib / --ignore-memory knowingly"
  fi
}

# Runs schedule inspect for an epoch into file $2. Returns amaru's status;
# SCHED_ERR holds a redacted one-line reason on failure.
SCHED_ERR=""
schedule_inspect() {
  local epoch=$1 out=$2 err
  err=$(mktemp)
  amaru pool schedule inspect --network "$NETWORK" --epoch "$epoch" \
    --operator-vrf "$KEYS_DIR/vrf.skey" --time-utc \
    --db-ledger "$LEDGER_DIR" --db-chain "$CHAIN_DIR" >"$out" 2>"$err"
  local rc=$?
  if [ $rc -ne 0 ]; then
    # Amaru's log line carries the reason in description="..."; fall back to
    # the last error-looking line.
    SCHED_ERR=$(cat "$err" "$out" | sed -nE 's/.*description="([^"]*)".*/\1/p' | tail -1 | redact)
    [ -n "$SCHED_ERR" ] || SCHED_ERR=$(cat "$err" "$out" | grep -iE 'error|fail|no pool|no nonce|no snapshot' | tail -1 | redact)
    [ -n "$SCHED_ERR" ] || SCHED_ERR="schedule inspect exited $rc"
  fi
  rm -f "$err"
  return $rc
}

# Slots from a schedule inspect output file, one per line.
schedule_slots() { awk '/"schedule"[[:space:]]*:/{s=1} s && /"slot"[[:space:]]*:/{gsub(/[^0-9]/,""); print}' "$1"; }
