#!/usr/bin/env bash
# Patch a deferred distance into a run's covariates file and CSV.
#
# Distance resolution (first match wins):
#   1. distance_m argument
#   2. distance_m already in covariates_<RUN_ID>.txt
#   3. distance_m already in wifi_<RUN_ID>.csv (RUN_END extras)
#
# Usage: ./amend_run.sh <RUN_ID> [distance_m]
# e.g.   ./amend_run.sh s25edge_2026-06-11_r02 14.5
#        ./amend_run.sh s25edge_2026-06-11_r02
set -euo pipefail

RUN_ID="${1:-}"
ARG_DIST="${2:-}"

if [[ -z "$RUN_ID" ]]; then
  echo "Usage: $0 <RUN_ID> [distance_m]"
  echo "Example: $0 s25edge_2026-06-11_r02 14.5"
  exit 1
fi

COV_FILE="covariates_${RUN_ID}.txt"
CSV_FILE="wifi_${RUN_ID}.csv"

if [[ ! -f "$COV_FILE" ]]; then
  echo "! $COV_FILE not found in $(pwd)."
  exit 1
fi

# -- Read covariates ----------------------------------------------------------
ELAPSED_S=$(grep '^elapsed_walk_s=' "$COV_FILE" | cut -d= -f2 || true)
COV_DIST=$(grep '^distance_m='    "$COV_FILE" | cut -d= -f2 || true)

# -- Read CSV RUN_END distance ------------------------------------------------
CSV_DIST=""
if [[ -f "$CSV_FILE" ]]; then
  while IFS=',' read -r -a parts; do
    if [[ "${parts[2]:-}" == "RUN_END" ]]; then
      extras="${parts[8]:-}"
      if [[ "$extras" =~ distance_m=([^,]+) ]]; then
        CSV_DIST="${BASH_REMATCH[1]}"
      fi
      break
    fi
  done < "$CSV_FILE"
fi

# -- Resolve distance ---------------------------------------------------------
if   [[ -n "$ARG_DIST"  ]]; then DIST_M="$ARG_DIST";  SRC="argument"
elif [[ -n "$COV_DIST"  ]]; then DIST_M="$COV_DIST";  SRC="covariates"
elif [[ -n "$CSV_DIST"  ]]; then DIST_M="$CSV_DIST";  SRC="CSV"
else
  echo "! No distance_m found. Pass it as an argument or ensure it exists in the covariates or CSV file."
  exit 1
fi

if ! [[ "$DIST_M" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
  echo "! distance_m must be a positive number (got: '$DIST_M')."
  exit 1
fi

echo "  distance_m=${DIST_M}m (from $SRC)"
echo ""

# -- Update covariates --------------------------------------------------------
TMP=$(mktemp)
grep -v '^distance_m=\|^speed_mps_computed=\|^distance_pending=' "$COV_FILE" > "$TMP"
echo "distance_m=$DIST_M" >> "$TMP"
if [[ -n "$ELAPSED_S" ]] && awk "BEGIN {exit !($ELAPSED_S > 0)}"; then
  awk "BEGIN {printf \"speed_mps_computed=%.3f\n\", $DIST_M / $ELAPSED_S}" >> "$TMP"
fi
mv "$TMP" "$COV_FILE"
echo "  ✓ $COV_FILE: distance_m=${DIST_M}m"
if [[ -n "$ELAPSED_S" ]] && awk "BEGIN {exit !($ELAPSED_S > 0)}"; then
  awk "BEGIN {printf \"  ✓ speed_mps_computed=%.3f (elapsed=%ss)\n\", $DIST_M / $ELAPSED_S, $ELAPSED_S}"
fi

# -- Update CSV ---------------------------------------------------------------
if [[ ! -f "$CSV_FILE" ]]; then
  echo "  ! $CSV_FILE not found - distance not patched in CSV."
else
  TMP=$(mktemp)
  patched=0
  while IFS= read -r line; do
    IFS=',' read -r -a parts <<< "$line"
    if [[ "${parts[2]:-}" == "RUN_END" ]]; then
      extras="${parts[8]:-}"
      if [[ "$extras" =~ distance_m= ]]; then
        extras=$(echo "$extras" | sed "s/distance_m=[^,]*/distance_m=$DIST_M/")
      else
        extras="${extras:+${extras},}distance_m=$DIST_M"
      fi
      parts[8]="$extras"
      printf '%s' "${parts[0]}"
      for i in "${!parts[@]}"; do
        [[ $i -eq 0 ]] && continue
        printf ',%s' "${parts[$i]}"
      done
      printf '\n'
      patched=1
    else
      printf '%s\n' "$line"
    fi
  done < "$CSV_FILE" > "$TMP"
  if [[ $patched -eq 1 ]]; then
    mv "$TMP" "$CSV_FILE"
    echo "  ✓ $CSV_FILE: RUN_END distance_m=${DIST_M}m"
  else
    rm -f "$TMP"
    echo "  ! No RUN_END row found in $CSV_FILE."
  fi
fi
