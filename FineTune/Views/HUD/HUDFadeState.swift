/// Decides whether a fade-out's completion may order the HUD panel out. A new presentation
/// during the fade invalidates the fade, so the completion of the stale fade does nothing.
struct HUDFadeState {
    private(set) var generation = 0

    /// Starts a fade-out and returns the token its completion must present.
    mutating func beginHide() -> Int {
        generation &+= 1
        return generation
    }

    /// A show or per-app presentation while the panel is still visible cancels any fade.
    mutating func present() {
        generation &+= 1
    }

    func shouldOrderOut(token: Int) -> Bool { token == generation }
}
