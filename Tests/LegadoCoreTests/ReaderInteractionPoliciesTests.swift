import Foundation
import Testing
import LegadoCore

struct ReaderInteractionPoliciesTests {
    @Test func comicPreferencesUseStableRawValues() throws {
        #expect(ComicReadingMode.preferenceKey == "comicReadingMode")
        #expect(ComicReadingMode.allCases.map(\.title) == ["条漫滚动", "左右翻页", "日漫（从右到左）"])
        for (raw, mode) in ComicReadingMode.allCases.enumerated() {
            #expect(mode.id == raw)
            #expect(ComicReadingMode(rawPreference: raw) == mode)
            let encoded = try JSONEncoder().encode(mode)
            #expect(encoded == Data(String(raw).utf8))
            let decoded = try JSONDecoder().decode(ComicReadingMode.self, from: encoded)
            #expect(decoded == mode)
        }
        #expect(ComicReadingMode(rawPreference: -1) == .vertical)
        #expect(ComicReadingMode(rawPreference: 3) == .vertical)
    }

    @Test func comicTapAndSwipeDirections() {
        let directions = [-1, 0, 1]
        let leftToRight = ComicReadingMode.leftToRight
        let rightToLeft = ComicReadingMode.rightToLeft
        #expect(directions.map(leftToRight.horizontalStep(forVisualDirection:)) == [-1, 0, 1])
        #expect(directions.map(rightToLeft.horizontalStep(forVisualDirection:)) == [1, 0, -1])
        #expect(directions.map(leftToRight.horizontalStep(forSwipeDirection:)) == [1, 0, -1])
        #expect(directions.map(rightToLeft.horizontalStep(forSwipeDirection:)) == [-1, 0, 1])
        #expect(directions.map(ComicReadingMode.vertical.horizontalStep(forVisualDirection:)) == [0, 0, 0])
    }

    @Test func onlyHorizontalArrowsAndDPadFollowMangaDirection() {
        let previous: Set<HardwarePagingKey> = [
            .upArrow, .leftArrow, .pageUp, .gamepadUp, .gamepadLeft, .gamepadLeftShoulder, .gamepadButtonB
        ]
        let next: Set<HardwarePagingKey> = [
            .downArrow, .rightArrow, .pageDown, .space, .enter, .gamepadDown, .gamepadRight,
            .gamepadRightShoulder, .gamepadButtonA
        ]
        let horizontal: Set<HardwarePagingKey> = [.leftArrow, .rightArrow, .gamepadLeft, .gamepadRight]
        #expect(previous.union(next) == Set(HardwarePagingKey.allCases))
        for key in HardwarePagingKey.allCases {
            let direction = previous.contains(key) ? -1 : 1
            let mangaDirection = horizontal.contains(key) ? -direction : direction
            #expect(HardwarePagingMapper.direction(for: key) == direction)
            #expect(HardwarePagingMapper.direction(for: key, reversedHorizontal: true) == mangaDirection)
        }
    }

    @Test func comicEdgeTurnTriggersOnlyAfterPullingPastBoundary() {
        func direction(_ offset: CGFloat, content: CGFloat = 2000, bounds: CGFloat = 700,
                       top: CGFloat = 0, bottom: CGFloat = 0) -> Int? {
            ComicEdgeTurnPolicy.direction(offsetY: offset, contentHeight: content, boundsHeight: bounds,
                                          topInset: top, bottomInset: bottom)
        }
        // 在章节内部或刚到达边界时不切章。
        #expect(direction(0) == nil)
        #expect(direction(800) == nil)
        #expect(direction(1300) == nil)
        #expect(direction(1300 + ComicEdgeTurnPolicy.pullDistance - 1) == nil)
        #expect(direction(-1) == nil)
        #expect(direction(-(ComicEdgeTurnPolicy.pullDistance - 1)) == nil)
        // 越过底部继续上滑进入下一章，越过顶部继续下滑进入上一章。
        #expect(direction(1300 + ComicEdgeTurnPolicy.pullDistance) == 1)
        #expect(direction(1300 + ComicEdgeTurnPolicy.pullDistance + 60) == 1)
        #expect(direction(-ComicEdgeTurnPolicy.pullDistance) == -1)
        #expect(direction(-ComicEdgeTurnPolicy.pullDistance - 60) == -1)
        // 内容不足一屏时边界重合，两个方向仍可分别触发。
        #expect(direction(0, content: 200, bounds: 700) == nil)
        #expect(direction(ComicEdgeTurnPolicy.pullDistance, content: 200, bounds: 700) == 1)
        #expect(direction(-ComicEdgeTurnPolicy.pullDistance, content: 200, bounds: 700) == -1)
        // 按实际内边距计算可滚动边界。
        #expect(direction(1300 + 50 + ComicEdgeTurnPolicy.pullDistance, top: 20, bottom: 50) == 1)
        #expect(direction(1300 + 50 + ComicEdgeTurnPolicy.pullDistance - 1, top: 20, bottom: 50) == nil)
        #expect(direction(-20 - ComicEdgeTurnPolicy.pullDistance, top: 20, bottom: 50) == -1)
        #expect(direction(-20 - ComicEdgeTurnPolicy.pullDistance + 1, top: 20, bottom: 50) == nil)
        // 未完成布局（高度为 0）时不触发。
        #expect(direction(100, bounds: 0) == nil)
    }

    @Test func throttleRejectsBurstsUntilTheOriginalDeadline() {
        var throttle = HardwarePagingThrottle()
        let accepted = [1.0, 1.0, 1.17, 1.18, 1.19, 2.0].map { throttle.shouldAccept(at: $0) }
        #expect(accepted == [true, false, false, true, false, true])
    }

    @Test func throttleRecoversFromClockRollbackAndInvalidTimestamps() {
        var throttle = HardwarePagingThrottle(minimumInterval: 0.5)
        let accepted = [90.0, 2.0, .nan, .infinity, 2.4, 2.5].map { throttle.shouldAccept(at: $0) }
        #expect(accepted == [true, true, false, false, false, true])
    }
}
