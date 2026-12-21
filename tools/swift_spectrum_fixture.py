"""Generate numerical reference from the original Swift SpectrumAnalyzer (macOS)."""
import pathlib
import subprocess
import tempfile

root = pathlib.Path(__file__).resolve().parents[1]
source = root.parent / 'sumaki/Sumaki/Services/Video/VideoRenderer.swift'
analyzer = source.read_text().split('struct SpectrumAnalyzer {', 1)[1]
program = 'import Foundation\nimport Accelerate\nstruct SpectrumAnalyzer {' + analyzer + r'''
struct Frame: Encodable { let samples: [Float]; let expected: [Float] }
var analyzer = SpectrumAnalyzer(bands: 32, sampleRate: 44100)
var frames: [Frame] = []
for frame in 0..<5 {
    let samples: [Float] = (0..<2048).map { i in
        if frame == 0 || frame == 4 { return 0 }
        let t = Double(i + frame * 1470) / 44100.0
        let noise = Double((i * 1103515245 + frame * 12345) % 65536) / 65536.0 - 0.5
        let tone = sin(2 * Double.pi * 440 * t) * 0.3 + sin(2 * Double.pi * 2300 * t) * 0.12
        return Float((tone + noise * 0.05) * (frame == 3 ? 0.15 : 1))
    }
    frames.append(Frame(samples: samples, expected: analyzer.analyze(samples)))
}
let data = try JSONEncoder().encode(frames)
FileHandle.standardOutput.write(data)
'''
with tempfile.TemporaryDirectory(prefix='sumaki-spectrum-') as temp:
    path = pathlib.Path(temp) / 'reference.swift'
    path.write_text(program)
    data = subprocess.check_output(['swift', str(path)])
(root / 'src/video/testdata/swift-spectrum.json').write_bytes(data)
