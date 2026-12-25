//
//  TimelineScrubberView.swift
//  iSynoPhotosMessages
//

import SwiftUI

/// Vertical month/year scrubber rail displayed on the trailing edge in expanded mode.
/// Fires `onSelectBucket` only when dragging ends to avoid flooding the NAS during fast scrubs.
struct TimelineScrubberView: View {
    let buckets: [SynologyTimelineBucket]
    let activeBucketID: String?
    let onSelectBucket: (SynologyTimelineBucket) -> Void

    @State private var isDragging = false
    @State private var dragFraction: CGFloat = 0
    @State private var hoveredBucket: SynologyTimelineBucket?

    private var yearTicks: [(year: Int, fraction: CGFloat)] {
        guard !buckets.isEmpty else { return [] }
        var seen = Set<Int>()
        var ticks: [(year: Int, fraction: CGFloat)] = []
        let maxIndex = max(buckets.count - 1, 1)

        for (index, bucket) in buckets.enumerated() where seen.insert(bucket.year).inserted {
            ticks.append((year: bucket.year, fraction: CGFloat(index) / CGFloat(maxIndex)))
        }

        // Thin out labels if the library spans many years so text never overlaps.
        let maxVisibleLabels = 10
        guard ticks.count > maxVisibleLabels else { return ticks }
        let step = max(1, Int(ceil(Double(ticks.count) / Double(maxVisibleLabels))))
        return ticks.enumerated().compactMap { offset, tick in
            if offset == 0 || offset == ticks.count - 1 || offset % step == 0 {
                return tick
            }
            return nil
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let height = max(geometry.size.height - 24, 1)
            let topInset: CGFloat = 12

            ZStack(alignment: .topTrailing) {
                // Rail track + year labels
                ZStack(alignment: .topTrailing) {
                    Capsule()
                        .fill(.ultraThinMaterial)
                        .frame(width: 28)
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.secondary.opacity(0.2), lineWidth: 0.5)
                        )

                    ForEach(yearTicks, id: \.year) { tick in
                        let y = topInset + tick.fraction * height
                        Text(String(tick.year % 100, radix: 10).leftPadded(to: 2, with: "0"))
                            .font(.system(size: 9, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 28)
                            .position(x: 14, y: y)
                    }

                    if let activeIndex = activeIndex {
                        let fraction = CGFloat(activeIndex) / CGFloat(max(buckets.count - 1, 1))
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 6, height: 6)
                            .position(x: 3, y: topInset + fraction * height)
                    }

                    if isDragging {
                        Capsule()
                            .fill(Color.accentColor)
                            .frame(width: 4, height: 22)
                            .position(x: 2, y: topInset + dragFraction * height)
                    }
                }
                .frame(width: 28, height: geometry.size.height)
                .contentShape(Rectangle().inset(by: -8))
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let raw = (value.location.y - topInset) / height
                            let clamped = min(max(raw, 0), 1)
                            isDragging = true
                            dragFraction = clamped
                            hoveredBucket = bucket(for: clamped)
                        }
                        .onEnded { value in
                            let raw = (value.location.y - topInset) / height
                            let clamped = min(max(raw, 0), 1)
                            let target = bucket(for: clamped)
                            isDragging = false
                            hoveredBucket = nil
                            if let target {
                                onSelectBucket(target)
                            }
                        }
                )

                // Floating month/year bubble while dragging
                if isDragging, let hoveredBucket {
                    HStack(spacing: 6) {
                        Text(hoveredBucket.shortLabel)
                            .font(.subheadline.weight(.semibold))
                            .monospacedDigit()
                        Text("\(hoveredBucket.itemCount)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                    .position(
                        x: geometry.size.width - 96,
                        y: min(max(topInset + dragFraction * height, 24), geometry.size.height - 24)
                    )
                    .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        }
        .sensoryFeedback(.selection, trigger: hoveredBucket?.id)
    }

    private var activeIndex: Int? {
        guard let activeBucketID else { return nil }
        return buckets.firstIndex(where: { $0.id == activeBucketID })
    }

    private func bucket(for fraction: CGFloat) -> SynologyTimelineBucket? {
        guard !buckets.isEmpty else { return nil }
        let index = Int(round(fraction * CGFloat(buckets.count - 1)))
        let safeIndex = min(max(index, 0), buckets.count - 1)
        return buckets[safeIndex]
    }
}

private extension String {
    func leftPadded(to length: Int, with character: Character) -> String {
        guard count < length else { return self }
        return String(repeating: character, count: length - count) + self
    }
}
