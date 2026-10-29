/// Qué pestaña queda seleccionada al cerrar `closing`: la que ocupa su lugar,
/// o la anterior si era la última. `nil` cuando no queda ninguna.
public func selectionAfterClosing<ID: Equatable>(_ closing: ID, in ids: [ID], selected: ID?) -> ID? {
    guard let index = ids.firstIndex(of: closing) else { return selected }
    guard selected == closing else { return selected }
    var remaining = ids
    remaining.remove(at: index)
    return remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)]
}
