import CoreGraphics
import Foundation
import Vision

/// Text + barcode recognition. Vision keeps its models in memory (~60 MB) for the life of the process that
/// used it, so it runs in a short-lived copy of this executable: the image goes in through stdin, JSON comes
/// out of stdout, and all of that memory leaves with the process. Nothing touches the disk.
nonisolated enum GrabRecognizer {
    struct Result: Codable, Sendable {
        var lines: [String] = []
        var barcode: String?
    }

    private static let flag = "--grab-recognize"

    static func recognize(_ image: CGImage) async -> Result {
        await Task.detached(priority: .userInitiated) {
            // The pool frees the full-size bitmap copies now, not whenever this thread gets around to it.
            autoreleasepool { inHelper(image) ?? analyze(image) } // helper unavailable: same result, more memory
        }.value
    }

    /// Call first thing in `main`: does the work and exits when launched as the helper, otherwise returns.
    static func runIfHelper() {
        let args = CommandLine.arguments
        guard args.count == 4, args[1] == flag else { return }
        guard let width = Int(args[2]), let height = Int(args[3]), let context = bitmap(width: width, height: height),
              let pixels = try? FileHandle.standardInput.readToEnd(), pixels.count == context.bytesPerRow * height,
              pixels.withUnsafeBytes({ context.data?.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }) != nil,
              let image = context.makeImage(),
              let json = try? JSONEncoder().encode(analyze(image)),
              (try? FileHandle.standardOutput.write(contentsOf: json)) != nil else { exit(1) }
        exit(0)
    }

    private static func inHelper(_ image: CGImage) -> Result? {
        // Raw pixels: nothing to encode, and ImageIO's TIFF encoder leaks a full bitmap per call (macOS 27.2).
        guard let executable = Bundle.main.executableURL, let context = bitmap(width: image.width, height: image.height) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let pixels = context.data else { return nil }
        let data = Data(bytesNoCopy: pixels, count: context.bytesPerRow * context.height, deallocator: .none)

        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = executable
        process.arguments = [flag, String(image.width), String(image.height)]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // If the helper dies early, the write below must fail instead of killing the app with SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        guard (try? process.run()) != nil else { return nil }
        // The helper reads everything before it writes, so these can't deadlock.
        try? input.fileHandleForWriting.write(contentsOf: data)
        try? input.fileHandleForWriting.close()
        let json = (try? output.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()
        withExtendedLifetime(context) {} // `data` points into it
        guard process.terminationStatus == 0 else { return nil }
        return try? JSONDecoder().decode(Result.self, from: json)
    }

    /// The pixel format both sides agree on: RGBA, 8 bits, no row padding.
    private static func bitmap(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    private static func analyze(_ image: CGImage) -> Result {
        let text = VNRecognizeTextRequest()
        text.recognitionLevel = .accurate
        text.usesLanguageCorrection = true
        text.automaticallyDetectsLanguage = true
        let barcodes = VNDetectBarcodesRequest()
        try? VNImageRequestHandler(cgImage: image).perform([text, barcodes])
        return Result(lines: (text.results ?? []).compactMap { $0.topCandidates(1).first?.string },
                      barcode: (barcodes.results ?? []).lazy.compactMap(\.payloadStringValue).first)
    }
}
