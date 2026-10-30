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

-- Clave/valor interno (p. ej. `legacy_import` = fecha de la migración desde library.json).
CREATE TABLE app_meta (
    key   TEXT PRIMARY KEY NOT NULL,
    value TEXT NOT NULL
);
```

## Versionado

Las migraciones las aplica GRDB y quedan registradas en su tabla `grdb_migrations`
(`identifier` = `v1`, …). Otro cliente puede leer esa tabla para saber la versión del
esquema; no debe modificarla.

## Reglas que el cliente debe respetar

- Validar `alias`, `host_name` y `user` igual que `ManagedHost.validate()`: ASCII,
  letras, números y `._-` (más `:` en `host_name`), sin empezar con `-`. Terminan
  dentro de un archivo `ssh_config` y de un comando de shell.
- Un `alias` no puede repetir el de otro host vivo ni el de un host de `~/.ssh/config`.
- Al cambiar el alias de un host, mover su fila de `host_metadata` en la misma transacción.
- Nunca guardar secretos (llaves, contraseñas) en esta BD.
