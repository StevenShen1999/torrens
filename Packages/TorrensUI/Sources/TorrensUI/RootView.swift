import SwiftUI
import TorrensCore

/// The app's root screen. Reads `AppServices` from the environment.
///
/// Foundation stub: the `ui` slice replaces this file. The type name and its
/// argument-less initialiser are fixed by the contract; the app target uses
/// `RootView().environment(services)`.
public struct RootView: View {
    @Environment(AppServices.self) private var services

    public init() {}

    public var body: some View {
        Text("Torrens")
            .task { await services.bootstrap() }
    }
}
