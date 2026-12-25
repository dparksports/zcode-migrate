// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import SwiftUI

/// `@State`, for a Mac that has the Command Line Tools but not Xcode.
///
/// The macOS 27 SDK declares `@State` as a macro, and the library that runs that macro comes
/// with Xcode only. The property wrapper it replaced is still in SwiftUI, so this uses that.
@propertyWrapper
struct ViewState<Value>: DynamicProperty {
    var state: State<Value>

    init(wrappedValue: Value) {
        state = State(wrappedValue: wrappedValue)
    }

    var wrappedValue: Value {
        get { state.wrappedValue }
        nonmutating set { state.wrappedValue = newValue }
    }

    var projectedValue: Binding<Value> { state.projectedValue }
}
