import SwiftUI
import UIKit

/// The timeline has two independent axes, chosen once at touch-down.
enum TimelinePageTarget: Equatable {
    case source(Bool)
    case kind(MediaKind)
}

/// Owns only a short-lived body preview. Feed models and the single active
/// player remain with their existing owners; bars never enter this container.
@MainActor final class TimelinePageMotion {
    private struct Entry {
        weak var model: TimelineModel?
        weak var anchor: UIViewController?
    }
    private struct PreparationScope {
        let id: UUID
        let from: Bool
        let feedIdentity: String
        let filter: FeedFilter
        let following: Set<Int>
        let blockedTags: Set<String>
        let cacheGeneration: Int
        let sourceContext: String
        let kindContext: String
    }
    private struct PreparedPreview {
        let scopeID: UUID
        let from: Bool
        let axis: String
        let context: String
        let cacheGeneration: Int
        let request: MediaPosterPolicy.CoverRequest
        let image: UIImage
    }
    private var entries: [Bool: Entry] = [:]
    private let sourcePreloader = MediaPreloader()
    private let kindPreloader = MediaPreloader()
    private var preparationScope: PreparationScope?
    private var preparedPreviews: [String: PreparedPreview] = [:]
    private var neighborWarmTasks: [Task<Void, Never>] = []
    private weak var window: UIWindow?
    private var windowBounds = CGRect.zero
    private var safeArea = UIEdgeInsets.zero
    private struct WeakView { weak var value: UIView? }
    private struct Visual {
        let container: UIView
        let source: UIView
        let target: UIView
        let image: UIImageView
    }
    private var canvases: [Bool: WeakView] = [:]
    private var stages: [Bool: WeakView] = [:]
    private var visuals: [Visual] = []
    private var sourceCopy: UIView? {
        if committed, case .source = target, visuals.count > 1 { return visuals[1].source }
        return visuals.first?.source
    }
    private var container: UIView? { visuals.first?.container }
    private var animator: UIViewPropertyAnimator?
    private var boundary: RenderFrameBoundary?
    private var settlementDeadline: Task<Void, Never>?
    private var interaction: PageTransitionInput?
    private var settlingTouch: PageReturnTouchObserver?
    private var waitingPreview: (scope: UUID, axis: String, request: MediaPosterPolicy.CoverRequest)?
    private var flightID: UUID?
    private var from: Bool?
    private var target: TimelinePageTarget?
    private var sign: CGFloat = 1
    private var width: CGFloat = 0
    private var committed = false
    private var settling = false
    #if DEBUG && targetEnvironment(simulator)
    private var qaSampler: RenderProgressAnimation?
    private var qaLabel: UILabel?
    private var qaPeak: CGFloat = 0
    private var qaRelease: CGFloat = 0
    private var qaTravel: CGFloat = 0
    private var qaLastX: CGFloat = 0
    private var qaSettleFrames = 0
    private var qaBlocked = 0
    private var qaProtectedBody = 0
    private var qaBlockedBar = 0
    private func sampleQA(phase: String? = nil) {
        guard let label = qaLabel else { return }
        let x = sourceCopy?.layer.presentation()?.affineTransform().tx ?? sourceCopy?.transform.tx ?? 0
        qaPeak = max(qaPeak, abs(x))
        if settling {
            qaTravel = max(qaTravel, abs(x - qaRelease))
            let endpoint = committed ? sign * width : 0
            if abs(x - qaRelease) > 1, abs(x - endpoint) > 1, abs(x - qaLastX) > 0.25 {
                qaSettleFrames += 1
                if let window, PageInteractionShield.blocksNewTouches(in: window) { qaBlocked += 1 }
                if let covers = settlingTouch?.coversDepartingBody, let window, let visual = visuals.first {
                    let outgoing = committed ? visual.source : visual.target
                    let strip = (outgoing.layer.presentation()?.frame ?? outgoing.frame).intersection(window.bounds)
                    if strip.width > 1, covers(CGPoint(x: strip.midX, y: window.bounds.midY)) {
                        qaProtectedBody += 1
                        if let footer = PageBodyViewports.fixedBottomBarFrame(in: window),
                           covers(CGPoint(x: strip.midX, y: footer.midY)) { qaBlockedBar += 1 }
                    }
                }
            }
        }
        qaLastX = x
        label.accessibilityValue = "phase=\(phase ?? (settling ? "settling" : "dragging"));peak=\(qaPeak);settleFrames=\(qaSettleFrames);settleTravel=\(qaTravel);blocked=\(qaBlocked);protectedBody=\(qaProtectedBody);blockedBar=\(qaBlockedBar);x=\(x);width=\(width);top=\(container?.frame.minY ?? 0);canvasTop=\(container.map { $0.convert($0.bounds, to: window).minY } ?? -1);canvasBottom=\(container.map { $0.convert($0.bounds, to: window).maxY } ?? -1);stages=\(visuals.count);windowHosted=\(container?.superview === window)"
        if let flightID, let value = label.accessibilityValue { label.accessibilityValue = value + ";flight=" + flightID.uuidString }
    }
    private func startQA(in window: UIWindow) {
        guard ProcessInfo.processInfo.arguments.contains("--qa-pager-touch-trace") else { return }
        qaPeak = 0; qaRelease = 0; qaTravel = 0; qaLastX = 0; qaSettleFrames = 0; qaBlocked = 0; qaProtectedBody = 0; qaBlockedBar = 0
        let label = qaLabel ?? UILabel(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        label.text = "timeline body motion"; label.alpha = 0.01; label.isAccessibilityElement = true
        label.accessibilityIdentifier = "timeline.page-motion.qa"
        label.isUserInteractionEnabled = false
        if label.superview !== window { window.addSubview(label) }
        qaLabel = label
        qaSampler = RenderProgressAnimation(duration: 30, update: { [weak self] _ in self?.sampleQA() }, completion: {})
    }
    #endif
    var isInteracting: Bool { flightID != nil }
    var activeDragID: UUID? { settling ? nil : flightID }

    func register(model: TimelineModel, followed: Bool, anchor: UIViewController) {
        entries[followed] = Entry(model: model, anchor: anchor)
    }

    func registerCanvas(_ view: UIView, followed: Bool) { canvases[followed] = WeakView(value: view) }
    func renderedCanvas(followed: Bool) -> UIView? { canvases[followed]?.value }
    func registerStage(_ view: UIView, followed: Bool) { stages[followed] = WeakView(value: view) }

    func prepareNeighbors(from followed: Bool, session: SiteSession, blockedTags: Set<String>) async {
        guard let model = entries[followed]?.model else { return }
        let identity = session.feedIdentity, filter = model.filter
        let generation = MediaCache.shared.repairGeneration
        if let active = preparationScope, active.from == followed, active.feedIdentity == identity,
           active.filter == filter, active.following == session.following, active.blockedTags == blockedTags, active.cacheGeneration == generation {
            return
        }
        let token = UUID()
        neighborWarmTasks.forEach { $0.cancel() }; neighborWarmTasks.removeAll(keepingCapacity: true)
        sourcePreloader.stop(); kindPreloader.stop()
        let defaults = UserDefaults.standard
        let wifi = defaults.object(forKey: "wifiVideoPrefetch") as? Bool ?? true
        let concurrency = defaults.object(forKey: MediaPrefetchConcurrency.defaultsKey) as? Int ?? MediaPrefetchConcurrency.defaultValue
        let sourceContext = identity + ":timeline-source:\(followed)"
        let kindContext = identity + ":timeline-kind:\(followed):\(filter.effectiveKind.rawValue)"
        let scope = PreparationScope(id: token, from: followed, feedIdentity: identity, filter: filter,
            following: session.following, blockedTags: blockedTags, cacheGeneration: generation, sourceContext: sourceContext, kindContext: kindContext)
        preparationScope = scope; preparedPreviews.removeAll(keepingCapacity: true)
        func handler(axis: String, context: String) -> (String, Int, PreparedCoverPreview) -> Void {
            { [weak self, weak session] deliveredContext, generation, preview in
                guard let self, let active = self.preparationScope, active.id == token,
                      active.from == followed, active.feedIdentity == identity, active.filter == filter,
                      let session, session.feedIdentity == identity, active.following == session.following,
                      active.cacheGeneration == generation, generation == MediaCache.shared.repairGeneration,
                      deliveredContext == context, preview.context == context,
                      preview.cacheGeneration == generation else { return }
                self.preparedPreviews[axis] = PreparedPreview(scopeID: token, from: followed, axis: axis,
                    context: context, cacheGeneration: generation, request: preview.request, image: preview.image)
                // A cache miss at touch-down may finish while the user is still dragging.
                if let waiting = self.waitingPreview, waiting.scope == token, waiting.axis == axis,
                   waiting.request == preview.request, self.flightID != nil {
                    self.visuals.forEach { $0.image.image = preview.image }
                    self.waitingPreview = nil
                }
            }
        }
        kindPreloader.onCoverReady = handler(axis: "kind", context: kindContext)
        sourcePreloader.onCoverReady = handler(axis: "source", context: sourceContext)
        let kindTask = Task { [weak self] in
            await model.warm(session: session, blockedTags: blockedTags, otherKind: true)
            guard let self, self.preparationScope?.id == token, !Task.isCancelled,
                  identity == session.feedIdentity, model.filter == filter,
                  generation == MediaCache.shared.repairGeneration else { return }
            self.kindPreloader.update(model.previewItem(otherKind: true, session: session).map { [$0] } ?? [],
                                      after: -1, count: 3, context: kindContext,
                                      wifiOnly: wifi, concurrency: concurrency, coverOnly: true)
        }
        neighborWarmTasks.append(kindTask)
        if let sourceModel = entries[!followed]?.model {
            let sourceTask = Task { [weak self] in
                await sourceModel.warm(session: session, blockedTags: blockedTags, otherKind: false)
                guard let self, self.preparationScope?.id == token, !Task.isCancelled,
                      identity == session.feedIdentity,
                      generation == MediaCache.shared.repairGeneration else { return }
                self.sourcePreloader.update(sourceModel.previewItem(otherKind: false, session: session).map { [$0] } ?? [],
                                            after: -1, count: 3, context: sourceContext,
                                            wifiOnly: wifi, concurrency: concurrency, coverOnly: true)
            }
            neighborWarmTasks.append(sourceTask)
        }
        await Task.yield()
    }

    @discardableResult
    func begin(from followed: Bool, target: TimelinePageTarget, translation: Double,
               session: SiteSession) -> Bool {
        guard flightID == nil, let canvas = canvases[followed]?.value, let window = canvas.window,
              window.windowScene?.activationState == .foregroundActive,
              let sourceStage = stages[followed]?.value, sourceStage.window === window else { return false }
        if case .source(let next) = target {
            guard stages[next]?.value?.window === window else { return false }
        }
        let hosts = [followed, !followed].compactMap { stages[$0]?.value }.filter { $0.window === window }
        guard !hosts.isEmpty else { return false }
        let id = UUID()
        let crop = canvas.convert(window.bounds, from: window).intersection(canvas.bounds)
        guard crop.width > 1, crop.height > 1 else { return false }
        var prepared: [Visual] = []
        // Each mounted lane has a stage below its fixed chrome. Both stages
        // share the same image and transforms, so changing the visible lane
        // cannot detach a flight or expose a stationary strip behind the bar.
        for host in hosts {
            guard let copy = canvas.resizableSnapshotView(from: crop, afterScreenUpdates: false, withCapInsets: .zero) else { return false }
            let frame = host.convert(window.bounds, from: window)
            let pane = UIView(frame: frame)
            pane.backgroundColor = .black; pane.clipsToBounds = true
            pane.isUserInteractionEnabled = false; pane.accessibilityElementsHidden = true
            let targetPane = UIView(frame: pane.bounds)
            targetPane.clipsToBounds = true
            let image = UIImageView(frame: pane.bounds)
            image.contentMode = .scaleAspectFit; image.clipsToBounds = true; image.backgroundColor = .black
            targetPane.addSubview(image)
            copy.frame = canvas.convert(crop, to: window).offsetBy(dx: -window.bounds.minX, dy: -window.bounds.minY)
            pane.addSubview(targetPane); pane.addSubview(copy)
            prepared.append(Visual(container: pane, source: copy, target: targetPane, image: image))
        }
        self.flightID = id; from = followed; self.target = target
        self.window = window; windowBounds = window.bounds; safeArea = window.safeAreaInsets
        sign = translation < 0 ? -1 : 1; width = window.bounds.width
        visuals = prepared
        committed = false; settling = false
        for (host, visual) in zip(hosts, prepared) { host.addSubview(visual.container) }
        let input = PageTransitionInput(token: id)
        interaction = input
        guard input.acquire(in: window, source: .timeline), flightID == id else { return false }
        #if DEBUG && targetEnvironment(simulator)
        startQA(in: window)
        #endif
        let item: MediaItem?
        let axis: String
        let context: String
        switch target {
        case .source(let other):
            item = entries[other]?.model?.previewItem(otherKind: false, session: session)
            axis = "source"; context = session.feedIdentity + ":timeline-source:\(followed)"
        case .kind:
            item = entries[followed]?.model?.previewItem(otherKind: true, session: session)
            axis = "kind"
            context = session.feedIdentity + ":timeline-kind:\(followed):\(entries[followed]?.model?.filter.effectiveKind.rawValue ?? "")"
        }
        if let item {
            if (session.account?.blurNsfw ?? true) && ((item.browsingLevel ?? 1) & 28 != 0) {
                for visual in visuals {
                    let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
                    blur.frame = visual.image.bounds; blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                    visual.image.addSubview(blur)
                }
            }
            if let source = item.mediaURL {
                let request = MediaPosterPolicy.coverRequest(source: source, declared: item.posterURL, isVideo: item.isVideo)
                let scope = preparationScope
                let slot = preparedPreviews[axis]
                let scopeMatches = if let scope {
                    scope.from == followed && scope.feedIdentity == session.feedIdentity && scope.following == session.following &&
                    scope.filter == entries[followed]?.model?.filter &&
                    (axis == "source" ? scope.sourceContext : scope.kindContext) == context &&
                    scope.cacheGeneration == MediaCache.shared.repairGeneration
                } else { false }
                let pixels: UIImage? = if scopeMatches, let scope, let slot,
                    scope.from == followed, scope.feedIdentity == session.feedIdentity,
                    scope.filter == entries[followed]?.model?.filter,
                    scope.cacheGeneration == MediaCache.shared.repairGeneration,
                    slot.scopeID == scope.id, slot.from == followed, slot.axis == axis,
                    slot.context == context, slot.cacheGeneration == scope.cacheGeneration,
                    slot.request == request { slot.image }
                    else { MediaCache.shared.preparedCoverMemory(request) }
                if pixels == nil, scopeMatches, let scope {
                    waitingPreview = (scope.id, axis, request)
                }
                visuals.forEach { $0.image.image = pixels }
            }
        }
        move(0)
        return true
    }

    func validateGeometry() {
        guard flightID != nil else { return }
        guard let window, window.bounds == windowBounds, window.safeAreaInsets == safeArea,
              window.windowScene?.activationState == .foregroundActive else { cancel(); return }
    }
    func move(_ translation: Double) {
        validateGeometry()
        guard flightID != nil, !settling else { return }
        let travel = min(width, max(0, CGFloat(translation) * sign)) * sign
        for visual in visuals {
            visual.source.transform = CGAffineTransform(translationX: travel, y: 0)
            visual.target.transform = CGAffineTransform(translationX: travel - sign * width, y: 0)
        }
    }

    func end(_ translation: Double, preserveRelease: Bool = false, forceCommit: Bool = false, commit: () -> Void) {
        guard let id = flightID, !settling else { return }
        validateGeometry()
        if !preserveRelease { move(translation) }
        guard flightID == id else { return }
        let accepts = forceCommit || CGFloat(translation) * sign >= ScreenEdgeGesture.commitDistance
        #if DEBUG && targetEnvironment(simulator)
        qaRelease = sourceCopy?.layer.presentation()?.affineTransform().tx ?? sourceCopy?.transform.tx ?? 0
        qaLastX = qaRelease
        #endif
        committed = accepts; settling = true
        if accepts { withoutPageAnimation(commit) }
        guard flightID == id else { return }
        // A lost render or animator callback must not leave the window blocked.
        // Selection has already been decided and remains with the timeline.
        settlementDeadline = Task { [weak self] in
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("--qa-hold-timeline-reveal") {
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
            }
            #endif
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            guard let self, self.flightID == id else { return }
            self.cancel(phase: accepts ? "completed" : "cancelled", reason: "settlement-timeout")
        }
        // Commit selection without resetting the release position, then settle.
        boundary = RenderFrameBoundary { [weak self] in
            guard let self, self.flightID == id else { return }
            self.boundary = nil
            // Once selection has been rendered, only the visual copies are moving.
            // A new touch lands on the live page and retires the copies immediately.
            self.interaction?.release(id)
            self.interaction = nil
            if let window = self.window {
                let observer = PageReturnTouchObserver(frame: window.bounds)
                // Hit testing precedes gesture observation. Protect just the
                // outgoing pixels so a tap there cannot activate another work.
                let lane: Bool?
                if self.committed, case .source(let next) = self.target { lane = next }
                else { lane = self.from }
                if let lane, let anchor = self.entries[lane]?.anchor,
                   let owner = PageViewportGeometry.owner(of: anchor),
                   let viewport = PageBodyViewports.geometry(containing: owner),
                   let root = viewport.owner.viewIfLoaded {
                    let reading = root.convert(viewport.rect, to: window)
                    observer.coversDepartingBody = { [weak self] point in
                        guard let self, self.flightID == id, reading.contains(point),
                              let visual = self.visuals.first else { return false }
                        let outgoing = self.committed ? visual.source : visual.target
                        let frame = outgoing.layer.presentation()?.frame ?? outgoing.frame
                        return frame.contains(point)
                    }
                }
                observer.onNewTouch = { [weak self] in
                    guard let self, self.flightID == id else { return }
                    self.finishVisualsForNewInput()
                }
                self.settlingTouch = observer
                observer.install(in: window)
            }
            let animator = UIViewPropertyAnimator(duration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.26,
                controlPoint1: CGPoint(x: 0.22, y: 0.8), controlPoint2: CGPoint(x: 0.32, y: 1)) {
                    let end = accepts ? self.sign * self.width : 0
                    for visual in self.visuals {
                        visual.source.transform = CGAffineTransform(translationX: end, y: 0)
                        visual.target.transform = CGAffineTransform(translationX: end - self.sign * self.width, y: 0)
                    }
                }
            self.animator = animator
            animator.addCompletion { [weak self] _ in
                guard let self, self.flightID == id else { return }
                self.boundary = RenderFrameBoundary { [weak self] in
                    guard let self, self.flightID == id else { return }
                    self.boundary = nil
                    guard accepts, !UIAccessibility.isReduceMotionEnabled else {
                        self.cancel(phase: accepts ? "completed" : "cancelled"); return
                    }
                    #if DEBUG && targetEnvironment(simulator)
                    if ProcessInfo.processInfo.arguments.contains("--qa-hold-timeline-reveal") {
                        self.qaSampler?.cancel()
                        self.sampleQA(phase: "awaiting-reveal")
                        return
                    }
                    #endif
                    // A poster is not a decoded video frame. Hand the body to
                    // the now-settled live deck with a short, fixed-position blend.
                    let reveal = UIViewPropertyAnimator(duration: 0.12, curve: .easeInOut) { self.visuals.forEach { $0.container.alpha = 0 } }
                    self.animator = reveal
                    reveal.addCompletion { [weak self] _ in
                        #if DEBUG && targetEnvironment(simulator)
                        if ProcessInfo.processInfo.arguments.contains("--qa-drop-timeline-settlement") { return }
                        #endif
                        if self?.flightID == id { self?.cancel(phase: "completed") }
                    }
                    reveal.startAnimation()
                }
            }
            animator.startAnimation()
        }
    }

    func recoverLostDrag(id: UUID) {
        guard activeDragID == id else { return }
        NavigationDiagnostics.mark(.touchTrackingRecovered, owner: .timeline)
        cancel(phase: "cancelled", reason: "timeline-touch-ended-without-terminal")
    }

    private func finishVisualsForNewInput() {
        guard settling, interaction == nil else { return }
        cancel(phase: committed ? "completed" : "cancelled", reason: "new-input")
    }

    func select(from followed: Bool, target: TimelinePageTarget, session: SiteSession, commit: () -> Void) {
        finishVisualsForNewInput()
        guard !isInteracting else { return }
        let direction: Double
        switch target {
        case .source(let following): direction = following ? 1 : -1
        case .kind(let kind): direction = kind == .video ? -1 : 1
        }
        guard begin(from: followed, target: target, translation: direction, session: session) else { commit(); return }
        end(0, forceCommit: true, commit: commit)
    }

    func sourceHidden(_ followed: Bool) {
        if preparationScope?.from == followed {
            neighborWarmTasks.forEach { $0.cancel() }; neighborWarmTasks.removeAll(keepingCapacity: true)
            preparationScope = nil; preparedPreviews.removeAll(keepingCapacity: true)
            sourcePreloader.stop(); kindPreloader.stop()
        }
        if from == followed && !committed { cancel() }
    }
    private func cancel(phase: String, reason: String) {
        #if DEBUG && targetEnvironment(simulator)
        sampleQA(phase: phase)
        if let qaLabel, let value = qaLabel.accessibilityValue { qaLabel.accessibilityValue = value + ";reason=" + reason }
        qaSampler?.cancel(); qaSampler = nil
        #endif
        let token = flightID
        flightID = nil
        waitingPreview = nil
        settlingTouch?.remove(); settlingTouch = nil
        settlementDeadline?.cancel(); settlementDeadline = nil
        boundary?.cancel(); boundary = nil
        animator?.stopAnimation(true); animator = nil
        visuals.forEach { $0.container.removeFromSuperview() }; visuals.removeAll()
        from = nil; target = nil; window = nil
        if let token { interaction?.release(token) }
        interaction = nil
        settling = false; committed = false
    }
    func cancel(phase: String = "cancelled") { cancel(phase: phase, reason: "finished") }
    func stop() {
        neighborWarmTasks.forEach { $0.cancel() }; neighborWarmTasks.removeAll(keepingCapacity: true)
        preparationScope = nil; preparedPreviews.removeAll(keepingCapacity: true)
        cancel(); sourcePreloader.stop(); kindPreloader.stop()
        #if DEBUG && targetEnvironment(simulator)
        qaLabel?.removeFromSuperview(); qaLabel = nil
        #endif
    }
}

private final class TimelineMotionProbe: UIViewController {
    weak var motion: TimelinePageMotion?
    override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); motion?.validateGeometry() }
}
private struct TimelinePageAnchor: UIViewControllerRepresentable {
    let motion: TimelinePageMotion
    let model: TimelineModel
    let followed: Bool
    func makeUIViewController(context: Context) -> TimelineMotionProbe {
        let controller = TimelineMotionProbe(); controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        return controller
    }
    func updateUIViewController(_ controller: TimelineMotionProbe, context: Context) {
        controller.motion = motion
        motion.register(model: model, followed: followed, anchor: controller)
    }
}
extension EnvironmentValues { @Entry var timelinePageMotion: TimelinePageMotion? = nil }
extension View {
    func timelinePageAnchor(_ motion: TimelinePageMotion?, model: TimelineModel, followed: Bool) -> some View {
        background { if let motion { TimelinePageAnchor(motion: motion, model: model, followed: followed).allowsHitTesting(false).accessibilityHidden(true) } }
    }
}


/// Lives inside the lane, above media and below header/feedback chrome.
struct TimelineMotionStage: UIViewRepresentable {
    let motion: TimelinePageMotion
    let followed: Bool
    func makeUIView(context: Context) -> UIView {
        let view = UIView(); view.backgroundColor = .clear; view.isUserInteractionEnabled = false
        motion.registerStage(view, followed: followed)
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { motion.registerStage(view, followed: followed) }
}
