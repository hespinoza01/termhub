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
