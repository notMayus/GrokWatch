import SwiftUI

struct LoginView: View {
    @EnvironmentObject private var auth: AuthManager

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                switch auth.state {
                case .loggedOut, .loggedIn:
                    Image(systemName: "sparkles")
                        .font(.title)
                    Text("Grok")
                        .font(.title3).bold()
                    Text("Inicia sesión con tu cuenta de X / xAI.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Iniciar sesión") { auth.startLogin() }
                        .buttonStyle(.borderedProminent)

                case .requestingCode:
                    ProgressView()
                    Text("Pidiendo código…")
                        .font(.footnote)

                case .waitingForApproval(let userCode, let verificationURL, let qrURL):
                    if let qr = QRCode(text: qrURL) {
                        QRCodeView(code: qr)
                            .frame(maxWidth: 150)
                        Text("Escanéalo con la cámara del iPhone y aprueba.")
                            .font(.caption2)
                            .multilineTextAlignment(.center)
                    }
                    Text("O abre \(Self.shortURL(verificationURL)) e ingresa:")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Text(userCode)
                        .font(.system(.title3, design: .monospaced)).bold()
                        .minimumScaleFactor(0.5)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        ProgressView().frame(width: 20, height: 20)
                        Text("Esperando…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Button("Cancelar", role: .cancel) { auth.cancelLogin() }

                case .error(let message):
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                    Button("Reintentar") { auth.startLogin() }
                }
            }
            .padding(.horizontal, 4)
        }
    }

    private static func shortURL(_ url: String) -> String {
        url.replacingOccurrences(of: "https://", with: "")
           .replacingOccurrences(of: "http://", with: "")
    }
}

// MARK: - Código QR


/// Generador de códigos QR (modo bytes, corrección de errores L, versiones 1–10).
/// watchOS no incluye CoreImage, así que el QR se calcula aquí mismo.
struct QRCode {
    let size: Int
    private(set) var modules: [[Bool]]
    private var isFunction: [[Bool]]
    private let version: Int

    private static let eccPerBlock = [0, 7, 10, 15, 20, 26, 18, 20, 24, 30, 18]
    private static let numBlocks   = [0, 1, 1, 1, 1, 1, 2, 2, 2, 2, 4]
    private static let mask = 0

    init?(text: String) {
        let bytes = Array(text.utf8)
        var chosen: Int? = nil
        for v in 1...10 {
            let countBits = v <= 9 ? 8 : 16
            let capacityBits = QRCode.numDataCodewords(v) * 8
            if bytes.count < (1 << countBits), 4 + countBits + bytes.count * 8 <= capacityBits {
                chosen = v
                break
            }
        }
        guard let ver = chosen else { return nil }
        version = ver
        size = ver * 4 + 17
        modules = Array(repeating: Array(repeating: false, count: ver * 4 + 17), count: ver * 4 + 17)
        isFunction = modules

        // Bits de datos: modo bytes + largo + contenido + relleno.
        var bits: [Bool] = []
        func append(_ value: Int, _ count: Int) {
            guard count > 0 else { return }
            for i in stride(from: count - 1, through: 0, by: -1) {
                bits.append((value >> i) & 1 == 1)
            }
        }
        append(0b0100, 4)
        append(bytes.count, ver <= 9 ? 8 : 16)
        for b in bytes { append(Int(b), 8) }
        let capacity = QRCode.numDataCodewords(ver) * 8
        append(0, min(4, capacity - bits.count))
        append(0, (8 - bits.count % 8) % 8)
        var pad = 0xEC
        while bits.count < capacity {
            append(pad, 8)
            pad ^= 0xEC ^ 0x11
        }

        var data = [Int](repeating: 0, count: bits.count / 8)
        for (i, bit) in bits.enumerated() where bit {
            data[i >> 3] |= 1 << (7 - (i & 7))
        }

        drawFunctionPatterns()
        drawCodewords(addEccAndInterleave(data))
        applyMask()
        drawFormatBits()
    }

    // MARK: - Capacidad

    private static func numRawDataModules(_ ver: Int) -> Int {
        var result = (16 * ver + 128) * ver + 64
        if ver >= 2 {
            let numAlign = ver / 7 + 2
            result -= (25 * numAlign - 10) * numAlign - 55
            if ver >= 7 { result -= 36 }
        }
        return result
    }

    private static func numDataCodewords(_ ver: Int) -> Int {
        numRawDataModules(ver) / 8 - eccPerBlock[ver] * numBlocks[ver]
    }

    // MARK: - Patrones fijos

    private mutating func setFunction(_ x: Int, _ y: Int, _ dark: Bool) {
        modules[y][x] = dark
        isFunction[y][x] = true
    }

    private mutating func drawFunctionPatterns() {
        for i in 0..<size {
            setFunction(6, i, i % 2 == 0)
            setFunction(i, 6, i % 2 == 0)
        }
        drawFinder(3, 3)
        drawFinder(size - 4, 3)
        drawFinder(3, size - 4)

        let positions = alignmentPositions()
        let n = positions.count
        for i in 0..<n {
            for j in 0..<n {
                if (i == 0 && j == 0) || (i == 0 && j == n - 1) || (i == n - 1 && j == 0) { continue }
                drawAlignment(positions[i], positions[j])
            }
        }
        drawFormatBits()
        drawVersion()
    }

    private mutating func drawFinder(_ x: Int, _ y: Int) {
        for dy in -4...4 {
            for dx in -4...4 {
                let dist = max(abs(dx), abs(dy))
                let xx = x + dx, yy = y + dy
                if xx >= 0 && xx < size && yy >= 0 && yy < size {
                    setFunction(xx, yy, dist != 2 && dist != 4)
                }
            }
        }
    }

    private mutating func drawAlignment(_ x: Int, _ y: Int) {
        for dy in -2...2 {
            for dx in -2...2 {
                setFunction(x + dx, y + dy, max(abs(dx), abs(dy)) != 1)
            }
        }
    }

    private func alignmentPositions() -> [Int] {
        if version == 1 { return [] }
        let numAlign = version / 7 + 2
        let step = (version * 8 + numAlign * 3 + 5) / (numAlign * 4 - 4) * 2
        var result = [Int](repeating: 0, count: numAlign)
        result[0] = 6
        var pos = size - 7
        for i in stride(from: numAlign - 1, through: 1, by: -1) {
            result[i] = pos
            pos -= step
        }
        return result
    }

    private mutating func drawFormatBits() {
        let data = (1 << 3) | QRCode.mask   // nivel L = 01
        var rem = data
        for _ in 0..<10 { rem = (rem << 1) ^ ((rem >> 9) * 0x537) }
        let bits = ((data << 10) | rem) ^ 0x5412
        let bit: (Int) -> Bool = { (bits >> $0) & 1 == 1 }

        for i in 0...5 { setFunction(8, i, bit(i)) }
        setFunction(8, 7, bit(6))
        setFunction(8, 8, bit(7))
        setFunction(7, 8, bit(8))
        for i in 9..<15 { setFunction(14 - i, 8, bit(i)) }

        for i in 0..<8 { setFunction(size - 1 - i, 8, bit(i)) }
        for i in 8..<15 { setFunction(8, size - 15 + i, bit(i)) }
        setFunction(8, size - 8, true)
    }

    private mutating func drawVersion() {
        guard version >= 7 else { return }
        var rem = version
        for _ in 0..<12 { rem = (rem << 1) ^ ((rem >> 11) * 0x1F25) }
        let bits = (version << 12) | rem
        for i in 0..<18 {
            let dark = (bits >> i) & 1 == 1
            let a = size - 11 + i % 3
            let b = i / 3
            setFunction(a, b, dark)
            setFunction(b, a, dark)
        }
    }

    // MARK: - Datos y corrección de errores

    private static func multiply(_ x: Int, _ y: Int) -> Int {
        var z = 0
        for i in stride(from: 7, through: 0, by: -1) {
            z = (z << 1) ^ ((z >> 7) * 0x11D)
            z ^= ((y >> i) & 1) * x
        }
        return z & 0xFF
    }

    private static func rsDivisor(_ degree: Int) -> [Int] {
        var result = [Int](repeating: 0, count: degree)
        result[degree - 1] = 1
        var root = 1
        for _ in 0..<degree {
            for j in 0..<degree {
                result[j] = multiply(result[j], root)
                if j + 1 < degree { result[j] ^= result[j + 1] }
            }
            root = multiply(root, 0x02)
        }
        return result
    }

    private static func rsRemainder(_ data: [Int], _ divisor: [Int]) -> [Int] {
        var result = [Int](repeating: 0, count: divisor.count)
        for b in data {
            let factor = b ^ result.removeFirst()
            result.append(0)
            for i in 0..<divisor.count {
                result[i] ^= multiply(divisor[i], factor)
            }
        }
        return result
    }

    private func addEccAndInterleave(_ data: [Int]) -> [Int] {
        let blocksCount = QRCode.numBlocks[version]
        let eccLen = QRCode.eccPerBlock[version]
        let raw = QRCode.numRawDataModules(version) / 8
        let numShort = blocksCount - raw % blocksCount
        let shortLen = raw / blocksCount
        let divisor = QRCode.rsDivisor(eccLen)

        var blocks: [[Int]] = []
        var k = 0
        for i in 0..<blocksCount {
            let len = shortLen - eccLen + (i < numShort ? 0 : 1)
            var dat = Array(data[k..<(k + len)])
            k += len
            let ecc = QRCode.rsRemainder(dat, divisor)
            if i < numShort { dat.append(0) }
            blocks.append(dat + ecc)
        }

        var result: [Int] = []
        for i in 0..<blocks[0].count {
            for j in 0..<blocks.count {
                if i != shortLen - eccLen || j >= numShort {
                    result.append(blocks[j][i])
                }
            }
        }
        return result
    }

    private mutating func drawCodewords(_ data: [Int]) {
        var i = 0
        var right = size - 1
        while right >= 1 {
            if right == 6 { right = 5 }
            for vert in 0..<size {
                for j in 0..<2 {
                    let x = right - j
                    let upward = ((right + 1) & 2) == 0
                    let y = upward ? size - 1 - vert : vert
                    if !isFunction[y][x] && i < data.count * 8 {
                        modules[y][x] = (data[i >> 3] >> (7 - (i & 7))) & 1 == 1
                        i += 1
                    }
                }
            }
            right -= 2
        }
    }

    private mutating func applyMask() {
        for y in 0..<size {
            for x in 0..<size where !isFunction[y][x] && (x + y) % 2 == 0 {
                modules[y][x].toggle()
            }
        }
    }
}

/// Dibuja el QR en blanco y negro con un margen blanco alrededor.
struct QRCodeView: View {
    let code: QRCode

    var body: some View {
        Canvas { context, canvasSize in
            let quiet = 2
            let total = CGFloat(code.size + quiet * 2)
            let side = min(canvasSize.width, canvasSize.height)
            let cell = side / total
            context.fill(Path(CGRect(x: 0, y: 0, width: side, height: side)), with: .color(.white))
            for y in 0..<code.size {
                for x in 0..<code.size where code.modules[y][x] {
                    let rect = CGRect(
                        x: CGFloat(x + quiet) * cell,
                        y: CGFloat(y + quiet) * cell,
                        width: cell + 0.3,
                        height: cell + 0.3
                    )
                    context.fill(Path(rect), with: .color(.black))
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}
