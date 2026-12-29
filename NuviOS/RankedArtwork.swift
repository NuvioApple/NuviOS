import CoreText
import SwiftUI

/// What a ranked row draws on its artwork: the position as a slab of Liquid
/// Glass, and the title's facts along the foot.
///
/// Sized from the card it is given, so portrait and landscape cards share it.
struct RankedArtworkOverlay: View {
    let item: MetaItem
    let rank: Int
    let size: CGSize
    let isLandscape: Bool
    /// False where the poster has them drawn into it already.
    let showsFacts: Bool

    /// The facts' type size, which everything along the foot follows.
    private var unit: CGFloat {
        max(isLandscape ? size.height * 0.062 : size.width * 0.048, 9)
    }

    private var numeralHeight: CGFloat { size.height * (isLandscape ? 0.48 : 0.28) }
    private var numeralTop: CGFloat { size.height * (isLandscape ? 0.16 : 0.10) }
    private var inset: CGFloat { size.width * (isLandscape ? 0.045 : 0.06) }

    private var genre: String {
        if let first = item.genres.first?.trimmed, !first.isEmpty { return first }
        return item.type.lowercased() == "series" ? "Series" : "Movie"
    }

    private var year: String? {
        guard let info = item.releaseInfo?.trimmed, info.count >= 4 else { return nil }
        return String(info.prefix(4))
    }

    private var rating: String? {
        guard let value = item.imdbRating?.trimmed, !value.isEmpty else { return nil }
        return value
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if showsFacts {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.55),
                        .init(color: .black.opacity(isLandscape ? 0.45 : 0.8), location: 0.84),
                        .init(color: .black.opacity(isLandscape ? 0.75 : 0.92), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .clipShape(RoundedRectangle(cornerRadius: Phone.posterRadius, style: .continuous))

                facts
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay(alignment: .topLeading) {
            GlassNumeral(number: rank, height: numeralHeight)
                .padding(.leading, inset)
                .padding(.top, numeralTop)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var facts: some View {
        HStack(alignment: .bottom, spacing: unit * 0.6) {
            VStack(alignment: .leading, spacing: unit * 0.12) {
                Text(genre.uppercased())
                if let year { Text(year) }
                if let rating {
                    HStack(spacing: unit * 0.25) {
                        Image(systemName: "star.fill")
                            .font(.system(size: unit * 0.85))
                            .foregroundStyle(.yellow)
                        Text(rating)
                    }
                }
            }
            .font(.system(size: unit, weight: .bold))
            .lineLimit(1)
            .minimumScaleFactor(0.7)

            Spacer(minLength: 0)

            Text(item.name.uppercased())
                .font(.system(size: unit * (isLandscape ? 1.45 : 1.15), weight: .heavy))
                .multilineTextAlignment(.trailing)
                .lineLimit(isLandscape ? 2 : 3)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: size.width * (isLandscape ? 0.62 : 0.52), alignment: .trailing)
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.6), radius: 3, y: 1)
        .padding(.horizontal, inset)
        .padding(.bottom, inset * 0.8)
    }
}

/// A number cut out of Liquid Glass: the artwork bends through the figure
/// itself, rather than through a panel behind it.
struct GlassNumeral: View {
    let number: Int
    let height: CGFloat

    var body: some View {
        let shape = NumeralShape(text: "\(number)")
        Color.clear
            .frame(width: height * shape.aspect, height: height)
            .glassEffect(.clear, in: shape)
            // The lit bevel, which keeps the figure readable where the
            // artwork behind it is flat and there is nothing to refract.
            .overlay {
                shape.stroke(
                    LinearGradient(
                        colors: [.white.opacity(0.85), .white.opacity(0.2), .white.opacity(0.5)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: max(height * 0.012, 0.75)
                )
            }
            .shadow(color: .black.opacity(0.3), radius: height * 0.05, y: height * 0.02)
    }
}

/// The outline of a number in the system's heavy face, scaled to fill its rect.
struct NumeralShape: Shape {
    private let outline: Path
    private let bounds: CGRect

    /// Width over height.
    var aspect: CGFloat { bounds.height > 0 ? bounds.width / bounds.height : 0 }

    init(text: String) {
        outline = Self.outline(of: text)
        bounds = outline.boundingRect
    }

    func path(in rect: CGRect) -> Path {
        guard bounds.width > 0, bounds.height > 0 else { return Path() }
        // Core Text draws upwards from the baseline, so the figure is flipped.
        let transform = CGAffineTransform(translationX: rect.minX, y: rect.maxY)
            .scaledBy(x: rect.width / bounds.width, y: -rect.height / bounds.height)
            .translatedBy(x: -bounds.minX, y: -bounds.minY)
        return outline.applying(transform)
    }

    private static func outline(of text: String) -> Path {
        let base = CTFontCreateUIFontForLanguage(.system, 200, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, 200, nil)
        let traits = [kCTFontWeightTrait: 0.56] as CFDictionary
        let descriptor = CTFontDescriptorCreateWithAttributes(
            [kCTFontTraitsAttribute: traits] as CFDictionary
        )
        let font = CTFontCreateCopyWithAttributes(base, 200, nil, descriptor)

        var characters = Array(text.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        CTFontGetGlyphsForCharacters(font, &characters, &glyphs, characters.count)
        var advances = [CGSize](repeating: .zero, count: glyphs.count)
        CTFontGetAdvancesForGlyphs(font, .horizontal, &glyphs, &advances, glyphs.count)

        let path = CGMutablePath()
        var x: CGFloat = 0
        for (glyph, advance) in zip(glyphs, advances) {
            if let figure = CTFontCreatePathForGlyph(font, glyph, nil) {
                path.addPath(figure, transform: CGAffineTransform(translationX: x, y: 0))
            }
            x += advance.width
        }
        // The face draws some figures as overlapping strokes; merged, so the
        // bevel follows the outside only.
        return Path(path.normalized(using: .winding))
    }
}
