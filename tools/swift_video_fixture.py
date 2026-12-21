"""Render the original Swift preview to a deterministic BGRA parity fixture."""
import pathlib
import subprocess
import tempfile

root = pathlib.Path(__file__).resolve().parents[1]
source = (root.parent / 'sumaki/Sumaki/Services/Video/VideoRenderer.swift').read_text()
source = source.split('    // MARK: - Render', 1)[0] + '}\n'
program = source + r'''
let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let style = VideoStyle(width: 320, height: 180)
let background = VideoRenderer.background(from: data, style: style)!
let preview = VideoRenderer.previewFrame(background: background, style: style)!
var pixels = [UInt8](repeating: 0, count: style.width * style.height * 4)
pixels.withUnsafeMutableBytes { bytes in
    let context = CGContext(data: bytes.baseAddress, width: style.width, height: style.height,
                            bitsPerComponent: 8, bytesPerRow: style.width * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)!
    context.draw(preview, in: CGRect(origin: .zero, size: style.size))
}
try Data(pixels).write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
'''
with tempfile.TemporaryDirectory(prefix='sumaki-video-') as temp:
    path = pathlib.Path(temp) / 'reference.swift'
    path.write_text(program)
    subprocess.run(['swift', str(path), str(root / 'assets/logo.png'),
                    str(root / 'src/video/testdata/swift-preview.bgra')], check=True)
