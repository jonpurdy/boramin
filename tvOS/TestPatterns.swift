import SwiftUI

private enum TestPattern: String, CaseIterable, Identifiable {
    case gray50 = "50% Gray"
    case starfield005 = "Starfield 0.05%"
    case starfield0005 = "Starfield 0.005%"
    case rgbStarfield = "Starfield 0.005% · RGB + White"
    case accentStarfield = "Starfield 0.005% · White with Colored Accents"

    var id: Self { self }

    @ViewBuilder var display: some View {
        switch self {
        case .gray50:
            Color(.sRGB, red: 0.5, green: 0.5, blue: 0.5, opacity: 1)
        case .starfield005:
            StarfieldPattern(pixelsPerStar: 2_000)
        case .starfield0005:
            StarfieldPattern(pixelsPerStar: 20_000)
        case .rgbStarfield:
            StarfieldPattern(pixelsPerStar: 20_000, palette: .rgbAndWhite)
        case .accentStarfield:
            StarfieldPattern(pixelsPerStar: 20_000, palette: .whiteWithAccents)
        }
    }
}

struct TestPatternList: View {
    @State private var selectedPattern: TestPattern?

    var body: some View {
        List {
            Text("Test Patterns")
                .font(.title3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            ForEach(TestPattern.allCases) { pattern in
                Button(pattern.rawValue) {
                    selectedPattern = pattern
                }
            }
        }
        .fullScreenCover(item: $selectedPattern) { pattern in
            pattern.display
                .ignoresSafeArea()
                .accessibilityLabel(pattern.rawValue)
                .focusable()
                .focusEffectDisabled()
                .onExitCommand { selectedPattern = nil }
                .accessibilityAction(.escape) { selectedPattern = nil }
        }
    }
}

private struct StarfieldPattern: View {
    let pixelsPerStar: Int
    var palette: StarfieldPalette = .white

    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?

    var body: some View {
        GeometryReader { geometry in
            let pixelSize = CGSize(width: (geometry.size.width * displayScale).rounded(),
                                   height: (geometry.size.height * displayScale).rounded())
            Color.black.overlay {
                if let image {
                    Image(decorative: image, scale: displayScale)
                        .resizable()
                        .interpolation(.none)
                }
            }
            .task(id: pixelSize) {
                image = nil
                guard pixelSize.width > 0, pixelSize.height > 0 else { return }
                let width = Int(pixelSize.width)
                let height = Int(pixelSize.height)
                let clock = ContinuousClock()
                var field = StarfieldPixels(width: width, height: height, pixelsPerStar: pixelsPerStar,
                                            palette: palette)
                do {
                    while !Task.isCancelled {
                        let frameStart = clock.now
                        image = field.makeImage()
                        try await Task.sleep(for: .milliseconds(125))
                        if frameStart.duration(to: clock.now) > .milliseconds(250) {
                            // Insert a black frame when updates fall behind.
                            image = nil
                            try await Task.sleep(for: .milliseconds(125))
                            field = StarfieldPixels(width: width, height: height, pixelsPerStar: pixelsPerStar,
                                                   palette: palette)
                        } else {
                            field.twinkle()
                        }
                    }
                } catch {
                    return
                }
            }
        }
    }
}

private enum StarfieldPalette {
    case white, rgbAndWhite, whiteWithAccents

    var bytesPerPixel: Int { self == .white ? 1 : 4 }

    func lightPixel(in bytes: UnsafeMutableRawBufferPointer, at offset: Int) {
        let color: (UInt8, UInt8, UInt8)
        switch self {
        case .white:
            bytes[offset] = 255
            return
        case .rgbAndWhite:
            let colors: [(UInt8, UInt8, UInt8)] = [
                (255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 255),
            ]
            color = colors[Int.random(in: 0..<colors.count)]
        case .whiteWithAccents:
            color = switch Int.random(in: 0..<10) {
            case 0: (255, 185, 96)
            case 1: (128, 180, 255)
            case 2: (255, 112, 112)
            default: (255, 255, 255)
            }
        }
        let (red, green, blue) = color
        bytes[offset] = red
        bytes[offset + 1] = green
        bytes[offset + 2] = blue
        // Core Graphics skips the fourth byte. Use it to track occupied pixels.
        bytes[offset + 3] = 255
    }
}

private struct StarfieldPixels {
    let width: Int
    let height: Int
    private let palette: StarfieldPalette
    private var pixels: Data
    private var stars: [Int] = []
    private var nextStar = 0

    init(width: Int, height: Int, pixelsPerStar: Int, palette: StarfieldPalette) {
        self.width = width
        self.height = height
        self.palette = palette
        let pixelCount = width * height
        let starCount = pixelCount / pixelsPerStar
        let stride = palette.bytesPerPixel
        pixels = Data(count: pixelCount * stride)
        stars.reserveCapacity(starCount)
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for _ in 0..<starCount {
                let index = Self.randomDarkPixel(in: bytes, stride: stride)
                palette.lightPixel(in: bytes, at: index)
                stars.append(index)
            }
        }
    }

    mutating func twinkle() {
        guard !stars.isEmpty else { return }
        // Replace every star within 50 updates, including partial batches.
        let changeCount = (stars.count + 49) / 50
        var retiringStars: [Int] = []
        retiringStars.reserveCapacity(changeCount)
        let stride = palette.bytesPerPixel
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for _ in 0..<changeCount {
                let replacement = Self.randomDarkPixel(in: bytes, stride: stride)
                retiringStars.append(stars[nextStar])
                palette.lightPixel(in: bytes, at: replacement)
                stars[nextStar] = replacement
                nextStar = (nextStar + 1) % stars.count
            }
            // Keep retiring pixels occupied until every replacement has been picked.
            for index in retiringStars {
                for offset in index..<(index + stride) {
                    bytes[offset] = 0
                }
            }
        }
    }

    func makeImage() -> CGImage? {
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        let stride = palette.bytesPerPixel
        let isGrayscale = palette == .white
        let colorSpace = isGrayscale ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
        let alphaInfo: CGImageAlphaInfo = isGrayscale ? .none : .noneSkipLast
        let bitmapInfo = CGBitmapInfo(rawValue: alphaInfo.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: stride * 8,
                       bytesPerRow: width * stride, space: colorSpace,
                       bitmapInfo: isGrayscale ? bitmapInfo : bitmapInfo.union(.byteOrder32Big),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    private static func randomDarkPixel(in bytes: UnsafeMutableRawBufferPointer, stride: Int) -> Int {
        let pixelRange = 0..<(bytes.count / stride)
        var index = Int.random(in: pixelRange) * stride
        while bytes[index + stride - 1] != 0 {
            index = Int.random(in: pixelRange) * stride
        }
        return index
    }
}
