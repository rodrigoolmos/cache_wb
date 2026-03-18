# Cache Write-Back / Write-Allocate

## 1. Vision general

Este repositorio implementa una cache de datos set-associative con politica:

- `write-back`: una escritura que acierta en cache actualiza la linea en cache y marca la linea como `dirty`, pero no escribe inmediatamente en memoria principal.
- `write-allocate`: si llega una escritura que falla en cache, primero se trae el bloque completo desde memoria y despues se aplica la escritura en cache.
- reemplazo pseudoaleatorio: cuando no hay vias invalidas libres en el set, la victima se elige con un LFSR.

El sistema completo esta formado por:

- [cache.sv](cache.sv): controlador y arrays de la cache.
- [ram.sv](ram.sv): RAM simple usada tanto para datos como para tags.
- [slow_mem.sv](slow_mem.sv): memoria principal lenta para simulacion.
- [tb_cache.sv](tb_cache.sv): testbench con pruebas dirigidas y stress aleatorio.

## 2. Parametros y geometria

Los parametros principales de la cache son:

- `AddrWidth`: anchura de direccion.
- `DataWidth`: anchura de palabra de datos.
- `CacheSize`: tamano total de la cache en bytes.
- `BlockSize`: tamano de bloque en bytes.
- `CacheWays`: numero de vias.

De ellos se derivan:

```text
BlockWords = BlockSize / (DataWidth / 8)
BlockWidth = clog2(BlockWords)
CacheSets  = CacheSize / (BlockSize * CacheWays)
IndexWidth = clog2(CacheSets)
TagWidth   = AddrWidth - IndexWidth - BlockWidth
```

Con la configuracion por defecto del testbench:

- `DataWidth = 32`
- `CacheSize = 1024 B`
- `BlockSize = 64 B`
- `CacheWays = 2`

se obtiene:

- `BlockWords = 16` palabras por linea
- `CacheSets = 8` sets
- `IndexWidth = 3`
- `BlockWidth = 4`
- `TagWidth = 25`

## 3. Punto clave: las direcciones son por palabra

Aunque `CacheSize`, `BlockSize` y `MemSize` se expresan en bytes, la interfaz `cpu_addr_i` y la interfaz `mem_addr_o` de este diseno trabajan en direcciones de palabra, no de byte.

Eso significa que:

- los bits bajos de la direccion seleccionan la palabra dentro del bloque
- no existen bits de byte offset en la direccion efectiva de la cache
- un incremento de `+1` en la direccion avanza una palabra completa

La descomposicion de la direccion se hace en `cache.sv`, alrededor de la logica de extraccion de `tag/index/word`:

```text
tag   = access_addr[AddrWidth-1 : BlockWidth + IndexWidth]
index = access_addr[BlockWidth + IndexWidth - 1 : BlockWidth]
word  = access_addr[BlockWidth - 1 : 0]
```

Con la configuracion por defecto:

- `word` ocupa 4 bits y selecciona una de las 16 palabras de la linea
- `index` ocupa 3 bits y selecciona uno de los 8 sets
- el resto es `tag`

## 4. Organizacion interna

### 4.1 Datos

La cache se implementa con bancos de RAM simples:

- para cada `way`
- para cada palabra del bloque
- existe una RAM de profundidad `CacheSets`

Es decir, cada via tiene `BlockWords` memorias de datos, una por offset de palabra dentro de la linea.

En `cache.sv`, dentro del bloque `gen_way_bank`, se generan esos bancos:

- `data_mem_i` almacena datos
- `tags_mem_i` almacena `{dirty, valid, tag}`

### 4.2 Tags y bits de estado

Cada via tiene una RAM adicional de tags con:

- `tag`
- `valid`
- `dirty`

La lectura de tags y datos es combinacional a partir del `index` actual, y el hit se detecta con:

```text
hit[i] = (rtag[i] == tag) ? rvalid[i] : 1'b0
```

## 5. Interfaz con CPU

La interfaz CPU es:

- `cpu_req_i`: peticion valida
- `cpu_gnt_o`: concesion / respuesta
- `cpu_rw_i`: `0` lectura, `1` escritura
- `cpu_addr_i`: direccion de palabra
- `cpu_wdata_i`: dato de escritura
- `cpu_rdata_o`: dato de lectura

### 5.1 Handshake

El protocolo usado aqui no es un `ready/valid` clasico, sino uno muy simple basado en mantener `req` activo hasta completar la transaccion:

1. La CPU pone `cpu_req_i = 1` junto con `cpu_rw_i`, `cpu_addr_i` y, si aplica, `cpu_wdata_i`.
2. La cache procesa la peticion.
3. Cuando la respuesta esta lista, la cache pone `cpu_gnt_o = 1`.
4. La CPU debe seguir manteniendo `cpu_req_i = 1` mientras observa `cpu_gnt_o = 1`.
5. La transaccion se considera cerrada cuando la cache ve `cpu_req_i && cpu_gnt_o` y entonces baja `cpu_gnt_o`.
6. Despues la CPU ya puede desactivar `cpu_req_i`.

El testbench sigue exactamente ese protocolo en:

- `tb_cache.sv`, tareas `wait_cpu_grant`
- `tb_cache.sv`, `write_req`
- `tb_cache.sv`, `read_req`

## 6. Interfaz con memoria principal

La interfaz con memoria es:

- `mem_req_o`
- `mem_gnt_i`
- `mem_rw_o`
- `mem_addr_o`
- `mem_wdata_o`
- `mem_rdata_i`

La memoria lenta de [slow_mem.sv](slow_mem.sv) tambien usa handshake `req/gnt` reteniendo la peticion internamente y respondiendo tras `Latency` ciclos.

### 6.1 Lecturas desde memoria

Durante refill:

- la cache pone `mem_req_o = 1`
- pone `mem_rw_o = 0`
- presenta una direccion de palabra por beat
- cada `mem_gnt_i` entrega una palabra del bloque

### 6.2 Escrituras a memoria

Durante write-back:

- la cache pone `mem_req_o = 1`
- pone `mem_rw_o = 1`
- presenta direccion y dato de la palabra a expulsar
- cada `mem_gnt_i` confirma un beat escrito

## 7. Politica de ubicacion y reemplazo

### 7.1 Seleccion de hit

Si varias vias indican hit, la logica selecciona la ultima via detectada en el bucle combinacional de `cache.sv`. En operacion correcta solo deberia existir un hit por set.

### 7.2 Uso preferente de vias invalidas

Antes de reemplazar una linea valida, la cache busca una via invalida libre en el set actual en `cache.sv`.

La idea es:

- si existe una via con `valid = 0`, se usa esa via
- solo si todas las vias estan ocupadas se aplica reemplazo

La via a usar en miss se calcula al final de la logica combinacional de seleccion:

```text
next_miss_way = has_invalid_way ? invalid_way : lfsr[log_CacheWays-1:0]
```

Esto evita expulsar lineas utiles cuando aun queda hueco en el set.

### 7.3 Reemplazo pseudoaleatorio

Si no hay vias invalidas, la cache usa los bits bajos de un LFSR de 10 bits como selector de victima. El LFSR se actualiza en `cache.sv`.

La via elegida para el miss se guarda en `rempla_way` durante `S_TAG`, de forma que la victima queda fijada durante todo el write-back o refill.

## 8. Politica de lectura y escritura

### 8.1 Read hit

Si hay hit:

- se entra en `S_HAND`
- se presenta `cpu_rdata_o`
- se concede la peticion con `cpu_gnt_o`

No hay acceso a memoria principal.

### 8.2 Write hit

Si hay hit de escritura:

- se sobrescribe solo la palabra seleccionada de la linea
- la linea se marca `valid = 1`
- la linea se marca `dirty = 1`
- no se escribe memoria principal en ese momento

Despues se pasa un ciclo por `S_STORE_WAIT` para asegurar que la escritura llegue a las RAM internas con `index` estable.

### 8.3 Read miss

Si no hay hit en lectura:

1. se selecciona una via libre o victima
2. si la victima esta `dirty`, se hace write-back completo
3. se trae el bloque completo desde memoria
4. se espera un ciclo en `S_REFILL_WAIT`
5. se entrega la palabra pedida al CPU

No se usa politica de `critical-word-first`: se rellena antes la linea completa y luego se responde.

### 8.4 Write miss

Si no hay hit en escritura:

1. se selecciona una via libre o victima
2. si hace falta, se expulsa primero la victima `dirty`
3. se rellena el bloque completo desde memoria
4. se entra en `S_HAND`
5. se aplica la escritura sobre la palabra objetivo
6. la linea queda `dirty`

Por tanto, el comportamiento global es `write-allocate + write-back`.

## 9. Maquina de estados

La FSM esta definida en [cache.sv](cache.sv). Los estados son:

- `S_IDLE`: espera una nueva peticion CPU y la captura en registros.
- `S_TAG`: comprueba hit o miss.
- `S_ALLOC`: hace refill de un bloque desde memoria a cache.
- `S_WRITE`: hace write-back de una linea `dirty` a memoria.
- `S_REFILL_WAIT`: espera un ciclo para que el ultimo beat del refill quede escrito en las RAM de datos.
- `S_HAND`: entrega la respuesta al CPU y, si la peticion era una escritura, actualiza la palabra correspondiente.
- `S_STORE_WAIT`: espera un ciclo adicional para que un write hit se escriba fisicamente con `index` estable.

### 9.1 Captura de peticion

En `S_IDLE` la cache registra:

- `req_addr_q`
- `req_rw_q`
- `req_wdata_q`

Esto es importante porque los misses y write-backs duran varios ciclos y la cache no debe depender de cambios externos en `cpu_addr_i` o `cpu_wdata_i` mientras termina la operacion.

La direccion usada internamente se multiplexa al final de la logica combinacional:

- en `S_IDLE` usa `cpu_addr_i`
- en el resto de estados usa `req_addr_q`

## 10. Refill y write-back por beats

### 10.1 Refill

En `S_ALLOC`:

- `block_cnt` indica la palabra actual del bloque
- por cada `mem_gnt_i` se escribe una palabra en `we[way][block_cnt]`
- el tag de la via se actualiza al nuevo `tag`
- `dirty` se limpia

La direccion enviada a memoria se mantiene estable mientras espera grant y se adelanta al siguiente beat inmediatamente tras cada grant. Esto evita repetir palabras o desalinear el refill.

### 10.2 Write-back

En `S_WRITE`:

- se lee la linea victima desde la RAM de datos
- se envia una palabra por beat a memoria
- el orden de escritura sigue `block_cnt = 0 .. BlockWords-1`

Solo se entra en `S_WRITE` si:

- no hay ninguna via invalida libre
- la victima elegida esta `dirty`

Si la victima esta limpia, se pasa directamente a `S_ALLOC`.

## 11. Reset

Al hacer reset:

- la FSM vuelve a `S_IDLE`
- se limpian las salidas y registros de control
- la RAM de tags se reinicia a cero

La RAM de datos no se borra explicitamente en reset, pero eso no afecta al comportamiento porque los bits `valid` de tags quedan a cero. En otras palabras:

- los datos viejos pueden seguir fisicamente en RAM
- la cache los ignora porque la linea ya no es valida

Esto se implementa con `EnableReset=1` solo para la RAM de tags en [cache.sv](cache.sv) y con soporte opcional de reset en [ram.sv](ram.sv).

La memoria principal `slow_mem` no se borra en reset. Solo se reinicia su FSM y su pipeline interno.

## 12. Limitaciones y decisiones de diseno

Este diseno es deliberadamente simple y hace varias suposiciones:

- una unica peticion outstanding
- no hay soporte de bytes ni `byte enables`
- no hay escrituras parciales
- no hay flush explicito
- no hay invalidate explicito fuera de reset
- no hay politica de reemplazo LRU
- no hay `critical-word-first`
- `CacheWays` debe ser potencia de 2

Tambien hay una dependencia clara del protocolo:

- el maestro debe mantener `cpu_req_i` activo hasta que la cache complete el handshake
- no debe lanzar una nueva transaccion como si la interfaz fuera totalmente pipelineada

## 13. Memoria lenta de simulacion

[slow_mem.sv](slow_mem.sv) modela una memoria principal lenta para probar misses, refills y write-backs.

Su funcionamiento es:

1. captura `mem_rw_i`, `mem_addr_i` y `mem_wdata_i` en `S_IDLE`
2. espera `Latency` ciclos en `S_TEMP`
3. entrega `mem_gnt_o` en `S_HAND`
4. si la operacion era escritura, escribe en su RAM interna al cerrar el handshake

Esto permite observar facilmente el coste temporal de un miss y verificar el trafico de memoria.

## 14. Verificacion incluida

El testbench de [tb_cache.sv](tb_cache.sv) cubre:

- `COLD_READ_MISS`
- `WRITE_MISS_READ_HIT`
- `SAME_LINE_DIFFERENT_OFFSETS`
- `FULL_LINE_FILL_INTEGRITY`
- `WRITE_HIT_PRESERVES_OTHER_WORDS`
- `SAME_SET_CONFLICT`
- `CLEAN_EVICTION_NO_WRITEBACK`
- `DIRTY_EVICTION_WRITEBACK`
- `DIRTY_BOTH_WAYS`
- `BACK_TO_BACK_REQUESTS`
- `RESET_INVALIDATES_CACHE`
- `RANDOM_STRESS_WITH_SCOREBOARD`

Las pruebas comprueban:

- coherencia de datos mediante `shadow_mem`
- trafico esperado a memoria
- ausencia de write-back en lineas limpias
- write-back correcto de lineas sucias
- uso correcto de ambas vias
- integridad de refill de linea completa
- comportamiento tras reset

## 15. Como simular

El script [run.sh](run.sh) recrea el directorio `questasim/` y lanza Questa:

```bash
./run.sh tb_cache
```

El script [run_sim.tcl](run_sim.tcl):

- compila todos los `.sv`
- instancia el top indicado
- ejecuta `run -all`

## 16. Resumen corto del flujo de una peticion

### 16.1 Lectura con hit

```text
CPU req -> S_TAG -> hit -> S_HAND -> CPU recibe dato -> fin
```

### 16.2 Lectura con miss y victima limpia

```text
CPU req -> S_TAG -> miss -> S_ALLOC -> S_REFILL_WAIT -> S_HAND -> fin
```

### 16.3 Lectura con miss y victima dirty

```text
CPU req -> S_TAG -> miss -> S_WRITE -> S_ALLOC -> S_REFILL_WAIT -> S_HAND -> fin
```

### 16.4 Escritura con hit

```text
CPU req -> S_TAG -> hit -> S_HAND -> actualiza palabra y dirty -> S_STORE_WAIT -> fin
```

### 16.5 Escritura con miss

```text
CPU req -> S_TAG -> miss -> optional S_WRITE -> S_ALLOC -> S_REFILL_WAIT -> S_HAND -> escribe palabra -> S_STORE_WAIT -> fin
```

## 17. Idea esencial del diseno

La cache intenta mantener un modelo simple y correcto:

- primero decide si la linea ya esta en cache
- si no esta, intenta usar una via libre
- si no hay via libre y la victima esta sucia, la escribe de vuelta
- trae el bloque completo desde memoria
- responde al procesador solo cuando el dato ya es estable

Esa secuencia hace que el comportamiento sea facil de seguir en simulacion y facil de comprobar con tests dirigidos.
