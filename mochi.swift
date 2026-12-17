// mochi.swift — トラックパッドの圧力で 3D の餅をへこませるミニゲーム（SceneKit）
//
// ビルド:  swiftc -O mochi.swift -o mochi
// 実行  :  ./mochi          … A: NSEvent.pressure（公開 API。クリックの振動あり）
//          ./mochi --raw    … B: MultitouchSupport（非公開。複数の指・クリックなし・振動なし）
//
// B は非公開 API のため macOS 更新で壊れる可能性があり、App Store には出せません。
// ↑/↓ キーで感度、R でリセット、Esc で終了。

import Cocoa
import SceneKit
import simd
import Darwin

let useRaw = CommandLine.arguments.contains("--raw")

/// 表示言語: 日本語環境なら日本語、それ以外は英語（--ja / --en で強制）
let isJa: Bool = {
    if CommandLine.arguments.contains("--en") { return false }
    if CommandLine.arguments.contains("--ja") { return true }
    return Locale.preferredLanguages.first?.hasPrefix("ja") ?? false
}()
func L(_ ja: String, _ en: String) -> String { isJa ? ja : en }

// MARK: - B: MultitouchSupport（非公開）

private let rawLock = NSLock()
struct RawFinger { var id: Int; var nx: CGFloat; var ny: CGFloat; var z: CGFloat }
private var rawFingers: [RawFinger] = []   // 接触中の全指（コールバックスレッドで更新）
private var mtDevices: CFArray?            // デバイスを生かしておく

/// MTTouch 構造体（1 本あたり 96 バイト）:
/// fingerID は +24 の Int32、state は +20 の Int32、正規化位置 (x, y) は +32 / +36 の Float、zTotal（接触量）は +48 の Float
private let mtCallback: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32 = {
    _, data, count, _, _ in
    var list: [RawFinger] = []
    if let data = data {
        for i in 0..<Int(count) {
            let base = data + i * 96
            let state = base.load(fromByteOffset: 20, as: Int32.self)
            guard state == 4 || state == 5 else { continue }
            list.append(RawFinger(id: Int(base.load(fromByteOffset: 24, as: Int32.self)),
                                  nx: CGFloat(base.load(fromByteOffset: 32, as: Float.self)),
                                  ny: CGFloat(base.load(fromByteOffset: 36, as: Float.self)),
                                  z: CGFloat(base.load(fromByteOffset: 48, as: Float.self))))
        }
    }
    rawLock.lock(); rawFingers = list; rawLock.unlock()
    return 0
}

func startRawMultitouch() -> Bool {
    let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
    guard let h = dlopen(path, RTLD_NOW),
          let sCreate = dlsym(h, "MTDeviceCreateList"),
          let sReg = dlsym(h, "MTRegisterContactFrameCallback"),
          let sStart = dlsym(h, "MTDeviceStart") else { return false }
    typealias CreateList = @convention(c) () -> Unmanaged<CFArray>
    typealias Register = @convention(c) (UnsafeMutableRawPointer, @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32) -> Void
    typealias Start = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
    let create = unsafeBitCast(sCreate, to: CreateList.self)
    let register = unsafeBitCast(sReg, to: Register.self)
    let start = unsafeBitCast(sStart, to: Start.self)
    let list = create().takeRetainedValue()
    mtDevices = list
    let n = CFArrayGetCount(list)
    if n == 0 { return false }
    for i in 0..<n {
        let dev = UnsafeMutableRawPointer(mutating: CFArrayGetValueAtIndex(list, i))!
        register(dev, mtCallback)
        start(dev, 0)
    }
    return true
}

// MARK: - ユーティリティ

func clamp(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat { min(max(v, lo), hi) }
func smoothstep(_ t: CGFloat) -> CGFloat { let u = clamp(t, 0, 1); return u * u * (3 - 2 * u) }

/// 環境光（スタジオ風の明るい空とソフトボックス）を絵として作る
func makeEnvironmentImage() -> NSImage {
    NSImage(size: NSSize(width: 1024, height: 512), flipped: false) { r in
        NSGradient(colors: [NSColor(red: 0.62, green: 0.56, blue: 0.50, alpha: 1),   // 下: 暖かい床の照り返し
                            NSColor(red: 0.92, green: 0.90, blue: 0.87, alpha: 1),
                            NSColor(red: 1.00, green: 1.00, blue: 1.00, alpha: 1)])!.draw(in: r, angle: 90)
        NSColor.white.setFill()
        NSBezierPath(roundedRect: NSRect(x: 150, y: 300, width: 220, height: 110), xRadius: 18, yRadius: 18).fill()
        NSBezierPath(roundedRect: NSRect(x: 640, y: 270, width: 160, height: 150), xRadius: 18, yRadius: 18).fill()
        NSColor(red: 1, green: 0.95, blue: 0.85, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 420, y: 430, width: 220, height: 50), xRadius: 14, yRadius: 14).fill()
        return true
    }
}

// MARK: - 生地テクスチャ（手続き生成）: 細かなしわ・繊維の凹凸（法線マップ）と、粉のムラ（色マップ）

private func hash2(_ x: Int, _ y: Int, _ seed: UInt32) -> Float {
    var h = UInt32(truncatingIfNeeded: x) &* 374761393 &+ UInt32(truncatingIfNeeded: y) &* 668265263 &+ seed &* 2246822519
    h = (h ^ (h >> 13)) &* 1274126177
    h ^= h >> 16
    return Float(h & 0xFFFFFF) / Float(0x1000000)
}
private func vnoise(_ x: Float, _ y: Float, _ seed: UInt32) -> Float {
    let fxl = floor(x), fyl = floor(y)
    let xi = Int(fxl), yi = Int(fyl)
    let fx = x - fxl, fy = y - fyl
    let sx = fx * fx * (3 - 2 * fx), sy = fy * fy * (3 - 2 * fy)
    let a = hash2(xi, yi, seed), b = hash2(xi + 1, yi, seed)
    let c = hash2(xi, yi + 1, seed), d = hash2(xi + 1, yi + 1, seed)
    return a + (b - a) * sx + (c - a) * sy + (a - b - c + d) * sx * sy
}
private func fbm(_ x: Float, _ y: Float, _ oct: Int, _ seed: UInt32) -> Float {
    var s: Float = 0, a: Float = 0.5, f: Float = 1
    for o in 0..<oct { s += a * vnoise(x * f, y * f, seed &+ UInt32(o) &* 31); f *= 2.03; a *= 0.5 }
    return s
}
private func sstep(_ a: Float, _ b: Float, _ x: Float) -> Float {
    let t = min(max((x - a) / (b - a), 0), 1); return t * t * (3 - 2 * t)
}
private func rgbaImage(_ rgba: [UInt8], _ n: Int) -> NSImage {
    var data = rgba
    let cg: CGImage? = data.withUnsafeMutableBytes { buf in
        CGContext(data: buf.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
    }
    return NSImage(cgImage: cg!, size: NSSize(width: n, height: n))
}

func makeDoughTextures(size n: Int = 1024) -> (diffuse: NSImage, normal: NSImage) {
    var h = [Float](repeating: 0, count: n * n)
    let inv = 1 / Float(n)
    // 1) 高さ: 大きなうねり + ゆがめたしわ（ridge）+ 細かな粒
    for py in 0..<n {
        for px in 0..<n {
            let x = Float(px) * inv, y = Float(py) * inv
            let wx = fbm(x * 5 + 3.1, y * 5, 3, 11), wy = fbm(x * 5, y * 5 + 7.3, 3, 12)
            let ridge = 1 - abs(2 * vnoise((x + 0.12 * wx) * 26, (y + 0.12 * wy) * 26, 21) - 1)
            // 餅はなめらか: ごくゆるいムラと、ほんの少しの肌理だけ（しわ・繊維は紙に見えるので入れない）
            h[py * n + px] = 0.55 * fbm(x * 5, y * 5, 3, 1) + 0.02 * ridge * ridge + 0.03 * fbm(x * 60, y * 60, 2, 3)
        }
    }
    // 2) 繊維: 低周波の流れに沿った短い筋を大量に重ねる
    var rng = SystemRandomNumberGenerator()
    for _ in 0..<0 {          // 繊維の筋は無効（紙っぽくなるため）。復活させるならここを増やす
        var px = Float.random(in: 0..<Float(n), using: &rng), py = Float.random(in: 0..<Float(n), using: &rng)
        var a = fbm(px * inv * 3, py * inv * 3, 3, 40) * 4 * .pi
        let len = Int.random(in: 14...54, using: &rng)
        let amp = Float.random(in: 0.010...0.030, using: &rng)
        for s in 0..<len {
            let taper = sin(.pi * Float(s) / Float(len))
            let ix = Int(px), iy = Int(py)
            if ix > 1 && iy > 1 && ix < n - 2 && iy < n - 2 {
                h[iy * n + ix] += amp * taper
                h[iy * n + ix + 1] += amp * taper * 0.4
                h[(iy + 1) * n + ix] += amp * taper * 0.4
            }
            px += cos(a); py += sin(a)
            a += Float.random(in: -0.08...0.08, using: &rng)
        }
    }
    // 3) 法線マップと色マップ
    var nrm = [UInt8](repeating: 255, count: n * n * 4)
    var dif = [UInt8](repeating: 255, count: n * n * 4)
    let strength: Float = 3
    for py in 0..<n {
        for px in 0..<n {
            let i = py * n + px
            let l = h[py * n + max(px - 1, 0)], r = h[py * n + min(px + 1, n - 1)]
            let u = h[max(py - 1, 0) * n + px], d = h[min(py + 1, n - 1) * n + px]
            var nx = (l - r) * strength, ny = (u - d) * strength, nz: Float = 1
            let m = (nx * nx + ny * ny + nz * nz).squareRoot()
            nx /= m; ny /= m; nz /= m
            nrm[i * 4] = UInt8(max(0, min(255, (nx * 0.5 + 0.5) * 255)))
            nrm[i * 4 + 1] = UInt8(max(0, min(255, (ny * 0.5 + 0.5) * 255)))
            nrm[i * 4 + 2] = UInt8(max(0, min(255, (nz * 0.5 + 0.5) * 255)))

            let x = Float(px) * inv, y = Float(py) * inv
            let hv = min(max(h[i], 0), 1.3)
            var c = SIMD3<Float>(0.975, 0.955, 0.915) * (0.93 + 0.10 * hv)         // くぼみはわずかに暗く
            c *= 1 + 0.025 * (fbm(x * 4, y * 4, 3, 50) - 0.5)                       // ゆるい色ムラ
            c += SIMD3<Float>(0.012, 0.004, -0.004) * (fbm(x * 6, y * 6, 3, 60) - 0.5) * 2   // ほんのり黄みのムラ
            // 粉（片栗粉）: まだらに白く乗る
            let patch = sstep(0.60, 0.82, fbm(x * 14, y * 14, 3, 70))
            let grain = hash2(px, py, 9) > 0.45 ? Float(1) : 0.25
            let dust = patch * grain
            c = c + (SIMD3<Float>(1, 1, 0.99) - c) * (0.55 * dust)
            if hash2(px, py, 77) > 0.9975 { c = SIMD3<Float>(1, 1, 1) }               // 粉の粒
            dif[i * 4] = UInt8(max(0, min(255, c.x * 255)))
            dif[i * 4 + 1] = UInt8(max(0, min(255, c.y * 255)))
            dif[i * 4 + 2] = UInt8(max(0, min(255, c.z * 255)))
        }
    }
    return (rgbaImage(dif, n), rgbaImage(nrm, n))
}

func makeBackgroundImage() -> NSImage {
    NSImage(size: NSSize(width: 4, height: 512), flipped: false) { r in
        NSGradient(colors: [NSColor(red: 0.90, green: 0.82, blue: 0.74, alpha: 1),
                            NSColor(red: 0.99, green: 0.96, blue: 0.91, alpha: 1)])!.draw(in: r, angle: 90)
        return true
    }
}

// MARK: - ビュー（入力・バネ・ゲーム・HUD。3D の餅は背面の SCNView）

final class MochiView: NSView {
    // 餅の寸法（SceneKit の単位）
    let halfW = 2.0
    let domeH = 1.25
    let sagH = 0.30                // 皿の下に隠れる側
    let dentR = 0.78               // 局所へこみの半径
    let U = 72, V = 52             // メッシュの分割（経度・緯度）

    // 3D
    let scnView = SCNView()
    let mochiNode = SCNNode()
    let mochiMat = SCNMaterial()
    var base: [SIMD3<Double>] = []
    var upperW: [Double] = []
    var uvs: [CGPoint] = []
    var element: SCNGeometryElement!

    // 入力（A）
    var aDown = false
    var aPressure: CGFloat = 0
    var aPoint = CGPoint.zero
    var aStage = 0          // 診断用: NSEvent.stage
    var aMax: CGFloat = 0   // 診断用: これまでの最大の生の値
    // 入力（B）
    var rawPeak: CGFloat = 1.0
    var rawGain: CGFloat = useRaw ? 1.0 : 1.8   // 感度（A/B 共通、↑↓ で調整）

    // 状態: 指（A はマウス 1 本）ごとにバネを持つ
    struct Spring {
        var x: CGFloat = 0          // へこみ量（0〜1、戻り時は負へオーバーシュート）
        var v: CGFloat = 0
        var rampT: CGFloat = 0
        var hx: Double = 0          // へこみの中心（餅のローカル座標 x, z）
        var hz: Double = 0
        var hit = false             // 押し始めが餅の上だったか
        var down = false
        var relT: CGFloat = 0       // 離してからの経過時間（へこみが広がりながら戻る）
    }
    var springs: [Int: Spring] = [:]
    var marks: [(CGPoint, CGFloat, Bool)] = []   // B: 指の表示用（位置, 圧力, 餅の上か）
    var touching = false            // 餅の上で押している指がある
    var x: CGFloat = 0              // 最も深いへこみ量（全体の潰れ・ゲージ判定に使う）
    var gauge: CGFloat = 0
    var count = 0
    var flashT: CGFloat = 0
    var overT: CGFloat = 0
    var last = CACurrentMediaTime()

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        if #available(macOS 10.11, *) {
            pressureConfiguration = NSPressureConfiguration(pressureBehavior: .primaryGeneric)
        }
        buildBaseMesh()
        buildScene(frame: frame)
        let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: 3D シーン

    func buildScene(frame: NSRect) {
        let scene = SCNScene()
        scene.background.contents = makeBackgroundImage()
        scene.lightingEnvironment.contents = makeEnvironmentImage()
        scene.lightingEnvironment.intensity = 1.1

        // カメラ（HDR・ブルーム・環境遮蔽・ほのかな周辺減光）
        let cam = SCNCamera()
        cam.fieldOfView = 42
        cam.zNear = 0.1; cam.zFar = 60
        cam.wantsHDR = true
        cam.bloomIntensity = 0.25
        cam.bloomThreshold = 0.85
        cam.bloomBlurRadius = 8
        cam.screenSpaceAmbientOcclusionIntensity = 1.0
        cam.screenSpaceAmbientOcclusionRadius = 0.8
        cam.vignettingIntensity = 0.10
        cam.vignettingPower = 1.2
        cam.exposureOffset = 1.4             // HDR のトーンマップで暗くなる分を持ち上げる
        cam.whitePoint = 1.6
        let camNode = SCNNode(); camNode.camera = cam
        camNode.position = SCNVector3(0, 3.9, 6.6)
        let target = SCNNode(); target.position = SCNVector3(0, 0.55, 0)
        scene.rootNode.addChildNode(target)
        camNode.constraints = [SCNLookAtConstraint(target: target)]
        scene.rootNode.addChildNode(camNode)

        // 主光源（影つき）と補助光
        let key = SCNLight()
        key.type = .directional
        key.color = NSColor(red: 1.0, green: 0.96, blue: 0.90, alpha: 1)
        key.intensity = 1500
        key.castsShadow = true
        key.shadowMode = .deferred
        key.shadowColor = NSColor(white: 0, alpha: 0.38)
        key.shadowRadius = 9
        key.shadowSampleCount = 16
        key.shadowMapSize = CGSize(width: 2048, height: 2048)
        let keyNode = SCNNode(); keyNode.light = key
        keyNode.position = SCNVector3(-3.5, 7, 4)
        keyNode.constraints = [SCNLookAtConstraint(target: target)]
        scene.rootNode.addChildNode(keyNode)

        let fill = SCNLight()
        fill.type = .omni
        fill.color = NSColor(red: 1.0, green: 0.88, blue: 0.80, alpha: 1)
        fill.intensity = 350
        let fillNode = SCNNode(); fillNode.light = fill
        fillNode.position = SCNVector3(4.5, 2.5, 3.5)
        scene.rootNode.addChildNode(fillNode)

        // 机と皿
        let floor = SCNFloor()
        floor.reflectivity = 0
        let fm = SCNMaterial()
        fm.lightingModel = .physicallyBased
        fm.diffuse.contents = NSColor(red: 0.99, green: 0.95, blue: 0.89, alpha: 1)
        fm.roughness.contents = 0.85; fm.metalness.contents = 0.0
        floor.materials = [fm]
        let floorNode = SCNNode(geometry: floor); floorNode.position = SCNVector3(0, -0.30, 0)
        scene.rootNode.addChildNode(floorNode)

        let plate = SCNCylinder(radius: 2.95, height: 0.30)
        plate.radialSegmentCount = 96
        let pm = SCNMaterial()
        pm.lightingModel = .physicallyBased
        pm.diffuse.contents = NSColor(red: 0.36, green: 0.22, blue: 0.15, alpha: 1)
        pm.roughness.contents = 0.38; pm.metalness.contents = 0.0
        plate.materials = [pm]
        let plateNode = SCNNode(geometry: plate); plateNode.position = SCNVector3(0, -0.15, 0)
        scene.rootNode.addChildNode(plateNode)

        // 餅の素材: 物理ベース。つやゲージで粗さが下がる。縁にほんのり透け感
        mochiMat.lightingModel = .physicallyBased
        let tex = makeDoughTextures()
        mochiMat.diffuse.contents = tex.diffuse
        mochiMat.normal.contents = tex.normal
        mochiMat.normal.intensity = 0.3
        mochiMat.roughness.contents = 0.6
        mochiMat.metalness.contents = 0.0
        mochiMat.isDoubleSided = true
        mochiMat.shaderModifiers = [.fragment: """
            float fres = pow(1.0 - saturate(dot(_surface.normal, _surface.view)), 2.5);
            _output.color.rgb += fres * float3(0.10, 0.045, 0.03);
            """]
        mochiNode.castsShadow = true
        scene.rootNode.addChildNode(mochiNode)
        updateMesh()

        scnView.frame = frame
        scnView.autoresizingMask = [.width, .height]
        scnView.scene = scene
        scnView.antialiasingMode = .multisampling4X
        scnView.preferredFramesPerSecond = 60
        scnView.rendersContinuously = true
        scnView.allowsCameraControl = false
        scnView.backgroundColor = NSColor(red: 0.95, green: 0.9, blue: 0.84, alpha: 1)
    }

    // MARK: 餅メッシュ

    func buildBaseMesh() {
        var indices: [UInt32] = []
        for i in 0...V {
            let v = Double.pi * Double(i) / Double(V)
            let sv = sin(v), cv = cos(v)
            let h = cv >= 0 ? domeH : sagH
            for j in 0..<U {
                let u = 2 * Double.pi * Double(j) / Double(U)
                base.append(SIMD3(halfW * sv * cos(u), h * cv, halfW * sv * sin(u)))
                upperW.append(cv >= 0 ? Double(smoothstep(CGFloat(cv / 0.35))) : 0)
                // テクスチャ座標: 頂点から見た「等距離の円盤」への投影（継ぎ目なし・頂点のゆがみ小）
                let rho = 0.5 * min(v, Double.pi / 2) / (Double.pi / 2)
                uvs.append(CGPoint(x: 0.5 + rho * cos(u), y: 0.5 + rho * sin(u)))
            }
        }
        for i in 0..<V {
            for j in 0..<U {
                let a = UInt32(i * U + j), b = UInt32(i * U + (j + 1) % U)
                let c = UInt32((i + 1) * U + j), d = UInt32((i + 1) * U + (j + 1) % U)
                indices += [a, b, c, b, d, c]
            }
        }
        element = SCNGeometryElement(indices: indices, primitiveType: .triangles)
    }

    /// 全体の潰れ + 指ごとの局所へこみ（周りが少し盛り上がる）で頂点を動かす
    func updateMesh() {
        let sq = Double(max(x, -0.3))
        let sy = 1 - 0.30 * sq, sx = 1 + 0.16 * sq
        let live = springs.values.filter { abs($0.x) > 0.01 }
        var P = base
        for k in 0..<P.count {
            var p = base[k]
            p.x *= sx; p.z *= sx; p.y *= sy
            let uw = upperW[k]
            if uw > 0 {
                for s in live {
                    // 離したあとは、へこみが周りへ流れて広がりながら浅くなる
                    let R = dentR * (1 + 0.9 * (1 - exp(-Double(s.relT) * 2.5)))
                    let depth = 0.78 * Double(s.x) * dentR / R * (1 + 0.35 * (R / dentR - 1))
                    // ↑ 広がった分だけ少し薄めて、体積がおおむね保たれるようにする
                    let dx = p.x - s.hx, dz = p.z - s.hz
                    let r = (dx * dx + dz * dz).squareRoot()
                    let g = exp(-(r / R) * (r / R))
                    let ring = exp(-pow((r - R * 1.5) / (R * 0.6), 2))
                    p.y -= depth * g * uw
                    p.y += 0.14 * depth * ring * uw
                    let inward = -0.10 * depth * g * uw / R          // へこみに向けて少し寄る
                    p.x += inward * dx; p.z += inward * dz
                }
            }
            if base[k].y >= 0 { p.y = max(p.y, 0.04) }
            P[k] = p
        }
        // 法線: 隣の頂点との差の外積（経度は一周つなぐ）
        // 接線（法線マップ用）: テクスチャの u/v 軸が向く方向。放射方向 dv と周方向 du から作る
        var N = [SIMD3<Double>](repeating: .zero, count: P.count)
        var tan = [Float](repeating: 0, count: P.count * 4)
        func setTangent(_ k: Int, _ t: SIMD3<Double>, _ w: Double) {
            tan[k * 4] = Float(t.x); tan[k * 4 + 1] = Float(t.y); tan[k * 4 + 2] = Float(t.z); tan[k * 4 + 3] = Float(w)
        }
        for i in 1..<V {
            for j in 0..<U {
                let k = i * U + j
                let du = P[i * U + (j + 1) % U] - P[i * U + (j + U - 1) % U]
                let dv = P[(i + 1) * U + j] - P[(i - 1) * U + j]
                let n = simd_cross(du, dv)
                let nn = simd_length(n) > 1e-12 ? simd_normalize(n) : SIMD3(0, 1, 0)
                N[k] = nn
                let phi = 2 * Double.pi * Double(j) / Double(U)
                let du1 = simd_length(du) > 1e-12 ? simd_normalize(du) : SIMD3(1, 0, 0)
                let dv1 = simd_length(dv) > 1e-12 ? simd_normalize(dv) : SIMD3(0, 0, 1)
                let T = simd_normalize(cos(phi) * dv1 - sin(phi) * du1)
                let B = sin(phi) * dv1 + cos(phi) * du1
                setTangent(k, T, simd_dot(simd_cross(nn, T), B) < 0 ? -1 : 1)
            }
        }
        var top = SIMD3<Double>.zero, bot = SIMD3<Double>.zero
        for j in 0..<U { top += N[U + j]; bot += N[(V - 1) * U + j] }
        let nt = simd_normalize(top), nb = simd_normalize(bot)
        for j in 0..<U {
            N[j] = nt; N[V * U + j] = nb
            setTangent(j, SIMD3(1, 0, 0), 1); setTangent(V * U + j, SIMD3(1, 0, 0), 1)
        }

        let verts = P.map { SCNVector3($0.x, $0.y, $0.z) }
        let norms = N.map { SCNVector3($0.x, $0.y, $0.z) }
        let tanSrc = SCNGeometrySource(data: tan.withUnsafeBufferPointer { Data(buffer: $0) },
                                       semantic: .tangent, vectorCount: P.count, usesFloatComponents: true,
                                       componentsPerVector: 4, bytesPerComponent: 4, dataOffset: 0, dataStride: 16)
        let geo = SCNGeometry(sources: [SCNGeometrySource(vertices: verts), SCNGeometrySource(normals: norms),
                                        SCNGeometrySource(textureCoordinates: uvs), tanSrc],
                              elements: [element])
        geo.materials = [mochiMat]
        mochiNode.geometry = geo
    }

    /// 画面上の点を餅の表面へ飛ばして、ローカル座標 (x, z) を返す
    func surfaceHit(_ pt: CGPoint) -> (Double, Double)? {
        let r = scnView.hitTest(pt, options: [.rootNode: mochiNode, .searchMode: SCNHitTestSearchMode.closest.rawValue])
        guard let h = r.first, h.node === mochiNode else { return nil }
        return (Double(h.localCoordinates.x), Double(h.localCoordinates.z))
    }

    // MARK: A: 公開 API

    func updateA(_ e: NSEvent) {
        aPressure = max(CGFloat(e.pressure), 0)      // 1 を超える値も通す（ゲイン後に clamp）
        aStage = e.stage
        aMax = max(aMax, aPressure)
        aPoint = convert(e.locationInWindow, from: nil)
    }
    override func mouseDown(with e: NSEvent) { aDown = true; updateA(e) }
    override func mouseDragged(with e: NSEvent) { updateA(e) }
    override func pressureChange(with e: NSEvent) { updateA(e) }
    override func mouseUp(with e: NSEvent) { aDown = false; aPressure = 0 }

    override func keyDown(with e: NSEvent) {
        switch e.keyCode {
        case 126: rawGain = min(rawGain * 1.15, 8)      // ↑
        case 125: rawGain = max(rawGain / 1.15, 0.2)    // ↓
        case 53: NSApp.terminate(nil)                   // Esc
        default:
            if e.charactersIgnoringModifiers?.lowercased() == "r" { gauge = 0; count = 0; aMax = 0 }
        }
    }

    // MARK: 入力の統合

    /// 現在の入力: 指ごとの (id, 圧力 0〜1, 位置)
    func readInputs(dt: CGFloat) -> [(id: Int, p: CGFloat, pt: CGPoint)] {
        if !useRaw {
            return aDown ? [(0, clamp(aPressure * rawGain, 0, 1), aPoint)] : []
        }
        guard let w = window, w.isKeyWindow else { return [] }
        rawLock.lock(); let fs = rawFingers; rawLock.unlock()
        // 生値をゆるい自動スケールで 0〜1 へ（ピークはゆっくり減衰）
        let zmax = fs.map { $0.z }.max() ?? 0
        rawPeak = max(rawPeak * (1 - 0.02 * dt), zmax, 1.0)
        // トラックパッド全面をウィンドウ全面に対応させる
        return fs.filter { $0.z > 0.05 }.map {
            ($0.id, clamp($0.z / rawPeak * rawGain, 0, 1),
             CGPoint(x: $0.nx * bounds.width, y: $0.ny * bounds.height))
        }
    }

    /// 1 本のバネを進める: 押すときは減衰強め、離すとぷるんと戻る
    func step(_ s: inout Spring, target: CGFloat, dt: CGFloat) {
        // 押すとき: やや素直に沈む。離すとき: 弾むのではなく、粘りで「ぬるっ」と戻る（ほぼ臨界減衰）
        let k: CGFloat = s.down ? 200 : 38
        let zeta: CGFloat = s.down ? 1.25 : 1.1
        let c = 2 * zeta * sqrt(k)
        let steps = 4
        let h = dt / CGFloat(steps)
        for _ in 0..<steps {
            let a = k * (target - s.x) - c * s.v
            s.v += a * h
            s.x += s.v * h
        }
        s.x = clamp(s.x, -0.45, 1.25)
    }

    // MARK: 更新

    func tick() {
        let now = CACurrentMediaTime()
        let dt = CGFloat(min(now - last, 1.0 / 30.0))
        last = now

        let inputs = readInputs(dt: dt)
        let live = Set(inputs.map { $0.id })
        marks = []
        for inp in inputs {
            var s = springs[inp.id] ?? Spring()
            let hit = surfaceHit(inp.pt)
            if !s.down {                     // 押し始め
                s.down = true; s.rampT = 0; s.relT = 0
                s.hit = hit != nil
                if let h = hit { s.hx = h.0; s.hz = h.1 }
            }
            s.rampT += dt
            if s.hit, let h = hit {          // へこみの中心を指に追従させる
                let a = Double(min(1, dt * 8))
                s.hx += (h.0 - s.hx) * a
                s.hz += (h.1 - s.hz) * a
            }
            // 押し始めは約 0.3 秒でなだらかに立ち上げる
            let target: CGFloat = s.hit ? inp.p * smoothstep(s.rampT / 0.3) : 0
            step(&s, target: target, dt: dt)
            springs[inp.id] = s
            marks.append((inp.pt, inp.p, s.hit))
        }
        for (id, var s) in springs where !live.contains(id) {   // 離した指はぷるんと戻す
            s.down = false; s.rampT = 0; s.relT += dt
            step(&s, target: 0, dt: dt)
            springs[id] = (abs(s.x) < 0.002 && abs(s.v) < 0.01) ? nil : s
        }
        x = (springs.values.map { $0.x }.max()) ?? 0
        touching = springs.values.contains { $0.down && $0.hit }

        // つやゲージ
        let level = max(x, 0)
        if touching {
            if level >= 0.45 && level <= 0.80 {
                gauge += dt / 4.0                       // 約 4 秒でつきあがり
            } else if level > 0.92 {
                gauge -= dt * 0.30
                overT = 0.25
            }
        }
        overT = max(0, overT - dt)
        gauge = clamp(gauge, 0, 1)
        if gauge >= 1 {
            count += 1; gauge = 0; flashT = 1.4
            for id in springs.keys { springs[id]?.v += 1.5 }
        }
        flashT = max(0, flashT - dt)

        // 見た目: つやが増すほど粗さが下がり、つきあがりで一瞬光る
        mochiMat.roughness.contents = 0.50 - 0.38 * gauge       // 餅はしっとり: 最初からやや艶があり、ゲージでさらに艶が出る
        mochiMat.emission.contents = NSColor(white: min(flashT, 1) * 0.12, alpha: 1)
        updateMesh()
        needsDisplay = true
    }

    // MARK: HUD（3D の上に重ねる）

    func label(_ s: String, _ pt: CGPoint, size: CGFloat, weight: NSFont.Weight = .regular,
               color: NSColor = NSColor(white: 0.25, alpha: 1), center: Bool = false) {
        let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color]
        let str = NSAttributedString(string: s, attributes: a)
        let w = str.size().width
        str.draw(at: CGPoint(x: center ? pt.x - w / 2 : pt.x, y: pt.y))
    }

    override func draw(_ dirtyRect: NSRect) {
        let cx = bounds.midX
        label(L("もちつき", "Mochi"), CGPoint(x: 24, y: bounds.height - 44), size: 24, weight: .bold)
        label(L("つきあがり  \(count) 個", "Finished: \(count)"), CGPoint(x: bounds.width - 24 - 150, y: bounds.height - 40), size: 18, weight: .semibold)

        if useRaw {                                     // 指ごとの位置と圧力
            for (pt, p, hit) in marks {
                let r = 10 + 22 * p
                let ring = NSBezierPath(ovalIn: NSRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
                (hit ? NSColor.systemTeal : NSColor.systemGray).withAlphaComponent(0.8).setStroke()
                ring.lineWidth = 2.5; ring.stroke()
            }
        } else {
            label("\(L("生の pressure", "raw pressure")): \(String(format: "%.3f", aPressure))  stage: \(aStage)  \(L("最大", "max")): \(String(format: "%.3f", aMax))",
                  CGPoint(x: 24, y: bounds.height - 68), size: 12, color: NSColor(white: 0.35, alpha: 1))
        }

        // 下の HUD を読みやすくする薄いパネル
        NSColor(white: 1, alpha: 0.62).setFill()
        NSBezierPath(roundedRect: NSRect(x: 20, y: 4, width: bounds.width - 40, height: 122), xRadius: 14, yRadius: 14).fill()
        let barX: CGFloat = 40, barW = bounds.width - 80
        label(L("つやゲージ", "Gloss"), CGPoint(x: barX, y: 100), size: 13, weight: .medium)
        drawBar(x: barX, y: 80, w: barW, h: 14, value: gauge,
                fill: NSColor(red: 1.0, green: 0.78, blue: 0.25, alpha: 1))
        label(L("圧力  \(String(format: "%.2f", max(x, 0)))   （ちょうどいい: 0.45〜0.80 / つぶれすぎ: 0.92〜）",
                "Pressure  \(String(format: "%.2f", max(x, 0)))   (sweet spot: 0.45-0.80 / too hard: 0.92+)"),
              CGPoint(x: barX, y: 52), size: 13, weight: .medium)
        let py: CGFloat = 32
        drawBar(x: barX, y: py, w: barW, h: 12, value: clamp(x, 0, 1), fill: x > 0.92 ? .systemRed : .systemTeal)
        NSColor(red: 0.3, green: 0.75, blue: 0.4, alpha: 0.35).setFill()
        NSRect(x: barX + barW * 0.45, y: py - 3, width: barW * 0.35, height: 18).fill()
        NSColor.systemRed.withAlphaComponent(0.45).setFill()
        NSRect(x: barX + barW * 0.92, y: py - 3, width: 2, height: 18).fill()

        let g = String(format: "%.2f", rawGain)
        let mode = useRaw ? L("B: 複数の指（トラックパッド全面＝画面全面 / ↑↓ で感度 ×\(g)）", "B: multi-finger (whole trackpad = whole window / up/down: gain x\(g))")
                          : L("A: NSEvent.pressure（↑↓ で感度 ×\(g)）", "A: NSEvent.pressure (up/down: gain x\(g))")
        label(mode + L("   R: リセット  Esc: 終了", "   R: reset  Esc: quit"), CGPoint(x: barX, y: 10), size: 11,
              color: NSColor(white: 0.45, alpha: 1))

        if flashT > 0 {
            label(L("つきあがり！", "Done!"), CGPoint(x: cx, y: bounds.height - 120 + 10 * (1 - flashT)), size: 40,
                  weight: .heavy, color: NSColor(red: 0.85, green: 0.45, blue: 0.1, alpha: min(1, flashT * 2)), center: true)
        } else if overT > 0 {
            label(L("つぶれすぎ！", "Too hard!"), CGPoint(x: cx, y: bounds.height - 120), size: 34, weight: .heavy,
                  color: NSColor.systemRed, center: true)
        } else if !touching && count == 0 && gauge == 0 {
            label(useRaw ? L("餅の上に指をのせて、ちょうどいい強さで押し続けよう", "Rest fingers on the mochi and keep pressing at just the right strength")
                         : L("餅を押したまま、ちょうどいい強さで押し続けよう", "Click and hold the mochi, pressing at just the right strength"),
                  CGPoint(x: cx, y: bounds.height - 110), size: 15, color: NSColor(white: 0.4, alpha: 1), center: true)
        }
    }

    func drawBar(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, value: CGFloat, fill: NSColor) {
        NSColor(white: 0, alpha: 0.12).setFill()
        NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: h / 2, yRadius: h / 2).fill()
        let fw = max(h, w * value)
        if value > 0.001 {
            fill.setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: y, width: fw, height: h), xRadius: h / 2, yRadius: h / 2).fill()
        }
    }
}

// MARK: - アプリ

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!

    func applicationDidFinishLaunching(_ n: Notification) {
        let menu = NSMenu(), appItem = NSMenuItem()
        menu.addItem(appItem)
        let sub = NSMenu()
        sub.addItem(withTitle: L("終了", "Quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = sub
        NSApp.mainMenu = menu

        let rect = NSRect(x: 0, y: 0, width: 820, height: 680)
        window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = useRaw ? L("もちつき（B: 複数の指）", "Mochi (B: multi-finger)") : L("もちつき（A: NSEvent.pressure）", "Mochi (A: NSEvent.pressure)")
        let container = NSView(frame: rect)
        let view = MochiView(frame: rect)
        view.autoresizingMask = [.width, .height]
        container.addSubview(view.scnView)     // 背面: 3D
        container.addSubview(view)             // 前面: 入力と HUD（透明）
        window.contentView = container
        window.makeFirstResponder(view)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        if useRaw && !startRawMultitouch() {
            let a = NSAlert()
            a.messageText = L("MultitouchSupport を開始できませんでした", "Could not start MultitouchSupport")
            a.informativeText = L("トラックパッドが見つからないか、このmacOSでは非公開APIが使えません。--raw なしで A 版を使ってください。", "No trackpad was found, or the private API is unavailable on this macOS. Run without --raw to use mode A.")
            a.runModal()
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
