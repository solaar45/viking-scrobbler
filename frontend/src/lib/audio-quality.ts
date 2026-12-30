export interface AudioQualityInfo {
  originalBitRate?: number | null
  originalFormat?: string | null
  originalCodec?: string | null
  originalSamplingRate?: number | null
  originalBitDepth?: number | null
  originalChannelCount?: number | null
  originalContentType?: string | null
}

const LOSSLESS_CODECS = new Set([
  'flac',
  'alac',
  'ape',
  'wavpack',
  'wv',
  'tta',
  'wav',
  'aiff',
  'aif',
  'pcm',
  'dsd',
  'dsf',
  'dff',
])

export function getNormalizedCodec(info?: AudioQualityInfo): string | null {
  const raw = info?.originalCodec || info?.originalFormat
  if (!raw || typeof raw !== 'string') return null
  const trimmed = raw.trim().toLowerCase()
  return trimmed.length > 0 ? trimmed : null
}

export function isLosslessFormat(formatOrCodec?: string | null): boolean {
  if (!formatOrCodec) return false
  return LOSSLESS_CODECS.has(formatOrCodec.trim().toLowerCase())
}

export function isHiRes(info?: AudioQualityInfo): boolean {
  const codec = getNormalizedCodec(info)
  if (!isLosslessFormat(codec)) return false
  const sr = info?.originalSamplingRate && info.originalSamplingRate > 0 ? info.originalSamplingRate : 0
  const bd = info?.originalBitDepth && info.originalBitDepth > 0 ? info.originalBitDepth : 0
  return bd > 16 || sr > 48000
}

export function formatSampleRateKhz(samplingRate?: number | null): string | null {
  if (!samplingRate || samplingRate <= 0) return null
  const khz = samplingRate / 1000
  return Number.isInteger(khz) ? String(khz) : khz.toFixed(1)
}

/**
 * Formats an audio quality badge matching Navidrome v0.66.0 style:
 * - Lossless with sample rate & bit depth: "FLAC 96/24", "FLAC 44.1/16"
 * - Lossless with sample rate only: "FLAC 44.1kHz"
 * - Other formats (or missing metadata): "FLAC", "MP3", "OPUS", "AAC"
 */
export function formatQualityBadge(info?: AudioQualityInfo): string | null {
  const codec = getNormalizedCodec(info)
  if (!codec) return null

  const label = codec.toUpperCase()
  if (!isLosslessFormat(codec)) return label

  const sr = formatSampleRateKhz(info?.originalSamplingRate)
  const bd = info?.originalBitDepth && info.originalBitDepth > 0 ? info.originalBitDepth : null

  if (sr && bd) return `${label} ${sr}/${bd}`
  if (sr) return `${label} ${sr}kHz`
  return label
}

export function formatQualityTooltip(info?: AudioQualityInfo): string | undefined {
  if (!info) return undefined

  const parts: string[] = []
  const codec = getNormalizedCodec(info)
  if (codec) parts.push(`Codec: ${codec}`)

  const sr = formatSampleRateKhz(info.originalSamplingRate)
  if (sr) parts.push(`${sr} kHz`)

  if (info.originalBitDepth && info.originalBitDepth > 0) {
    parts.push(`${info.originalBitDepth}-bit`)
  }

  if (info.originalBitRate && info.originalBitRate > 0) {
    parts.push(`${info.originalBitRate} kbps`)
  }

  if (info.originalChannelCount && info.originalChannelCount > 0) {
    parts.push(`${info.originalChannelCount} ch`)
  }

  return parts.length > 0 ? parts.join(' • ') : undefined
}

export function getFormatBadgeColor(format?: string | null, hiRes = false): string {
  if (!format) return 'bg-gray-500'

  const fmt = format.trim().toUpperCase()

  // Hi-Res Lossless highlight
  if (hiRes) return 'bg-emerald-500'

  // Group 1: Standard Lossy (Blue tones)
  if (fmt === 'MP3') return 'bg-blue-500'
  if (fmt === 'AAC') return 'bg-blue-400'
  if (fmt === 'M4A') return 'bg-blue-500/90'
  if (fmt === 'OGG' || fmt === 'VORBIS') return 'bg-blue-600'

  // Group 2: High-Efficiency Lossy (Orange tones)
  if (fmt === 'OPUS') return 'bg-orange-500'
  if (fmt === 'WMA') return 'bg-orange-400'

  // Group 3: Lossless (Green tones)
  if (fmt === 'FLAC') return 'bg-green-500'
  if (fmt === 'ALAC') return 'bg-green-400'
  if (fmt === 'APE') return 'bg-green-600'
  if (fmt === 'WAVPACK' || fmt === 'WV') return 'bg-green-500/90'
  if (fmt === 'TTA') return 'bg-green-600/90'

  // Group 4: Uncompressed (Purple tones)
  if (fmt === 'WAV') return 'bg-purple-500'
  if (fmt === 'AIFF' || fmt === 'AIF') return 'bg-purple-400'
  if (fmt === 'PCM') return 'bg-purple-600'
  if (fmt === 'DSD' || fmt === 'DSF' || fmt === 'DFF') return 'bg-purple-500/90'

  return 'bg-gray-500'
}
