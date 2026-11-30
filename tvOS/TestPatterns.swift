import SwiftUI

private enum TestPattern: String, CaseIterable, Identifiable {
    case gray50 = "50% Gray"
    case rgbStarfield = "Starfield 0.005% · RGB + White"
    case variableAccentStarfield = "Starfield 0.005% · White with Colored Accents · Variable Brightness"

    var id: Self { self }

    @ViewBuilder var display: some View {
        switch self {
        case .gray50:
            Color(.sRGB, red: 0.5, green: 0.5, blue: 0.5, opacity: 1)
        case .rgbStarfield:
            StarfieldPattern(pixelsPerStar: 20_000, palette: .rgbAndWhite, brightness: 100...100)
        case .variableAccentStarfield:
            StarfieldPattern(pixelsPerStar: 20_000, palette: .whiteWithAccents, brightness: 30...100)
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
            NavigationLink("Starfield Custom") {
                CustomStarfieldSettings()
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

private struct CustomStarfieldSettings: View {
    @State private var pixelsPerStar = 2_000
    @State private var palette = StarfieldPalette.white
    @State private var minimumBrightness = 30
    @State private var maximumBrightness = 100
    @State private var updateMilliseconds = 125
    @State private var showingPattern = false

    private var pattern: some View {
        StarfieldPattern(pixelsPerStar: pixelsPerStar, palette: palette,
                         brightness: minimumBrightness...maximumBrightness,
                         updateMilliseconds: updateMilliseconds)
    }

    var body: some View {
        HStack(spacing: 48) {
            List {
                Text("Starfield Custom")
                    .font(.title3)
                    .accessibilityAddTraits(.isHeader)
                Button("Start") { showingPattern = true }
                Picker("Density", selection: $pixelsPerStar) {
                    Text("0.005%").tag(20_000)
                    Text("0.01%").tag(10_000)
                    Text("0.05%").tag(2_000)
                    Text("0.1%").tag(1_000)
                }
                Picker("Color Palette", selection: $palette) {
                    ForEach(StarfieldPalette.allCases, id: \.self) { palette in
                        Text(palette.rawValue).tag(palette)
                    }
                }
                Picker("Minimum Brightness", selection: $minimumBrightness) {
                    ForEach(Array(stride(from: 10, through: maximumBrightness, by: 10)), id: \.self) { value in
                        Text("\(value)%").tag(value)
                    }
                }
                Picker("Maximum Brightness", selection: $maximumBrightness) {
                    ForEach(Array(stride(from: minimumBrightness, through: 100, by: 10)), id: \.self) { value in
                        Text("\(value)%").tag(value)
                    }
                }
                Picker("Twinkle Speed", selection: $updateMilliseconds) {
                    Text("Slow").tag(250)
                    Text("Normal").tag(125)
                    Text("Fast").tag(63)
                }
            }
            .listStyle(.plain)
            .pickerStyle(.navigationLink)

            VStack(alignment: .leading) {
                Text("Preview")
                    .font(.headline)
                Group {
                    if showingPattern {
                        Color.black
                    } else {
                        pattern
                    }
                }
                .aspectRatio(16.0 / 9, contentMode: .fit)
                .clipped()
                .accessibilityHidden(true)
            }
            .containerRelativeFrame(.horizontal) { width, _ in width * 0.42 }
        }
        .padding(.horizontal, 48)
        .fullScreenCover(isPresented: $showingPattern) {
            pattern
                .ignoresSafeArea()
                .accessibilityLabel("Starfield Custom")
                .focusable()
                .focusEffectDisabled()
                .onExitCommand { showingPattern = false }
                .accessibilityAction(.escape) { showingPattern = false }
        }
    }
}

private struct StarfieldPattern: View {
    let pixelsPerStar: Int
    var palette: StarfieldPalette = .white
    let brightness: ClosedRange<Int>
    var updateMilliseconds = 125

    private struct RenderConfiguration: Equatable {
        let pixelSize: CGSize
        let pixelsPerStar: Int
        let palette: StarfieldPalette
        let brightness: ClosedRange<Int>
        let updateMilliseconds: Int
    }

    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?

    var body: some View {
        GeometryReader { geometry in
            let pixelSize = CGSize(width: (geometry.size.width * displayScale).rounded(),
                                   height: (geometry.size.height * displayScale).rounded())
            let configuration = RenderConfiguration(pixelSize: pixelSize, pixelsPerStar: pixelsPerStar,
                                                    palette: palette, brightness: brightness,
                                                    updateMilliseconds: updateMilliseconds)
            Color.black.overlay {
                if let image {
                    Image(decorative: image, scale: displayScale)
                        .resizable()
                        .interpolation(.none)
                }
            }
            .task(id: configuration) {
                guard !Task.isCancelled else { return }
                image = nil
                guard pixelSize.width > 0, pixelSize.height > 0 else { return }
                let width = Int(pixelSize.width)
                let height = Int(pixelSize.height)
                let clock = ContinuousClock()
                let frameInterval = Duration.milliseconds(updateMilliseconds)
                var field = StarfieldPixels(width: width, height: height, pixelsPerStar: pixelsPerStar,
                                            palette: palette, brightness: brightness)
                do {
                    while !Task.isCancelled && !field.isFinished {
                        let frameStart = clock.now
                        image = field.makeImage()
                        try await Task.sleep(for: frameInterval)
                        if field.positions.shouldShuffle {
                            image = nil
                            try await field.positions.shuffleRemaining()
                            field.twinkle(replaceAll: true)
                        } else if frameStart.duration(to: clock.now) > frameInterval * 2 {
                            // Insert a black frame when updates fall behind.
                            image = nil
                            try await Task.sleep(for: frameInterval)
                            field.twinkle(replaceAll: true)
                        } else {
                            field.twinkle()
                        }
                    }
                    if !Task.isCancelled { image = nil }
                } catch {
                    return
                }
            }
        }
    }
}

private enum StarfieldPalette: String, CaseIterable {
    case white = "White"
    case rgbAndWhite = "RGB + White"
    case whiteWithAccents = "White with Colored Accents"

    var bytesPerPixel: Int { self == .white ? 1 : 4 }

    func lightPixel(in bytes: UnsafeMutableRawBufferPointer, at offset: Int, brightness: ClosedRange<Int>) {
        let intensity = Double.random(in: Double(brightness.lowerBound)...Double(brightness.upperBound)) / 100
        let color: (UInt8, UInt8, UInt8)
        switch self {
        case .white:
            bytes[offset] = UInt8((255 * intensity).rounded())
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
        bytes[offset] = UInt8((Double(red) * intensity).rounded())
        bytes[offset + 1] = UInt8((Double(green) * intensity).rounded())
        bytes[offset + 2] = UInt8((Double(blue) * intensity).rounded())
    }
}

private struct StarfieldPositions {
    private let pixelCount: Int
    private var used: [UInt64]
    private var usedCount = 0
    private var remaining: ArraySlice<UInt32>?

    init(pixelCount: Int) {
        self.pixelCount = pixelCount
        used = Array(repeating: 0, count: (pixelCount + 63) / 64)
    }

    var shouldShuffle: Bool { remaining == nil && usedCount >= (pixelCount + 1) / 2 }
    var isExhausted: Bool { remaining?.isEmpty == true }

    mutating func next() -> Int? {
        if remaining != nil {
            return remaining?.popFirst().map(Int.init)
        }

        while true {
            let position = Int.random(in: 0..<pixelCount)
            let word = position / 64
            let mask = UInt64(1) << (position % 64)
            if used[word] & mask == 0 {
                used[word] |= mask
                usedCount += 1
                return position
            }
        }
    }

    mutating func shuffleRemaining() async throws {
        let pixelCount = self.pixelCount
        let used = self.used
        let capacity = pixelCount - usedCount
        let shuffle = Task.detached(priority: .userInitiated) {
            var positions: [UInt32] = []
            positions.reserveCapacity(capacity)
            for (word, bits) in used.enumerated() {
                if word.isMultiple(of: 1024) {
                    try Task.checkCancellation()
                }
                var available = ~bits
                while available != 0 {
                    let position = word * 64 + available.trailingZeroBitCount
                    guard position < pixelCount else { break }
                    positions.append(UInt32(position))
                    available &= available - 1
                }
            }
            try Task.checkCancellation()
            positions.shuffle()
            return positions
        }
        let positions = try await withTaskCancellationHandler {
            try await shuffle.value
        } onCancel: {
            shuffle.cancel()
        }
        try Task.checkCancellation()
        remaining = positions[...]
        self.used = []
    }
}

private struct StarfieldPixels {
    let width: Int
    let height: Int
    private let palette: StarfieldPalette
    private let brightness: ClosedRange<Int>
    private var pixels: Data
    var positions: StarfieldPositions
    private var stars: [Int?] = []
    private var nextStar = 0

    var isFinished: Bool {
        stars.isEmpty || (positions.isExhausted && stars.allSatisfy { $0 == nil })
    }

    init(width: Int, height: Int, pixelsPerStar: Int,
         palette: StarfieldPalette, brightness: ClosedRange<Int>) {
        self.width = width
        self.height = height
        self.palette = palette
        self.brightness = brightness
        let pixelCount = width * height
        let starCount = pixelCount / pixelsPerStar
        let stride = palette.bytesPerPixel
        pixels = Data(count: pixelCount * stride)
        positions = StarfieldPositions(pixelCount: pixelCount)
        stars.reserveCapacity(starCount)
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for _ in 0..<starCount {
                guard let position = positions.next() else { break }
                let index = position * stride
                stars.append(index)
                palette.lightPixel(in: bytes, at: index, brightness: brightness)
            }
        }
    }

    mutating func twinkle(replaceAll: Bool = false) {
        guard !stars.isEmpty else { return }
        // Replace every star within 50 updates, including partial batches.
        let changeCount = replaceAll ? stars.count : (stars.count + 49) / 50
        let stride = palette.bytesPerPixel
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for _ in 0..<changeCount {
                if let index = stars[nextStar] {
                    for offset in index..<(index + stride) {
                        bytes[offset] = 0
                    }
                }
                let replacement = positions.next().map { $0 * stride }
                if let replacement {
                    palette.lightPixel(in: bytes, at: replacement, brightness: brightness)
                }
                stars[nextStar] = replacement
                nextStar = (nextStar + 1) % stars.count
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
}
