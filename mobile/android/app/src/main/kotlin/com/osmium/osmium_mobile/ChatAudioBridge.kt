package com.osmium.osmium_mobile

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import androidx.core.content.ContextCompat
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.min
import kotlin.math.sqrt

/**
 * Ephemeral in-memory voice recorder (16 kHz / 16-bit LE mono WAV, max 60s)
 * and PCM WAV player (8/16-bit PCM, 1-2 ch, 8000-48000 Hz) for RemoteChat.
 */
class ChatAudioBridge {
    companion object {
        private const val SAMPLE_RATE = 16000
        private const val CHANNELS = 1
        private const val BITS_PER_SAMPLE = 16
        private const val BYTES_PER_SECOND = SAMPLE_RATE * CHANNELS * (BITS_PER_SAMPLE / 8)
        private const val MAX_PCM_BYTES = BYTES_PER_SECOND * 60 // 1,920,000 B (60s)
        private const val MIN_PCM_BYTES = 1600 // 50ms minimum
    }

    private val recordLock = Any()
    private var audioRecord: AudioRecord? = null
    private var recordThread: Thread? = null
    private var pcmBuffer: ByteArrayOutputStream? = null
    private val recording = AtomicBoolean(false)
    private val recordedBytes = AtomicInteger(0)
    @Volatile
    private var currentLevel = 0.0

    private val playLock = Any()
    private val playGeneration = AtomicLong(0)
    private var activeTrack: AudioTrack? = null
    private var playThread: Thread? = null
    private val playing = AtomicBoolean(false)

    @SuppressLint("MissingPermission")
    fun startRecording(context: Context): Boolean {
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            return false
        }
        cancelRecording()

        val minBuf = AudioRecord.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT
        )
        val bufferBytes = maxOf(if (minBuf > 0) minBuf * 2 else 6400, 6400)

        val recorder = try {
            AudioRecord(
                MediaRecorder.AudioSource.MIC,
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                bufferBytes
            )
        } catch (_: Exception) {
            return false
        }

        if (recorder.state != AudioRecord.STATE_INITIALIZED) {
            try {
                recorder.release()
            } catch (_: Exception) {
            }
            return false
        }

        val out = ByteArrayOutputStream(32768)
        synchronized(recordLock) {
            audioRecord = recorder
            pcmBuffer = out
            recordedBytes.set(0)
            currentLevel = 0.0
            recording.set(true)
        }

        try {
            recorder.startRecording()
        } catch (_: Exception) {
            cancelRecording()
            return false
        }

        val worker = Thread({
            val chunk = ByteArray(1600) // 50ms frames for responsive RMS
            try {
                while (recording.get()) {
                    val remaining = MAX_PCM_BYTES - recordedBytes.get()
                    if (remaining <= 0) {
                        recording.set(false)
                        break
                    }
                    val toRead = min(chunk.size, remaining)
                    val read = try {
                        recorder.read(chunk, 0, toRead)
                    } catch (_: Exception) {
                        -1
                    }
                    if (read <= 0) {
                        if (!recording.get()) break
                        continue
                    }

                    synchronized(recordLock) {
                        pcmBuffer?.write(chunk, 0, read)
                    }
                    recordedBytes.addAndGet(read)

                    val sampleCount = read / 2
                    if (sampleCount > 0) {
                        var sumSq = 0.0
                        var idx = 0
                        while (idx + 1 < read) {
                            val lo = chunk[idx].toInt() and 0xFF
                            val hi = chunk[idx + 1].toInt()
                            val sample = ((hi shl 8) or lo).toShort().toInt()
                            val norm = sample / 32768.0
                            sumSq += norm * norm
                            idx += 2
                        }
                        val rms = sqrt(sumSq / sampleCount)
                        currentLevel = (rms * 3.5).coerceIn(0.0, 1.0)
                    }
                }
            } catch (_: Exception) {
            } finally {
                recording.set(false)
                currentLevel = 0.0
            }
        }, "OsmiumChatVoiceRec").apply {
            isDaemon = true
            start()
        }

        synchronized(recordLock) {
            recordThread = worker
        }
        return true
    }

    fun getRecordLevel(): Map<String, Any> {
        val bytes = recordedBytes.get()
        val durationMs = ((bytes.toLong() * 1000L) / BYTES_PER_SECOND).toInt().coerceIn(0, 60_000)
        return mapOf(
            "level" to currentLevel,
            "durationMs" to durationMs,
            "recording" to recording.get()
        )
    }

    fun stopRecording(): Map<String, Any>? {
        val recorder: AudioRecord?
        val worker: Thread?
        recording.set(false)
        synchronized(recordLock) {
            recorder = audioRecord
            worker = recordThread
            audioRecord = null
            recordThread = null
        }

        if (recorder != null) {
            try {
                recorder.stop()
            } catch (_: Exception) {
            }
            try {
                recorder.release()
            } catch (_: Exception) {
            }
        }

        if (worker != null && worker !== Thread.currentThread()) {
            try {
                worker.join(600)
            } catch (_: InterruptedException) {
            }
        }

        val pcm: ByteArray?
        synchronized(recordLock) {
            pcm = pcmBuffer?.toByteArray()
            pcmBuffer?.reset()
            pcmBuffer = null
            recordedBytes.set(0)
            currentLevel = 0.0
        }

        if (pcm == null || pcm.size < MIN_PCM_BYTES) {
            return null
        }

        val wav = wrapPcmAsWav(pcm)
        pcm.fill(0)
        val durationMs = ((pcm.size.toLong() * 1000L) / BYTES_PER_SECOND).toInt().coerceIn(500, 60_000)
        return mapOf(
            "bytes" to wav,
            "durationMs" to durationMs
        )
    }

    fun cancelRecording() {
        val recorder: AudioRecord?
        val worker: Thread?
        recording.set(false)
        synchronized(recordLock) {
            recorder = audioRecord
            worker = recordThread
            audioRecord = null
            recordThread = null
        }

        if (recorder != null) {
            try {
                recorder.stop()
            } catch (_: Exception) {
            }
            try {
                recorder.release()
            } catch (_: Exception) {
            }
        }

        if (worker != null && worker !== Thread.currentThread()) {
            try {
                worker.join(500)
            } catch (_: InterruptedException) {
            }
        }

        synchronized(recordLock) {
            pcmBuffer?.reset()
            pcmBuffer = null
            recordedBytes.set(0)
            currentLevel = 0.0
        }
    }

    private fun wrapPcmAsWav(pcm: ByteArray): ByteArray {
        val dataSize = pcm.size
        val riffSize = 36 + dataSize
        val out = ByteArray(44 + dataSize)
        val bb = ByteBuffer.wrap(out, 0, 44).order(ByteOrder.LITTLE_ENDIAN)
        // "RIFF"
        out[0] = 'R'.code.toByte()
        out[1] = 'I'.code.toByte()
        out[2] = 'F'.code.toByte()
        out[3] = 'F'.code.toByte()
        bb.putInt(4, riffSize)
        // "WAVE"
        out[8] = 'W'.code.toByte()
        out[9] = 'A'.code.toByte()
        out[10] = 'V'.code.toByte()
        out[11] = 'E'.code.toByte()
        // "fmt "
        out[12] = 'f'.code.toByte()
        out[13] = 'm'.code.toByte()
        out[14] = 't'.code.toByte()
        out[15] = ' '.code.toByte()
        bb.putInt(16, 16) // PCM fmt chunk size
        bb.putShort(20, 1) // AudioFormat = 1 (PCM)
        bb.putShort(22, CHANNELS.toShort())
        bb.putInt(24, SAMPLE_RATE)
        bb.putInt(28, BYTES_PER_SECOND)
        bb.putShort(32, (CHANNELS * (BITS_PER_SAMPLE / 8)).toShort())
        bb.putShort(34, BITS_PER_SAMPLE.toShort())
        // "data"
        out[36] = 'd'.code.toByte()
        out[37] = 'a'.code.toByte()
        out[38] = 't'.code.toByte()
        out[39] = 'a'.code.toByte()
        bb.putInt(40, dataSize)
        System.arraycopy(pcm, 0, out, 44, dataSize)
        return out
    }

    private data class ParsedWav(
        val sampleRate: Int,
        val channels: Int,
        val bitsPerSample: Int,
        val dataOffset: Int,
        val dataLength: Int
    )

    private fun parseWav(bytes: ByteArray): ParsedWav? {
        if (bytes.size < 44) return null
        if (bytes[0] != 'R'.code.toByte() || bytes[1] != 'I'.code.toByte() ||
            bytes[2] != 'F'.code.toByte() || bytes[3] != 'F'.code.toByte()
        ) return null
        if (bytes[8] != 'W'.code.toByte() || bytes[9] != 'A'.code.toByte() ||
            bytes[10] != 'V'.code.toByte() || bytes[11] != 'E'.code.toByte()
        ) return null

        val bb = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
        var fmtFound = false
        var sampleRate = 0
        var channels = 0
        var bitsPerSample = 0
        var dataOffset = -1
        var dataLength = 0

        var pos = 12
        while (pos + 8 <= bytes.size) {
            val id = String(bytes, pos, 4, Charsets.US_ASCII)
            val chunkSize = bb.getInt(pos + 4)
            if (chunkSize < 0) return null
            val chunkBody = pos + 8
            if (chunkBody > bytes.size) break

            if (id == "fmt " && chunkSize >= 16 && chunkBody + 16 <= bytes.size) {
                val audioFormat = bb.getShort(chunkBody).toInt() and 0xFFFF
                channels = bb.getShort(chunkBody + 2).toInt() and 0xFFFF
                sampleRate = bb.getInt(chunkBody + 4)
                bitsPerSample = bb.getShort(chunkBody + 14).toInt() and 0xFFFF
                if (audioFormat != 1) return null
                if (channels !in 1..2) return null
                if (sampleRate !in 8000..48000) return null
                if (bitsPerSample != 8 && bitsPerSample != 16) return null
                fmtFound = true
            } else if (id == "data") {
                dataOffset = chunkBody
                dataLength = min(chunkSize, bytes.size - chunkBody)
                if (fmtFound) break
            }

            val padded = chunkSize + (chunkSize and 1)
            val next = chunkBody.toLong() + padded.toLong()
            if (next <= pos || next > bytes.size.toLong()) break
            pos = next.toInt()
        }

        if (!fmtFound || dataOffset < 0 || dataLength <= 0) return null
        return ParsedWav(sampleRate, channels, bitsPerSample, dataOffset, dataLength)
    }

    fun playWavBytes(wavBytes: ByteArray): Boolean {
        val wav = parseWav(wavBytes) ?: return false
        stopPlayback()

        val channelMask = if (wav.channels == 1) {
            AudioFormat.CHANNEL_OUT_MONO
        } else {
            AudioFormat.CHANNEL_OUT_STEREO
        }
        val encoding = if (wav.bitsPerSample == 8) {
            AudioFormat.ENCODING_PCM_8BIT
        } else {
            AudioFormat.ENCODING_PCM_16BIT
        }
        val minBuf = AudioTrack.getMinBufferSize(wav.sampleRate, channelMask, encoding)
            .coerceAtLeast(4096)

        val track = try {
            AudioTrack.Builder()
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build()
                )
                .setAudioFormat(
                    AudioFormat.Builder()
                        .setSampleRate(wav.sampleRate)
                        .setChannelMask(channelMask)
                        .setEncoding(encoding)
                        .build()
                )
                .setBufferSizeInBytes(minBuf * 2)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build()
        } catch (_: Exception) {
            return false
        }

        if (track.state != AudioTrack.STATE_INITIALIZED) {
            try {
                track.release()
            } catch (_: Exception) {
            }
            return false
        }

        val gen = playGeneration.incrementAndGet()
        val dataCopy = wavBytes.copyOfRange(wav.dataOffset, wav.dataOffset + wav.dataLength)

        synchronized(playLock) {
            activeTrack = track
            playing.set(true)
        }

        try {
            track.play()
        } catch (_: Exception) {
            stopPlayback()
            return false
        }

        val worker = Thread({
            try {
                var offset = 0
                val step = 4096
                while (offset < dataCopy.size && playGeneration.get() == gen) {
                    val count = min(step, dataCopy.size - offset)
                    val written = track.write(dataCopy, offset, count)
                    if (written <= 0) break
                    offset += written
                }
                if (playGeneration.get() == gen) {
                    try {
                        // Drain remaining buffer gracefully before releasing.
                        track.stop()
                    } catch (_: Exception) {
                    }
                    // Wait roughly one buffer duration for hardware tail if still active.
                    val bytesPerSec = wav.sampleRate * wav.channels * (wav.bitsPerSample / 8)
                    val tailMs = ((minBuf.toLong() * 1000L) / maxOf(bytesPerSec, 1)).coerceIn(30L, 250L)
                    try {
                        Thread.sleep(tailMs)
                    } catch (_: InterruptedException) {
                    }
                }
            } catch (_: Exception) {
            } finally {
                dataCopy.fill(0)
                synchronized(playLock) {
                    if (activeTrack === track) {
                        activeTrack = null
                        playing.set(false)
                    }
                }
                try {
                    track.release()
                } catch (_: Exception) {
                }
            }
        }, "OsmiumChatWavPlay").apply {
            isDaemon = true
            start()
        }

        synchronized(playLock) {
            playThread = worker
        }
        return true
    }

    fun stopPlayback() {
        playGeneration.incrementAndGet()
        val track: AudioTrack?
        val worker: Thread?
        synchronized(playLock) {
            track = activeTrack
            worker = playThread
            activeTrack = null
            playThread = null
            playing.set(false)
        }
        if (track != null) {
            try {
                track.pause()
                track.flush()
                track.stop()
            } catch (_: Exception) {
            }
        }
        if (worker != null && worker !== Thread.currentThread()) {
            try {
                worker.join(300)
            } catch (_: InterruptedException) {
            }
        }
    }

    fun isPlaying(): Boolean = playing.get()

    fun destroy() {
        cancelRecording()
        stopPlayback()
    }
}
