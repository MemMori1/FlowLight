import CoreVideo
import Metal
import MetalFX

/// MetalFX Spatial 超分（详细设计 §6）。实测：1080p→4K 3.43ms；1440p→4K 3.32ms。
/// 支持两种纹理格式：bgra8（SDR，perceptual）与 rgba16Float（HDR 线性，linear）。
/// 输入/输出格式必须一致；不一致或 scaler 创建失败返回 false，调用方走线性采样兜底（不黑屏）。
public final class MetalFXUpscaler {
    private struct Key: Hashable { let iw: Int; let ih: Int; let ow: Int; let oh: Int; let format: UInt }
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private var scalers: [Key: MTLFXSpatialScaler] = [:]

    public init?(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let d = device, let q = d.makeCommandQueue() else { return nil }
        self.device = d
        self.queue = q
    }

    /// 在已有 command buffer 上编码一次超分：input → output（同格式：bgra8 或 rgba16Float）。
    @discardableResult
    public func encode(input: MTLTexture, output: MTLTexture, in cb: MTLCommandBuffer) -> Bool {
        guard input.pixelFormat == output.pixelFormat else { return false }
        let key = Key(iw: input.width, ih: input.height, ow: output.width, oh: output.height,
                      format: input.pixelFormat.rawValue)
        if scalers[key] == nil {
            let d = MTLFXSpatialScalerDescriptor()
            d.inputWidth = input.width
            d.inputHeight = input.height
            d.outputWidth = output.width
            d.outputHeight = output.height
            d.colorTextureFormat = input.pixelFormat
            d.outputTextureFormat = output.pixelFormat
            // HDR 线性数据必须用 linear，否则 perceptual 的伽马假设会把高光压错
            d.colorProcessingMode = input.pixelFormat == .rgba16Float ? .linear : .perceptual
            guard let s = d.makeSpatialScaler(device: device) else { return false }
            scalers[key] = s
        }
        guard let s = scalers[key] else { return false }
        s.colorTexture = input
        s.outputTexture = output
        s.encode(commandBuffer: cb)
        return true
    }

    /// 便捷：CVPixelBuffer（bgra8）→ CVPixelBuffer（bgra8），同步执行（bench / 离线用）。
    public func upscale(source: CVPixelBuffer, destination: CVPixelBuffer) -> Bool {
        guard let inTex = makeTexture(source), let outTex = makeTexture(destination),
              let cb = queue.makeCommandBuffer() else { return false }
        guard encode(input: inTex, output: outTex, in: cb) else { return false }
        cb.commit()
        cb.waitUntilCompleted()
        return cb.status == .completed
    }

    private func makeTexture(_ pb: CVPixelBuffer) -> MTLTexture? {
        guard let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                         width: CVPixelBufferGetWidth(pb),
                                                         height: CVPixelBufferGetHeight(pb),
                                                         mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        return device.makeTexture(descriptor: d, iosurface: surface, plane: 0)
    }
}
