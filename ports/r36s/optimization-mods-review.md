# Revisión de mods de optimización de Modrinth para Horizon

Fecha: 2026-12-23. Base: Horizon 26.4.1.

Alcance: los 100 mods más descargados de la categoría `optimization` de
Modrinth (API v2). 94 de ellos tienen código fuente público; se clonaron 16
para revisar sus cambios. Licencias entre paréntesis: se revisan *ideas y
algoritmos*, no se copia código incompatible (Horizon es del fork, y muchos
de estos son LGPL/GPL: sólo se pueden portar conceptos, no código, sin
cumplir sus términos).

## Veredicto rápido

| Aplica | Mod | Por qué |
|---|---|---|
| **Sí, alto valor** | Alternate Current (MIT) | Algoritmo de redstone dust no-locacional: hasta 20x menos MSPT, alta paridad vanilla. |
| **Sí, alto valor** | StructureLayoutOptimizer (MIT) | BoxOctree para intersección de piezas jigsaw; matching de jigsaws más rápido. |
| **Sí, alto valor** | Lithium (LGPL) | Catálogo de 170 optimizaciones de lógica de juego, casi todas sin cambio observable. |
| **Sí, alto valor** | ScalableLux / Starlight (LGPL) | Motor de luz "stateless" con updates paralelos. |
| **Sí, medio** | FerriteCore (MIT) | Deduplicación de memoria (BlockState maps, componentes de items). |
| **Sí, medio** | ImmediatelyFast (LGPL) | Batching del immediate-mode (HUD, texto, block entities, partículas). |
| **Sí, medio** | Exordium (GPL) | Dibujar HUD/pantallas a menos FPS que el mundo. |
| **Sí, medio** | BadOptimizations (ISC) | Cachear lightmap; saltar lógica de debug; color de cielo. |
| **Sí, medio** | MoreCulling / Cull Less Leaves | Culling por forma de bloque/modelo y hojas. |
| **Sí, medio** | Krypton (LGPL) | Stack de red: compresión nativa, flushing, pooling. |
| **Sí, parcial** | C2ME (LGPL) | Paralelismo de generación de chunks. |
| **Sí, parcial** | ServerCore (MIT) | Activation range (ya portado), breeding cap, spawns. |
| **No** | FastRandom | Cambia la secuencia RNG: rompe la paridad vanilla (que es la spec). |
| **No** | ThreadTweak | Prioridades de threads: el script del port ya fija governors/prioridades. |
| **No** | Sodium/Iris/VulkanMod/Embeddium | Reemplazan el renderer de Java entero; no son portables como idea salvo el culling. |

## Detalle de los revisados

### Lithium (LGPL-3.0) - lógica del servidor y ticking
170 optimizaciones agrupadas por área en su fuente (catálogo completo extraído
de los `package-info` de cada paquete):

- **ai (60 mixins)**: cache del tipo de nodo por BlockState en pathfinding;
  búsqueda de POI más rápida; tasks que llevan cuenta de las que están
  corriendo y de los cambios de memoria; reemplazo de streams por iteración;
  sensores y behaviours inútiles deshabilitados (bebés, nitwits, cabra).
- **alloc (24)**: menos allocaciones en random ticks de bloques, composteros,
  pasajeros, iteración de entidades, NBT, explosiones, `Enum#values()`.
- **block (34)**: hopper lag (caching + notificación + sleeping), fluid flow,
  redstone wire sin accesos duplicados, flatten de states, formas de bloques
  en movimiento.
- **collections (20)**: hashmaps fastutil donde vanilla usa HashMaps comunes.
- **entity (54)**: colisiones, equipment tracking, fast elytra check,
  retrieval de entidades, navegaciones inactivas, cramming en escaleras.
- **shapes (15)**: contextos perezosos, matching optimizado, precomputo de
  posiciones, merging rápido, formas especializadas.
- **world (86)**: block entity sleeping (hornos, brewing stands, campfires,
  hoppers, shulkers, crafters, sculk...), heightmaps combinados, tick
  scheduler empaquetado en enteros, explosiones (raycast de bloques y
  entidades), chunk ticking, game events, raycast, temperature cache.
- **util/profiler/math**: sistema de block tracking, datos por sección,
  inlining de acceso a mundo, tabla de senos más chica.

Aplicación a Horizon: la mayoría son algoritmos preservadores de
comportamiento. Horizon ya tiene activation range de mobs
(HORIZON_MOB_ACTIVATION, portado del R36H) y espaciado de spawns
(HORIZON_SPAWN_EVERY). Auditoría del 2026-12-23 contra 26.4.1: las
optimizaciones de ticking que quedaban ya están implementadas en el árbol:

- Hopper sleeping/caching: `sleep_idle_hopper` + wakes por items, vehículos,
  contenedores, block updates y `tickedGameTime` entre hoppers
  (`machines/mod.rs`).
- Block entity sleeping: hornos, campfires, brewing stands y hoppers
  (`BlockEntities::sleep`, con el ciclo de despertar correspondiente).
- Heightmaps combinados: no aplica, Horizon no mantiene los 4 heightmaps por
  escritura; los construye lazy por columna y marca solo las columnas stale
  (`horizon-client-render/src/chunk.rs`, `Heights`).
- Tick scheduler empaquetado: `LevelTicks` en `horizon-core` ya usa índice de
  deadlines, heap de chunks y arenas con dedupe.
- Path type cache: `PathTypeCache` (seqlock) activo en el lado servidor.
- Random block ticking: máscara por sección para saltar secciones vacías.

Quedan como gaps menores frente a Lithium (bajo valor, sin verificación
posible en este checkout): shulker animation sleeping y sleeping de crafters;
los sculk sensors no lo necesitan porque usan scheduled ticks solo mientras
están activos. Prioridad alta restante: explosiones (raycast de bloques y
entidades).

### Alternate Current (MIT) - redstone
Implementación no-locacional de redstone dust: minimiza chequeos de
alrededores, minimiza block/shape updates emitidos y los hace
deterministas (arregla MC-11193). MSPT de redstone hasta 20x más bajo con
alta paridad. Aplica directo a `horizon-world` (redstone wire).

### StructureLayoutOptimizer (MIT) - worldgen
- BoxOctree en lugar de VoxelShape para comprobar intersección de piezas
  jigsaw (evita comparar todos los vértices contra todas las piezas).
- Salta piezas hijas rígidas cuando el jigsaw block padre no tiene lugar.
- Match de target/facing con menos accesos a propiedades y strings.
Aplica a la generación de estructuras de `horizon-world`.

### ScalableLux / Starlight (LGPL) - iluminación
Motor de luz stateless, diseñado para updates en paralelo. Starlight rinde
2x vanilla según sus mediciones. Aplica si nuestro light engine es el de
vanilla.

### FerriteCore (MIT) - memoria
- BlockStateCache / FastMap: deduplicar los mapas de propiedades de los
  BlockState y su tabla de vecinos.
- PatchedDataComponentMap: deduplicar los componentes de los ItemStack.
Aplica a contenedores paletted y componentes de items; clave en 1 GB.

### ImmediatelyFast (LGPL) - render inmediato
Buffer propio con batching de draws y subida a GPU más eficiente para
immediate mode (texto, HUD, block entities, partículas). Aplica a nuestra
capa de HUD (HudBatch).

### Exordium (GPL) - HUD a menos FPS
Renderiza HUD y pantallas a un framerate fijo menor, liberando CPU/GPU para
el mundo. Aplica a nuestra lógica de frames.

### BadOptimizations (ISC)
- No actualizar el lightmap si nada que afecte brillo cambió.
- No hacer lógica de debug en release.
- Optimizar el color del cielo.

### MoreCulling / Cull Less Leaves
- MoreCulling: cull shapes por estado/modelo, caras por modelo, block entities.
- CullLessLeaves: hojas con niveles de culling.
Aplica a nuestro mesher/culling si aún no lo hace.

### Krypton (LGPL) - red
Compresión zlib nativa, agrupar flushes de paquetes, pooling de buffers,
micro-optimizaciones de serialización. Aplica a `horizon-protocol`/`horizon-net`.

### C2ME (LGPL) - chunks en paralelo
Paraleliza la generación de chunks (worker pools, IO threads). Horizon ya
tiene ticking por regiones y threads de meshing: aplica parcialmente.

### ServerCore (MIT) - servidor
Activation range de entidades (ya portado), breeding cap, spawns, cargas
sincrónicas, ticking. El resto es evaluable uno a uno.

### Memory Leak Fix (LGPL-2.1)
Fixes puntuales de leaks de vanilla. Aplica sólo si Horizon reproduce esos
bugs; revisar caso por caso.

### FastRandom - NO aplicar
Reemplaza el sistema RNG. Horizon espeja el RNG vanilla en orden de draws:
cambiarlo rompe parity. Sólo sería aceptable en sistemas no observables.

### ThreadTweak - NO aplicar como mod
Prioridades/cantidad de threads. Nuestro script de port ya fija governors y
prioridades; el ajuste fino de threads va en el engine, no como mod.

### Sodium / Iris / Embeddium / VulkanMod / Oculus - NO portables
Son reemplazos completos del renderer/backends de Java. Ideas sueltas
(culling, batching) ya cubiertas por MoreCulling/ImmediatelyFast.

### Distant Horizons / Dynamic FPS / Chunky - fuera de alcance
LODs, limitar FPS sin foco y pregeneración son features grandes o ya
cubiertas por nuestro frame_autotune / ticking por regiones; no son
optimizaciones internas que se puedan portar tal cual.

## Siguientes pasos sugeridos (en orden)

1. Alternate Current en `horizon-world` (redstone wire), con sus tests de
   paridad de redstone.
2. BoxOctree de StructureLayoutOptimizer en la generación de jigsaw.
3. Lithium: hopper sleeping, block entity sleeping, heightmap combinado,
   tick scheduler y cache de path types.
4. FerriteCore: deduplicación de BlockState maps y componentes de items.
5. Light engine: evaluar ScalableLux/Starlight.

## Cobertura del top 100 (todo mod open source)

Veredicto por mod, ordenado por descargas. **Sí** = técnica aplicable a Horizon;
**Parcial** = sólo alguna idea; **No** = sin ganancia aplicable (motivo).

| Mod | Licencia | Veredicto | Motivo |
|---|---|---|---|
| sodium | LicenseRef-Polyform-Shield-1.0.0 | Parcial | reemplazo del renderer Java: sólo ideas de culling/batching |
| iris | LGPL-3.0-only | No | shaders: no aplica |
| entityculling | LicenseRef-tr7zw-Protective-License | Parcial | culling de entidades por visibilidad; licencia restrictiva, sólo ideas |
| ferrite-core | MIT | Sí | deduplicación de memoria (spec opts-memory) |
| lithium | LGPL-3.0-only | Sí | ticking/AI/collections del servidor (spec opts-ticking) |
| immediatelyfast | LGPL-3.0-or-later | Sí | batching del immediate mode (spec opts-render) |
| sodium-extra | LGPL-3.0-only | No | toggles de settings: sin ganancia de engine propia |
| modernfix | LGPL-3.0-only | Sí | arranque y fixes: revisar ítem por ítem |
| moreculling | GPL-3.0-only | Sí | culling por modelo/estado |
| dynamic-fps | MIT | Parcial | limitar FPS sin foco: cerca de frame_autotune |
| badoptimizations | ISC | Sí | cache de lightmap y micro-opts |
| krypton | LGPL-3.0-only | Sí | stack de red (spec opts-net) |
| language-reload | MIT | No | feature de UI |
| c2me-fabric | LGPL-3.0-only | Sí | generación de chunks en paralelo |
| debugify | LGPL-3.0-only | Parcial | fixes de bugs: sólo los que Horizon reproduzca |
| distanthorizons | LGPL-3.0-only | No | LODs: feature grande de render |
| oculus | LGPL-3.0-only | No | shaders |
| memoryleakfix | LGPL-2.1-only | Parcial | fixes de leaks puntuales: sólo si Horizon reproduce el bug |
| embeddium | LGPL-3.0-only | Parcial | reemplazo del renderer Java |
| modelfix | GPL-3.0-only | No | fix visual de modelos |
| packet-fixer | MIT | No | paquetes fuera de los límites del protocolo: no es un problema nuestro |
| cubes-without-borders | MIT | No | feature de ventana sin bordes |
| rrls | OSL-3.0 | Parcial | fix de carga de OpenGL en Linux: revisar si aplica |
| fast-ip-ping | LGPL-3.0-only | No | ping de la lista de servidores (UI) |
| lmd | LGPL-3.0-only | No | cambia mecánica de despawn: no es optimización transparente |
| ebe | LGPL-3.0-only | Sí | batching de block entity rendering (opts-render) |
| fastquit | MIT | Parcial | volver al menú mientras guarda: UX, no engine |
| modern-ui | LGPL-3.0-or-later | No | feature de UI/fuentes |
| crash-assistant | LicenseRef-LicenseRef-KostromDan-MML-1.1.3 | No | asistente de crash |
| sodium-options-api | LGPL-3.0-only | No | API de UI |
| chunky | GPL-3.0-only | No | herramienta de pregeneración, no optimización de engine |
| sodium-dynamic-lights | MIT | No | feature de luces dinámicas |
| servercore | MIT | Sí | tick del servidor, evaluar ítem por ítem |
| particle-core | MIT | Sí | batching de partículas (opts-render) |
| ixeris | LGPL-3.0-only | Parcial | restructura del render thread: idea parcial |
| chloride | LicenseRef-Defensive-Public-Source-Non-Commercial-License-v1.0.1 | Parcial | culling/entity distance; licencia no libre, sólo ideas |
| bettergrassify | Apache-2.0 | No | feature visual |
| vmp-fabric | MIT | Parcial | lógica del servidor: muchas ideas, poca reutilización directa |
| scalablelux | LGPL-3.0-only | Sí | motor de luz stateless, sucesor de Starlight |
| tooltipfix | MIT | No | fix visual de tooltips |
| starlight | LGPL-3.0-only | Sí | motor de luz stateless (spec opts-lighting) |
| starlight-forge | LGPL-3.0-only | Sí | motor de luz stateless |
| lazydfu | MIT | Sí | arranque diferido (opts-ticking/arranque) |
| fastload | LGPL-2.1-only | Sí | arranque |
| ai-improvements | LicenseRef-All-Rights-Reserved | Sí | mejoras de AI de mobs; ARR: sólo ideas (opts-ticking) |
| boat-item-view | LGPL-3.0-only | No | feature visual |
| modernfix-mvus | LGPL-3.0-only | Sí | fork de ModernFix |
| leaves-be-gone | MPL-2.0 | No | feature visual |
| sodium-extras | LGPL-3.0-only | No | toggles de settings |
| better-block-entities | LGPL-3.0-or-later | Sí | batching de block entities (opts-render) |
| alternate-current | MIT | Sí | redstone wire no-locacional (spec opts-redstone) |
| cull-leaves | MIT | Sí | culling de hojas |
| threadtweak | MIT | No | prioridades de threads: ya cubierto por el script del port |
| zfastnoise | MPL-2.0 | Sí | ruido de worldgen (verificar si aplica al motor) |
| asyncparticles | LGPL-3.0-only | Sí | partículas asíncronas (opts-render) |
| better-beds | MIT | No | feature visual |
| ksyxis | MIT | Parcial | carga de mundo salteando chunks: riesgo de parity |
| structure-layout-optimizer | MIT | Sí | BoxOctree de piezas jigsaw (spec opts-worldgen) |
| notenoughrecipebook | LicenseRef-All-Rights-Reserved | No | feature de UI |
| rubidium-extra | LGPL-3.0-only | No | toggles de settings |
| gputape | GPL-3.0-only | No | render backend alternativo |
| forcecloseworldloadingscreen | MIT | Parcial | salta pantallas de carga: UX |
| cull-less-leaves | LGPL-3.0-only | Sí | culling de hojas |
| nvidium | LGPL-3.0-only | No | backend de render específico de NVidia |
| faster-random | Apache-2.0 | No | cambia la secuencia RNG: rompe parity |
| radium | LGPL-3.0-only | Sí | fork de Lithium, mismas ideas |
| you-shall-not-spawn | LicenseRef-AGNYA-License | No | feature de spawn |
| async-locator | MIT | Sí | locate de estructuras asíncrono |
| sodium-options-mod-compat | LicenseRef-Tonis-MMC-License | No | API de UI |
| gnetum | LGPL-3.0-only | Sí | updates de HUD repartidos en frames (opts-render) |
| sodiumleafculling | MIT | Sí | culling de hojas |
| krypton-fnp | LGPL-3.0-only | Sí | stack de red, fork |
| exordium | GPL-3.0-only | Sí | HUD a menos FPS (spec opts-render) |
| redirected | LGPL-3.0-only | No | evita arrays de enum.values(); los enums de Rust ya son zero-cost |
| better-clouds | MPL-2.0 | No | feature visual de nubes |
| flerovium | LGPL-3.0-only | No | backend de render (Embeddium) |
| vulkanmod | LGPL-3.0-only | No | backend de render completo |
| lazy-language-loader | LGPL-3.0-only | Sí | recarga sólo el idioma al cambiarlo (carga) |
| rubidium | LGPL-3.0-only | Parcial | reemplazo del renderer Java |
| entity-view-distance | LGPL-3.0-only | Parcial | distancia de entidades: el port ya tiene activation range |
| huge-structure-blocks | LGPL-3.0-only | Parcial | límites de estructura: feature, no optimización de tick |
| shield-statuses | MIT | No | overlay visual de escudos |
| clean-f3 | MIT | No | UI del F3 |
| feytweaks | MIT | Parcial | signs y beacons: micro-optimizaciones sueltas |
| mobsbegone | MIT | No | feature de spawn blacklist |
| toadlib | GPL-3.0-or-later | No | librería |
| distraction-free-recipes | LicenseRef-Tonis-MMC-License | No | feature de UI |
| iris-flw-compat | CC0-1.0 | No | compat de shaders |
| complete-shield-fixes | MIT | No | fixes de bugs de escudos |
| serverpingerfixer | MIT | No | ping de la lista de servidores (UI) |
| item-obliterator | LicenseRef-AGNYA-License | No | feature de configuración |
| colorwheel | LGPL-3.0-only | No | compat de shaders |
| fast-item-frames | MPL-2.0 | Parcial | render de item frames: batching de block entities |
| icterine | GPL-3.0-or-later | Sí | triggers de advancements |

Total con fuente y licencia: 94 mods.
