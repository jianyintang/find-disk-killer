import SwiftUI

/// One content tree across wide/narrow layouts preserves disclosure state and
/// avoids measuring two copies of the resource tree in ViewThatFits.
struct StorageCompositionLayout: Layout {
    static let wideMinimumWidth: CGFloat = 760
    private let managementWidth: CGFloat = 300
    private let wideSpacing: CGFloat = 28
    private let stackedSpacing: CGFloat = 24

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 3 else { return .zero }
        let width = proposal.width ?? Self.wideMinimumWidth
        if width >= Self.wideMinimumWidth {
            let left = subviews[0].sizeThatFits(.init(width: width - managementWidth - wideSpacing, height: nil))
            let right = subviews[2].sizeThatFits(.init(width: managementWidth, height: nil))
            return CGSize(width: width, height: max(left.height, right.height))
        }
        let left = subviews[0].sizeThatFits(.init(width: width, height: nil))
        let right = subviews[2].sizeThatFits(.init(width: width, height: nil))
        return CGSize(width: width, height: left.height + stackedSpacing * 2 + 1 + right.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        if bounds.width >= Self.wideMinimumWidth {
            let leftWidth = bounds.width - managementWidth - wideSpacing
            subviews[0].place(at: bounds.origin, anchor: .topLeading,
                              proposal: .init(width: leftWidth, height: nil))
            // The wide layout has a gutter; hide the narrow separator there.
            subviews[1].place(at: CGPoint(x: bounds.minX + leftWidth, y: bounds.minY),
                              anchor: .topLeading, proposal: .init(width: 0, height: 0))
            subviews[2].place(at: CGPoint(x: bounds.maxX - managementWidth, y: bounds.minY),
                              anchor: .topLeading, proposal: .init(width: managementWidth, height: nil))
        } else {
            let left = subviews[0].sizeThatFits(.init(width: bounds.width, height: nil))
            subviews[0].place(at: bounds.origin, anchor: .topLeading,
                              proposal: .init(width: bounds.width, height: nil))
            subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + left.height + stackedSpacing),
                              anchor: .topLeading, proposal: .init(width: bounds.width, height: 1))
            subviews[2].place(at: CGPoint(x: bounds.minX, y: bounds.minY + left.height + stackedSpacing * 2 + 1),
                              anchor: .topLeading, proposal: .init(width: bounds.width, height: nil))
        }
    }
}
