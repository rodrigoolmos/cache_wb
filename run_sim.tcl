proc get_env_or_default {name default_value} {
    if {[info exists ::env($name)]} {
        return $::env($name)
    }
    return $default_value
}

set top_simu [get_env_or_default TOP_SIMU ""]
set generic_string [get_env_or_default VSIM_GENERICS ""]
set sim_seed [get_env_or_default VSIM_SEED ""]
set batch_mode [expr {[get_env_or_default VSIM_BATCH "0"] eq "1"}]

if {$top_simu eq ""} {
    error "No se especificó el nombre del módulo top."
} else {
    puts "Simulando el módulo top: $top_simu"
}

# Define el directorio de trabajo
cd ./questasim

# Crea una librería de trabajo
vlib work

# Definir la ruta donde están los archivos .sv
set sv_path ../

# Buscar todos los archivos .sv en la ruta especificada
set sv_files [glob -nocomplain -directory $sv_path *.sv]

# Compilar cada archivo encontrado
foreach file $sv_files {
    vlog +sv $file
}

set sim_cmd [list vsim -assertdebug -voptargs=+acc]

if {$sim_seed ne ""} {
    lappend sim_cmd -sv_seed $sim_seed
}

if {$generic_string ne ""} {
    foreach arg [split $generic_string " "] {
        if {$arg ne ""} {
            lappend sim_cmd $arg
        }
    }
}

lappend sim_cmd work.$top_simu

puts "Lanzando: [join $sim_cmd { }]"
eval $sim_cmd

if {[catch {run -all} run_result]} {
    puts stderr $run_result
    if {$batch_mode} {
        quit -code 1 -f
    } else {
        error $run_result
    }
}

if {$batch_mode} {
    quit -f
} else {
    restart
}
