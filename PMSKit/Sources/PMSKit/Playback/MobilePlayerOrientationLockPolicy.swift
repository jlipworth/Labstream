import Foundation

/// Size class of the display the full-screen iOS player is hosted on, from measured scene
/// geometry rather than the device idiom.
///
/// A foldable iPhone moves one scene between a phone-sized outer display (466×678 pt) and a much
/// larger inner display (669×951 pt) in the middle of a session, so "is this an iPhone" no longer
/// answers "should the player force landscape". The short side of the hosting scene does.
public enum MobilePlayerDisplayClass: String, Equatable, Sendable {
    /// Short side below `MobilePlayerOrientationLockPolicy.phoneShortSideLimit`: every iPhone in
    /// either orientation and the folded iPhone Duo.
    case phone
    /// Anything larger: iPad and the unfolded iPhone Duo inner display.
    case large
}

/// Decides whether the iOS player locks its scene to landscape, from measured scene geometry.
///
/// The lock is a phone affordance: a 16:9 picture in a portrait phone viewport would use about a
/// third of the screen. It is only applied when the scene fills its screen, so a small resizable
/// iPad window (which is also phone-sized but cannot be rotated on its own) never asks for it, and
/// it is withdrawn whenever the scene stops being phone-class, for example when an iPhone Duo is
/// unfolded during playback. A scene that declined the request for the current display class is
/// not asked again until that class changes.
public enum MobilePlayerOrientationLockPolicy {
    /// Same cap the player chrome uses for phone-landscape geometry.
    public static let phoneShortSideLimit: Double = 500
    /// Tolerance when comparing the scene against its screen, in points.
    static let fillsScreenTolerance: Double = 1

    public enum Decision: String, Equatable, Sendable {
        /// Restrict the scene to landscape and request it.
        case lockLandscape
        /// Withdraw an active lock: widen the supported mask without forcing a rotation.
        case release
        /// Keep the current state.
        case none
    }

    /// The display class for a measured scene, or nil before UIKit has reported a size.
    public static func displayClass(sceneWidth: Double, sceneHeight: Double) -> MobilePlayerDisplayClass? {
        guard sceneWidth.isFinite, sceneHeight.isFinite, sceneWidth > 0, sceneHeight > 0 else { return nil }
        return min(sceneWidth, sceneHeight) < phoneShortSideLimit ? .phone : .large
    }

    /// Whether the scene occupies its whole screen, independent of orientation.
    public static func fillsScreen(sceneWidth: Double, sceneHeight: Double,
                                   screenWidth: Double, screenHeight: Double) -> Bool {
        guard sceneWidth > 0, sceneHeight > 0, screenWidth > 0, screenHeight > 0 else { return false }
        let scene = (min(sceneWidth, sceneHeight), max(sceneWidth, sceneHeight))
        let screen = (min(screenWidth, screenHeight), max(screenWidth, screenHeight))
        return abs(scene.0 - screen.0) <= fillsScreenTolerance
            && abs(scene.1 - screen.1) <= fillsScreenTolerance
    }

    /// The decline memory to carry into the next evaluation. A decline only suppresses the lock
    /// while the scene stays in the class that refused it; once the measured class changes (an
    /// iPhone Duo unfolded, then folded back) the next phone-class evaluation asks again. An
    /// unmeasured scene keeps the memory.
    public static func retainedDeclinedClass(_ declinedClass: MobilePlayerDisplayClass?,
                                             displayClass: MobilePlayerDisplayClass?) -> MobilePlayerDisplayClass? {
        guard let declinedClass, let displayClass else { return declinedClass }
        return declinedClass == displayClass ? declinedClass : nil
    }

    /// - Parameters:
    ///   - displayClass: The current class of the hosting scene; nil while unmeasured.
    ///   - fillsScreen: Whether the hosting scene covers its whole screen.
    ///   - isLocked: Whether this player session currently holds the landscape lock.
    ///   - declinedClass: The display class for which the scene last refused a landscape request.
    public static func decision(displayClass: MobilePlayerDisplayClass?,
                                fillsScreen: Bool,
                                isLocked: Bool,
                                declinedClass: MobilePlayerDisplayClass?) -> Decision {
        guard let displayClass else { return .none }
        let wantsLock = displayClass == .phone && fillsScreen && declinedClass != displayClass
        switch (wantsLock, isLocked) {
        case (true, false): return .lockLandscape
        case (false, true): return .release
        default: return .none
        }
    }
}

/// Pure policy for the orientation a landscape-locked iOS player restores on exit.
public enum MobilePlayerOrientationRestorePolicy {
    public enum Orientation: Equatable, Sendable {
        case portrait
        case landscapeLeft
        case landscapeRight
        case unknown
    }

    public enum Action: Equatable, Sendable {
        /// The session never forced a rotation: nothing to restore.
        case none
        /// Widen the supported mask only. The display class changed since the player opened (an
        /// iPhone Duo folded or unfolded during playback), so the orientation captured at entry
        /// describes a different display and requesting it would force a needless rotation.
        case widenMaskOnly
        /// Widen the mask and request this orientation.
        case request(Orientation)
    }

    /// Portrait is the safe fallback when UIKit failed to report the presenting geometry.
    /// A player genuinely launched from landscape returns to that same landscape side.
    public static func target(after previous: Orientation) -> Orientation {
        switch previous {
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        case .portrait, .unknown: return .portrait
        }
    }

    /// - Parameters:
    ///   - previous: Scene orientation captured when the player session began.
    ///   - didLock: Whether the session ever applied the landscape lock.
    ///   - entryClass: Display class when the session began.
    ///   - currentClass: Display class at close.
    public static func action(previous: Orientation,
                              didLock: Bool,
                              entryClass: MobilePlayerDisplayClass?,
                              currentClass: MobilePlayerDisplayClass?) -> Action {
        guard didLock else { return .none }
        if let entryClass, let currentClass, entryClass != currentClass {
            return .widenMaskOnly
        }
        return .request(target(after: previous))
    }
}

public enum MobileVideoDisplayMode: String, CaseIterable, Sendable, Equatable {
    case fit
    case fill

    public var toggled: Self { self == .fit ? .fill : .fit }
    public var statusLabel: String { self == .fit ? "Original" : "Zoomed to Fill" }
    public var accessibilityLabel: String { self == .fit ? "Zoom video to fill" : "Show original video" }
    public var systemImage: String { self == .fit ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left" }

    public static func persisted(_ rawValue: String?) -> Self {
        rawValue.flatMap(Self.init(rawValue:)) ?? .fit
    }

    public static func pinchSelection(magnification: Double, threshold: Double = 0.12) -> Self? {
        guard magnification.isFinite, threshold >= 0 else { return nil }
        if magnification >= 1 + threshold { return .fill }
        if magnification <= 1 - threshold { return .fit }
        return nil
    }
}
