import Foundation
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreVideo
import Metal

/// Renders the secondary camera as an overlay onto the primary frame.
/// Allocation-light: one CIContext, a CVPixelBufferPool matched to the primary
/// dimensions, and a cached rounded-corner mask (regenerated only when the
/// overlay rect changes).
final class MultiCamCompositor {

    private let ciContext: CIContext
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)

    private var pool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0

    private var cachedMask: CIImage?
    private var cachedMaskRect = CGRect.null

    init() {
        if let device = MTLCreateSystemDefaultDevice() {
            ciContext = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        } else {
            ciContext = CIContext(options: [.cacheIntermediates: false])
        }
    }

    /// Returns a new pixel buffer sized like `primary` with `secondary` scaled
    /// into `layout.secondaryRect` (and `primary` into `layout.primaryRect`
    /// when it is not the full frame).
    func composite(primary: CVPixelBuffer, secondary: CVPixelBuffer, layout: MultiCamLayout) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(primary)
        let height = CVPixelBufferGetHeight(primary)
        guard width > 0, height > 0 else { return nil }

        if pool == nil || poolWidth != width || poolHeight != height {
            pool = Self.makePool(width: width, height: height)
            poolWidth = width
            poolHeight = height
            cachedMask = nil
            cachedMaskRect = .null
        }
        guard let pool else { return nil }
        var created: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &created) == kCVReturnSuccess,
              let output = created else { return nil }

        let canvas = CGRect(x: 0, y: 0, width: width, height: height)

        var base = CIImage(cvPixelBuffer: primary)
        let primaryRect = Self.pixelRect(layout.primaryRect, width: width, height: height)
        if primaryRect != canvas {
            base = Self.scale(base, into: primaryRect)
                .composited(over: CIImage(color: .black).cropped(to: canvas))
        }

        let secondaryRect = Self.pixelRect(layout.secondaryRect, width: width, height: height)
        let overlay = Self.scale(CIImage(cvPixelBuffer: secondary), into: secondaryRect)
            .cropped(to: secondaryRect)

        let composed: CIImage
        if let mask = roundedMask(rect: secondaryRect, canvas: canvas) {
            let blend = CIFilter.blendWithMask()
            blend.inputImage = overlay
            blend.backgroundImage = base
            blend.maskImage = mask
            composed = blend.outputImage ?? overlay.composited(over: base)
        } else {
            composed = overlay.composited(over: base)
        }

        ciContext.render(composed, to: output, bounds: canvas, colorSpace: colorSpace)
        return output
    }

    // MARK: - Helpers

    /// White rounded rect on transparent — the blend mask for the overlay.
    private func roundedMask(rect: CGRect, canvas: CGRect) -> CIImage? {
        if cachedMaskRect == rect, let cachedMask { return cachedMask }
        let generator = CIFilter.roundedRectangleGenerator()
        generator.extent = rect
        generator.radius = Float(max(4, 8 * canvas.width / 1280))
        generator.color = .white
        guard let mask = generator.outputImage?.cropped(to: canvas) else { return nil }
        cachedMask = mask
        cachedMaskRect = rect
        return mask
    }

    /// Normalized rect (top-left origin, UIKit-style) → CI pixel rect (bottom-left origin).
    private static func pixelRect(_ norm: NormRect, width: Int, height: Int) -> CGRect {
        let w = CGFloat(width)
        let h = CGFloat(height)
        return CGRect(
            x: CGFloat(norm.x) * w,
            y: h - CGFloat(norm.y + norm.height) * h,
            width: CGFloat(norm.width) * w,
            height: CGFloat(norm.height) * h).integral
    }

    /// Stretch `image` so its extent exactly fills `rect`.
    private static func scale(_ image: CIImage, into rect: CGRect) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return image }
        let transform = CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
            .concatenating(CGAffineTransform(scaleX: rect.width / extent.width,
                                             y: rect.height / extent.height))
            .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY))
        return image.transformed(by: transform)
    }

    private static func makePool(width: Int, height: Int) -> CVPixelBufferPool? {
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
        return pool
    }
}
