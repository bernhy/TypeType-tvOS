import SwiftUI
import UIKit

/// Open only on explicit request. Native tvOS focus owns left/right and
/// confirmation here; SiriRemotePlayerInput remains absent until it closes.
struct TVSabrChapterBrowser: View {
    let chapters: [TVVideoChapter]
    let initialID: Int64
    @Binding var highlightedID: Int64
    @FocusState private var focusedID: Int64?
    let activeID: Int64?
    let origin: URL
    let storyboards: [TVSeekStoryboard]
    let seekPages: [URL: UIImage]
    let onSelect: (TVVideoChapter) -> Void
    let onBack: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("player.chapters").font(.title3.bold())
                Spacer()
                let index = TVChapterTimeline.index(in: chapters, at: highlightedID) ?? 0
                Text(TVL10n.formatted("player.chapterIndex", index + 1, chapters.count))
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.8))
                    .monospacedDigit()
            }
            .padding(.horizontal, 80)
            ScrollViewReader { scroll in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 32) {
                        ForEach(chapters) { chapter in
                            Button {
                                onSelect(chapter)
                            } label: {
                                let frame = TVSeekStoryboard.frame(in: storyboards,
                                    at: chapter.startMs, origin: origin)
                                TVSabrChapterCard(chapter: chapter,
                                    active: activeID == chapter.id,
                                    origin: origin, storyboard: frame,
                                    seekPage: frame.flatMap { seekPages[$0.url] })
                            }
                            .buttonStyle(TVRailButtonStyle())
                            .focusEffectDisabled(true)
                            .focused($focusedID, equals: chapter.id)
                            .id(chapter.id)
                            .zIndex(highlightedID == chapter.id ? 1 : 0)
                            .accessibilityLabel(Text(chapter.title))
                            .accessibilityValue(Text(TTTheme.time(Int(chapter.startMs / 1_000))))
                            .accessibilityIdentifier("player-chapter-\(chapter.id)")
                        }
                    }
                    .padding(.horizontal, 80)
                    .padding(.vertical, 16)
                }
                .scrollClipDisabled()
                .scrollIndicators(.hidden)
                .frame(height: 360)
                .defaultFocus($focusedID, initialID, priority: .userInitiated)
                .task(id: initialID) {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        scroll.scrollTo(initialID, anchor: .center)
                    }
                    // Materialize a far-away chapter before requesting focus.
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    focusedID = initialID
                }
            }
            .focusSection()
        }
        .padding(.vertical, 18)
        .foregroundStyle(.white)
        .background {
            LinearGradient(colors: [.black.opacity(0.12), .black.opacity(0.88)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(.container, edges: .horizontal)
        }
        .onChange(of: focusedID) { _, next in
            // A fast move can briefly leave the lazy rail without a focused button.
            if let next { highlightedID = next }
        }
        .onExitCommand(perform: onBack)
        .accessibilityIdentifier("player-chapter-browser")
    }
}

private struct TVSabrChapterCard: View {
    let chapter: TVVideoChapter
    let active: Bool
    let origin: URL
    let storyboard: TVSeekStoryboard.Frame?
    let seekPage: UIImage?
    @Environment(\.isFocused) private var isFocused
    private let width: CGFloat = 396

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TVChapterArtwork(primary: TVChapterTimeline.previewURL(chapter.previewUrl, origin: origin),
                             storyboard: storyboard, seekPage: seekPage, origin: origin)
                .frame(width: width, height: width * 9 / 16)
                .overlay(alignment: .topLeading) {
                    if active {
                        Image(systemName: "play.fill")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(TTTheme.accent)
                            .padding(9)
                            .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 7))
                            .padding(9)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 4) {
                Text(TTTheme.time(Int(chapter.startMs / 1_000)))
                    .font(.system(size: 18, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.72))
                Text(chapter.title)
                    .font(.system(size: 21, weight: .semibold))
                    .lineLimit(2, reservesSpace: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .shadow(color: .black.opacity(0.95), radius: 2, y: 1)
            .background(.white.opacity(isFocused ? 0.14 : 0.05),
                        in: RoundedRectangle(cornerRadius: 12))
        }
        .frame(width: width)
        .foregroundStyle(.white)
        // Lift the image and both captions together. A second scale on the
        // artwork alone would push it beyond the card's focus bounds.
        .modifier(TVFocusedCardGlint())
        .shadow(color: isFocused ? .black.opacity(0.75) : .clear, radius: 16, y: 7)
        .modifier(TVFocusedTileDepth())
    }
}
