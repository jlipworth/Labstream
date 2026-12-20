#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation
import Testing
@testable import PMSKit

// MARK: - DuoPoseLayoutTests

struct DuoPoseLayoutTests {
    // Inner display sideways (book) with the vertical bar on either edge; the content region
    // excludes the bar's inset, so the hinge sits off-centre in it.
    @Test(arguments: [
        // Trailing bar: content 0..855.
        (CGRect(x: 0, y: 0, width: 855, height: 669), 465.0, 485.0),
        // Leading bar: content 96..951.
        (CGRect(x: 96, y: 0, width: 855, height: 669), 465.0, 485.0),
    ])
    func bookSplitsTheContentRegionAroundTheHinge(region: CGRect, hingeMinX: Double, hingeMaxX: Double) {
        let hinge = CGRect(x: hingeMinX, y: 0, width: hingeMaxX - hingeMinX, height: 669)
        let layout = DuoPoseLayout(input: .book(hinge: hinge), contentRegion: region)
        #expect(layout.kind == .book)
        #expect(layout.firstHalf == CGRect(x: region.minX, y: 0, width: hingeMinX - region.minX, height: 669))
        #expect(layout.secondHalf == CGRect(x: hingeMaxX, y: 0, width: region.maxX - hingeMaxX, height: 669))
        #expect(layout.hinge == hinge)
        #expect(layout.columnSplit(4) == (2, 2))
    }

    @Test func tabletopSplitsTopAndBottom() {
        let region = CGRect(x: 0, y: 0, width: 669, height: 951)
        let hinge = CGRect(x: 0, y: 465.5, width: 669, height: 20)
        let layout = DuoPoseLayout(input: .tabletop(hinge: hinge), contentRegion: region)
        #expect(layout.kind == .tabletop)
        #expect(layout.firstHalf == CGRect(x: 0, y: 0, width: 669, height: 465.5))
        #expect(layout.secondHalf == CGRect(x: 0, y: 485.5, width: 669, height: 465.5))
        #expect(layout.columnSplit(3) == (3, 0))
    }

    @Test func flatUsesTheWholeRegion() {
        let region = CGRect(x: 0, y: 0, width: 378, height: 678)
        let layout = DuoPoseLayout(input: .flat, contentRegion: region)
        #expect(layout.kind == .flat)
        #expect(layout.hinge == nil)
        #expect(layout.firstHalf == region)
        #expect(layout.secondHalf == region)
        #expect(layout.columnSplit(3) == (3, 0))
    }

    @Test func aHingeOutsideTheContentRegionIsFlat() {
        let region = CGRect(x: 500, y: 0, width: 355, height: 669)
        let hinge = CGRect(x: 465, y: 0, width: 20, height: 669)
        #expect(DuoPoseLayout(input: .book(hinge: hinge), contentRegion: region).kind == .flat)
    }

    @Test func classifyReadsTheDivisionStripShape() {
        #expect(DuoPoseInput.classify(division: nil) == .flat)
        #expect(DuoPoseInput.classify(division: .zero) == .flat)
        let vertical = CGRect(x: 465, y: 0, width: 20, height: 669)
        #expect(DuoPoseInput.classify(division: vertical) == .book(hinge: vertical))
        let horizontal = CGRect(x: 0, y: 465, width: 669, height: 20)
        #expect(DuoPoseInput.classify(division: horizontal) == .tabletop(hinge: horizontal))
        // A zero-thickness fold line still classifies by its axis.
        let line = CGRect(x: 475, y: 0, width: 0, height: 669)
        #expect(DuoPoseInput.classify(division: line) == .book(hinge: line))
    }

    #if DEBUG
    @Test func overrideParserReadsEnvironmentAndArgument() {
        #expect(DuoPoseOverride.parse(environment: [:], arguments: []) == nil)
        #expect(DuoPoseOverride.parse(environment: ["LABSTREAM_DEBUG_DUO_POSE": "book"], arguments: []) == .book)
        #expect(DuoPoseOverride.parse(environment: ["LABSTREAM_DEBUG_DUO_POSE": " Tabletop "], arguments: []) == .tabletop)
        #expect(DuoPoseOverride.parse(environment: ["LABSTREAM_DEBUG_DUO_POSE": "book"],
                                      arguments: ["--labstream-debug-duo-pose", "tabletop"]) == .tabletop)
    }

    @Test func overrideParserFallsBackToFlatForUnknownValues() {
        #expect(DuoPoseOverride.parse(environment: ["LABSTREAM_DEBUG_DUO_POSE": "laptop"], arguments: []) == .flat)
        #expect(DuoPoseOverride.parse(environment: [:], arguments: ["--labstream-debug-duo-pose", ""]) == .flat)
    }

    @Test func overrideSynthesisesACentredHingeOnlyInTheMatchingOrientation() {
        let sideways = CGRect(x: 0, y: 0, width: 951, height: 669)
        let upright = CGRect(x: 0, y: 0, width: 669, height: 951)
        #expect(DuoPoseOverride.book.input(in: sideways)
            == .book(hinge: CGRect(x: 465.5, y: 0, width: 20, height: 669)))
        #expect(DuoPoseOverride.book.input(in: upright) == .flat)
        #expect(DuoPoseOverride.tabletop.input(in: upright)
            == .tabletop(hinge: CGRect(x: 0, y: 465.5, width: 669, height: 20)))
        #expect(DuoPoseOverride.tabletop.input(in: sideways) == .flat)
        #expect(DuoPoseOverride.flat.input(in: sideways) == .flat)
    }
    #endif
}

// MARK: - MobileDetailArtworkPolicyTests

struct MobileDetailArtworkPolicyTests {
    @Test func backdropWinsOverPoster() {
        #expect(MobileDetailArtworkPolicy.selection(art: "/art", thumb: "/poster") == .landscape(path: "/art"))
    }

    @Test func blankBackdropFallsBackToPoster() {
        #expect(MobileDetailArtworkPolicy.selection(art: "  ", thumb: "/poster") == .croppedPoster(path: "/poster"))
    }

    @Test func blankPosterIsTreatedAsMissing() {
        #expect(MobileDetailArtworkPolicy.selection(art: nil, thumb: "") == .none)
    }
}

// MARK: - MobilePlayerChromeLayoutPolicyTests

struct MobilePlayerChromeLayoutPolicyTests {
    private func policy(_ width: Double, _ height: Double,
                        h: MobilePlayerChromeLayoutPolicy.SizeClass?,
                        v: MobilePlayerChromeLayoutPolicy.SizeClass?,
                        phone: Bool = true) -> MobilePlayerChromeLayoutPolicy {
        MobilePlayerChromeLayoutPolicy(horizontalSizeClass: h, verticalSizeClass: v, isPhoneIdiom: phone,
                                       viewportWidth: width, viewportHeight: height)
    }

    @Test func iPhoneLandscapeIsPhoneLandscape() {
        #expect(policy(874, 402, h: .regular, v: .compact).branch == .phoneLandscape)
        #expect(policy(874, 402, h: .compact, v: .compact).branch == .phoneLandscape)
    }

    @Test func iPhonePortraitIsCompact() {
        #expect(policy(402, 874, h: .compact, v: .regular).branch == .compact)
    }

    @Test func foldedDuoUsesPhoneChromeInBothOrientations() {
        #expect(policy(466, 678, h: .compact, v: .regular).branch == .compact)
        #expect(policy(678, 466, h: .compact, v: .compact).branch == .phoneLandscape)
        // Even if UIKit reported regular classes, the 466 pt short side keeps compact chrome.
        #expect(policy(678, 466, h: .regular, v: .regular).branch == .phoneLandscape)
        #expect(policy(466, 678, h: .regular, v: .regular).usesCompactChrome)
    }

    @Test func unfoldedDuoUsesRegularChromeDespiteThePhoneIdiom() {
        #expect(policy(669, 951, h: .regular, v: .regular).branch == .regular)
        #expect(policy(951, 669, h: .regular, v: .regular).branch == .regular)
    }

    @Test func unfoldedDuoIgnoresAVerticalCompactClassFromThePhoneIdiom() {
        // If UIKit ever reports compact height for the 951×669 inner display, the measured
        // 669 pt short side still gives the regular chrome, never the phone-landscape platter.
        #expect(policy(951, 669, h: .regular, v: .compact).isPhoneLandscape == false)
        #expect(policy(951, 669, h: .regular, v: .compact).branch == .regular)
        // A slab iPhone in landscape keeps the phone-landscape branch.
        #expect(policy(874, 402, h: .regular, v: .compact).branch == .phoneLandscape)
    }

    @Test func iPadFollowsGeometry() {
        #expect(policy(1032, 1376, h: .regular, v: .regular, phone: false).branch == .regular)
        #expect(policy(420, 1376, h: .compact, v: .regular, phone: false).branch == .compact)
        // A short iPad window is compact but never the phone-landscape composition.
        #expect(policy(800, 450, h: .regular, v: .regular, phone: false).branch == .compact)
    }

    @Test func unmeasuredViewportFallsBackToSizeClasses() {
        #expect(policy(0, 0, h: .compact, v: .regular).branch == .compact)
        #expect(policy(0, 0, h: .regular, v: .regular).branch == .regular)
        #expect(policy(0, 0, h: .regular, v: .compact).branch == .phoneLandscape)
    }
}

struct PlayerTopSafeInsetLatchTests {
    @Test func holdsTheLargestInsetForOneViewport() {
        var latch = PlayerTopSafeInsetLatch()
        #expect(latch.observe(viewportWidth: 669, viewportHeight: 951, topInset: 24) == 24)
        // Status bar hidden with the chrome: the inset drops to zero but the latch holds.
        #expect(latch.observe(viewportWidth: 669, viewportHeight: 951, topInset: 0) == 24)
        #expect(latch.observe(viewportWidth: 669, viewportHeight: 951, topInset: 30) == 30)
    }

    @Test func statusBarToggleDoesNotRestartTheSafeAreaKeyedLatch() {
        // Real call-site shape: the measured view sits inside the safe area, so hiding the status
        // bar grows the layout height by the inset it removes. The full-bounds key stays put.
        var latch = PlayerTopSafeInsetLatch()
        #expect(latch.observe(safeAreaWidth: 669, safeAreaHeight: 927,
                              top: 24, bottom: 0, leading: 0, trailing: 0) == 24)
        #expect(latch.observe(safeAreaWidth: 669, safeAreaHeight: 951,
                              top: 0, bottom: 0, leading: 0, trailing: 0) == 24)
        #expect(latch.observe(safeAreaWidth: 669, safeAreaHeight: 927,
                              top: 24, bottom: 0, leading: 0, trailing: 0) == 24)
        // A real resize (fold/rotation/window) still starts a fresh measurement.
        #expect(latch.observe(safeAreaWidth: 951, safeAreaHeight: 669,
                              top: 0, bottom: 0, leading: 0, trailing: 0) == 0)
    }

    @Test func aNewViewportStartsAFreshMeasurement() {
        var latch = PlayerTopSafeInsetLatch()
        latch.observe(viewportWidth: 466, viewportHeight: 678, topInset: 40)
        #expect(latch.observe(viewportWidth: 678, viewportHeight: 466, topInset: 0) == 0)
    }

    @Test func paddingKeepsTheAuthoredInsetUnlessTheSafeAreaIsDeeper() {
        #expect(PlayerTopSafeInsetLatch.topChromePadding(authored: 6, latchedTopInset: 0) == 6)
        #expect(PlayerTopSafeInsetLatch.topChromePadding(authored: 28, latchedTopInset: 24) == 28)
        #expect(PlayerTopSafeInsetLatch.topChromePadding(authored: 12, latchedTopInset: 59) == 63)
    }
}

// MARK: - MobilePlayerOrientationLockPolicyTests

struct MobilePlayerOrientationLockPolicyTests {
    private typealias Policy = MobilePlayerOrientationLockPolicy

    @Test(arguments: [
        (402.0, 874.0, MobilePlayerDisplayClass.phone),   // iPhone 18 Pro portrait
        (874.0, 402.0, .phone),                            // iPhone 18 Pro landscape
        (466.0, 678.0, .phone),                            // Duo outer, folded portrait
        (678.0, 466.0, .phone),                            // Duo outer, folded landscape
        (669.0, 951.0, .large),                            // Duo inner, unfolded portrait
        (951.0, 669.0, .large),                            // Duo inner, unfolded landscape
        (1032.0, 1376.0, .large),                          // iPad
    ])
    func displayClassComesFromTheShortSide(width: Double, height: Double, expected: MobilePlayerDisplayClass) {
        #expect(Policy.displayClass(sceneWidth: width, sceneHeight: height) == expected)
    }

    @Test func unmeasuredSceneHasNoClassAndNoDecision() {
        #expect(Policy.displayClass(sceneWidth: 0, sceneHeight: 0) == nil)
        #expect(Policy.decision(displayClass: nil, fillsScreen: true, isLocked: false, declinedClass: nil) == .none)
        #expect(Policy.decision(displayClass: nil, fillsScreen: true, isLocked: true, declinedClass: nil) == .none)
    }

    @Test func fillsScreenIgnoresOrientation() {
        #expect(Policy.fillsScreen(sceneWidth: 678, sceneHeight: 466, screenWidth: 466, screenHeight: 678))
        #expect(Policy.fillsScreen(sceneWidth: 669, sceneHeight: 951, screenWidth: 669, screenHeight: 951))
        // A resizable iPad window that happens to be phone-sized.
        #expect(!Policy.fillsScreen(sceneWidth: 420, sceneHeight: 700, screenWidth: 1032, screenHeight: 1376))
    }

    @Test func fullScreenPhoneClassLocksLandscape() {
        // iPhone 18 Pro and the folded Duo, opened from portrait.
        #expect(Policy.decision(displayClass: .phone, fillsScreen: true, isLocked: false, declinedClass: nil)
                == .lockLandscape)
        #expect(Policy.decision(displayClass: .phone, fillsScreen: true, isLocked: true, declinedClass: nil)
                == .none)
    }

    @Test func largeDisplayNeverLocksAndUnfoldReleases() {
        // iPad and the unfolded Duo opened directly.
        #expect(Policy.decision(displayClass: .large, fillsScreen: true, isLocked: false, declinedClass: nil)
                == .none)
        // Unfolding during locked playback releases without forcing a rotation.
        #expect(Policy.decision(displayClass: .large, fillsScreen: true, isLocked: true, declinedClass: nil)
                == .release)
    }

    @Test func foldingBackReappliesTheLock() {
        #expect(Policy.decision(displayClass: .phone, fillsScreen: true, isLocked: false, declinedClass: nil)
                == .lockLandscape)
    }

    @Test func phoneSizedWindowThatDoesNotFillTheScreenIsLeftAlone() {
        #expect(Policy.decision(displayClass: .phone, fillsScreen: false, isLocked: false, declinedClass: nil)
                == .none)
        #expect(Policy.decision(displayClass: .phone, fillsScreen: false, isLocked: true, declinedClass: nil)
                == .release)
    }

    @Test func declinedRequestIsNotRepeatedForTheSameClass() {
        #expect(Policy.decision(displayClass: .phone, fillsScreen: true, isLocked: false, declinedClass: .phone)
                == .none)
        // A declined request for the large class does not suppress a later phone-class lock.
        #expect(Policy.decision(displayClass: .phone, fillsScreen: true, isLocked: false, declinedClass: .large)
                == .lockLandscape)
    }

    @Test func declineIsForgottenWhenTheDisplayClassChanges() {
        // Phone-class lock declined, then unfold (large), then fold back (phone): ask again.
        var declined = Policy.retainedDeclinedClass(.phone, displayClass: .phone)
        #expect(declined == .phone)
        declined = Policy.retainedDeclinedClass(declined, displayClass: .large)
        #expect(declined == nil)
        declined = Policy.retainedDeclinedClass(declined, displayClass: .phone)
        #expect(Policy.decision(displayClass: .phone, fillsScreen: true, isLocked: false, declinedClass: declined)
                == .lockLandscape)
        // An unmeasured scene keeps the memory.
        #expect(Policy.retainedDeclinedClass(.phone, displayClass: nil) == .phone)
    }
}

// MARK: - MobilePlayerOrientationRestorePolicyTests

struct MobilePlayerOrientationRestorePolicyTests {
    @Test func portraitAndUnknownRestoreToPortrait() {
        #expect(MobilePlayerOrientationRestorePolicy.target(after: .portrait) == .portrait)
        #expect(MobilePlayerOrientationRestorePolicy.target(after: .unknown) == .portrait)
    }

    @Test func genuineLandscapeLaunchPreservesItsSide() {
        #expect(MobilePlayerOrientationRestorePolicy.target(after: .landscapeLeft) == .landscapeLeft)
        #expect(MobilePlayerOrientationRestorePolicy.target(after: .landscapeRight) == .landscapeRight)
    }
}

struct MobilePlayerOrientationRestoreActionTests {
    private typealias Policy = MobilePlayerOrientationRestorePolicy

    @Test func unlockedSessionRestoresNothing() {
        #expect(Policy.action(previous: .portrait, didLock: false, entryClass: .large, currentClass: .large) == .none)
        #expect(Policy.action(previous: .portrait, didLock: false, entryClass: .phone, currentClass: .large) == .none)
    }

    @Test func sameDisplayClassRestoresTheEntryOrientation() {
        #expect(Policy.action(previous: .portrait, didLock: true, entryClass: .phone, currentClass: .phone)
                == .request(.portrait))
        #expect(Policy.action(previous: .landscapeRight, didLock: true, entryClass: .phone, currentClass: .phone)
                == .request(.landscapeRight))
        #expect(Policy.action(previous: .unknown, didLock: true, entryClass: nil, currentClass: .phone)
                == .request(.portrait))
    }

    @Test func displayClassChangeOnlyWidensTheMask() {
        // Opened folded, closed after unfolding.
        #expect(Policy.action(previous: .portrait, didLock: true, entryClass: .phone, currentClass: .large)
                == .widenMaskOnly)
        // Opened unfolded, folded during playback (lock applied), closed folded.
        #expect(Policy.action(previous: .portrait, didLock: true, entryClass: .large, currentClass: .phone)
                == .widenMaskOnly)
    }
}

// MARK: - MobileShellLayoutPolicyTests

struct MobileShellLayoutPolicyTests {
    @Test func miniPlayerIsAnInsetBesideAVerticalBarAndAnAccessoryOtherwise() {
        #expect(MobileShellLayoutPolicy.miniPlayerPlacement(verticalBarEdge: .none) == .tabBottomAccessory)
        #expect(MobileShellLayoutPolicy.miniPlayerPlacement(verticalBarEdge: .leading) == .bottomSafeAreaInset)
        #expect(MobileShellLayoutPolicy.miniPlayerPlacement(verticalBarEdge: .trailing) == .bottomSafeAreaInset)
    }

    @Test func tabBarMinimizesOnlyAsABottomBar() {
        #expect(MobileShellLayoutPolicy.minimizesTabBarOnScroll(verticalBarEdge: .none))
        #expect(!MobileShellLayoutPolicy.minimizesTabBarOnScroll(verticalBarEdge: .trailing))
        #expect(!MobileShellLayoutPolicy.minimizesTabBarOnScroll(verticalBarEdge: .leading))
    }

    @Test(arguments: [
        // Folded portrait content region (~376 pt) and slab iPhone: no cap.
        (376.0, 0.0), (402.0, 0.0), (560.0, 0.0),
        // Unfolded upright (669 pt) and sideways content region (~855 pt).
        (669.0, 54.0), (855.0, 147.0),
        // iPad full screen.
        (1032.0, 236.0),
        // Unmeasured.
        (0.0, 0.0), (Double.nan, 0.0),
    ])
    func aTextColumnIsCappedAndCentred(width: Double, margin: Double) {
        #expect(MobileShellLayoutPolicy.readableColumnMargin(containerWidth: width, maximumWidth: 560) == margin)
    }
}

// MARK: - MobileVideoDisplayModeTests

struct MobileVideoDisplayModeTests {
    @Test func defaultsInvalidPersistenceToFit() {
        #expect(MobileVideoDisplayMode.persisted(nil) == .fit)
        #expect(MobileVideoDisplayMode.persisted("invalid") == .fit)
        #expect(MobileVideoDisplayMode.persisted("fill") == .fill)
    }

    @Test func toggleAndLabelsDescribeResult() {
        #expect(MobileVideoDisplayMode.fit.toggled == .fill)
        #expect(MobileVideoDisplayMode.fill.toggled == .fit)
        #expect(MobileVideoDisplayMode.fill.statusLabel == "Zoomed to Fill")
        #expect(MobileVideoDisplayMode.fit.statusLabel == "Original")
    }

    @Test func pinchUsesDirectionAndSnapThreshold() {
        #expect(MobileVideoDisplayMode.pinchSelection(magnification: 1.2) == .fill)
        #expect(MobileVideoDisplayMode.pinchSelection(magnification: 0.8) == .fit)
        #expect(MobileVideoDisplayMode.pinchSelection(magnification: 1.05) == nil)
        #expect(MobileVideoDisplayMode.pinchSelection(magnification: 0.95) == nil)
    }
}

// MARK: - MobileViewAllGridLayoutTests

struct MobileViewAllGridLayoutTests {
    @Test(arguments: [320.0, 375.0, 390.0, 430.0])
    func threeColumnsConsumeTheAvailableWidth(width: Double) {
        let metrics = MobileViewAllGridLayout.metrics(availableWidth: width)
        #expect(metrics.columnCount == 3)
        #expect(metrics.requiredWidth == width)
        #expect(metrics.gutter == 8)
        #expect(metrics.horizontalPadding == 12)
    }

    @Test func widerPhonesGrowArtworkPastTheLibraryGridCap() {
        #expect(MobileViewAllGridLayout.metrics(availableWidth: 390).posterWidth > 112)
        #expect(MobileViewAllGridLayout.metrics(availableWidth: 430).posterWidth == 130)
    }

    @Test(arguments: [0.0, -20.0, Double.nan, Double.infinity])
    func degenerateWidthsRemainFiniteAndNonnegative(width: Double) {
        let metrics = MobileViewAllGridLayout.metrics(availableWidth: width)
        #expect(metrics.posterWidth.isFinite)
        #expect(metrics.posterWidth >= 0)
    }
}

// MARK: - MusicDetailLayoutPolicyTests

struct MusicDetailLayoutPolicyTests {
    @Test func foldedAndUprightPosesStack() {
        // Folded portrait / landscape (compact width) and unfolded upright (portrait).
        #expect(MusicDetailLayoutPolicy.layout(width: 382, height: 644, regularWidth: false) == .stacked)
        #expect(MusicDetailLayoutPolicy.layout(width: 594, height: 466, regularWidth: false) == .stacked)
        #expect(MusicDetailLayoutPolicy.layout(width: 669, height: 900, regularWidth: true) == .stacked)
    }

    @Test func unfoldedSidewaysSplitsEvenly() {
        #expect(MusicDetailLayoutPolicy.layout(width: 867, height: 669, regularWidth: true)
                == .columns(leadingWidth: 433.5, trailingStart: 433.5))
    }

    @Test func bookPutsTheColumnGapOnTheHinge() {
        let layout = MusicDetailLayoutPolicy.layout(width: 867, height: 669, regularWidth: true,
                                                    hinge: (465.5, 485.5))
        #expect(layout == .columns(leadingWidth: 465.5, trailingStart: 485.5))
    }

    @Test func anOffCentreHingeFallsBackToAnEvenSplit() {
        let layout = MusicDetailLayoutPolicy.layout(width: 900, height: 600, regularWidth: true,
                                                    hinge: (100, 120))
        #expect(layout == .columns(leadingWidth: 450, trailingStart: 450))
    }

    @Test func degenerateSizesStack() {
        #expect(MusicDetailLayoutPolicy.layout(width: .nan, height: 600, regularWidth: true) == .stacked)
        #expect(MusicDetailLayoutPolicy.layout(width: 0, height: 0, regularWidth: true) == .stacked)
    }
}

// MARK: - ShowDetailLayoutPolicyTests

struct ShowDetailLayoutPolicyTests {
    @Test func foldedAndUprightPushTheSeason() {
        // Folded portrait and landscape (compact), unfolded upright (regular, portrait).
        #expect(ShowDetailLayoutPolicy.layout(width: 376, height: 678, regularWidth: false) == .single)
        #expect(ShowDetailLayoutPolicy.layout(width: 588, height: 466, regularWidth: false) == .single)
        #expect(ShowDetailLayoutPolicy.layout(width: 669, height: 951, regularWidth: true) == .single)
    }

    @Test func sidewaysSplitsShowAndSeasonEvenly() {
        #expect(ShowDetailLayoutPolicy.layout(width: 850, height: 669, regularWidth: true)
                == .split(listWidth: 425, detailStart: 425))
    }

    @Test func bookPutsTheDividerOnTheHinge() {
        #expect(ShowDetailLayoutPolicy.layout(width: 867, height: 669, regularWidth: true,
                                              hinge: (465.5, 485.5))
                == .split(listWidth: 465.5, detailStart: 485.5))
        // A hinge far off-centre is ignored and the split stays even.
        #expect(ShowDetailLayoutPolicy.layout(width: 850, height: 669, regularWidth: true,
                                              hinge: (100, 120))
                == .split(listWidth: 425, detailStart: 425))
    }
}
