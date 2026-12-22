# TermHub

Gestor SSH nativo para macOS (estilo Termius) construido sobre libghostty.

## Estado: Fase 0 — prueba de viabilidad

- Ventana SwiftUI con barra lateral que lista los hosts de `~/.ssh/config` (sigue `Include`).
- Doble clic en un host abre una pestaña con una superficie de Ghostty ejecutando `/usr/bin/ssh <alias>`.
- La conexión la resuelve OpenSSH con tu configuración real (llaves, agente de Bitwarden, jump hosts).

## Cómo correrlo

```sh
swift build
swift run TermHub
swift test
```

Requiere macOS 14+ y Xcode 26+ (Swift 6.2).

## Claude Code remoto

Botón **Claude Code** en la pestaña nueva (o ⌥⌘C) abre Claude Code en un servidor, dentro de
`tmux`, por **mosh** (UDP: sobrevive a cortes de red y cambios de Wi-Fi) o por ssh. Cerrar TermHub o
perder la conexión no mata la sesión: al reabrir se engancha a la misma.

El engranaje junto al botón (o *Ajustes de Claude Code…* en el menú Archivo) define:

- **Servidor**: cualquier host de `~/.ssh/config`. Cambiar de servidor es elegir otro; llaves, rutas y
  jump hosts los resuelve OpenSSH como siempre.
- **Conexión**: automática (mosh si está instalado), mosh o ssh. Con ssh se conserva el panel de archivos.
- **Directorio, comando y sesión tmux**: cada directorio tiene su propia sesión (`claude-<proyecto>`).
  El comando por defecto es `$HOME/.local/bin/claude`: `claude` no suele estar en el PATH de una sesión
  no interactiva y tmux lo pasa por un shell, así que `$HOME` lo expande el servidor.
- **Puertos UDP de mosh** (por defecto `60000:60010`): deben estar abiertos en el firewall del servidor.

Requisitos: `mosh` en este Mac (`brew install mosh`), y en el servidor `mosh-server`, `tmux` y Claude Code
con la sesión iniciada. La lógica (validación y armado del comando) vive en `TermHubCore/ClaudeRemote.swift`.

## Decisiones

- **Terminal:** [`libghostty-spm`](https://github.com/Lakr233/libghostty-spm) (wrapper de la comunidad, XCFramework precompilado), fijado a una versión exacta porque la API de libghostty no es estable.
- **SSH:** se delega en OpenSSH; el app no implementa el protocolo para las sesiones de terminal.
- **Seguridad:** el alias del host termina dentro del comando que ejecuta la PTY, por eso solo se aceptan `[A-Za-z0-9._-@]` y no puede empezar con `-` (ver `SSHHost.isSafeAlias`).

## Próximas fases

1. Modelo propio (hosts, grupos, identidades) e importación de `~/.ssh/config`.
2. Identidades: llaves en Keychain / agente Bitwarden, contraseñas vía `SSH_ASKPASS`.
3. Port forwarding.
4. SFTP (Citadel).
5. Explorador S3 / R2 / DO Spaces.
6. Sincronización cifrada: archivo local, S3, Vaultwarden, OneDrive, Google Drive.
7. Revisión de seguridad, firma y notarización.

## Licencia

MIT. Ver [LICENSE](LICENSE). Las dependencias conservan sus propias licencias.
