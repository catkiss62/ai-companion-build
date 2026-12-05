package com.aicompanion.localfirst.singing

import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.roundToInt
import kotlin.math.sqrt

/** 新歌表演数据放在 WAV 的 data 块之后，跟随同一次成品重命名、删除、备份。
 * whl1 块为两个小端整数（估计拍长、起始偏移，毫秒），再按 20 ms 一个字节存人声开度。
 * data 长度永远只包含 PCM，RIFF 长度含块和偶数字节补齐。 */
internal class SingingPerformance(val period: Int, val phase: Int, val vocal: ByteArray) {
    companion object {
        const val WINDOW = SONG_RATE / 50
        fun count(frames: Int) = (frames - 1) / WINDOW + 1
        fun extra(frames: Int): Int {
            val n = count(frames)
            return 16 + n + (n and 1)
        }

        // 老歌、未知块、损坏的数据只跳过口型。按文件中实际 PCM 帧数限定分配量。
        fun read(file: File): SingingPerformance? = try {
            RandomAccessFile(file, "r").use { input ->
                fun uint() = Integer.reverseBytes(input.readInt()).toLong() and 0xffffffffL
                fun short() = java.lang.Short.reverseBytes(input.readShort()).toInt()
                if (input.readInt() != 0x52494646 || uint()+8 != input.length() ||
                    input.readInt() != 0x57415645 || input.readInt() != 0x666d7420 ||
                    uint() != 16L || short() != 1) return@use null
                val channels = short()
                if (channels !in 1..2 || uint() != SONG_RATE.toLong() ||
                    uint() != SONG_RATE*2L*channels || short()!=channels*2 || short()!=16 ||
                    input.readInt() != 0x64617461) return@use null
                val length = uint()
                if (length <= 0 || length % (channels*2) != 0L) return@use null
                val frames = (length/(channels*2)).toInt()
                if (frames<=0 || frames>SONG_RATE*3600 || 44L+length+extra(frames)!=input.length()) return@use null
                input.seek(44+length)
                val n = count(frames)
                if (input.readInt()!=0x77686c31 || uint()!=8L+n) return@use null
                val beat = uint()
                val shift = uint()
                if (!(beat==0L && shift==0L || beat in 340L..900L && shift<beat)) return@use null
                val data = ByteArray(n)
                input.readFully(data)
                SingingPerformance(beat.toInt(), shift.toInt(), data)
            }
        } catch (_: Exception) { null }
    }

    class Builder(private val frames: Int, rms: Float) {
        private val levels = ByteArray(count(frames))
        private val attacks = FloatArray(minOf(levels.size, 6000))
        private val ref = maxOf(rms.toDouble(), .004)
        private var index = 0
        private var size = 0
        private var sum = 0.0
        private var music = 0.0
        private var previous = 0.0

        fun add(voice: Float, left: Float, right: Float) {
            sum += (voice*voice).toDouble()
            music += (left*left+right*right).toDouble()
            if (++size == WINDOW) flush()
        }
        private fun flush() {
            if (size == 0) return
            val rms = sqrt(sum / size)
            val gate = maxOf(.0008, ref * .065)
            val level = sqrt(((rms-gate) / (ref * 2.1)).coerceIn(0.0,1.0))
            levels[index] = (level*255).roundToInt().toByte()
            if (index < attacks.size) {
                val energy = sqrt(music / size)
                attacks[index] = maxOf(0.0, energy - previous).toFloat()
                previous = energy
            }
            index++; size=0; sum=0.0; music=0.0
        }

        // 伴奏只估舞步节奏，不参与开口。无稳定周期（含清唱）返回零，播放器采用舒缓律动。
        fun finish(): ByteArray {
            flush()
            check(index == levels.size)
            var best = 0
            var score = .34
            if (attacks.size >= 300) for (lag in 17..45) {
                var product=0.0
                var power=0.0
                for (i in lag until attacks.size) {
                    val a=attacks[i].toDouble()
                    val b=attacks[i-lag].toDouble()
                    product+=a*b
                    power+=(a*a+b*b)*.5
                }
                if (power>1e-6 && product/power>score) {score=product/power;best=lag}
            }
            var offset=0
            if(best>0) {
                val histogram=FloatArray(best)
                for(i in attacks.indices) histogram[i%best]+=attacks[i]
                offset=histogram.indices.maxByOrNull { histogram[it] } ?: 0
            }
            return ByteBuffer.allocate(extra(frames)).order(ByteOrder.LITTLE_ENDIAN)
                .put("whl1".toByteArray(Charsets.US_ASCII)).putInt(8+levels.size)
                .putInt(best*20).putInt(offset*20).put(levels).array()
        }
    }
}
