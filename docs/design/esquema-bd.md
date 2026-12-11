# Esquema de la BD local de TermHub

Archivo: `~/Library/Application Support/TermHub/termhub.sqlite` (SQLite 3, modo WAL).

Es la fuente de verdad de los hosts creados en TermHub, los grupos y los metadatos.
`~/.ssh/termhub.conf` es solo una exportación: se regenera desde aquí y no se lee de vuelta.

## Convenciones (neutrales a la plataforma)

El formato no depende de Swift: una versión de TermHub en Windows/Linux (Rust, .NET…)
debe poder leer y escribir este archivo con cualquier driver de SQLite.

| Dato | Representación |
|---|---|
| Identificadores | `TEXT`, UUID v4 en minúsculas (`3f2a…-…`) |
| Fechas | `TEXT`, ISO-8601 UTC con milisegundos (`2026-10-30T17:00:00.123Z`); se ordenan como texto |
| Booleanos | `INTEGER` 0/1 |
| Enums | `TEXT` en minúsculas (`os`: `ubuntu`, `debian`, `centos`, `redhat`, `alpine`, `linux`, `windows`, `macos`) |
| Borrado | lógico: `deleted_at` con la fecha; la fila se conserva para el sync |

`updated_at` cambia en cada modificación. `id`, `updated_at` y `deleted_at` existen para
sincronizar entre dispositivos (last-writer-wins por fila); el sync todavía no existe.

## Tablas

```sql
CREATE TABLE host_group (
    id         TEXT PRIMARY KEY NOT NULL,
    name       TEXT NOT NULL,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    deleted_at TEXT
);

-- Hosts creados o importados en TermHub.
CREATE TABLE host (
    id                  TEXT PRIMARY KEY NOT NULL,
    alias               TEXT NOT NULL,   -- nombre en `ssh <alias>`
    host_name           TEXT NOT NULL,
    user                TEXT,
    port                INTEGER CHECK (port BETWEEN 1 AND 65535),
    use_bitwarden_agent INTEGER NOT NULL CHECK (use_bitwarden_agent IN (0, 1)),
    -- v2: identidad por host.
    identity_file       TEXT,            -- IdentityFile: ruta absoluta o ~/..., sin espacios
    identities_only     INTEGER NOT NULL DEFAULT 0 CHECK (identities_only IN (0, 1)),
    password_auth       INTEGER NOT NULL DEFAULT 0 CHECK (password_auth IN (0, 1)),
    -- v3: agente SSH propio de TermHub (IdentityAgent ~/.termhub/agent.sock).
    -- Nunca junto con use_bitwarden_agent = 1. Las llaves viven en el Keychain, no aquí.
    use_termhub_agent   INTEGER NOT NULL DEFAULT 0 CHECK (use_termhub_agent IN (0, 1)),
    created_at          TEXT NOT NULL,
    updated_at          TEXT NOT NULL,
    deleted_at          TEXT
);
-- Un alias solo puede estar vivo una vez; los borrados no bloquean reutilizarlo.
CREATE UNIQUE INDEX host_alias_live ON host(alias) WHERE deleted_at IS NULL;

-- Grupo y SO por alias. Cubre también hosts de ~/.ssh/config, que no tienen fila en `host`.
CREATE TABLE host_metadata (
    alias      TEXT PRIMARY KEY NOT NULL,
    group_id   TEXT REFERENCES host_group(id),
    os         TEXT,
    updated_at TEXT NOT NULL
);

-- v4: túneles (Port Forwarding). Por alias, como host_metadata: cubre hosts de ~/.ssh/config.
-- kind: local (-L), remote (-R), dynamic (-D, SOCKS; sin destino).
CREATE TABLE port_forward (
    id           TEXT PRIMARY KEY NOT NULL,
    name         TEXT NOT NULL DEFAULT '',
    host_alias   TEXT NOT NULL,
    kind         TEXT NOT NULL CHECK (kind IN ('local', 'remote', 'dynamic')),
    bind_address TEXT NOT NULL DEFAULT '127.0.0.1',  -- dónde escucha (este Mac o, en remote, el servidor)
    listen_port  INTEGER NOT NULL CHECK (listen_port BETWEEN 1 AND 65535),
    target_host  TEXT,                                -- NULL solo en dynamic
    target_port  INTEGER CHECK (target_port BETWEEN 1 AND 65535),
    auto_start   INTEGER NOT NULL DEFAULT 0 CHECK (auto_start IN (0, 1)),
    created_at   TEXT NOT NULL,
    updated_at   TEXT NOT NULL,
    deleted_at   TEXT,
    CHECK ((kind = 'dynamic') = (target_host IS NULL AND target_port IS NULL)),
    CHECK (kind = 'dynamic' OR (target_host IS NOT NULL AND target_port IS NOT NULL))
);
CREATE INDEX port_forward_host ON port_forward(host_alias) WHERE deleted_at IS NULL;

-- v5: cuentas S3 / R2 / Spaces. El secret no está aquí: Keychain "TermHub S3", cuenta = id.
CREATE TABLE s3_account (
    id            TEXT PRIMARY KEY NOT NULL,
    name          TEXT NOT NULL,
    provider      TEXT NOT NULL CHECK (provider IN ('aws', 'r2', 'spaces', 'custom')),
    endpoint      TEXT NOT NULL,                -- https://host[:puerto], sin ruta
    region        TEXT NOT NULL,                -- 'auto' en R2
    access_key_id TEXT NOT NULL,                -- identificador de la llave (no secreto)
    bucket        TEXT,                         -- bucket fijo; NULL = listar buckets
    path_style    INTEGER NOT NULL DEFAULT 0 CHECK (path_style IN (0, 1)),
    public_url    TEXT,                         -- v6: dominio público del bucket fijo; NULL = sin URL pública
    created_at    TEXT NOT NULL,
    updated_at    TEXT NOT NULL,
    deleted_at    TEXT
);

-- v7: registro de actividad (sección Logs). Nunca secretos ni contenido de archivos.
CREATE TABLE activity_log (
    id       INTEGER PRIMARY KEY,
    at       TEXT NOT NULL,                 -- ISO-8601 UTC con fracción
    category TEXT NOT NULL CHECK (category IN ('connection', 'transfer', 'tunnel', 'agent', 'files', 'git')),
    level    TEXT NOT NULL CHECK (level IN ('info', 'warning', 'error')),
    subject  TEXT,                          -- host, cuenta o túnel (hasta 255)
    message  TEXT NOT NULL,                 -- una línea (hasta 1000)
    detail   TEXT                           -- error, ruta o comando (hasta 8000)
);
CREATE INDEX activity_log_at ON activity_log(at);
CREATE INDEX activity_log_category_at ON activity_log(category, at);

-- Clave/valor interno (p. ej. `legacy_import` = fecha de la migración desde library.json).
CREATE TABLE app_meta (
    key   TEXT PRIMARY KEY NOT NULL,
    value TEXT NOT NULL
);
```

## Versionado

Las migraciones las aplica GRDB y quedan registradas en su tabla `grdb_migrations`
(`identifier` = `v1`, …).

| Versión | Cambio |
|---|---|
| `v1` | Tablas iniciales. |
| `v2` | `host.identity_file`, `host.identities_only` y `host.password_auth` (solo `ADD COLUMN` con default). |
| `v3` | `host.use_termhub_agent` (solo `ADD COLUMN` con default). |
| `v4` | Tabla `port_forward` (túneles). Solo agrega una tabla; un build anterior la ignora. |
| `v5` | Tabla `s3_account` (cuentas S3 / R2 / Spaces). Solo agrega una tabla; un build anterior la ignora. |
| `v6` | `s3_account.public_url` (solo `ADD COLUMN` que acepta NULL; un build v5 la ignora). |
| `v7` | Tabla `activity_log` (sección Logs). Solo agrega una tabla; un build anterior la ignora. |

Otro cliente puede leer esa tabla para saber la versión del esquema; no debe modificarla.

Antes de aplicar migraciones pendientes sobre una BD existente, la app guarda una copia
`termhub.sqlite.<última versión aplicada>-<fecha>.bak` (p. ej. `termhub.sqlite.v1-20261104T193000.bak`, 0600).
GRDB no tiene `down()`: revertir es cerrar la app y reemplazar `termhub.sqlite` (borrando
`-wal`/`-shm`) por esa copia. Un build anterior sigue abriendo una BD nueva porque las
columnas agregadas tienen default, pero al exportar `termhub.conf` omite lo que no conoce
(p. ej. `IdentityFile` de v2).

## Reglas que el cliente debe respetar

- Validar `alias`, `host_name` y `user` igual que `ManagedHost.validate()`: ASCII,
  letras, números y `._-` (más `:` en `host_name`), sin empezar con `-`. Terminan
  dentro de un archivo `ssh_config` y de un comando de shell.
- Un `alias` no puede repetir el de otro host vivo ni el de un host de `~/.ssh/config`.
- Al cambiar el alias de un host, mover su fila de `host_metadata` en la misma transacción.
- Nunca guardar secretos (llaves, contraseñas) en esta BD. Con `password_auth = 1`
  la contraseña vive en el Keychain de macOS (servicio `TermHub SSH`, cuenta = alias);
  la fila solo dice que existe.
- `identity_file` termina sin comillas en `ssh_config`: validar igual que
  `ManagedHost.isSafeIdentityFile` (ASCII, letras, números y `/._-~@+`, sin `%`).
- `port_forward`: validar como `PortForward.validate()`. `host_alias` como un alias;
  `bind_address` y `target_host` con letras, números y `.-:` (o `*` en `bind_address`), sin
  empezar con `-`, porque terminan en un argumento `-L/-R/-D` de ssh; `name` sin caracteres de
  control y de 64 caracteres como máximo.
- Al cambiar el alias de un host, mover también sus túneles (`port_forward.host_alias`)
  en la misma transacción. Borrar un host no borra sus túneles: quedan como "host no
  encontrado" hasta que se reasignen o se borren.
- `s3_account`: validar como `S3Account.validate()`. `endpoint` solo `https://host[:puerto]`
  (sin usuario, ruta ni query); `region` en minúsculas, números y `-`; `access_key_id` con
  letras, números y `-_.`; `bucket` de 3 a 63 caracteres (letras, números y `-_.`, sin empezar
  con `-` ni `.`); `name` sin caracteres de control y de 64 caracteres como máximo;
  `public_url` solo con `bucket` y como `https://host[/ruta]` (sin usuario, query, fragmento,
  espacios ni caracteres de control).
- El secret de una cuenta S3 nunca va a esta BD: vive en el Keychain (servicio `TermHub S3`,
  cuenta = `id`). Al borrar la cuenta (borrado lógico) se borra también ese ítem.
- `activity_log`: nunca guardar secretos (contraseñas, llaves, tokens, URL firmadas) ni
  contenido de archivos; sí rutas, hosts y mensajes de error. Retención: la app borra lo de
  más de 30 días y deja a lo más las 20 000 filas más nuevas (al abrir y cada hora).
