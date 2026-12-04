//
//  LCFanQuickSwitch.swift
//  LiveContainer
//
//  Fork-only: the fan quick switcher on the vaeann dock (2026-12-03).
//  An inward pull on the hidden dock's pill handle summons the fan:
//  the running apps fan out on an arc at the edge; slide up/down to
//  pick, release to switch. Ported from the official-base fan
//  (2026-12-01, ef0905b) and adapted to the vaeann dock, whose
//  manager already owns the pill/handle and tracks the front app.
//
//  What is NOT ported from the official-base fan (the vaeann dock
//  already has it, or it does not apply here):
//  - LCDockSwitcherStyle / the Settings style picker: there is no
//    dock-style setting on the vaeann dock, and the fan IS the
//    swipe-to-centre selector (no competing style).
//  - LCFanBreathingLightColor (hex setting): the vaeann dock already
//    has LCBreathingLightColor (15 presets) for the grip; the fan's
//    front-app marker is green, matching the dock's own
//    FrontAppMarkerView, not the grip color.
//  - fanFrontmostAppIndex: the vaeann manager already tracks the
//    front app in frontAppUUID (maintained by updateStatusBarFix);
//    the controller reads it from there at summon time.
//  - The pill/handle itself and its management (sync/tearDown):
//    the vaeann manager owns hiddenHandle; the controller only
//    borrows it weakly for a session (see pill).
//  - The Home stop: removed (2026-12-03, req 4). The fan's stops
//    are the running apps only. Home is reached only by the
//    Stage C arc-edge release, never by a fan icon.
//
//  The gesture is staged, distance-driven, elastic and reversible
//  (2026-12-03, the staged model — this REPLACES the earlier
//  "release with no selection goes Home" rule, which is NOT
//  implemented anywhere here):
//    Stage A — summon: the inward pull reveals the fan, finger-
//      driven (reveal = inward / pull travel): opacity faint to
//      full, the lens popping 0.7 to 1.0 and the icons growing
//      with the reveal. Reaching the fan distance (fully
//      rendered) fires ONE light arrival tick. Releasing before
//      the fan distance springs the fan back to the edge — it
//      opens nothing and never goes Home.
//    Stage B — select: once summoned, up/down slides the
//      highlight through the apps (45pt per stop); releasing
//      opens the selected app (releasing on the app already in
//      front is a no-op — it is already there).
//    Stage C — arc edge: swiping on (finger still down) past the
//      fan to the arc line fires ONE heavy tick, distinct from
//      the light arrival tick. Releasing AT the arc edge returns
//      to the LC app tab (Home). This is the ONLY way a release
//      goes Home. Swiping back off the edge clears the arc-edge
//      state, so the heavy tick can fire again on re-entry.
//  There is no latch: the reveal follows the finger at every
//  moment, and every stage can be retraced by swiping back
//  toward the edge.
//
//  Fan morph (2026-12-04): the gesture above is unchanged — only
//  the ANIMATION of the pill and the fan changed, so the whole
//  sequence reads as one element pulled out and deformed into the
//  fan. The pill stretches toward the centre with the pull
//  (LCHiddenDockHandleView.setPullDeform, driven from the lean
//  onward), and the fan's stops, lens, name chip and arc spread
//  OUT of the pill's position (LCDockQuickSwitchView.spreadProgress)
//  instead of appearing at full size. Both ride the same smoothed
//  + eased pull progress (lcEaseOutCubic over a one-pole smoothed
//  progress), so the deformation is a gradual gradient of the swipe
//  distance — no snap, no step, no threshold switch. The tap morph
//  (pill → dock) got the same treatment in MultitaskDockView:
//  the handle now fades on the morph spring itself, so pill and
//  capsule crossfade in lockstep instead of the pill vanishing
//  while the capsule is still small.
//
//  Everything fan-related lives in this file plus the hooks marked
//  "Fan:" in MultitaskDockView.swift (the tap morph progress, the
//  handle's fan-summon callback, the manager's fan session).
//

import Foundation
import UIKit

/// The fan summon's beats, driven by the handle's pan once it locks
/// to an inward pull: began / changed / ended / cancelled, carrying
/// the finger's travel from its drag start and, at the end, its
/// velocity. (Same shape as the reference fan's phases; the vaeann
/// handle reports them through onFanSummon — see
/// LCHiddenDockHandleView.reportPull.)
enum LCQuickSwitchPhase {
    case began, changed, ended, cancelled
}

/// Smooth easing for finger-driven morph visuals (2026-12-04, fan
/// morph): ease-out cubic — it answers from the first millimetre
/// (slope 3 at rest) and lands with a flat slope at full pull, so
/// the pill's deformation and the fan's spread vary as one gradual
/// gradient of the swipe distance: no linear snap, no hard
/// threshold, no stepped change. Applied on top of the one-pole
/// smoothed progress (see FanQuickSwitchController's
/// fanVisualProgress and LCHiddenDockHandleView.setPullDeform),
/// never on the gesture logic itself — thresholds, stages and
/// haptics still read the raw progress.
func lcEaseOutCubic(_ t: CGFloat) -> CGFloat {
    let c = min(max(t, 0), 1)
    return 1 - pow(1 - c, 3)
}

// MARK: - Handle quick switcher ribbon

/// The handle's quick switcher ribbon (ported from the official-base
/// fan, 2026-12-01): the running apps' icons on a shallow arc at the
/// screen edge, pulled out of the hidden dock's handle by an inward
/// swipe. Modelled on the macOS Dock's magnification: the icon at
/// the centre is the largest, its two neighbours are smaller and
/// translucent, anything further has faded out entirely — only three
/// stops are ever really visible. The arc is SHALLOW (the centre
/// stop sits about 12pt further in from the edge than the ends).
/// A lens in Weizhu's single-column construction lies over the
/// centre stop, with the highlighted app's name in a chip beside it.
/// The lens and the chip stay at the centre while the icons travel
/// through them: the finger's drag scrolls the ribbon, it does not
/// drag the lens. Pure display: this view takes no touches; the
/// handle's pan recognizer drives it through the manager, which
/// feeds it every value it needs (icon size, side, centre).
///
/// Vaeann-port additions (2026-12-03):
/// - An arc line outside the icon ring, concentric with the fan,
///   spanning the angle the background icons actually occupy
///   (fewer icons → a shorter arc, up to ±fanMaxAngle). Along the
///   arc it deepens and thickens toward the middle (light + thin
///   at the top and bottom ends, deep + thick in the middle). It
///   replaces the Home icon as the fan's visual anchor — and it is
///   the Stage C gesture boundary (the finger reaches the arc edge
///   when its inward travel equals the arc's radius).
/// - A breathing marker (frontMarker) on the front app's icon,
///   matching the dock's FrontAppMarkerView: a green dot (13pt
///   halo pulsing 0.18→0.78 over 1.85s, 8pt solid core with a 1pt
///   white ring) at the icon's bottom-trailing corner.
final class LCDockQuickSwitchView: UIView {
    struct Item {
        let name: String
        var icon: UIImage?
    }

    var items: [Item] = [] {
        didSet { rebuildItemViews() }
    }
    /// The dock's icon size, fed by the manager.
    var iconSize: CGFloat = 54
    var isOnRightSide = true
    /// The fan's pivot in this view's coordinates: the
    /// pill's centre, fed by the manager (clamped there
    /// so the fan's visible stops always fit on screen).
    var pivot: CGPoint = .zero

    /// Fan geometry: stops sit on a circle centred on
    /// the pill, one radius out, 20° apart. The centre
    /// stop is straight in toward the middle of the
    /// screen; its neighbours swing toward the top and
    /// bottom edges along the arc. The radius is three
    /// quarters of the pill-to-middle distance, so the
    /// fan sits a quarter closer to the edge on any
    /// width; the centre stop rides further out than
    /// the arc, on the push below, so its enlarged
    /// icon clears its neighbours.
    static func fanRadius(pivotX: CGFloat, width: CGFloat) -> CGFloat {
        0.75 * abs(pivotX - width / 2)
    }
    /// How much bigger the selected (centre) stop is
    /// than a resting icon: the slide's current pick
    /// reads as the pick, not just one stop among
    /// others.
    static let selectedScale: CGFloat = 1.6
    static let fanAnglePerStop: CGFloat = 20 * .pi / 180
    /// An icon's scale at a distance from the centre,
    /// in stop units: full size at the centre, shrinking
    /// to a resting size two stops out.
    static func scale(at d: Double) -> Double {
        0.55 + 1.05 * exp(-(d * d) / 0.98)
    }
    /// How far the centre stop is pushed outward, along
    /// the fan's centre line, so its enlarged icon clears
    /// its neighbours: zero when the arc's own spacing
    /// already leaves room, otherwise exactly the push
    /// that opens a small gap.
    static func selectedPush(radius: CGFloat, iconSize: CGFloat) -> CGFloat {
        let need = (selectedScale + CGFloat(scale(at: 1))) / 2 * iconSize + 6
        let chord = 2 * radius * sin(fanAnglePerStop / 2)
        guard need > chord else { return 0 }
        let a = radius * (1 - cos(fanAnglePerStop))
        let b = radius * sin(fanAnglePerStop)
        return sqrt(max(need * need - b * b, 0)) - a
    }
    /// Stops past ~±2.4 are faded out entirely, so the
    /// fan never needs to draw past this angle.
    static let fanMaxAngle: CGFloat = 2.4 * fanAnglePerStop

    /// The arc line's gap outside the largest (centre)
    /// icon: the arc rides this far past the centre stop's
    /// outer edge, so it reads as a track around the fan,
    /// not a ring hugging one icon.
    static let arcGap: CGFloat = 10
    /// The arc line's radius for a fan: the centre stop's
    /// outer edge (fan radius + its outward push + half
    /// the largest icon) plus the gap. Also the Stage C
    /// gesture boundary: the finger reaches the arc edge
    /// when its inward travel equals this radius.
    static func arcRadius(fanRadius: CGFloat, iconSize: CGFloat) -> CGFloat {
        fanRadius + selectedPush(radius: fanRadius, iconSize: iconSize)
            + iconSize * selectedScale / 2 + arcGap
    }
    /// The arc's half-span, from the number of background icons:
    /// the icons occupy (count - 1) stops of fanAnglePerStop,
    /// centred on the fan's centre line, clamped to fanMaxAngle
    /// (the fade-out limit — icons past it are invisible, so
    /// the arc never needs to reach past it). Few icons give a
    /// short arc, many give the full ±fanMaxAngle one. A single
    /// icon still gets half a stop, so the line never vanishes
    /// into a point.
    static func arcHalfSpan(iconCount: Int) -> CGFloat {
        guard iconCount > 1 else { return fanAnglePerStop / 2 }
        return min(CGFloat(iconCount - 1) / 2 * fanAnglePerStop, fanMaxAngle)
    }

    /// The glass block's frame — the rect a switched-to
    /// window grows out of, in the same coordinates the
    /// manager's parent uses (this view fills it).
    var highlightRect: CGRect { glassBlock.frame }

    private let glassBlock = UIView()
    private let glassRim = CAGradientLayer()
    private let glassRimRing = CAShapeLayer()
    private var glassBlockSize: CGFloat = 0
    private let nameChip = UIView()
    private let nameLabel = UILabel()

    /// The arc line (2026-12-03, req 4): a subtle arc outside
    /// the icon ring, concentric with the fan. Its length follows
    /// the background icons — it spans the angle the icons
    /// actually occupy (see arcHalfSpan) — and along the arc it
    /// deepens and thickens toward the middle (light + thin at
    /// both ends, deep + thick in the middle). It is drawn as
    /// segments, one layer per slice, because a single
    /// CAShapeLayer cannot vary alpha or width along its path.
    /// It fades with the ribbon (the segments are sublayers of
    /// this view, whose alpha is the reveal).
    private var arcSegments: [CAShapeLayer] = []
    /// How many slices the arc is drawn in. Enough that the
    /// alpha/width gradient reads as smooth, few enough that
    /// the layout pass stays cheap.
    private static let arcSegmentCount = 28
    /// The arc's ends (alpha / width) and middle (alpha / width).
    private static let arcMinAlpha: CGFloat = 0.10
    private static let arcMaxAlpha: CGFloat = 0.60
    private static let arcMinWidth: CGFloat = 0.75
    private static let arcMaxWidth: CGFloat = 2.5

    /// The front app's breathing marker (2026-12-03, req 3): a
    /// green dot on the front app's icon, matching the dock's
    /// FrontAppMarkerView. The index of the front stop, set by
    /// the controller at summon time (nil: none in front — all
    /// windows minimized, the user is on the LC home screen).
    var frontIndex: Int?
    /// The marker container (13pt, the halo's size). Its alpha
    /// follows the front stop's alpha; the halo's own pulse runs
    /// on the halo subview, so the two never fight.
    private let frontMarker = UIView()
    private let frontMarkerHalo = UIView()
    private let frontMarkerCore = UIView()

    private var itemViews: [UIView] = []
    private var lastNamedIndex = -1

    /// The current scroll position, in stop units: the
    /// fractional index sitting at the centre.
    private(set) var position: Double = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        // The lens is Weizhu's construction, verbatim
        // in spirit (Ann 2026-11-30, after two builds
        // of system glass read wrong on her device —
        // an effect view over the dimmed stage samples
        // mostly darkness and comes out flat): no
        // effect view at all, just a translucent white
        // fill, a gradient bright rim and a soft
        // shadow. That is what makes it read as a
        // liquid-glass magnifier on any backdrop, on
        // any system version.
        glassBlock.backgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.16)
                : UIColor.white.withAlphaComponent(0.26)
        }
        glassBlock.layer.shadowColor = UIColor.black.cgColor
        glassBlock.layer.shadowOpacity = 0.18
        glassBlock.layer.shadowRadius = 8
        glassBlock.layer.shadowOffset = CGSize(width: 0, height: 2)
        glassRim.colors = [UIColor.white.withAlphaComponent(0.9).cgColor,
                           UIColor.white.withAlphaComponent(0.2).cgColor]
        glassRim.startPoint = CGPoint(x: 0.5, y: 0)
        glassRim.endPoint = CGPoint(x: 0.5, y: 1)
        glassRimRing.fillColor = UIColor.clear.cgColor
        glassRimRing.strokeColor = UIColor.black.cgColor
        glassRimRing.lineWidth = 0.9
        glassRim.mask = glassRimRing
        glassBlock.layer.addSublayer(glassRim)
        addSubview(glassBlock)
        nameChip.backgroundColor = UIColor(white: 0, alpha: 0.45)
        nameChip.layer.cornerRadius = 8
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.textColor = .white
        nameChip.addSubview(nameLabel)
        addSubview(nameChip)

        // The arc line: a hairline tracing the fan's own
        // circle, just outside the largest icon. Added as
        // sublayers first, so the icons and the lens draw over
        // them (they never cross an icon — they sit outside
        // them). One layer per slice; the layout pass gives
        // each slice its own alpha and width (see below).
        arcSegments = (0..<Self.arcSegmentCount).map { _ in
            let segment = CAShapeLayer()
            segment.fillColor = UIColor.clear.cgColor
            segment.lineCap = .round
            layer.addSublayer(segment)
            return segment
        }

        // The front-app marker: the dock's FrontAppMarkerView
        // as UIKit — a 13pt green halo (soft, via a shadow,
        // pulsing 0.18→0.78 over 1.85s) over an 8pt solid core
        // with a 1pt white ring. The container rides above the
        // icons and the lens (zPosition), so the dot stays
        // readable even when the front icon sits under the lens.
        frontMarker.bounds = CGRect(x: 0, y: 0, width: 13, height: 13)
        frontMarkerHalo.frame = frontMarker.bounds
        frontMarkerHalo.backgroundColor = .systemGreen
        frontMarkerHalo.layer.cornerRadius = 6.5
        frontMarkerHalo.layer.shadowColor = UIColor.systemGreen.cgColor
        frontMarkerHalo.layer.shadowOpacity = 0.8
        frontMarkerHalo.layer.shadowRadius = 2
        frontMarkerHalo.layer.shadowOffset = .zero
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.18
        pulse.toValue = 0.78
        pulse.duration = 1.85
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        frontMarkerHalo.layer.add(pulse, forKey: "breathing")
        frontMarkerCore.frame = CGRect(x: 2.5, y: 2.5, width: 8, height: 8)
        frontMarkerCore.backgroundColor = .systemGreen
        frontMarkerCore.layer.cornerRadius = 4
        frontMarkerCore.layer.borderColor = UIColor.white.withAlphaComponent(0.9).cgColor
        frontMarkerCore.layer.borderWidth = 1
        frontMarker.addSubview(frontMarkerHalo)
        frontMarker.addSubview(frontMarkerCore)
        frontMarker.layer.zPosition = 10
        frontMarker.isHidden = true
        addSubview(frontMarker)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func rebuildItemViews() {
        itemViews.forEach { $0.removeFromSuperview() }
        itemViews = items.map { _ in
            let container = UIView()
            // The dock icons' own shadow.
            container.layer.shadowColor = UIColor.black.cgColor
            container.layer.shadowOpacity = 0.3
            container.layer.shadowRadius = 4
            container.layer.shadowOffset = CGSize(width: 0, height: 3)
            let imageView = UIImageView()
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.backgroundColor = UIColor.gray.withAlphaComponent(0.3)
            container.addSubview(imageView)
            addSubview(container)
            return container
        }
        // The lens lies OVER the icons, like a
        // magnifier over what it magnifies (Ann
        // 2026-11-30 — the under-icon pad of the
        // second build was not the lens she meant).
        // Only the name chip rides above it. The front
        // marker stays above both by zPosition.
        bringSubviewToFront(glassBlock)
        bringSubviewToFront(nameChip)
        lastNamedIndex = -1
    }

    /// The fan-spread progress (2026-12-04, fan morph): 0 = every
    /// stop still gathered at the pill (the pivot), 1 = every stop
    /// on its arc slot. Set by the controller from the smoothed +
    /// eased pull progress; layoutItems picks it up, so the icons
    /// bloom OUT of the pill along the arc as the finger pulls —
    /// the fan is the pill pulled out and deformed into its fan
    /// shape, not icons appearing at full size. The glass lens, the
    /// name chip and the arc ride the same spread, so the whole fan
    /// grows from the one point.
    private(set) var spreadProgress: CGFloat = 0

    func setSpread(_ progress: CGFloat) {
        spreadProgress = min(max(progress, 0), 1)
    }

    /// The summon's progress, driven by the finger's
    /// inward pull (Ann 2026-11-30: the reveal follows
    /// the finger, no timed animation may fight it):
    /// the ribbon fades and slides out of the edge as
    /// the pull grows, and the glass lens pops from
    /// 0.7 to full size across the same travel — the
    /// spring pop Weizhu's lens does on appearance,
    /// tied to the finger instead of a clock. The icons
    /// grow with the same progress (see layoutItems):
    /// Stage A's "opacity faint to full, scale small to
    /// complete", all on the finger.
    private(set) var revealProgress: CGFloat = 0

    func setReveal(_ progress: CGFloat) {
        revealProgress = progress
        alpha = progress
        let tuck: CGFloat = 30 * (1 - progress)
        transform = CGAffineTransform(translationX: isOnRightSide ? tuck : -tuck, y: 0)
        let pop = 0.7 + 0.3 * progress
        glassBlock.transform = CGAffineTransform(scaleX: pop, y: pop)
    }

    func setIcon(_ icon: UIImage?, at index: Int) {
        guard items.indices.contains(index) else { return }
        items[index].icon = icon
        layoutItems(position: position)
    }

    /// Lay out every stop for a scroll position. Scale,
    /// fade and the arc's inward push are all smooth
    /// functions of the distance from the centre, so a
    /// drag reads as one continuous wave, never steps.
    func layoutItems(position newPosition: Double) {
        position = newPosition
        // The stops sit on a fan around the pill: the
        // pill's centre is the pivot, each stop one
        // radius out at 20° per stop, the centre stop
        // straight in toward the middle of the screen.
        // The radius is three quarters of the
        // pill-to-middle distance, so the fan sits a
        // quarter closer to the edge, and the centre
        // stop rides further out on its own push, so
        // its enlarged icon clears its neighbours.
        // The stops overlap like a stack of cards while
        // sliding, and the finger's travel per stop is
        // geared separately, in the manager; it is
        // longer than the fan's step on purpose.
        let fanRadius = Self.fanRadius(pivotX: pivot.x, width: bounds.width)
        let push = Self.selectedPush(radius: fanRadius, iconSize: iconSize)
        let maxIcon = iconSize * Self.selectedScale
        // Stage A: the icons grow with the reveal, 0.7 to
        // full, so the fan's scale — like its opacity — is
        // the finger's, not a timed pop. At full reveal
        // this factor is exactly 1, the reference behaviour.
        let revealScale = 0.7 + 0.3 * revealProgress
        // Fan morph (2026-12-04): the stops spread OUT of the pill.
        // Each stop's centre is interpolated from the pivot (the
        // pill's centre) to its arc slot by spreadProgress, so at
        // spread 0 every icon is gathered at the pill and at spread
        // 1 every icon is on its slot — the fan blooms out of the
        // pill as the finger pulls, instead of appearing at full
        // size. The spread is the smoothed + eased pull progress
        // (see setSpread), never a timed animation, so the bloom
        // follows the finger with no jump at any point.
        let spread = spreadProgress
        let apex = CGPoint(
            x: isOnRightSide ? pivot.x - (fanRadius + push) : pivot.x + (fanRadius + push),
            y: pivot.y)
        // The fan's apex rides the same spread: the lens starts at
        // the pill and travels out to the centre stop's slot.
        let spreadApex = CGPoint(
            x: pivot.x + (apex.x - pivot.x) * spread,
            y: pivot.y + (apex.y - pivot.y) * spread)
        for (index, container) in itemViews.enumerated() {
            let d = Double(index) - newPosition
            let scale = Self.scale(at: d)
            // The fade reaches two stops out, faintly:
            // sliding toward a far app is not blind —
            // the next-next stop ghosts through, so
            // the finger knows who is coming (Ann
            // 2026-11-30).
            let alpha = min(max(1.1 - 0.45 * abs(d), 0), 1)
            let angle = CGFloat(d) * Self.fanAnglePerStop
            let size = iconSize * CGFloat(scale) * revealScale
            // The push rides on the stop's own radius and
            // fades to nothing one stop out, so the centre
            // stop clears its neighbours and the slide
            // stays smooth.
            let stopRadius = fanRadius + push * max(0, 1 - CGFloat(abs(d)))
            container.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            let arcCenter = CGPoint(
                x: pivot.x + (isOnRightSide ? -stopRadius : stopRadius) * cos(angle),
                y: pivot.y + stopRadius * sin(angle))
            container.center = CGPoint(
                x: pivot.x + (arcCenter.x - pivot.x) * spread,
                y: pivot.y + (arcCenter.y - pivot.y) * spread)
            container.alpha = CGFloat(alpha)
            container.isHidden = alpha <= 0.01
            // Overlapping stops stack by closeness:
            // the nearer the centre, the higher the
            // card.
            container.layer.zPosition = -CGFloat(abs(d))
            if let imageView = container.subviews.first as? UIImageView {
                imageView.frame = container.bounds
                imageView.layer.cornerRadius = size * 0.2667
                imageView.image = items[index].icon
            }
        }
        // The lens pads the centre stop: the biggest
        // icon plus a margin all round, at the fan's
        // apex — which rides the spread, so the lens
        // travels out of the pill with the icons
        // instead of waiting at the far end while they
        // are still gathered (the name chip follows the
        // lens, so it rides the spread too). Its corner
        // is the icon's own (0.2667 of size, the ratio
        // every icon here is cut with): the lens is the
        // selected icon's outline, scaled up
        // (Ann 2026-11-30 — Weizhu's rounder lens corner
        // was borrowed from a rectangular panel and never
        // matched an icon). The rim ring is re-cut only
        // when the size changes.
        let blockSize = maxIcon + 16
        glassBlock.bounds = CGRect(x: 0, y: 0, width: blockSize, height: blockSize)
        glassBlock.center = spreadApex
        let radius = blockSize * 0.2667
        glassBlock.layer.cornerRadius = radius
        glassBlock.layer.cornerCurve = .continuous
        if glassBlockSize != blockSize {
            glassBlockSize = blockSize
            glassRim.frame = glassBlock.bounds
            glassRimRing.frame = glassBlock.bounds
            glassRimRing.path = UIBezierPath(
                roundedRect: glassBlock.bounds.insetBy(dx: 0.45, dy: 0.45),
                cornerRadius: max(radius - 0.45, 0)).cgPath
        }
        // The name follows the nearest stop, changing
        // only when the highlight steps.
        let nearest = Int(newPosition.rounded())
        if nearest != lastNamedIndex, items.indices.contains(nearest) {
            lastNamedIndex = nearest
            nameLabel.text = items[nearest].name
            nameLabel.sizeToFit()
            let chipWidth = nameLabel.bounds.width + 16
            let chipHeight: CGFloat = 26
            nameChip.bounds = CGRect(x: 0, y: 0, width: chipWidth, height: chipHeight)
            nameChip.center = CGPoint(
                x: isOnRightSide
                    ? glassBlock.frame.minX - 10 - chipWidth / 2
                    : glassBlock.frame.maxX + 10 + chipWidth / 2,
                y: pivot.y)
            nameLabel.center = CGPoint(x: chipWidth / 2, y: chipHeight / 2)
        }
        // The arc line: a circle concentric with the fan,
        // just outside the largest icon. Its length follows
        // the background icons (arcHalfSpan), centred on the
        // fan's centre line — the inward direction (angle π
        // on the right side, 0 on the left); UIKit angles run
        // clockwise from +x. Along the arc it deepens and
        // thickens toward the middle: each slice's alpha and
        // width are interpolated from its middle-ness (1 at
        // the arc's middle, 0 at either end), so the line
        // reads light + thin at the top and bottom ends and
        // deep + thick in the middle. Its radius rides the
        // spread too (fan morph): the arc grows out of the
        // pill with the icons, a point at spread 0, its full
        // radius at spread 1 — it never sits at full size
        // while the fan is still gathered.
        let arcR = max(Self.arcRadius(fanRadius: fanRadius, iconSize: iconSize) * spread, 0.5)
        let halfSpan = Self.arcHalfSpan(iconCount: items.count)
        let centreAngle: CGFloat = isOnRightSide ? .pi : 0
        let segmentCount = arcSegments.count
        for (j, segment) in arcSegments.enumerated() {
            let u0 = -1 + 2 * CGFloat(j) / CGFloat(segmentCount)
            let u1 = -1 + 2 * CGFloat(j + 1) / CGFloat(segmentCount)
            let a0 = centreAngle + u0 * halfSpan
            let a1 = centreAngle + u1 * halfSpan
            let m = 1 - abs((u0 + u1) / 2)
            segment.frame = bounds
            segment.path = UIBezierPath(
                arcCenter: pivot, radius: arcR,
                startAngle: a0, endAngle: a1,
                clockwise: true).cgPath
            segment.strokeColor = UIColor.label.withAlphaComponent(
                Self.arcMinAlpha + (Self.arcMaxAlpha - Self.arcMinAlpha) * m).cgColor
            segment.lineWidth = Self.arcMinWidth + (Self.arcMaxWidth - Self.arcMinWidth) * m
        }
        // The front-app marker: on the front stop's icon,
        // at its bottom-trailing corner — the marker
        // straddles the corner the way the dock's
        // FrontAppMarkerView does (its bottom-trailing
        // corner lands at the icon's corner, offset (3, 3),
        // so its centre is the corner minus half its size
        // plus the offset). It fades with the stop it sits
        // on, and hides when the stop does.
        if let front = frontIndex, itemViews.indices.contains(front) {
            let container = itemViews[front]
            frontMarker.isHidden = container.isHidden
            frontMarker.alpha = container.alpha
            frontMarker.center = CGPoint(
                x: container.frame.maxX - 3.5,
                y: container.frame.maxY - 3.5)
        } else {
            frontMarker.isHidden = true
        }
    }
}

// MARK: - Fan quick switch controller

/// The fan quick switcher's session (ported from the official-base
/// fan, 2026-12-01, ef0905b; adapted to the vaeann dock, 2026-12-03).
/// It owns the ribbon and the session's state machine and talks to
/// the vaeann manager only through a narrow weak reference — the
/// manager owns the pill (see MultitaskDockManager.hiddenHandle)
/// and lends it here, per event, for the summon.
///
/// The gesture is staged, distance-driven, elastic and reversible
/// (2026-12-03 — this replaces the earlier "release with no
/// selection goes Home" rule; that behaviour is NOT in this file):
///   Stage A — summon (inward 0 → pull travel): the reveal is the
///     finger (opacity, tuck, lens pop, icon growth). Reaching the
///     fan distance fires ONE light arrival tick. Releasing here
///     springs the fan back to the edge; nothing opens, no Home.
///   Stage B — select (summoned): up/down slides the highlight
///     (45pt per stop); releasing opens the selected app.
///   Stage C — arc edge (inward ≥ arc radius, finger still down):
///     one heavy tick on entry; releasing THERE returns to the LC
///     app tab. The only release that goes Home.
/// There is no latch: the reveal follows the finger at every moment
/// (swiping back fades/shrinks it), and the arc-edge state clears
/// when the finger backs off, so every stage can be retraced.
@available(iOS 16.0, *)
final class FanQuickSwitchController {

    // MARK: - Manager link

    private weak var dockManager: MultitaskDockManager?

    init(dockManager: MultitaskDockManager) {
        self.dockManager = dockManager
    }

    /// The pill handle, borrowed weakly from the manager for the
    /// session (the manager owns it). Set by the manager on every
    /// fan event, so a stale handle can never summon a fan.
    weak var pill: LCHiddenDockHandleView?

    // MARK: - Session state

    /// The ribbon view, while a session is live.
    private var quickSwitchView: LCDockQuickSwitchView?
    /// (uuid, name) per stop — the running apps in dock order.
    /// No Home stop: Home is reached only by the Stage C
    /// arc-edge release, never by a fan icon.
    private var quickSwitchStops: [(uuid: String, name: String)] = []
    private var quickSwitchStartIndex = 0
    private var quickSwitchLastStep = 0
    /// The fractional highlight position, kept for the release's
    /// flick projection.
    private var quickSwitchPosition: Double = 0
    private var quickSwitchPastStart = false
    private var quickSwitchPastEnd = false
    /// The index into the stops of the app that was in front when
    /// the session began (nil: none in front — all windows
    /// minimized). From the manager's frontAppUUID, which
    /// updateStatusBarFix already maintains.
    private var quickSwitchFrontIndex: Int?
    /// The vertical travel the selection is measured from: the
    /// finger's travel.y at the moment the fan became summoned.
    /// Selection only runs on the travel after the summon, so a
    /// diagonal run-in does not pre-scroll the fan.
    private var quickSwitchSummonTravelY: CGFloat = 0
    /// The arc edge's inward distance for this session: the arc
    /// line's radius (see LCDockQuickSwitchView.arcRadius).
    private var arcEdgeDistance: CGFloat = 0
    /// Stage edges, for the one-shot haptics: whether the finger
    /// was summoned / at the arc edge on the previous event.
    private var wasSummoned = false
    private var wasAtArcEdge = false

    /// The haptics: a selection tick when the highlight steps, a
    /// soft ratchet for the fine teeth in between, a light tick
    /// for the Stage A arrival, a heavy one for the Stage C arc
    /// edge — the two stage ticks are different weights by
    /// design, so they cannot be confused.
    private var quickSwitchSelectionFeedback: UISelectionFeedbackGenerator?
    private var quickSwitchRatchetFeedback: UIImpactFeedbackGenerator?
    private var quickSwitchArrivalFeedback: UIImpactFeedbackGenerator?
    private var quickSwitchArcEdgeFeedback: UIImpactFeedbackGenerator?
    private var quickSwitchLastRatchetY: CGFloat = 0

    /// How far in (pt) a pull must reach to count as fully
    /// summoned (Stage A's fan distance): the release gate, and
    /// the travel the reveal progress is measured over. Shared
    /// with the handle, which deforms the pill over the same
    /// travel before the pull locks (see
    /// LCHiddenDockHandleView.setPullDeform).
    static let summonPullTravel: CGFloat = 32

    /// The visuals' progress (2026-12-04, fan morph): the raw
    /// progress is the gesture's own per-event translation —
    /// already continuous — but a one-pole smooth (0.55 per
    /// event) takes the last of the per-event jitter out of the
    /// deformation, so the pill and the fan never stutter. Seeded
    /// from the raw progress on the session's first event, so
    /// the lean-to-lock handoff cannot jump. The gesture logic
    /// (thresholds, stages, haptics) still reads the raw
    /// progress: only the visuals are smoothed.
    private var fanVisualProgress: CGFloat = 0
    private var fanVisualProgressSeeded = false

    /// How far (pt) the finger slides to step one stop: the
    /// slide's gearing, shared by the step count and the
    /// release's flick projection so the two can never disagree.
    private var quickSwitchTravelPerStop: CGFloat { 45 }

    // MARK: - State machine

    /// A fan event from the handle (forwarded by the manager —
    /// see MultitaskDockManager.handleFanSummon).
    func handleQuickSwitch(phase: LCQuickSwitchPhase, travel: CGPoint, velocity: CGPoint) {
        let onRight = pill?.isOnRightSide ?? true
        let inward = onRight ? -travel.x : travel.x
        let progress = min(max(inward / Self.summonPullTravel, 0), 1)
        // No session (beginQuickSwitch bailed — e.g. the last app
        // left mid-pull): there is nothing to end or settle, but
        // the pill may be deformed from the lean / locked pull,
        // so spring it back instead of leaving it stretched.
        if quickSwitchView == nil && (phase == .ended || phase == .cancelled) {
            pill?.resetPullDeform()
            return
        }
        switch phase {
        case .began:
            beginQuickSwitch()
            // The same event's travel already counts: no jump at
            // the lock — the ribbon picks up from the distance the
            // finger has already covered.
            updateQuickSwitch(travel: travel, progress: progress, inward: inward)
        case .changed:
            updateQuickSwitch(travel: travel, progress: progress, inward: inward)
        case .ended:
            guard quickSwitchView != nil else { return }
            // Stage C: released at the arc edge — the ONLY release
            // that returns to the LC app tab (Home).
            if inward >= arcEdgeDistance {
                dismissQuickSwitch()
                dockManager?.minimizeAllWindows()
                return
            }
            // Stage A: released before the fan distance — the
            // elastic spring back to the edge. Nothing opens, and
            // it never goes Home (a plain release is not a Home
            // gesture).
            guard inward >= Self.summonPullTravel else {
                settleQuickSwitch(inwardVelocity: onRight ? -velocity.x : velocity.x)
                return
            }
            // Stage B: summoned — release on the selected app.
            // Flick projection: a fast release commits the stop
            // the slide was heading to, not just the one under
            // the highlight at lift-off. The finger's remaining
            // momentum is converted at the slide's own gearing
            // over 0.18s and capped at two stops, so a wild flick
            // cannot skip the list; below the speed threshold the
            // release is deliberate and the nearest stop rules.
            if abs(velocity.y) > 250 {
                let momentum = -velocity.y / quickSwitchTravelPerStop * 0.18
                let projected = quickSwitchPosition + min(max(momentum, -2), 2)
                quickSwitchLastStep = min(max(Int(projected.rounded()), 0),
                                           quickSwitchStops.count - 1)
            }
            let stop = quickSwitchStops[quickSwitchLastStep]
            // The switched-to window grows out of the glass block,
            // like dock switches grow out of their icon. The
            // vaeann manager takes the block's rect itself (the
            // official dock took its centre point instead).
            let from = quickSwitchView?.highlightRect
            dismissQuickSwitch()
            // Releasing on the app already in front is a no-op by
            // design (it is already there); anything else comes
            // forward.
            _ = dockManager?.bringMultitaskViewToFront(uuid: stop.uuid, from: from)
        case .cancelled:
            settleQuickSwitch(inwardVelocity: 0)
        }
    }

    private func updateQuickSwitch(travel: CGPoint, progress: CGFloat, inward: CGFloat) {
        guard let strip = quickSwitchView else { return }
        // Fan morph (2026-12-04): the visuals' progress is the
        // smoothed one (see fanVisualProgress) — the raw progress
        // stays the gesture's: summoned / arc-edge below read it,
        // and the haptics fire on it. The pill deforms with the
        // pull and the fan spreads out of the pill, both driven
        // here every event, so the whole pull-out is one
        // continuous motion from the pill to the fan.
        if !fanVisualProgressSeeded {
            fanVisualProgress = progress
            fanVisualProgressSeeded = true
        } else {
            fanVisualProgress += (progress - fanVisualProgress) * 0.55
        }
        pill?.setPullDeform(progress)
        strip.setSpread(lcEaseOutCubic(fanVisualProgress))
        // Stage A: the reveal IS the finger — opacity and scale
        // follow the inward pull over the summon travel, and
        // swiping back toward the edge fades/shrinks it back.
        // There is no latch: nothing sticks, every stage can be
        // retraced by swiping back.
        let summoned = inward >= Self.summonPullTravel
        let atArcEdge = inward >= arcEdgeDistance
        // The arrival edge: one light tick the moment the fan is
        // fully summoned — and again on each re-entry after the
        // finger dipped back below the fan distance. The
        // selection re-bases here: only the vertical travel
        // after the summon moves the highlight.
        if summoned && !wasSummoned {
            quickSwitchArrivalFeedback?.impactOccurred()
            quickSwitchSummonTravelY = travel.y
        }
        // The arc-edge edge: one heavy tick on entry — heavier
        // than the arrival tick, so the two cannot be confused.
        // Backing off clears the edge, so re-entering ticks again.
        if atArcEdge && !wasAtArcEdge {
            quickSwitchArcEdgeFeedback?.impactOccurred()
        }
        wasSummoned = summoned
        wasAtArcEdge = atArcEdge
        strip.setReveal(progress)
        // Stage B: the highlight moves only once summoned, on the
        // vertical travel since the summon. Before that it rests
        // on the front app (or the first stop).
        let raw: Double
        if summoned {
            raw = Double(quickSwitchStartIndex) - Double(travel.y - quickSwitchSummonTravelY) / Double(quickSwitchTravelPerStop)
        } else {
            raw = Double(quickSwitchStartIndex)
        }
        let clamped = min(max(raw, 0), Double(quickSwitchStops.count - 1))
        quickSwitchPosition = clamped
        strip.layoutItems(position: clamped)
        let step = Int(clamped.rounded())
        // Haptics run only while summoned — and hush at the arc
        // edge, where the heavy tick already spoke. The step is
        // still tracked silently: it is the release's commit
        // target, haptic or not.
        if summoned && !atArcEdge {
            // The crown's teeth: a faint soft click every ~12pt of
            // slide, like the ratchet under a Digital Crown.
            if abs(travel.y - quickSwitchLastRatchetY) >= 12 {
                quickSwitchLastRatchetY = travel.y
                quickSwitchRatchetFeedback?.impactOccurred(intensity: 0.15)
            }
            if step != quickSwitchLastStep {
                quickSwitchSelectionFeedback?.selectionChanged()
            }
            // Pushing against either end ticks a little firmer,
            // once per arrival.
            if raw < 0 {
                if !quickSwitchPastStart {
                    quickSwitchPastStart = true
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: 0.55)
                }
            } else { quickSwitchPastStart = false }
            if raw > Double(quickSwitchStops.count - 1) {
                if !quickSwitchPastEnd {
                    quickSwitchPastEnd = true
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: 0.55)
                }
            } else { quickSwitchPastEnd = false }
        } else {
            // Keep the ratchet's baseline on the finger so the
            // first tooth after the pull completes is a full 12pt
            // away, not a burst.
            quickSwitchLastRatchetY = travel.y
        }
        quickSwitchLastStep = step
    }

    private func beginQuickSwitch() {
        guard quickSwitchView == nil,
              let manager = dockManager,
              let handle = pill,
              let parent = handle.superview,
              !manager.apps.isEmpty else { return }
        let apps = manager.apps
        // The ribbon's order IS the expanded dock's order (the
        // apps array only ever appends and removes; switching
        // never reorders it). The stops are the apps only — no
        // Home stop (req 4).
        quickSwitchStops = apps.map { ($0.appUUID, $0.appName) }
        // The starting stop: the app in front (from the manager's
        // frontAppUUID); else the first stop.
        if let frontUUID = manager.frontAppUUID,
           let front = apps.firstIndex(where: { $0.appUUID == frontUUID }) {
            quickSwitchFrontIndex = front
        } else {
            quickSwitchFrontIndex = nil
        }
        let start = quickSwitchFrontIndex ?? 0
        quickSwitchStartIndex = start
        quickSwitchPosition = Double(start)
        quickSwitchLastStep = start
        quickSwitchPastStart = false
        quickSwitchPastEnd = false
        wasSummoned = false
        wasAtArcEdge = false
        fanVisualProgress = 0
        fanVisualProgressSeeded = false
        quickSwitchSummonTravelY = 0

        let strip = LCDockQuickSwitchView(frame: parent.bounds)
        strip.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        strip.iconSize = manager.adaptiveIconSize
        strip.isOnRightSide = handle.isOnRightSide
        strip.frontIndex = quickSwitchFrontIndex
        // The fan hangs off the pill itself: its pivot IS the
        // handle's centre, so the opened fan reads as the pill
        // blooming, not a separate strip parked next to it. The
        // centre stop sits one radius straight in from the pill,
        // plus its own outward push — and the radius is three
        // quarters of the pill-to-middle distance, so the fan sits
        // a quarter closer to the edge, far past the thumb resting
        // on the edge. The pivot's Y is clamped so the fan's
        // visible stops always fit on screen even when the handle
        // is parked near a corner.
        let fanRadius = LCDockQuickSwitchView.fanRadius(pivotX: handle.center.x, width: parent.bounds.width)
        // The arc edge is the Stage C boundary, so the pivot
        // clamp keeps the whole arc on screen, not just the
        // icons: the arc's half-span is its radius times
        // sin(fanMaxAngle), plus a hair for the line itself.
        let arcR = LCDockQuickSwitchView.arcRadius(fanRadius: fanRadius, iconSize: manager.adaptiveIconSize)
        arcEdgeDistance = arcR
        let fanHalfSpan = arcR * sin(LCDockQuickSwitchView.fanMaxAngle) + 4
        strip.pivot = CGPoint(
            x: handle.center.x,
            y: min(max(handle.center.y, parent.safeAreaInsets.top + fanHalfSpan),
                   parent.bounds.height - parent.safeAreaInsets.bottom - fanHalfSpan))
        strip.items = quickSwitchStops.map { LCDockQuickSwitchView.Item(name: $0.name, icon: nil) }
        // Icons: the dock's cache first (a running app has almost
        // always rendered in the dock already); misses load the way
        // the dock loads them and land when they land.
        let darkIcon = LCUtils.appGroupUserDefault.bool(forKey: "darkModeIcon")
        for (index, app) in apps.enumerated() {
            let cacheKey = "\(app.appName)_\(app.appUUID)"
            if let icon = IconCacheManager.shared.getIcon(for: cacheKey) {
                strip.setIcon(icon, at: index)
            } else if let info = app.appInfo {
                DispatchQueue.global(qos: .userInitiated).async {
                    let icon = info.iconIsDarkIcon(darkIcon)
                    if let icon { IconCacheManager.shared.setIcon(icon, for: cacheKey) }
                    DispatchQueue.main.async { [weak strip] in
                        strip?.setIcon(icon, at: index)
                    }
                }
            }
        }
        parent.addSubview(strip)
        parent.bringSubviewToFront(handle)
        quickSwitchView = strip
        strip.layoutItems(position: Double(start))
        // No summon animation: the pull that follows drives the
        // reveal from its own travel, in the same event that
        // created the session.
        strip.setReveal(0)
        // Haptics, prepared: a light tick for the Stage A
        // arrival, a heavy one for the Stage C arc edge, the
        // selection + ratchet for the slide.
        let selection = UISelectionFeedbackGenerator()
        selection.prepare()
        quickSwitchSelectionFeedback = selection
        let ratchet = UIImpactFeedbackGenerator(style: .soft)
        ratchet.prepare()
        quickSwitchRatchetFeedback = ratchet
        let arrival = UIImpactFeedbackGenerator(style: .light)
        arrival.prepare()
        quickSwitchArrivalFeedback = arrival
        let arcEdge = UIImpactFeedbackGenerator(style: .heavy)
        arcEdge.prepare()
        quickSwitchArcEdgeFeedback = arcEdge
        quickSwitchLastRatchetY = 0
    }

    /// Take the ribbon off the window with a short fade. Called by
    /// the manager too (the handle or the dock going away ends any
    /// session), so it is internal, not private.
    func dismissQuickSwitch() {
        guard let strip = quickSwitchView else { return }
        quickSwitchView = nil
        quickSwitchStops = []
        quickSwitchFrontIndex = nil
        quickSwitchSelectionFeedback = nil
        quickSwitchRatchetFeedback = nil
        quickSwitchArrivalFeedback = nil
        quickSwitchArcEdgeFeedback = nil
        wasSummoned = false
        wasAtArcEdge = false
        fanVisualProgress = 0
        fanVisualProgressSeeded = false
        // Fan morph: the pill springs back to its rest shape as
        // the fan leaves, on the same 0.18s clock as the ribbon's
        // fade — the morph runs backwards, not a snap.
        pill?.resetPullDeform(duration: 0.18)
        UIView.animate(withDuration: 0.18, animations: {
            strip.setReveal(0)
        }, completion: { _ in
            strip.removeFromSuperview()
        })
    }

    /// The uncommitted end of a pull (released short of the fan
    /// distance, or the drag cancelled): the ribbon springs back
    /// into the edge carrying the finger's own speed, so the
    /// retreat continues the motion instead of restarting from a
    /// standstill. This is the elastic return for Stage A.
    private func settleQuickSwitch(inwardVelocity: CGFloat) {
        guard let strip = quickSwitchView else { return }
        quickSwitchView = nil
        quickSwitchStops = []
        quickSwitchFrontIndex = nil
        quickSwitchSelectionFeedback = nil
        quickSwitchRatchetFeedback = nil
        quickSwitchArrivalFeedback = nil
        quickSwitchArcEdgeFeedback = nil
        wasSummoned = false
        wasAtArcEdge = false
        fanVisualProgress = 0
        fanVisualProgressSeeded = false
        // Fan morph: the pill springs back with the ribbon, on the
        // same 0.22s spring as the settle — the elastic return
        // carries the deformation home, it does not drop it.
        pill?.resetPullDeform(duration: 0.22)
        let progress = strip.revealProgress
        guard progress > 0.01 else {
            strip.removeFromSuperview()
            return
        }
        // Spring velocity in the animator's units (full distance
        // per second): the finger's progress speed, signed toward
        // closing, over the distance left to close.
        let closingSpeed = -inwardVelocity / Self.summonPullTravel
        let springVelocity = min(max(closingSpeed / progress, -3), 3)
        UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.85,
                       initialSpringVelocity: springVelocity,
                       options: [.beginFromCurrentState, .allowUserInteraction], animations: {
            strip.setReveal(0)
        }, completion: { _ in
            strip.removeFromSuperview()
        })
    }
}
