#!/bin/bash

set -uo pipefail

top_module="${1:-tb_cache}"
log_dir="${LOG_DIR:-./regression_logs}"

if [[ -n "${SEEDS:-}" ]]; then
    read -r -a seed_list <<< "${SEEDS}"
else
    seed_list=(3 17 29)
fi

configs=(
    "default|CacheSize=1024 BlockSize=64 CacheWays=2 MemSize=8192 Latency=100 RandomOps=64"
    "dm_small_fast|CacheSize=256 BlockSize=16 CacheWays=1 MemSize=4096 Latency=1 RandomOps=96"
    "twoway_medium|CacheSize=512 BlockSize=32 CacheWays=2 MemSize=4096 Latency=8 RandomOps=96"
    "fourway_small_block|CacheSize=1024 BlockSize=16 CacheWays=4 MemSize=8192 Latency=16 RandomOps=96"
    "fourway_large|CacheSize=2048 BlockSize=64 CacheWays=4 MemSize=16384 Latency=32 RandomOps=128"
)

mkdir -p "$log_dir"

pass_count=0
fail_count=0
failed_runs=()

for config_entry in "${configs[@]}"; do
    config_name="${config_entry%%|*}"
    config_params="${config_entry#*|}"
    read -r -a param_list <<< "$config_params"

    for seed in "${seed_list[@]}"; do
        log_file="${log_dir}/${config_name}_seed${seed}.log"
        echo "============================================================"
        echo "Configuracion: ${config_name}"
        echo "Seed: ${seed}"
        echo "Log: ${log_file}"

        if ./run.sh --batch --seed "$seed" "$top_module" "${param_list[@]}" | tee "$log_file"; then
            echo "Resultado: PASS"
            ((pass_count += 1))
        else
            echo "Resultado: FAIL"
            ((fail_count += 1))
            failed_runs+=("${config_name} seed=${seed}")
        fi
    done
done

echo "============================================================"
echo "Resumen de regresion"
echo "PASS: ${pass_count}"
echo "FAIL: ${fail_count}"

if ((fail_count > 0)); then
    echo "Ejecuciones fallidas:"
    for failed_run in "${failed_runs[@]}"; do
        echo "  - ${failed_run}"
    done
    exit 1
fi
