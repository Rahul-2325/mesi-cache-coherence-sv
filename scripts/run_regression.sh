#!/usr/bin/env bash
set -euo pipefail

SIM_BIN="${1:-obj_dir/Vtb_top}"
mkdir -p logs

SEEDS=(101 202 303 404 505)
PASS=0
FAIL=0

echo "===================================================================="
echo " Running Multi-Seed Regression (${#SEEDS[@]} seeds, all test phases)"
echo "===================================================================="

for s in "${SEEDS[@]}"; do
  LOG="logs/sim_seed_${s}.log"
  echo -n "  Seed ${s} ... "
  if "./${SIM_BIN}" +TEST=all +SEED="${s}" +NUM_TXNS=500 > "${LOG}" 2>&1; then
    COV=$(grep "OVERALL FUNCTIONAL COVERAGE" "${LOG}" | awk '{print $NF}')
    TXNS=$(grep "Total Transactions" "${LOG}" | awk '{print $4}')
    ASSERTS=$(grep "Total Assertion Checks" "${LOG}" | awk '{print $5}')
    echo "PASS (txns=${TXNS}, asserts=${ASSERTS}, cov=${COV})"
    PASS=$((PASS + 1))
  else
    echo "FAIL (see ${LOG})"
    FAIL=$((FAIL + 1))
  fi
done

echo "===================================================================="
echo " Regression Complete: ${PASS} PASSED, ${FAIL} FAILED"
echo "===================================================================="
[ "${FAIL}" -eq 0 ]
