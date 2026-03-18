#!/bin/bash

set -euo pipefail

usage() {
    cat <<'EOF'
Uso:
  ./run.sh [--batch|--gui] [--seed N] top_module [Param=Valor ...]

Ejemplos:
  ./run.sh tb_cache
  ./run.sh --batch tb_cache CacheSize=256 BlockSize=16 CacheWays=1 MemSize=4096 Latency=1
  ./run.sh --batch --seed 23 tb_cache CacheWays=4 BlockSize=16 CacheSize=1024 MemSize=8192
EOF
}

vsim_batch=0
vsim_seed=""
top_module=""
generic_overrides=()

while (($#)); do
    case "$1" in
        --batch)
            vsim_batch=1
            ;;
        --gui)
            vsim_batch=0
            ;;
        --seed)
            shift
            if (($# == 0)); then
                echo "Error: --seed requiere un valor." >&2
                usage
                exit 1
            fi
            vsim_seed="$1"
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *=*)
            generic_overrides+=("$1")
            ;;
        *)
            if [[ -z "$top_module" ]]; then
                top_module="$1"
            else
                echo "Error: argumento no reconocido: $1" >&2
                usage
                exit 1
            fi
            ;;
    esac
    shift
done

if [[ -z "$top_module" ]]; then
    echo "Error: Debes especificar el nombre del módulo top como argumento." >&2
    usage
    exit 1
fi

generic_args=()
for override in "${generic_overrides[@]}"; do
    generic_args+=("-g${override}")
done

echo "Simulando módulo top: $top_module"
if ((${#generic_overrides[@]} > 0)); then
    echo "Overrides: ${generic_overrides[*]}"
fi
if [[ -n "$vsim_seed" ]]; then
    echo "Semilla: $vsim_seed"
fi

rm -rf ./questasim
mkdir -p ./questasim

vsim_cmd=(vsim)
if ((vsim_batch)); then
    vsim_cmd=(vsim -c)
fi

TOP_SIMU="$top_module" \
VSIM_GENERICS="${generic_args[*]}" \
VSIM_SEED="$vsim_seed" \
VSIM_BATCH="$vsim_batch" \
"${vsim_cmd[@]}" -do "source run_sim.tcl"
