#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $0 <run-id> <new-run-number>"
  echo "Example: $0 redmia3_2026-06-17_r05 3"
  exit 1
}

[[ $# -lt 2 ]] && usage

RUN_ID="$1"
NEW_RUN_NUM="$2"

if [[ "$RUN_ID" =~ ^(.*_r)([0-9]{2})(.*)$ ]]; then
  NEW_RUN_ID="${BASH_REMATCH[1]}$(printf "%02d" "$NEW_RUN_NUM")${BASH_REMATCH[3]}"
else
  echo "! Cannot parse run number from '$RUN_ID'."
  echo "  Expected: <device>_<date>_r<NN>[_TYPE]"
  exit 1
fi

if [[ "$NEW_RUN_ID" == "$RUN_ID" ]]; then
  echo "! New RUN_ID equals old ($RUN_ID) — nothing to do."
  exit 0
fi

echo "$RUN_ID  →  $NEW_RUN_ID"
echo ""

mapfile -d '' files < <(find . -maxdepth 1 -name "*${RUN_ID}*" -print0 2>/dev/null)

if [[ ${#files[@]} -eq 0 ]]; then
  echo "! No files found containing '$RUN_ID'."
  exit 1
fi

for f in "${files[@]}"; do
  base=$(basename "$f")
  new_base="${base//$RUN_ID/$NEW_RUN_ID}"
  mv "$f" "./$new_base"
  echo "  ✓ $base  →  $new_base"
done

# Update run_id= inside the covariates file
cov="covariates_${NEW_RUN_ID}.txt"
if [[ -f "$cov" ]]; then
  sed -i "s/^run_id=.*/run_id=$NEW_RUN_ID/" "$cov"
  echo "  ✓ covariates run_id updated to $NEW_RUN_ID"
fi

echo ""
echo "Done. ${#files[@]} file(s) renamed."
