import SwiftUI
import Combine

/// Reference-backed mutable value for SwiftUI.
///
/// Xcode 27 implements `@State` as an *external macro* (`SwiftUIMacros.StateMacro`) that must be
/// expanded by `swift-plugin-server` inside its own sandbox. In sandboxed CI/agent environments that
/// nested sandbox cannot be applied, so `@State` fails to expand even though the code is valid.
/// `@StateObject` is a plain property wrapper and works everywhere, so the app uses `@StateObject`
/// + `StateBox` (backed by `StateBoxStorage`) for local view state. Semantics match `@State`: the value is owned by the view's
/// lifetime and mutations trigger a re-render.
final class StateBoxStorage<Value>: ObservableObject {
    @Published var value: Value
    init(_ value: Value) { self.value = value }
}

/// Convenience: `@StateBox(false) var flag` behaves like `@State var flag = false`.
@propertyWrapper struct StateBox<Value>: DynamicProperty {
    @StateObject private var box: StateBoxStorage<Value>
    var wrappedValue: Value {
        get { box.value }
        nonmutating set { box.value = newValue }
    }
    init(_ value: Value) { _box = StateObject(wrappedValue: StateBoxStorage(value)) }
    /// Supports the `@StateBox var x: T = initial` form.
    init(wrappedValue value: Value) { _box = StateObject(wrappedValue: StateBoxStorage(value)) }
    /// `$flag` projects a `Binding<Value>` just like `$` on `@State` does.
    var projectedValue: Binding<Value> { Binding(get: { box.value }, set: { box.value = $0 }) }
}
