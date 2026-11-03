# Estudio de Warp: qué tomar para TermHub

> Notas de diseño **propias**, escritas a partir de leer el cliente open source de Warp
> (`warpdotdev/warp`, commit `5a55a2a`, 2026-10-28). No contiene código de Warp.
> Las rutas se citan solo como referencia de dónde se observó cada comportamiento.
>
> **Regla de licencia:** Warp es AGPL-3.0 (salvo `warpui`/`warpui_core`, MIT). TermHub
> reimplementa *comportamientos* desde estas notas; nunca copia ni traduce código AGPL.

## 1. Cómo funciona Warp por dentro (lo relevante)

### 1.1 Canal shell → app: "hooks" en secuencias de escape

El shell le habla a Warp escribiendo en la PTY secuencias de escape que el usuario no ve:

- Un **DCS propio** con un **JSON codificado en hexadecimal** (`{"hook": "...", "value": {...}}`).
  Lo codifican en hex para que ningún byte del JSON (unicode, `ESC`, `ST`) cierre la secuencia antes
  de tiempo.
- Hooks principales (`app/assets/bundled/bootstrap/zsh_body.sh`):

| Hook | Cuándo | Para qué |
|---|---|---|
| `InitShell` | Al arrancar el shell | Sesión, shell, usuario, hostname |
| `Bootstrapped` | Terminó la inyección | El shell ya es "inteligente" |
| `Preexec` | Antes de ejecutar un comando | Texto del comando → abre un **bloque** |
| `CommandFinished` | Al volver al prompt | Código de salida + id del siguiente bloque → cierra el bloque |
| `Precmd` | Al dibujar el prompt | cwd, git, prompt, entorno |
| `InputBuffer` | `ESC i` | Recupera lo tecleado antes de que el editor estuviera listo |
| `SSH` / `PreInteractiveSSHSession` | Al iniciar `ssh` | Datos del socket ControlMaster y shell remoto |
| `ExitShell` | Al salir el shell remoto | Liberar recursos de la sesión |

- Hay OSC propios aparte: `9280;A … 9280;B` delimita **resultados de autocompletado**, y otro OSC
  devuelve la salida de los "generators" (ver 1.4).

### 1.2 Bloques

- `preexec` envía el comando que va a correr; `precmd` envía el código de salida y abre el bloque
  siguiente. Cada bloque = comando + salida + exit code + duración.
- **Warp tiene su propio modelo de terminal con una grilla por bloque**
  (`app/src/terminal/model/blocks.rs`, `block.rs`, `blockgrid_*`). Por eso puede colapsar, filtrar,
  compartir y copiar bloques como objetos independientes.
- Las apps de pantalla completa (vim, htop) usan la **pantalla alternativa**; mientras está activa,
  Warp muestra la grilla normal y el teclado/mouse van directo al programa
  (`app/src/terminal/alt_screen/`).

### 1.3 Editor de input

- El editor es **local** (de Warp), no la línea de zsh. Al presionar Enter, Warp escribe en la PTY:
  1. Un atajo que el bootstrap asignó a "vaciar la línea" (`^P` → `kill-buffer`), en todos los
     keymaps (emacs, viins, vicmd) para que funcione aunque el usuario use modo vi.
  2. El comando envuelto en **bracketed paste** (si el shell lo tiene activo).
  3. Enter.
  (`app/src/terminal/writeable_pty/pty_controller.rs`)
- Lo tecleado mientras el editor no estaba listo se recupera con `ESC i` → hook `InputBuffer`.

### 1.4 "Generators": consultas ocultas al shell remoto

- Para autocompletar con datos del servidor (archivos, ramas, procesos), Warp le pide al shell que
  ejecute un comando **en segundo plano** y devuelva la salida por un OSC
  (`<id>;<salida>;<exit_code>`), sin que aparezca en pantalla ni en el historial.
- Si el usuario ejecuta un comando real, los generators pendientes se matan.

### 1.5 Autocompletado

- Dos fuentes:
  1. **Completado nativo de zsh en el shell remoto**: el bootstrap redefine `compadd` para capturar
     lo que el sistema de completado de zsh propondría y lo manda entre los OSC `9280;A`/`9280;B`.
     Así completa **lo que exista en el servidor** sin tener que conocerlo.
  2. **Especificaciones de comandos** (estilo Fig) en `command-signatures-v2/`.

### 1.6 SSH "warpificado"

Flujo de `warp_ssh_helper` (`zsh_body.sh`, líneas ~1040–1240):

```mermaid
sequenceDiagram
    participant U as Usuario
    participant L as Shell local (bootstrapped)
    participant S as ssh
    participant R as Shell remoto
    participant W as App Warp
    U->>L: ssh pcsnu-core
    L->>L: ¿sesión interactiva? (sin -T/-W, 1 destino)
    L->>W: hook PreInteractiveSSHSession
    L->>S: ssh -t -o ControlMaster -o ControlPath=<socket> host "<script remoto>"
    S->>R: script: exporta TERM_PROGRAM, emite hook SSH
    R->>R: crea dir temporal, escribe .zshenv mínimo, exec zsh con ZDOTDIR=temp
    R->>W: hook InitShell
    W->>R: pega el bootstrap completo en la PTY
    R->>R: carga .zshenv/.zprofile/.zshrc reales del usuario, borra dir temporal
    R->>W: hook Bootstrapped
```

Puntos finos observados:
- Solo envuelve sesiones **interactivas**; `ssh host comando`, `-T`, `-W` van a `ssh` normal.
- Si el `ssh_config` define `RemoteCommand`, no puede warpificar → `ssh` normal.
- Usa un **ControlMaster propio** (o reutiliza el del usuario si está vivo) para tener un canal
  extra hacia el servidor sin abrir otra conexión.
- Desactiva el *instant prompt* de powerlevel10k y su línea extra en blanco: interfieren.
- Deja un dir temporal en el servidor durante el arranque y lo borra después.

## 2. Diferencias clave con TermHub

| Aspecto | Warp | TermHub hoy |
|---|---|---|
| Emulador | Propio, una grilla **por bloque** | libghostty: **una sola grilla** |
| Canal shell → app | DCS/OSC propios con JSON | libghostty-spm **solo expone eventos estándar**: fin de comando con exit code y duración (OSC 133), cwd (OSC 7), título, notificaciones, progreso. **No** reenvía DCS/OSC personalizados |
| Cómo se lanza SSH | Desde un shell local bootstrapped | TermHub ejecuta `/usr/bin/ssh` directamente → **controlamos el comando completo** (ventaja) |
| Integración de shell disponible | Propia (AGPL) | libghostty-spm trae una integración zsh/bash **MIT** que emite OSC 133 A/B/C/D, OSC 7 y título |

Consecuencias:
1. **Bloques "completos" estilo Warp (grilla por bloque) no son viables con libghostty.** Sí son
   viables "bloques ligeros": marcas de prompt, saltar entre comandos (`jumpToPrompt`), exit code y
   duración del último comando, resaltado de comandos fallidos.
2. **No podemos usar un canal en banda con mensajes propios** sin modificar libghostty. Alternativa
   mejor: **canal lateral por SSH ControlMaster** (`ssh -S <socket> host '<comando>'`), que no ensucia
   la PTY ni compite con el usuario.
3. Como TermHub arma el comando `ssh`, podemos **inyectar la integración remota sin depender de un
   shell local**, con la misma técnica de `ZDOTDIR` temporal pero usando los scripts MIT.

## 3. Qué traer a TermHub y cómo

| # | Función | Diseño en TermHub | Viabilidad | Dificultad |
|---|---|---|---|---|
| 1 | **Integración remota de shell** (base de todo lo demás) | `ssh -t … host '<script>'`: crea `ZDOTDIR` temporal con un `.zshenv` que carga la integración MIT de libghostty y luego los rc del usuario; borra el temporal. Solo para sesiones interactivas y sin `RemoteCommand`. Desactivar instant prompt de p10k | Alta | Media |
| 2 | **Bloques ligeros** | Exit code + duración por comando (`terminalDidFinishCommand`), marcador ✓/✗ en la pestaña, navegación ⌘↑/⌘↓ entre prompts, notificación al terminar comandos largos | Alta (depende de 1) | Baja |
| 3 | **Editor de input moderno** | `NSTextView` nativo bajo la terminal; Enter = vaciar línea + bracketed paste + Enter. Se oculta mientras corre un comando enviado desde el editor (lo sabemos: lo enviamos nosotros) y vuelve cuando llega el fin de comando | Media | Media-alta |
| 4 | **Canal lateral ControlMaster** | Al conectar: `ControlMaster=auto` + `ControlPath` en dir propio (`~/Library/Application Support/TermHub/sockets`, permisos 0700). Consultas ocultas: `ssh -S socket host 'cmd'` | Alta | Media |
| 5 | **Autocompletado remoto** | Sobre 4: listar archivos/dirs del cwd (OSC 7), ramas de git, etc. Opcional: especificaciones de comandos estilo Fig (`withfig/autocomplete`, MIT) | Media | Alta |
| 6 | **Historial por host con búsqueda** | Local (SQLite/JSON) alimentado por los comandos enviados desde el editor | Alta | Baja |
| 7 | **Comandos guardados (snippets)** por host/grupo | Local + sync de la fase 6 | Alta | Baja |

**Descartado:** IA, Warp Drive, cuentas, telemetría, sesiones compartidas, notebooks.

## 4. Orden propuesto

1. Cerrar pendientes actuales (4 MEDIUM + commit inicial).
2. **Spike** (1 día): integración remota con `ZDOTDIR` temporal contra `pcsnu-core` y verificar que
   llegan `terminalDidFinishCommand` y OSC 7. Es la pieza de la que depende todo.
3. Bloques ligeros (2) + historial (6).
4. Canal ControlMaster (4).
5. Editor de input (3).
6. Autocompletado (5) y snippets (7).

## 5. Riesgos y preguntas abiertas

- **Escritura en el servidor:** el dir temporal y los sockets tocan el remoto/local. Usar `mktemp`
  en `$TMPDIR`/`/tmp` (no en `$HOME` como Warp) y limpiar siempre. Validar en servidores con
  `/tmp` noexec.
- **Shells remotos distintos de zsh/bash:** caer a `ssh` normal sin integración.
- **powerlevel10k** en los servidores (lo vimos en `pcsnu-core`): instant prompt y prompt sparse
  rompen la detección; hay que neutralizarlos como hace Warp.
- **Seguridad del canal lateral:** el socket ControlMaster da acceso al servidor sin reautenticar.
  Directorio 0700, vida limitada a la pestaña, cerrar con `ssh -O exit`.
- **Editor + modo vi del usuario:** "vaciar línea" debe funcionar en todos los keymaps; requiere
  que la integración asigne un atajo propio (como hace Warp), no confiar en `Ctrl+U`.
- **Por verificar en libghostty-spm:** si expone el estado de pantalla alternativa y si permite
  leer el texto de la salida de un comando (para "copiar salida del bloque").

## Resultado del spike de integración remota (2026-11-03)

Probado contra `pcsnu-core` (Ubuntu, zsh 5.9) sin tocar el servidor:

```sh
ssh -tt pcsnu-core '
  d=$(mktemp -d) && trap '\''rm -rf "$d"'\'' EXIT HUP INT TERM &&
  printf %s <base64 de zsh/.zshenv> | base64 -d > $d/.zshenv &&
  printf %s <base64 de zsh/ghostty-integration> | base64 -d > $d/ghostty-integration &&
  [ -n "${ZDOTDIR+x}" ] && export GHOSTTY_ZSH_ZDOTDIR="$ZDOTDIR"
  ZDOTDIR=$d zsh -il'
```

- Los dos archivos son la integración MIT de libghostty-spm. El comando completo mide unos 7.8 KB.
- **Llega:**
  - OSC 133 `A` (inicio de prompt), `C` (inicio de salida) y `D;<exit>` con el código correcto (`0` y `1`).
  - OSC 7 `file://pcsnu-core/<cwd>`, que se actualiza con `cd`.
  - OSC 1/2 (título).
- **No llega:** OSC 133 `B` (fin de prompt), porque la integración no lo emite.
- **Limpieza:** el directorio temporal se borra al salir y en el servidor no queda nada. En la prueba se borraba solo al terminar zsh con normalidad. El `trap` de arriba también lo borra si la conexión se cae.
- **Falta para producción:**
  - Detectar el shell remoto. Esto funciona con zsh. Para bash: `ghostty.bash` + `bash-preexec`, y otro shell → `ssh` normal.
  - No usarlo con `RemoteCommand` ni con comandos que no sean interactivos.
  - Comprobar dentro de la app que libghostty-spm dispara `terminalDidFinishCommand` con estos OSC.

### Integración en la app (2026-11-03, rama `feat/explorador-archivos-editor`)

- **Dónde vive:** `RemoteShellBootstrap` (Core) arma el comando remoto y `SessionStore.open` lo usa en cada sesión SSH. Siempre se abre un ControlMaster propio.
- **Shells:**
  - zsh: `ZDOTDIR` temporal.
  - bash: contrato `GHOSTTY_BASH_INJECT=1 ENV=… bash --posix -il`.
  - otros shells: `$SHELL -l` sin integración.
  - Todo va envuelto en `exec /bin/sh -c '…'` para que funcione aunque el shell de login sea fish o csh. El comando completo mide unos 36 KB.
- **Ghostty descarta el OSC 7 cuyo host no es la Mac.** Comprobado en la app: con `file://pcsnu-core/…`, `workingDirectory` queda en `nil`.
  - La copia remota de los scripts reporta `file://localhost/<ruta>`, y entonces sí llega (`/root` → `/etc` tras `cd`).
  - La app sabe que la sesión es remota, así que esa ruta se interpreta como del servidor.
- **bash remoto** (`SHELL=/bin/bash`): llegan OSC 7 y OSC 133 A/B/C/D.
- **Se omite la integración** si `ssh -G <alias>` trae `remotecommand` o un `sessiontype` distinto de `default`.
