import SwiftUI

/// SwiftUI's `State` property wrapper under another name. In the macOS 27 SDK `@State` resolves to a
/// compiler macro whose plugin ships only with Xcode, so with the Command Line Tools alone it fails to
/// build. Through this alias the compiler uses the plain property wrapper, which behaves the same.
typealias ViewState = SwiftUI.State
