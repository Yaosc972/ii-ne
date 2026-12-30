import CoreGraphics

/// 把"抓到的帧"变成"拼好的长图"：估偏移 → 交给拼接器。
///
/// 每帧以首帧为原点定位。回滚到已覆盖的区间时只更新锚点，越过两端才拼入新内容。
public final class ScrollCaptureEngine {
    /// 一个已知位置的参考帧。
    private struct Anchor {
        let frame: CGImage
        /// 视口相对首帧的偏移，向下为正。
        let position: CGFloat
    }

    /// 锚点最多留几个：太多会让搜索变慢，太少抗不住快速滚动。
    private static let maximumAnchors = 4

    private let stitcher: ScrollStitcher
    private let estimator: any ScrollOffsetEstimating
    private let minimumConfidence: Float
    private var anchors: [Anchor] = []
    private var upperPosition: CGFloat = 0
    private var lowerPosition: CGFloat = 0

    /// 输出图以左下为原点时，首帧上的标注应向上平移的像素数。
    public var firstFrameOriginYPx: CGFloat {
        lowerPosition - CGFloat(trimmedBottom ? stickyBottomPx : 0)
    }

    /// 最近一次成功估计，仅供实机排查取证。
    public private(set) var lastEstimate: ScrollOffsetEstimate?
    /// 连续配准失败的帧数。上层据此提示"滚动太快"，但不会因此中断会话。
    public private(set) var consecutiveMisses = 0
    /// 固定头/固定尾的条带高度：它是页面属性，不是单帧属性。
    /// 首帧裁定边界后固定切片位置，避免后续帧的空白行改变拼接坐标。
    public private(set) var stickyTopPx = 0
    public private(set) var stickyBottomPx = 0
    /// 首帧里的固定条带只在拼第一帧之前裁掉一次；之后再裁就会切到真实内容。
    private var trimmedTop = false
    private var trimmedBottom = false

    public init(
        stitcher: ScrollStitcher = ScrollStitcher(),
        estimator: any ScrollOffsetEstimating = ScrollOffsetEstimator(),
        minimumConfidence: Float = 0.3
    ) {
        self.stitcher = stitcher
        self.estimator = estimator
        self.minimumConfidence = minimumConfidence
    }

    public var image: CGImage? { stitcher.image }
    public var frameCount: Int { stitcher.frameCount }
    public var pixelSize: CGSize { stitcher.pixelSize }

    public func preview(maxDimension: Int) -> CGImage? {
        stitcher.preview(maxDimension: maxDimension)
    }

    @discardableResult
    public func start(first: CGImage) -> ScrollStitchState {
        anchors = [Anchor(frame: first, position: 0)]
        upperPosition = 0
        lowerPosition = 0
        consecutiveMisses = 0
        lastEstimate = nil
        stickyTopPx = 0
        stickyBottomPx = 0
        trimmedTop = false
        trimmedBottom = false
        return stitcher.start(first: first)
    }

    @discardableResult
    public func consume(frame: CGImage, isFinal: Bool = false) -> ScrollStitchState? {
        guard !anchors.isEmpty else { return start(first: frame) }
        guard let match = matchAnchor(for: frame) else {
            consecutiveMisses += 1
            lastEstimate = nil
            return nil
        }
        consecutiveMisses = 0
        lastEstimate = match.estimate

        updateStickyBands(from: match.estimate, frameHeight: frame.height)
        applyPendingTrims()
        let position = match.anchor.position + match.estimate.offsetPx
        let covered = min(lowerPosition, max(upperPosition, position))
        let extensionPx = position - covered
        let smallMotion = abs(extensionPx) <= stitcher.deadZonePx
        if smallMotion && !(isFinal && confirmsSmallMotion(frame, from: covered, offset: extensionPx)) {
            appendAnchor(frame, position: position)
            return ScrollStitchState(
                frameCount: stitcher.frameCount,
                changed: false,
                reachedLimit: stitcher.isAtLimit
            )
        }

        let previousHeight = stitcher.pixelSize.height
        let state = stitcher.ingest(
            frame: frame,
            offsetPx: extensionPx,
            stickyBottomPx: stickyBottomPx,
            stickyTopPx: stickyTopPx,
            overlapInsetPx: match.estimate.overlapInsetPx,
            confirmedSmallMotion: smallMotion
        )
        if state?.changed == true {
            let added = stitcher.pixelSize.height - previousHeight
            if extensionPx > 0 { lowerPosition += added } else { upperPosition -= added }
            anchors = [Anchor(frame: frame, position: position)]
        } else {
            appendAnchor(frame, position: position)
        }
        return state
    }

    /// 结束时对照已拼接边界帧，避免将静止或弱匹配的噪声当成最后几行。
    private func confirmsSmallMotion(_ frame: CGImage, from edge: CGFloat, offset: CGFloat) -> Bool {
        guard offset != 0, let anchor = anchors.first(where: { $0.position == edge }),
              let estimate = estimator.estimate(current: frame, previous: anchor.frame) else { return false }
        return estimate.offsetPx == offset && estimate.confidence >= max(0.9, minimumConfidence)
    }

    /// 从最近的锚点往回找：最近的先用常规窗口（快、严格），失败再放宽；
    /// 更老的锚点直接用宽窗口，因为跳过的帧越多位移越大。
    private func matchAnchor(
        for frame: CGImage
    ) -> (anchor: Anchor, estimate: ScrollOffsetEstimate)? {
        var found: (Anchor, ScrollOffsetEstimate)?
        for (index, anchor) in anchors.enumerated().reversed() {
            let isNewest = index == anchors.count - 1
            var estimate = isNewest ? estimator.estimate(current: frame, previous: anchor.frame) : nil
            if estimate == nil {
                estimate = estimator.estimateForReconnect(current: frame, previous: anchor.frame)
            }
            guard let estimate, estimate.confidence >= minimumConfidence else { continue }
            found = (anchor, estimate)
            break
        }
        return found.map { (anchor: $0.0, estimate: $0.1) }
    }

    /// 首帧本身就带着固定条带（会话标题栏、输入框）。不裁掉的话，
    /// 之后往顶部前插的内容会把它挤到长图中间——实机就是这样把标题栏拼进去的。
    /// 只在长图还是首帧时裁一次。
    private func applyPendingTrims() {
        guard stitcher.frameCount == 1 else { return }
        if !trimmedTop, stickyTopPx > 0, stitcher.trimTop(stickyTopPx) {
            trimmedTop = true
        }
        if !trimmedBottom, stickyBottomPx > 0, stitcher.trimBottom(stickyBottomPx) {
            trimmedBottom = true
        }
    }

    /// 只采信「画面确实动过」的观测，并且排除顶到上限的无效值（那是"整帧没动"的表现）。
    private func updateStickyBands(from estimate: ScrollOffsetEstimate, frameHeight: Int) {
        guard stitcher.frameCount == 1, abs(estimate.offsetPx) > stitcher.deadZonePx else { return }
        let plausibleMaximum = frameHeight / 4
        if estimate.stickyTopPx > stickyTopPx, estimate.stickyTopPx <= plausibleMaximum {
            stickyTopPx = estimate.stickyTopPx
        }
        if estimate.stickyBottomPx > stickyBottomPx, estimate.stickyBottomPx <= plausibleMaximum {
            stickyBottomPx = estimate.stickyBottomPx
        }
    }

    private func appendAnchor(_ frame: CGImage, position: CGFloat) {
        anchors.removeAll { $0.position == position }
        anchors.append(Anchor(frame: frame, position: position))
        if anchors.count > Self.maximumAnchors {
            anchors.removeFirst(anchors.count - Self.maximumAnchors)
        }
    }
}
