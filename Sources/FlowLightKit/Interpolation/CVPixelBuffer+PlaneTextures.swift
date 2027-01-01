import CoreVideo
import Metal

extension CVPixelBuffer {
    /// 为 P010 输出缓冲创建 Y / UV 的 MTLTexture（shaderWrite）。
    func iosurfaceTextures(width: Int, height: Int, device: MTLDevice) -> (y: MTLTexture, uv: MTLTexture)? {
        guard let surface = CVPixelBufferGetIOSurface(self)?.takeUnretainedValue() else { return nil }
        let dy = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Unorm, width: width, height: height, mipmapped: false)
        dy.usage = [.shaderRead, .shaderWrite]
        let du = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg16Unorm, width: width / 2, height: height / 2, mipmapped: false)
        du.usage = [.shaderRead, .shaderWrite]
        guard let y = device.makeTexture(descriptor: dy, iosurface: surface, plane: 0),
              let uv = device.makeTexture(descriptor: du, iosurface: surface, plane: 1) else { return nil }
        return (y, uv)
    }
}
