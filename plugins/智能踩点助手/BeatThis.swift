import Foundation
import CoreML
import AVFoundation
import Accelerate

enum Failure: Error { case audio, model, fft }
let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let windowSize = 750, context = 75

// Match LogMelSpect: reflected, centred periodic Hann, 50 Hz, Slaney filters.
func features(_ path: String) throws -> [Float] {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let format = file.processingFormat
    guard format.sampleRate == 22050, format.channelCount == 1, file.length > 1024,
          file.length <= 22050 * 3600 * 2,
          let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length))
    else { throw Failure.audio }
    try file.read(into: pcm)
    let count = Int(pcm.frameLength)
    guard let x = pcm.floatChannelData?[0], count > 1024 else { throw Failure.audio }
    let bank = try Data(contentsOf: root.appendingPathComponent("mel.bin"))
    guard bank.count == 513*128*4 else { throw Failure.model }
    let weights = bank.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    guard let fft = vDSP_DFT_zop_CreateSetup(nil, 1024, .FORWARD) else { throw Failure.fft }
    defer { vDSP_DFT_DestroySetup(fft) }
    let hann = (0..<1024).map { Float(0.5 - 0.5*cos(Double($0)*Double.pi/512)) }
    let zero = [Float](repeating:0,count:1024)
    var signal = zero, real = zero, imag = zero, mag = zero
    let n = (count+440)/441
    var result = [Float](repeating:0,count:n*128)
    for t in 0..<n {
        for i in 0..<1024 {
            let j = abs(t*441+i-512)
            signal[i] = x[j<count ? j : 2*count-2-j]*hann[i]
        }
        vDSP_DFT_Execute(fft,signal,zero,&real,&imag)
        for k in 0...512 { mag[k] = sqrt(real[k]*real[k]+imag[k]*imag[k]) / 32 }
        result.withUnsafeMutableBufferPointer { out in
            cblas_sgemv(CblasRowMajor,CblasTrans,513,128,1,weights,128,mag,1,0,out.baseAddress!+128*t,1)
        }
        for j in t*128..<(t+1)*128 { result[j] = log1pf(result[j]*1000) }
    }
    return result
}

func predict(_ features: [Float]) throws -> ([Float],[Float]) {
    let config = MLModelConfiguration()
    config.computeUnits = .cpuOnly
    let compiled = try MLModel.compileModel(at: root.appendingPathComponent("BeatThis.mlpackage"))
    defer { try? FileManager.default.removeItem(at: compiled) }
    let model = try MLModel(contentsOf: compiled,configuration:config)
    let n = features.count/128
    var beats = [Float](repeating:0,count:n), downs = beats
    var start = -6
    while start+6 < n {
        try autoreleasepool {
            let input = try MLMultiArray(shape:[1,NSNumber(value:windowSize),128],dataType:.float32)
            let dst = input.dataPointer.assumingMemoryBound(to:Float.self)
            dst.update(repeating:0,count:input.count)
            let lo = max(0,start), hi = min(n,start+windowSize)
            features.withUnsafeBufferPointer { data in
                (dst+(lo-start)*128).update(from:data.baseAddress!+lo*128,count:(hi-lo)*128)
            }
            let data = try MLDictionaryFeatureProvider(dictionary:["mel":input])
            guard let scores = try model.prediction(from:data).featureValue(for:"scores")?.multiArrayValue,
                  scores.count == windowSize*2 else { throw Failure.model }
            let first = start < 0 ? 0 : start+context
            let last = start+windowSize-6 >= n ? n : start+windowSize-context
            for i in first..<last {
                let k = 2*(i-start)
                beats[i] = scores[k].floatValue
                downs[i] = scores[k+1].floatValue
                guard beats[i].isFinite && downs[i].isFinite else { throw Failure.model }
            }
        }
        if start+windowSize-6 >= n { break }
        start += windowSize-2*context
    }
    return (beats,downs)
}

// Match the upstream local maximum test and snap each downbeat to its nearest beat.
func peaks(_ x: [Float]) -> [Int] {
    var result = [Int]()
    for i in x.indices where x[i] > 0 {
        let range = max(0,i-3)...min(x.count-1,i+3)
        if x[i] == x[range].max() && i > (result.last ?? -2)+1 { result.append(i) }
    }
    return result
}

do {
    guard CommandLine.arguments.count == 3 else { throw Failure.audio }
    let (a,b) = try predict(features(CommandLine.arguments[1]))
    let beats = peaks(a)
    var down = Set<Int>(), cursor = 0
    if !beats.isEmpty {
        for d in peaks(b) {
            while cursor+1 < beats.count && abs(beats[cursor+1]-d) < abs(beats[cursor]-d) { cursor += 1 }
            down.insert(beats[cursor])
        }
    }
    let rows = beats.map { "\(Double($0)/50) \(down.contains($0) ? 1 : 0)\n" }.joined()
    try rows.write(toFile:CommandLine.arguments[2],atomically:true,encoding:.utf8)
} catch {
    fputs("Beat This: \(error)\n",stderr)
    exit(1)
}
