import CoreGraphics

public struct ScrollOffsetEstimate {
    /// 正数表示内容向下滚动（新内容从底部出现），与 ScrollStitcher 的约定一致。
    public let offsetPx: CGFloat
    public let confidence: Float
    /// 视口底部「固定不动」的条带高度（像素）：聊天输入框、播放条这类不随内容滚动的元素。
    /// 拼接时必须从追加条带里剔除，否则每帧都会把同一条固定 UI 拼进长图。
    public let stickyBottomPx: Int
    /// 视口顶部「固定不动」的条带高度：标题栏、工具栏。向上滚动前插时同样要剔除。
    public let stickyTopPx: Int
    /// 已对齐的重叠区域内，可从新帧重取的旧边缘行数。
    public let overlapInsetPx: Int

    public init(
        offsetPx: CGFloat,
        confidence: Float,
        stickyBottomPx: Int = 0,
        stickyTopPx: Int = 0,
        overlapInsetPx: Int = 0
    ) {
        self.offsetPx = offsetPx
        self.confidence = confidence
        self.stickyBottomPx = stickyBottomPx
        self.stickyTopPx = stickyTopPx
        self.overlapInsetPx = overlapInsetPx
    }
}

public protocol ScrollOffsetEstimating {
    func estimate(current: CGImage, previous: CGImage) -> ScrollOffsetEstimate?
    /// 断链重建用的大窗口估计：允许更大的位移，宁可用一次大范围搜索把长图接回去。
    /// 默认实现等同常规估计，测试替身不必关心这个区别。
    func estimateForReconnect(current: CGImage, previous: CGImage) -> ScrollOffsetEstimate?
}

public extension ScrollOffsetEstimating {
    func estimateForReconnect(current: CGImage, previous: CGImage) -> ScrollOffsetEstimate? {
        estimate(current: current, previous: previous)
    }
}

/// 滚动位移估计：行剖面互相关 + 分块一致性校验。
///
/// 为什么不用 Vision 配准：真实页面（深色底 + 正文文字）上 VNTranslationalImageRegistration
/// 频繁给出错误位移并附带 conf=1.0——同一组帧实测它报 -970，而画面真实位移是 -584；
/// 横带投票因此条条矛盾、整帧被丢弃，长图不再增长。改成纯 CPU 的行剖面搜索是确定性的，
/// 实测 1984×1488 帧约 10ms，比 Vision 更快也更稳。
///
/// 步骤：
/// 1. 两帧各自降采样成「24 列 × 原高」的灰度行剖面；
/// 2. 在 ±(1-最小重叠比例) 高度范围内逐一试位移，取平均绝对差最小的整数位移；
/// 3. 用 1/2 降采样的分块比较做一致性校验（容差 ±2 源像素，跳过固定不动的块）；
/// 4. 顺带测出底部固定条带高度，供拼接器剔除固定 UI。
public struct ScrollOffsetEstimator: ScrollOffsetEstimating {
    private let profileColumns = 24
    /// 两帧至少要保留的重叠比例。位移接近整帧时重叠区太小，任何位移都能凑出低代价，
    /// 实测会挑出 -1286 / +1293 这种极端值，所以常规路径限制在 60% 位移内；
    /// 断链后重建同步时才放宽到 85%，宁可用一次大窗口把长图接回去。
    private let minimumOverlapFraction: CGFloat
    /// 绝对代价上限（0-255），只用来兜底排除完全无关的画面。
    ///
    /// 不能用一个固定的严格阈值：同样是「正确匹配」，深色正文页面实测代价 0.04~0.24，
    /// 而浅色 + 水印的聊天页面实测是 3.0~6.6。固定 2.0 会把后者全部判成失败
    /// （实机日志：24 帧里有正确位移的帧全被丢弃），固定 24 又会把错误位移放进来。
    /// 真正的判据是**相对基线**：正确位移的代价必须显著低于全部候选位移的中位数。
    private let maximumMeanCost: CGFloat = 24
    /// 低于中位数的这个比例才认。实测正确位移约为中位数的 0.1~0.3。
    private let relativeCostRatio: CGFloat = 0.35
    /// 代价低到这个绝对值以下时直接判静止，不参与相对比较。
    private let staticCostThreshold: CGFloat = 0.5
    /// 代价最小的前若干个候选逐个做分块校验，通过即采用。
    private let maximumCandidateAttempts = 12

    /// 校验用降采样倍数。取 4 曾把「位移不是 4 的整数倍」的合法帧误判为不匹配（相位错位），
    /// 取 2 时 ±1 个降采样像素已能覆盖取整误差。
    private let validationDownsampleScale = 2
    private let validationTileSize = 8
    private let tileMatchDifferenceThreshold: CGFloat = 12
    private let minimumTileActivityRange = 8
    private let minimumActiveTileCount = 3
    private let matchingTileFractionThreshold: CGFloat = 0.30
    /// 判定「固定条带」时允许的同位置灰度差。
    private let stickyRowTolerance: CGFloat = 2.5
    /// 固定条带里允许出现的不连续行数。
    /// 顶部边框、悬停高亮、未读红点常常让紧贴边缘的那几行对不上；
    /// 一旦从第 0 行起就严格连续判断，整条固定条带都会被判成 0，于是它被反复拼进长图。
    private let maximumStickyGap = 4

    public init(minimumOverlapFraction: CGFloat = 0.40) {
        self.minimumOverlapFraction = minimumOverlapFraction
    }

    public func estimate(current: CGImage, previous: CGImage) -> ScrollOffsetEstimate? {
        estimate(current: current, previous: previous, overlapFraction: minimumOverlapFraction)
    }

    public func estimateForReconnect(current: CGImage, previous: CGImage) -> ScrollOffsetEstimate? {
        estimate(current: current, previous: previous, overlapFraction: 0.15)
    }

    private func estimate(
        current: CGImage,
        previous: CGImage,
        overlapFraction: CGFloat
    ) -> ScrollOffsetEstimate? {
        guard current.width == previous.width,
              current.height == previous.height,
              current.width > 0,
              current.height > 1 else { return nil }

        guard let currentProfile = rowProfile(current),
              let previousProfile = rowProfile(previous) else { return nil }

        let height = current.height
        let maximumShift = Int(CGFloat(height) * (1 - overlapFraction))
        guard maximumShift > 1 else { return nil }

        // 同位置几乎不变的行属于固定 UI（标题栏、输入框），不参与位移代价：
        // 参与的话会把真实位移的代价抬高到阈值之外（实测固定标题栏+滚动正文时曾直接判 nil）。
        let movingRows = movingRowMask(
            current: currentProfile, previous: previousProfile,
            columns: profileColumns, height: height
        )
        // 参与比较的行数下限：重叠区太小时任何位移都能凑出低代价，必须排除。
        let minimumComparedRows = max(8, height / 10)
        let sticky = stickyHeight(currentProfile, previousProfile, height: height, fromTop: false)
        let stickyTop = stickyHeight(currentProfile, previousProfile, height: height, fromTop: true)
        let stationary = fullScan(
            current: currentProfile, previous: previousProfile,
            columns: profileColumns, height: height, shifts: [0],
            rows: movingRows, minimumComparedRows: minimumComparedRows
        ).first
        if let stationary, stationary.cost < staticCostThreshold {
            return ScrollOffsetEstimate(
                offsetPx: 0, confidence: 1, stickyBottomPx: sticky, stickyTopPx: stickyTop
            )
        }
        var candidates = shiftCandidates(
            current: currentProfile, previous: previousProfile,
            columns: profileColumns, height: height, maximumShift: maximumShift,
            rows: movingRows, minimumComparedRows: minimumComparedRows
        )
        guard !candidates.isEmpty else { return nil }
        let comparison = downsampled(current: current, previous: previous)

        // 代价升序；代价同档（量化到 0.05）时优先更小位移，避免并列时选中极端值。
        candidates.sort { left, right in
            let leftBucket = Int((left.cost / 0.05).rounded())
            let rightBucket = Int((right.cost / 0.05).rounded())
            if leftBucket != rightBucket { return leftBucket < rightBucket }
            return abs(left.shift) < abs(right.shift)
        }

        // 相对基线：正确位移的代价必须显著低于全部候选的中位数。
        let costs = candidates.map { $0.cost }.sorted()
        let medianCost = costs[costs.count / 2]
        let acceptThreshold = min(maximumMeanCost, max(staticCostThreshold, medianCost * relativeCostRatio))

        for candidate in candidates.prefix(maximumCandidateAttempts) {
            guard candidate.cost <= acceptThreshold else { break }
            guard matches(comparison, offsetPx: CGFloat(candidate.shift), sourceHeight: height) else {
                continue
            }
            return ScrollOffsetEstimate(
                offsetPx: CGFloat(candidate.shift),
                confidence: Float(max(0, 1 - candidate.cost / maximumMeanCost)),
                stickyBottomPx: sticky,
                stickyTopPx: stickyTop,
                overlapInsetPx: overlapInset(currentProfile, previousProfile, shift: candidate.shift,
                                             top: stickyTop, bottom: height - sticky)
            )
        }
        return nil
    }

    // MARK: - 行剖面

    /// 把图像降采样成 columns 列灰度的行剖面，返回 height × columns 的扁平数组。
    private func rowProfile(_ image: CGImage) -> [Float]? {
        let columns = profileColumns
        let height = image.height
        guard let context = CGContext(
            data: nil,
            width: columns,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: columns * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: columns, height: height))
        guard let base = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var profile = [Float](repeating: 0, count: height * columns)
        for y in 0..<height {
            let rowBase = y * columns * 4
            let outBase = y * columns
            for column in 0..<columns {
                let index = rowBase + column * 4
                profile[outBase + column] = Float(base[index]) * 0.299
                    + Float(base[index + 1]) * 0.587
                    + Float(base[index + 2]) * 0.114
            }
        }
        return profile
    }

    /// 逐行标记「是否参与位移估计」。整帧都判成静止时退回全帧（画面确实没动）。
    private func movingRowMask(
        current: [Float],
        previous: [Float],
        columns: Int,
        height: Int
    ) -> [Bool] {
        var mask = [Bool](repeating: false, count: height)
        var movingCount = 0
        for y in 0..<height {
            let rowBase = y * columns
            var rowDifference: Float = 0
            for column in 0..<columns {
                rowDifference += abs(current[rowBase + column] - previous[rowBase + column])
            }
            let moving = CGFloat(rowDifference) / CGFloat(columns) > stickyRowTolerance
            mask[y] = moving
            if moving { movingCount += 1 }
        }
        guard movingCount >= max(8, height / 20) else {
            return [Bool](repeating: true, count: height)
        }
        return mask
    }

    /// 全区间位移搜索。
    ///
    /// 曾经试过「行 4:1 抽稀粗搜 + 细化」，但抽稀后的剖面在深色正文画面上几乎失去结构，
    /// 粗搜排名不可靠，反而把真实位移挡在细化窗口之外（实测 8 对真实帧全部返回 nil）。
    /// 实测全分辨率全区间扫描在 2364×1318 帧上只有约 10ms，没有必要为它牺牲正确性。
    private func shiftCandidates(
        current: [Float],
        previous: [Float],
        columns: Int,
        height: Int,
        maximumShift: Int,
        rows movingRows: [Bool],
        minimumComparedRows: Int
    ) -> [(shift: Int, cost: CGFloat)] {
        var shifts: [Int] = []
        shifts.reserveCapacity(2 * maximumShift + 1)
        for shift in -maximumShift...maximumShift {
            shifts.append(shift)
        }
        return fullScan(
            current: current, previous: previous, columns: columns, height: height,
            shifts: shifts, rows: movingRows, minimumComparedRows: minimumComparedRows
        )
    }

    /// 对给定位移集合计算平均灰度差；参与比较的行数不足者丢弃。
    private func fullScan(
        current: [Float],
        previous: [Float],
        columns: Int,
        height: Int,
        shifts: [Int],
        rows movingRows: [Bool],
        minimumComparedRows: Int
    ) -> [(shift: Int, cost: CGFloat)] {
        var results: [(shift: Int, cost: CGFloat)] = []
        results.reserveCapacity(shifts.count)
        for shift in shifts {
            let start = max(0, -shift)
            let end = min(height, height - shift)
            guard end - start > 4 else { continue }
            var total: CGFloat = 0
            var compared = 0
            // 隔行取样：位移精度不受影响，计算量减半。
            var y = start
            while y < end {
                if movingRows[y] {
                    let currentRow = y * columns
                    let previousRow = (y + shift) * columns
                    var rowTotal: Float = 0
                    for column in 0..<columns {
                        rowTotal += abs(current[currentRow + column] - previous[previousRow + column])
                    }
                    total += CGFloat(rowTotal) / CGFloat(columns)
                    compared += 1
                }
                y += 2
            }
            guard compared >= minimumComparedRows else { continue }
            results.append((shift, total / CGFloat(compared)))
        }
        return results
    }

    /// 避开视口两端的渐隐区。在重叠区中间选上下两行最吻合、垂直变化最小的位置。
    private func overlapInset(_ current: [Float], _ previous: [Float], shift: Int,
                              top: Int, bottom: Int) -> Int {
        let start = top + max(0, -shift)
        let end = bottom - max(0, shift)
        let overlap = end - start
        guard shift != 0, overlap >= 8 else { return 0 }
        let margin = min(128, overlap / 3)
        let limit = min(192, overlap / 2)
        var best = margin
        var bestScore = Float.infinity
        for inset in margin...limit {
            let row = shift > 0 ? end - inset : start + inset
            let a = row * profileColumns
            let b = (row + shift) * profileColumns
            var score: Float = 0
            for column in 0..<profileColumns {
                let u = a + column, v = b + column
                score += abs(current[u] - previous[v]) + abs(current[u - profileColumns] - previous[v - profileColumns])
                score += abs(current[u] - current[u - profileColumns])
            }
            if score < bestScore { best = inset; bestScore = score }
            if score == 0 { break }
        }
        return best
    }

    /// 单色留白和半透明渐隐也会在同一位置相近。只有稳定的图文特征才支持裁掉首尾。
    private func stickyHeight(_ current: [Float], _ previous: [Float], height: Int, fromTop: Bool) -> Int {
        guard height > 32 else { return 0 }
        let limit = height / 3
        var lastMatch = 0
        var gap = 0
        var matchedRun = 0
        var longestRun = 0
        var detailedRows = 0
        for distance in 0..<limit {
            let y = fromTop ? distance : height - 1 - distance
            let difference = rowDifference(current, previous, row: y, columns: profileColumns)
            if difference <= stickyRowTolerance {
                gap = 0
                matchedRun += 1
                longestRun = max(longestRun, matchedRun)
                lastMatch = distance + 1
                if difference <= 0.75 {
                    let start = y * profileColumns
                    let row = current[start..<(start + profileColumns)]
                    let adjacent = (fromTop ? y + 1 : y - 1) * profileColumns
                    let contrast = (row.max() ?? 0) - (row.min() ?? 0)
                    if contrast >= 12 || abs(current[start] - current[adjacent]) >= 12 {
                        detailedRows += 1
                    }
                }
            } else {
                matchedRun = 0
                gap += 1
                if gap > maximumStickyGap { break }
            }
        }
        return longestRun > maximumStickyGap && detailedRows >= 3 ? lastMatch : 0
    }

    private func rowDifference(
        _ current: [Float],
        _ previous: [Float],
        row: Int,
        columns: Int
    ) -> CGFloat {
        let rowBase = row * columns
        var total: Float = 0
        for column in 0..<columns {
            total += abs(current[rowBase + column] - previous[rowBase + column])
        }
        return CGFloat(total) / CGFloat(columns)
    }

    // MARK: - 分块一致性校验

    private struct Downsampled {
        let current: [UInt8]
        let previous: [UInt8]
        let width: Int
        let height: Int
    }

    private func matches(_ downsample: Downsampled?, offsetPx: CGFloat, sourceHeight: Int) -> Bool {
        guard let downsample else { return false }
        let scale = CGFloat(sourceHeight) / CGFloat(downsample.height)
        let shift = (offsetPx / scale).rounded()
        // 降采样取整会带来 ±1 降采样像素（≈ ±2 源像素）误差，三个候选都要试。
        for candidate in [shift, shift - 1, shift + 1] {
            if matches(downsample, shift: Int(candidate)) { return true }
        }
        return false
    }

    private func downsampled(current: CGImage, previous: CGImage) -> Downsampled? {
        let width = max(1, current.width / validationDownsampleScale)
        let height = max(1, current.height / validationDownsampleScale)
        guard let currentPixels = grayPixels(current, width: width, height: height),
              let previousPixels = grayPixels(previous, width: width, height: height) else { return nil }
        return Downsampled(current: currentPixels, previous: previousPixels, width: width, height: height)
    }

    private func grayPixels(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let base = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        return Array(UnsafeBufferPointer(start: base, count: width * height))
    }

    private func matches(_ downsample: Downsampled, shift: Int) -> Bool {
        let width = downsample.width
        let height = downsample.height
        let startRow = max(0, -shift)
        let endRow = min(height, height - shift)
        guard endRow - startRow >= validationTileSize else { return false }

        var activeTiles = 0
        var matchedTiles = 0
        var row = startRow
        while row + validationTileSize <= endRow {
            var column = 0
            while column + validationTileSize <= width {
                var difference = 0
                var samples = 0
                var minimum = 255
                var maximum = 0
                var staticDifference = 0
                for tileRow in row..<(row + validationTileSize) {
                    let currentBase = tileRow * width
                    let previousBase = (tileRow + shift) * width
                    for tileColumn in column..<(column + validationTileSize) {
                        let currentValue = Int(downsample.current[currentBase + tileColumn])
                        let previousValue = Int(downsample.previous[previousBase + tileColumn])
                        difference += abs(currentValue - previousValue)
                        samples += 1
                        minimum = min(minimum, currentValue)
                        maximum = max(maximum, currentValue)
                        staticDifference += abs(
                            currentValue - Int(downsample.previous[currentBase + tileColumn])
                        )
                    }
                }
                // 固定 UI 的块（同位置不动）不参与统计，避免整块拉低匹配率。
                let isStatic = CGFloat(staticDifference) / CGFloat(max(samples, 1)) <= 2
                if maximum - minimum >= minimumTileActivityRange && !isStatic {
                    activeTiles += 1
                    if CGFloat(difference) / CGFloat(max(samples, 1)) <= tileMatchDifferenceThreshold {
                        matchedTiles += 1
                    }
                }
                column += validationTileSize
            }
            row += validationTileSize
        }

        guard activeTiles >= minimumActiveTileCount else { return false }
        return CGFloat(matchedTiles) / CGFloat(activeTiles) >= matchingTileFractionThreshold
    }
}
