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
(HORIZON_MOB_ACTIVATION, portado del R36H). Prioridad alta: hopper
sleeping/caching, block entity sleeping, heightmap combinado, tick scheduler,
path node cache y explosiones.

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
