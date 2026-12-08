// The quit that the app begins itself, when its last window has closed.
import AppKit

/// Ends the app from the run loop, never from inside the block of the main queue or the task of the main actor
/// that noticed there is no window left. The clean-up of a quit waits for work on the main actor (the windows'
/// models close their databases there) while it keeps the run loop going, and the run loop cannot serve the main
/// queue from inside one of its blocks: a quit begun there gave the closing up after its five seconds, with the
/// window's last state unsaved. A timer of the run loop is where a key press or a menu item comes from as well.
@MainActor
final class IdleQuit {
    private var scheduled = false

    /// `end` runs in the next turn of the run loop, once, if `stillIdle` holds then (a window may have opened, or a
    /// quit begun, in between).
    func schedule(stillIdle: @escaping @MainActor () -> Bool, end: @escaping @MainActor () -> Void) {
        guard !scheduled else { return }
        scheduled = true
        // (The default mode: a timer of the common modes could fire inside a sheet's or a menu's own loop.)
        let timer = Timer(timeInterval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduled = false
                guard stillIdle() else { return }
                end()
            }
        }
        RunLoop.main.add(timer, forMode: .default)
    }
}
