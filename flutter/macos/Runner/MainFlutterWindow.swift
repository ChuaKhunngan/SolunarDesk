import Cocoa
import AVFoundation
import CoreHaptics
import CoreVideo
import Darwin
import GameController
import Metal
import QuartzCore
import os.lock
import FlutterMacOS
import desktop_multi_window
// import bitsdojo_window_macos

import desktop_drop
import device_info_plus
import flutter_custom_cursor
import package_info_plus
import path_provider_foundation
import screen_retriever
import sqflite
// import tray_manager
import uni_links_desktop
import url_launcher_macos
import wakelock_plus
import window_manager
import window_size
import texture_rgba_renderer

// Embedded 1-pass Metal shader: NV12/P010/YUV444P (dynamic BT.601/BT.709/BT.2020) & BGRA + AMD FidelityFX CAS sharpening.
private let kSolunarMetalDirectShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

struct SolunarDirectUniforms {
    uint fullRange;
    uint colorMatrix; // 0 = BT.601 (SMPTE170M), 1 = BT.709, 2 = BT.2020
    uint is10Bit;     // 0 = 8-bit UNORM, 1 = 10-bit P010 (UNORM16 << 6)
    uint isP3;        // 0 = sRGB/BT.709 primaries, 1 = Display P3 primaries
    float4 uvRect;    // (originX, originY, width, height) in normalized [0, 1]
    float edrHeadroom; // Live NSScreen.maximumExtendedDynamicRangeColorComponentValue (>= 1.0)
    float _pad2;
    float _pad3;
    float _pad4;
};

inline float2 map_uv(float2 baseUv, float4 uvRect) {
    return uvRect.xy + baseUv * uvRect.zw;
}

inline float2 clamp_uv(float2 uv, float4 uvRect) {
    return clamp(uv, uvRect.xy, uvRect.xy + uvRect.zw);
}

vertex VertexOut solunar_fullscreen_vs(uint vid [[vertex_id]]) {
    float2 pos = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? -3.0 : 1.0);
    float2 uv  = float2((vid == 1) ? 2.0 :  0.0, (vid == 2) ?  2.0 : 0.0);
    VertexOut out;
    out.position = float4(pos, 0.0, 1.0);
    out.uv = uv;
    return out;
}

inline float3 ycbcr_to_rgb(float y, float2 cbcr, uint fullRange, uint colorMatrix, uint is10Bit) {
    if (fullRange == 0u) {
        if (is10Bit != 0u) {
            y = (y - (4096.0 / 65535.0)) * (65535.0 / 56064.0);
            cbcr *= (65535.0 / 57344.0);
        } else {
            y = (y - (16.0 / 255.0)) * (255.0 / 219.0);
            cbcr *= (255.0 / 224.0);
        }
    } else if (is10Bit != 0u) {
        y *= (65535.0 / 65472.0);
        cbcr *= (65535.0 / 65472.0);
    }
    float r, g, b;
    if (colorMatrix == 2u) {
        // ITU-R BT.2020 NCL
        r = y + 1.4746 * cbcr.y;
        g = y - 0.164553 * cbcr.x - 0.571353 * cbcr.y;
        b = y + 1.8814 * cbcr.x;
    } else if (colorMatrix == 1u) {
        // ITU-R BT.709
        r = y + 1.5748 * cbcr.y;
        g = y - 0.187324 * cbcr.x - 0.468124 * cbcr.y;
        b = y + 1.8556 * cbcr.x;
    } else {
        // ITU-R BT.601 (SMPTE 170M)
        r = y + 1.402 * cbcr.y;
        g = y - 0.344136 * cbcr.x - 0.714136 * cbcr.y;
        b = y + 1.772 * cbcr.x;
    }
    return clamp(float3(r, g, b), 0.0, 1.0);
}

inline float3 sample_nv12(texture2d<float, access::sample> texY,
                          texture2d<float, access::sample> texUV,
                          sampler s,
                          float2 uv,
                          uint fullRange,
                          uint colorMatrix,
                          uint is10Bit) {
    float y = texY.sample(s, uv).r;
    float mid = (is10Bit != 0u) ? (32768.0 / 65535.0) : (128.0 / 255.0);
    float2 cbcr = texUV.sample(s, uv).rg - float2(mid, mid);
    return ycbcr_to_rgb(y, cbcr, fullRange, colorMatrix, is10Bit);
}

fragment float4 solunar_nv12_fs(VertexOut in [[stage_in]],
                                    texture2d<float, access::sample> texY [[texture(0)]],
                                    texture2d<float, access::sample> texUV [[texture(1)]],
                                    sampler linSampler [[sampler(0)]],
                                    constant SolunarDirectUniforms& u [[buffer(0)]]) {
    float2 uv = map_uv(in.uv, u.uvRect);
    float3 c = sample_nv12(texY, texUV, linSampler, uv, u.fullRange, u.colorMatrix, u.is10Bit);
    return float4(c, 1.0);
}

fragment float4 solunar_bgra_fs(VertexOut in [[stage_in]],
                                    texture2d<float, access::sample> texRGBA [[texture(0)]],
                                    sampler linSampler [[sampler(0)]],
                                    constant SolunarDirectUniforms& u [[buffer(0)]]) {
    float2 uv = map_uv(in.uv, u.uvRect);
    float3 c = texRGBA.sample(linSampler, uv).rgb;
    return float4(c, 1.0);
}

inline float3 sample_p010_bt2020(texture2d<float, access::sample> texY,
                                 texture2d<float, access::sample> texUV,
                                 sampler s,
                                 float2 uv,
                                 uint fullRange) {
    float y = texY.sample(s, uv).r;
    float2 cbcr = texUV.sample(s, uv).rg - float2(32768.0 / 65535.0, 32768.0 / 65535.0);
    if (fullRange == 0u) {
        y = (y - (4096.0 / 65535.0)) * (65535.0 / 56064.0);
        cbcr *= (65535.0 / 57344.0);
    } else {
        y *= (65535.0 / 65472.0);
        cbcr *= (65535.0 / 65472.0);
    }
    // ITU-R BT.2020 non-constant luminance matrix
    float r = y + 1.4746 * cbcr.y;
    float g = y - 0.164553 * cbcr.x - 0.571353 * cbcr.y;
    float b = y + 1.8814 * cbcr.x;
    return clamp(float3(r, g, b), 0.0, 1.0);
}

inline float3 pq_to_linear_edr(float3 pq) {
    // SMPTE ST 2084 PQ EOTF -> linear nits / 203.0 (Apple EDR SDR reference white)
    constexpr float m1 = 0.1593017578125;
    constexpr float m2 = 78.84375;
    constexpr float c1 = 0.8359375;
    constexpr float c2 = 18.8515625;
    constexpr float c3 = 18.6875;
    float3 p = pow(max(pq, float3(0.0)), float3(1.0 / m2));
    float3 num = max(p - c1, float3(0.0));
    float3 den = max(c2 - c3 * p, float3(1e-6));
    float3 linearNits = pow(num / den, float3(1.0 / m1)) * 10000.0;
    return linearNits / 203.0;
}

fragment float4 solunar_p010_pq_fs(VertexOut in [[stage_in]],
                                       texture2d<float, access::sample> texY [[texture(0)]],
                                       texture2d<float, access::sample> texUV [[texture(1)]],
                                       sampler linSampler [[sampler(0)]],
                                       constant SolunarDirectUniforms& u [[buffer(0)]]) {
    float2 uv = map_uv(in.uv, u.uvRect);
    float3 c = sample_p010_bt2020(texY, texUV, linSampler, uv, u.fullRange);
    float3 lin2020 = pq_to_linear_edr(c);
    float maxHeadroom = max(u.edrHeadroom, 1.0);
    // Luminance-preserving soft shoulder roll-off into the display's live EDR headroom.
    // Below 85% of live headroom: exact 1:1 passthrough with C1-continuous knee.
    float lum = dot(lin2020, float3(0.2627, 0.6780, 0.0593));
    float knee = maxHeadroom * 0.85;
    if (lum > knee && maxHeadroom > knee + 1e-4) {
        float span = maxHeadroom - knee;
        float mappedLum = knee + span * tanh((lum - knee) / max(span, 1e-4));
        lin2020 *= (mappedLum / max(lum, 1e-6));
    }
    return float4(max(lin2020, float3(0.0)), 1.0);
}

fragment float4 solunar_p010_pq_tonemap_fs(VertexOut in [[stage_in]],
                                           texture2d<float, access::sample> texY [[texture(0)]],
                                           texture2d<float, access::sample> texUV [[texture(1)]],
                                           sampler linSampler [[sampler(0)]],
                                           constant SolunarDirectUniforms& u [[buffer(0)]]) {
    float2 uv = map_uv(in.uv, u.uvRect);
    float3 c = sample_p010_bt2020(texY, texUV, linSampler, uv, u.fullRange);
    float3 lin2020 = pq_to_linear_edr(c);
    // Linear ITU-R BT.2020 -> Linear Display P3 (D65)
    float3 linP3 = float3(
         1.34357825 * lin2020.r - 0.28217967 * lin2020.g - 0.06139858 * lin2020.b,
        -0.06529745 * lin2020.r + 1.07578792 * lin2020.g - 0.01049046 * lin2020.b,
         0.00282179 * lin2020.r - 0.01959849 * lin2020.g + 1.01677671 * lin2020.b
    );
    linP3 = max(linP3, float3(0.0));
    // Luminance-preserving soft shoulder roll-off into Display P3 SDR [0, 1]
    float lum = dot(linP3, float3(0.2289746, 0.6917385, 0.0792869));
    if (lum > 0.85) {
        float mappedLum = 0.85 + 0.15 * tanh((lum - 0.85) / 0.85);
        linP3 *= (mappedLum / max(lum, 1e-6));
    }
    linP3 = clamp(linP3, 0.0, 1.0);
    float3 srgb = select(12.92 * linP3, 1.055 * pow(linP3, float3(1.0 / 2.4)) - 0.055, linP3 > float3(0.0031308));
    return float4(clamp(srgb, 0.0, 1.0), 1.0);
}

inline float3 sample_yuv444(texture2d<float, access::sample> texY,
                            texture2d<float, access::sample> texU,
                            texture2d<float, access::sample> texV,
                            sampler s,
                            float2 uv,
                            uint fullRange,
                            uint colorMatrix) {
    float y = texY.sample(s, uv).r;
    float cb = texU.sample(s, uv).r - (128.0 / 255.0);
    float cr = texV.sample(s, uv).r - (128.0 / 255.0);
    return ycbcr_to_rgb(y, float2(cb, cr), fullRange, colorMatrix, 0u);
}

fragment float4 solunar_yuv444_fs(VertexOut in [[stage_in]],
                                      texture2d<float, access::sample> texY [[texture(0)]],
                                      texture2d<float, access::sample> texU [[texture(1)]],
                                      texture2d<float, access::sample> texV [[texture(2)]],
                                      sampler linSampler [[sampler(0)]],
                                      constant SolunarDirectUniforms& u [[buffer(0)]]) {
    float2 uv = map_uv(in.uv, u.uvRect);
    float3 c = sample_yuv444(texY, texU, texV, linSampler, uv, u.fullRange, u.colorMatrix);
    return float4(c, 1.0);
}

inline float3 sdr_to_linear_bt2020(float3 sdr, uint isP3) {
    float3 lin = select(sdr / 12.92, pow((sdr + 0.055) / 1.055, float3(2.4)), sdr > float3(0.04045));
    float3 lin2020;
    if (isP3 != 0u) {
        // Linear Display P3 (D65) -> Linear ITU-R BT.2020 (D65) for EDR rgba16Float output
        lin2020 = float3(
             0.7538330 * lin.r + 0.1985974 * lin.g + 0.0475696 * lin.b,
             0.0457438 * lin.r + 0.9417772 * lin.g + 0.0124790 * lin.b,
            -0.0012103 * lin.r + 0.0176017 * lin.g + 0.9836086 * lin.b
        );
    } else {
        // Linear Rec.709 (sRGB) -> Linear ITU-R BT.2020 (D65) for EDR rgba16Float output
        lin2020 = float3(
            0.6274039 * lin.r + 0.3292830 * lin.g + 0.0433131 * lin.b,
            0.0690973 * lin.r + 0.9195404 * lin.g + 0.0113623 * lin.b,
            0.0163914 * lin.r + 0.0880133 * lin.g + 0.8955953 * lin.b
        );
    }
    return max(lin2020, float3(0.0));
}

fragment float4 solunar_nv12_edr_fs(VertexOut in [[stage_in]],
                                        texture2d<float, access::sample> texY [[texture(0)]],
                                        texture2d<float, access::sample> texUV [[texture(1)]],
                                        sampler linSampler [[sampler(0)]],
                                        constant SolunarDirectUniforms& u [[buffer(0)]]) {
    float2 uv = map_uv(in.uv, u.uvRect);
    float3 c = sample_nv12(texY, texUV, linSampler, uv, u.fullRange, u.colorMatrix, u.is10Bit);
    return float4(sdr_to_linear_bt2020(c, u.isP3), 1.0);
}

fragment float4 solunar_bgra_edr_fs(VertexOut in [[stage_in]],
                                        texture2d<float, access::sample> texRGBA [[texture(0)]],
                                        sampler linSampler [[sampler(0)]],
                                        constant SolunarDirectUniforms& u [[buffer(0)]]) {
    float2 uv = map_uv(in.uv, u.uvRect);
    float3 c = texRGBA.sample(linSampler, uv).rgb;
    return float4(sdr_to_linear_bt2020(c, u.isP3), 1.0);
}

fragment float4 solunar_yuv444_edr_fs(VertexOut in [[stage_in]],
                                          texture2d<float, access::sample> texY [[texture(0)]],
                                          texture2d<float, access::sample> texU [[texture(1)]],
                                          texture2d<float, access::sample> texV [[texture(2)]],
                                          sampler linSampler [[sampler(0)]],
                                          constant SolunarDirectUniforms& u [[buffer(0)]]) {
    float2 uv = map_uv(in.uv, u.uvRect);
    float3 c = sample_yuv444(texY, texU, texV, linSampler, uv, u.fullRange, u.colorMatrix);
    return float4(sdr_to_linear_bt2020(c, u.isP3), 1.0);
}
"""

private struct SolunarDirectUniformsSwift {
    var fullRange: UInt32
    var colorMatrix: UInt32
    var is10Bit: UInt32 = 0
    var isP3: UInt32 = 0
    var uvX: Float = 0.0
    var uvY: Float = 0.0
    var uvW: Float = 1.0
    var uvH: Float = 1.0
    var edrHeadroom: Float = 1.0
    var _pad2: Float = 0.0
    var _pad3: Float = 0.0
    var _pad4: Float = 0.0
}

/// Native CAMetalLayer NSView mounted underneath FlutterView for zero-compositor
/// fullscreen direct scanout. Returns nil from hitTest so all input reaches Flutter.
final class SolunarMetalDirectView: NSView {
    let metalLayer = CAMetalLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = metalLayer
        isHidden = true
        metalLayer.device = MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = .bgra8Unorm
        // Explicitly declare sRGB so macOS WindowServer color-matches SDR frames
        // to the local display's ColorSync ICC profile instead of dumping raw RGB
        // directly into Display P3 / XDR primaries.
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.framebufferOnly = true
        // Always latch Direct Metal presents to display VSync even when
        // adaptive frame pacing is OFF, preventing unaligned mid-VBlank clumping.
        metalLayer.displaySyncEnabled = true
        metalLayer.allowsNextDrawableTimeout = false
        metalLayer.wantsExtendedDynamicRangeContent = true
        metalLayer.isOpaque = true
        metalLayer.backgroundColor = NSColor.black.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        return nil
    }
}

/// Manages macOS native CAMetalLayer direct-out rendering for fullscreen Remote Desktop.
final class SolunarMetalDirectRenderer {
    static let shared = SolunarMetalDirectRenderer()

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var textureCache: CVMetalTextureCache?
    private var windowedTextureCache: CVMetalTextureCache?
    struct DirectPiece: Equatable {
        let textureId: Int64
        let dstNorm: CGRect
        let srcUv: CGRect
    }

    private let nv12Pipeline: MTLRenderPipelineState?
    private let bgraPipeline: MTLRenderPipelineState?
    private let hdr10PqPipeline: MTLRenderPipelineState?
    private let hdr10PqTonemapPipeline: MTLRenderPipelineState?
    private let yuv444Pipeline: MTLRenderPipelineState?
    private let nv12Pipeline10: MTLRenderPipelineState?
    private let bgraPipeline10: MTLRenderPipelineState?
    private let hdr10PqTonemapPipeline10: MTLRenderPipelineState?
    private let yuv444Pipeline10: MTLRenderPipelineState?
    private let nv12EdrPipeline: MTLRenderPipelineState?
    private let bgraEdrPipeline: MTLRenderPipelineState?
    private let yuv444EdrPipeline: MTLRenderPipelineState?
    private let sdrSrgbColorSpace: CGColorSpace?
    private let sdrP3ColorSpace: CGColorSpace?
    private let hdrColorSpace: CGColorSpace?
    private let sampler: MTLSamplerState?

    private final class SurfaceEntry {
        let key: ObjectIdentifier
        // Per-window serial Metal render queue so a slower 60Hz monitor's
        // nextDrawable() wait never stalls a 120Hz ProMotion/XDR display.
        let renderQueue: DispatchQueue
        weak var window: NSWindow?
        weak var metalView: SolunarMetalDirectView?
        weak var flutterVC: FlutterViewController?
        var active: Bool = false
        var textureId: Int64 = -1
        var uvRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        var pieces: [DirectPiece] = []
        var renderInFlight: Bool = false
        var needsRedraw: Bool = false
        var lastPresentedSeq: UInt64 = 0
        var pullLink: CVDisplayLink?
        var pullDisplayId: CGDirectDisplayID = 0
        var screenSupportsHdr: Bool = false
        var streamIsHdr10Pq: Bool = false
        var hdrOutputActive: Bool = false
        var chroma: String = ""

        init(key: ObjectIdentifier, window: NSWindow, metalView: SolunarMetalDirectView, flutterVC: FlutterViewController) {
            self.key = key
            self.renderQueue = DispatchQueue(label: "com.solunar.metal.direct.\(UInt(bitPattern: key))", qos: .userInteractive)
            self.window = window
            self.metalView = metalView
            self.flutterVC = flutterVC
        }
    }

    private struct BufferKey: Hashable {
        let ownerKey: ObjectIdentifier
        let textureId: Int64
    }

    private var lock = os_unfair_lock_s()
    private var surfaces: [ObjectIdentifier: SurfaceEntry] = [:]
    private var pendingSurfaces: [ObjectIdentifier: (metalView: SolunarMetalDirectView, flutterVC: FlutterViewController)] = [:]
    private var latestBuffers: [BufferKey: (buffer: CVPixelBuffer, seq: UInt64)] = [:]
    private var globalFrameSeq: UInt64 = 0
    private var windowedPools: [String: CVPixelBufferPool] = [:]
    private var windowedPoolOrder: [String] = []
    private let maxWindowedPools = 12
    private var windowedLock = os_unfair_lock_s()
    private let opaqueBgColor = NSColor(srgbRed: 0.039, green: 0.047, blue: 0.082, alpha: 1.0)

    private init() {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()
        if let dev = dev {
            var cache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
            self.textureCache = cache
            var wCache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &wCache)
            self.windowedTextureCache = wCache

            let sampDesc = MTLSamplerDescriptor()
            sampDesc.minFilter = .linear
            sampDesc.magFilter = .linear
            sampDesc.sAddressMode = .clampToEdge
            sampDesc.tAddressMode = .clampToEdge
            self.sampler = dev.makeSamplerState(descriptor: sampDesc)

            if let lib = try? dev.makeLibrary(source: kSolunarMetalDirectShaderSource, options: nil),
               let vs = lib.makeFunction(name: "solunar_fullscreen_vs"),
               let fsNv12 = lib.makeFunction(name: "solunar_nv12_fs"),
               let fsBgra = lib.makeFunction(name: "solunar_bgra_fs") {
                let d1 = MTLRenderPipelineDescriptor()
                d1.vertexFunction = vs
                d1.fragmentFunction = fsNv12
                d1.colorAttachments[0].pixelFormat = .bgra8Unorm
                self.nv12Pipeline = try? dev.makeRenderPipelineState(descriptor: d1)
                d1.colorAttachments[0].pixelFormat = .bgr10a2Unorm
                self.nv12Pipeline10 = try? dev.makeRenderPipelineState(descriptor: d1)

                let d2 = MTLRenderPipelineDescriptor()
                d2.vertexFunction = vs
                d2.fragmentFunction = fsBgra
                d2.colorAttachments[0].pixelFormat = .bgra8Unorm
                self.bgraPipeline = try? dev.makeRenderPipelineState(descriptor: d2)
                d2.colorAttachments[0].pixelFormat = .bgr10a2Unorm
                self.bgraPipeline10 = try? dev.makeRenderPipelineState(descriptor: d2)

                if let fsHdr = lib.makeFunction(name: "solunar_p010_pq_fs") {
                    let d3 = MTLRenderPipelineDescriptor()
                    d3.vertexFunction = vs
                    d3.fragmentFunction = fsHdr
                    d3.colorAttachments[0].pixelFormat = .rgba16Float
                    self.hdr10PqPipeline = try? dev.makeRenderPipelineState(descriptor: d3)
                } else {
                    self.hdr10PqPipeline = nil
                }

                if let fsHdrTm = lib.makeFunction(name: "solunar_p010_pq_tonemap_fs") {
                    let d3Tm = MTLRenderPipelineDescriptor()
                    d3Tm.vertexFunction = vs
                    d3Tm.fragmentFunction = fsHdrTm
                    d3Tm.colorAttachments[0].pixelFormat = .bgra8Unorm
                    self.hdr10PqTonemapPipeline = try? dev.makeRenderPipelineState(descriptor: d3Tm)
                    d3Tm.colorAttachments[0].pixelFormat = .bgr10a2Unorm
                    self.hdr10PqTonemapPipeline10 = try? dev.makeRenderPipelineState(descriptor: d3Tm)
                } else {
                    self.hdr10PqTonemapPipeline = nil
                    self.hdr10PqTonemapPipeline10 = nil
                }

                if let fs444 = lib.makeFunction(name: "solunar_yuv444_fs") {
                    let d4 = MTLRenderPipelineDescriptor()
                    d4.vertexFunction = vs
                    d4.fragmentFunction = fs444
                    d4.colorAttachments[0].pixelFormat = .bgra8Unorm
                    self.yuv444Pipeline = try? dev.makeRenderPipelineState(descriptor: d4)
                    d4.colorAttachments[0].pixelFormat = .bgr10a2Unorm
                    self.yuv444Pipeline10 = try? dev.makeRenderPipelineState(descriptor: d4)
                } else {
                    self.yuv444Pipeline = nil
                    self.yuv444Pipeline10 = nil
                }

                if let fsNv12Edr = lib.makeFunction(name: "solunar_nv12_edr_fs") {
                    let de1 = MTLRenderPipelineDescriptor()
                    de1.vertexFunction = vs
                    de1.fragmentFunction = fsNv12Edr
                    de1.colorAttachments[0].pixelFormat = .rgba16Float
                    self.nv12EdrPipeline = try? dev.makeRenderPipelineState(descriptor: de1)
                } else {
                    self.nv12EdrPipeline = nil
                }

                if let fsBgraEdr = lib.makeFunction(name: "solunar_bgra_edr_fs") {
                    let de2 = MTLRenderPipelineDescriptor()
                    de2.vertexFunction = vs
                    de2.fragmentFunction = fsBgraEdr
                    de2.colorAttachments[0].pixelFormat = .rgba16Float
                    self.bgraEdrPipeline = try? dev.makeRenderPipelineState(descriptor: de2)
                } else {
                    self.bgraEdrPipeline = nil
                }

                if let fs444Edr = lib.makeFunction(name: "solunar_yuv444_edr_fs") {
                    let de3 = MTLRenderPipelineDescriptor()
                    de3.vertexFunction = vs
                    de3.fragmentFunction = fs444Edr
                    de3.colorAttachments[0].pixelFormat = .rgba16Float
                    self.yuv444EdrPipeline = try? dev.makeRenderPipelineState(descriptor: de3)
                } else {
                    self.yuv444EdrPipeline = nil
                }
            } else {
                self.nv12Pipeline = nil
                self.bgraPipeline = nil
                self.hdr10PqPipeline = nil
                self.hdr10PqTonemapPipeline = nil
                self.yuv444Pipeline = nil
                self.nv12Pipeline10 = nil
                self.bgraPipeline10 = nil
                self.hdr10PqTonemapPipeline10 = nil
                self.yuv444Pipeline10 = nil
                self.nv12EdrPipeline = nil
                self.bgraEdrPipeline = nil
                self.yuv444EdrPipeline = nil
            }
            self.sdrSrgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
            self.sdrP3ColorSpace = CGColorSpace(name: CGColorSpace.displayP3)
            self.hdrColorSpace = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)
                ?? CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        } else {
            self.sampler = nil
            self.nv12Pipeline = nil
            self.bgraPipeline = nil
            self.hdr10PqPipeline = nil
            self.hdr10PqTonemapPipeline = nil
            self.yuv444Pipeline = nil
            self.nv12Pipeline10 = nil
            self.bgraPipeline10 = nil
            self.hdr10PqTonemapPipeline10 = nil
            self.yuv444Pipeline10 = nil
            self.nv12EdrPipeline = nil
            self.bgraEdrPipeline = nil
            self.yuv444EdrPipeline = nil
            self.sdrSrgbColorSpace = nil
            self.sdrP3ColorSpace = nil
            self.hdrColorSpace = nil
        }
    }

    var isReady: Bool {
        return device != nil && commandQueue != nil && textureCache != nil
            && nv12Pipeline != nil && bgraPipeline != nil && sampler != nil
    }

    func attach(to flutterViewController: FlutterViewController, window: NSWindow? = nil) {
        let view = SolunarMetalDirectView(frame: flutterViewController.view.bounds)
        view.autoresizingMask = [.width, .height]
        flutterViewController.view.wantsLayer = true
        flutterViewController.view.addSubview(view, positioned: .below, relativeTo: nil)
        if let win = window ?? flutterViewController.view.window {
            let key = ObjectIdentifier(win)
            let entry = SurfaceEntry(key: key, window: win, metalView: view, flutterVC: flutterViewController)
            os_unfair_lock_lock(&lock)
            surfaces[key] = entry
            os_unfair_lock_unlock(&lock)
        } else {
            let vcKey = ObjectIdentifier(flutterViewController)
            os_unfair_lock_lock(&lock)
            pendingSurfaces[vcKey] = (view, flutterViewController)
            os_unfair_lock_unlock(&lock)
        }
    }

    func disableFromSystemEvent(window: NSWindow? = nil) {
        _ = configure(window: window, active: false, textureId: -1, x: 0, y: 0, width: 0, height: 0)
    }

    func remove(window: NSWindow?) {
        guard let win = window else { return }
        let key = ObjectIdentifier(win)
        os_unfair_lock_lock(&lock)
        let removed = surfaces.removeValue(forKey: key)
        os_unfair_lock_unlock(&lock)
        if let link = removed?.pullLink {
            CVDisplayLinkStop(link)
            removed?.pullLink = nil
        }
    }

    func setFramePacing(_ enabled: Bool) {
        SolunarFramePacer.setGlobalEnabled(enabled)
        SolunarCvTextureRegistryStore.shared.setFramePacingEnabled(enabled)
    }

    /// Returns live per-window render telemetry (HDR capability, active native HDR10 output,
    /// decoded chroma subsampling, adaptive frame pacing state, and local monitor refresh rate).
    func renderTelemetry(window: NSWindow?, textureId: Int64) -> [String: Any] {
        let screen = window?.screen ?? NSScreen.main
        let screenSupportsHdr = (screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0) > 1.05
        var localRefreshHz = 60
        if #available(macOS 12.0, *), let scr = screen {
            localRefreshHz = max(1, scr.maximumFramesPerSecond)
        }
        os_unfair_lock_lock(&lock)
        let entry = resolveSurfaceLocked(for: window)
        let directMetalActive = (entry?.active == true) && (textureId < 0 || entry?.textureId == textureId || (entry?.pieces.contains(where: { $0.textureId == textureId }) ?? false))
        let entryStreamHdr = entry?.streamIsHdr10Pq ?? false
        let entryHdrOut = entry?.hdrOutputActive ?? false
        let entryChroma = entry?.chroma ?? ""
        os_unfair_lock_unlock(&lock)

        let ownerKey = window.map { ObjectIdentifier($0) }
        let raw = SolunarCvTextureRegistryStore.shared.rawStreamTelemetry(for: textureId, ownerKey: ownerKey)
        let streamIsHdr10Pq = directMetalActive ? (entryStreamHdr || raw.isHdr10Pq) : raw.isHdr10Pq
        let hdrOutputActive = directMetalActive && entryHdrOut && screenSupportsHdr && streamIsHdr10Pq
        let chroma = (directMetalActive && !entryChroma.isEmpty) ? entryChroma : raw.chroma

        return [
            "directMetalActive": directMetalActive,
            "screenSupportsHdr": screenSupportsHdr,
            "streamIsHdr10Pq": streamIsHdr10Pq,
            "hdrOutputActive": hdrOutputActive,
            "chroma": chroma,
            "pacerEnabled": SolunarFramePacer.globalEnabled,
            "localRefreshHz": localRefreshHz,
        ]
    }

    /// Detects the YCbCr->RGB matrix from VideoToolbox VUI attachments.
    /// Returns 2 for BT.2020, 1 for BT.709, or 0 for BT.601 (SMPTE 170M, matching Solunar SDR encoders).
    private func detectYuvMatrixMode(for pixelBuffer: CVPixelBuffer) -> UInt32 {
        if let matrix = CVBufferGetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil)?.takeUnretainedValue() {
            if CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_2020) {
                return 2
            }
            if CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2) {
                return 1
            }
        }
        return 0
    }

    private func isDisplayP3(_ pixelBuffer: CVPixelBuffer) -> Bool {
        if let primaries = CVBufferGetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, nil)?.takeUnretainedValue(),
           CFEqual(primaries, kCVImageBufferColorPrimaries_P3_D65) {
            return true
        }
        return false
    }

    private func targetSdrColorSpace(for pixelBuffer: CVPixelBuffer) -> CGColorSpace? {
        return isDisplayP3(pixelBuffer) ? (self.sdrP3ColorSpace ?? self.sdrSrgbColorSpace) : self.sdrSrgbColorSpace
    }

    /// Tags an IOSurface-backed BGRA CVPixelBuffer with canonical sRGB (or P3-D65)
    /// ColorSync attachments so CoreAnimation/Flutter color-matches accurately at zero copy.
    private func applySdrColorAttachments(to dst: CVPixelBuffer, matching src: CVPixelBuffer) {
        let p3 = isDisplayP3(src)
        CVBufferSetAttachment(
            dst,
            kCVImageBufferColorPrimariesKey,
            p3 ? kCVImageBufferColorPrimaries_P3_D65 : kCVImageBufferColorPrimaries_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            dst,
            kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_sRGB,
            .shouldPropagate
        )
        if let cs = p3 ? (self.sdrP3ColorSpace ?? self.sdrSrgbColorSpace) : self.sdrSrgbColorSpace {
            CVBufferSetAttachment(dst, kCVImageBufferCGColorSpaceKey, cs, .shouldPropagate)
        }
    }

    /// Ensures pass-through SDR CVPixelBuffers (when CAS sharpening is off) carry
    /// canonical ColorSync attachments without copying any pixel data.
    func ensureSdrColorAttachments(on buffer: CVPixelBuffer) {
        if let trc = CVBufferGetAttachment(buffer, kCVImageBufferTransferFunctionKey, nil)?.takeUnretainedValue(),
           CFEqual(trc, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) {
            return
        }
        if CVBufferGetAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) == nil {
            CVBufferSetAttachment(
                buffer,
                kCVImageBufferColorPrimariesKey,
                kCVImageBufferColorPrimaries_ITU_R_709_2,
                .shouldPropagate
            )
        }
        if CVBufferGetAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) == nil {
            CVBufferSetAttachment(
                buffer,
                kCVImageBufferTransferFunctionKey,
                kCVImageBufferTransferFunction_sRGB,
                .shouldPropagate
            )
        }
        if CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
           CVBufferGetAttachment(buffer, kCVImageBufferCGColorSpaceKey, nil) == nil,
           let cs = targetSdrColorSpace(for: buffer) {
            CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, cs, .shouldPropagate)
        }
    }

    /// Drops per-texture CVPixelBufferPools when a SolunarCvTexture is unregistered.
    func removeWindowedPools(for ownerId: Int64) {
        let prefix = "\(ownerId)_"
        os_unfair_lock_lock(&windowedLock)
        let keys = windowedPools.keys.filter { $0.hasPrefix(prefix) }
        for k in keys {
            windowedPools.removeValue(forKey: k)
        }
        windowedPoolOrder.removeAll { $0.hasPrefix(prefix) }
        if let wCache = self.windowedTextureCache {
            CVMetalTextureCacheFlush(wCache, 0)
        }
        os_unfair_lock_unlock(&windowedLock)
    }

    /// 1-pass GPU Metal format converter for windowed macOS rendering.
    /// Converts P010 / YUV444P / '444v' into an IOSurface-backed
    /// BGRA CVPixelBuffer without any CPU readback. Uses an isolated per-texture
    /// CVPixelBufferPool and dedicated CVMetalTextureCache so concurrent same-size
    /// displays (e.g. dual 2560x1600 side-by-side) never cross-talk IOSurfaces.
    func convertForWindowed(_ pixelBuffer: CVPixelBuffer, poolOwnerId: Int64 = 0) -> CVPixelBuffer? {
        guard let queue = self.commandQueue,
              let cache = self.windowedTextureCache ?? self.textureCache,
              let sampler = self.sampler else { return nil }

        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let isNv12_8 = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        // Apple Silicon HEVC 4:4:4 bi-planar: 8-bit '444v'/'444f' and 10-bit 'x444'/'xf44'
        let isBiPlanar444 = fmt == OSType(0x34343476) || fmt == OSType(0x34343466)
        let isBiPlanar444_10 = fmt == OSType(0x78343434) || fmt == OSType(0x78663434)
        let isP010 = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let isBiPlanar10 = isP010 || isBiPlanar444_10
        let isYuv444Planar = CVPixelBufferGetPlaneCount(pixelBuffer) == 3
            && self.yuv444Pipeline != nil
        let isBgra = fmt == kCVPixelFormatType_32BGRA
        // Always convert 10-bit P010 ('x420') and 4:4:4 planar/bi-planar frames into
        // 32BGRA for FlutterTexture (raw bi-planar 10-bit renders solid black in Flutter).
        if !isBiPlanar444 && !isBiPlanar444_10 && !isYuv444Planar && !isP010 {
            return nil
        }
        if !isNv12_8 && !isBiPlanar444 && !isBiPlanar10 && !isYuv444Planar && !isBgra {
            return nil
        }
        var isHdr10Pq = false
        if isBiPlanar10,
           let trc = CVBufferGetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil)?.takeUnretainedValue(),
           CFEqual(trc, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) {
            isHdr10Pq = true
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        if width <= 1 || height <= 1 {
            return nil
        }

        os_unfair_lock_lock(&windowedLock)
        defer { os_unfair_lock_unlock(&windowedLock) }

        let poolKey = "\(poolOwnerId)_\(width)x\(height)"
        var resolvedPool = windowedPools[poolKey]
        if resolvedPool == nil {
            let poolAttrs: [CFString: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey: 6,
            ]
            let pbAttrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            var newPool: CVPixelBufferPool?
            let st = CVPixelBufferPoolCreate(
                kCFAllocatorDefault,
                poolAttrs as CFDictionary,
                pbAttrs as CFDictionary,
                &newPool
            )
            if st == kCVReturnSuccess, let newPool = newPool {
                if windowedPools.count >= maxWindowedPools, let oldest = windowedPoolOrder.first {
                    windowedPoolOrder.removeFirst()
                    windowedPools.removeValue(forKey: oldest)
                }
                windowedPools[poolKey] = newPool
                windowedPoolOrder.append(poolKey)
                resolvedPool = newPool
            }
        }
        guard let pool = resolvedPool else { return nil }
        var allocatedPb: CVPixelBuffer?
        let allocSt = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &allocatedPb)
        guard allocSt == kCVReturnSuccess, let outPb = allocatedPb else { return nil }

        var outCvTex: CVMetalTexture?
        let outStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, outPb, nil, .bgra8Unorm, width, height, 0, &outCvTex
        )
        guard outStatus == kCVReturnSuccess,
              let outTex = outCvTex.flatMap({ CVMetalTextureGetTexture($0) }),
              let cmdBuf = queue.makeCommandBuffer() else {
            return nil
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = outTex
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return nil }

        let fullRange: UInt32 = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            || fmt == OSType(0x34343466)
            || fmt == OSType(0x78663434)) ? 1 : 0
        let colorMatrix = detectYuvMatrixMode(for: pixelBuffer)
        var uniforms = SolunarDirectUniformsSwift(
            fullRange: fullRange,
            colorMatrix: colorMatrix,
            is10Bit: isBiPlanar10 ? 1 : 0,
            isP3: isDisplayP3(pixelBuffer) ? 1 : 0
        )

        if isNv12_8 || isBiPlanar444 || isBiPlanar10 {
            guard let pipe = (isHdr10Pq ? (self.hdr10PqTonemapPipeline ?? self.nv12Pipeline) : self.nv12Pipeline) else {
                enc.endEncoding()
                return nil
            }
            let wY = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let hY = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let wUV = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
            let hUV = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
            let fmtY: MTLPixelFormat = isBiPlanar10 ? .r16Unorm : .r8Unorm
            let fmtUV: MTLPixelFormat = isBiPlanar10 ? .rg16Unorm : .rg8Unorm
            var cvY: CVMetalTexture?
            var cvUV: CVMetalTexture?
            let r1 = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, pixelBuffer, nil, fmtY, wY, hY, 0, &cvY
            )
            let r2 = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, pixelBuffer, nil, fmtUV, wUV, hUV, 1, &cvUV
            )
            guard r1 == kCVReturnSuccess, r2 == kCVReturnSuccess,
                  let ty = cvY.flatMap({ CVMetalTextureGetTexture($0) }),
                  let tuv = cvUV.flatMap({ CVMetalTextureGetTexture($0) }) else {
                enc.endEncoding()
                return nil
            }
            enc.setRenderPipelineState(pipe)
            enc.setFragmentTexture(ty, index: 0)
            enc.setFragmentTexture(tuv, index: 1)
            enc.setFragmentSamplerState(sampler, index: 0)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<SolunarDirectUniformsSwift>.size, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        } else if isYuv444Planar {
            guard let pipe = self.yuv444Pipeline else {
                enc.endEncoding()
                return nil
            }
            let wY = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let hY = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let wU = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
            let hU = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
            let wV = CVPixelBufferGetWidthOfPlane(pixelBuffer, 2)
            let hV = CVPixelBufferGetHeightOfPlane(pixelBuffer, 2)
            var cvY: CVMetalTexture?
            var cvU: CVMetalTexture?
            var cvV: CVMetalTexture?
            let r1 = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, wY, hY, 0, &cvY
            )
            let r2 = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, wU, hU, 1, &cvU
            )
            let r3 = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, wV, hV, 2, &cvV
            )
            guard r1 == kCVReturnSuccess, r2 == kCVReturnSuccess, r3 == kCVReturnSuccess,
                  let ty = cvY.flatMap({ CVMetalTextureGetTexture($0) }),
                  let tu = cvU.flatMap({ CVMetalTextureGetTexture($0) }),
                  let tv = cvV.flatMap({ CVMetalTextureGetTexture($0) }) else {
                enc.endEncoding()
                return nil
            }
            enc.setRenderPipelineState(pipe)
            enc.setFragmentTexture(ty, index: 0)
            enc.setFragmentTexture(tu, index: 1)
            enc.setFragmentTexture(tv, index: 2)
            enc.setFragmentSamplerState(sampler, index: 0)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<SolunarDirectUniformsSwift>.size, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        } else {
            guard let pipe = self.bgraPipeline else {
                enc.endEncoding()
                return nil
            }
            var cvTex: CVMetalTexture?
            let r = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, pixelBuffer, nil, .bgra8Unorm, width, height, 0, &cvTex
            )
            guard r == kCVReturnSuccess,
                  let t = cvTex.flatMap({ CVMetalTextureGetTexture($0) }) else {
                enc.endEncoding()
                return nil
            }
            enc.setRenderPipelineState(pipe)
            enc.setFragmentTexture(t, index: 0)
            enc.setFragmentSamplerState(sampler, index: 0)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<SolunarDirectUniformsSwift>.size, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }

        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        if isHdr10Pq {
            CVBufferSetAttachment(
                outPb,
                kCVImageBufferColorPrimariesKey,
                kCVImageBufferColorPrimaries_P3_D65,
                .shouldPropagate
            )
            CVBufferSetAttachment(
                outPb,
                kCVImageBufferTransferFunctionKey,
                kCVImageBufferTransferFunction_sRGB,
                .shouldPropagate
            )
            if let cs = self.sdrP3ColorSpace ?? self.sdrSrgbColorSpace {
                CVBufferSetAttachment(outPb, kCVImageBufferCGColorSpaceKey, cs, .shouldPropagate)
            }
        } else {
            applySdrColorAttachments(to: outPb, matching: pixelBuffer)
        }
        return outPb
    }

    private func resolveSurfaceLocked(for window: NSWindow?) -> SurfaceEntry? {
        surfaces = surfaces.filter { $0.value.window != nil }
        if let win = window {
            let key = ObjectIdentifier(win)
            if let existing = surfaces[key] {
                return existing
            }
            // Promote any sub-window surface that attached before its NSWindow existed.
            if let match = pendingSurfaces.first(where: { $0.value.flutterVC.view.window === win }) {
                pendingSurfaces.removeValue(forKey: match.key)
                let entry = SurfaceEntry(key: key, window: win, metalView: match.value.metalView, flutterVC: match.value.flutterVC)
                surfaces[key] = entry
                return entry
            }
            return nil
        }
        return surfaces.count == 1 ? surfaces.values.first : nil
    }

    private func stopPullLink(_ entry: SurfaceEntry) {
        if let link = entry.pullLink {
            CVDisplayLinkStop(link)
            entry.pullLink = nil
            entry.pullDisplayId = 0
        }
    }

    func configure(
        window: NSWindow? = nil,
        active: Bool,
        textureId: Int64,
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        uvRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    ) -> Bool {
        let canActivate = active && isReady && textureId >= 0 && width > 1 && height > 1
        let clampedUv = CGRect(
            x: max(0.0, min(0.999, uvRect.origin.x)),
            y: max(0.0, min(0.999, uvRect.origin.y)),
            width: max(0.001, min(1.0, uvRect.size.width)),
            height: max(0.001, min(1.0, uvRect.size.height))
        )
        os_unfair_lock_lock(&lock)
        guard let entry = resolveSurfaceLocked(for: window) else {
            os_unfair_lock_unlock(&lock)
            return false
        }
        let ownerKey = entry.key
        let wasActive = entry.active
        let prevTexId = entry.textureId
        entry.active = canActivate
        entry.textureId = canActivate ? textureId : -1
        entry.uvRect = clampedUv
        entry.pieces = canActivate ? [DirectPiece(textureId: textureId, dstNorm: CGRect(x: 0, y: 0, width: 1, height: 1), srcUv: clampedUv)] : []
        let buffered = self.latestBuffers[BufferKey(ownerKey: ownerKey, textureId: textureId)]?.buffer
            ?? SolunarCvTextureRegistryStore.shared.currentPixelBuffer(for: textureId, ownerKey: ownerKey)
        let metalView = entry.metalView
        let vc = entry.flutterVC
        if !canActivate {
            stopPullLink(entry)
            entry.hdrOutputActive = false
        }
        os_unfair_lock_unlock(&lock)

        DispatchQueue.main.async { [weak self, weak metalView, weak vc] in
            guard let self = self,
                  let metalView = metalView,
                  let vc = vc else { return }
            if canActivate {
                SolunarCvTextureRegistryStore.shared.bindOwner(vc.view.window, forTextureIds: [textureId], screen: vc.view.window?.screen)
                SolunarCvTextureRegistryStore.shared.updateDisplay(screen: vc.view.window?.screen, forOwner: vc.view.window)
                let bounds = vc.view.bounds
                let scale = vc.view.window?.backingScaleFactor
                    ?? NSScreen.main?.backingScaleFactor ?? 2.0
                let cocoaY = max(0.0, bounds.height - CGFloat(y) - CGFloat(height))
                let frame = NSRect(
                    x: CGFloat(x),
                    y: cocoaY,
                    width: CGFloat(width),
                    height: CGFloat(height)
                )
                metalView.frame = frame
                metalView.metalLayer.contentsScale = scale
                metalView.metalLayer.drawableSize = CGSize(
                    width: max(1.0, (CGFloat(width) * scale).rounded()),
                    height: max(1.0, (CGFloat(height) * scale).rounded())
                )
                metalView.isHidden = false
                vc.view.window?.backgroundColor = .black
                vc.backgroundColor = .clear
                if !wasActive || prevTexId != textureId {
                    let msg = String(format: "[SolunarDirectMetal] active=1 win=%p texId=%lld frame=%.0fx%.0f@%.1fx", vc.view.window ?? vc, textureId, width, height, scale)
                    NSLog("%@", msg)
                    SolunarFramePacer.emitLog(msg)
                }
                if let pb = buffered {
                    _ = self.present(pixelBuffer: pb, textureId: textureId, ownerKey: ownerKey)
                }
            } else {
                metalView.isHidden = true
                vc.backgroundColor = self.opaqueBgColor
                if wasActive {
                    let msg = String(format: "[SolunarDirectMetal] active=0 win=%p prevTexId=%lld", vc.view.window ?? vc, prevTexId)
                    NSLog("%@", msg)
                    SolunarFramePacer.emitLog(msg)
                }
                if prevTexId >= 0 {
                    SolunarCvTextureRegistryStore.shared.notifyFrameAvailable(textureId: prevTexId, ownerKey: ownerKey)
                }
            }
        }
        return canActivate
    }

    /// Configures multi-piece zero-overdraw Direct Metal composition on a single
    /// local monitor so 2+ non-overlapping remote displays share ONE Metal pass
    /// and run with per-monitor Adaptive Frame Pacing + per-piece HDR/tonemapping.
    func configurePieces(
        window: NSWindow? = nil,
        active: Bool,
        pieces: [DirectPiece],
        x: Double,
        y: Double,
        width: Double,
        height: Double
    ) -> Bool {
        let validPieces = pieces.filter {
            $0.textureId >= 0 && $0.dstNorm.width > 1e-4 && $0.dstNorm.height > 1e-4
                && $0.srcUv.width > 1e-4 && $0.srcUv.height > 1e-4
        }
        let canActivate = active && isReady && !validPieces.isEmpty && width > 1 && height > 1
        os_unfair_lock_lock(&lock)
        guard let entry = resolveSurfaceLocked(for: window) else {
            os_unfair_lock_unlock(&lock)
            return false
        }
        let ownerKey = entry.key
        let wasActive = entry.active
        let prevPieces = entry.pieces
        entry.active = canActivate
        entry.pieces = canActivate ? validPieces : []
        entry.textureId = canActivate ? validPieces[0].textureId : -1
        entry.uvRect = canActivate ? validPieces[0].srcUv : CGRect(x: 0, y: 0, width: 1, height: 1)
        if !canActivate {
            stopPullLink(entry)
            entry.hdrOutputActive = false
        }
        os_unfair_lock_unlock(&lock)

        DispatchQueue.main.async { [weak self, weak entry] in
            guard let self = self, let entry = entry,
                  let metalView = entry.metalView,
                  let vc = entry.flutterVC else { return }
            if canActivate {
                SolunarCvTextureRegistryStore.shared.bindOwner(vc.view.window, forTextureIds: validPieces.map { $0.textureId }, screen: vc.view.window?.screen)
                SolunarCvTextureRegistryStore.shared.updateDisplay(screen: vc.view.window?.screen, forOwner: vc.view.window)
                let bounds = vc.view.bounds
                let scale = vc.view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
                let cocoaY = max(0.0, bounds.height - CGFloat(y) - CGFloat(height))
                let frame = NSRect(x: CGFloat(x), y: cocoaY, width: CGFloat(width), height: CGFloat(height))
                metalView.frame = frame
                metalView.metalLayer.contentsScale = scale
                metalView.metalLayer.drawableSize = CGSize(
                    width: max(1.0, (CGFloat(width) * scale).rounded()),
                    height: max(1.0, (CGFloat(height) * scale).rounded())
                )
                metalView.isHidden = false
                vc.view.window?.backgroundColor = .black
                vc.backgroundColor = .clear
                if !wasActive || prevPieces != validPieces {
                    let msg = String(format: "[SolunarDirectMetal] active=1 win=%p pieces=%d frame=%.0fx%.0f@%.1fx", vc.view.window ?? vc, validPieces.count, width, height, scale)
                    NSLog("%@", msg)
                    SolunarFramePacer.emitLog(msg)
                }
                os_unfair_lock_lock(&self.lock)
                let canDrawNow = entry.active && !entry.renderInFlight
                if canDrawNow {
                    entry.renderInFlight = true
                }
                os_unfair_lock_unlock(&self.lock)
                if canDrawNow {
                    self.dispatchMultiPieceDraw(entry: entry)
                }
            } else {
                metalView.isHidden = true
                vc.backgroundColor = self.opaqueBgColor
                if wasActive {
                    let msg = String(format: "[SolunarDirectMetal] active=0 win=%p prevPieces=%d", vc.view.window ?? vc, prevPieces.count)
                    NSLog("%@", msg)
                    SolunarFramePacer.emitLog(msg)
                }
                for p in prevPieces {
                    SolunarCvTextureRegistryStore.shared.notifyFrameAvailable(textureId: p.textureId, ownerKey: ownerKey)
                }
            }
        }
        return canActivate
    }

    func isActive(for textureId: Int64, ownerKey: ObjectIdentifier? = nil) -> Bool {
        os_unfair_lock_lock(&lock)
        let activeForId = surfaces.values.contains { entry in
            entry.window != nil && entry.active
                && (entry.textureId == textureId || entry.pieces.contains(where: { $0.textureId == textureId }))
                && (ownerKey == nil || entry.key == ownerKey)
        }
        os_unfair_lock_unlock(&lock)
        return activeForId
    }

    func present(pixelBuffer: CVPixelBuffer, textureId: Int64, ownerKey: ObjectIdentifier? = nil) -> Bool {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let isNv12_8 = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let isBiPlanar444 = fmt == OSType(0x34343476) || fmt == OSType(0x34343466)
        let isBiPlanar444_10 = fmt == OSType(0x78343434) || fmt == OSType(0x78663434)
        let isP010 = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let isBiPlanar10 = isP010 || isBiPlanar444_10
        let isYuv444Planar = CVPixelBufferGetPlaneCount(pixelBuffer) == 3
            && self.yuv444Pipeline != nil
        let isBgra = fmt == kCVPixelFormatType_32BGRA
        if !isNv12_8 && !isBiPlanar444 && !isBiPlanar10 && !isYuv444Planar && !isBgra {
            return false
        }

        os_unfair_lock_lock(&lock)
        surfaces = surfaces.filter { $0.value.window != nil }
        let targets = surfaces.values.filter { entry in
            entry.active
                && (entry.textureId == textureId || entry.pieces.contains(where: { $0.textureId == textureId }))
                && (ownerKey == nil || entry.key == ownerKey)
        }
        guard !targets.isEmpty else {
            os_unfair_lock_unlock(&lock)
            return false
        }
        globalFrameSeq &+= 1
        let seq = globalFrameSeq
        for entry in targets {
            latestBuffers[BufferKey(ownerKey: entry.key, textureId: textureId)] = (pixelBuffer, seq)
        }
        var toDispatchSingle: [(SurfaceEntry, CGRect)] = []
        var toDispatchMulti: [SurfaceEntry] = []
        for entry in targets {
            if !entry.renderInFlight {
                entry.renderInFlight = true
                entry.needsRedraw = false
                entry.lastPresentedSeq = seq
                if entry.pieces.count > 1 {
                    toDispatchMulti.append(entry)
                } else {
                    toDispatchSingle.append((entry, entry.uvRect))
                }
            } else {
                entry.needsRedraw = true
            }
        }
        os_unfair_lock_unlock(&lock)

        let fullRange: UInt32 = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            || fmt == OSType(0x34343466)
            || fmt == OSType(0x78663434)) ? 1 : 0
        var isHdr10Pq = false
        if isBiPlanar10 {
            if let trc = CVBufferGetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil)?.takeUnretainedValue() {
                if CFEqual(trc, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) {
                    isHdr10Pq = true
                }
            }
        }

        for (entry, uvRect) in toDispatchSingle {
            dispatchSurfaceDraw(
                entry: entry,
                pixelBuffer: pixelBuffer,
                uvRect: uvRect,
                fullRange: fullRange,
                isNv12_8: isNv12_8,
                isBiPlanar444: isBiPlanar444 || isBiPlanar444_10,
                isP010: isP010,
                isBiPlanar10: isBiPlanar10,
                isYuv444Planar: isYuv444Planar,
                isHdr10Pq: isHdr10Pq
            )
        }
        for entry in toDispatchMulti {
            dispatchMultiPieceDraw(entry: entry)
        }
        return true
    }

    private func dispatchSurfaceDraw(
        entry: SurfaceEntry,
        pixelBuffer: CVPixelBuffer,
        uvRect: CGRect,
        fullRange: UInt32,
        isNv12_8: Bool,
        isBiPlanar444: Bool,
        isP010: Bool,
        isBiPlanar10: Bool,
        isYuv444Planar: Bool,
        isHdr10Pq: Bool
    ) {
        // Query per-screen EDR/HDR capability and live headroom so mixed XDR + SDR monitors
        // get their optimal pipeline (dynamic EDR headroom roll-off vs soft-shoulder SDR tonemap).
        let screenSupportsHdr: Bool = {
            if let scr = entry.window?.screen {
                return scr.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.05
            }
            return false
        }()
        let edrHeadroom: Float = {
            if let scr = entry.window?.screen {
                return max(Float(scr.maximumExtendedDynamicRangeColorComponentValue), 1.0)
            }
            return 1.0
        }()
        let useNativeHdr = isHdr10Pq && screenSupportsHdr && self.hdr10PqPipeline != nil
        let useTonemapHdr = isHdr10Pq && !useNativeHdr && self.hdr10PqTonemapPipeline != nil
        let useSdr10 = !useNativeHdr && isBiPlanar10 && self.nv12Pipeline10 != nil
            && (!useTonemapHdr || self.hdr10PqTonemapPipeline10 != nil)
        let chromaStr = (isBiPlanar444 || isYuv444Planar) ? "4:4:4" : ((isNv12_8 || isP010) ? "4:2:0" : "")
        os_unfair_lock_lock(&self.lock)
        entry.screenSupportsHdr = screenSupportsHdr
        entry.streamIsHdr10Pq = isHdr10Pq
        entry.hdrOutputActive = useNativeHdr
        if !chromaStr.isEmpty {
            entry.chroma = chromaStr
        }
        os_unfair_lock_unlock(&self.lock)

        entry.renderQueue.async { [weak self, weak entry] in
            guard let self = self, let entry = entry else { return }
            defer {
                self.finishSurfaceDraw(entry: entry)
            }
            guard let metalView = entry.metalView,
                  let queue = self.commandQueue,
                  let cache = self.textureCache,
                  let sampler = self.sampler else { return }
            let layer = metalView.metalLayer
            let targetFmt: MTLPixelFormat = useNativeHdr ? .rgba16Float : (useSdr10 ? .bgr10a2Unorm : .bgra8Unorm)
            if layer.pixelFormat != targetFmt {
                layer.pixelFormat = targetFmt
            }
            let targetColorSpace: CGColorSpace?
            if useNativeHdr {
                targetColorSpace = self.hdrColorSpace
            } else if useTonemapHdr {
                targetColorSpace = self.sdrP3ColorSpace ?? self.sdrSrgbColorSpace
            } else {
                targetColorSpace = self.targetSdrColorSpace(for: pixelBuffer)
            }
            if layer.colorspace !== targetColorSpace {
                layer.colorspace = targetColorSpace
            }
            guard let drawable = layer.nextDrawable(),
                  let cmdBuf = queue.makeCommandBuffer() else { return }

            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store

            guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return }
            let colorMatrix = self.detectYuvMatrixMode(for: pixelBuffer)
            var uniforms = SolunarDirectUniformsSwift(
                fullRange: fullRange,
                colorMatrix: colorMatrix,
                is10Bit: isBiPlanar10 ? 1 : 0,
                isP3: self.isDisplayP3(pixelBuffer) ? 1 : 0,
                uvX: Float(uvRect.origin.x),
                uvY: Float(uvRect.origin.y),
                uvW: Float(uvRect.size.width),
                uvH: Float(uvRect.size.height),
                edrHeadroom: edrHeadroom
            )

            var retainedTextures: [CVMetalTexture] = []
            if isNv12_8 || isBiPlanar444 || isBiPlanar10 {
                let chosenPipe: MTLRenderPipelineState?
                if useNativeHdr {
                    chosenPipe = self.hdr10PqPipeline
                } else if useTonemapHdr {
                    chosenPipe = useSdr10 ? self.hdr10PqTonemapPipeline10 : self.hdr10PqTonemapPipeline
                } else {
                    chosenPipe = useSdr10 ? self.nv12Pipeline10 : self.nv12Pipeline
                }
                guard let pipe = chosenPipe else {
                    enc.endEncoding()
                    return
                }
                let wY = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
                let hY = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
                let wUV = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
                let hUV = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
                let fmtY: MTLPixelFormat = isBiPlanar10 ? .r16Unorm : .r8Unorm
                let fmtUV: MTLPixelFormat = isBiPlanar10 ? .rg16Unorm : .rg8Unorm
                var cvTexY: CVMetalTexture?
                var cvTexUV: CVMetalTexture?
                let r1 = CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, pixelBuffer, nil, fmtY, wY, hY, 0, &cvTexY
                )
                let r2 = CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, pixelBuffer, nil, fmtUV, wUV, hUV, 1, &cvTexUV
                )
                guard r1 == kCVReturnSuccess, r2 == kCVReturnSuccess,
                      let cty = cvTexY, let ctuv = cvTexUV,
                      let ty = CVMetalTextureGetTexture(cty),
                      let tuv = CVMetalTextureGetTexture(ctuv) else {
                    enc.endEncoding()
                    return
                }
                retainedTextures.append(cty)
                retainedTextures.append(ctuv)
                enc.setRenderPipelineState(pipe)
                enc.setFragmentTexture(ty, index: 0)
                enc.setFragmentTexture(tuv, index: 1)
                enc.setFragmentSamplerState(sampler, index: 0)
                enc.setFragmentBytes(&uniforms, length: MemoryLayout<SolunarDirectUniformsSwift>.size, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            } else if isYuv444Planar {
                guard let pipe = self.yuv444Pipeline else {
                    enc.endEncoding()
                    return
                }
                let wY = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
                let hY = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
                let wU = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
                let hU = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
                let wV = CVPixelBufferGetWidthOfPlane(pixelBuffer, 2)
                let hV = CVPixelBufferGetHeightOfPlane(pixelBuffer, 2)
                var cvY: CVMetalTexture?
                var cvU: CVMetalTexture?
                var cvV: CVMetalTexture?
                let r1 = CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, wY, hY, 0, &cvY
                )
                let r2 = CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, wU, hU, 1, &cvU
                )
                let r3 = CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, wV, hV, 2, &cvV
                )
                guard r1 == kCVReturnSuccess, r2 == kCVReturnSuccess, r3 == kCVReturnSuccess,
                      let cty = cvY, let ctu = cvU, let ctv = cvV,
                      let ty = CVMetalTextureGetTexture(cty),
                      let tu = CVMetalTextureGetTexture(ctu),
                      let tv = CVMetalTextureGetTexture(ctv) else {
                    enc.endEncoding()
                    return
                }
                retainedTextures.append(cty)
                retainedTextures.append(ctu)
                retainedTextures.append(ctv)
                enc.setRenderPipelineState(pipe)
                enc.setFragmentTexture(ty, index: 0)
                enc.setFragmentTexture(tu, index: 1)
                enc.setFragmentTexture(tv, index: 2)
                enc.setFragmentSamplerState(sampler, index: 0)
                enc.setFragmentBytes(&uniforms, length: MemoryLayout<SolunarDirectUniformsSwift>.size, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            } else {
                guard let pipe = self.bgraPipeline else {
                    enc.endEncoding()
                    return
                }
                let w = CVPixelBufferGetWidth(pixelBuffer)
                let h = CVPixelBufferGetHeight(pixelBuffer)
                var cvTex: CVMetalTexture?
                let r = CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, pixelBuffer, nil, .bgra8Unorm, w, h, 0, &cvTex
                )
                guard r == kCVReturnSuccess,
                      let ct = cvTex,
                      let t = CVMetalTextureGetTexture(ct) else {
                    enc.endEncoding()
                    return
                }
                retainedTextures.append(ct)
                enc.setRenderPipelineState(pipe)
                enc.setFragmentTexture(t, index: 0)
                enc.setFragmentSamplerState(sampler, index: 0)
                enc.setFragmentBytes(&uniforms, length: MemoryLayout<SolunarDirectUniformsSwift>.size, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            enc.endEncoding()
            cmdBuf.addCompletedHandler { _ in
                _ = pixelBuffer
                _ = retainedTextures
            }
            cmdBuf.present(drawable)
            cmdBuf.commit()
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    private func dispatchMultiPieceDraw(entry: SurfaceEntry) {
        let screenSupportsHdr: Bool = {
            if let scr = entry.window?.screen {
                return scr.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.05
            }
            return false
        }()
        let edrHeadroom: Float = {
            if let scr = entry.window?.screen {
                return max(Float(scr.maximumExtendedDynamicRangeColorComponentValue), 1.0)
            }
            return 1.0
        }()
        os_unfair_lock_lock(&self.lock)
        let ownerKey = entry.key
        let pieces = entry.pieces
        var resolved: [(piece: DirectPiece, pb: CVPixelBuffer)] = []
        for piece in pieces {
            if let pb = self.latestBuffers[BufferKey(ownerKey: ownerKey, textureId: piece.textureId)]?.buffer
                ?? SolunarCvTextureRegistryStore.shared.currentPixelBuffer(for: piece.textureId, ownerKey: ownerKey) {
                resolved.append((piece, pb))
            }
        }
        os_unfair_lock_unlock(&self.lock)

        var anyHdr10Pq = false
        var anyBiPlanar10 = false
        var anyYuv444Planar = false
        var detectedChroma = ""
        for item in resolved {
            let fmt = CVPixelBufferGetPixelFormatType(item.pb)
            let isP010 = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            let isBiPlanar444 = fmt == OSType(0x34343476) || fmt == OSType(0x34343466)
            let isBiPlanar444_10 = fmt == OSType(0x78343434) || fmt == OSType(0x78663434)
            let isBiPlanar10 = isP010 || isBiPlanar444_10
            let isYuv444Planar = CVPixelBufferGetPlaneCount(item.pb) == 3 && self.yuv444Pipeline != nil
            if isYuv444Planar {
                anyYuv444Planar = true
            }
            if detectedChroma.isEmpty {
                detectedChroma = (isBiPlanar444 || isBiPlanar444_10 || isYuv444Planar) ? "4:4:4" : "4:2:0"
            }
            if isBiPlanar10 {
                anyBiPlanar10 = true
                if let trc = CVBufferGetAttachment(item.pb, kCVImageBufferTransferFunctionKey, nil)?.takeUnretainedValue(),
                   CFEqual(trc, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) {
                    anyHdr10Pq = true
                }
            }
        }

        let useNativeHdr = anyHdr10Pq && screenSupportsHdr && self.hdr10PqPipeline != nil
        let useSdr10 = !useNativeHdr && anyBiPlanar10 && self.nv12Pipeline10 != nil && self.bgraPipeline10 != nil
            && (!anyHdr10Pq || self.hdr10PqTonemapPipeline10 != nil)
            && (!anyYuv444Planar || self.yuv444Pipeline10 != nil)
        os_unfair_lock_lock(&self.lock)
        entry.screenSupportsHdr = screenSupportsHdr
        entry.streamIsHdr10Pq = anyHdr10Pq
        entry.hdrOutputActive = useNativeHdr
        if !detectedChroma.isEmpty {
            entry.chroma = detectedChroma
        }
        os_unfair_lock_unlock(&self.lock)

        entry.renderQueue.async { [weak self, weak entry] in
            guard let self = self, let entry = entry else { return }
            defer {
                self.finishSurfaceDraw(entry: entry)
            }
            guard !resolved.isEmpty,
                  let metalView = entry.metalView,
                  let queue = self.commandQueue,
                  let cache = self.textureCache,
                  let sampler = self.sampler else { return }
            let layer = metalView.metalLayer
            let targetFmt: MTLPixelFormat = useNativeHdr ? .rgba16Float : (useSdr10 ? .bgr10a2Unorm : .bgra8Unorm)
            if layer.pixelFormat != targetFmt {
                layer.pixelFormat = targetFmt
            }
            let allSdrP3 = !resolved.isEmpty && resolved.allSatisfy { self.isDisplayP3($0.pb) }
            let targetColorSpace: CGColorSpace?
            if useNativeHdr {
                targetColorSpace = self.hdrColorSpace
            } else if anyHdr10Pq || allSdrP3 {
                targetColorSpace = self.sdrP3ColorSpace ?? self.sdrSrgbColorSpace
            } else {
                targetColorSpace = self.sdrSrgbColorSpace
            }
            if layer.colorspace !== targetColorSpace {
                layer.colorspace = targetColorSpace
            }
            guard let drawable = layer.nextDrawable(),
                  let cmdBuf = queue.makeCommandBuffer() else { return }

            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
            pass.colorAttachments[0].storeAction = .store

            guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return }
            let drawW = Double(drawable.texture.width)
            let drawH = Double(drawable.texture.height)

            var retainedTextures: [CVMetalTexture] = []
            for item in resolved {
                let piece = item.piece
                let pb = item.pb
                let vpX = max(0.0, min(drawW, Double(piece.dstNorm.origin.x) * drawW))
                let vpY = max(0.0, min(drawH, Double(piece.dstNorm.origin.y) * drawH))
                let vpW = max(1.0, min(drawW - vpX, Double(piece.dstNorm.size.width) * drawW))
                let vpH = max(1.0, min(drawH - vpY, Double(piece.dstNorm.size.height) * drawH))
                enc.setViewport(MTLViewport(originX: vpX, originY: vpY, width: vpW, height: vpH, znear: 0, zfar: 1))

                let fmt = CVPixelBufferGetPixelFormatType(pb)
                let isNv12_8 = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                    || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                let isBiPlanar444 = fmt == OSType(0x34343476) || fmt == OSType(0x34343466)
                let isBiPlanar444_10 = fmt == OSType(0x78343434) || fmt == OSType(0x78663434)
                let isP010 = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                    || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                let isBiPlanar10 = isP010 || isBiPlanar444_10
                let isYuv444Planar = CVPixelBufferGetPlaneCount(pb) == 3 && self.yuv444Pipeline != nil
                let fullRange: UInt32 = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                    || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                    || fmt == OSType(0x34343466)
                    || fmt == OSType(0x78663434)) ? 1 : 0
                var pieceIsHdr10Pq = false
                if isBiPlanar10,
                   let trc = CVBufferGetAttachment(pb, kCVImageBufferTransferFunctionKey, nil)?.takeUnretainedValue(),
                   CFEqual(trc, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) {
                    pieceIsHdr10Pq = true
                }
                let colorMatrix = self.detectYuvMatrixMode(for: pb)
                var uniforms = SolunarDirectUniformsSwift(
                    fullRange: fullRange,
                    colorMatrix: colorMatrix,
                    is10Bit: isBiPlanar10 ? 1 : 0,
                    isP3: self.isDisplayP3(pb) ? 1 : 0,
                    uvX: Float(piece.srcUv.origin.x),
                    uvY: Float(piece.srcUv.origin.y),
                    uvW: Float(piece.srcUv.size.width),
                    uvH: Float(piece.srcUv.size.height),
                    edrHeadroom: edrHeadroom
                )

                if isNv12_8 || isBiPlanar444 || isBiPlanar10 {
                    let chosenPipe: MTLRenderPipelineState?
                    if pieceIsHdr10Pq {
                        chosenPipe = useNativeHdr ? self.hdr10PqPipeline : (useSdr10 ? self.hdr10PqTonemapPipeline10 : self.hdr10PqTonemapPipeline)
                    } else {
                        chosenPipe = useNativeHdr ? (self.nv12EdrPipeline ?? self.nv12Pipeline) : (useSdr10 ? self.nv12Pipeline10 : self.nv12Pipeline)
                    }
                    guard let pipe = chosenPipe else { continue }
                    let wY = CVPixelBufferGetWidthOfPlane(pb, 0)
                    let hY = CVPixelBufferGetHeightOfPlane(pb, 0)
                    let wUV = CVPixelBufferGetWidthOfPlane(pb, 1)
                    let hUV = CVPixelBufferGetHeightOfPlane(pb, 1)
                    let fmtY: MTLPixelFormat = isBiPlanar10 ? .r16Unorm : .r8Unorm
                    let fmtUV: MTLPixelFormat = isBiPlanar10 ? .rg16Unorm : .rg8Unorm
                    var cvTexY: CVMetalTexture?
                    var cvTexUV: CVMetalTexture?
                    let r1 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, fmtY, wY, hY, 0, &cvTexY)
                    let r2 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, fmtUV, wUV, hUV, 1, &cvTexUV)
                    guard r1 == kCVReturnSuccess, r2 == kCVReturnSuccess,
                          let cty = cvTexY, let ctuv = cvTexUV,
                          let ty = CVMetalTextureGetTexture(cty),
                          let tuv = CVMetalTextureGetTexture(ctuv) else { continue }
                    retainedTextures.append(cty)
                    retainedTextures.append(ctuv)
                    enc.setRenderPipelineState(pipe)
                    enc.setFragmentTexture(ty, index: 0)
                    enc.setFragmentTexture(tuv, index: 1)
                    enc.setFragmentSamplerState(sampler, index: 0)
                    enc.setFragmentBytes(&uniforms, length: MemoryLayout<SolunarDirectUniformsSwift>.size, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                } else if isYuv444Planar {
                    guard let pipe = useNativeHdr ? (self.yuv444EdrPipeline ?? self.yuv444Pipeline) : (useSdr10 ? self.yuv444Pipeline10 : self.yuv444Pipeline) else { continue }
                    let wY = CVPixelBufferGetWidthOfPlane(pb, 0)
                    let hY = CVPixelBufferGetHeightOfPlane(pb, 0)
                    let wU = CVPixelBufferGetWidthOfPlane(pb, 1)
                    let hU = CVPixelBufferGetHeightOfPlane(pb, 1)
                    let wV = CVPixelBufferGetWidthOfPlane(pb, 2)
                    let hV = CVPixelBufferGetHeightOfPlane(pb, 2)
                    var cvY: CVMetalTexture?
                    var cvU: CVMetalTexture?
                    var cvV: CVMetalTexture?
                    let r1 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, .r8Unorm, wY, hY, 0, &cvY)
                    let r2 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, .r8Unorm, wU, hU, 1, &cvU)
                    let r3 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, .r8Unorm, wV, hV, 2, &cvV)
                    guard r1 == kCVReturnSuccess, r2 == kCVReturnSuccess, r3 == kCVReturnSuccess,
                          let cty = cvY, let ctu = cvU, let ctv = cvV,
                          let ty = CVMetalTextureGetTexture(cty),
                          let tu = CVMetalTextureGetTexture(ctu),
                          let tv = CVMetalTextureGetTexture(ctv) else { continue }
                    retainedTextures.append(cty)
                    retainedTextures.append(ctu)
                    retainedTextures.append(ctv)
                    enc.setRenderPipelineState(pipe)
                    enc.setFragmentTexture(ty, index: 0)
                    enc.setFragmentTexture(tu, index: 1)
                    enc.setFragmentTexture(tv, index: 2)
                    enc.setFragmentSamplerState(sampler, index: 0)
                    enc.setFragmentBytes(&uniforms, length: MemoryLayout<SolunarDirectUniformsSwift>.size, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                } else {
                    guard let pipe = useNativeHdr ? (self.bgraEdrPipeline ?? self.bgraPipeline) : (useSdr10 ? self.bgraPipeline10 : self.bgraPipeline) else { continue }
                    let w = CVPixelBufferGetWidth(pb)
                    let h = CVPixelBufferGetHeight(pb)
                    var cvTex: CVMetalTexture?
                    let r = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, .bgra8Unorm, w, h, 0, &cvTex)
                    guard r == kCVReturnSuccess,
                          let ct = cvTex,
                          let t = CVMetalTextureGetTexture(ct) else { continue }
                    retainedTextures.append(ct)
                    enc.setRenderPipelineState(pipe)
                    enc.setFragmentTexture(t, index: 0)
                    enc.setFragmentSamplerState(sampler, index: 0)
                    enc.setFragmentBytes(&uniforms, length: MemoryLayout<SolunarDirectUniformsSwift>.size, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                }
            }
            enc.endEncoding()
            let retainedBuffers = resolved.map { $0.pb }
            cmdBuf.addCompletedHandler { _ in
                _ = retainedBuffers
                _ = retainedTextures
            }
            cmdBuf.present(drawable)
            cmdBuf.commit()
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    /// Completes an in-flight draw and immediately re-dispatches if a newer
    /// paced frame arrived while the previous GPU pass was busy, preventing
    /// silent frame drops and micro-stutter on multi-piece or high-Hz surfaces.
    private func finishSurfaceDraw(entry: SurfaceEntry) {
        os_unfair_lock_lock(&self.lock)
        guard entry.active && entry.needsRedraw && entry.window != nil else {
            entry.renderInFlight = false
            entry.needsRedraw = false
            os_unfair_lock_unlock(&self.lock)
            return
        }
        entry.needsRedraw = false
        let isMulti = entry.pieces.count > 1
        let uvRect = entry.uvRect
        let texId = entry.textureId
        let ownerKey = entry.key
        let pendingPb: CVPixelBuffer? = isMulti ? nil : self.latestBuffers[BufferKey(ownerKey: ownerKey, textureId: texId)]?.buffer
        os_unfair_lock_unlock(&self.lock)

        if isMulti {
            self.dispatchMultiPieceDraw(entry: entry)
            return
        }
        guard let pixelBuffer = pendingPb else {
            os_unfair_lock_lock(&self.lock)
            entry.renderInFlight = false
            os_unfair_lock_unlock(&self.lock)
            return
        }
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let isNv12_8 = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let isBiPlanar444 = fmt == OSType(0x34343476) || fmt == OSType(0x34343466)
        let isBiPlanar444_10 = fmt == OSType(0x78343434) || fmt == OSType(0x78663434)
        let isP010 = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let isBiPlanar10 = isP010 || isBiPlanar444_10
        let isYuv444Planar = CVPixelBufferGetPlaneCount(pixelBuffer) == 3
            && self.yuv444Pipeline != nil
        let fullRange: UInt32 = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            || fmt == OSType(0x34343466)
            || fmt == OSType(0x78663434)) ? 1 : 0
        var isHdr10Pq = false
        if isBiPlanar10,
           let trc = CVBufferGetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil)?.takeUnretainedValue(),
           CFEqual(trc, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) {
            isHdr10Pq = true
        }
        self.dispatchSurfaceDraw(
            entry: entry,
            pixelBuffer: pixelBuffer,
            uvRect: uvRect,
            fullRange: fullRange,
            isNv12_8: isNv12_8,
            isBiPlanar444: isBiPlanar444 || isBiPlanar444_10,
            isP010: isP010,
            isBiPlanar10: isBiPlanar10,
            isYuv444Planar: isYuv444Planar,
            isHdr10Pq: isHdr10Pq
        )
    }
}

/// Low-latency gaming-grade adaptive VSync frame pacer for macOS display-sync delivery.
/// Eliminates sawtooth drops and VSync-thread GPU stalls by pre-converting display buffers
/// before enqueue and delivering 1:1 on CVDisplayLink ticks with self-locking phase cushion.
final class SolunarFramePacer {
    private typealias LogStatsFn = @convention(c) (UnsafePointer<CChar>) -> Void
    private static let rustLogFn: LogStatsFn? = {
        if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "solunar_log_pacer_stats") {
            return unsafeBitCast(sym, to: LogStatsFn.self)
        }
        return nil
    }()

    private typealias IsDebugModeFn = @convention(c) () -> Int32
    private static let rustIsDebugFn: IsDebugModeFn? = {
        if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "solunar_is_debug_mode") {
            return unsafeBitCast(sym, to: IsDebugModeFn.self)
        }
        return nil
    }()

    static var isDebugMode: Bool {
        return rustIsDebugFn?() != 0
    }

    private struct SolunarPhaseConfigC {
        var scene_policy: UInt32
        var fps_mode: UInt32
        var target_fps: Float
        var min_fps: Float
        var max_pacing_buffer_us: UInt32
        var width: UInt32
        var height: UInt32
        var is_10bit: UInt8
        var _pad0: UInt8 = 0
        var _pad1: UInt8 = 0
        var _pad2: UInt8 = 0
    }

    private struct SolunarPhaseClientObsC {
        var capture_ts_us: UInt64
        var client_ready_ts_us: UInt64
        var decode_us: UInt32
        var render_us: UInt32
        var vsync_period_us: UInt32
        var vsync_phase_err_us: Int32
        var input_event_count: UInt32
        var drag_velocity: Float
        var missed_vsync: UInt8
        var gamepad_active: UInt8
        var _pad0: UInt8 = 0
        var _pad1: UInt8 = 0
    }

    private struct SolunarPhaseClientDecisionC {
        var pacing_buffer_us: UInt32 = 0
        var max_display_delay: UInt32 = 0
        var interact_prob: Float = 0
        var cvar_jitter_us: UInt32 = 0
        var has_feedback: UInt8 = 0
        var feedback_bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                             UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                             UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
        var _pad: UInt8 = 0
    }

    private typealias PhaseNewFn = @convention(c) (UnsafeRawPointer?) -> UnsafeMutableRawPointer?
    private typealias PhaseFreeFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias PhaseUpdateConfigFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?) -> Void
    private typealias PhaseStepFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?, UnsafeMutableRawPointer?) -> Int32
    private typealias PhaseSubmitFbFn = @convention(c) (UnsafePointer<UInt8>?, Int) -> Void
    private typealias PhaseGetTimingFn = @convention(c) (UnsafeMutablePointer<UInt64>?, UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?) -> Int32
    private typealias PhaseGetConfigFn = @convention(c) (UnsafeMutableRawPointer?) -> UInt64

    private static let phaseNewFn: PhaseNewFn? = {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "solunar_phase_pacer_new").map { unsafeBitCast($0, to: PhaseNewFn.self) }
    }()
    private static let phaseFreeFn: PhaseFreeFn? = {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "solunar_phase_pacer_free").map { unsafeBitCast($0, to: PhaseFreeFn.self) }
    }()
    private static let phaseUpdateConfigFn: PhaseUpdateConfigFn? = {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "solunar_phase_pacer_update_config").map { unsafeBitCast($0, to: PhaseUpdateConfigFn.self) }
    }()
    private static let phaseStepFn: PhaseStepFn? = {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "solunar_phase_pacer_step").map { unsafeBitCast($0, to: PhaseStepFn.self) }
    }()
    private static let phaseSubmitFbFn: PhaseSubmitFbFn? = {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "solunar_phase_submit_client_feedback").map { unsafeBitCast($0, to: PhaseSubmitFbFn.self) }
    }()
    private static let phaseGetTimingFn: PhaseGetTimingFn? = {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "solunar_phase_get_latest_frame_timing").map { unsafeBitCast($0, to: PhaseGetTimingFn.self) }
    }()
    private static let phaseGetConfigFn: PhaseGetConfigFn? = {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "solunar_phase_get_client_config").map { unsafeBitCast($0, to: PhaseGetConfigFn.self) }
    }()

    private static var globalLock = os_unfair_lock_s()
    private static var _globalEnabled: Bool = false

    // Lightweight lock-protected input activity telemetry for Solunar-Phase 2.0
    // intent estimation (works in both windowed and fullscreen modes).
    private static var inputLock = os_unfair_lock_s()
    private static var pendingInputEvents: UInt32 = 0
    private static var pendingDragVelocity: Float = 0.0
    private static var lastDragActiveTime: CFTimeInterval = 0.0
    private static var lastGamepadActiveTime: CFTimeInterval = 0.0
    private static var inputMonitor: Any?

    static func installInputMonitorIfNeeded() {
        assert(Thread.isMainThread, "installInputMonitorIfNeeded must run on main thread")
        guard inputMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown
        ]
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            let now = CACurrentMediaTime()
            switch event.type {
            case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                let dist = hypot(Double(event.deltaX), Double(event.deltaY))
                let vel = Float(min(2.0, max(0.35, dist / 20.0)))
                os_unfair_lock_lock(&inputLock)
                pendingInputEvents = pendingInputEvents &+ 1
                if vel > pendingDragVelocity { pendingDragVelocity = vel }
                lastDragActiveTime = now
                os_unfair_lock_unlock(&inputLock)
            case .mouseMoved:
                let dist = hypot(Double(event.deltaX), Double(event.deltaY))
                if dist >= 0.5 {
                    os_unfair_lock_lock(&inputLock)
                    pendingInputEvents = pendingInputEvents &+ 1
                    os_unfair_lock_unlock(&inputLock)
                }
            default:
                os_unfair_lock_lock(&inputLock)
                pendingInputEvents = pendingInputEvents &+ 1
                os_unfair_lock_unlock(&inputLock)
            }
            return event
        }
    }

    static func notifyGamepadActivity() {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(&inputLock)
        pendingInputEvents = pendingInputEvents &+ 1
        lastGamepadActiveTime = now
        os_unfair_lock_unlock(&inputLock)
    }

    private static func consumeInputSnapshot(now: CFTimeInterval) -> (events: UInt32, dragVel: Float, gamepadActive: UInt8) {
        os_unfair_lock_lock(&inputLock)
        let events = pendingInputEvents
        var dragVel = pendingDragVelocity
        let dragAge = now - lastDragActiveTime
        let gpAge = now - lastGamepadActiveTime
        pendingInputEvents = 0
        pendingDragVelocity = 0.0
        os_unfair_lock_unlock(&inputLock)
        if lastDragActiveTime > 0 && dragAge >= 0 && dragAge < 0.12 {
            dragVel = max(dragVel, 0.35)
        }
        let gpActive: UInt8 = (lastGamepadActiveTime > 0 && gpAge >= 0 && gpAge < 0.35) ? 1 : 0
        return (events, dragVel, gpActive)
    }

    static var globalEnabled: Bool {
        os_unfair_lock_lock(&globalLock)
        let v = _globalEnabled
        os_unfair_lock_unlock(&globalLock)
        return v
    }

    static func setGlobalEnabled(_ enabled: Bool) {
        os_unfair_lock_lock(&globalLock)
        _globalEnabled = enabled
        os_unfair_lock_unlock(&globalLock)
    }

    static func emitLog(_ line: String) {
        if let fn = rustLogFn {
            line.withCString { fn($0) }
        } else {
            NSLog("[FramePacer] %@", line)
        }
    }

    private struct QueuedFrame {
        let buffer: CVPixelBuffer
        let arrivalTime: CFTimeInterval
        let captureTsUs: UInt64
    }

    private let onDeliver: (CVPixelBuffer) -> Void
    private let lifecycleQueue = DispatchQueue(label: "com.solunar.framepacer.lifecycle", qos: .userInteractive)
    private var lock = os_unfair_lock_s()
    private var queue: [QueuedFrame] = []
    private var displayLink: CVDisplayLink?
    private var currentDisplayId: CGDirectDisplayID = 0
    private var isRunning: Bool = false
    private var isShutdown: Bool = false

    // Adaptive cadence & timing state
    private var refreshPeriodSec: CFTimeInterval = 1.0 / 60.0
    private var measuredPeriodSec: CFTimeInterval = 1.0 / 60.0
    private var lastVsyncTime: CFTimeInterval = 0
    private var lastArrivalTime: CFTimeInterval = 0
    private var hasCaptureClockOffset: Bool = false
    private var captureClockOffsetSec: Double = 0.0
    private var recentDts: [Double] = []
    private var recentDtSum: Double = 0
    private var emaInterval: CFTimeInterval = 1.0 / 60.0
    private var jitterEnvelope: CFTimeInterval = 0.001
    private var lastBaseCadence: CFTimeInterval = 1.0 / 60.0
    private var lockedDivisor: Double = 0
    private var emaQueueDepth: Double = 0
    private var vsyncTicksRemaining: Int = 0
    private var driftCooldownFrames: Int = 0
    private var fracVsyncPhase: Double = 1.0
    private var oversamplePhase: Double = 1.0
    private var consecutiveTwoCount: Int = 0
    private var phasePacer: UnsafeMutableRawPointer?
    private var phaseCushionFrames: Double = 0.0
    private var phaseInteractProb: Float = 0.0
    private var phaseHasDecision: Bool = false
    private var phaseConfigGen: UInt64 = 0

    // 2-second lightweight telemetry window (active in both ON and OFF modes)
    private var statsWindowStart: CFTimeInterval = 0
    private var statsInCount: Int = 0
    private var statsOutCount: Int = 0
    private var statsDrops: Int = 0
    private var statsRepeats: Int = 0
    private var statsMaxQ: Int = 0
    private var statsLastDelTime: CFTimeInterval = 0
    private var statsArrIntervalsMs: [Double] = []
    private var statsDelIntervalsMs: [Double] = []

    private let maxQueueCapacity = 14
    private let cadenceWindowSize = 72
    private let idleSleepTimeoutSec: CFTimeInterval = 1.5
    private let statsReportIntervalSec: CFTimeInterval = 2.0

    init(onDeliver: @escaping (CVPixelBuffer) -> Void) {
        self.onDeliver = onDeliver
        self.queue.reserveCapacity(15)
        self.recentDts.reserveCapacity(72)
        self.statsArrIntervalsMs.reserveCapacity(512)
        self.statsDelIntervalsMs.reserveCapacity(512)
    }

    deinit {
        shutdown()
    }

    private func updateCaptureClockOffsetLocked(captureTsUs: UInt64, now: CFTimeInterval) {
        guard captureTsUs > 0 else { return }
        let capSec = Double(captureTsUs) * 1e-6
        let rawOffset = now - capSec
        if !hasCaptureClockOffset || abs(rawOffset - captureClockOffsetSec) > 2.0 {
            captureClockOffsetSec = rawOffset
            hasCaptureClockOffset = true
        } else if rawOffset < captureClockOffsetSec {
            captureClockOffsetSec = captureClockOffsetSec * 0.5 + rawOffset * 0.5
        } else {
            captureClockOffsetSec += (rawOffset - captureClockOffsetSec) * 0.0005
        }
    }

    private func effectiveFrameAgeLocked(_ qf: QueuedFrame, now: CFTimeInterval) -> CFTimeInterval {
        let arrAge = max(0.0, now - qf.arrivalTime)
        if qf.captureTsUs > 0 && hasCaptureClockOffset {
            let transitAge = max(0.0, now - (Double(qf.captureTsUs) * 1e-6 + captureClockOffsetSec))
            return max(arrAge, transitAge)
        }
        return arrAge
    }

    private func computeBaseCadenceLocked(period: CFTimeInterval) -> CFTimeInterval {
        guard period > 0 else { return 1.0 / 60.0 }
        let rawInterval = (recentDts.count >= 4) ? emaInterval : period
        let sourceInterval = max(period, rawInterval)
        let ratio = sourceInterval / period
        if ratio <= 1.08 {
            lockedDivisor = 1.0
            return period
        }
        if lockedDivisor >= 2.0 && lockedDivisor <= 8.0 {
            if abs(ratio - lockedDivisor) <= 0.14 * lockedDivisor {
                return lockedDivisor * period
            }
            lockedDivisor = 0
        }
        let nearestK = ratio.rounded()
        if nearestK >= 2.0 && nearestK <= 8.0 && abs(ratio - nearestK) <= 0.08 * nearestK {
            lockedDivisor = nearestK
            return nearestK * period
        }
        lockedDivisor = 0
        return sourceInterval
    }

    private func computeTargetCushionLocked(baseCadence: CFTimeInterval) -> Double {
        if jitterEnvelope >= 0.022 || jitterEnvelope >= baseCadence * 2.2 {
            return 4.0
        }
        if jitterEnvelope >= 0.015 || jitterEnvelope >= baseCadence * 1.5 {
            return 3.0
        }
        if jitterEnvelope >= 0.010 || jitterEnvelope >= baseCadence * 1.0 {
            return 2.25
        }
        if jitterEnvelope >= 0.006 || jitterEnvelope >= baseCadence * 0.65 {
            return 1.5
        }
        if jitterEnvelope >= 0.003 || jitterEnvelope >= baseCadence * 0.30 {
            return 1.0
        }
        return 0.5
    }

    private func computePacedInterval(
        baseCadence: CFTimeInterval,
        period: CFTimeInterval,
        smoothedQueueDepth: Double,
        targetCushion: Double
    ) -> CFTimeInterval {
        let error = smoothedQueueDepth - targetCushion
        var paced = baseCadence
        if error > 1.0 {
            let nudge = min(0.04, (error - 1.0) * 0.02)
            paced = baseCadence * (1.0 - nudge)
        } else if error < -1.0 {
            let nudge = min(0.04, (-error - 1.0) * 0.02)
            paced = baseCadence * (1.0 + nudge)
        }
        return max(period, paced)
    }

    private func scheduleNextDeliveryLocked(targetCushion: Double) {
        if driftCooldownFrames > 0 {
            driftCooldownFrames -= 1
        }
        if lockedDivisor >= 1.0 {
            var k = max(1, Int(lockedDivisor.rounded()))
            let err = emaQueueDepth - targetCushion
            if driftCooldownFrames == 0 {
                if err > 1.5 && k > 1 {
                    k -= 1
                    driftCooldownFrames = 24
                } else if err < -1.5 {
                    k += 1
                    driftCooldownFrames = 24
                }
            }
            vsyncTicksRemaining = k
            fracVsyncPhase = 0.0
        } else {
            vsyncTicksRemaining = 0
            if fracVsyncPhase >= 1.0 {
                fracVsyncPhase -= 1.0
                if fracVsyncPhase >= 1.0 {
                    fracVsyncPhase = 0.0
                }
            }
        }
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
        return sorted[idx]
    }

    private func maybeFlushStatsLocked(now: CFTimeInterval, enabled: Bool) -> String? {
        if statsWindowStart == 0 {
            statsWindowStart = now
            return nil
        }
        let elapsed = now - statsWindowStart
        guard elapsed >= statsReportIntervalSec else { return nil }
        defer {
            statsWindowStart = now
            statsInCount = 0
            statsOutCount = 0
            statsDrops = 0
            statsRepeats = 0
            statsMaxQ = 0
            statsArrIntervalsMs.removeAll(keepingCapacity: true)
            statsDelIntervalsMs.removeAll(keepingCapacity: true)
        }
        guard Self.isDebugMode, (statsInCount > 0 || statsOutCount > 0) else { return nil }
        let arrSorted = statsArrIntervalsMs.sorted()
        let delSorted = statsDelIntervalsMs.sorted()
        let inFps = Double(statsInCount) / elapsed
        let outFps = Double(statsOutCount) / elapsed
        let hz = refreshPeriodSec > 0 ? Int((1.0 / refreshPeriodSec).rounded()) : 60
        let arrP50 = Self.percentile(arrSorted, 0.50)
        let arrP95 = Self.percentile(arrSorted, 0.95)
        let arrMax = arrSorted.last ?? 0
        let delP50 = Self.percentile(delSorted, 0.50)
        let delP95 = Self.percentile(delSorted, 0.95)
        let delMax = delSorted.last ?? 0
        return String(
            format: "macOS pacer=%d hz=%d in=%.1ffps out=%.1ffps arr_ms(p50=%.2f p95=%.2f max=%.2f) del_ms(p50=%.2f p95=%.2f max=%.2f) drops=%d repeats=%d q_max=%d jit=%.2fms cad=%.2fms ip=%.2f",
            enabled ? 1 : 0, hz, inFps, outFps,
            arrP50, arrP95, arrMax,
            delP50, delP95, delMax,
            statsDrops, statsRepeats, statsMaxQ,
            jitterEnvelope * 1000.0, lastBaseCadence * 1000.0,
            phaseInteractProb
        )
    }

    /// Records telemetry for direct bypass deliveries when Frame Pacer is OFF.
    func recordBypassDelivery() {
        let now = CACurrentMediaTime()
        var logLine: String?
        os_unfair_lock_lock(&lock)
        if lastArrivalTime > 0 {
            let dt = now - lastArrivalTime
            if dt >= 0.0002 && dt <= 0.5 {
                statsArrIntervalsMs.append(dt * 1000.0)
            }
        }
        lastArrivalTime = now
        if statsLastDelTime > 0 {
            let dt = now - statsLastDelTime
            if dt >= 0.0002 && dt <= 0.5 {
                statsDelIntervalsMs.append(dt * 1000.0)
            }
        }
        statsLastDelTime = now
        statsInCount += 1
        statsOutCount += 1
        logLine = maybeFlushStatsLocked(now: now, enabled: false)
        os_unfair_lock_unlock(&lock)
        if let line = logLine {
            Self.emitLog(line)
        }
    }

    func updateDisplay(screen: NSScreen?) {
        var newPeriod: CFTimeInterval = 1.0 / 60.0
        var newDisplayId: CGDirectDisplayID = 0

        if let screen = screen {
            if #available(macOS 12.0, *) {
                let fps = Double(screen.maximumFramesPerSecond)
                if fps >= 30.0 && fps <= 480.0 {
                    newPeriod = 1.0 / fps
                }
            }
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                newDisplayId = CGDirectDisplayID(num.uint32Value)
            }
        }

        var linkToUpdate: CVDisplayLink?
        os_unfair_lock_lock(&lock)
        refreshPeriodSec = newPeriod
        if newDisplayId != 0 && newDisplayId != currentDisplayId {
            currentDisplayId = newDisplayId
            linkToUpdate = displayLink
        }
        os_unfair_lock_unlock(&lock)

        if let link = linkToUpdate, newDisplayId != 0 {
            lifecycleQueue.async {
                CVDisplayLinkSetCurrentCGDisplay(link, newDisplayId)
            }
        }
    }

    private func ensurePhasePacerLocked(period: CFTimeInterval) {
        if phasePacer != nil { return }
        guard let createFn = Self.phaseNewFn else { return }
        let hz = period > 0 ? (1.0 / period) : 60.0
        var cfg = SolunarPhaseConfigC(
            scene_policy: 1,
            fps_mode: 0,
            target_fps: Float(min(480.0, max(30.0, hz))),
            min_fps: 24.0,
            max_pacing_buffer_us: 45_000,
            width: 1920,
            height: 1080,
            is_10bit: 0
        )
        if let getCfgFn = Self.phaseGetConfigFn {
            var liveCfg = cfg
            let gen = withUnsafeMutablePointer(to: &liveCfg) { getCfgFn(UnsafeMutableRawPointer($0)) }
            if gen > 0 {
                if liveCfg.target_fps < 15.0 {
                    liveCfg.target_fps = cfg.target_fps
                }
                cfg = liveCfg
                phaseConfigGen = gen
            }
        }
        phasePacer = withUnsafePointer(to: &cfg) { createFn(UnsafeRawPointer($0)) }
    }

    private func syncPhaseConfigLocked(ptr: UnsafeMutableRawPointer, period: CFTimeInterval) {
        guard let getCfgFn = Self.phaseGetConfigFn, let updateFn = Self.phaseUpdateConfigFn else { return }
        let curGen = getCfgFn(nil)
        if curGen == 0 || curGen == phaseConfigGen { return }
        var cfg = SolunarPhaseConfigC(
            scene_policy: 1,
            fps_mode: 0,
            target_fps: Float(min(480.0, max(30.0, period > 0 ? (1.0 / period) : 60.0))),
            min_fps: 24.0,
            max_pacing_buffer_us: 45_000,
            width: 1920,
            height: 1080,
            is_10bit: 0
        )
        let fetchedGen = withUnsafeMutablePointer(to: &cfg) { getCfgFn(UnsafeMutableRawPointer($0)) }
        if fetchedGen > 0 {
            if cfg.target_fps < 15.0 {
                let hz = period > 0 ? (1.0 / period) : 60.0
                cfg.target_fps = Float(min(480.0, max(30.0, hz)))
            }
            withUnsafePointer(to: &cfg) { updateFn(ptr, UnsafeRawPointer($0)) }
            phaseConfigGen = fetchedGen
        }
    }

    private static func extractFeedbackBytes(_ dec: SolunarPhaseClientDecisionC) -> [UInt8] {
        let b = dec.feedback_bytes
        return [b.0, b.1, b.2, b.3, b.4, b.5, b.6, b.7, b.8, b.9, b.10,
                b.11, b.12, b.13, b.14, b.15, b.16, b.17, b.18, b.19, b.20, b.21]
    }

    private static func submitPhaseFeedback(_ bytes: [UInt8]) {
        guard let fn = phaseSubmitFbFn, bytes.count == 22 else { return }
        bytes.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                fn(base, 22)
            }
        }
    }

    func enqueue(_ buffer: CVPixelBuffer) {
        let now = CACurrentMediaTime()
        var linkToStart: CVDisplayLink?
        var needCreateLink = false
        var targetDisplayId: CGDirectDisplayID = 0
        var feedbackToSend: [UInt8]?

        os_unfair_lock_lock(&lock)
        if isShutdown {
            os_unfair_lock_unlock(&lock)
            return
        }

        let period = measuredPeriodSec > 0 ? measuredPeriodSec : refreshPeriodSec
        let dt = lastArrivalTime > 0 ? (now - lastArrivalTime) : 0
        let vfrIdleThreshold = max(period * 4.0, 0.075)
        let hardIdleThreshold = max(period * 6.0, 0.180)

        if lastArrivalTime == 0 || (queue.isEmpty && dt > vfrIdleThreshold) || dt > hardIdleThreshold {
            // Zone 0: VFR Idle Instant Wakeup — preserve queue across 45-75ms
            // Wi-Fi/AWDL radio stalls while still waking instantly after real idle.
            queue.removeAll(keepingCapacity: true)
            vsyncTicksRemaining = 0
            driftCooldownFrames = 0
            fracVsyncPhase = 1.0
            oversamplePhase = 1.0
            emaQueueDepth = 0
            if dt > 3.0 {
                recentDts.removeAll(keepingCapacity: true)
                recentDtSum = 0
                emaInterval = period
                lockedDivisor = 0
            }
            jitterEnvelope = max(0.0005, jitterEnvelope * 0.5)
            consecutiveTwoCount = 0
        } else {
            if dt >= 0.0002 && dt <= 0.5 {
                statsArrIntervalsMs.append(dt * 1000.0)
            }
            recentDts.append(dt)
            recentDtSum += dt
            if recentDts.count > cadenceWindowSize {
                recentDtSum -= recentDts.removeFirst()
            }
            let windowMean = recentDtSum / Double(recentDts.count)
            if recentDts.count <= 4 {
                emaInterval = windowMean
            } else {
                emaInterval = emaInterval * 0.85 + windowMean * 0.15
            }
            let deviation = abs(dt - windowMean)
            if deviation > jitterEnvelope {
                jitterEnvelope = jitterEnvelope * 0.70 + deviation * 0.30
            } else {
                jitterEnvelope = jitterEnvelope * 0.96 + deviation * 0.04
            }
        }

        // Oversampled input (in_fps > display Hz): smoothly decimate excess
        // frames using a fractional phase accumulator so queue never builds
        // into periodic multi-frame hard-overflow jumps.
        var oversampleDrop = false
        if recentDts.count >= 6 && period > 0 && emaInterval < period * 0.96 {
            oversamplePhase += emaInterval / period
            if oversamplePhase < 1.0 && queue.count >= 2 {
                statsDrops += 1
                oversampleDrop = true
            } else if oversamplePhase >= 1.0 {
                oversamplePhase -= 1.0
            }
        } else {
            oversamplePhase = 1.0
        }

        lastArrivalTime = now
        statsInCount += 1
        var capTs: UInt64 = 0
        var decUs: UInt32 = 0
        var renUs: UInt32 = 0
        if let timingFn = Self.phaseGetTimingFn {
            _ = timingFn(&capTs, &decUs, &renUs)
        }
        updateCaptureClockOffsetLocked(captureTsUs: capTs, now: now)
        if !oversampleDrop {
            if queue.count >= maxQueueCapacity {
                queue.removeFirst()
                statsDrops += 1
            }
            queue.append(QueuedFrame(buffer: buffer, arrivalTime: now, captureTsUs: capTs))
            if queue.count > statsMaxQ {
                statsMaxQ = queue.count
            }
        }

        if let stepFn = Self.phaseStepFn {
            ensurePhasePacerLocked(period: period)
            if let ptr = phasePacer {
                syncPhaseConfigLocked(ptr: ptr, period: period)
                let nowUs = UInt64(max(0.0, now * 1_000_000.0))
                let inputSnap = Self.consumeInputSnapshot(now: now)
                var phaseErrUs: Int32 = 0
                if lastVsyncTime > 0 && period > 0.001 {
                    let elapsed = now - lastVsyncTime
                    let phase = elapsed - floor(elapsed / period) * period
                    var err = phase - (0.85 * period)
                    if err > 0.5 * period { err -= period }
                    if err < -0.5 * period { err += period }
                    let errUs = Int64((err * 1_000_000.0).rounded())
                    phaseErrUs = Int32(max(-30_000, min(30_000, errUs)))
                }
                var obs = SolunarPhaseClientObsC(
                    capture_ts_us: capTs > 0 ? capTs : nowUs,
                    client_ready_ts_us: nowUs,
                    decode_us: decUs > 0 ? decUs : 1200,
                    render_us: renUs > 0 ? renUs : 500,
                    vsync_period_us: UInt32(max(2000.0, period * 1_000_000.0)),
                    vsync_phase_err_us: phaseErrUs,
                    input_event_count: inputSnap.events,
                    drag_velocity: inputSnap.dragVel,
                    missed_vsync: 0,
                    gamepad_active: inputSnap.gamepadActive
                )
                var dec = SolunarPhaseClientDecisionC()
                if withUnsafePointer(to: &obs, { oPtr in
                    withUnsafeMutablePointer(to: &dec) { dPtr in
                        stepFn(ptr, UnsafeRawPointer(oPtr), UnsafeMutableRawPointer(dPtr))
                    }
                }) == 0 {
                    let baseCad = lastBaseCadence > 0 ? lastBaseCadence : (period > 0 ? period : (1.0 / 60.0))
                    phaseCushionFrames = Double(dec.pacing_buffer_us) / (baseCad * 1_000_000.0)
                    phaseInteractProb = dec.interact_prob
                    phaseHasDecision = true
                    if dec.has_feedback != 0 {
                        feedbackToSend = Self.extractFeedbackBytes(dec)
                    }
                }
            }
        }

        if !isRunning {
            if let existing = displayLink {
                isRunning = true
                linkToStart = existing
            } else {
                needCreateLink = true
                targetDisplayId = currentDisplayId
            }
        }
        os_unfair_lock_unlock(&lock)

        if let fb = feedbackToSend {
            Self.submitPhaseFeedback(fb)
        }

        if needCreateLink {
            createAndStartDisplayLink(displayId: targetDisplayId)
        } else if let link = linkToStart {
            lifecycleQueue.async { [weak self] in
                guard let self = self else { return }
                os_unfair_lock_lock(&self.lock)
                let stillRunning = self.isRunning && !self.isShutdown
                os_unfair_lock_unlock(&self.lock)
                if stillRunning {
                    CVDisplayLinkStart(link)
                }
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard !enabled else { return }
        var latestFrame: CVPixelBuffer?
        var linkToStop: CVDisplayLink?

        os_unfair_lock_lock(&lock)
        if let last = queue.last {
            latestFrame = last.buffer
        }
        queue.removeAll(keepingCapacity: true)
        vsyncTicksRemaining = 0
        driftCooldownFrames = 0
        fracVsyncPhase = 1.0
        oversamplePhase = 1.0
        lockedDivisor = 0
        emaQueueDepth = 0
        consecutiveTwoCount = 0
        if isRunning, let link = displayLink {
            isRunning = false
            linkToStop = link
        }
        os_unfair_lock_unlock(&lock)

        if let link = linkToStop {
            lifecycleQueue.async { [weak self] in
                guard let self = self else {
                    CVDisplayLinkStop(link)
                    return
                }
                os_unfair_lock_lock(&self.lock)
                let shouldStop = !self.isRunning || self.isShutdown
                os_unfair_lock_unlock(&self.lock)
                if shouldStop {
                    CVDisplayLinkStop(link)
                }
            }
        }
        if let frame = latestFrame {
            onDeliver(frame)
        }
    }

    func shutdown() {
        var linkToStop: CVDisplayLink?
        var pacerToFree: UnsafeMutableRawPointer?
        os_unfair_lock_lock(&lock)
        isShutdown = true
        isRunning = false
        queue.removeAll()
        linkToStop = displayLink
        displayLink = nil
        pacerToFree = phasePacer
        phasePacer = nil
        phaseHasDecision = false
        os_unfair_lock_unlock(&lock)

        if let ptr = pacerToFree {
            Self.phaseFreeFn?(ptr)
        }
        if let link = linkToStop {
            CVDisplayLinkStop(link)
        }
    }

    private func createAndStartDisplayLink(displayId: CGDirectDisplayID) {
        var created: CVDisplayLink?
        let status: CVReturn
        if displayId != 0 {
            status = CVDisplayLinkCreateWithCGDisplay(displayId, &created)
        } else {
            status = CVDisplayLinkCreateWithActiveCGDisplays(&created)
        }
        guard status == kCVReturnSuccess, let link = created else { return }

        let callback: CVDisplayLinkOutputCallback = { _, _, _, _, _, userInfo -> CVReturn in
            guard let userInfo = userInfo else { return kCVReturnSuccess }
            let pacer = Unmanaged<SolunarFramePacer>.fromOpaque(userInfo).takeUnretainedValue()
            pacer.onVSync()
            return kCVReturnSuccess
        }
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        CVDisplayLinkSetOutputCallback(link, callback, userInfo)

        var shouldStart = false
        os_unfair_lock_lock(&lock)
        if !isShutdown && displayLink == nil {
            displayLink = link
            isRunning = true
            shouldStart = true
        }
        os_unfair_lock_unlock(&lock)

        if shouldStart {
            lifecycleQueue.async { [weak self] in
                guard let self = self else { return }
                os_unfair_lock_lock(&self.lock)
                let stillRunning = self.isRunning && !self.isShutdown
                os_unfair_lock_unlock(&self.lock)
                if stillRunning {
                    CVDisplayLinkStart(link)
                }
            }
        }
    }

    private func onVSync() {
        let now = CACurrentMediaTime()
        var frameToDeliver: CVPixelBuffer?
        var linkToStop: CVDisplayLink?
        var logLine: String?
        var feedbackToSend: [UInt8]?

        os_unfair_lock_lock(&lock)
        if isShutdown {
            os_unfair_lock_unlock(&lock)
            return
        }

        let nominalPeriod = refreshPeriodSec
        if lastVsyncTime > 0 && nominalPeriod > 0 {
            let tickDt = now - lastVsyncTime
            if tickDt >= nominalPeriod * 0.85 && tickDt <= nominalPeriod * 1.15 {
                if measuredPeriodSec < nominalPeriod * 0.80 || measuredPeriodSec > nominalPeriod * 1.20 {
                    measuredPeriodSec = tickDt
                } else {
                    measuredPeriodSec = measuredPeriodSec * 0.92 + tickDt * 0.08
                }
            }
        } else if nominalPeriod > 0 {
            measuredPeriodSec = nominalPeriod
        }
        lastVsyncTime = now
        let period = measuredPeriodSec > 0 ? measuredPeriodSec : nominalPeriod
        let vfrIdleThreshold = max(period * 4.0, 0.075)
        let baseCadence = computeBaseCadenceLocked(period: period)
        lastBaseCadence = baseCadence
        let rawCushion = phaseHasDecision
            ? min(6.0, max(0.25, phaseCushionFrames))
            : computeTargetCushionLocked(baseCadence: baseCadence)
        let isInteractive = phaseHasDecision && phaseInteractProb > 0.5
        let targetCushion = isInteractive ? min(rawCushion, 1.0) : rawCushion

        var isDue = false
        if lockedDivisor >= 1.0 {
            if vsyncTicksRemaining > 0 {
                vsyncTicksRemaining -= 1
            }
            isDue = (vsyncTicksRemaining <= 0)
        } else {
            let paced = computePacedInterval(
                baseCadence: baseCadence,
                period: period,
                smoothedQueueDepth: emaQueueDepth,
                targetCushion: targetCushion
            )
            fracVsyncPhase += (paced > 0) ? (period / paced) : 1.0
            isDue = (fracVsyncPhase >= 1.0)
        }

        if queue.isEmpty {
            if isDue {
                if lastArrivalTime > 0 && (now - lastArrivalTime) <= vfrIdleThreshold {
                    statsRepeats += 1
                    if let stepFn = Self.phaseStepFn, let ptr = phasePacer {
                        let nowUs = UInt64(max(0.0, now * 1_000_000.0))
                        let inputSnap = Self.consumeInputSnapshot(now: now)
                        var obs = SolunarPhaseClientObsC(
                            capture_ts_us: nowUs,
                            client_ready_ts_us: nowUs,
                            decode_us: 0,
                            render_us: 0,
                            vsync_period_us: UInt32(max(2000.0, period * 1_000_000.0)),
                            vsync_phase_err_us: 0,
                            input_event_count: inputSnap.events,
                            drag_velocity: inputSnap.dragVel,
                            missed_vsync: 1,
                            gamepad_active: inputSnap.gamepadActive
                        )
                        var dec = SolunarPhaseClientDecisionC()
                        if withUnsafePointer(to: &obs, { oPtr in
                            withUnsafeMutablePointer(to: &dec) { dPtr in
                                stepFn(ptr, UnsafeRawPointer(oPtr), UnsafeMutableRawPointer(dPtr))
                            }
                        }) == 0 {
                            phaseCushionFrames = Double(dec.pacing_buffer_us) / (baseCadence * 1_000_000.0)
                            phaseInteractProb = dec.interact_prob
                            phaseHasDecision = true
                            if dec.has_feedback != 0 {
                                feedbackToSend = Self.extractFeedbackBytes(dec)
                            }
                        }
                    }
                }
                vsyncTicksRemaining = 0
                if fracVsyncPhase > 1.0 { fracVsyncPhase = 1.0 }
            }
            if lastArrivalTime > 0 && (now - lastArrivalTime) > idleSleepTimeoutSec {
                if isRunning, let link = displayLink {
                    isRunning = false
                    linkToStop = link
                }
            }
            logLine = maybeFlushStatsLocked(now: now, enabled: true)
            os_unfair_lock_unlock(&lock)
            if let fb = feedbackToSend {
                Self.submitPhaseFeedback(fb)
            }
            if let line = logLine {
                Self.emitLog(line)
            }
            if let link = linkToStop {
                // Never call CVDisplayLinkStop synchronously from the CVDisplayLink callback thread.
                lifecycleQueue.async { [weak self] in
                    guard let self = self else {
                        CVDisplayLinkStop(link)
                        return
                    }
                    os_unfair_lock_lock(&self.lock)
                    let shouldStop = !self.isRunning || self.isShutdown
                    os_unfair_lock_unlock(&self.lock)
                    if shouldStop {
                        CVDisplayLinkStop(link)
                    }
                }
            }
            return
        }

        let headAge = effectiveFrameAgeLocked(queue[0], now: now)
        let keepFrames = isInteractive ? 2 : min(6, max(2, Int(ceil(targetCushion)) + 1))
        let severeAge: CFTimeInterval = isInteractive
            ? max(baseCadence * 4.0, 0.032)
            : max(baseCadence * (targetCushion + 5.0), 0.065)
        let hardMaxQ = isInteractive ? max(keepFrames + 2, 4) : max(keepFrames + 3, 6)
        let severeOverflow = (queue.count >= maxQueueCapacity)
            || (queue.count > hardMaxQ && headAge > severeAge)

        if severeOverflow {
            // Hard latency guard: trim backlog down to 1 frame to deliver + cushion.
            while queue.count > keepFrames {
                queue.removeFirst()
                statsDrops += 1
            }
            frameToDeliver = queue.removeFirst().buffer
            emaQueueDepth = Double(queue.count)
            scheduleNextDeliveryLocked(targetCushion: targetCushion)
            consecutiveTwoCount = 0
        } else if isDue {
            let gentleAge: CFTimeInterval = isInteractive
                ? max(baseCadence * 2.0, 0.014)
                : max(baseCadence * (targetCushion + 2.5), 0.030)
            if queue.count >= keepFrames + 2 && headAge > severeAge * 0.75 {
                // Smooth accelerated catch-up on burst/blackout recovery: drop up to 2 stale
                // frames per VSync so fresh frames take over smoothly without hitting q_max=14.
                var dropped = 0
                while dropped < 2 && queue.count > keepFrames {
                    queue.removeFirst()
                    statsDrops += 1
                    dropped += 1
                }
                consecutiveTwoCount = 0
            } else if queue.count > keepFrames && headAge > gentleAge {
                // Gentle 1-frame-per-VSync trim preserves burst cushion without jumps.
                queue.removeFirst()
                statsDrops += 1
                consecutiveTwoCount = 0
            } else if baseCadence <= period * 1.05 && queue.count == 2 {
                // 1:1 matched low-jitter clock-drift trim (only when running at native display Hz).
                consecutiveTwoCount += 1
                if consecutiveTwoCount >= 60 && jitterEnvelope < period * 0.15 && headAge > period * 1.6 {
                    queue.removeFirst()
                    statsDrops += 1
                    consecutiveTwoCount = 0
                }
            } else {
                consecutiveTwoCount = 0
            }
            frameToDeliver = queue.removeFirst().buffer
            emaQueueDepth = emaQueueDepth * 0.90 + Double(queue.count) * 0.10
            scheduleNextDeliveryLocked(targetCushion: targetCushion)
        }

        if frameToDeliver != nil {
            if statsLastDelTime > 0 {
                let dt = now - statsLastDelTime
                if dt >= 0.0002 && dt <= 0.5 {
                    statsDelIntervalsMs.append(dt * 1000.0)
                }
            }
            statsLastDelTime = now
            statsOutCount += 1
        }
        logLine = maybeFlushStatsLocked(now: now, enabled: true)
        os_unfair_lock_unlock(&lock)

        if let buf = frameToDeliver {
            onDeliver(buf)
        }
        if let line = logLine {
            Self.emitLog(line)
        }
    }
}

// Zero-copy CVPixelBuffer FlutterTexture bridge for macOS VideoToolbox hardware decoding.
final class SolunarCvTexture: NSObject, FlutterTexture {
    private let registry: FlutterTextureRegistry
    private var lock = os_unfair_lock_s()
    private var currentBuffer: CVPixelBuffer?
    private var lastRawIsHdr10Pq: Bool = false
    private var lastRawChroma: String = ""
    var textureId: Int64 = -1
    var ownerKey: ObjectIdentifier?
    private lazy var pacer: SolunarFramePacer = SolunarFramePacer { [weak self] buf in
        self?.publishPreparedBuffer(buf)
    }

    init(registry: FlutterTextureRegistry) {
        self.registry = registry
        super.init()
    }

    deinit {
        pacer.shutdown()
    }

    func setOwnerKey(_ key: ObjectIdentifier?) {
        os_unfair_lock_lock(&lock)
        ownerKey = key
        os_unfair_lock_unlock(&lock)
    }

    func updateDisplay(screen: NSScreen?) {
        pacer.updateDisplay(screen: screen)
    }

    func setFramePacingEnabled(_ enabled: Bool) {
        pacer.setEnabled(enabled)
    }

    func shutdown() {
        pacer.shutdown()
    }

    /// Pre-converts '444v'/NV12/BGRA into a pooled Metal-processed BGRA CVPixelBuffer
    /// on the decode thread so CVDisplayLink onVSync() never blocks on GPU completion.
    private func prepareDisplayBuffer(_ buffer: CVPixelBuffer, poolOwnerId: Int64) -> CVPixelBuffer {
        if let converted = SolunarMetalDirectRenderer.shared.convertForWindowed(buffer, poolOwnerId: poolOwnerId) {
            return converted
        }
        SolunarMetalDirectRenderer.shared.ensureSdrColorAttachments(on: buffer)
        return buffer
    }

    /// Microsecond-level atomic swap + Flutter texture notification (or direct Metal present) on VSync.
    private func publishPreparedBuffer(_ displayBuffer: CVPixelBuffer) {
        os_unfair_lock_lock(&lock)
        let id = textureId
        let owner = ownerKey
        guard id >= 0 else {
            os_unfair_lock_unlock(&lock)
            return
        }
        currentBuffer = displayBuffer
        os_unfair_lock_unlock(&lock)
        if SolunarMetalDirectRenderer.shared.present(pixelBuffer: displayBuffer, textureId: id, ownerKey: owner) {
            return
        }
        registry.textureFrameAvailable(id)
    }

    func setPixelBuffer(_ buffer: CVPixelBuffer) {
        let fmt = CVPixelBufferGetPixelFormatType(buffer)
        let isP010 = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
        let isBiPlanar444_10 = (fmt == OSType(0x78343434) || fmt == OSType(0x78663434))
        let isBiPlanar10 = isP010 || isBiPlanar444_10
        let isNv12 = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        let is444 = (fmt == OSType(0x34343476) || fmt == OSType(0x34343466) || isBiPlanar444_10
            || (CVPixelBufferGetPlaneCount(buffer) == 3
                && CVPixelBufferGetWidthOfPlane(buffer, 1) == CVPixelBufferGetWidthOfPlane(buffer, 0)))
        var rawHdr10Pq = false
        if isBiPlanar10,
           let trc = CVBufferGetAttachment(buffer, kCVImageBufferTransferFunctionKey, nil)?.takeUnretainedValue(),
           CFEqual(trc, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) {
            rawHdr10Pq = true
        }
        let rawChroma = is444 ? "4:4:4" : ((isNv12 || isP010) ? "4:2:0" : "")

        os_unfair_lock_lock(&lock)
        let id = textureId
        let owner = ownerKey
        lastRawIsHdr10Pq = rawHdr10Pq
        if !rawChroma.isEmpty {
            lastRawChroma = rawChroma
        }
        os_unfair_lock_unlock(&lock)
        if id >= 0 {
            if SolunarMetalDirectRenderer.shared.isActive(for: id, ownerKey: owner) {
                if SolunarFramePacer.globalEnabled {
                    pacer.enqueue(buffer)
                } else {
                    _ = SolunarMetalDirectRenderer.shared.present(pixelBuffer: buffer, textureId: id, ownerKey: owner)
                    os_unfair_lock_lock(&lock)
                    currentBuffer = buffer
                    os_unfair_lock_unlock(&lock)
                    pacer.recordBypassDelivery()
                }
                return
            }
            let prepared = prepareDisplayBuffer(buffer, poolOwnerId: id)
            if SolunarFramePacer.globalEnabled {
                pacer.enqueue(prepared)
            } else {
                publishPreparedBuffer(prepared)
                pacer.recordBypassDelivery()
            }
        } else {
            os_unfair_lock_lock(&lock)
            currentBuffer = buffer
            os_unfair_lock_unlock(&lock)
        }
    }

    func rawStreamTelemetry() -> (isHdr10Pq: Bool, chroma: String) {
        os_unfair_lock_lock(&lock)
        let res = (lastRawIsHdr10Pq, lastRawChroma)
        os_unfair_lock_unlock(&lock)
        return res
    }

    func currentPixelBuffer() -> CVPixelBuffer? {
        os_unfair_lock_lock(&lock)
        let buf = currentBuffer
        os_unfair_lock_unlock(&lock)
        return buf
    }

    func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
        os_unfair_lock_lock(&lock)
        let buf = currentBuffer
        os_unfair_lock_unlock(&lock)
        guard let buf = buf else { return nil }
        return Unmanaged.passRetained(buf)
    }
}

final class SolunarCvTextureRegistryStore {
    private struct TextureKey: Hashable {
        let registryId: ObjectIdentifier
        let textureId: Int64
    }

    static let shared = SolunarCvTextureRegistryStore()
    private var lock = os_unfair_lock_s()
    private var textures: [TextureKey: (texture: SolunarCvTexture, registry: FlutterTextureRegistry, ownerKey: ObjectIdentifier?)] = [:]

    func register(with registry: FlutterTextureRegistry, owner: AnyObject? = nil, initialScreen: NSScreen? = nil) -> (Int64, Int) {
        let tex = SolunarCvTexture(registry: registry)
        let id = registry.register(tex)
        let key = owner.map { ObjectIdentifier($0) }
        tex.textureId = id
        tex.ownerKey = key
        tex.updateDisplay(screen: initialScreen ?? NSScreen.main)
        let compositeKey = TextureKey(registryId: ObjectIdentifier(registry), textureId: id)
        os_unfair_lock_lock(&lock)
        textures[compositeKey] = (tex, registry, key)
        os_unfair_lock_unlock(&lock)
        let ptr = Int(bitPattern: Unmanaged.passUnretained(tex).toOpaque())
        return (id, ptr)
    }

    func bindOwner(_ owner: AnyObject?, forTextureIds ids: [Int64], screen: NSScreen? = nil) {
        guard let owner = owner, !ids.isEmpty else { return }
        let ownerKey = ObjectIdentifier(owner)
        let idSet = Set(ids)
        var boundTextures: [SolunarCvTexture] = []
        os_unfair_lock_lock(&lock)
        for (k, entry) in textures {
            if idSet.contains(k.textureId) && (entry.ownerKey == nil || entry.ownerKey == ownerKey) {
                textures[k] = (entry.texture, entry.registry, ownerKey)
                boundTextures.append(entry.texture)
            }
        }
        os_unfair_lock_unlock(&lock)
        for tex in boundTextures {
            tex.setOwnerKey(ownerKey)
            if let scr = screen {
                tex.updateDisplay(screen: scr)
            }
        }
    }

    func bindUnboundTextures(forRegistry registry: FlutterTextureRegistry, owner: AnyObject?, screen: NSScreen? = nil) {
        guard let owner = owner else { return }
        let ownerKey = ObjectIdentifier(owner)
        let regId = ObjectIdentifier(registry)
        var boundTextures: [SolunarCvTexture] = []
        os_unfair_lock_lock(&lock)
        for (k, entry) in textures {
            if k.registryId == regId && entry.ownerKey == nil {
                textures[k] = (entry.texture, entry.registry, ownerKey)
                boundTextures.append(entry.texture)
            }
        }
        os_unfair_lock_unlock(&lock)
        for tex in boundTextures {
            tex.setOwnerKey(ownerKey)
            if let scr = screen {
                tex.updateDisplay(screen: scr)
            }
        }
    }

    func updateDisplay(screen: NSScreen?, forOwner owner: AnyObject? = nil) {
        let targetKey = owner.map { ObjectIdentifier($0) }
        os_unfair_lock_lock(&lock)
        let matching = textures.values.filter { entry in
            targetKey == nil || entry.ownerKey == targetKey
        }
        os_unfair_lock_unlock(&lock)
        for entry in matching {
            entry.texture.updateDisplay(screen: screen)
        }
    }

    func setFramePacingEnabled(_ enabled: Bool) {
        os_unfair_lock_lock(&lock)
        let all = Array(textures.values)
        os_unfair_lock_unlock(&lock)
        for entry in all {
            entry.texture.setFramePacingEnabled(enabled)
        }
    }

    func currentPixelBuffer(for textureId: Int64, ownerKey: ObjectIdentifier? = nil) -> CVPixelBuffer? {
        guard textureId >= 0 else { return nil }
        os_unfair_lock_lock(&lock)
        let entry = textures.first(where: { pair in
            pair.key.textureId == textureId && (ownerKey == nil || pair.value.ownerKey == ownerKey)
        })?.value
        os_unfair_lock_unlock(&lock)
        return entry?.texture.currentPixelBuffer()
    }

    func rawStreamTelemetry(for textureId: Int64, ownerKey: ObjectIdentifier? = nil) -> (isHdr10Pq: Bool, chroma: String) {
        guard textureId >= 0 else { return (false, "") }
        os_unfair_lock_lock(&lock)
        let entry = textures.first(where: { pair in
            pair.key.textureId == textureId && (ownerKey == nil || pair.value.ownerKey == ownerKey)
        })?.value ?? textures.first(where: { $0.key.textureId == textureId })?.value
        os_unfair_lock_unlock(&lock)
        return entry?.texture.rawStreamTelemetry() ?? (false, "")
    }

    func notifyFrameAvailable(textureId: Int64, ownerKey: ObjectIdentifier? = nil) {
        os_unfair_lock_lock(&lock)
        let matching = textures.filter { pair in
            pair.key.textureId == textureId && (ownerKey == nil || pair.value.ownerKey == ownerKey)
        }.map { $0.value }
        os_unfair_lock_unlock(&lock)
        for entry in matching {
            entry.registry.textureFrameAvailable(textureId)
        }
    }

    func unregister(textureId: Int64, from registry: FlutterTextureRegistry) {
        let compositeKey = TextureKey(registryId: ObjectIdentifier(registry), textureId: textureId)
        os_unfair_lock_lock(&lock)
        let entry = textures.removeValue(forKey: compositeKey)
        os_unfair_lock_unlock(&lock)
        if let entry = entry {
            entry.texture.shutdown()
            SolunarMetalDirectRenderer.shared.removeWindowedPools(for: textureId)
            entry.registry.unregisterTexture(textureId)
        }
    }

    static func attachChannel(registrar: FlutterPluginRegistrar, owner: AnyObject? = nil) {
        // Keep the @_cdecl C entry point alive against Release dead-stripping.
        _ = unsafeBitCast(
            SolunarCvTextureSetPixelBuffer as @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void,
            to: UnsafeRawPointer.self
        )
        let channel = FlutterMethodChannel(
            name: "solunar/cv_texture",
            binaryMessenger: registrar.messenger
        )
        let registry = registrar.textures
        weak var weakOwner: AnyObject? = owner
        weak var weakView: NSView? = registrar.view
        channel.setMethodCallHandler { call, result in
            switch call.method {
            case "registerTexture":
                let effectiveOwner: AnyObject? = weakOwner ?? weakView?.window
                let screen = (effectiveOwner as? NSWindow)?.screen ?? weakView?.window?.screen ?? NSScreen.main
                let (id, ptr) = SolunarCvTextureRegistryStore.shared.register(
                    with: registry,
                    owner: effectiveOwner,
                    initialScreen: screen
                )
                result(["textureId": id, "output": ptr])
            case "unregisterTexture":
                if let id = (call.arguments as? NSNumber)?.int64Value {
                    SolunarCvTextureRegistryStore.shared.unregister(textureId: id, from: registry)
                }
                result(nil)
            case "setDirectMetalOverlay":
                let targetWin = (weakOwner as? NSWindow) ?? weakView?.window
                if let args = call.arguments as? [String: Any] {
                    let active = (args["active"] as? Bool) ?? false
                    let texId = (args["textureId"] as? NSNumber)?.int64Value ?? -1
                    let x = (args["x"] as? NSNumber)?.doubleValue ?? 0
                    let y = (args["y"] as? NSNumber)?.doubleValue ?? 0
                    let w = (args["width"] as? NSNumber)?.doubleValue ?? 0
                    let h = (args["height"] as? NSNumber)?.doubleValue ?? 0
                    let uvX = (args["uvX"] as? NSNumber)?.doubleValue ?? 0.0
                    let uvY = (args["uvY"] as? NSNumber)?.doubleValue ?? 0.0
                    let uvW = (args["uvW"] as? NSNumber)?.doubleValue ?? 1.0
                    let uvH = (args["uvH"] as? NSNumber)?.doubleValue ?? 1.0
                    let ok = SolunarMetalDirectRenderer.shared.configure(
                        window: targetWin,
                        active: active,
                        textureId: texId,
                        x: x,
                        y: y,
                        width: w,
                        height: h,
                        uvRect: CGRect(x: uvX, y: uvY, width: uvW, height: uvH)
                    )
                    result(ok)
                } else {
                    SolunarMetalDirectRenderer.shared.disableFromSystemEvent(window: targetWin)
                    result(false)
                }
            case "setDirectMetalPieces":
                let targetWin = (weakOwner as? NSWindow) ?? weakView?.window
                if let args = call.arguments as? [String: Any] {
                    let active = (args["active"] as? Bool) ?? false
                    let x = (args["x"] as? NSNumber)?.doubleValue ?? 0
                    let y = (args["y"] as? NSNumber)?.doubleValue ?? 0
                    let w = (args["width"] as? NSNumber)?.doubleValue ?? 0
                    let h = (args["height"] as? NSNumber)?.doubleValue ?? 0
                    let rawPieces = (args["pieces"] as? [[String: Any]]) ?? []
                    var parsed: [SolunarMetalDirectRenderer.DirectPiece] = []
                    for p in rawPieces {
                        let tid = (p["textureId"] as? NSNumber)?.int64Value ?? -1
                        let dx = (p["dstX"] as? NSNumber)?.doubleValue ?? 0.0
                        let dy = (p["dstY"] as? NSNumber)?.doubleValue ?? 0.0
                        let dw = (p["dstW"] as? NSNumber)?.doubleValue ?? 0.0
                        let dh = (p["dstH"] as? NSNumber)?.doubleValue ?? 0.0
                        let ux = (p["uvX"] as? NSNumber)?.doubleValue ?? 0.0
                        let uy = (p["uvY"] as? NSNumber)?.doubleValue ?? 0.0
                        let uw = (p["uvW"] as? NSNumber)?.doubleValue ?? 1.0
                        let uh = (p["uvH"] as? NSNumber)?.doubleValue ?? 1.0
                        parsed.append(SolunarMetalDirectRenderer.DirectPiece(
                            textureId: tid,
                            dstNorm: CGRect(x: dx, y: dy, width: dw, height: dh),
                            srcUv: CGRect(x: ux, y: uy, width: uw, height: uh)
                        ))
                    }
                    let ok = SolunarMetalDirectRenderer.shared.configurePieces(
                        window: targetWin,
                        active: active,
                        pieces: parsed,
                        x: x,
                        y: y,
                        width: w,
                        height: h
                    )
                    result(ok)
                } else {
                    SolunarMetalDirectRenderer.shared.disableFromSystemEvent(window: targetWin)
                    result(false)
                }
            case "setFramePacing":
                let enabled = (call.arguments as? Bool) ?? true
                SolunarMetalDirectRenderer.shared.setFramePacing(enabled)
                result(true)
            case "getRenderTelemetry":
                let targetWin = (weakOwner as? NSWindow) ?? weakView?.window
                var texId: Int64 = -1
                if let args = call.arguments as? [String: Any] {
                    texId = (args["textureId"] as? NSNumber)?.int64Value ?? -1
                } else if let num = call.arguments as? NSNumber {
                    texId = num.int64Value
                }
                result(SolunarMetalDirectRenderer.shared.renderTelemetry(window: targetWin, textureId: texId))
            case "setRawInputConfig":
                if let args = call.arguments as? [String: Any] {
                    let active = (args["active"] as? Bool) ?? false
                    let x = (args["x"] as? NSNumber)?.doubleValue ?? 0
                    let y = (args["y"] as? NSNumber)?.doubleValue ?? 0
                    let w = (args["width"] as? NSNumber)?.doubleValue ?? 0
                    let h = (args["height"] as? NSNumber)?.doubleValue ?? 0
                    let ox = (args["originX"] as? NSNumber)?.int32Value ?? 0
                    let oy = (args["originY"] as? NSNumber)?.int32Value ?? 0
                    let rw = (args["remoteW"] as? NSNumber)?.int32Value ?? 0
                    let rh = (args["remoteH"] as? NSNumber)?.int32Value ?? 0
                    let rel = (args["relative"] as? Bool) ?? false
                    SolunarRawInputBridge.shared.configure(
                        active: active,
                        window: weakView?.window,
                        videoRect: CGRect(x: x, y: y, width: w, height: h),
                        originX: ox,
                        originY: oy,
                        remoteW: rw,
                        remoteH: rh,
                        relative: rel,
                        channel: channel
                    )
                    result(true)
                } else {
                    SolunarRawInputBridge.shared.remove(window: weakView?.window)
                    result(false)
                }
            default:
                result(FlutterMethodNotImplemented)
            }
        }
    }
}

@_cdecl("SolunarCvTextureSetPixelBuffer")
public func SolunarCvTextureSetPixelBuffer(
    _ output: UnsafeMutableRawPointer?,
    _ pixelBuffer: UnsafeMutableRawPointer?
) {
    guard let output = output, let pixelBuffer = pixelBuffer else { return }
    let tex = Unmanaged<SolunarCvTexture>.fromOpaque(output).takeUnretainedValue()
    let pb = Unmanaged<CVPixelBuffer>.fromOpaque(pixelBuffer).takeUnretainedValue()
    tex.setPixelBuffer(pb)
}

/// Polls Apple GameController.framework (DualSense, DualShock 4, Xbox, Switch Pro)
/// at 125Hz, pushes delta-compressed 16-byte GamepadState & 28-byte GCMotion
/// GamepadGyro packets into Rust (`solunar_push_gamepad_state` / `solunar_push_gamepad_gyro`),
/// and executes reverse host haptic rumble via CoreHaptics.
final class SolunarMacGamepadBridge {
    static let shared = SolunarMacGamepadBridge()
    private typealias PushFn = @convention(c) (UnsafePointer<UInt8>, Int) -> Void
    private typealias RumbleCb = @convention(c) (UInt8, UInt8, UInt8, UInt16) -> Void
    private typealias RegisterRumbleFn = @convention(c) (RumbleCb) -> Void

    private var timer: DispatchSourceTimer?
    private var pushFn: PushFn?
    private var pushGyroFn: PushFn?
    private var lastPackets: [Int: [UInt8]] = [:]
    private var gyroTick: Int = 0
    private let hapticsQueue = DispatchQueue(label: "com.solunar.gamepad.haptics", qos: .userInteractive)
    private var hapticEngines: [Int: CHHapticEngine] = [:]
    private var hapticPlayers: [Int: CHHapticAdvancedPatternPlayer] = [:]

    func start() {
        if timer != nil { return }
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        if let sym = dlsym(rtldDefault, "solunar_push_gamepad_state") {
            pushFn = unsafeBitCast(sym, to: PushFn.self)
        } else {
            return
        }
        if let sym = dlsym(rtldDefault, "solunar_push_gamepad_gyro") {
            pushGyroFn = unsafeBitCast(sym, to: PushFn.self)
        }
        if let sym = dlsym(rtldDefault, "solunar_register_macos_rumble_callback") {
            let reg = unsafeBitCast(sym, to: RegisterRumbleFn.self)
            let cb: RumbleCb = { slot, largeMotor, smallMotor, durationMs in
                SolunarMacGamepadBridge.shared.applyRumble(
                    slot: Int(slot),
                    largeMotor: largeMotor,
                    smallMotor: smallMotor,
                    durationMs: durationMs
                )
            }
            reg(cb)
        }
        let q = DispatchQueue(label: "com.solunar.gamepad", qos: .userInteractive)
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + .milliseconds(16), repeating: .milliseconds(8))
        t.setEventHandler { [weak self] in
            self?.pollOnce()
        }
        t.resume()
        timer = t
    }

    private func applyRumble(slot: Int, largeMotor: UInt8, smallMotor: UInt8, durationMs: UInt16) {
        hapticsQueue.async { [weak self] in
            guard let self = self else { return }
            let controllers = GCController.controllers()
            guard slot >= 0 && slot < controllers.count else { return }
            let ctrl = controllers[slot]
            guard let haptics = ctrl.haptics else { return }

            if largeMotor == 0 && smallMotor == 0 {
                try? self.hapticPlayers[slot]?.stop(atTime: CHHapticTimeImmediate)
                self.hapticPlayers.removeValue(forKey: slot)
                return
            }

            let intensity = Float(max(largeMotor, smallMotor)) / 255.0
            let sharpness = (largeMotor == 0 && smallMotor > 0)
                ? 0.85
                : (Float(smallMotor) / 255.0 * 0.75 + 0.15)
            let dur = durationMs == 0 ? 1.5 : max(0.05, min(5.0, Double(durationMs) / 1000.0))

            let engine: CHHapticEngine
            if let existing = self.hapticEngines[slot] {
                engine = existing
            } else if let created = haptics.createEngine(withLocality: .default) {
                do {
                    try created.start()
                    self.hapticEngines[slot] = created
                    engine = created
                } catch {
                    return
                }
            } else {
                return
            }

            do {
                try? self.hapticPlayers[slot]?.stop(atTime: CHHapticTimeImmediate)
                let event = CHHapticEvent(
                    eventType: .hapticContinuous,
                    parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
                    ],
                    relativeTime: 0,
                    duration: dur
                )
                let pattern = try CHHapticPattern(events: [event], parameters: [])
                let player = try engine.makeAdvancedPlayer(with: pattern)
                try player.start(atTime: CHHapticTimeImmediate)
                self.hapticPlayers[slot] = player
            } catch {
                self.hapticEngines.removeValue(forKey: slot)
                self.hapticPlayers.removeValue(forKey: slot)
            }
        }
    }

    private static func writeF32LE(_ value: Float, into buf: inout [UInt8], offset: Int) {
        let bits = value.bitPattern
        buf[offset] = UInt8(bits & 0xFF)
        buf[offset + 1] = UInt8((bits >> 8) & 0xFF)
        buf[offset + 2] = UInt8((bits >> 16) & 0xFF)
        buf[offset + 3] = UInt8((bits >> 24) & 0xFF)
    }

    private func pollOnce() {
        guard let push = pushFn else { return }
        gyroTick &+= 1
        let sendGyroThisTick = (gyroTick % 2 == 0) // ~62.5Hz gyro telemetry
        let controllers = GCController.controllers()
        var activeSlots = Set<Int>()
        for (idx, ctrl) in controllers.prefix(4).enumerated() {
            guard let gp = ctrl.extendedGamepad else { continue }
            activeSlots.insert(idx)
            var buttons: UInt16 = 0
            if gp.dpad.up.isPressed { buttons |= 0x0001 }
            if gp.dpad.down.isPressed { buttons |= 0x0002 }
            if gp.dpad.left.isPressed { buttons |= 0x0004 }
            if gp.dpad.right.isPressed { buttons |= 0x0008 }
            if gp.buttonMenu.isPressed { buttons |= 0x0010 }
            if gp.buttonOptions?.isPressed == true { buttons |= 0x0020 }
            if gp.leftThumbstickButton?.isPressed == true { buttons |= 0x0040 }
            if gp.rightThumbstickButton?.isPressed == true { buttons |= 0x0080 }
            if gp.leftShoulder.isPressed { buttons |= 0x0100 }
            if gp.rightShoulder.isPressed { buttons |= 0x0200 }
            if gp.buttonA.isPressed { buttons |= 0x1000 }
            if gp.buttonB.isPressed { buttons |= 0x2000 }
            if gp.buttonX.isPressed { buttons |= 0x4000 }
            if gp.buttonY.isPressed { buttons |= 0x8000 }

            let lt = UInt8(max(0, min(255, Int((gp.leftTrigger.value * 255.0).rounded()))))
            let rt = UInt8(max(0, min(255, Int((gp.rightTrigger.value * 255.0).rounded()))))
            let lx = Int16(max(-32768, min(32767, Int((gp.leftThumbstick.xAxis.value * 32767.0).rounded()))))
            let ly = Int16(max(-32768, min(32767, Int((gp.leftThumbstick.yAxis.value * 32767.0).rounded()))))
            let rx = Int16(max(-32768, min(32767, Int((gp.rightThumbstick.xAxis.value * 32767.0).rounded()))))
            let ry = Int16(max(-32768, min(32767, Int((gp.rightThumbstick.yAxis.value * 32767.0).rounded()))))

            let isDualSense = (ctrl.productCategory.lowercased().contains("dualsense")
                || ctrl.productCategory.lowercased().contains("dualshock"))
            let flags: UInt8 = 0x01 | (isDualSense ? 0x02 : 0x00)

            var pkt = [UInt8](repeating: 0, count: 16)
            pkt[0] = UInt8(idx & 0x03)
            pkt[1] = flags
            pkt[2] = UInt8(buttons & 0xFF)
            pkt[3] = UInt8((buttons >> 8) & 0xFF)
            pkt[4] = lt
            pkt[5] = rt
            let lxBits = UInt16(bitPattern: lx)
            let lyBits = UInt16(bitPattern: ly)
            let rxBits = UInt16(bitPattern: rx)
            let ryBits = UInt16(bitPattern: ry)
            pkt[6] = UInt8(lxBits & 0xFF)
            pkt[7] = UInt8((lxBits >> 8) & 0xFF)
            pkt[8] = UInt8(lyBits & 0xFF)
            pkt[9] = UInt8((lyBits >> 8) & 0xFF)
            pkt[10] = UInt8(rxBits & 0xFF)
            pkt[11] = UInt8((rxBits >> 8) & 0xFF)
            pkt[12] = UInt8(ryBits & 0xFF)
            pkt[13] = UInt8((ryBits >> 8) & 0xFF)

            if lastPackets[idx] != pkt {
                lastPackets[idx] = pkt
                SolunarFramePacer.notifyGamepadActivity()
                pkt.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress {
                        push(base, 16)
                    }
                }
            }

            if sendGyroThisTick, let pushGyro = pushGyroFn, let motion = ctrl.motion {
                let rot = motion.rotationRate
                let acc = motion.userAcceleration
                let grav = motion.gravity
                var gPkt = [UInt8](repeating: 0, count: 28)
                gPkt[0] = UInt8(idx & 0x03)
                gPkt[1] = 0x03 // bit0=gyro, bit1=accel
                Self.writeF32LE(Float(rot.x), into: &gPkt, offset: 4)
                Self.writeF32LE(Float(rot.y), into: &gPkt, offset: 8)
                Self.writeF32LE(Float(rot.z), into: &gPkt, offset: 12)
                Self.writeF32LE(Float(acc.x + grav.x), into: &gPkt, offset: 16)
                Self.writeF32LE(Float(acc.y + grav.y), into: &gPkt, offset: 20)
                Self.writeF32LE(Float(acc.z + grav.z), into: &gPkt, offset: 24)
                gPkt.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress {
                        pushGyro(base, 28)
                    }
                }
            }
        }
        for oldSlot in Array(lastPackets.keys) where !activeSlots.contains(oldSlot) {
            lastPackets.removeValue(forKey: oldSlot)
            hapticsQueue.async { [weak self] in
                try? self?.hapticPlayers[oldSlot]?.stop(atTime: CHHapticTimeImmediate)
                self?.hapticPlayers.removeValue(forKey: oldSlot)
                self?.hapticEngines[oldSlot]?.stop(completionHandler: nil)
                self?.hapticEngines.removeValue(forKey: oldSlot)
            }
            var disc = [UInt8](repeating: 0, count: 16)
            disc[0] = UInt8(oldSlot & 0x03)
            disc.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    push(base, 16)
                }
            }
        }
    }
}

/// Native macOS fullscreen raw mouse input bridge.
/// Bypasses Flutter pointer/gesture dispatch in fullscreen and pushes mouse
/// events straight into Rust C-ABI on Priority-0 LANE_INPUT.
/// Automatically yields the top-center floating toolbar hotzone back to Flutter.
final class SolunarRawInputBridge {
    static let shared = SolunarRawInputBridge()

    private typealias ConfigureFn = @convention(c) (Int32, Int32, Int32, Int32, Int32) -> Void
    private typealias MoveFn = @convention(c) (Int32, Int32, UInt32) -> Int32
    private typealias ButtonFn = @convention(c) (UInt32, Int32, Int32, Int32, UInt32) -> Int32
    private typealias WheelFn = @convention(c) (Int32, Int32, UInt32) -> Int32

    private let configureFn: ConfigureFn?
    private let moveFn: MoveFn?
    private let moveRelFn: MoveFn?
    private let buttonFn: ButtonFn?
    private let wheelFn: WheelFn?

    private struct WindowRawConfig {
        weak var window: NSWindow?
        weak var channel: FlutterMethodChannel?
        var videoRect: CGRect
        var originX: Int32
        var originY: Int32
        var remoteW: Int32
        var remoteH: Int32
        var relativeMode: Bool
        var wasInsideVideo: Bool = false
    }

    private var configs: [ObjectIdentifier: WindowRawConfig] = [:]
    private var eventMonitor: Any?

    private init() {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        configureFn = dlsym(rtldDefault, "solunar_raw_input_configure").map { unsafeBitCast($0, to: ConfigureFn.self) }
        moveFn = dlsym(rtldDefault, "solunar_raw_mouse_move").map { unsafeBitCast($0, to: MoveFn.self) }
        moveRelFn = dlsym(rtldDefault, "solunar_raw_mouse_move_relative").map { unsafeBitCast($0, to: MoveFn.self) }
        buttonFn = dlsym(rtldDefault, "solunar_raw_mouse_button").map { unsafeBitCast($0, to: ButtonFn.self) }
        wheelFn = dlsym(rtldDefault, "solunar_raw_mouse_wheel").map { unsafeBitCast($0, to: WheelFn.self) }
    }

    func configure(
        active: Bool,
        window: NSWindow?,
        videoRect: CGRect,
        originX: Int32,
        originY: Int32,
        remoteW: Int32,
        remoteH: Int32,
        relative: Bool,
        channel: FlutterMethodChannel? = nil
    ) {
        guard let win = window else { return }
        let key = ObjectIdentifier(win)
        let canEnable = active && videoRect.width > 1 && videoRect.height > 1 && remoteW > 0 && remoteH > 0
        if canEnable {
            let prevInside = configs[key]?.wasInsideVideo ?? false
            configs[key] = WindowRawConfig(
                window: win,
                channel: channel,
                videoRect: videoRect,
                originX: originX,
                originY: originY,
                remoteW: remoteW,
                remoteH: remoteH,
                relativeMode: relative,
                wasInsideVideo: prevInside
            )
        } else {
            configs.removeValue(forKey: key)
        }
        pruneDeadWindows()
        syncRustAndMonitor()
    }

    func remove(window: NSWindow?) {
        if let win = window {
            configs.removeValue(forKey: ObjectIdentifier(win))
        }
        pruneDeadWindows()
        syncRustAndMonitor()
    }

    func disable() {
        configs.removeAll()
        syncRustAndMonitor()
    }

    private func pruneDeadWindows() {
        configs = configs.filter { $0.value.window != nil }
    }

    private func syncRustAndMonitor() {
        if !configs.isEmpty {
            configureFn?(1, 0, 0, 1, 1)
            installMonitorIfNeeded()
        } else {
            configureFn?(0, 0, 0, 0, 0)
            removeMonitor()
        }
    }

    private func installMonitorIfNeeded() {
        guard eventMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDown, .leftMouseUp,
            .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel
        ]
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self = self else { return event }
            return self.handleEvent(event)
        }
    }

    private func removeMonitor() {
        if let m = eventMonitor {
            NSEvent.removeMonitor(m)
            eventMonitor = nil
        }
    }

    private func modifierMask(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var m: UInt32 = 0
        if flags.contains(.option) { m |= (1 << 0) }
        if flags.contains(.control) { m |= (1 << 1) }
        if flags.contains(.shift) { m |= (1 << 2) }
        if flags.contains(.command) { m |= (1 << 3) }
        return m
    }

    private func handleEvent(_ event: NSEvent) -> NSEvent? {
        guard NSApp.modalWindow == nil,
              let evWin = event.window else {
            return event
        }
        let winKey = ObjectIdentifier(evWin)
        guard let cfg = configs[winKey],
              evWin.attachedSheet == nil,
              evWin.isKeyWindow,
              evWin.styleMask.contains(.fullScreen),
              let contentView = evWin.contentView else {
            return event
        }
        let loc = event.locationInWindow
        let topY = contentView.bounds.height - loc.y
        // Yield the full top floating toolbar band to Flutter so left telemetry,
        // center menus, and right fullscreen/disconnect buttons never get intercepted.
        if !cfg.relativeMode && topY < 68.0 {
            configs[winKey]?.wasInsideVideo = false
            return event
        }
        let mods = modifierMask(event.modifierFlags)
        if cfg.relativeMode {
            switch event.type {
            case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                let dx = Int32(event.deltaX.rounded())
                let dy = Int32(event.deltaY.rounded())
                if (dx != 0 || dy != 0), moveRelFn?(dx, dy, mods) == 1 {
                    return nil
                }
                return event
            default:
                break
            }
        }
        guard cfg.videoRect.contains(CGPoint(x: loc.x, y: topY)) else {
            configs[winKey]?.wasInsideVideo = false
            return event
        }
        let isMouseDown = (event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown)
        if !cfg.wasInsideVideo || isMouseDown {
            configs[winKey]?.wasInsideVideo = true
            cfg.channel?.invokeMethod("onRawInputFocus", arguments: ["clicked": isMouseDown])
        }
        let nx = (loc.x - cfg.videoRect.origin.x) / cfg.videoRect.width
        let ny = (topY - cfg.videoRect.origin.y) / cfg.videoRect.height
        let rx = cfg.originX + Int32((nx * Double(cfg.remoteW)).rounded())
        let ry = cfg.originY + Int32((ny * Double(cfg.remoteH)).rounded())

        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return (moveFn?(rx, ry, mods) == 1) ? nil : event
        case .leftMouseDown:
            return (buttonFn?(1, 1, rx, ry, mods) == 1) ? nil : event
        case .leftMouseUp:
            return (buttonFn?(1, 0, rx, ry, mods) == 1) ? nil : event
        case .rightMouseDown:
            return (buttonFn?(2, 1, rx, ry, mods) == 1) ? nil : event
        case .rightMouseUp:
            return (buttonFn?(2, 0, rx, ry, mods) == 1) ? nil : event
        case .otherMouseDown:
            let btn: UInt32 = event.buttonNumber == 2 ? 3 : (event.buttonNumber == 3 ? 4 : 5)
            return (buttonFn?(btn, 1, rx, ry, mods) == 1) ? nil : event
        case .otherMouseUp:
            let btn: UInt32 = event.buttonNumber == 2 ? 3 : (event.buttonNumber == 3 ? 4 : 5)
            return (buttonFn?(btn, 0, rx, ry, mods) == 1) ? nil : event
        case .scrollWheel:
            // Let Flutter's InputModel handle trackpad scrolling (PointerPanZoomUpdate ->
            // MOUSE_TYPE_TRACKPAD with user trackpad-speed scaling, axis lock, and
            // sub-pixel accumulation) as well as normal desktop wheel events.
            // Previously, forwarding raw pixel deltas into `solunar_raw_mouse_wheel`
            // sent them as MOUSE_TYPE_WHEEL, which multiplied every pixel by WHEEL_DELTA
            // (120) on Windows and looped N line-scrolls on macOS while bypassing
            // trackpad-speed completely.
            if !cfg.relativeMode || event.hasPreciseScrollingDeltas {
                return event
            }
            let rawX = event.scrollingDeltaX
            let rawY = event.scrollingDeltaY
            let dx: Int32 = rawX > 0 ? 1 : (rawX < 0 ? -1 : 0)
            let dy: Int32 = rawY > 0 ? 1 : (rawY < 0 ? -1 : 0)
            if (dx != 0 || dy != 0), wheelFn?(dx, dy, mods) == 1 {
                return nil
            }
            return event
        default:
            return event
        }
    }
}

// Global state for relative mouse mode
// All properties and methods must be accessed on the main thread since they
// interact with NSEvent monitors, CoreGraphics APIs, and Flutter channels.
// Note: We avoid @MainActor to maintain macOS 10.14 compatibility.
class RelativeMouseState {
    static let shared = RelativeMouseState()

    var enabled = false
    var eventMonitor: Any?
    var deltaChannel: FlutterMethodChannel?
    var accumulatedDeltaX: CGFloat = 0
    var accumulatedDeltaY: CGFloat = 0

    private init() {}
}

/// Native macOS display topology provider for SolunarCanvas (`solunar/displays`).
/// Exposes OS-authoritative physical pixels, system arrangement bounds, refresh rate,
/// rotation, primary monitor identity, and HDR/EDR capability per connected screen.
final class SolunarDisplayTopologyProvider {
    static func snapshot() -> [[String: Any]] {
        let mainId = CGMainDisplayID()
        return NSScreen.screens.enumerated().map { idx, screen in
            let displayId: CGDirectDisplayID = {
                if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    return CGDirectDisplayID(num.uint32Value)
                }
                return CGDirectDisplayID(idx + 1)
            }()
            let cgBounds = CGDisplayBounds(displayId)
            let scale = Double(screen.backingScaleFactor)
            var physW = Int((cgBounds.width * CGFloat(scale)).rounded())
            var physH = Int((cgBounds.height * CGFloat(scale)).rounded())
            var hz: Double = 60.0
            if let mode = CGDisplayCopyDisplayMode(displayId) {
                if mode.pixelWidth > 0 && mode.pixelHeight > 0 {
                    physW = mode.pixelWidth
                    physH = mode.pixelHeight
                }
                if mode.refreshRate >= 24.0 {
                    hz = mode.refreshRate
                }
            }
            if #available(macOS 12.0, *) {
                let maxFps = Double(screen.maximumFramesPerSecond)
                if maxFps >= 24.0 {
                    hz = maxFps
                }
            }
            let rotation = Int(CGDisplayRotation(displayId).rounded())
            let maxEdr = Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)
            let supportsHdr = maxEdr > 1.05
            let rawMm = CGDisplayScreenSize(displayId)
            var widthMm = Double(rawMm.width)
            var heightMm = Double(rawMm.height)
            if !widthMm.isFinite || !heightMm.isFinite
                || widthMm < 50.0 || heightMm < 50.0
                || widthMm > 4000.0 || heightMm > 4000.0 {
                // Fallback when EDID physical size is unavailable (~96 logical PPI)
                widthMm = max(120.0, Double(cgBounds.size.width) * 0.264583)
                heightMm = max(80.0, Double(cgBounds.size.height) * 0.264583)
            }
            if (physW > physH) != (widthMm > heightMm) {
                swap(&widthMm, &heightMm)
            }
            let displayName: String = {
                if #available(macOS 10.15, *) {
                    return screen.localizedName
                }
                return idx == 0 ? "Built-in Display" : "Display \(idx + 1)"
            }()
            return [
                "displayId": Int(displayId),
                "index": idx,
                "name": displayName,
                "isPrimary": displayId == mainId,
                "logicalX": Double(cgBounds.origin.x),
                "logicalY": Double(cgBounds.origin.y),
                "logicalWidth": Double(cgBounds.size.width),
                "logicalHeight": Double(cgBounds.size.height),
                "physicalWidth": physW,
                "physicalHeight": physH,
                "widthMm": widthMm,
                "heightMm": heightMm,
                "scaleFactor": scale,
                "refreshRateHz": hz,
                "rotationDegrees": rotation,
                "supportsHdr": supportsHdr,
                "maxEdr": maxEdr,
                "maxLuminanceNits": 0.0,
                "colorSpace": supportsHdr ? "displayP3" : "srgb",
                "backend": "metalDirect",
            ]
        }
    }

    static func attachChannel(messenger: FlutterBinaryMessenger) {
        let channel = FlutterMethodChannel(name: "solunar/displays", binaryMessenger: messenger)
        channel.setMethodCallHandler { call, result in
            switch call.method {
            case "getDisplays":
                result(snapshot())
            default:
                result(FlutterMethodNotImplemented)
            }
        }
    }
}

class MainFlutterWindow: NSWindow {
    private static let observedSubWindows = NSHashTable<NSWindow>.weakObjects()
    private var isRelocatingFullscreen: Bool = false
    private var pendingRelocateScreen: NSScreen?
    private var pendingRelocateWantFullscreen: Bool = true
    private var pendingRelocateCompletion: FlutterResult?
    private static let fullscreenWorkAreaSizes = NSMapTable<NSWindow, NSValue>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )
    private static let fullscreenObserver = NotificationCenter.default.addObserver(
        forName: NSWindow.willEnterFullScreenNotification,
        object: nil,
        queue: .main
    ) { notification in
        guard let window = notification.object as? NSWindow,
              let screen = window.screen else {
            return
        }
        fullscreenWorkAreaSizes.setObject(
            NSValue(size: screen.visibleFrame.size),
            forKey: window
        )
    }

    override func awakeFromNib() {
        rustdesk_core_main();
        _ = MainFlutterWindow.fullscreenObserver
        let flutterViewController = FlutterViewController.init()
        let windowFrame = self.frame
        self.contentViewController = flutterViewController
        self.setFrame(windowFrame, display: true)
        SolunarMetalDirectRenderer.shared.attach(to: flutterViewController, window: self)
        // Enable macOS Metal Extended Dynamic Range (EDR) on XDR displays so
        // 10-bit / wide-gamut CVPixelBuffer frames render without clipping.
        if let rootLayer = flutterViewController.view.layer {
            func enableEdr(_ layer: CALayer) {
                if let metalLayer = layer as? CAMetalLayer {
                    metalLayer.wantsExtendedDynamicRangeContent = true
                }
                layer.sublayers?.forEach { enableEdr($0) }
            }
            enableEdr(rootLayer)
        }
        // register self method handler
        let registrar = flutterViewController.registrar(forPlugin: "RustDeskPlugin")
        setMethodHandler(registrar: registrar)
        SolunarCvTextureRegistryStore.attachChannel(registrar: registrar, owner: self)
        SolunarDisplayTopologyProvider.attachChannel(messenger: flutterViewController.engine.binaryMessenger)
        SolunarMacGamepadBridge.shared.start()
        SolunarFramePacer.installInputMonitorIfNeeded()

        let solunarWindowChannel = FlutterMethodChannel(
            name: "solunar/window",
            binaryMessenger: flutterViewController.engine.binaryMessenger
        )
        solunarWindowChannel.setMethodCallHandler { [weak self] call, result in
            guard let self = self else {
                result(false)
                return
            }
            switch call.method {
            case "setFullScreen":
                let target = (call.arguments as? Bool) ?? false
                let isCurrentlyFullScreen = self.styleMask.contains(.fullScreen)
                if target != isCurrentlyFullScreen {
                    self.toggleFullScreen(nil)
                }
                result(target)
            case "isFullScreen":
                result(self.styleMask.contains(.fullScreen))
            case "setFramePacing":
                let enabled = (call.arguments as? Bool) ?? true
                SolunarMetalDirectRenderer.shared.setFramePacing(enabled)
                result(true)
            case "getCurrentScreenIndex":
                if let cur = self.screen, let idx = NSScreen.screens.firstIndex(of: cur) {
                    result(idx)
                } else {
                    result(0)
                }
            case "moveToScreen":
                guard let args = call.arguments as? [String: Any],
                      let screenIndex = (args["screenIndex"] as? NSNumber)?.intValue else {
                    result(false)
                    return
                }
                let screens = NSScreen.screens
                guard screenIndex >= 0 && screenIndex < screens.count else {
                    result(false)
                    return
                }
                let targetScreen = screens[screenIndex]
                let wantFs = (args["fullscreen"] as? Bool) ?? true
                if self.screen == targetScreen {
                    if wantFs && !self.styleMask.contains(.fullScreen) {
                        self.toggleFullScreen(nil)
                    }
                    result(true)
                    return
                }
                if let prev = self.pendingRelocateCompletion {
                    self.pendingRelocateCompletion = nil
                    prev(false)
                }
                let finishWithTimeout: () -> Void = { [weak self] in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                        guard let self = self, self.isRelocatingFullscreen else { return }
                        self.isRelocatingFullscreen = false
                        self.pendingRelocateScreen = nil
                        let cb = self.pendingRelocateCompletion
                        self.pendingRelocateCompletion = nil
                        cb?(true)
                    }
                }
                if self.styleMask.contains(.fullScreen) {
                    self.isRelocatingFullscreen = true
                    self.pendingRelocateScreen = targetScreen
                    self.pendingRelocateWantFullscreen = wantFs
                    self.pendingRelocateCompletion = result
                    self.toggleFullScreen(nil)
                    finishWithTimeout()
                } else {
                    self.setFrame(targetScreen.visibleFrame, display: true)
                    SolunarCvTextureRegistryStore.shared.updateDisplay(screen: targetScreen, forOwner: self)
                    if wantFs {
                        self.isRelocatingFullscreen = true
                        self.pendingRelocateScreen = nil
                        self.pendingRelocateWantFullscreen = true
                        self.pendingRelocateCompletion = result
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                            self?.toggleFullScreen(nil)
                        }
                        finishWithTimeout()
                    } else {
                        result(true)
                    }
                }
            default:
                result(FlutterMethodNotImplemented)
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didEnterFullScreenNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            SolunarCvTextureRegistryStore.shared.updateDisplay(screen: self.screen, forOwner: self)
            if self.isRelocatingFullscreen {
                self.isRelocatingFullscreen = false
                self.pendingRelocateScreen = nil
                let cb = self.pendingRelocateCompletion
                self.pendingRelocateCompletion = nil
                cb?(true)
            }
            solunarWindowChannel.invokeMethod("onFullScreenChanged", arguments: true)
        }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didExitFullScreenNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            SolunarMetalDirectRenderer.shared.disableFromSystemEvent(window: self)
            SolunarRawInputBridge.shared.remove(window: self)
            if self.isRelocatingFullscreen, let targetScreen = self.pendingRelocateScreen {
                self.pendingRelocateScreen = nil
                let wantFs = self.pendingRelocateWantFullscreen
                // Defer setFrame slightly so AppKit finishes restoring the old
                // pre-fullscreen frame before we move the window to targetScreen.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                    guard let self = self else { return }
                    self.setFrame(targetScreen.visibleFrame, display: true)
                    self.makeKeyAndOrderFront(nil)
                    SolunarCvTextureRegistryStore.shared.updateDisplay(screen: targetScreen, forOwner: self)
                    if wantFs {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                            guard let self = self, self.isRelocatingFullscreen else { return }
                            if !self.styleMask.contains(.fullScreen) {
                                self.toggleFullScreen(nil)
                            }
                        }
                    } else {
                        self.isRelocatingFullscreen = false
                        let cb = self.pendingRelocateCompletion
                        self.pendingRelocateCompletion = nil
                        cb?(true)
                    }
                }
                return
            }
            SolunarCvTextureRegistryStore.shared.updateDisplay(screen: self.screen, forOwner: self)
            solunarWindowChannel.invokeMethod("onFullScreenChanged", arguments: false)
        }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            SolunarCvTextureRegistryStore.shared.updateDisplay(screen: self?.screen, forOwner: self)
        }

        RegisterGeneratedPlugins(registry: flutterViewController)

        FlutterMultiWindowPlugin.setOnWindowCreatedCallback { controller in
            // Register the plugin which you want access from other isolate.
            let subRegistrar = controller.registrar(forPlugin: "RustDeskPlugin")
            self.setMethodHandler(registrar: subRegistrar)
            let subWindow = controller.view.window
            SolunarMetalDirectRenderer.shared.attach(to: controller, window: subWindow)
            SolunarCvTextureRegistryStore.attachChannel(registrar: subRegistrar, owner: subWindow)
            SolunarDisplayTopologyProvider.attachChannel(messenger: controller.engine.binaryMessenger)

            // Enable EDR on sub-window Metal layers for 10-bit/HDR multi-monitor setups.
            if let rootLayer = controller.view.layer {
                func enableSubEdr(_ layer: CALayer) {
                    if let metalLayer = layer as? CAMetalLayer {
                        metalLayer.wantsExtendedDynamicRangeContent = true
                    }
                    layer.sublayers?.forEach { enableSubEdr($0) }
                }
                enableSubEdr(rootLayer)
            }

            // Attach per-window solunar/window channel & screen/fullscreen observers so
            // each detached display window paces to its own monitor's refresh rate.
            let subWindowChannel = FlutterMethodChannel(
                name: "solunar/window",
                binaryMessenger: controller.engine.binaryMessenger
            )
            subWindowChannel.setMethodCallHandler { [weak controller] call, result in
                guard let win = controller?.view.window else {
                    result(false)
                    return
                }
                switch call.method {
                case "setFullScreen":
                    let target = (call.arguments as? Bool) ?? false
                    let isCurrentlyFullScreen = win.styleMask.contains(.fullScreen)
                    if target != isCurrentlyFullScreen {
                        win.toggleFullScreen(nil)
                    }
                    result(target)
                case "isFullScreen":
                    result(win.styleMask.contains(.fullScreen))
                case "setFramePacing":
                    let enabled = (call.arguments as? Bool) ?? true
                    SolunarMetalDirectRenderer.shared.setFramePacing(enabled)
                    result(true)
                default:
                    result(FlutterMethodNotImplemented)
                }
            }
            func attachSubWindowObservers(_ win: NSWindow) {
                guard !MainFlutterWindow.observedSubWindows.contains(win) else { return }
                MainFlutterWindow.observedSubWindows.add(win)
                SolunarCvTextureRegistryStore.shared.bindUnboundTextures(forRegistry: subRegistrar.textures, owner: win, screen: win.screen)
                SolunarCvTextureRegistryStore.shared.updateDisplay(screen: win.screen, forOwner: win)
                NotificationCenter.default.addObserver(
                    forName: NSWindow.didEnterFullScreenNotification,
                    object: win,
                    queue: .main
                ) { [weak win] _ in
                    SolunarCvTextureRegistryStore.shared.updateDisplay(screen: win?.screen, forOwner: win)
                    subWindowChannel.invokeMethod("onFullScreenChanged", arguments: true)
                }
                NotificationCenter.default.addObserver(
                    forName: NSWindow.didExitFullScreenNotification,
                    object: win,
                    queue: .main
                ) { [weak win] _ in
                    SolunarMetalDirectRenderer.shared.disableFromSystemEvent(window: win)
                    SolunarRawInputBridge.shared.remove(window: win)
                    SolunarCvTextureRegistryStore.shared.updateDisplay(screen: win?.screen, forOwner: win)
                    subWindowChannel.invokeMethod("onFullScreenChanged", arguments: false)
                }
                NotificationCenter.default.addObserver(
                    forName: NSWindow.willCloseNotification,
                    object: win,
                    queue: .main
                ) { [weak win] _ in
                    SolunarMetalDirectRenderer.shared.remove(window: win)
                    SolunarRawInputBridge.shared.remove(window: win)
                }
                NotificationCenter.default.addObserver(
                    forName: NSWindow.didChangeScreenNotification,
                    object: win,
                    queue: .main
                ) { [weak win] _ in
                    SolunarCvTextureRegistryStore.shared.updateDisplay(screen: win?.screen, forOwner: win)
                }
            }
            if let win = subWindow {
                attachSubWindowObservers(win)
            } else {
                DispatchQueue.main.async { [weak controller] in
                    if let win = controller?.view.window {
                        attachSubWindowObservers(win)
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak controller] in
                            if let win = controller?.view.window {
                                attachSubWindowObservers(win)
                            }
                        }
                    }
                }
            }

            DesktopDropPlugin.register(with: controller.registrar(forPlugin: "DesktopDropPlugin"))
            DeviceInfoPlusMacosPlugin.register(with: controller.registrar(forPlugin: "DeviceInfoPlusMacosPlugin"))
            FlutterCustomCursorPlugin.register(with: controller.registrar(forPlugin: "FlutterCustomCursorPlugin"))
            FPPPackageInfoPlusPlugin.register(with: controller.registrar(forPlugin: "FPPPackageInfoPlusPlugin"))
            PathProviderPlugin.register(with: controller.registrar(forPlugin: "PathProviderPlugin"))
            SqflitePlugin.register(with: controller.registrar(forPlugin: "SqflitePlugin"))
            UniLinksDesktopPlugin.register(with: controller.registrar(forPlugin: "UniLinksDesktopPlugin"))
            UrlLauncherPlugin.register(with: controller.registrar(forPlugin: "UrlLauncherPlugin"))
            WakelockPlusMacosPlugin.register(with: controller.registrar(forPlugin: "WakelockPlusMacosPlugin"))
            WindowSizePlugin.register(with: controller.registrar(forPlugin: "WindowSizePlugin"))
            TextureRgbaRendererPlugin.register(with: controller.registrar(forPlugin: "TextureRgbaRendererPlugin"))
        }

        super.awakeFromNib()
    }

    override public func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        super.order(place, relativeTo: otherWin)
        hiddenWindowAtLaunch()
    }

    /// Override window theme.
    public func setWindowInterfaceMode(window: NSWindow, themeName: String) {
        window.appearance = NSAppearance(named: themeName == "light" ? .aqua : .darkAqua)
    }

    private func enableNativeRelativeMouseMode(channel: FlutterMethodChannel) -> Bool {
        assert(Thread.isMainThread, "enableNativeRelativeMouseMode must be called on the main thread")
        let state = RelativeMouseState.shared
        if state.enabled {
            // Already enabled: update the channel so this caller receives deltas.
            state.deltaChannel = channel
            return true
        }

        // Dissociate mouse from cursor position - this locks the cursor in place
        // Do this FIRST before setting any state
        let result = CGAssociateMouseAndMouseCursorPosition(0)
        if result != CGError.success {
            NSLog("[RustDesk] Failed to dissociate mouse from cursor position: %d", result.rawValue)
            return false
        }

        // Only set state after CG call succeeds
        state.deltaChannel = channel
        state.accumulatedDeltaX = 0
        state.accumulatedDeltaY = 0

        // Add local event monitor to capture mouse delta.
        // Note: Local event monitors are always called on the main thread,
        // so accessing main-thread-only state is safe here.
        state.eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]) { [weak state] event in
            guard let state = state else { return event }
            // Guard against race: mode may be disabled between weak capture and this check.
            guard state.enabled else { return event }
            let deltaX = event.deltaX
            let deltaY = event.deltaY

            if deltaX != 0 || deltaY != 0 {
                // Accumulate delta (main thread only - NSEvent local monitors always run on main thread)
                state.accumulatedDeltaX += deltaX
                state.accumulatedDeltaY += deltaY

                // Only send if we have integer movement
                let intX = Int(state.accumulatedDeltaX)
                let intY = Int(state.accumulatedDeltaY)

                if intX != 0 || intY != 0 {
                    state.accumulatedDeltaX -= CGFloat(intX)
                    state.accumulatedDeltaY -= CGFloat(intY)

                    // Send delta to Flutter (already on main thread)
                    state.deltaChannel?.invokeMethod("onMouseDelta", arguments: ["dx": intX, "dy": intY])
                }
            }

            return event
        }

        // Check if monitor was created successfully
        if state.eventMonitor == nil {
            NSLog("[RustDesk] Failed to create event monitor for relative mouse mode")
            // Re-associate mouse since we failed
            CGAssociateMouseAndMouseCursorPosition(1)
            state.deltaChannel = nil
            return false
        }

        // Set enabled LAST after everything succeeds
        state.enabled = true
        return true
    }

    private func disableNativeRelativeMouseMode() {
        assert(Thread.isMainThread, "disableNativeRelativeMouseMode must be called on the main thread")
        let state = RelativeMouseState.shared
        if !state.enabled { return }

        state.enabled = false

        // Remove event monitor
        if let monitor = state.eventMonitor {
            NSEvent.removeMonitor(monitor)
            state.eventMonitor = nil
        }

        state.deltaChannel = nil
        state.accumulatedDeltaX = 0
        state.accumulatedDeltaY = 0

        // Re-associate mouse with cursor position (non-blocking with async retry)
        let result = CGAssociateMouseAndMouseCursorPosition(1)
        if result != CGError.success {
            NSLog("[RustDesk] Failed to re-associate mouse with cursor position: %d, scheduling retry...", result.rawValue)
            // Non-blocking retry after 50ms
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                let retryResult = CGAssociateMouseAndMouseCursorPosition(1)
                if retryResult != CGError.success {
                    NSLog("[RustDesk] Retry failed to re-associate mouse: %d. Cursor may remain locked.", retryResult.rawValue)
                }
            }
        }
    }

    public func setMethodHandler(registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "org.solunar.solunardesk/host", binaryMessenger: registrar.messenger)
        channel.setMethodCallHandler({
            (call, result) -> Void in
                switch call.method {
                case "setWindowTheme":
                    let arg = call.arguments as! [String: Any]
                    let themeName = arg["themeName"] as? String
                    guard let window = registrar.view?.window else {
                        result(nil)
                        return
                    }
                    self.setWindowInterfaceMode(window: window,themeName: themeName ?? "light")
                    result(nil)
                    break;
                case "terminate":
                    NSApplication.shared.terminate(self)
                    result(nil)
                case "canRecordAudio":
                    switch AVCaptureDevice.authorizationStatus(for: .audio) {
                    case .authorized:
                        result(1)
                        break
                    case .notDetermined:
                        result(0)
                        break
                    default:
                        result(-1)
                        break
                    }
                case "requestRecordAudio":
                    AVCaptureDevice.requestAccess(for: .audio, completionHandler: { granted in
                        DispatchQueue.main.async {
                            result(granted)
                        }
                    })
                    break
                case "bumpMouse":
                    var dx = 0
                    var dy = 0

                    if let argMap = call.arguments as? [String: Any] {
                        dx = (argMap["dx"] as? Int) ?? 0
                        dy = (argMap["dy"] as? Int) ?? 0
                    }
                    else if let argList = call.arguments as? [Any] {
                        dx = argList.count >= 1 ? (argList[0] as? Int) ?? 0 : 0
                        dy = argList.count >= 2 ? (argList[1] as? Int) ?? 0 : 0
                    }

                    var mouseLoc: CGPoint

                    if let dummyEvent = CGEvent(source: nil) { // can this ever fail?
                        mouseLoc = dummyEvent.location
                    }
                    else if let screenFrame = NSScreen.screens.first?.frame {
                        // NeXTStep: Origin is lower-left of primary screen, positive is up
                        // Cocoa Core Graphics: Origin is upper-left of primary screen, positive is down
                        let nsMouseLoc = NSEvent.mouseLocation

                        mouseLoc = CGPoint(
                            x: nsMouseLoc.x,
                            y: NSHeight(screenFrame) - nsMouseLoc.y)
                    }
                    else {
                        result(false)
                        break
                    }

                    let newLoc = CGPoint(x: mouseLoc.x + CGFloat(dx), y: mouseLoc.y + CGFloat(dy))

                    CGDisplayMoveCursorToPoint(0, newLoc)

                    // By default, Cocoa suppresses mouse events briefly after a call to warp the
                    // cursor to a new location. This is good if you want to draw the user's
                    // attention to the fact that the mouse is now in a particular location, but
                    // it's bad in this case; we get called as part of the handling of edge
                    // scrolling, which means the mouse is typically still in motion, and we want
                    // the cursor to keep moving smoothly uninterrupted.
                    //
                    // This function's main action is to toggle whether the mouse cursor is
                    // associated with the mouse position, but setting it to true when it's
                    // already true has the side-effect of cancelling this motion suppression.
                    //
                    // However, we must NOT call this when relative mouse mode is active,
                    // as it would break the pointer lock established by enableNativeRelativeMouseMode.
                    if !RelativeMouseState.shared.enabled {
                        CGAssociateMouseAndMouseCursorPosition(1 /* true */)
                    }

                    result(true)

                case "enableNativeRelativeMouseMode":
                    let success = self.enableNativeRelativeMouseMode(channel: channel)
                    result(success)

                case "disableNativeRelativeMouseMode":
                    self.disableNativeRelativeMouseMode()
                    result(true)

                case "getMacOSWorkAreaSize":
                    guard Thread.isMainThread,
                          let window = registrar.view?.window,
                          let size = MainFlutterWindow.fullscreenWorkAreaSizes
                            .object(forKey: window)?.sizeValue else {
                        result(nil)
                        break
                    }
                    result([Double(size.width), Double(size.height)])

                case "getCursorRelativeToWindow":
                    guard let window = registrar.view?.window else {
                        result(nil)
                        break
                    }
                    let mouse = NSEvent.mouseLocation
                    let frame = window.frame
                    // Cocoa Y is bottom-up; convert to Flutter top-down logical coordinates.
                    let dx = Double(mouse.x - frame.origin.x)
                    let dy = Double((frame.origin.y + frame.size.height) - mouse.y)
                    result([
                        "dx": dx,
                        "dy": dy,
                        "width": Double(frame.size.width),
                        "height": Double(frame.size.height),
                    ])

                case "setCmAuraMode":
                    guard let window = registrar.view?.window else {
                        result(nil)
                        break
                    }
                    let args = call.arguments as? [String: Any]
                    let docked = (args?["docked"] as? Bool) ?? false
                    DispatchQueue.main.async {
                        window.standardWindowButton(.closeButton)?.isHidden = true
                        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
                        window.standardWindowButton(.zoomButton)?.isHidden = true
                        window.titleVisibility = .hidden
                        window.titlebarAppearsTransparent = true
                        window.isOpaque = false
                        window.backgroundColor = .clear
                        window.hasShadow = !docked
                        window.level = .floating
                        if let vc = window.contentViewController as? FlutterViewController {
                            vc.backgroundColor = .clear
                            vc.view.wantsLayer = true
                            vc.view.layer?.backgroundColor = NSColor.clear.cgColor
                        }
                        window.contentView?.wantsLayer = true
                        window.contentView?.layer?.backgroundColor = NSColor.clear.cgColor
                        window.invalidateShadow()
                        result(nil)
                    }

                case "setCmWindowBounds":
                    guard let window = registrar.view?.window,
                          let args = call.arguments as? [String: Any],
                          let width = (args["width"] as? NSNumber)?.doubleValue,
                          let height = (args["height"] as? NSNumber)?.doubleValue,
                          width > 0, height > 0 else {
                        result(false)
                        break
                    }
                    DispatchQueue.main.async {
                        let visible = (window.screen ?? NSScreen.main)?.visibleFrame
                            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
                        let w = CGFloat(width)
                        let h = CGFloat(height)
                        let x = visible.maxX - w
                        let rawY = visible.minY + ((visible.height - h) * 0.50).rounded()
                        let maxY = max(visible.minY, visible.maxY - h)
                        let y = min(max(rawY, visible.minY), maxY)
                        window.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
                        result(true)
                    }

                default:
                    result(FlutterMethodNotImplemented)
                }
        })
    }
}
