# Fase 2: plan para App Store comercial con código abierto

Fecha: 2026-12-05. Sustituye a la "FASE 2" de `docs/AUDITORIA-2026-12.md` (sección J) y la amplía con el modelo de distribución elegido.

**Modelo elegido**: KernelPlay open source bajo AGPLv3, publicado en la App Store, con ingresos por compras dentro de la app o suscripción, igual que Manic EMU. Base de licencias: `docs/NUCLEOS-Y-LICENCIAS-APPSTORE.md`. No es asesoramiento legal: validarlo con un abogado antes de publicar.

## Estado comprobado en el código (no supuesto)

| Punto | Estado actual |
|---|---|
| Licencia del repo | Repo `Barraca-Ship/KernelPlay` **público y sin licencia** (`gh repo view`: `licenseInfo: null`). Un único autor en el historial, así que el titular puede relicenciar sin pedir permiso a nadie. |
| Consolas | 11 casos en `ConsoleID` (`KernelPlay/Core/Models/Console.swift:35`): switch, wii, gamecube, 3ds, psp, nds, ps1, n64, gba, snes, megadrive. |
| Asignación de núcleo | `switch` fijo en `LibretroCoreAdapter.subCoreFrameworkName(for:)` (`LibretroCoreAdapter.swift:671`). Ya existe `isSubCoreEmbedded(for:)`, útil para ocultar consolas cuyo núcleo no va en el IPA. |
| Núcleos no comerciales | Snes9x (`CoreSnes9x`) y Genesis Plus GX (`CoreGenesisPlusGX`, solo `md/gen/smd`). Aparecen en `scripts/build_libretro_cores_ios.sh`, `.github/workflows/build-ios.yml` (caché, empaquetado y verificación), `LibretroCoreAdapter.swift` y `Tests/CloudStreamVFSTests`. |
| JIT | `JITDetector.swift`, `JITActivationSheet.swift`, `jitRequirement` en `ConsoleSpec`, "StikDebug" en `Info.plist`. 11 archivos lo referencian. |
| StoreKit | No existe ningún código de compras. |
| Variantes de compilación | No hay flags `KP_APPSTORE` ni `KP_SIDELOAD` en `project.yml`. |
| `PrivacyInfo.xcprivacy` | No existe. Sin él, la subida a App Store Connect se rechaza. |
| Telegram / Teldrive | 14 archivos Swift. `KernelTelegramBridge.xcframework` enlazado en `project.yml`. |

## Principios

- Un solo código y dos variantes por flag: **App Store** y **Sideload**. La variante Sideload conserva todo lo que funciona hoy.
- Nada se elimina de Sideload sin justificarlo. En App Store se oculta o no se empaqueta.
- Cada bloque termina con el CI en verde y su verificación descrita abajo. Si algo no se puede verificar (por ejemplo, en un dispositivo), se indica.
- No se distribuyen ROMs, BIOS, claves ni firmware, y no se enlaza a fuentes de ellos.

## Orden de los bloques

```
2A Licencia y avisos ──┐
2B Base técnica ───────┼─> 2C Variantes ──> 2D Cambio de núcleos ──> 2E Núcleos nuevos
                       │                                         └─> 2F Compras (StoreKit 2)
2G Resto de la Fase 2 original (en paralelo cuando no toque los mismos archivos)
```

### 2A. Licencia, avisos y código fuente (riesgo bajo, sin tocar el runtime)

1. `LICENSE` con AGPL-3.0-or-later en la raíz. AGPL es obligatoria por MeloVertex y ClownMDEmu.
2. Excepción de App Store en el código propio, solo en el código de KernelPlay: un permiso adicional de la sección 7 de la GPLv3 para distribuir por la App Store. No sirve para el código de terceros, que siguen con su licencia (es el riesgo que queda, como en Manic).
3. `THIRD_PARTY_NOTICES.md` y una carpeta `KernelPlay/Resources/Licenses/` con el **texto completo** de cada licencia (GPL-2.0, GPL-3.0, AGPL-3.0, MPL-2.0, Apache-2.0, MIT) y el aviso de copyright de cada componente.
4. `AboutLicensesView`: mostrar el texto completo de cada licencia desde el bundle. Añadir el enlace al código de **esta compilación**: el CI escribe el SHA del commit en `Info.plist` (`KPSourceRevision`) y la vista enlaza a `github.com/Barraca-Ship/KernelPlay/tree/<sha>`.
5. Parches propios a núcleos (`scripts/ppsspp_patch` y los que apliquen los scripts): deben estar en el repo público. Hay que comprobar que ninguno se descarga de un sitio privado.

Verificación: el CI compila; la pantalla "Acerca de" muestra los textos completos; el enlace del SHA abre el commit correcto.

**Estado (2026-12-05)**: implementado, sin commit y sin compilar todavía (falta pasar el CI).

Hecho:
- `LICENSE` (AGPL-3.0).
- `LICENSING.md`.
- `THIRD_PARTY_NOTICES.md`.
- `Resources/Licenses/` con 16 textos sacados de cada repo en su revisión fijada, más el permiso adicional.
- `AboutLicensesView`: fila de KernelPlay enlazada al commit, detalle por componente y texto completo de cada licencia.
- Variable `KP_SOURCE_REVISION`, que el CI rellena: en un PR, con el commit de la rama; en un push, con `github.sha`.
- Sección "Licencia" en el README.

Hallazgos:
- `BreakpointJIT.framework` (binario precompilado de MeloVertex) **no tiene licencia declarada**.
- Parte del código antiguo de MeloVertex estaba bajo la "MeloNX License", que tiene una restricción de uso.
- Ninguno de los dos debe ir en la variante App Store (2C).

Pendiente:
- Copiar a la app los avisos de las bibliotecas internas de cada núcleo grande.
- Listar los módulos Go transitivos.
Ambos figuran en "Known gaps" de `THIRD_PARTY_NOTICES.md`.

### 2B. Base técnica previa (de la Fase 2 original)

Se adelantan porque los bloques siguientes dependen de ellos.

1. **`os.Logger` por subsistema** y diagnóstico exportable (B8). Necesario para depurar el cambio de núcleos y las compras.
2. **Cabecera en los save states** con el ID del núcleo y su versión (B5). Es **imprescindible antes de 2D**: los estados de Snes9x y GPGX no se pueden cargar en bsnes ni en ClownMDEmu. Con la cabecera, la app detecta el estado incompatible y avisa en vez de cargar basura o colgarse.
3. **Registro de núcleos guiado por datos**: sustituir el `switch` de `subCoreFrameworkName` por una tabla `CoreDescriptor` con estos campos:
   - consola;
   - framework;
   - licencia;
   - si es comercial o no;
   - si necesita JIT;
   - variantes en las que se incluye.
   Evita duplicar la lógica al añadir consolas en 2E y es lo que consulta la variante en 2C.

Verificación: el CI compila y los tests pasan. Hay que añadir tests de la cabecera (los estados antiguos sin cabecera se siguen cargando) y del registro (cada `ConsoleID` tiene núcleo en Sideload).

### 2C. Variantes App Store y Sideload (I)

1. En `project.yml`, configuraciones `Release-AppStore` y `Release-Sideload` con `SWIFT_ACTIVE_COMPILATION_CONDITIONS` igual a `KP_APPSTORE` o `KP_SIDELOAD`, y `Info.plist` y entitlements distintos.
2. `BuildFlavor.swift`: un único punto que lee el flag. El resto del código pregunta a `BuildFlavor`, sin `#if` repartidos.
3. En la variante App Store:
   - Consolas visibles: las que no necesitan JIT y tienen un núcleo compatible con la venta. Switch no aparece.
   - GameCube, Wii y 3DS: ocultas por defecto. Propuesta: no incluirlas en la primera versión de la tienda (sin JIT, Dolphin es inutilizable y Azahar muy lento) y valorarlas después con pruebas en dispositivo.
   - Sin `JITDetector`, `JITActivationSheet`, `csops`, la clave "StikDebug" de `Info.plist` ni el framework `BreakpointJIT`.
   - Sin el escáner de Telegram, Teldrive ni las descargas desde cualquier URL. Se mantienen la importación de archivos, Wi-Fi local, WebDAV propio y los proveedores de nube del usuario.
   - `CFBundleDocumentTypes` con `UTImportedTypeDeclarations` por extensión.
4. `PrivacyInfo.xcprivacy` en **las dos variantes**, declarando UserDefaults, marcas de tiempo de archivos y espacio en disco.
5. Interruptor "Buscar carátulas en internet", con un aviso de que los títulos se envían a servicios externos.
6. CI: dos IPAs. El de App Store se verifica con un script que falla si encuentra `CoreSnes9x`, `CoreGenesisPlusGX`, `KernelCoreMeloVertex`, `BreakpointJIT`, `KernelTelegramBridge` o la cadena "StikDebug".

Verificación: los dos IPAs se compilan y el script de contenido del IPA pasa. En el simulador, la variante App Store no muestra Switch ni opciones de JIT.

Riesgo: las rutas de código con `#if` que no se compilan en una variante pueden romperse sin que nadie lo vea. Por eso el CI compila **las dos** en cada PR.

### 2D. Sustituir los núcleos no comerciales

| Consola | Sale | Entra | Notas |
|---|---|---|---|
| SNES | Snes9x | **bsnes** (`libretro/bsnes`, GPL-3.0) | bsnes es más exigente con la CPU que Snes9x. Hay que medirlo en un iPhone de gama baja (A12 o A13). Alternativa más ligera: Mesen-S, dentro de Mesen2, GPL-3.0. |
| Mega Drive | Genesis Plus GX | **ClownMDEmu** (`Clownacy/clownmdemu-libretro`, AGPL-3.0) | Cubre `md/gen/smd`, igual que hoy. También Mega CD, que hoy no se ofrece. |

Pasos:

1. Funciones `build_bsnes` y `build_clownmdemu` en `build_libretro_cores_ios.sh` con commit fijado, más caché y empaquetado en el CI.
2. Entradas nuevas en el registro de 2B y retirada de Snes9x y GPGX en las dos variantes. Mantenerlos en Sideload solo tendría sentido si esa variante fuera gratuita y no comercial; con el modelo elegido, salen de ambas.
3. Migración:
   - Las partidas guardadas (`.srm`, SRAM de cartucho) son el formato del juego, no del núcleo, y deberían funcionar. Hay que verificarlo con 2 o 3 juegos por consola.
   - Los save states antiguos se marcan como "creados con un núcleo anterior": se pueden borrar o exportar, pero no cargar. La nota de la versión lo explica.
4. Revisar los mapeos de mandos, trucos (`CheatStore`) y logros por consola: los IDs de las opciones de núcleo cambian.
5. Actualizar `AboutLicensesView`, `THIRD_PARTY_NOTICES.md` y los tests que nombran los frameworks.

Verificación:
- El CI compila los núcleos nuevos y los verifica con `verify_framework_binary`.
- La prueba en dispositivo (no se puede hacer desde aquí) consiste en arrancar, guardar SRAM, cerrar, volver a abrir y comprobar que la partida sigue, y medir los FPS en un modelo antiguo.

### 2E. Núcleos nuevos (sin JIT y con licencia compatible)

Cada consola nueva necesita:
- un caso en `ConsoleID` con su `ConsoleSpec`;
- las extensiones;
- la función de compilación con caché en el CI;
- la distribución de los controles táctiles;
- la entrada en el registro;
- el aviso en "Acerca de".

Se hace por oleadas, cada una en su PR.

| Oleada | Consolas y núcleo | Motivo |
|---|---|---|
| 1 | NES (Nestopia UE o FCEUmm, GPL-2.0)<br>Game Boy y Color (SameBoy, MIT; o Gambatte, GPL-2.0)<br>Master System, Game Gear y SG-1000 (Gearsystem, GPL-3.0)<br>PC Engine (Beetle PCE Fast, GPL-2.0)<br>Atari 2600 (Stella, GPL-2.0) | Ligeros, estables y muy pedidos. Funcionan bien sin JIT. |
| 2 | WonderSwan, Neo Geo Pocket y Virtual Boy (Beetle, GPL-2.0)<br>Atari 7800 (ProSystem, GPL-2.0)<br>Lynx (Beetle Lynx, GPL-2.0)<br>Pokémon mini (PokeMini, GPL-3.0+) | Consolas pequeñas y núcleos sencillos. |
| 3 (experimental) | Dreamcast (Flycast, GPL-2.0)<br>Saturn (Beetle Saturn o Yabause, GPL-2.0) | Sin JIT van con intérprete: hay que medir antes de prometerlas. Saturn necesita BIOS del usuario. |
| Aplazado | Arcade (MAME), C64, Amiga, DOS | Gestión de romsets, teclado y ratón: es trabajo de UI propio (Fase 4). |

Hay que revisar la licencia de cada núcleo en su commit fijado antes de integrarlo, como se hizo en `NUCLEOS-Y-LICENCIAS-APPSTORE.md`. Las licencias pueden cambiar, como pasó con DuckStation en 2024.

Verificación por consola:
- El CI compila y verifica el binario.
- Un test del registro comprueba que la consola tiene núcleo y extensiones.
- En dispositivo hay que arrancar un homebrew de dominio público, de los que hay para casi todas estas consolas, para no depender de juegos comerciales en las pruebas.

### 2F. Compras dentro de la app (StoreKit 2)

**Qué se cobra**: solo funciones de la app. Nunca juegos, BIOS ni acceso a "contenido". Propuesta de "KernelPlay Plus", como suscripción anual o mensual con una opción de pago único:

- Sincronización de partidas y estados por iCloud (D5).
- Temas, iconos alternativos y personalización de controles (editor de la Fase 4).
- Perfiles por consola y modo fiesta (Fase 5).
- La emulación básica de todas las consolas de la tienda es gratis. Cobrar por una consola es legal, pero da mala imagen en una app GPL y facilita que aparezcan forks gratuitos.

**Implementación**:
1. `EntitlementStore` (`@MainActor`, observable) con `Product.products(for:)`, `Transaction.currentEntitlements` y `Transaction.updates`.
2. Una pantalla de suscripción con `SubscriptionStoreView` (iOS 17) y el botón "Restaurar compras", obligatorio según la guía 3.1.1.
3. Un archivo `.storekit` para probar en el simulador y en los tests sin App Store Connect.
4. En la variante Sideload, las funciones de pago quedan desbloqueadas o se ocultan las compras (a decidir). Al ser AGPL, cualquiera puede compilarlas igualmente.

**Requisitos del usuario (no se pueden hacer desde aquí)**:
- Cuenta de Apple Developer con el acuerdo de apps de pago firmado.
- Datos fiscales y bancarios.
- Productos creados en App Store Connect.

Verificación: tests con `SKTestSession` (compra, cancelación, renovación, restauración) en el simulador del CI.

### 2G. Resto de la Fase 2 original

En paralelo cuando no comparten archivos con los bloques anteriores:

- `PlayerError` con acciones y botón Reintentar (B9).
- Copias de seguridad completas con restauración atómica y exclusión de iCloud (B1, B2).
- Importación no bloqueante (B3, B13).
- Target de tests (E11). Se adelanta a 2B si el target actual no basta para los tests nuevos.
- Dividir `GameSessionView` y `GameDetailView` (E10).
- Endurecer el CI (B18, E12).
- Switch: propagar los errores asíncronos al usuario. Necesita ampliar la ABI de `KernelCoreMeloVertex`, que queda pendiente de la Fase 1, y solo afecta a Sideload.

## Riesgos

| Riesgo | Mitigación |
|---|---|
| Un autor de un núcleo GPL pide la retirada de la app (precedente VLC, 2011) | Cumplir a rajatabla: código público por versión, avisos y textos completos. No hay mitigación total: es el riesgo que asume el modelo. |
| Apple rechaza la app por la guía 4.7 o la 5.2 | Variante sin JIT, sin descargas desde terceros ni Telegram, aviso legal y nombres de consola descriptivos sin logos. |
| bsnes demasiado lento en dispositivos antiguos | Medirlo antes de retirar Snes9x. Si no basta, usar Mesen-S. |
| Save states antiguos de SNES y Mega Drive inservibles | Cabecera (2B) y aviso claro. SRAM compatible, pendiente de verificar en dispositivo. |
| `#if` que rompe una variante sin que se note | El CI compila las dos variantes en cada PR. |
| El IPA de App Store incluye un componente que no debe | Script del CI que inspecciona el IPA. |
| La AGPL obliga a publicar también el código del servidor si hay servicios de red propios | Hoy no hay backend propio. Si se crea uno para la suscripción o la sincronización, hay que publicarlo o usar solo iCloud/CloudKit. |

## Decisiones pendientes del usuario

1. Confirmar la licencia **AGPL-3.0-or-later** con la excepción de App Store en el código propio.
2. Primera versión en la tienda: ¿sin GameCube, Wii ni 3DS (propuesta) o con esas consolas marcadas como experimentales?
3. Contenido de "KernelPlay Plus" y precio. Puede decidirse más tarde, antes de 2F.
4. En Sideload, ¿funciones de pago desbloqueadas o compras ocultas?

## Cómo arranca

Primer PR: **2A** (licencia y avisos). Riesgo bajo, no toca el runtime y desbloquea todo lo demás. Después, **2B → 2C → 2D**, un PR por bloque, en ramas `phase2/<bloque>`.
