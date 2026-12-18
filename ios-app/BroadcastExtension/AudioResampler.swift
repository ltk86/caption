import CoreMedia
import Foundation

enum AudioResampler {
    static let targetSampleRate: Double = 16000.0

    static func describeFormat(sampleBuffer: CMSampleBuffer) -> String {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return "unknown-format"
        }
        let asbd = asbdPtr.pointee
        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSigned = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        let kind = isFloat ? "float" : (isSigned ? "sint" : "other")
        let layout = isNonInterleaved ? "nonInterleaved" : "interleaved"
        let endian = isBigEndian ? "BE" : "LE"
        return "sr=\(Int(asbd.mSampleRate)) ch=\(asbd.mChannelsPerFrame) bits=\(asbd.mBitsPerChannel) \(kind) \(layout) \(endian) samples=\(numSamples)"
    }

    private static func readInt24(ptr: UnsafePointer<UInt8>, index: Int, isBigEndian: Bool) -> Float {
        let off = index * 3
        let b0 = Int32(ptr[off])
        let b1 = Int32(ptr[off + 1])
        let b2 = Int32(ptr[off + 2])
        var value = isBigEndian ? ((b0 << 16) | (b1 << 8) | b2) : (b0 | (b1 << 8) | (b2 << 16))
        if (value & 0x800000) != 0 {
            value |= ~0xFFFFFF
        }
        return Float(value) / 8388608.0
    }

    static func convertToMono16kInt16(sampleBuffer: CMSampleBuffer) -> Data? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }

        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate > 0 else {
            return nil
        }

        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numSamples > 0 else { return nil }

        var blockBuffer: CMBlockBuffer?
        var neededSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard neededSize > 0 else { return nil }

        let rawABL = UnsafeMutableRawPointer.allocate(
            byteCount: neededSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawABL.deallocate() }

        let ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: neededSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard !buffers.isEmpty else { return nil }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let bits = Int(asbd.mBitsPerChannel)

        var monoFloat = [Float](repeating: 0, count: numSamples)

        let decodedOK: Bool = withExtendedLifetime(blockBuffer) {
            if isNonInterleaved {
                let activeChannels = min(channels, buffers.count)
                for ch in 0..<activeChannels {
                    guard let mData = buffers[ch].mData else { continue }
                    let bytesPerSample = max(1, bits / 8)
                    let chSamples = min(numSamples, Int(buffers[ch].mDataByteSize) / bytesPerSample)
                    if isFloat && bits == 32 {
                        if isBigEndian {
                            let ptr = mData.assumingMemoryBound(to: UInt32.self)
                            for i in 0..<chSamples { monoFloat[i] += Float(bitPattern: UInt32(bigEndian: ptr[i])) }
                        } else {
                            let ptr = mData.assumingMemoryBound(to: Float.self)
                            for i in 0..<chSamples { monoFloat[i] += ptr[i] }
                        }
                    } else if isSignedInt && bits == 16 {
                        let ptr = mData.assumingMemoryBound(to: Int16.self)
                        for i in 0..<chSamples {
                            let raw = isBigEndian ? Int16(bigEndian: ptr[i]) : Int16(littleEndian: ptr[i])
                            monoFloat[i] += Float(raw) / 32768.0
                        }
                    } else if isSignedInt && bits == 24 {
                        let ptr = mData.assumingMemoryBound(to: UInt8.self)
                        for i in 0..<chSamples {
                            monoFloat[i] += readInt24(ptr: ptr, index: i, isBigEndian: isBigEndian)
                        }
                    } else if isSignedInt && bits == 32 {
                        let ptr = mData.assumingMemoryBound(to: Int32.self)
                        for i in 0..<chSamples {
                            let raw = isBigEndian ? Int32(bigEndian: ptr[i]) : Int32(littleEndian: ptr[i])
                            monoFloat[i] += Float(raw) / Float(Int32.max)
                        }
                    } else {
                        return false
                    }
                }
                if activeChannels > 1 {
                    let scale = 1.0 / Float(activeChannels)
                    for i in 0..<numSamples { monoFloat[i] *= scale }
                }
                return true
            } else {
                guard let mData = buffers[0].mData else { return false }
                let invChannels = 1.0 / Float(channels)
                if isFloat && bits == 32 {
                    let totalFloats = Int(buffers[0].mDataByteSize) / 4
                    let validFrames = min(numSamples, totalFloats / channels)
                    if isBigEndian {
                        let ptr = mData.assumingMemoryBound(to: UInt32.self)
                        for i in 0..<validFrames {
                            var sum: Float = 0
                            let base = i * channels
                            for ch in 0..<channels { sum += Float(bitPattern: UInt32(bigEndian: ptr[base + ch])) }
                            monoFloat[i] = sum * invChannels
                        }
                    } else {
                        let ptr = mData.assumingMemoryBound(to: Float.self)
                        for i in 0..<validFrames {
                            var sum: Float = 0
                            let base = i * channels
                            for ch in 0..<channels { sum += ptr[base + ch] }
                            monoFloat[i] = sum * invChannels
                        }
                    }
                } else if isSignedInt && bits == 16 {
                    let ptr = mData.assumingMemoryBound(to: Int16.self)
                    let totalInts = Int(buffers[0].mDataByteSize) / 2
                    let validFrames = min(numSamples, totalInts / channels)
                    for i in 0..<validFrames {
                        var sum: Float = 0
                        let base = i * channels
                        for ch in 0..<channels {
                            let raw = isBigEndian ? Int16(bigEndian: ptr[base + ch]) : Int16(littleEndian: ptr[base + ch])
                            sum += Float(raw) / 32768.0
                        }
                        monoFloat[i] = sum * invChannels
                    }
                } else if isSignedInt && bits == 24 {
                    let ptr = mData.assumingMemoryBound(to: UInt8.self)
                    let totalSamples24 = Int(buffers[0].mDataByteSize) / 3
                    let validFrames = min(numSamples, totalSamples24 / channels)
                    for i in 0..<validFrames {
                        var sum: Float = 0
                        let base = i * channels
                        for ch in 0..<channels {
                            sum += readInt24(ptr: ptr, index: base + ch, isBigEndian: isBigEndian)
                        }
                        monoFloat[i] = sum * invChannels
                    }
                } else if isSignedInt && bits == 32 {
                    let ptr = mData.assumingMemoryBound(to: Int32.self)
                    let totalInts = Int(buffers[0].mDataByteSize) / 4
                    let validFrames = min(numSamples, totalInts / channels)
                    for i in 0..<validFrames {
                        var sum: Float = 0
                        let base = i * channels
                        for ch in 0..<channels {
                            let raw = isBigEndian ? Int32(bigEndian: ptr[base + ch]) : Int32(littleEndian: ptr[base + ch])
                            sum += Float(raw) / Float(Int32.max)
                        }
                        monoFloat[i] = sum * invChannels
                    }
                } else {
                    return false
                }
                return true
            }
        }
        guard decodedOK else { return nil }

        let inputRate = asbd.mSampleRate
        let outCount = max(1, Int((Double(numSamples) * targetSampleRate / inputRate).rounded(.down)))
        var outPCM = [Int16](repeating: 0, count: outCount)

        if abs(inputRate - targetSampleRate) < 1.0 {
            for i in 0..<min(numSamples, outCount) {
                let clamped = max(-1.0, min(1.0, monoFloat[i]))
                outPCM[i] = clamped < 0 ? Int16(clamped * 32768.0) : Int16(clamped * 32767.0)
            }
        } else {
            let ratio = inputRate / targetSampleRate
            for i in 0..<outCount {
                let pos = Double(i) * ratio
                let idx = Int(pos)
                let frac = Float(pos - Double(idx))
                let s0 = monoFloat[min(idx, numSamples - 1)]
                let s1 = monoFloat[min(idx + 1, numSamples - 1)]
                let sample = s0 + (s1 - s0) * frac
                let clamped = max(-1.0, min(1.0, sample))
                outPCM[i] = clamped < 0 ? Int16(clamped * 32768.0) : Int16(clamped * 32767.0)
            }
        }

        return outPCM.withUnsafeBytes { Data($0) }
    }
}
