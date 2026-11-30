import Foundation

/// De dónde sale cada lado de un diff del panel Git.
public enum GitDiffSource: Equatable, Sendable {
    case empty
    case head(String)
    case index(String)
    /// El archivo del árbol de trabajo (lo lee el `FileSystem` de la pestaña).
    case worktree
}

/// Qué comparar al hacer clic en un archivo, según su sección: preparados = HEAD → índice;
/// cambios = índice → archivo; sin rastrear = nada → archivo; conflicto = HEAD → archivo
/// (con sus marcas). Las rutas son relativas a la raíz del repo.
public struct GitDiffPlan: Equatable, Sendable {
    public let subtitle: String
    /// En archivos borrados no hay nada que abrir.
    public let canOpenFile: Bool
    public let old: GitDiffSource
    public let new: GitDiffSource

    public static func plan(for file: GitFileChange, staged: Bool) -> GitDiffPlan {
        if staged {
            // En un renombrado, HEAD tiene el archivo con el nombre de origen.
            return GitDiffPlan(subtitle: "Cambios preparados", canOpenFile: file.index != "D",
                               old: .head(file.originalPath ?? file.path),
                               new: file.index == "D" ? .empty : .index(file.path))
        }
        if file.isUntracked {
            return GitDiffPlan(subtitle: "Sin rastrear", canOpenFile: true, old: .empty, new: .worktree)
        }
        if file.isConflicted {
            return GitDiffPlan(subtitle: "Conflicto", canOpenFile: true, old: .head(file.path), new: .worktree)
        }
        let deleted = file.worktree == "D"
        return GitDiffPlan(subtitle: "Cambios", canOpenFile: !deleted, old: .index(file.path),
                           new: deleted ? .empty : .worktree)
    }
}
